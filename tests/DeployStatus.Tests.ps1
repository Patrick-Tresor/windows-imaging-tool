# Plain-PowerShell tests for dashboard status reporting. Run: pwsh -File tests/DeployStatus.Tests.ps1
# Works on Windows and Linux; exits non-zero if any check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Force
Import-Module (Join-Path $repo 'src/LogProblems.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("status-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $root -Force | Out-Null
try {
    # Status ids
    Assert-Equal (Get-StatusId -Serial ' 5CG1234XYZ ') '5CG1234XYZ' 'serial names the status file'
    Assert-Equal (Get-StatusId -Serial 'To Be Filled By O.E.M.' -MacAddress '00:15:5D:01:02:03') 'MAC-00155D010203' 'placeholder serial falls back to the MAC'
    Assert-Equal (Get-StatusId -Serial '0000' -MacAddress '00-15-5D-01-02-03') 'MAC-00155D010203' 'all-zero serial falls back to the MAC'
    Assert-Equal ((Get-StatusId -Serial 'AB/12 34') -ne (Get-StatusId -Serial 'AB_12_34')) $true 'unsafe file name characters cannot merge two PCs'
    Assert-Equal (Get-StatusId -Serial 'N/A' -MacAddress '00:12:34:56:78:90') 'MAC-001234567890' 'shared placeholder uses the MAC'

    # Where status goes
    $t = Resolve-StatusTarget -ContentRoot 'E:\'
    Assert-Equal "$($t.Local)|$($t.Map)|$($t.Unc)" 'E:\Status||' 'USB without a share: status on the stick, no first-boot reporting'
    $t = Resolve-StatusTarget -ContentRoot 'E:\' -SharePath '\\srv\Deploy'
    Assert-Equal "$($t.Local)|$($t.Map)|$($t.Unc)" 'R:\|\\srv\Deploy\Status|\\srv\Deploy\Status' 'USB with a share: reports to the share Status folder'
    $t = Resolve-StatusTarget -ContentRoot 'Z:\' -SharePath '\\srv\Deploy\'
    Assert-Equal "$($t.Map)|$($t.Unc)" '|\\srv\Deploy\Status' 'network root: first boot reports to the share Status folder'

    # WinPE lifecycle
    $folder = Join-Path $root 'Status'
    $winpeLog = Join-Path $root 'Deploy.log'
    Set-Content $winpeLog 'line from WinPE'
    $hw = [pscustomobject]@{ Maker = 'HP'; Model = 'EliteBook 840 G9'; Serial = '5CG1'; MachineType = $null; Sku = '8AB8' }
    $id = Start-DeployStatus -Folder $folder -Identity $hw -MacAddress '00:11:22:33:44:55' -IpAddress '10.0.0.5' -LogPath $winpeLog
    Assert-Equal $id '5CG1' 'start returns the status id'
    Assert-Equal "$(Test-Path (Join-Path $folder '5CG1.log'))|$(Test-Path (Join-Path $folder '5CG1.json'))" 'True|False' 'start writes one status file per PC'
    Set-DeployStatus -Step 'Applying the image (50 %)' -Percent 40 -Fields @{ computerName = 'LAB-5CG1'; answerFile = 'Default' }
    $rows = @(Get-DeploymentStatus -Folder $folder)
    Assert-Equal $rows.Count 1 'one row per PC'
    Assert-Equal "$($rows[0].State)|$($rows[0].Percent)|$($rows[0].ComputerName)|$($rows[0].Model)" 'Running|40|LAB-5CG1|HP EliteBook 840 G9' 'row shows the latest step'
    Assert-Equal $rows[0].LogPath $rows[0].StatusPath 'the log is in the status file itself'
    $file = Read-StatusFile -Path $rows[0].LogPath
    Assert-Equal "$($file.Record.step)|$($file.Log.Trim())" 'Applying the image (50 %)|line from WinPE' 'the status file holds the record and the live log'
    # Patrick, 2026-12-22: one file per PC that people can read: summary lines first, then the record, then the log.
    $lines = @(Get-Content -LiteralPath $rows[0].LogPath)
    Assert-Equal $lines[0] 'LAB-5CG1 - HP EliteBook 840 G9 - Running' 'first line: the PC, its model and its state'
    Assert-Equal ($lines[1] -like 'Started *, now: Applying the image (50 %)') $true 'second line: when it started and what it does now'
    Assert-Equal "$($lines[2])|$($lines[3])|$($lines[4])" 'Template Default|Warnings: none|--- status (read by the console, do not edit) ---' 'then the template, the warnings and the record'
    Assert-Equal ($lines -contains '--- log ---') $true 'the log follows its marker'
    Assert-Equal (@(Get-ChildItem $folder -Filter *.tmp).Count) 0 'no temporary files are left behind'

    $badFolder = New-Item -ItemType Directory -Path (Join-Path $root 'InvalidFields')
    '{"id":"CANCEL","driverPack":"Pack","state":"Cancelled","percent":30}' | Set-Content (Join-Path $badFolder.FullName 'cancel.json')
    '{"id":"BAD","state":"Running","percent":"unknown"}' | Set-Content (Join-Path $badFolder.FullName 'bad.json')
    $mixed = @(Get-DeploymentStatus -Folder $badFolder.FullName)
    Assert-Equal $mixed.Count 2 'a bad progress field does not hide other deployments'
    $badRow = $mixed | Where-Object Id -eq 'BAD'
    Assert-Equal ($badRow.Warnings -like '*invalid progress*') $true 'the broken field is visible on its own row'
    $cancelRow = $mixed | Where-Object Id -eq 'CANCEL'
    Assert-Equal "$($cancelRow.State)|$($cancelRow.ResultState)" 'Cancelled|Cancelled' 'the Dashboard keeps cancellation separate from readiness'

    Set-DeployStatus -Percent 250
    Assert-Equal (@(Get-DeploymentStatus -Folder $folder)[0]).Percent 100 'percent is clamped'
    Set-DeployStatus -Step 'Waiting for first boot in Windows' -Percent 90 -Phase 'FirstBoot'

    # First boot picks up the record and finishes it
    $fbLog = Join-Path $root 'FirstBoot.log'
    Set-Content $fbLog 'line from first boot'
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Force    # fresh module state, like a new process
    Assert-Equal (Resume-DeployStatus -Folder $folder -Id '5CG1' -LogPath @($winpeLog, $fbLog)) $true 'first boot resumes the WinPE record'
    Assert-Equal (Resume-DeployStatus -Folder (Join-Path $root 'nowhere') -Id '5CG1' 3>$null) $false 'an unreachable folder returns false'
    # A first boot from an older deploy (its plan has no start time) never takes over a deployment still running.
    $genPath = Join-Path $folder 'GEN1.json'
    @{ id = 'GEN1'; state = 'Running'; started = (Get-Date).AddDays(-2).ToString('o') } | ConvertTo-Json | Set-Content $genPath
    Assert-Equal (Resume-DeployStatus -Folder $folder -Id 'GEN1' -Deploy ([pscustomobject]@{ finished = (Get-Date).AddDays(-1).ToString('o') })) $false 'a first boot without a start time does not take over a running deployment'
    Remove-Item -LiteralPath $genPath
    $null = Resume-DeployStatus -Folder $folder -Id '5CG1' -LogPath @($winpeLog, $fbLog)
    Set-DeployStatus -Step 'Installed Zoom' -Percent 95 -Warning 'Zoom failed (exit 1603)'
    Set-DeployStatus -Step 'Deployment complete' -Percent 100 -State Succeeded
    $row = @(Get-DeploymentStatus -Folder $folder)[0]
    Assert-Equal "$($row.State)|$($row.Warnings)|$($row.ComputerName)" 'Warning|Zoom failed (exit 1603)|LAB-5CG1' 'a warning turns success into Warning and keeps earlier fields'
    Assert-Equal ((Get-Content -Raw $row.LogPath) -match 'line from WinPE[\s\S]*line from first boot') $true 'live log joins WinPE and first boot logs'

    # Stalled and failed PCs, summary, clearing
    $old = (Get-Date).AddHours(-2).ToString('o')
    @{ id = 'STALE1'; serial = 'STALE1'; state = 'Running'; percent = 30; started = $old; updated = $old } | ConvertTo-Json |
        Set-Content (Join-Path $folder 'STALE1.json')
    (Get-Item (Join-Path $folder 'STALE1.json')).LastWriteTime = (Get-Date).AddHours(-2)
    @{ id = 'BAD1'; serial = 'BAD1'; state = 'Failed'; message = 'Image not found'; started = $old; updated = $old; finished = $old } | ConvertTo-Json |
        Set-Content (Join-Path $folder 'BAD1.json')
    Set-Content (Join-Path $folder 'broken.json') '{ not json'
    $rows = @(Get-DeploymentStatus -Folder $folder -StaleMinutes 45)
    Assert-Equal (($rows | Where-Object Id -eq 'STALE1').State) 'Stalled' 'a Running PC with no update for StaleMinutes is Stalled'
    # A PC whose clock is two years behind keeps writing its file: Running, with times moved to the file's.
    $clockFolder = New-Item -ItemType Directory -Path (Join-Path $root 'WrongClock')
    $pcNow = (Get-Date).AddYears(-2)
    @{ id = 'CLOCK1'; serial = 'CLOCK1'; state = 'Running'; percent = 14; started = $pcNow.AddMinutes(-6).ToString('o'); updated = $pcNow.ToString('o') } |
        ConvertTo-Json | Set-Content (Join-Path $clockFolder.FullName 'CLOCK1.json')
    $clockRow = @(Get-DeploymentStatus -Folder $clockFolder.FullName -StaleMinutes 45)[0]
    Assert-Equal $clockRow.State 'Running' 'a PC with its clock behind is not Stalled while it still writes its status'
    Assert-Equal ([Math]::Round(((Get-Date) - $clockRow.Started).TotalMinutes)) 6 'its start time is moved by the same gap'
    (Get-Item (Join-Path $clockFolder.FullName 'CLOCK1.json')).LastWriteTime = (Get-Date).AddHours(-1)
    Assert-Equal (@(Get-DeploymentStatus -Folder $clockFolder.FullName -StaleMinutes 45)[0]).State 'Stalled' 'it is Stalled once it stops writing'
    # Windows setup on the PC (90 %, first boot not reporting yet) sends nothing for a long time: 2 hours, not 45 minutes.
    $setupFolder = New-Item -ItemType Directory -Path (Join-Path $root 'WindowsSetup')
    foreach ($m in 60, 130) {
        $t = (Get-Date).AddMinutes(-$m)
        @{ id = "SETUP$m"; serial = "SETUP$m"; state = 'Running'; phase = 'FirstBoot'; percent = 90; started = $t.AddMinutes(-30).ToString('o'); updated = $t.ToString('o') } |
            ConvertTo-Json | Set-Content (Join-Path $setupFolder.FullName "SETUP$m.json")
        (Get-Item (Join-Path $setupFolder.FullName "SETUP$m.json")).LastWriteTime = $t
    }
    $setupRows = @(Get-DeploymentStatus -Folder $setupFolder.FullName -StaleMinutes 45)
    Assert-Equal (($setupRows | Where-Object Id -eq 'SETUP60').State) 'Running' 'Windows setup on the PC is not Stalled after an hour'
    Assert-Equal (($setupRows | Where-Object Id -eq 'SETUP130').State) 'Stalled' 'it is Stalled after 2 hours'
    Assert-Equal $rows.Count 3 'unreadable status files are skipped'
    $sum = Get-DeploymentSummary -Rows $rows
    Assert-Equal "$($sum.Total)|$($sum.Running)|$($sum.Warning)|$($sum.Failed)" '3|0|1|2' 'summary counts failed and stalled together'
    $cache = @{}
    $null = Get-DeploymentStatus -Folder $folder -Cache $cache
    Assert-Equal $cache.Count 3 'a shared dashboard cache contains only valid rows'
    $cache[(Join-Path $folder 'STALE1.json')].Record.updated = (Get-Date).ToString('o')
    Assert-Equal (@(Get-DeploymentStatus -Folder $folder -Cache $cache | Where-Object Id -eq 'STALE1')[0]).State 'Running' 'unchanged files are served from cache but their display state is recalculated'
    $now = [datetime]::Now
    $aged = @(
        [pscustomobject]@{ Id = 'OLD-OK'; State = 'Succeeded'; Updated = $now.AddDays(-8) }
        [pscustomobject]@{ Id = 'NEW-OK'; State = 'Succeeded'; Updated = $now.AddDays(-2) }
        [pscustomobject]@{ Id = 'OLD-FAIL'; State = 'Failed'; Updated = $now.AddDays(-30) }
        [pscustomobject]@{ Id = 'OLD-WARN'; State = 'Warning'; Updated = $now.AddDays(-9) }
    )
    Assert-Equal ((Get-ExpiredDeployments -Rows $aged -Now $now).Id -join ',') 'OLD-OK,OLD-WARN' 'finished PCs older than 7 days leave the Dashboard; failed ones stay'
    $oldPath = Join-Path $folder 'OLD.log'
    $null = Save-DeployStatusFile -Folder $folder -Id 'OLD' -Record ([pscustomobject]@{ id = 'OLD'; state = 'Succeeded'; started = $now.AddDays(-10).ToString('o'); updated = $now.AddDays(-9).ToString('o') }) -Log 'old log'
    $expired = @(Get-ExpiredDeployments -Rows @(Get-DeploymentStatus -Folder $folder | Where-Object Id -eq 'OLD'))
    Assert-Equal $expired.Count 1 'old deployment qualifies for cleanup'
    $null = Save-DeployStatusFile -Folder $folder -Id 'OLD' -Record ([pscustomobject]@{ id = 'OLD'; state = 'Running'; started = $now.ToString('o'); updated = $now.ToString('o') }) -Log 'new log'
    Remove-DeploymentStatus -Rows $expired
    $kept = Read-StatusFile -Path $oldPath
    Assert-Equal "$($kept.Record.state)|$($kept.Log.Trim())" 'Running|new log' 'cleanup protects a newer deployment and its log'
    Remove-Item -LiteralPath $oldPath

    # Older sticks and agents write <id>.json and a plain <id>.log: read as they are while the PC still runs (its
    # first boot reads the .json), merged into one Status\<id>.log once it finished.
    $pairs = New-Item -ItemType Directory -Path (Join-Path $root 'OldPairs')
    $t = (Get-Date).AddMinutes(-20).ToString('o')
    @{ id = 'RUN1'; serial = 'RUN1'; state = 'Running'; percent = 50; started = $t; updated = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content (Join-Path $pairs.FullName 'RUN1.json')
    Set-Content (Join-Path $pairs.FullName 'RUN1.log') 'running log'
    @{ id = 'DONE1'; serial = 'DONE1'; computerName = 'PC-DONE1'; state = 'Succeeded'; percent = 100; started = $t; updated = $t; finished = $t } | ConvertTo-Json | Set-Content (Join-Path $pairs.FullName 'DONE1.json')
    Set-Content (Join-Path $pairs.FullName 'DONE1.log') 'finished log'
    $pairRows = @(Get-DeploymentStatus -Folder $pairs.FullName)
    $run = $pairRows | Where-Object Id -eq 'RUN1'; $done = $pairRows | Where-Object Id -eq 'DONE1'
    Assert-Equal "$($pairRows.Count)|$($run.State)|$([IO.File]::ReadAllText($run.LogPath).Trim())" '2|Running|running log' 'a running older pair is read with its log'
    Assert-Equal (Test-Path (Join-Path $pairs.FullName 'RUN1.json')) $true 'and left as it is'
    $merged = Read-StatusFile -Path (Join-Path $pairs.FullName 'DONE1.log')
    Assert-Equal "$(Test-Path (Join-Path $pairs.FullName 'DONE1.json'))|$($merged.Record.state)|$($merged.Log.Trim())|$($done.Id)" 'False|Succeeded|finished log|DONE1' 'a finished older pair becomes one file'
    Assert-Equal ((Get-LogProblems -Path (Join-Path $pairs.FullName 'DONE1.log')).LastLines -join '|') 'finished log' 'What happened reads only the log part'
    Remove-DeploymentStatus -Rows @($rows | Where-Object Id -eq '5CG1')
    Assert-Equal "$(Test-Path (Join-Path $folder '5CG1.json'))|$(Test-Path (Join-Path $folder '5CG1.log'))" 'False|False' 'remove deletes the status and live log'
    $null = Get-DeploymentStatus -Folder $folder -Cache $cache
    Assert-Equal $cache.Count 2 'deleted status files are removed from cache'

    Assert-Equal (Format-Duration ([timespan]::FromMinutes(75))) '1h 15m' 'durations over an hour'
    Assert-Equal (Format-Duration ([timespan]::FromSeconds(95))) '1m 35s' 'durations under an hour'
    Assert-Equal (Format-Duration 42.4) '42s' 'durations under a minute, also from seconds'

    # State agrees with Result: a finished PC whose checks found a failed application is Not ready, not Warning.
    $agree = Join-Path $root 'StatusAgree'
    New-Item -ItemType Directory -Path $agree -Force | Out-Null
    $t = (Get-Date).AddMinutes(-30).ToString('o')
    @{ id = 'NR1'; serial = 'NR1'; computerName = 'PC-NR1'; state = 'Warning'; percent = 100; started = $t; updated = $t; finished = $t; driverPack = 'Dell\Latitude 5521'
       checks = @(@{ name = 'App: Google Chrome'; result = 'Failed'; detail = 'Failed: exit 1603' }, @{ name = 'App: Zoom'; result = 'Passed'; detail = 'Installed' }) } |
        ConvertTo-Json -Depth 4 | Set-Content (Join-Path $agree 'NR1.json')
    @{ id = 'OK1'; serial = 'OK1'; computerName = 'PC-OK1'; state = 'Succeeded'; percent = 100; started = $t; updated = $t; finished = $t; driverPack = 'Dell\Latitude 5521'
       checks = @(@{ name = 'BitLocker'; result = 'Warning'; detail = 'Off' }) } |
        ConvertTo-Json -Depth 4 | Set-Content (Join-Path $agree 'OK1.json')
    $agreeRows = @(Get-DeploymentStatus -Folder $agree)
    $nr = $agreeRows | Where-Object Id -eq 'NR1'
    Assert-Equal "$($nr.State)|$($nr.Result)" 'Not ready|Not ready: Google Chrome failed' 'a failed app: State is Not ready and Result names the app'
    Assert-Equal (($agreeRows | Where-Object Id -eq 'OK1').State) 'Warning' 'a check warning turns Succeeded into Warning'
    $sum = Get-DeploymentSummary -Rows $agreeRows
    Assert-Equal "$($sum.Warning)|$($sum.Failed)" '1|1' 'Not ready counts with failed and stalled'

    # The details: one line per app, failed ones first, with the reason.
    $list = @(Get-DeployChecklist -Row $nr)
    $apps = @($list | Where-Object { $_.Item -in 'Google Chrome', 'Zoom' })
    Assert-Equal (($apps | ForEach-Object { "$($_.Item)=$($_.Result)" }) -join ',') 'Google Chrome=Failed,Zoom=OK' 'one line per app, the failed one first'
    Assert-Equal ($apps[0].Detail) 'Failed: exit 1603' 'the line gives the reason'
    Assert-Equal (@($list | Where-Object Item -eq 'Applications').Count) 0 'no Applications total line when each app has its own'
    Assert-Equal ((@($list | ForEach-Object Item))[0]) 'Windows' 'the other parts keep their order'

    # Notices: only for a PC that finished or failed since the last read; nothing on the first read.
    $prev = @{ NR1 = 'Running'; OK1 = 'Warning' }
    Assert-Equal (@(Get-DeployNotices -Rows $agreeRows -Previous $null).Count) 0 'no notice on the first read'
    $n = @(Get-DeployNotices -Rows $agreeRows -Previous $prev)
    Assert-Equal "$($n.Count)|$($n[0].Title)|$($n[0].Bad)" '1|PC-NR1 is not ready|True' 'a PC that just finished as not ready gets a notice'
    Assert-Equal $n[0].Text 'Not ready: Google Chrome failed' 'the notice says what failed'
    Assert-Equal (@(Get-DeployNotices -Rows $agreeRows -Previous @{ NR1 = 'Not ready'; OK1 = 'Warning' }).Count) 0 'no notice when nothing changed'
    Assert-Equal (@(Get-DeployNotices -Rows $agreeRows -Previous @{ OK1 = 'Warning' }).Count) 1 'a PC new on the Dashboard that already finished gets one (USB stick import)'

    # USB deploys with no network folder: the console moves the stick's status into the dashboard
    $stick = Join-Path $root 'stick'
    $dash = Join-Path $root 'dash'
    $logs = Join-Path $root 'Logs'
    New-Item -ItemType Directory -Path (Join-Path $stick 'Status'), (Join-Path $stick 'Logs'), $dash -Force | Out-Null
    $rec = { param($id, $updated) [pscustomobject]@{ id = $id; state = 'Succeeded'; started = $updated; updated = $updated } | ConvertTo-Json }
    Set-Content (Join-Path $stick 'Status\USB1.json') (& $rec 'USB1' '2026-11-16T10:00:00Z')
    Set-Content (Join-Path $stick 'Status\USB1.log') 'stick log'
    Set-Content (Join-Path $stick 'Status\OLD1.json') (& $rec 'OLD1' '2026-11-16T09:00:00Z')
    Set-Content (Join-Path $dash 'OLD1.json') (& $rec 'OLD1' '2026-11-16T11:00:00Z')
    Set-Content (Join-Path $stick 'Status\junk.json') 'not json {'
    Set-Content (Join-Path $stick 'Logs\USB1_20261116-1000_OK.log') 'final log'
    $n = Import-StickDeployStatus -StickRoot $stick -Folder $dash -LogFolder $logs
    Assert-Equal $n 1 'stick import counts the deployments it added'
    Assert-Equal "$(Test-Path (Join-Path $dash 'USB1.json'))|$((Read-StatusFile -Path (Join-Path $dash 'USB1.log')).Log.Trim())" 'False|stick log' 'an older stick''s status and live log become one file on the dashboard'
    Assert-Equal (Get-Content -Raw (Join-Path $dash 'OLD1.json')).Contains('T11:00:00Z') $true 'an older stick record does not replace a newer one'
    Assert-Equal "$(Test-Path (Join-Path $stick 'Status\USB1.json'))|$(Test-Path (Join-Path $stick 'Status\OLD1.json'))" 'False|False' 'imported records leave the stick, so cleared PCs do not come back'
    Assert-Equal (Test-Path (Join-Path $stick 'Status\junk.json')) $true 'unreadable files stay on the stick'
    Assert-Equal "$(Test-Path (Join-Path $logs 'USB1_20261116-1000_OK.log'))|$(Test-Path (Join-Path $stick 'Logs\USB1_20261116-1000_OK.log'))" 'True|True' 'final logs are copied to Deployment Logs and kept on the stick'
    Assert-Equal (Import-StickDeployStatus -StickRoot $stick -Folder $dash -LogFolder $logs) 0 'a second import adds nothing'
    Set-Content (Join-Path $stick 'Status\USB1.json') (& $rec 'USB1' '2026-11-17T10:00:00Z')
    Assert-Equal (Import-StickDeployStatus -StickRoot $stick -Folder $dash -LogFolder $logs) 1 'a newer result without its own log is imported'
    Assert-Equal (Read-StatusFile -Path (Join-Path $dash 'USB1.log')).Log '' 'the old live log is no longer shown for the new run'
    # A new stick writes Status\<id>.log: moved as it is.
    $null = Save-DeployStatusFile -Folder (Join-Path $stick 'Status') -Id 'USB2' -Record ([pscustomobject]@{ id = 'USB2'; state = 'Failed'; started = '2026-11-18T10:00:00Z'; updated = '2026-11-18T10:00:00Z' }) -Log 'usb2 log'
    Assert-Equal (Import-StickDeployStatus -StickRoot $stick -Folder $dash -LogFolder $logs) 1 'a new stick''s status file is imported'
    $usb2 = Read-StatusFile -Path (Join-Path $dash 'USB2.log')
    Assert-Equal "$($usb2.Record.state)|$($usb2.Log.Trim())|$(Test-Path (Join-Path $stick 'Status\USB2.log'))" 'Failed|usb2 log|False' 'with its log, and it leaves the stick'
    Assert-Equal (Import-StickDeployStatus -StickRoot $stick -Folder (Join-Path $stick 'Status')) 0 'a dashboard folder on the stick itself is left alone'
    Assert-Equal (Test-Path (Join-Path $stick 'Status\junk.json')) $true 'self import deletes nothing'

    Assert-Equal (Get-StatusFolder -ContentRoot $root -Settings ([pscustomobject]@{ share = @{} })) (Join-Path $root 'Status') 'console defaults to the content root Status folder'
    Assert-Equal (Get-StatusFolder -ContentRoot $root -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = '\\srv\Deploy\' } })) '\\srv\Deploy\Status' 'console reads the share Status folder when a share is set'

    # The result on the PC after first boot: the logon retry and the agent's BitLocker check
    # each change deploy-result.json, and DeployResult.txt is made again whole, so none undoes another.
    $data = Join-Path $root 'deploy-result.json'
    $txt = Join-Path $root 'DeployResult.txt'
    $dep = [pscustomobject]@{ computerName = 'PC9'; maker = 'Dell Inc.'; model = 'Latitude 5521'; driverPack = 'Dell\5521'; state = 'Succeeded' }
    $first = @([pscustomobject]@{ name = 'App: Chrome'; result = 'Failed'; detail = 'Failed: exit 1603' }, [pscustomobject]@{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' })
    Save-LocalDeployResult -Deploy $dep -Checks $first -Path $data
    Set-Content $txt (Get-DeployResultSummary -Deploy $dep -Checks $first).Text
    Assert-Equal (Update-LocalDeployResult -Results @([pscustomobject]@{ name = 'BitLocker'; result = 'Passed'; detail = 'On (Tpm)' }) -DataPath $data -ResultPath $txt) 'PC9 (Dell Inc. Latitude 5521) - Not ready: Chrome failed' 'BitLocker on: Chrome still fails'
    $v = Update-LocalDeployResult -Results @(ConvertTo-AppChecks -Results @([pscustomobject]@{ name = 'Chrome'; ok = $true; status = 'Installed'; message = 'exit 0' }) -By 'the logon retry') -DataPath $data -ResultPath $txt
    Assert-Equal $v 'PC9 (Dell Inc. Latitude 5521) - Ready' 'Chrome installed by the retry after BitLocker went on: Ready, BitLocker stays on'
    Assert-Equal ((Get-Content -Raw $txt) -match '(?m)^  OK\s+BitLocker\s+On \(Tpm\)') $true 'DeployResult.txt keeps the BitLocker line the agent passed'
    Assert-Equal (@((Get-Content -Raw $data | ConvertFrom-Json).checks).Count) 2 'deploy-result.json: one check per name'
    Assert-Equal ($null -eq (Update-LocalDeployResult -Results @() -DataPath $data -ResultPath $txt)) $true 'nothing new: nothing written'
    # A PC deployed before deploy-result.json: the line changes in place.
    $old = Join-Path $root 'old-result.txt'
    Set-Content $old ("PC8 - Ready, with warnings: BitLocker`r`n" + ('  {0,-8} {1,-13} {2}' -f 'WARNING', 'BitLocker', 'Off'))
    Assert-Equal (Update-LocalDeployResult -Results @([pscustomobject]@{ name = 'BitLocker'; result = 'Passed'; detail = 'On' }) -DataPath (Join-Path $root 'none.json') -ResultPath $old) 'PC8 - Ready' 'no deploy-result.json: the BitLocker line changes in place'
    $merged = Merge-CheckResults -Checks @([pscustomobject]@{ name = 'A'; result = 'Failed'; detail = 'x' }) -Results @([pscustomobject]@{ name = 'A'; result = 'Passed'; detail = 'y' }, [pscustomobject]@{ name = 'B'; result = 'Passed'; detail = 'z' })
    Assert-Equal (($merged | ForEach-Object { $_.name + '=' + $_.result }) -join ',') 'A=Passed,B=Passed' 'checks merge by name'
    # One result file: fields given later are kept, and an app installed again replaces its first boot install.
    $one = Join-Path $root 'one-result.json'
    Save-LocalDeployResult -Fields @{ plan = @{ bitLocker = 'Report' }; appResults = @(@{ name = 'Chrome'; ok = $false; status = 'Failed' }, @{ name = 'Zoom'; ok = $true; status = 'Installed' }) } -Path $one
    Save-LocalDeployResult -Deploy $dep -Checks @([pscustomobject]@{ name = 'App: Chrome'; result = 'Failed'; detail = 'x' }) -Path $one
    $null = Update-LocalDeployResult -Results @(ConvertTo-AppChecks -Results @([pscustomobject]@{ name = 'Chrome'; ok = $true; status = 'Installed' })) `
        -AppResults @([pscustomobject]@{ name = 'Chrome'; ok = $true; status = 'Installed' }) -DataPath $one -ResultPath (Join-Path $root 'one.txt')
    $o = Read-LocalDeployResult -Path $one
    Assert-Equal "$($o.plan.bitLocker)|$($o.deploy.computerName)|$(@($o.checks)[0].result)" 'Report|PC9|Passed' 'plan, deploy and checks live in one file'
    Assert-Equal ((@($o.appResults) | ForEach-Object { "$($_.name)=$($_.ok)" }) -join ',') 'Zoom=True,Chrome=True' 'the agent''s daily check sees the new install of Chrome'
}
finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}

# A PC's deploy history (Patrick, 2026-12-01).
$now = [datetime]'2026-11-30T08:00:00'
$hist = @(
    [pscustomobject]@{ ComputerName = 'GWHZLG3'; Serial = 'GWHZLG3'; Model = 'Dell Latitude 5521'; State = 'Succeeded'; Result = 'Ready'; AnswerFile = 'Win11-Test'; Image = 'Win11.wim'; Duration = '42 min'; Started = [datetime]'2026-11-28T10:00:10'; LogFile = 'GWHZLG3_20261128-1000_OK.log' },
    [pscustomobject]@{ ComputerName = 'PF5VT945'; Serial = 'PF5VT945'; Model = 'Lenovo T14'; State = 'Failed'; Result = 'Failed'; Started = [datetime]'2026-11-27T10:00:00' },
    [pscustomobject]@{ ComputerName = 'GWHZLG3'; Serial = 'GWHZLG3'; State = 'Not ready'; Result = 'Not ready: Chrome failed'; Started = [datetime]'2026-11-20T09:00:00' },
    [pscustomobject]@{ Serial = 'GWHZLG3'; State = 'Succeeded'; Started = [datetime]'2026-11-28T10:00:00'; IsHistory = $true; LogPath = 'GWHZLG3_20261128-1000_OK.log' },
    [pscustomobject]@{ Serial = 'GWHZLG3'; State = 'Failed'; Started = [datetime]'2026-11-28T10:00:00'; IsHistory = $true; LogPath = 'GWHZLG3_20261128-1000_FAILED.log' },
    [pscustomobject]@{ Serial = 'OLD1'; State = 'Succeeded'; Started = [datetime]'2026-10-01T10:00:00'; IsHistory = $true })
$h = @(Get-PcDeployHistory -Rows $hist -Serial 'gwhzlg3')
Assert-Equal "$($h.Count)|$($h[0])" '3|2026-11-28 10:00  Ready  Win11-Test, Win11.wim (42 min)' 'history: a shared final log is shown once, distinct deploys in one minute are kept'
Assert-Equal (@(Get-PcDeployHistory -Rows $hist -ComputerName 'PF5VT945').Count) 1 'history: by name when the serial is not known'

Complete-Tests 'All tests passed'
