# Plain-PowerShell tests for the Computers tab's Health column (PcHealth.psm1): disk wear, battery and the
# last Windows update, as the agent reports them. Run: pwsh -File tests/PcHealth.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/PcHealth.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$disks = @(
    [pscustomobject]@{ DeviceId = '0'; FriendlyName = 'NVMe SSD '; HealthStatus = 'Healthy'; BusType = 'NVMe' },
    [pscustomobject]@{ DeviceId = '1'; FriendlyName = 'USB stick'; HealthStatus = 'Healthy'; BusType = 'USB' })
$rows = @(ConvertTo-DiskHealth -Disks $disks -Counters @{ '0' = [pscustomobject]@{ Wear = 12; Temperature = 41 } })
Assert-Equal "$($rows.Count)|$($rows[0].model)|$($rows[0].wear)|$($rows[0].tempC)" '1|NVMe SSD|12|41' 'disk: internal disks only, with wear and temperature'
Assert-Equal (ConvertTo-BatteryHealth 41000 50000) 82 'battery: percent of design capacity'
Assert-Equal "[$(ConvertTo-BatteryHealth $null 50000)]" '[]' 'battery: none'

$ok = Format-PcHealth ([pscustomobject]@{ disks = $rows; battery = 82 })
Assert-Equal "$($ok.Text)|$($ok.Warn)" 'OK, battery 82%|False' 'health: OK with the battery'
$worn = Format-PcHealth ([pscustomobject]@{ disks = @([pscustomobject]@{ model = 'SSD'; health = 'Healthy'; wear = 91; tempC = $null }); battery = 45 })
Assert-Equal "$($worn.Text)|$($worn.Warn)" 'Disk worn 91%, Battery 45%|True' 'health: a worn disk and a worn battery'
$bad = Format-PcHealth ([pscustomobject]@{ disks = @([pscustomobject]@{ model = 'HDD'; health = 'Warning'; wear = $null; tempC = $null }); battery = $null })
Assert-Equal "$($bad.Text)|$($bad.Warn)" 'Disk Warning|True' 'health: Windows says the disk is not healthy'
Assert-Equal (Format-PcHealth $null).Text '' 'health: nothing reported yet'
$low = Format-PcHealth ([pscustomobject]@{ disks = $rows; battery = 82 }) -FreeC ([int64]6.5GB)
Assert-Equal "$($low.Text)|$($low.Warn)" 'C: 6 GB free|True' 'health: less than 10 GB free on C: is orange'
Assert-Equal ($low.Detail.Contains(('C: drive: {0:N1} GB free (less than 10 GB' -f 6.5))) $true 'health: the tooltip says why'
$roomy = Format-PcHealth ([pscustomobject]@{ disks = $rows; battery = 82 }) -FreeC ([int64]120GB)
Assert-Equal "$($roomy.Text)|$($roomy.Warn)|$($roomy.Detail.Contains(('C: drive: {0:N1} GB free' -f 120)))" 'OK, battery 82%|False|True' 'health: enough room, free space in the tooltip'
$onlyFree = Format-PcHealth $null -FreeC 4GB
Assert-Equal "$($onlyFree.Text)|$($onlyFree.Warn)" 'C: 4 GB free|True' 'health: low space shows before the first health report'
Assert-Equal "$((Format-PcHealth $null -FreeC '').Text)|$((Format-PcHealth $null -FreeC '').Warn)" '|False' 'health: free space not reported'

$hf = @([pscustomobject]@{ HotFixID = 'KB5001'; InstalledOn = [datetime]'2026-10-01' }, [pscustomobject]@{ HotFixID = 'KB5002'; InstalledOn = [datetime]'2026-11-12' }, [pscustomobject]@{ HotFixID = 'KB1'; InstalledOn = $null })
$p = ConvertTo-PatchLevel -HotFixes $hf -Build '26100' -Ubr 2314
Assert-Equal "$($p.build)|$($p.lastUpdate)|$($p.lastKb)" '26100.2314|2026-11-12|KB5002' 'patch: newest update and build'
$now = [datetime]'2026-12-01'
$u = Format-PatchLevel $p -Now $now
Assert-Equal "$($u.Text)|$($u.Warn)" '2026-11-12 (19 days)|False' 'updates: days since the last update'
$late = Format-PatchLevel ([pscustomobject]@{ build = '26100.1'; lastUpdate = '2026-09-01'; lastKb = 'KB1' }) -Now $now
Assert-Equal "$($late.Text)|$($late.Warn)" '2026-09-01 (91 days), behind|True' 'updates: behind after 45 days'

# One Health column (Patrick, 2026-12-06): the worst problem shows, both details in the tooltip.
$ok = [pscustomobject]@{ Text = 'OK, battery 90%'; Detail = 'Battery: holds 90%'; Warn = $false }
$bad = [pscustomobject]@{ Text = 'Disk worn 85%'; Detail = 'Disk X: Healthy, 85% worn'; Warn = $true }
$v = Join-PcHealthView -Health $ok -Patch $u
Assert-Equal "$($v.Text)|$($v.Warn)|$($v.Detail -match 'Battery' -and $v.Detail -match 'Last update')" 'OK, battery 90%|False|True' 'health view: all fine shows the health text, both details'
Assert-Equal "$((Join-PcHealthView -Health $ok -Patch $late).Text)|$((Join-PcHealthView -Health $ok -Patch $late).Warn)" 'Updates behind|True' 'health view: updates behind alone'
Assert-Equal "$((Join-PcHealthView -Health $bad -Patch $late).Text)" 'Disk worn 85%, updates behind' 'health view: both problems'
Assert-Equal "$((Join-PcHealthView -Health $bad -Patch $u).Text)" 'Disk worn 85%' 'health view: the disk problem'
Assert-Equal "$((Join-PcHealthView -Health ([pscustomobject]@{ Text = ''; Detail = ''; Warn = $false }) -Patch ([pscustomobject]@{ Text = ''; Detail = ''; Warn = $false })).Text)" '' 'health view: nothing reported yet'

# Software inventory: the agent's program list, and the Computers tab's Installed apps window.
$rows = @(
    [pscustomobject]@{ DisplayName = 'Zoom Workplace '; DisplayVersion = '6.2.1'; SystemComponent = $null; ParentKeyName = $null },
    [pscustomobject]@{ DisplayName = 'Google Chrome'; DisplayVersion = '131.0'; Publisher = 'Google LLC'; SystemComponent = $null; ParentKeyName = $null },
    [pscustomobject]@{ DisplayName = 'Google Chrome'; DisplayVersion = '131.0'; Publisher = 'Google LLC'; SystemComponent = $null; ParentKeyName = $null },
    [pscustomobject]@{ DisplayName = 'Hidden part'; DisplayVersion = '1'; SystemComponent = 1; ParentKeyName = $null },
    [pscustomobject]@{ DisplayName = 'Update for Office'; DisplayVersion = '1'; SystemComponent = $null; ParentKeyName = 'Office16' },
    [pscustomobject]@{ DisplayName = ''; DisplayVersion = '1'; SystemComponent = $null; ParentKeyName = $null })
$list = @(ConvertTo-ProgramList -Rows $rows)
Assert-Equal (($list | ForEach-Object { "$($_.n) $($_.v)" }) -join '|') 'Google Chrome 131.0|Zoom Workplace 6.2.1' 'programs: sorted, once each, no system parts, updates or blank names'

$st = Join-Path ([IO.Path]::GetTempPath()) ('programs-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    Save-AgentPrograms -StatusFolder $st -Serial 'abc/1' -ComputerName 'pc01' -Programs $list -Now ([datetime]'2026-12-01T10:00:00Z')
    Save-AgentPrograms -StatusFolder $st -Serial 'XYZ9' -ComputerName 'PC02' -Programs @([pscustomobject]@{ n = 'Google Chrome'; v = '130.0' })
    Assert-Equal (Test-Path (Join-Path $st 'Agents/Programs/ABC_1.json')) $true 'programs: one file per serial, safe name'
    $one = Get-PcProgramList -StatusFolder $st -Serial 'ABC/1'
    Assert-Equal "$($one.Computer)|$(@($one.Programs).Count)|$($one.CheckedAt.ToUniversalTime().ToString('yyyy-MM-dd HH:mm'))" 'PC01|2|2026-12-01 10:00' 'installed apps: the list by serial, with its time'
    Assert-Equal "$((Get-PcProgramList -StatusFolder $st -ComputerName 'pc02').Programs[0].v)" '130.0' 'installed apps: by name when the serial is not known'
    Assert-Equal "$((Get-PcProgramList -StatusFolder $st -Serial 'NOPE' -ComputerName 'PC02').Computer)" 'PC02' 'installed apps: an unknown serial falls back to the name'
    Assert-Equal (Get-PcProgramList -StatusFolder $st -ComputerName 'PC09') $null 'installed apps: no list for that PC'
    Assert-Equal (Get-PcProgramList -StatusFolder (Join-Path $st 'none') -ComputerName 'PC01') $null 'installed apps: no lists yet'
    $rows = @(Select-Programs -Programs $one.Programs)
    Assert-Equal (($rows | ForEach-Object { "$($_.Name)/$($_.Version)/$($_.Publisher)" }) -join '|') 'Google Chrome/131.0/Google LLC|Zoom Workplace/6.2.1/' 'installed apps: every app with version and publisher'
    Assert-Equal (@(Select-Programs -Programs $one.Programs -Text 'zoom').Name -join ',') 'Zoom Workplace' 'installed apps: search by name, any case'
    Assert-Equal (@(Select-Programs -Programs $one.Programs -Text 'google llc').Name -join ',') 'Google Chrome' 'installed apps: search by publisher'
    Assert-Equal @(Select-Programs -Programs $one.Programs -Text '131.').Count 1 'installed apps: search by version'
    Assert-Equal @(Select-Programs -Programs $one.Programs -Text 'Firefox').Count 0 'installed apps: nothing found'
    Assert-Equal @(Select-Programs -Programs @([pscustomobject]@{ n = 'Old'; v = '1' })).Count 1 'installed apps: lists from older agents (no publisher) still show'
} finally { Remove-Item -LiteralPath $st -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All PC health tests passed'
