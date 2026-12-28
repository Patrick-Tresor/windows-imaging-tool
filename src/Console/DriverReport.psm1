# Unknown models report: PCs that were deployed without an exact driver pack, read from the dashboard's status
# records (Status\<id>.log, which Deploy-Image.ps1 writes with the driver match), and the vendor pack that would
# fix each model. No UI code here, so it can be tested without Windows.

Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'DriverPacks.psm1') -DisableNameChecking
# Same matching as the deploy, so a model drops off the report as soon as the catalog covers it.
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployCommon.psm1') -Function Find-DriverCatalogMatch, ConvertTo-MakerName
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployStatus.psm1') -Function Get-StatusFolder
# The same cached reader as the Dashboard: a status or check-in file that did not change is not read again.
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'JsonFile.psm1') -Function Get-JsonFileSnapshot, ConvertFrom-IsoTime
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployStatus.psm1') -Function Get-DeployStatusRecords
$script:recordCache = @{}

function Get-DriverReportDir {
    # Where the deployment records are: the dashboard's status folder.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $settings = try { Get-DeploySettings -ContentRoot $ContentRoot } catch { $null }
    Get-StatusFolder -ContentRoot $ContentRoot -Settings $settings
}

function ConvertFrom-AgentCheckInIdentity {
    # A PC's driver catalog IDs from its agent check-in (Status\Agents\<serial>.json: WMI maker and model only), the
    # way the deploy reads them (Get-HardwareIdentity): Dell Inc. -> Dell, Hewlett-Packard -> HP, and a Lenovo's
    # model is its machine type (the first 4 letters of 21HDS0AB00). $null when the maker is not known.
    param([Parameter(Mandatory)]$CheckIn)
    $maker = ConvertTo-MakerName "$($CheckIn.maker)"
    if (-not $maker) { return $null }
    $model = "$($CheckIn.model)".Trim()
    $type = ''
    if ($maker -eq 'Lenovo') { $type = $model.Substring(0, [Math]::Min(4, $model.Length)).ToUpperInvariant(); $model = '' }
    $seen = ConvertFrom-IsoTime $CheckIn.lastSeen -Local
    $ticks = if ($seen) { $seen.ToUniversalTime().Ticks } else { 0 }
    $seen = if ($seen) { $seen.ToString('yyyy-MM-dd HH:mm') } else { '' }
    [pscustomobject]@{
        serial = "$($CheckIn.serial)"; computerName = "$($CheckIn.computerName)"; maker = $maker; model = $model
        sku = ''; machineType = $type; driverStatus = 'Agent'; date = $seen; ticks = $ticks
    }
}

function Get-AgentCheckInRecords {
    # Every agent's check-in (Status\Agents\*.json) as a driver report record. Unreadable files are skipped.
    param([string]$StatusFolder)
    if (-not $StatusFolder) { return }
    foreach ($entry in Get-JsonFileSnapshot -Folder (Join-Path $StatusFolder 'Agents') -Cache $script:recordCache) {
        if ($entry.Record.serial) { ConvertFrom-AgentCheckInIdentity $entry.Record }
    }
}

function Get-DriverReportRecords {
    # One record per deployed PC (its newest deployment), from the status records.
    # Cancelled deployments and records without a driver match are left out. Unreadable files are skipped.
    # PCs that only an agent check-in knows (status record cleared, or imaged before the dashboard) are added from
    # it, so a model with no pack shows before it is reimaged.
    param([Parameter(Mandatory)][string]$ContentRoot, [string]$StatusFolder)
    if (-not $StatusFolder) { $StatusFolder = Get-DriverReportDir $ContentRoot }
    $all = @(
        foreach ($entry in Get-DeployStatusRecords -Folder $StatusFolder -Cache $script:recordCache) {
            $s = $entry.Record
            if (-not $s.PSObject.Properties['driverStatus'] -or -not $s.driverStatus -or $s.state -eq 'Cancelled') { continue }
            $when = ConvertFrom-IsoTime $s.started -Local
            $ticks = if ($when) { $when.ToUniversalTime().Ticks } else { 0 }
            $when = if ($when) { $when.ToString('yyyy-MM-dd HH:mm') } else { '' }
            [pscustomobject]@{
                serial = $s.serial; computerName = $s.computerName; maker = $s.maker; model = $s.model
                sku = $s.sku; machineType = $s.machineType; driverStatus = $s.driverStatus; date = $when; ticks = $ticks
            }
        }
    )
    $known = @{}
    foreach ($r in $all) { if ($r.serial) { $known["$($r.serial)"] = $true } }
    $all += @(Get-AgentCheckInRecords -StatusFolder $StatusFolder | Where-Object { $_ -and -not $known.ContainsKey("$($_.serial)") })
    # Keep the newest row per computer without sorting a collection for each serial.
    $newest = @{}; $anonymous = 0
    foreach ($r in $all) {
        $key = if ($r.serial) { "$($r.serial)" } elseif ($r.computerName) { "name:$($r.computerName)" } else { "unknown:$($anonymous++)" }
        if (-not $newest.ContainsKey($key) -or $r.ticks -gt $newest[$key].ticks) { $newest[$key] = $r }
    }
    foreach ($key in @($newest.Keys | Sort-Object)) { $newest[$key] }
}

function Get-DriverModelGroups {
    # One catalog lookup per hardware identity, even across a fleet of identical PCs.
    param([string]$ContentRoot, [string]$StatusFolder)
    Get-DriverReportRecords -ContentRoot $ContentRoot -StatusFolder $StatusFolder |
        Group-Object -Property maker, model, sku, machineType
}

function Get-UnknownModels {
    <#
    .SYNOPSIS
        Models that got a maker fallback, no drivers, or a missing driver folder, re-checked against the current
        catalog and library, grouped by maker, model and SKU / machine type, most PCs first.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot)
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    $driverRoot = Join-Path $ContentRoot 'Drivers'
    $open = foreach ($group in Get-DriverModelGroups -ContentRoot $ContentRoot) {
        $r = $group.Group[0]
        # Virtual machines need no driver pack (don't show the Microsoft Virtual Machine).
        if (Test-VirtualMachineModel -Maker $r.maker -Model $r.model) { continue }
        $id = [pscustomobject]@{ Maker = $r.maker; Model = $r.model; Sku = $r.sku; MachineType = $r.machineType }
        $m = Find-DriverCatalogMatch -Identity $id -Catalog $catalog
        $now = $m.Status
        if ($now -eq 'Matched' -and -not (Test-Path -LiteralPath (Join-ContentPath $driverRoot $m.Path))) { $now = 'MissingFolder' }
        if ($now -in 'Matched', 'InboxOnly') { continue }   # fixed since that deployment
        $pcs = @($group.Group | Sort-Object date -Descending)
        $first = $pcs[0]
        [pscustomobject]@{
            Maker       = $first.maker
            Model       = $first.model
            Sku         = $first.sku
            MachineType = $first.machineType
            Ids         = (@($first.sku, $first.machineType) | Where-Object { $_ }) -join ' '
            PCs         = $pcs.Count
            Computers   = (@($pcs | ForEach-Object { if ($_.computerName) { $_.computerName } else { $_.serial } }) -join ', ')
            LastSeen    = $first.date
            Drivers     = switch ($now) {
                              'Fallback'      { 'Maker fallback' }
                              'MissingFolder' { 'Folder missing' }
                              default         { 'Inbox only' }
                          }
            Serials     = @($pcs.serial)
        }
    }
    $open | Sort-Object @{ e = 'PCs'; Descending = $true }, Maker, Model
}

function Get-FleetDriverPackPaths {
    <#
    .SYNOPSIS
        The catalog driver pack folders (Drivers\ relative, e.g. Dell\Latitude 5521) that the PCs you have use:
        every PC the dashboard or an agent knows, matched as the deploy would (an exact pack, else its maker's
        fallback). The Media tab checks these packs for a new stick. Empty when no PC is known yet.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [string]$StatusFolder)
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    $paths = foreach ($group in Get-DriverModelGroups -ContentRoot $ContentRoot -StatusFolder $StatusFolder) {
        $r = $group.Group[0]
        $id = [pscustomobject]@{ Maker = $r.maker; Model = $r.model; Sku = $r.sku; MachineType = $r.machineType }
        $m = Find-DriverCatalogMatch -Identity $id -Catalog $catalog
        if ($m.Status -in 'Matched', 'Fallback' -and $m.Path) { ("$($m.Path)" -replace '/', '\').Trim('\') }
    }
    @($paths | Sort-Object -Unique)
}

function Find-VendorPackForModel {
    # The vendor pack for a reported model: by SKU (Dell system ID, HP platform ID), Lenovo machine type, then model
    # name. A library row's SKU and machine type can be lists ("21QD, 21QC"): any of them matches.
    param([Parameter(Mandatory)]$Model, [object[]]$Packs)
    $mine = @($Packs | Where-Object Maker -eq $Model.Maker)
    $split = { param($v) @("$v" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim().ToUpperInvariant() } | Where-Object { $_ }) }
    $skus = @(& $split $Model.Sku)
    $types = @(& $split $Model.MachineType)
    $hit = $null
    if ($skus) { $hit = $mine | Where-Object { @($_.Skus | Where-Object { $_ -in $skus }).Count } | Select-Object -First 1 }
    if (-not $hit -and $types) { $hit = $mine | Where-Object { @($_.MachineTypes | Where-Object { $_ -in $types }).Count } | Select-Object -First 1 }
    if (-not $hit -and $Model.Model) { $hit = $mine | Where-Object { $_.Model -eq "$($Model.Model)".Trim() } | Select-Object -First 1 }
    $hit
}

function Add-UnknownModelPacks {
    <#
    .SYNOPSIS
        Adds Pack (the vendor pack, or $null) and PackText to each unknown model row. Reads each vendor
        catalog once. -CatalogPaths (maker -> XML path) skips the download, for tests and offline use.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Models,
        [hashtable]$CatalogPaths = @{},
        [switch]$Refresh
    )
    $packs = @{}
    $errors = @{}
    foreach ($maker in @($Models.Maker | Select-Object -Unique)) {
        if ($maker -notin 'Dell', 'HP', 'Lenovo') { continue }
        try {
            $packs[$maker] = @(Get-VendorDriverPacks -Maker $maker -CatalogPath $CatalogPaths[$maker] -Refresh:$Refresh)
        } catch { $errors[$maker] = $_.Exception.Message }
    }
    foreach ($m in $Models) {
        $pack = $null
        $text = if ($m.Maker -notin 'Dell', 'HP', 'Lenovo') { "No built-in catalog for $($m.Maker): Windows Update adds its drivers at first boot" }
                elseif ($errors[$m.Maker]) { "Could not read the $($m.Maker) catalog: $($errors[$m.Maker])" }
                else {
                    $pack = Find-VendorPackForModel -Model $m -Packs $packs[$m.Maker]
                    if ($pack) { ('{0} {1} {2}, {3} MB' -f $pack.Model, $pack.Release, $pack.Version, $pack.SizeMB) -replace '\s+', ' ' }
                    else { "Not in the $($m.Maker) catalog" }
                }
        $m | Add-Member -NotePropertyName Pack -NotePropertyValue $pack -Force
        $m | Add-Member -NotePropertyName PackText -NotePropertyValue $text -Force -PassThru
    }
}

function Get-MissingDriverPacks {
    <#
    .SYNOPSIS
        The maker's pack for every Driver Library row whose folder is missing or holds no drivers: when the
        files are missing, the console finds them online and downloads them by itself.
        Reads each Dell, HP and Lenovo catalog once (cached for a day). Returns Packs (one per download link),
        NotFound (rows whose model is not in its maker's catalog, or another maker) and Errors (catalogs that could
        not be read). -Rows: the library rows (tests); by default read from the content root. -UnknownModels
        (Get-UnknownModels): models PCs were deployed with but the library has no pack for get theirs too (they show
        as "Not in library" rows that download by themselves).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [object[]]$Rows, [hashtable]$CatalogPaths = @{}, [object[]]$UnknownModels = @())
    if (-not $PSBoundParameters.ContainsKey('Rows')) { $Rows = @(Get-DriverCatalogRows -ContentRoot $ContentRoot) }
    $want = @(foreach ($r in @($Rows)) {
        if ("$($r.Status)" -notin 'Missing folder', 'No .inf files' -or -not $r.Path) { continue }
        if (Test-VirtualMachineModel -Maker $r.Maker -Model $r.Model) { continue }
        [pscustomobject]@{ Maker = "$($r.Maker)"; Model = "$($r.Model)"; Sku = "$($r.Sku)"; MachineType = "$($r.MachineType)"; Path = "$($r.Path)" }
    })
    # A model whose library row has a missing folder is already in $want through that row.
    $want += @(foreach ($u in @($UnknownModels | Where-Object { $_ -and "$($_.Drivers)" -ne 'Folder missing' })) {
        if (Test-VirtualMachineModel -Maker $u.Maker -Model $u.Model) { continue }
        [pscustomobject]@{ Maker = "$($u.Maker)"; Model = "$($u.Model)"; Sku = "$($u.Sku)"; MachineType = "$($u.MachineType)"; Path = '' }
    })
    # A List, not an ordered hashtable: Windows PowerShell 5.1 kept @($dict.Values) as ONE item, so three packs
    # went to the downloader as a single pack with list properties.
    $packs = [Collections.Generic.List[object]]::new(); $urls = @{}; $notFound = @(); $errors = @()
    # Explicit sources take precedence over vendor lookups. Preserve inbox-only and installed rows.
    $claimed = @{}
    foreach ($group in @(Get-DriverSources -ContentRoot $ContentRoot | Group-Object { "$($_.Maker)`0$($_.Model)" })) {
        $p = $group.Group[0]
        $key = "$($p.Maker)`0$($p.Model)"
        $claimed[$key] = $true
        $rowsForModel = @($Rows | Where-Object { $_.Maker -eq $p.Maker -and $_.Model -eq $p.Model })
        if ($rowsForModel | Where-Object { $_.Status -notin 'Missing folder', 'No .inf files' }) { continue }
        if ($group.Count -ne 1 -or $rowsForModel.Count -gt 1) {
            $errors += "Ambiguous driver sources or catalog rows for $($p.Maker) $($p.Model)"
            continue
        }
        if ($rowsForModel) {
            $p | Add-Member NoteProperty Sku $rowsForModel[0].Sku
            $p | Add-Member NoteProperty MachineType $rowsForModel[0].MachineType
        }
        $packs.Add($p)
    }
    $want = @($want | Where-Object { -not $claimed["$($_.Maker)`0$($_.Model)"] })
    if ($want) {
        foreach ($m in @(Add-UnknownModelPacks -Models $want -CatalogPaths $CatalogPaths)) {
            if ($m.Pack) { if (-not $urls.ContainsKey("$($m.Pack.Url)")) { $urls["$($m.Pack.Url)"] = 1; $packs.Add($m.Pack) } }
            elseif ($m.PackText -like 'Could not read*') { $errors += $m.PackText; $notFound += $m }
            else { $notFound += $m }
        }
    }
    [pscustomobject]@{ Packs = $packs.ToArray(); NotFound = @($notFound); Errors = @($errors | Select-Object -Unique) }
}

function Set-UnknownModelInbox {
    # Marks a model as needing no pack (e.g. a VM): a catalog entry with no folder, so it leaves the report
    # and future deploys use Windows inbox drivers without a warning. Keyed on the most exact value reported.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Model)
    $row = [pscustomobject]@{ Maker = $Model.Maker; Sku = $null; MachineType = $null; Model = $null; ModelPattern = $null; Path = $null }
    if ($Model.Sku) { $row.Sku = $Model.Sku } elseif ($Model.MachineType) { $row.MachineType = $Model.MachineType } else { $row.Model = $Model.Model }
    # First, so it wins over a looser model or pattern entry.
    Save-DriverCatalog -ContentRoot $ContentRoot -Rows @(@($row) + @(Get-DriverCatalogRows -ContentRoot $ContentRoot))
}

Export-ModuleMember -Function Get-DriverReportDir, Get-DriverReportRecords, Get-UnknownModels, Find-VendorPackForModel, Get-MissingDriverPacks,
    ConvertFrom-AgentCheckInIdentity, Get-FleetDriverPackPaths,
    Add-UnknownModelPacks, Set-UnknownModelInbox
