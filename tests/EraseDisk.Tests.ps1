# Plain-PowerShell tests for WinPE's Erase this PC: the diskpart script, each disk in turn with its progress, and
# the erase report kept as proof. No disk is touched: diskpart is a stand-in. Run: pwsh -File tests/EraseDisk.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$log = Join-Path ([IO.Path]::GetTempPath()) "EraseDisk-$([guid]::NewGuid().ToString('N')).log"
Set-DeployLogPath -Path $log
if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }

try {
    $dp = Get-EraseScript -DiskNumber 1
    Assert-Equal ($dp -match '(?m)^select disk 1\r?$' -and $dp -match '(?m)^clean all\r?$') $true 'erase: diskpart selects the disk and cleans every sector'

    $disks = @(
        [pscustomobject]@{ Number = 0; FriendlyName = 'NVMe SSD '; SerialNumber = ' S1 '; Size = 512GB; BusType = 'NVMe' },
        [pscustomobject]@{ Number = 1; FriendlyName = 'ST1000'; SerialNumber = 'S2'; Size = 1000GB; BusType = 'SATA' })
    $ran = [Collections.Generic.List[string]]::new()
    $ticks = [Collections.Generic.List[string]]::new()
    $results = @(Invoke-DiskErase -BeforeErase { } -Disks $disks -Runner { param($p) $ran.Add([IO.File]::ReadAllText($p)); 0 } `
        -OnProgress { param($i, $d, $e) $ticks.Add("${i}:$($d.Number)") })
    Assert-Equal "$($ran.Count)|$($ran[1] -match 'select disk 1')" '2|True' 'erase: each disk in turn'
    Assert-Equal ($ticks -join ',') '0:0,1:1' 'erase: progress for each disk'
    Assert-Equal "$($results[0].Result)|$($results[0].Model)|$($results[0].Serial)|$($results[0].SizeGB)" 'Erased|NVMe SSD|S1|512' 'erase: one row per disk'

    $hw = [pscustomobject]@{ Maker = 'Dell Inc.'; Model = 'Latitude 5521'; Serial = 'GWHZLG3' }
    $report = New-EraseReport -Hardware $hw -Results $results -ToolVersion 'v1.60'
    Assert-Equal "$($report.Ok)|$($report.Text -match 'GWHZLG3')|$($report.Text -match 'Disk 1: ST1000, serial S2, 1000 GB, SATA')" 'True|True|True' 'erase report: the PC and every disk'

    $ran.Clear()
    $afterSwap = @(Invoke-DiskErase -Disks ($disks + $disks[0]) -BeforeErase {
        param($disk)
        if ($disk.Number -eq 1) { throw 'replacement disk' }
    } -Runner { param($p) $ran.Add($p); 0 })
    Assert-Equal "$($ran.Count)|$($afterSwap.Result -join ',')" '1|Erased,Skipped: replacement disk,Skipped: replacement disk' 'each identity is checked before its write and any mismatch stops further writes'
    $bad = @(Invoke-DiskErase -BeforeErase { } -Disks @($disks[0]) -Runner { param($p) 5 })
    Assert-Equal $bad[0].Result 'diskpart exited with code 5' 'erase: a diskpart failure is the result'
    $report = New-EraseReport -Hardware $hw -Results $bad
    Assert-Equal "$($report.Ok)|$($report.Text -match 'NOT COMPLETE')" 'False|True' 'erase report: says when it is not complete'
    $thrown = @(Invoke-DiskErase -BeforeErase { } -Disks @($disks[0]) -Runner { throw 'access denied' })
    Assert-Equal $thrown[0].Result 'access denied' 'erase: an error is the result, the next disk still goes'
}
finally { Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue }

# The real runner (diskpart): Windows PowerShell 5.1 loses ExitCode unless the handle is read before diskpart ends,
# and a good erase was then reported NOT COMPLETE (2026-12-15 list, item 4).
$diskText = [IO.File]::ReadAllText((Join-Path $repo 'src/DeployCommon.Disk.ps1'))
$runner = $diskText.Substring($diskText.IndexOf('function Invoke-DiskErase'))
$runner = $runner.Substring(0, $runner.IndexOf('$rows = @()'))
Assert-Equal ($runner -match '\$null = \$proc\.Handle' -and $runner.IndexOf('$proc.Handle') -lt $runner.IndexOf('WaitForExit')) $true 'the erase runner reads the process handle before waiting, so its exit code is kept'

# Mounts left by a build or update that was stopped (2026-12-15 list, item 11): only broken ones under the work
# folder are discarded, a healthy one (another job) is left alone, and dism /Cleanup-Mountpoints always runs.
$work = Join-Path ([IO.Path]::GetTempPath()) 'WinPE_Build'
$mounts = @(
    [pscustomobject]@{ Path = (Join-Path $work 'build-old/pe/mount'); MountStatus = 'Invalid' },
    [pscustomobject]@{ Path = (Join-Path $work 'build-now/pe/mount'); MountStatus = 'Ok' },
    [pscustomobject]@{ Path = (Join-Path ([IO.Path]::GetTempPath()) 'OtherTool/mount'); MountStatus = 'NeedsRemount' })
$discarded = [Collections.Generic.List[string]]::new(); $cleaned = 0
$lines = @(Clear-StaleImageMounts -WorkRoot $work -GetMounted { $mounts } -Discard { param($p) $discarded.Add($p) } -Cleanup { $script:cleaned++; 0 })
Assert-Equal "$($discarded.Count)|$($discarded[0] -like '*build-old*')|$cleaned|$($lines.Count)" '1|True|1|1' 'stale mounts: only a broken mount under the work folder is discarded, then cleanup runs'
$lines = @(Clear-StaleImageMounts -WorkRoot $work -GetMounted { throw 'no DISM' } -Discard { } -Cleanup { throw 'no dism.exe' })
Assert-Equal $lines.Count 2 'stale mounts: never throws, says what failed'

Complete-Tests 'All erase tests passed'
