# Part of DeployCommon.psm1: the PC's maker and model, and the driver pack the catalog has for it. Dot-sourced into
# the module, so it shares its scope; its functions are exported there. Runs in WinPE (PowerShell 5.1).

function ConvertTo-MakerName {
    # The short maker name the driver catalog and every screen use: Dell Inc. -> Dell, Hewlett-Packard -> HP,
    # LENOVO -> Lenovo; any other maker as WMI gives it.
    param([string]$Manufacturer)
    $m = "$Manufacturer".Trim()
    switch -Regex ($m) {
        '^Dell(?:\s|$)' { 'Dell' }
        '^HP(?: Inc\.?)?$' { 'HP' }
        '^Hewlett[- ]Packard(?:\s|$)' { 'HP' }
        '^Lenovo$' { 'Lenovo' }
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

    if (-not $maker) { $maker = ConvertTo-MakerName ([string]$csp.Vendor) }
    $model = ([string]$cs.Model).Trim()
    if (-not $model) { $model = ([string]$csp.Name).Trim() }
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
    if ($Identity.Maker -and $catalog.fallbacks -and $catalog.fallbacks.PSObject.Properties[$Identity.Maker]) {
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
    param([string]$Maker, [Parameter(Mandatory)][string]$WinPEDriverRoot, [switch]$MakerOnly)
    if (-not [IO.Directory]::Exists($WinPEDriverRoot)) { return $null }
    $packs = @([IO.Directory]::GetDirectories($WinPEDriverRoot) | Sort-Object -Descending)
    if ($Maker) {
        $own = $packs | Where-Object { [IO.Path]::GetFileName($_).StartsWith("$Maker-WinPE", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($own) { return $own }
    }
    if ($MakerOnly) { return $null }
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
    if ($m.Status -in 'Fallback', 'None' -and -not $full) {
        # Without a configured fallback, only use a WinPE folder explicitly named for this maker.
        $pe = Find-WinPEFallbackPack -Maker $Identity.Maker -WinPEDriverRoot $WinPEDriverRoot -MakerOnly:($m.Status -eq 'None')
        if ($pe) {
            $m.Status = 'Fallback'
            $m.MatchedBy = 'fallback'
            $full = $pe
            $m.Path = $pe
            # The deploy only warns when DISM can't add all of these: they are made for WinPE, not for this model.
            $m | Add-Member -NotePropertyName WinPEFallback -NotePropertyValue $true -Force
            Write-DeployLog "Using the WinPE storage and network drivers instead: $pe"
        } elseif ($m.Status -eq 'None' -and [IO.Directory]::Exists($WinPEDriverRoot) -and
                  [IO.Directory]::GetFiles($WinPEDriverRoot, '*.inf', [IO.SearchOption]::AllDirectories).Count) {
            # Any other maker (Acer, ASUS, Microsoft, Fujitsu...): WinPE may have found this PC's disk with one of the
            # stick's WinPE drivers (Intel RST/VMD). Windows needs that same driver or it can't boot from the disk, so
            # the deploy adds the WinPE drivers made for a device this PC has, and only those (MatchingOnly).
            $m.Status = 'Fallback'
            $m.MatchedBy = 'fallback'
            $full = $WinPEDriverRoot.TrimEnd('\', '/')
            $m.Path = $full
            $m | Add-Member -NotePropertyName WinPEFallback -NotePropertyValue $true -Force
            $m | Add-Member -NotePropertyName MatchingOnly -NotePropertyValue $true -Force
            Write-DeployLog "No driver pack for $($Identity.Maker) '$($Identity.Model)': adding only the WinPE drivers that match this PC's hardware; Windows Update adds the rest at first boot"
        }
    }
    if ($m.Status -eq 'None') { Write-DeployLog "No driver pack for $($Identity.Maker) '$($Identity.Model)'; Windows inbox drivers only" -Level WARN }
    if (-not $Detailed) { return $full }
    $m | Add-Member -NotePropertyName FullPath -NotePropertyValue $full -PassThru
}

function Copy-MatchingDrivers {
    <#
    .SYNOPSIS
        Copies into $Destination only the drivers of $Source made for a device this PC has (one of the .inf's IDs is
        in $DeviceIds): each such .inf's folder, then every other .inf in the copy is deleted so DISM /Recurse adds
        only the matching ones. Returns how many .inf files were kept (0: nothing copied). For the WinPE drivers a PC
        with no driver pack gets. .NET calls only: in WinPE the stick may have no PowerShell drive.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][AllowEmptyCollection()]$DeviceIds)
    $src = [IO.Path]::GetFullPath($Source).TrimEnd('\', '/')
    $keep = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($inf in [IO.Directory]::GetFiles($src, '*.inf', [IO.SearchOption]::AllDirectories)) {
        $read = try { Get-InfHardwareIds -Path $inf } catch { $null }
        if (-not $read) { continue }
        foreach ($id in @($read.Ids)) { if ($DeviceIds.Contains($id)) { [void]$keep.Add($inf.Substring($src.Length + 1)); break } }
    }
    if ($keep.Count -eq 0) { return 0 }
    $sep = [IO.Path]::DirectorySeparatorChar
    $dirs = @($keep | ForEach-Object { [IO.Path]::GetDirectoryName($_) } | Sort-Object -Unique)
    # A folder inside one already copied comes with it.
    $dirs = @($dirs | Where-Object { $d = $_; -not @($dirs | Where-Object { $_ -ne $d -and ($_ -eq '' -or $d.StartsWith("$_$sep", [StringComparison]::OrdinalIgnoreCase)) }).Count })
    foreach ($rel in $dirs) {
        $from = if ($rel) { [IO.Path]::Combine($src, $rel) } else { $src }
        foreach ($file in [IO.Directory]::GetFiles($from, '*', [IO.SearchOption]::AllDirectories)) {
            $relFile = $file.Substring($src.Length + 1)
            if ($relFile -like '*.inf' -and -not $keep.Contains($relFile)) { continue }
            $to = [IO.Path]::Combine($Destination, $relFile)
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to))
            [IO.File]::Copy($file, $to, $true)
        }
    }
    $keep.Count
}

# Driver classes kept whatever WinPE sees (Test-InfForOtherHardware): devices the BIOS or an empty port can hide.
$script:KeepDriverClasses = 'Net', 'USB', 'SDHost', 'Bluetooth', 'Modem', 'Ports'

function Get-InfHardwareIds {
    <#
    .SYNOPSIS
        The device IDs an .inf installs on, read from its [Manufacturer] model sections:
        @{ Ids = 'PCI\VEN_8086&DEV_A0E8', ...; Unknown = $true when an ID can't be read (a %string%, no models);
           Class = its [Version] Class; Thunderbolt = $true when it names Thunderbolt or USB4 anywhere }.
        .NET reads only: in WinPE the driver folder may have no PowerShell drive.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $sections = @{}
    $current = $null
    $thunderbolt = $false
    $reader = [IO.StreamReader]::new($Path, [Text.Encoding]::UTF8, $true)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $semi = $line.IndexOf(';')
            if ($semi -ge 0 -and $line.Substring(0, $semi).Split('"').Count % 2 -eq 1) { $line = $line.Substring(0, $semi) }
            $line = $line.Trim()
            if (-not $line) { continue }
            if (-not $thunderbolt -and $line -match '(?i)thunderbolt|usb4') { $thunderbolt = $true }
            if ($line -match '^\[(.+)\]$') {
                $current = $Matches[1].Trim().ToLowerInvariant()
                if (-not $sections.ContainsKey($current)) { $sections[$current] = [Collections.Generic.List[string]]::new() }
                continue
            }
            if ($current) { $sections[$current].Add($line) }
        }
    } finally { $reader.Dispose() }

    $ids = [Collections.Generic.List[string]]::new()
    $unknown = $false
    $class = ''
    if ($sections.ContainsKey('version')) {
        foreach ($entry in $sections['version']) { if ($entry -match '^(?i)class\s*=\s*"?([^"\s]+)') { $class = $Matches[1] } }
    }
    if (-not $sections.ContainsKey('manufacturer')) { return @{ Ids = @(); Unknown = $true; Class = $class; Thunderbolt = $thunderbolt } }
    $models = [Collections.Generic.HashSet[string]]::new()
    foreach ($entry in $sections['manufacturer']) {
        $eq = $entry.IndexOf('=')
        if ($eq -lt 0) { continue }
        $parts = @($entry.Substring($eq + 1).Split(',') | ForEach-Object { $_.Trim().Trim('"').ToLowerInvariant() })
        if (-not $parts[0]) { continue }
        [void]$models.Add($parts[0])
        foreach ($decoration in @($parts | Select-Object -Skip 1)) { if ($decoration) { [void]$models.Add("$($parts[0]).$decoration") } }
    }
    $found = $false
    foreach ($name in $sections.Keys) {
        $isModel = $models.Contains($name) -or @($models | Where-Object { $name.StartsWith("$_.") }).Count -gt 0
        if (-not $isModel) { continue }
        $found = $true
        foreach ($entry in $sections[$name]) {
            $eq = $entry.IndexOf('=')
            if ($eq -lt 0) { continue }
            foreach ($token in @($entry.Substring($eq + 1).Split(',') | Select-Object -Skip 1)) {
                $id = $token.Trim().Trim('"')
                if (-not $id) { continue }
                if ($id.Contains('%')) { $unknown = $true; continue }
                $ids.Add($id.ToUpperInvariant())
            }
        }
    }
    if (-not $found -or $ids.Count -eq 0) { $unknown = $true }
    @{ Ids = @($ids); Unknown = $unknown; Class = $class; Thunderbolt = $thunderbolt }
}

function Get-PCDeviceIds {
    # Every hardware and compatible ID of the devices this PC shows, upper case. Empty when WMI can't tell.
    $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($dev in @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue)) {
        foreach ($id in @($dev.HardwareID) + @($dev.CompatibleID)) { if ($id) { [void]$set.Add("$id") } }
    }
    ,$set
}

function Test-InfForOtherHardware {
    <#
    .SYNOPSIS
        $true when an .inf is only for PCI or ACPI devices and none of them is in this PC. WinPE sees every PCI and
        ACPI device, so such a driver can never be used here. Drivers for devices that appear only once Windows runs
        a parent driver (audio codecs, touchpads, sensors, software components: HDAUDIO\, HID\, SWC\, ...) are
        always kept, as is any .inf whose IDs can't all be read.
        Also always kept: hardware WinPE may not see although the PC has it. Network cards and SD readers can be
        turned off in the BIOS, and USB/Thunderbolt controllers (Dell's Thunderbolt controller) often appear only
        once something is plugged into the port.
    #>
    param([Parameter(Mandatory)]$Inf, [Parameter(Mandatory)][AllowEmptyCollection()]$DeviceIds)
    if ($Inf.Unknown -or @($Inf.Ids).Count -eq 0) { return $false }
    if ($Inf.Thunderbolt -or "$($Inf.Class)" -in $script:KeepDriverClasses) { return $false }
    foreach ($id in $Inf.Ids) {
        if ($id -notlike 'PCI\*' -and $id -notlike 'ACPI\*') { return $false }
        if ($DeviceIds.Contains($id)) { return $false }
    }
    $true
}

function Remove-OtherHardwareInfs {
    <#
    .SYNOPSIS
        Deletes from a staged driver folder (our own copy, never the stick or the share) the .inf files for
        hardware this PC doesn't have, so DISM /Add-Driver /Recurse only adds what the PC needs. The driver files
        stay; DISM only looks for .inf files. Returns @{ Total; Removed }. Nothing is removed when WMI shows no
        device or when every .inf would go: then the whole pack is added as before.
    #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][AllowEmptyCollection()]$DeviceIds)
    $infs = @([IO.Directory]::GetFiles($Root, '*.inf', [IO.SearchOption]::AllDirectories))
    $result = @{ Total = $infs.Count; Removed = 0 }
    if ($DeviceIds.Count -eq 0 -or $infs.Count -eq 0) { return $result }
    $drop = @(foreach ($inf in $infs) {
        $read = try { Get-InfHardwareIds -Path $inf } catch { @{ Ids = @(); Unknown = $true } }
        if (Test-InfForOtherHardware -Inf $read -DeviceIds $DeviceIds) { $inf }
    })
    if ($drop.Count -ge $infs.Count) { return $result }
    foreach ($inf in $drop) { [IO.File]::Delete($inf); $result.Removed++ }
    $result
}
