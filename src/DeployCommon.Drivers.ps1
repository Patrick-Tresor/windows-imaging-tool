# Part of DeployCommon.psm1: the PC's maker and model, and the driver pack the catalog has for it. Dot-sourced into
# the module, so it shares its scope; its functions are exported there. Runs in WinPE (PowerShell 5.1).

function ConvertTo-MakerName {
    # The short maker name the driver catalog and every screen use: Dell Inc. -> Dell, Hewlett-Packard -> HP,
    # LENOVO -> Lenovo; any other maker as WMI gives it.
    param([string]$Manufacturer)
    $m = "$Manufacturer".Trim()
    switch -Wildcard ($m) {
        'Dell*'    { 'Dell' }
        'HP'       { 'HP' }
        'Hewlett*' { 'HP' }
        'LENOVO'   { 'Lenovo' }
        default    { $m }
    }
}

function Get-HardwareIdentity {
    # Returns the values the driver catalog can match on.
    $cs   = Get-CimInstance Win32_ComputerSystem
    $csp  = Get-CimInstance Win32_ComputerSystemProduct
    $bios = Get-CimInstance Win32_BIOS
    $sku  = $null
    try { $sku = (Get-CimInstance -Namespace root\wmi -ClassName MS_SystemInformation -ErrorAction Stop).SystemSKU }
    catch { Write-DeployLog "No system SKU from the firmware ($($_.Exception.Message)): driver packs match on the model instead" -Level WARN }

    # Some firmware does not supply all the SMBIOS strings. An absent identifier must not stop deployment.
    $maker = ConvertTo-MakerName ([string]$cs.Manufacturer)

    $model = ([string]$cs.Model).Trim()
    $machineType = $null
    if ($maker -eq 'Lenovo') {
        # Lenovo puts the machine type (e.g. 21HDS0AB00) in Model and the friendly name in Version.
        $machineType = $model.Substring(0, [Math]::Min(4, $model.Length))
        $version = ([string]$csp.Version).Trim()
        if ($version) { $model = $version }
    }
    if ($maker -eq 'Lenovo') {
        # Lenovo's SystemSKU is a long text (LENOVO_MT_20FR_BU_Think_FM_ThinkPad X1 Yoga 1st), not an ID driver
        # catalogs use: the machine type is the Lenovo ID. Kept as a SKU it became a second catalog row (three
        # Lenovo rows for one model).
        $sku = $null
    }
    if ($maker -eq 'HP' -and $sku) {
        # HP's SystemSKU is the order number; the 4-char baseboard product is what driver catalogs use.
        $product = ([string](Get-CimInstance Win32_BaseBoard).Product).Trim()
        if ($product) { $sku = $product }
    }

    $serial = ([string]$bios.SerialNumber).Trim()
    if (-not $serial) { $serial = ([string]$csp.IdentifyingNumber).Trim() }
    [pscustomobject]@{
        Maker       = $maker
        Model       = $model
        MachineType = $machineType
        Sku         = if ($sku) { ([string]$sku).Trim() } else { $null }
        Serial      = $serial
        IsUefi      = Test-UefiBoot
    }
}

function Test-CatalogIdMatch {
    # Whether a catalog entry's sku or machineType (one value, or several split by commas or semicolons) holds $Value.
    param($List, $Value)
    if (-not "$List".Trim() -or -not "$Value".Trim()) { return $false }
    @("$List" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -contains "$Value".Trim()
}

function Find-DriverCatalogMatch {
    # The most specific catalog entry for a PC, without logging, so the console can re-check reported PCs.
    # Status: Matched, InboxOnly (an entry with no path), Fallback (maker fallback), None.
    param(
        [Parameter(Mandatory)]$Identity,
        [string]$CatalogPath,
        $Catalog   # the parsed catalog, instead of CatalogPath, when checking many PCs
    )
    $catalog = if ($Catalog) { $Catalog } else { Get-Content -Raw -Path $CatalogPath | ConvertFrom-Json }
    $mine = @($catalog.entries | Where-Object { $_.maker -eq $Identity.Maker })

    $by = 'sku'
    # sku and machineType may list several values ("0B0B, 0C1D"): a downloaded pack is one entry for all its IDs.
    $match = $mine | Where-Object { Test-CatalogIdMatch $_.sku $Identity.Sku } | Select-Object -First 1
    if (-not $match) { $by = 'machineType';  $match = $mine | Where-Object { Test-CatalogIdMatch $_.machineType $Identity.MachineType } | Select-Object -First 1 }
    if (-not $match) { $by = 'model';        $match = $mine | Where-Object { $_.model -and $_.model -eq $Identity.Model } | Select-Object -First 1 }
    if (-not $match) { $by = 'modelPattern'; $match = $mine | Where-Object { $_.modelPattern -and $Identity.Model -like $_.modelPattern } | Select-Object -First 1 }

    if ($match) {
        $status = if ($match.path) { 'Matched' } else { 'InboxOnly' }
        return [pscustomobject]@{ Status = $status; MatchedBy = $by; Path = $match.path }
    }
    if ($catalog.fallbacks -and $catalog.fallbacks.PSObject.Properties[$Identity.Maker]) {
        return [pscustomobject]@{ Status = 'Fallback'; MatchedBy = 'fallback'; Path = $catalog.fallbacks.($Identity.Maker) }
    }
    [pscustomobject]@{ Status = 'None'; MatchedBy = $null; Path = $null }
}

function Find-WinPEFallbackPack {
    <#
    .SYNOPSIS
        The folder a maker fallback uses when its own folder is missing: the maker's vendor WinPE pack on the
        stick (Drivers\_WinPE\Dell-WinPE11-A11, HP-WinPE-sp173204), newest first. A maker with no WinPE pack
        (Lenovo) gets the whole Drivers\_WinPE folder: its Intel RST/VMD and NIC drivers match those PCs too, and
        without the RST/VMD driver Windows can't boot from an SSD behind VMD. $null when there are no WinPE drivers.
        .NET calls only: in WinPE the stick may have no PowerShell drive.
    #>
    param([string]$Maker, [Parameter(Mandatory)][string]$WinPEDriverRoot)
    if (-not [IO.Directory]::Exists($WinPEDriverRoot)) { return $null }
    $packs = @([IO.Directory]::GetDirectories($WinPEDriverRoot) | Sort-Object -Descending)
    if ($Maker) {
        $own = $packs | Where-Object { [IO.Path]::GetFileName($_) -like "$Maker-WinPE*" } | Select-Object -First 1
        if ($own) { return $own }
    }
    $hasInf = @([IO.Directory]::GetFiles($WinPEDriverRoot, '*.inf', [IO.SearchOption]::AllDirectories)).Count -gt 0
    if ($hasInf) { return $WinPEDriverRoot.TrimEnd('\', '/') }
    $null
}

function Resolve-DriverPack {
    # Picks the most specific catalog entry for this PC. Returns a full path (a folder, or <folder>.wim on a stick),
    # or $null for inbox drivers only.
    # -Detailed returns the Find-DriverCatalogMatch result with FullPath added (MissingFolder when it is not there).
    param(
        [Parameter(Mandatory)]$Identity,
        [Parameter(Mandatory)][string]$CatalogPath,
        [Parameter(Mandatory)][string]$DriverRoot,
        [string]$WinPEDriverRoot,   # Drivers\_WinPE on the stick: the vendor WinPE packs, used when a maker fallback folder is missing
        [switch]$Detailed
    )
    if (-not $WinPEDriverRoot) { $WinPEDriverRoot = [IO.Path]::Combine($DriverRoot, '_WinPE') }
    $m = Find-DriverCatalogMatch -Identity $Identity -CatalogPath $CatalogPath
    switch ($m.Status) {
        'Matched'   { Write-DeployLog "Driver catalog match: $($m.Path)" }
        'InboxOnly' { Write-DeployLog "Catalog says Windows inbox drivers only for '$($Identity.Model)'" }
        'Fallback'  { Write-DeployLog "No exact driver pack for '$($Identity.Model)'; using maker fallback $($m.Path)" -Level WARN }
        'None'      { Write-DeployLog "No driver pack for $($Identity.Maker) '$($Identity.Model)'; Windows inbox drivers only" -Level WARN }
    }

    $full = $null
    if ($m.Path) {
        $full = Join-Path $DriverRoot ($m.Path -replace '[\\/]', [IO.Path]::DirectorySeparatorChar)
        # A stick carries each pack as one file, <folder>.wim (DriverPackFile.psm1); the deploy unpacks it.
        if (Test-Path -LiteralPath "$full.wim" -PathType Leaf) { $full = "$full.wim" }
        if (-not (Test-Path -LiteralPath $full)) {
            Write-DeployLog "Driver folder missing: $full" -Level WARN
            $full = $null
            if ($m.Status -eq 'Matched') { $m.Status = 'MissingFolder' }
        }
    }
    if ($m.Status -eq 'Fallback' -and -not $full) {
        # No fallback folder: the vendor WinPE packs every stick carries (storage, network) stand in for it.
        $pe = Find-WinPEFallbackPack -Maker $Identity.Maker -WinPEDriverRoot $WinPEDriverRoot
        if ($pe) {
            $full = $pe
            $m.Path = $pe
            # The deploy only warns when DISM can't add all of these: they are made for WinPE, not for this model.
            $m | Add-Member -NotePropertyName WinPEFallback -NotePropertyValue $true -Force
            Write-DeployLog "Using the WinPE storage and network drivers instead: $pe"
        }
    }
    if (-not $Detailed) { return $full }
    $m | Add-Member -NotePropertyName FullPath -NotePropertyValue $full -PassThru
}
