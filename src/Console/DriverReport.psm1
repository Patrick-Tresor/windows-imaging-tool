# Unknown models report: PCs that were deployed without an exact driver pack, read from the dashboard's status
# records (Status\<id>.json, which Deploy-Image.ps1 writes with the driver match), and the vendor pack that would
# fix each model. No UI code here, so it can be tested without Windows.

Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1')
Import-Module (Join-Path $PSScriptRoot 'DriverPacks.psm1')
# Same matching as the deploy, so a model drops off the report as soon as the catalog covers it.
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployCommon.psm1') -Function Find-DriverCatalogMatch, ConvertTo-CatalogIdentity
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployStatus.psm1') -Function Get-StatusFolder
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'AnswerFile.psm1') -Function Get-ComputerNameExample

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
    $raw = "$($CheckIn.maker)".Trim()
    $maker = switch -Wildcard ($raw) { 'Dell*' { 'Dell' } 'HP' { 'HP' } 'Hewlett*' { 'HP' } 'LENOVO' { 'Lenovo' } default { $raw } }
    if (-not $maker) { return $null }
    $model = "$($CheckIn.model)".Trim()
    $type = ''
    if ($maker -eq 'Lenovo') { $type = $model.Substring(0, [Math]::Min(4, $model.Length)).ToUpperInvariant(); $model = '' }
    $seen = try { ([datetime]$CheckIn.lastSeen).ToString('yyyy-MM-dd HH:mm') } catch { '' }
    [pscustomobject]@{
        serial = "$($CheckIn.serial)"; computerName = "$($CheckIn.computerName)"; maker = $maker; model = $model
        sku = ''; machineType = $type; driverStatus = 'Agent'; date = $seen
    }
}

function Get-AgentCheckInRecords {
    # Every agent's check-in (Status\Agents\*.json) as a driver report record. Unreadable files are skipped.
    param([string]$StatusFolder)
    if (-not $StatusFolder) { return }
    foreach ($f in Get-ChildItem -Path (Join-Path $StatusFolder 'Agents') -Filter *.json -File -ErrorAction SilentlyContinue) {
        try { $c = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json } catch { continue }
        if ($c.serial) { ConvertFrom-AgentCheckInIdentity $c }
    }
}

function Get-DriverReportRecords {
    # One record per deployed PC (its newest deployment), from the status records. Older tool versions wrote
    # Reports\Drivers\<serial>.json instead; those are still read, and a newer status record of the same PC wins.
    # Cancelled deployments and records without a driver match are left out. Unreadable files are skipped.
    # PCs that only an agent check-in knows (status record cleared, or imaged before the dashboard) are added from
    # it, so a model with no pack shows before it is reimaged.
    param([Parameter(Mandatory)][string]$ContentRoot, [string]$StatusFolder)
    if (-not $StatusFolder) { $StatusFolder = Get-DriverReportDir $ContentRoot }
    $all = @(
        foreach ($f in Get-ChildItem -Path $StatusFolder -Filter *.json -File -ErrorAction SilentlyContinue) {
            try { $s = Get-Content -Raw $f.FullName | ConvertFrom-Json } catch { Write-Warning "Skipping $($f.Name): $($_.Exception.Message)"; continue }
            if (-not $s.PSObject.Properties['driverStatus'] -or -not $s.driverStatus -or $s.state -eq 'Cancelled') { continue }
            $when = try { ([datetime]$s.started).ToString('yyyy-MM-dd HH:mm') } catch { '' }
            [pscustomobject]@{
                serial = $s.serial; computerName = $s.computerName; maker = $s.maker; model = $s.model
                sku = $s.sku; machineType = $s.machineType; driverStatus = $s.driverStatus; date = $when
            }
        }
        foreach ($f in Get-ChildItem -Path (Join-ContentPath $ContentRoot 'Reports\Drivers') -Filter *.json -File -ErrorAction SilentlyContinue) {
            try { Get-Content -Raw $f.FullName | ConvertFrom-Json } catch { Write-Warning "Skipping $($f.Name): $($_.Exception.Message)" }
        }
    )
    $known = @{}
    foreach ($r in $all) { if ($r.serial) { $known["$($r.serial)"] = $true } }
    $all += @(Get-AgentCheckInRecords -StatusFolder $StatusFolder | Where-Object { $_ -and -not $known.ContainsKey("$($_.serial)") })
    $all | Group-Object { if ($_.serial) { "$($_.serial)" } else { "$($_.maker)|$($_.model)" } } |
        ForEach-Object { $_.Group | Sort-Object date -Descending | Select-Object -First 1 } |
        # Older deploys reported a Lenovo's SystemSKU text as its SKU: use its machine type, as the catalog does.
        ForEach-Object { ConvertTo-CatalogIdentity $_ }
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
    $open = foreach ($r in Get-DriverReportRecords -ContentRoot $ContentRoot) {
        # Virtual machines need no driver pack (Patrick, 2026-12-05: don't show the Microsoft Virtual Machine).
        if (Test-VirtualMachineModel -Maker $r.maker -Model $r.model) { continue }
        $id = [pscustomobject]@{ Maker = $r.maker; Model = $r.model; Sku = $r.sku; MachineType = $r.machineType }
        $m = Find-DriverCatalogMatch -Identity $id -Catalog $catalog
        $now = $m.Status
        if ($now -eq 'Matched' -and -not (Test-Path (Join-ContentPath $driverRoot $m.Path))) { $now = 'MissingFolder' }
        if ($now -in 'Matched', 'InboxOnly') { continue }   # fixed since that deployment
        $r | Add-Member -NotePropertyName CurrentStatus -NotePropertyValue $now -Force -PassThru
    }

    $open | Group-Object { "$($_.maker)|$($_.model)|$($_.sku)|$($_.machineType)" } | ForEach-Object {
        $pcs = @($_.Group | Sort-Object date -Descending)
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
            Drivers     = switch ($first.CurrentStatus) {
                              'Fallback'      { 'Maker fallback' }
                              'MissingFolder' { 'Folder missing' }
                              default         { 'Inbox only' }
                          }
            Serials     = @($pcs.serial)
        }
    } | Sort-Object @{ e = 'PCs'; Descending = $true }, Maker, Model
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
    $paths = foreach ($r in @(Get-DriverReportRecords -ContentRoot $ContentRoot -StatusFolder $StatusFolder)) {
        $id = [pscustomobject]@{ Maker = $r.maker; Model = $r.model; Sku = $r.sku; MachineType = $r.machineType }
        $m = Find-DriverCatalogMatch -Identity $id -Catalog $catalog
        if ($m.Status -in 'Matched', 'Fallback' -and $m.Path) { ("$($m.Path)" -replace '/', '\').Trim('\') }
    }
    @($paths | Sort-Object -Unique)
}

function Test-VirtualMachineModel {
    # True for a virtual machine's maker/model (Hyper-V "Microsoft Corporation Virtual Machine", VMware, VirtualBox,
    # KVM, QEMU): it needs no driver pack.
    param([string]$Maker, [string]$Model)
    "$Maker $Model" -match '(?i)Virtual Machine|VMware|VirtualBox|\bKVM\b|QEMU'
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
        $text = if ($m.Maker -notin 'Dell', 'HP', 'Lenovo') { "No vendor catalog for $($m.Maker); import a pack by hand" }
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
        The maker's pack for every Driver Library row whose folder is missing or holds no drivers (Patrick,
        2026-12-05: when the files are missing, the console finds them online and downloads them by itself).
        Reads each Dell, HP and Lenovo catalog once (cached for a day). Returns Packs (one per download link),
        NotFound (rows whose model is not in its maker's catalog, or another maker) and Errors (catalogs that could
        not be read). -Rows: the library rows (tests); by default read from the content root. -UnknownModels
        (Get-UnknownModels): models PCs were deployed with but the library has no pack for get theirs too (Patrick,
        2026-12-06: the Unknown models panel became "Not in library" rows that download by themselves).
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
    # went to the downloader as a single pack with list properties (2026-12-05).
    $packs = [Collections.Generic.List[object]]::new(); $urls = @{}; $notFound = @(); $errors = @()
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

function Get-DeployPreviewModels {
    <#
    .SYNOPSIS
        Answer Files tab, Preview a deploy: the models to pick from, one per driver catalog entry, then one
        "other model" per maker (its fallback pack, or inbox drivers), as { Label, Identity = { Maker, Model, Sku,
        MachineType } } in the shape Get-HardwareIdentity gives the deploy.
    #>
    param([Parameter(Mandatory)]$Catalog)
    $rows = @(foreach ($e in @($Catalog.entries)) {
        if (-not $e -or -not $e.maker) { continue }
        $model = if ($e.model) { "$($e.model)" } elseif ($e.modelPattern) { "$($e.modelPattern)" } else { '' }
        $ids = @(@("$($e.sku)", "$($e.machineType)") | Where-Object { $_.Trim() })
        $first = { param($v) @("$v" -split '\s*[,;]\s*' | Where-Object { $_ })[0] }
        [pscustomobject]@{
            Label    = ((@("$($e.maker)", $model) | Where-Object { $_ }) -join ' ') + $(if ($ids) { " ($($ids -join ', '))" })
            Identity = [pscustomobject]@{ Maker = "$($e.maker)"; Model = $model; Sku = (& $first $e.sku); MachineType = (& $first $e.machineType) }
        }
    })
    $makers = @(@($Catalog.entries | ForEach-Object { "$($_.maker)" }) + @(if ($Catalog.fallbacks) { $Catalog.fallbacks.PSObject.Properties | ForEach-Object Name }) + @('Dell', 'HP', 'Lenovo') |
        Where-Object { $_ } | Sort-Object -Unique)
    $others = @(foreach ($m in $makers) {
        [pscustomobject]@{ Label = "Another $m model (not in the catalog)"; Identity = [pscustomobject]@{ Maker = $m; Model = 'Other model'; Sku = $null; MachineType = $null } }
    })
    @(@($rows | Sort-Object Label) + $others)
}

function Get-DeployPreview {
    <#
    .SYNOPSIS
        What a deploy of -Answer (Read-AnswerFile) would do on a PC with -Identity, before deploying: the image, the
        driver pack the catalog picks (same match as the deploy), the language packs, applications, tasks by phase,
        the computer name and the join. Lines of text; anything that would fail or be skipped starts with "Problem:".
    #>
    param(
        [Parameter(Mandatory)]$Answer,
        [Parameter(Mandatory)]$Identity,
        [Parameter(Mandatory)]$Catalog,
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$Serial = 'SERIAL123'
    )
    $a = $Answer
    $exists = { param([string]$Rel) $p = [IO.Path]::Combine($ContentRoot, ($Rel -replace '[\\/]', [IO.Path]::DirectorySeparatorChar)); [IO.Directory]::Exists($p) -or [IO.File]::Exists($p) }
    $lines = @("Answer file $($a.Name) on a $($Identity.Maker) $($Identity.Model)", '')

    $img = "Image: $($a.ImageFile)$(if ($a.ImageIndex -gt 1) { " (index $($a.ImageIndex))" })$(if ($a.ImageVersion) { ", version $($a.ImageVersion)" } else { ', the current version' })"
    $lines += $img
    if ($a.ImageFile -and -not ($a.ImageFile -match '^[A-Za-z]:|^\\\\') -and -not (& $exists $a.ImageFile)) { $lines += "  Problem: $($a.ImageFile) is not in the content root." }

    $m = Find-DriverCatalogMatch -Identity $Identity -Catalog $Catalog
    $root = if ($a.DriverRoot) { "$($a.DriverRoot)" } else { 'Drivers' }
    $lines += switch ($m.Status) {
        'Matched'   { "Driver pack: $root\$($m.Path) (matched by $($m.MatchedBy))" }
        'InboxOnly' { 'Driver pack: none, the catalog says Windows inbox drivers only for this model' }
        'Fallback'  { "Driver pack: no exact pack, so the $($Identity.Maker) fallback $root\$($m.Path)" }
        default     { 'Driver pack: none for this model, Windows inbox drivers only' }
    }
    if ($m.Path -and -not (& $exists "$root\$($m.Path)")) {
        $lines += $(if ($m.Status -eq 'Fallback') { "  Note: $root\$($m.Path) is not there; the WinPE storage and network drivers are used instead." }
                    else { "  Problem: $root\$($m.Path) is not in the content root, so the PC would get inbox drivers only." })
    }

    $langs = @($(if ($a.PSObject.Properties['LanguagePacks']) { $a.LanguagePacks }) | Where-Object { $_ })
    if ($langs) {
        $lines += "Languages added: $($langs -join ', ')"
        foreach ($l in $langs) { if (-not (& $exists "LanguagePacks\$l")) { $lines += "  Problem: LanguagePacks\$l is not there, so $l is skipped." } }
    }

    $apps = @($a.Applications | Where-Object { $_ })
    $lines += ''
    $lines += "Applications at first boot ($($apps.Count)):"
    if (-not $apps) { $lines += '  none (the deploy wizard can still add some)' }
    $appRoot = if ($a.AppLocation) { "$($a.AppLocation)" } else { 'Applications' }
    foreach ($app in $apps) { $lines += "  $app$(if (-not (& $exists "$appRoot\$app")) { '  Problem: not in the application library' })" }

    $tasks = @($a.Tasks | Where-Object { $_ })
    $lines += ''
    $lines += "Tasks ($($tasks.Count)):"
    if (-not $tasks) { $lines += '  none' }
    $taskRoot = if ($a.PSObject.Properties['TaskLocation'] -and $a.TaskLocation) { "$($a.TaskLocation)" } else { 'Tasks' }
    foreach ($phase in 'POSTIMAGE', 'FIRSTBOOT', 'FIRSTLOGON') {
        foreach ($t in @($tasks | Where-Object { $_.Phase -eq $phase })) {
            $what = if ($t.Script) { "$($t.Script)$(if ($t.Command) { " $($t.Command)" })" } else { $t.Command }
            $lines += "  $phase  $what$(if ($t.Script -and -not (& $exists "$taskRoot\$($t.Script)")) { '  Problem: not in the task library' })"
        }
    }

    $lines += ''
    $name = Get-ComputerNameExample -Answer $a -WmiValue $Serial -Serial $Serial
    $lines += "Computer name: $($name.Name) (for serial $Serial, $($a.NamingMode) naming)"
    foreach ($n in @($name.Notes)) { $lines += "  $n" }
    $lines += if ($a.Membership -eq 'Domain') { "Joins $($a.Domain)$(if ($a.OrganizationalUnit) { " in $($a.OrganizationalUnit)" })" } else { "Workgroup $($a.Workgroup)" }
    $lines += "BitLocker: $(if ($a.BitLocker -and $a.BitLocker.Enabled) { 'turned on at first boot' } else { 'off' })"
    $lines
}

Export-ModuleMember -Function Get-DriverReportDir, Get-DriverReportRecords, Get-UnknownModels, Find-VendorPackForModel, Test-VirtualMachineModel, Get-MissingDriverPacks,
    ConvertFrom-AgentCheckInIdentity, Get-FleetDriverPackPaths,
    Add-UnknownModelPacks, Set-UnknownModelInbox, Get-DeployPreviewModels, Get-DeployPreview
