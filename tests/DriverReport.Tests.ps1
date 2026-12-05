# Plain-PowerShell tests for the unknown models report: what the deploy records, how the console groups and
# re-checks it, and how it finds the vendor pack. Run: pwsh -File tests/DriverReport.Tests.ps1. No network.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/Console/DriverPacks.psm1') -Force
Import-Module (Join-Path $repo 'src/Console/DriverReport.psm1') -Force
$common = Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force -PassThru
Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Force
$fixtures = Join-Path $PSScriptRoot 'fixtures/driverpacks'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

function New-Pc($Maker, $Model, $Sku, $MachineType, $Serial) {
    [pscustomobject]@{ Maker = $Maker; Model = $Model; Sku = $Sku; MachineType = $MachineType; Serial = $Serial }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("driverreport-test-" + [guid]::NewGuid())
Set-DeployLogPath -Path (Join-Path $root 'test.log')
try {
    Initialize-ContentRoot -Path $root
    Copy-Item (Join-Path $PSScriptRoot 'fixtures/driver-catalog-sample.json') (Join-Path $root 'config/driver-catalog.json') -Force   # the old example rows
    $catalog = Join-Path $root 'config/driver-catalog.json'
    $drivers = Join-Path $root 'Drivers'
    New-Item -ItemType Directory -Path (Join-Path $drivers 'Dell/Latitude 5440') -Force | Out-Null

    # What the deploy decides, per kind of PC.
    $deploy = {
        param($Pc, $Name)
        $m = Resolve-DriverPack -Identity $Pc -CatalogPath $catalog -DriverRoot $drivers -Detailed 6>$null
        # The deploy keeps the driver match in the dashboard's status record; that is what the report reads.
        Start-DeployStatus -Folder (Join-Path $root 'Status') -Identity $Pc -LogPath @() | Out-Null
        Set-DeployStatus -Fields @{ computerName = "$Name"; driverStatus = "$($m.Status)" }
        Set-DeployStatus -State Succeeded
        $m
    }
    $ok      = & $deploy (New-Pc Dell 'Latitude 5440' '0B0B' $null 'SN-OK') 'PC-OK'
    $fb1     = & $deploy (New-Pc Dell 'Latitude 5540' '0B0C' $null 'SN-1') 'PC-1'
    $fb2     = & $deploy (New-Pc Dell 'Latitude 5540' '0B0C' $null 'SN-2') 'PC-2'
    $missing = & $deploy (New-Pc HP 'HP EliteBook 840 14 inch G9 Notebook PC' '8A86' $null 'SN-HP') 'PC-HP'
    $none    = & $deploy (New-Pc 'Acme' 'Box 1' $null $null 'To be filled by O.E.M.') $null
    $vm      = & $deploy (New-Pc 'Microsoft Corporation' 'Virtual Machine' $null $null 'SN-VM') 'PC-VM'

    Assert-Equal "$($ok.Status) $($ok.MatchedBy) $([bool]$ok.FullPath)" 'Matched sku True' 'deploy: exact match by SKU'
    Assert-Equal "$($fb1.Status) $([bool]$fb1.FullPath)" 'Fallback False' 'deploy: maker fallback (folder not there either)'
    Assert-Equal "$($missing.Status) $($missing.FullPath)" 'MissingFolder ' 'deploy: matched entry with no folder'
    Assert-Equal "$($none.Status)" 'None' 'deploy: unknown maker'
    Assert-Equal "$($vm.Status)" 'InboxOnly' 'deploy: entry with no path is inbox only, not a miss'
    $pack = Resolve-DriverPack -Identity (New-Pc Dell 'Latitude 5440' '0B0B' $null 'x') -CatalogPath $catalog -DriverRoot $drivers 6>$null
    Assert-Equal ([IO.Path]::GetFileName($pack)) 'Latitude 5440' 'deploy: without -Detailed it still returns the folder'

    # A maker fallback with no folder uses the vendor WinPE packs on the stick (Drivers\_WinPE).
    $pe = Join-Path $root 'WinPEDrivers'
    foreach ($d in 'Dell-WinPE11-A11/x64/network', 'HP-WinPE-sp173204/storage') {
        New-Item -ItemType Directory -Path (Join-Path $pe $d) -Force | Out-Null
        Set-Content (Join-Path (Join-Path $pe $d) 'drv.inf') 'inf'
    }
    $dellPc = New-Pc Dell 'Latitude 9999' 'FFF1' $null 'SN-D'
    $m = Resolve-DriverPack -Identity $dellPc -CatalogPath $catalog -DriverRoot $drivers -WinPEDriverRoot $pe -Detailed 6>$null
    Assert-Equal "$($m.Status) $([IO.Path]::GetFileName($m.FullPath))" 'Fallback Dell-WinPE11-A11' 'fallback folder missing: Dell WinPE pack instead'
    Assert-Equal "$($m.WinPEFallback)" 'True' 'the WinPE pack fallback is marked, so a DISM error on it only warns'
    $m = Resolve-DriverPack -Identity (New-Pc HP 'HP ProBook 999' '9999' $null 'SN-H') -CatalogPath $catalog -DriverRoot $drivers -WinPEDriverRoot $pe -Detailed 6>$null
    Assert-Equal "$($m.Status) $([IO.Path]::GetFileName($m.FullPath))" 'Fallback HP-WinPE-sp173204' 'fallback folder missing: HP WinPE pack instead'
    $m = Resolve-DriverPack -Identity (New-Pc Lenovo 'ThinkPad X1 Yoga' $null '20FQ' 'SN-L') -CatalogPath $catalog -DriverRoot $drivers -WinPEDriverRoot $pe -Detailed 6>$null
    Assert-Equal "$($m.Status) $($m.FullPath -eq $pe)" 'Fallback True' 'fallback folder missing, no Lenovo pack: all WinPE drivers'
    $m = Resolve-DriverPack -Identity $dellPc -CatalogPath $catalog -DriverRoot $drivers -WinPEDriverRoot (Join-Path $root 'none') -Detailed 6>$null
    Assert-Equal "$($m.Status) $([bool]$m.FullPath)" 'Fallback False' 'fallback folder missing, no WinPE drivers: inbox only'
    Assert-Equal ([bool]$m.PSObject.Properties['WinPEFallback']) $false 'inbox only is not marked as the WinPE fallback'
    $m = Resolve-DriverPack -Identity (New-Pc HP 'HP EliteBook 840 14 inch G9 Notebook PC' '8A86' $null 'x') -CatalogPath $catalog -DriverRoot $drivers -WinPEDriverRoot $pe -Detailed 6>$null
    Assert-Equal "$($m.Status) $([bool]$m.FullPath)" 'MissingFolder False' 'a listed model with no folder does not get the WinPE pack'
    Assert-Equal ([bool]$m.PSObject.Properties['WinPEFallback']) $false 'a listed pack is not marked as the WinPE fallback'
    Remove-Item -Recurse -Force $pe

    $reports = Get-DriverReportDir $root
    Assert-Equal ([IO.Path]::GetFileName($reports)) 'Status' 'the records are the status records'
    Assert-Equal (@(Get-DriverReportRecords -ContentRoot $root).Count) 6 'one record per PC'
    $r = Get-DriverReportRecords -ContentRoot $root | Where-Object serial -eq 'SN-1'
    Assert-Equal "$($r.computerName)|$($r.driverStatus)|$($r.sku)|$($r.date -match '^\d{4}-\d\d-\d\d \d\d:\d\d$')" 'PC-1|Fallback|0B0C|True' 'record fields'
    $s = Get-Content -Raw (Join-Path $reports 'SN-1.json') | ConvertFrom-Json
    Assert-Equal "$($s.sku)|$($s.machineType)|$($s.driverStatus)" '0B0C||Fallback' 'the status record holds the SKU and the driver match'

    # A cancelled deployment and one stopped before the driver match are left out.
    Start-DeployStatus -Folder $reports -Identity (New-Pc Dell 'Latitude 7777' '0777' $null 'SN-C') -LogPath @() | Out-Null
    Set-DeployStatus -Fields @{ driverStatus = 'None' } -State Cancelled
    Start-DeployStatus -Folder $reports -Identity (New-Pc Dell 'Latitude 8888' '0888' $null 'SN-E') -LogPath @() | Out-Null
    Set-DeployStatus -Message 'disk not found' -State Failed
    Assert-Equal (@(Get-DriverReportRecords -ContentRoot $root).Count) 6 'cancelled and early failures are left out'

    # Old Reports\Drivers files are still read; a newer status record of the same PC wins.
    $old = Join-Path $root 'Reports/Drivers'
    New-Item -ItemType Directory -Path $old -Force | Out-Null
    @{ serial = 'SN-OLD'; computerName = 'PC-OLD'; maker = 'Dell'; model = 'Latitude 5540'; sku = '0B0C'; driverStatus = 'Fallback'; date = '2026-01-01 10:00' } |
        ConvertTo-Json | Set-Content (Join-Path $old 'SN-OLD.json')
    @{ serial = 'SN-1'; computerName = 'PC-1-OLD'; maker = 'Dell'; model = 'Latitude 5540'; sku = '0B0C'; driverStatus = 'None'; date = '2026-01-01 10:00' } |
        ConvertTo-Json | Set-Content (Join-Path $old 'SN-1.json')
    $recs = @(Get-DriverReportRecords -ContentRoot $root)
    Assert-Equal $recs.Count 7 'old report files are read too'
    Assert-Equal ($recs | Where-Object serial -eq 'SN-1').computerName 'PC-1' 'the newest record of a PC wins'
    Remove-Item (Join-Path $old 'SN-OLD.json')

    # The report: grouped by model, most PCs first, matched and inbox-only PCs left out.
    $unknown = @(Get-UnknownModels -ContentRoot $root)
    Assert-Equal ($unknown.Model -join ',') 'Latitude 5540,Box 1,HP EliteBook 840 14 inch G9 Notebook PC' 'report: only unknown models, most PCs first'
    $u = $unknown[0]
    Assert-Equal "$($u.PCs)|$($u.Ids)|$($u.Drivers)" '2|0B0C|Maker fallback' 'report: two PCs of the same model are one row'
    Assert-Equal (($u.Computers -split ', ' | Sort-Object) -join ',') 'PC-1,PC-2' 'report: lists the computers'
    Assert-Equal (($unknown | Where-Object Maker -eq HP).Drivers) 'Folder missing' 'report: missing folder'
    Assert-Equal (($unknown | Where-Object Maker -eq Acme).Computers) 'To be filled by O.E.M.' 'report: serial when there is no name'

    # Vendor packs from the sample catalogs.
    $paths = @{ Dell = Join-Path $fixtures 'DriverPackCatalog.xml'; HP = Join-Path $fixtures 'HPClientDriverPackCatalog.xml' }
    $withPacks = @(Add-UnknownModelPacks -Models $unknown -CatalogPaths $paths)
    $d = $withPacks | Where-Object Maker -eq Dell
    $dellPack = $d.Pack
    Assert-Equal "$($d.Pack.Model)|$($d.PackText)" 'Latitude 5540|Latitude 5540 A07, 1536 MB' 'packs: Dell found by SKU'
    Assert-Equal (($withPacks | Where-Object Maker -eq HP).Pack.Release) '24H2' 'packs: HP found by platform ID'
    Assert-Equal (($withPacks | Where-Object Maker -eq Acme).PackText) 'No vendor catalog for Acme; import a pack by hand' 'packs: other makers'
    $lenovo = [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14 Gen 4'; Sku = $null; MachineType = '21HE' }
    $lp = Find-VendorPackForModel -Model $lenovo -Packs @(Get-VendorDriverPacks -Maker Lenovo -CatalogPath (Join-Path $fixtures 'catalogv2.xml'))
    Assert-Equal $lp.Model 'ThinkPad T14 Gen 4' 'packs: Lenovo found by machine type'
    $byName = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5540'; Sku = 'FFFF'; MachineType = $null }
    Assert-Equal (Find-VendorPackForModel -Model $byName -Packs @($dellPack)).Model 'Latitude 5540' 'packs: model name when the SKU is unknown'
    $bad = @(Add-UnknownModelPacks -Models @($u) -CatalogPaths @{ Dell = (Join-Path $root 'nope.xml') } 3>$null)
    Assert-Equal ($bad[0].PackText -like 'Could not read the Dell catalog*') $true 'packs: catalog errors are shown on the row'

    # Missing driver files: every library row whose folder is missing or empty gets its maker's pack, found by any of
    # its SKUs or machine types (one download per pack); virtual machines and rows with drivers are left alone.
    $libRows = @(
        [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5540'; Sku = 'FFFF, 0B0C'; MachineType = ''; Path = 'Dell\Latitude 5540'; Status = 'Missing folder' }
        [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5540'; Sku = '0B0C'; MachineType = ''; Path = 'Dell\Old 5540'; Status = 'Missing folder' }
        [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14 Gen 4 Type 21HD 21HE'; Sku = ''; MachineType = '21HE, 21HD'; Path = 'Lenovo\T14'; Status = 'No .inf files' }
        [pscustomobject]@{ Maker = 'HP'; Model = 'HP EliteBook 840 14 inch G9 Notebook PC'; Sku = '8A86'; MachineType = ''; Path = 'HP\840'; Status = '12 drivers' }
        [pscustomobject]@{ Maker = 'Microsoft Corporation'; Model = 'Virtual Machine'; Sku = ''; MachineType = ''; Path = 'VM'; Status = 'Missing folder' }
        [pscustomobject]@{ Maker = 'Acme'; Model = 'Box 1'; Sku = ''; MachineType = ''; Path = 'Acme\Box 1'; Status = 'Missing folder' }
    )
    $missPaths = @{ Dell = $paths.Dell; HP = $paths.HP; Lenovo = (Join-Path $fixtures 'catalogv2.xml') }
    $miss = Get-MissingDriverPacks -ContentRoot $root -Rows $libRows -CatalogPaths $missPaths
    Assert-Equal ((@($miss.Packs | ForEach-Object Model) | Sort-Object) -join ',') 'Latitude 5540,ThinkPad T14 Gen 4' 'missing files: the maker''s pack for each row, once per pack'
    Assert-Equal "$(@($miss.Packs).Count)|$(@($miss.Packs | Where-Object { $_.Url -is [string] -and $_.Maker -is [string] }).Count)" '2|2' 'missing files: two separate packs, not one item holding both (PS 5.1)'
    Assert-Equal (@($miss.NotFound | ForEach-Object Path) -join ',') 'Acme\Box 1' 'missing files: other makers can''t be found; the VM and rows with drivers are skipped'
    Assert-Equal @((Get-MissingDriverPacks -ContentRoot $root -Rows @($libRows[3]) -CatalogPaths $missPaths).Packs).Count 0 'missing files: nothing missing, nothing to download'
    Assert-Equal "$(Test-VirtualMachineModel -Maker 'Microsoft Corporation' -Model 'Virtual Machine')|$(Test-VirtualMachineModel -Maker 'VMware, Inc.' -Model 'VMware20,1')|$(Test-VirtualMachineModel -Maker 'Dell Inc.' -Model 'Latitude 5521')" 'True|True|False' 'virtual machines need no driver pack'

    # Fixing a model takes it off the report: downloading its pack, or marking it inbox only.
    Register-DriverPack -ContentRoot $root -Pack $dellPack -Path 'Dell\Latitude 5540' | Out-Null
    Assert-Equal ((@(Get-UnknownModels -ContentRoot $root)).Model -contains 'Latitude 5540') $true 'report: registered but folder not extracted is still listed'
    New-Item -ItemType Directory -Path (Join-Path $drivers 'Dell/Latitude 5540') -Force | Out-Null
    Assert-Equal ((@(Get-UnknownModels -ContentRoot $root)).Model -contains 'Latitude 5540') $false 'report: downloaded pack clears the model'

    Set-UnknownModelInbox -ContentRoot $root -Model ($unknown | Where-Object Maker -eq Acme)
    $first = (Get-DriverCatalog -ContentRoot $root).entries[0]
    Assert-Equal "$($first.maker)|$($first.model)|$($first.path)" 'Acme|Box 1|' 'inbox: entry with no folder, first in the catalog'
    Assert-Equal ((@(Get-UnknownModels -ContentRoot $root)).Maker -join ',') 'HP' 'inbox: model leaves the report'
    Set-UnknownModelInbox -ContentRoot $root -Model ($unknown | Where-Object Maker -eq HP)
    Assert-Equal ((Get-DriverCatalog -ContentRoot $root).entries[0].sku) '8A86' 'inbox: keyed on the SKU when there is one'
    Assert-Equal @(Get-UnknownModels -ContentRoot $root).Count 0 'report: empty once everything is handled'

    # The packs your PCs use, for the Media tab: exact packs and maker fallbacks of every PC known.
    $fleet = @(Get-FleetDriverPackPaths -ContentRoot $root)
    Assert-Equal ($fleet -join '|') 'Dell\Latitude 5440|Dell\Latitude 5540' 'fleet: the packs deployed PCs use (the HP was set to inbox drivers above)'
    Assert-Equal ($fleet -contains 'Lenovo\ThinkPad T14 Gen 4') $false 'fleet: a pack no PC uses is left out'

    # Agent check-ins: PCs the dashboard has no record of count too, and an agent-only model with no pack is reported.
    $agents = Join-Path $root 'Status/Agents'
    New-Item -ItemType Directory -Path $agents -Force | Out-Null
    '{ "serial": "SN-LEN", "computerName": "PC-LEN", "maker": "LENOVO", "model": "21HDS0AB00", "lastSeen": "2026-11-26T10:00:00Z" }' | Set-Content (Join-Path $agents 'SN-LEN.json')
    '{ "serial": "SN-NEW", "computerName": "PC-NEW", "maker": "Dell Inc.", "model": "Latitude 7777", "lastSeen": "2026-11-26T10:00:00Z" }' | Set-Content (Join-Path $agents 'SN-NEW.json')
    '{ "serial": "SN-1", "computerName": "PC-1", "maker": "Dell Inc.", "model": "Latitude 5540", "lastSeen": "2026-11-26T10:00:00Z" }' | Set-Content (Join-Path $agents 'SN-1.json')
    $id = ConvertFrom-AgentCheckInIdentity ([pscustomobject]@{ serial = 'x'; maker = 'LENOVO'; model = '21HDS0AB00' })
    Assert-Equal "$($id.maker)|$($id.machineType)|$($id.model)" 'Lenovo|21HD|' 'agent: a Lenovo model is its machine type'
    Assert-Equal (@(Get-FleetDriverPackPaths -ContentRoot $root) -contains 'Lenovo\ThinkPad T14 Gen 4') $true 'fleet: a PC known only by its agent counts'
    $records = @(Get-DriverReportRecords -ContentRoot $root)
    Assert-Equal @($records | Where-Object serial -eq 'SN-1').Count 1 'agent: a PC with a status record is not added twice'
    New-Item -ItemType Directory -Path (Join-Path $drivers 'Lenovo/ThinkPad T14 Gen 4') -Force | Out-Null
    $u = @(Get-UnknownModels -ContentRoot $root)
    Assert-Equal "$($u.Model -join ',')|$($u.Drivers -join ',')" 'Latitude 7777|Maker fallback' 'agent: a checked-in model with no pack is reported before any deploy'
} finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Lenovo: the SystemSKU text (LENOVO_MT_20FR_BU_Think_FM_ThinkPad X1 Yoga 1st) is not a catalog ID. Older versions
# reported it as the SKU and the Unknown models report keyed an inbox row on it: a second row for the X1 Yoga that
# also beat the downloaded pack at deploy (Patrick, 2026-11-23).
$oldSku = 'LENOVO_MT_20FR_BU_Think_FM_ThinkPad X1 Yoga 1st'
$c = ConvertTo-CatalogIdentity (New-Pc Lenovo 'ThinkPad X1 Yoga 1st' $oldSku $null 'SN')
Assert-Equal "$($c.Sku)|$($c.MachineType)|$($c.Model)" '|20FR|ThinkPad X1 Yoga 1st' 'lenovo id: SystemSKU text becomes the machine type'
$c = ConvertTo-CatalogIdentity (New-Pc Lenovo 'x' $oldSku '20FQ' 'SN')
Assert-Equal "$($c.Sku)|$($c.MachineType)" '|20FQ' 'lenovo id: a machine type already there is kept'
$c = ConvertTo-CatalogIdentity (New-Pc Dell 'Latitude 5521' '0A67' $null 'SN')
Assert-Equal "$($c.Sku)|$($c.MachineType)" '0A67|' 'lenovo id: other makers unchanged'

$root = Join-Path ([IO.Path]::GetTempPath()) ("driverreport-lenovo-" + [guid]::NewGuid())
try {
    Initialize-ContentRoot -Path $root
    $catalogPath = Join-Path $root 'config/driver-catalog.json'
    $cat = Get-Content -Raw $catalogPath | ConvertFrom-Json
    $cat.entries = @(
        [pscustomobject]@{ maker = 'Lenovo'; model = 'ThinkPad X1 Yoga Type 20FQ 20FR'; machineType = '20FR, 20FQ'; path = 'Lenovo\ThinkPad X1 Yoga Type 20FQ 20FR' }
        [pscustomobject]@{ maker = 'Lenovo'; sku = $oldSku; path = $null }
        [pscustomobject]@{ maker = 'Lenovo'; model = 'ThinkPad X13 Yoga Gen 1'; machineType = '20SX, 20SY'; path = 'Lenovo\ThinkPad X13 Yoga Gen 1' }
        [pscustomobject]@{ maker = 'Lenovo'; sku = 'LENOVO_MT_21HD_BU_Think_FM_ThinkPad T14 Gen 4'; path = $null }
        [pscustomobject]@{ maker = 'Dell'; model = 'Latitude 5521'; sku = '0A67'; path = 'Dell\Latitude 5521' }
    )
    $cat | ConvertTo-Json -Depth 5 | Set-Content -Path $catalogPath -Encoding UTF8

    # Before the merge, the inbox row keyed on the SystemSKU wins at deploy: no drivers for the X1 Yoga.
    $x1 = New-Pc Lenovo 'ThinkPad X1 Yoga 1st' $oldSku '20FR' 'SN-X1'
    $raw = Get-Content -Raw $catalogPath | ConvertFrom-Json
    $m = Find-DriverCatalogMatch -Identity $x1 -Catalog $raw
    Assert-Equal "$($m.Status) $($m.MatchedBy)" 'Matched machineType' 'lenovo match: the SystemSKU is no longer matched before the machine type'

    Assert-Equal (Merge-LenovoSkuEntries -ContentRoot $root) 2 'lenovo merge: two old rows handled'
    $after = @((Get-DriverCatalog -ContentRoot $root).entries)
    Assert-Equal (($after | ForEach-Object { "$($_.maker)|$($_.model)|$($_.sku)|$($_.machineType)|$($_.path)" }) -join ';') (
        'Lenovo|ThinkPad X1 Yoga Type 20FQ 20FR||20FR, 20FQ|Lenovo\ThinkPad X1 Yoga Type 20FQ 20FR;' +
        'Lenovo|ThinkPad X13 Yoga Gen 1||20SX, 20SY|Lenovo\ThinkPad X13 Yoga Gen 1;' +
        'Lenovo|||21HD|;' +
        'Dell|Latitude 5521|0A67||Dell\Latitude 5521') 'lenovo merge: X1 Yoga is one row, an uncovered inbox row keeps its machine type, others untouched'
    Assert-Equal (Merge-LenovoSkuEntries -ContentRoot $root) 0 'lenovo merge: nothing left the second time'

    # The Unknown models report reads old status records with the SystemSKU as a machine type, so marking one
    # inbox only keys the row on the machine type.
    Set-DeployLogPath -Path (Join-Path $root 'test.log')
    Start-DeployStatus -Folder (Join-Path $root 'Status') -Identity (New-Pc Lenovo 'ThinkPad T470' 'LENOVO_MT_20JM_BU_Think_FM_ThinkPad T470' $null 'SN-T') -LogPath @() | Out-Null
    Set-DeployStatus -Fields @{ computerName = 'PC-T'; driverStatus = 'Fallback' }
    Set-DeployStatus -State Succeeded
    $u = @(Get-UnknownModels -ContentRoot $root)
    Assert-Equal "$($u.Count)|$($u[0].Sku)|$($u[0].MachineType)" '1||20JM' 'lenovo report: old record grouped by machine type'
    Set-UnknownModelInbox -ContentRoot $root -Model $u[0]
    $first = (Get-DriverCatalog -ContentRoot $root).entries[0]
    Assert-Equal "$($first.sku)|$($first.machineType)" '|20JM' 'lenovo report: inbox only is keyed on the machine type'
} finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Deploy-Image: a DISM error on the WinPE pack fallback warns; on a real driver pack it still stops the deploy.
$deployText = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.ps1')
$injectAt = $deployText.IndexOf("Set-DeployStatus -Step 'Injecting drivers'")
$injectPart = $deployText.Substring($injectAt, $deployText.IndexOf('# An image captured from a VM', $injectAt) - $injectAt)
Assert-Equal ($injectPart.Contains('$driverMatch.WinPEFallback') -and $injectPart.Contains('try { & $injectDrivers }')) $true 'deploy: the WinPE fallback injection is in a try'
Assert-Equal ($injectPart.Contains('} else { & $injectDrivers }')) $true 'deploy: a real driver pack injection still stops on an error'

# Preview a deploy (Answer Files tab): the models to pick, and what a deploy of an answer file gives one of them.
$pv = Join-Path ([IO.Path]::GetTempPath()) ("preview-test-" + [guid]::NewGuid())
try {
    foreach ($d in 'Images', 'Drivers/Dell/Latitude 5521', 'Applications/Zoom', 'Tasks/SetWallpaper') { New-Item -ItemType Directory -Path (Join-Path $pv $d) -Force | Out-Null }
    Set-Content (Join-Path $pv 'Images/Win11.wim') 'img'
    $pcat = [pscustomobject]@{
        entries   = @(
            [pscustomobject]@{ maker = 'Dell'; model = 'Latitude 5521'; sku = '0A67, 0B1F'; machineType = ''; modelPattern = ''; path = 'Dell\Latitude 5521' },
            [pscustomobject]@{ maker = 'Lenovo'; model = ''; sku = ''; machineType = '20FR'; modelPattern = ''; path = 'Lenovo\X1 Yoga' })
        fallbacks = [pscustomobject]@{ HP = 'HP\_Generic' }
    }
    $models = @(Get-DeployPreviewModels -Catalog $pcat)
    Assert-Equal (($models | ForEach-Object Label) -join '|') 'Dell Latitude 5521 (0A67, 0B1F)|Lenovo (20FR)|Another Dell model (not in the catalog)|Another HP model (not in the catalog)|Another Lenovo model (not in the catalog)' 'preview: catalog models, then one other model per maker'
    Assert-Equal "$($models[0].Identity.Sku)|$($models[1].Identity.MachineType)" '0A67|20FR' 'preview: a model is matched by its first ID'
    $ans = [pscustomobject]@{
        Name = 'Staff'; ImageFile = 'Images\Win11.wim'; ImageIndex = 1; ImageVersion = ''; DriverRoot = 'Drivers'; AppLocation = 'Applications'
        Applications = @('Zoom', 'Gone App'); TaskLocation = 'Tasks'; LanguagePacks = @('fr-CA')
        Tasks = @([pscustomobject]@{ Phase = 'FIRSTBOOT'; Script = 'SetWallpaper'; Command = '' }, [pscustomobject]@{ Phase = 'POSTIMAGE'; Script = ''; Command = 'cmd /c echo hi' })
        NamingMode = 'WMI'; Prefix = 'D'; CustomScheme = ''; WmiQuery = ''; Membership = 'Domain'; Domain = 'corp.local'; OrganizationalUnit = 'OU=Laptops,DC=corp,DC=local'; Workgroup = ''
        BitLocker = [pscustomobject]@{ Enabled = $true }
    }
    $text = (Get-DeployPreview -Answer $ans -Identity $models[0].Identity -Catalog $pcat -ContentRoot $pv -Serial 'GWHZLG3') -join "`n"
    Assert-Equal ($text -match 'Driver pack: Drivers\\Dell\\Latitude 5521 \(matched by sku\)') $true 'preview: the driver pack the deploy would pick'
    Assert-Equal ($text -match '(?m)^  Zoom$' -and $text -match 'Gone App  Problem: not in the application library') $true 'preview: applications, a missing one flagged'
    Assert-Equal ($text -match 'POSTIMAGE  cmd /c echo hi' -and $text -match 'FIRSTBOOT  SetWallpaper') $true 'preview: tasks by phase'
    Assert-Equal ($text -match 'LanguagePacks\\fr-CA is not there') $true 'preview: a missing language pack folder'
    Assert-Equal ($text -match 'Computer name: DGWHZLG3') $true 'preview: the name from the prefix and serial'
    Assert-Equal ($text -match 'Joins corp\.local in OU=Laptops' -and $text -match 'BitLocker: turned on') $true 'preview: join and BitLocker'
    $lenovo = (Get-DeployPreview -Answer $ans -Identity $models[1].Identity -Catalog $pcat -ContentRoot $pv) -join "`n"
    Assert-Equal ($lenovo -match 'Problem: Drivers\\Lenovo\\X1 Yoga is not in the content root') $true 'preview: a catalog pack whose folder is missing'
    $hp = (Get-DeployPreview -Answer $ans -Identity $models[3].Identity -Catalog $pcat -ContentRoot $pv) -join "`n"
    Assert-Equal ($hp -match 'no exact pack, so the HP fallback') $true 'preview: another model gets its maker fallback'
    $dellOther = (Get-DeployPreview -Answer $ans -Identity $models[2].Identity -Catalog $pcat -ContentRoot $pv) -join "`n"
    Assert-Equal ($dellOther -match 'Driver pack: none for this model') $true 'preview: no fallback, inbox drivers'
} finally { Remove-Item -LiteralPath $pv -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All tests passed'
