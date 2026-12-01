# Plain-PowerShell tests for the Computers tab's Health and Updates columns (PcHealth.psm1): disk wear, battery and the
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

$hf = @([pscustomobject]@{ HotFixID = 'KB5001'; InstalledOn = [datetime]'2026-10-01' }, [pscustomobject]@{ HotFixID = 'KB5002'; InstalledOn = [datetime]'2026-11-12' }, [pscustomobject]@{ HotFixID = 'KB1'; InstalledOn = $null })
$p = ConvertTo-PatchLevel -HotFixes $hf -Build '26100' -Ubr 2314
Assert-Equal "$($p.build)|$($p.lastUpdate)|$($p.lastKb)" '26100.2314|2026-11-12|KB5002' 'patch: newest update and build'
$now = [datetime]'2026-12-01'
$u = Format-PatchLevel $p -Now $now
Assert-Equal "$($u.Text)|$($u.Warn)" '2026-11-12 (19 days)|False' 'updates: days since the last update'
$late = Format-PatchLevel ([pscustomobject]@{ build = '26100.1'; lastUpdate = '2026-09-01'; lastKb = 'KB1' }) -Now $now
Assert-Equal "$($late.Text)|$($late.Warn)" '2026-09-01 (91 days), behind|True' 'updates: behind after 45 days'

Complete-Tests 'All PC health tests passed'
