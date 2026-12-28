# Plain-PowerShell tests for first boot on the deployed PC (src/FirstBootState.psm1, src/FirstBoot.ps1): a restart in
# the middle picks up after the last finished step, and the files deploy stages in C:\Temp are for admins only.
# Run: powershell -File tests\FirstBootState.Tests.ps1; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/FirstBootState.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('fbstate-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    # Progress: new, saved, read back after a "restart".
    $path = Join-Path $tmp 'firstboot-progress.json'
    $p = Read-FirstBootProgress -Path $path
    Assert-Equal "$($p.runs)|$(@($p.done).Count)|$(@($p.started).Count)" '0|0|0' 'no progress file gives a new progress'
    Set-Content -Path $path -Value '{}' -Encoding ascii
    $p = Read-FirstBootProgress -Path $path
    Assert-Equal "$($p.runs)|$(@($p.done).Count)" '0|0' "the '{}' deploy writes reads as a new progress"
    Set-Content -Path $path -Value '{"runs":1,' -Encoding ascii
    Assert-Throws { Read-FirstBootProgress -Path $path } 'an incomplete JSON checkpoint stops recovery'
    Set-Content -Path $path -Value '[]' -Encoding ascii
    Assert-Throws { Read-FirstBootProgress -Path $path } '*must contain a JSON object*' 'a JSON array is not a first boot checkpoint'
    [IO.File]::WriteAllText($path, '')
    Assert-Throws { Read-FirstBootProgress -Path $path } '*must contain a JSON object*' 'an empty checkpoint cannot start a fresh run'

    Set-Content -Path $path -Value '{}' -Encoding ascii
    $p = Read-FirstBootProgress -Path $path
    $p.runs = 1
    Assert-Equal (Get-FirstBootStepState -Progress $p -Step 'app:1') 'New' 'a step not started yet is New'
    Start-FirstBootStep -Progress $p -Step 'app:1'
    $p.appResults = @([pscustomobject]@{ name = 'Zoom'; status = 'Installed'; ok = $true; exitCode = 0; rebootNeeded = $false; message = 'exit 0' })
    Complete-FirstBootStep -Progress $p -Step 'app:1'
    Start-FirstBootStep -Progress $p -Step 'app:2'
    Save-FirstBootProgress -Progress $p -Path $path

    $again = Read-FirstBootProgress -Path $path
    Assert-Equal $again.runs 1 'the number of starts is kept'
    Assert-Equal (Get-FirstBootStepState -Progress $again -Step 'app:1') 'Done' 'a finished step stays Done after a restart'
    Assert-Equal (Get-FirstBootStepState -Progress $again -Step 'app:2') 'Interrupted' 'a step a restart cut short is Interrupted'
    Assert-Equal (Get-FirstBootStepState -Progress $again -Step 'app:3') 'New' 'steps after it are New'
    Assert-Equal "$(@($again.appResults).Count)|$(@($again.appResults)[0].name)|$(@($again.appResults)[0].ok)" '1|Zoom|True' 'results of earlier starts are kept for the checks'
    Complete-FirstBootStep -Progress $again -Step 'app:2'
    Complete-FirstBootStep -Progress $again -Step 'app:2'
    Assert-Equal "$(@($again.done).Count)|$(@($again.started).Count)" '2|2' 'a step is listed once'

    # Starts: the first and 4 restarts, then it gives up.
    $again.runs = 5
    Assert-Equal (Test-FirstBootRunsLeft -Progress $again) $true 'a fifth start still runs'
    $again.runs = 6
    Assert-Equal (Test-FirstBootRunsLeft -Progress $again) $false 'a sixth start gives up (something restarts the PC every time)'

    # Before the logon screen (SetupComplete.cmd) first boot has 45 minutes; the startup task has no limit.
    Assert-Equal "$(Test-BeforeLogonTimeUp -Elapsed ([timespan]::FromMinutes(44)))|$(Test-BeforeLogonTimeUp -Elapsed ([timespan]::FromMinutes(45)))|$(Test-BeforeLogonTimeUp -Elapsed ([timespan]::FromHours(3)) -FromTask)" 'False|True|False' 'before the logon screen: apps after 45 minutes go to the startup task'

    # Interrupted steps are not run again; an app's detection rule says whether it got installed.
    $r = Get-InterruptedAppResult -Detection ([pscustomobject]@{ HasRules = $true; Detected = $true })
    Assert-Equal $r.Status 'Installed' 'an app found installed after the restart counts as installed'
    $r = Get-InterruptedAppResult -Detection ([pscustomobject]@{ HasRules = $true; Detected = $false })
    Assert-Equal "$($r.Status)|$($r.Message -like '*not detected*')" 'Failed|True' 'an app not found after the restart failed'
    $r = Get-InterruptedAppResult -Detection ([pscustomobject]@{ HasRules = $false; Detected = $false })
    Assert-Equal "$($r.Status)|$($r.Message -like '*no detection rule*')" 'Failed|True' 'an app with no rule cannot be confirmed'
    Assert-Equal (Get-InterruptedTaskResult).Status 'Failed' 'a task the restart cut short is reported'

    # One run at a time.
    $lockPath = Join-Path $tmp 'firstboot.lock'
    $first = Get-FirstBootLock -Path $lockPath
    $second = Get-FirstBootLock -Path $lockPath
    Assert-Equal "$($null -ne $first)|$($null -eq $second)" 'True|True' 'a second run cannot take the lock while the first holds it'
    $first.Dispose()
    $third = Get-FirstBootLock -Path $lockPath
    Assert-Equal ($null -ne $third) $true 'the lock is free again once the run ends'
    $third.Dispose()
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# Admins-only rights for what deploy stages in C:\Temp.
Assert-Equal ((Get-AdminOnlyAclArgs -Path 'W:\Temp\Apps' -Folder) -join ' ') 'W:\Temp\Apps /inheritance:r /grant:r *S-1-5-32-544:(OI)(CI)F *S-1-5-18:(OI)(CI)F' 'a staged folder passes admins-only rights to what goes in it'
Assert-Equal ((Get-AdminOnlyAclArgs -Path 'W:\Temp\firstboot.json') -join ' ') 'W:\Temp\firstboot.json /inheritance:r /grant:r *S-1-5-32-544:F *S-1-5-18:F' 'a staged file is for admins and SYSTEM only'

$deploy = Get-DeployImageCode
# First boot waits for OOBE, but not forever (2026-12-15 list, item 13): after 8 hours it stops and logs why.
$fbText = [IO.File]::ReadAllText((Join-Path $repo 'src/FirstBoot.ps1'))
Assert-Equal ($fbText -match '(?s)OOBEInProgress.*TotalHours -ge 8\).*still running after 8 hours.*exit 0') $true 'first boot: the wait for Windows setup ends after 8 hours with a log line'
$lockApps = $deploy.IndexOf("Protect-StagedItem -Path `$f -Folder")
Assert-Equal ($lockApps -gt 0 -and $lockApps -lt $deploy.IndexOf("Copy-Item -LiteralPath `$appSource -Destination 'W:\Temp\Apps\'")) $true 'Apps and Tasks are locked before anything is copied in'
$staged = @(Get-FirstBootFileNames)
foreach ($f in 'FirstBoot.ps1', 'FirstBootState.psm1', 'AppPack.psm1', 'LibraryPack.psm1', 'ScriptLog.psm1', 'JsonFile.psm1', 'firstboot.json', 'firstboot-progress.json', 'firstboot.lock') {
    Assert-Equal ($staged -contains $f) $true "the first boot file list has $f"
}
Assert-Equal (@(Get-FirstBootFileNames -Scripts | Where-Object { $_ -notmatch '\.ps1$|\.psm1$' }).Count) 0 '-Scripts lists only code'
foreach ($f in Get-FirstBootFileNames -Scripts) { Assert-Equal (Test-Path (Join-Path $repo "src/$f")) $true "staged script $f is in src" }
Assert-Equal ($deploy.Contains("Copy-Item -LiteralPath (Get-FirstBootFileNames -Scripts | ForEach-Object")) $true 'deploy copies the listed scripts'
Assert-Equal ($deploy.Contains('foreach ($f in Get-FirstBootFileNames')) $true 'deploy locks the listed files'

# FirstBoot.ps1: the startup task stays until first boot has finished, and the PIN file goes at the end.
$fb = [IO.File]::ReadAllText((Join-Path $repo 'src/FirstBoot.ps1'))
$finished = $fb.LastIndexOf('Complete-FirstBootStep -Progress $progress -Step ''finished''')
$cleanupCall = $fb.LastIndexOf('Complete-FirstBootCleanup')
Assert-Equal ($fb.IndexOf('New-AppRetryPlan') -lt $finished -and $fb.IndexOf("'Deployment complete'") -lt $finished -and
    $finished -lt $cleanupCall) $true 'publication and retry staging precede the completion checkpoint and cleanup'
Assert-Equal ($fb -match '(?s)if \(\(Get-FirstBootStepState -Progress \$progress -Step ''finished''\) -eq ''Done''\) \{[^}]+Complete-FirstBootCleanup') $true 'a restart after completion resumes cleanup'
Assert-Equal ($fb.IndexOf('[IO.File]::Delete($planPath)') -lt $fb.IndexOf('schtasks.exe /Delete /TN $taskName')) $true 'the deployment plan is removed before the recovery task'
Assert-Equal ($cleanupCall -gt $fb.IndexOf('Enable-DeployBitLocker $plan.bitlocker')) $true 'the task stays while apps, tasks and BitLocker run'
Assert-Equal ($fb.Contains('firstboot.started')) $false 'no one-shot claim file any more'
# After a restart the startup task runs first boot with the logon screen up, so the built-in Administrator is turned on before any installer.
$adminOn = $fb.IndexOf("Start-FirstBootStep -Progress `$progress -Step 'options'")
# Win32_UserAccount lists every domain account on a domain-joined PC and never finished on a large domain.
Assert-Equal ($fb.Contains('Win32_UserAccount')) $false 'first boot reads local accounts with Get-LocalUser, not Win32_UserAccount'
# Before the applications: DeployEndToEnd.Tests.ps1 checks the order first boot really ran its steps in.
Assert-Equal ($adminOn -gt 0 -and $adminOn -lt $fb.IndexOf('Resume-DeployStatus')) $true 'the built-in Administrator is enabled before the status share wait'
# One unattend.xml password remover (ScriptLog.psm1) for Clear-UnattendPasswords.ps1 and FirstBoot's kept copy.
Import-Module (Join-Path $repo 'src/ScriptLog.psm1') -Force
$xml = '<unattend xmlns:wcm="urn:test"><Password><Value>Adm1n</Value><PlainText>true</PlainText></Password><Credentials><Password>J0in</Password></Credentials><Value wcm:action="add">X</Value></unattend>'
$r = Remove-UnattendPasswordText $xml
Assert-Equal ($r.Text -match 'Adm1n|J0in|>X<') $false 'unattend: every Value and Password emptied, with or without attributes'
Assert-Equal $r.Count 3 'unattend: counts what it removed'
Assert-Equal (Remove-UnattendPasswordText $r.Text).Count 0 'unattend: nothing left the second time'
Assert-Equal ($fb.Contains('Remove-UnattendPasswordText (Get-Content -Raw $unattend)')) $true 'first boot keeps its unattend copy with the shared remover'
$redacted = Remove-UnattendPasswordText '<u xmlns:d="urn:test"><d:Password><![CDATA[secret]]></d:Password ><d:Value>secret</d:Value><Other>ok</Other></u>'
Assert-Equal "$($redacted.Count)|$($redacted.Text -match 'secret')|$(([xml]$redacted.Text).u.Other)" '2|False|ok' 'namespace and CDATA credentials redacted'
Assert-Throws { Remove-UnattendPasswordText '<Password>secret' } '*invalid answer file*' 'invalid XML cannot be copied as if redacted'
# A failed Administrator enable is recorded once (options-failed), reported after a restart too, and not retried
# at every restart until the restart limit hides the real reason.
Assert-Equal ($fb -match "(?s)catch \{\s+\`$adminFailure = .+?Complete-FirstBootStep -Progress \`$progress -Step 'options-failed'") $true 'admin failure recorded as options-failed'
Assert-Equal ($fb -match "(?s)Step 'options-failed'\s+\}\s+\}\s+Complete-FirstBootStep -Progress \`$progress -Step 'options'") $true 'options step completes even when the admin enable failed'
Assert-Equal ($fb -match "Get-FirstBootStepState -Progress \`$progress -Step 'options-failed'\) -eq 'Done'") $true 'a later run still reports the admin failure'
foreach ($s in "'app:", "'task:", "'options'", "'bitlocker'", "'finished'") {
    Assert-Equal ($fb.Contains($s) -or $fb.Contains("`"$($s.Trim("'"))")) $true "first boot records the $s step"
}
# The cleanup command (defined at the top of FirstBoot.ps1, run on its own here).
$fnStart = $fb.IndexOf('function Get-FirstBootCleanupCommand')
$fnEnd = $fb.IndexOf("`nImport-Module", $fnStart)
. ([scriptblock]::Create($fb.Substring($fnStart, $fnEnd - $fnStart)))
$clean = Get-FirstBootCleanupCommand 'C:\Temp'
Assert-Equal "$($clean.Contains('"C:\Temp\FirstBoot.ps1"'))|$($clean.Contains('firstboot-progress.json'))" 'True|False' 'cleanup removes the script and keeps the finished record'
$keep = Get-FirstBootCleanupCommand 'C:\Temp' -KeepScript
Assert-Equal ($keep.Contains('"C:\Temp\FirstBoot.ps1"')) $false 'when the task could not be deleted, its script stays (admins only)'
Assert-Equal "$($keep.Contains('firstboot.lock'))|$($keep.Contains('ScriptLog.psm1'))" 'False|False' 'pending cleanup retains its protected lock and logging module'

# unattend.xml on the deployed PC: Clear-UnattendPasswords.ps1 blanks every password once OOBE is over.
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('unattend-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    $ua = Join-Path $tmp 'unattend.xml'
    [IO.File]::WriteAllText($ua, @'
<unattend><settings pass="specialize"><component name="Microsoft-Windows-UnattendedJoin"><Identification><Credentials>
<Domain>CORP</Domain><Password>J0in-Secret</Password><Username>svc-join</Username></Credentials></Identification></component></settings>
<settings pass="oobeSystem"><component name="Microsoft-Windows-Shell-Setup"><UserAccounts><AdministratorPassword>
<Value>Adm1n-Secret</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>
<AutoLogon><Password><Value>Auto-Secret</Value><PlainText>true</PlainText></Password><Username>Administrator</Username></AutoLogon>
<ComputerName>PC-01</ComputerName></component></settings></unattend>
'@)
    $logFile = Join-Path $tmp 'FirstBoot.log'
    $clear = Join-Path $repo 'src/Clear-UnattendPasswords.ps1'
    & $clear -Path $ua, (Join-Path $tmp 'missing.xml') -LogPath $logFile -NoWait -KeepTask
    $after = [IO.File]::ReadAllText($ua)
    Assert-Equal ($after -match 'Secret') $false 'unattend: every password is removed'
    Assert-Equal (([xml]$after).unattend.settings[1].component.ComputerName) 'PC-01' 'unattend: still valid XML, other settings kept'
    Assert-Equal ((Get-Content -Raw $logFile) -match 'removed 3 from') $true 'unattend: the log says how many'
    & $clear -Path $ua -LogPath $logFile -NoWait -KeepTask
    Assert-Equal ((Get-Content -Raw $logFile) -match 'none left in') $true 'unattend: a second run finds nothing to remove'
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$fb = Get-Content -Raw (Join-Path $repo 'src/FirstBoot.ps1')
Assert-Equal ($fb -match '/SC ONLOGON /RU SYSTEM') $true 'unattend: first boot creates the SYSTEM logon task'
$dp = Get-DeployImageCode
Assert-Equal ($dp -match "Protect-StagedItem -Path 'W:\\ProgramData\\ImagingTool\\Clear-UnattendPasswords\.ps1'") $true 'unattend: the script is staged for admins only'
Assert-Equal ($dp -match "(?s)\`$folder = 'W:\\ProgramData\\ImagingTool\\Sysprep'\s+New-Item[^\r\n]*\s+(#[^\r\n]*\s+)?Protect-StagedItem -Path \`$folder -Folder\s+Copy-Item") $true 'sysprep at deploy: its folder (unattend.xml with passwords) is for admins only before anything goes in'
Assert-Equal ($dp -match "(?s)if \(\`$t\.Phase -eq 'FIRSTLOGON'\) \{ Protect-StagedItem -Path \`$dest -Folder -UsersRead \}\s+Copy-Item -LiteralPath \`$t\.Folder") $true 'FIRSTLOGON tasks: Users may read them, not change them, before they are copied'
Assert-Equal ($dp -match "S-1-5-32-545:\`$\(if \(\`$Folder\) \{ '\(OI\)\(CI\)RX' \}") $true 'FIRSTLOGON tasks: Users get read and run only'

# The scripts that run on their own write their log through ScriptLog.psm1, staged next to each of them.
foreach ($f in 'FirstBoot.ps1', 'Clear-UnattendPasswords.ps1', 'Invoke-SysprepAtDeploy.ps1') {
    $text = Get-Content -Raw (Join-Path $repo "src/$f")
    Assert-Equal ($text -match "ScriptLog\.psm1" -and $text -match 'Write-ScriptLog') $true "$f logs through ScriptLog.psm1"
}
foreach ($staged in "(Join-Path `$PSScriptRoot 'SysprepAtDeploy.psm1'), (Join-Path `$PSScriptRoot 'ScriptLog.psm1')",
                    "(Join-Path `$PSScriptRoot 'Clear-UnattendPasswords.ps1'), (Join-Path `$PSScriptRoot 'ScriptLog.psm1')") {
    Assert-Equal ($dp.Contains($staged)) $true "deploy stages ScriptLog.psm1: $staged"
}
$logFile = Join-Path ([IO.Path]::GetTempPath()) ("scriptlog-" + [guid]::NewGuid() + "/x/test.log")
Import-Module (Join-Path $repo 'src/ScriptLog.psm1') -Force
Write-ScriptLog -Path $logFile -Message 'hello' -Prefix '[INFO] '
Write-ScriptLog -Path '' -Message 'nowhere'
Assert-Equal ((Get-Content $logFile) -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d \[INFO\] hello$') $true 'a log line: time, prefix, message; the folder is made'
Remove-Item (Split-Path (Split-Path $logFile)) -Recurse -Force

# Failed applications: installed again silently by the agent, hourly (Invoke-AppRetryPlan).
$apps = @([pscustomobject]@{ name = 'Google Chrome'; command = 'chrome.cmd' }, [pscustomobject]@{ name = 'Zoom'; command = 'zoom.cmd' })
$results = @([pscustomobject]@{ name = 'Google Chrome'; ok = $false; status = 'Failed'; message = 'exit 1603' }, [pscustomobject]@{ name = 'Zoom'; ok = $true; status = 'Installed' })
$rp = New-AppRetryPlan -Applications $apps -AppResults $results -Deploy ([pscustomobject]@{ computerName = 'PC1' }) -Checks @() -Status ([pscustomobject]@{ folder = '\\srv\s\Status'; id = 'ABC' })
Assert-Equal "$(@($rp.apps).Count)|$($rp.apps[0].name)|$($rp.apps[0].command)|$($rp.attempts)|$($rp.maxAttempts)" '1|Google Chrome|chrome.cmd|0|3' 'only the failed app is retried, with its app.json, up to 3 tries'
Assert-Equal ($null -eq (New-AppRetryPlan -Applications $apps -AppResults @($results[1]))) $true 'nothing failed: no retry'
$fb = Get-Content -Raw (Join-Path $repo 'src/FirstBoot.ps1')
Assert-Equal ($fb -match '(?s)\$agentHere = .{0,200}no agent on this PC to install them again') $true 'no agent: no retry, the log says so'
Assert-Equal ($fb -notmatch 'schtasks[^\r\n]*RetryApps') $true 'no logon task'
Assert-Equal ($fb.IndexOf('New-AppRetryPlan') -lt $cleanupCall) $true 'the failed packs move before C:\Temp is cleared'
Assert-Equal ($fb -match '(?s)Get-AdminOnlyAclArgs -Path \$retryDir -Folder\s+& icacls.exe @acl[^\r\n]*\s+if \(\$LASTEXITCODE -ne 0\) \{ throw') $true 'the retry folder is for admins only before anything goes in'
$dp = Get-DeployImageCode
$agentText = Get-Content -Raw (Join-Path $repo 'src/ImagingAgent.ps1')
Assert-Equal ($agentText -match "Invoke-AppRetryPlan -By 'the agent' -WaitMinutes 0 -MinMinutes 60") $true 'the agent retries hourly and never waits on another install'
Assert-Equal ($fb -match '(?s)DeployResult\.txt.{0,400}Save-LocalDeployResult -Deploy \$deployInfo -Checks \$checkResults') $true 'first boot keeps what DeployResult.txt is made from'

# The retry itself, on this PC: a folder like first boot makes, one app that installs now. Only on CI (it writes
# C:\Windows\Temp\DeployResult.txt, as on a deployed PC).
if ($env:CI -or $env:IMAGING_E2E) {
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ('retry-' + [guid]::NewGuid().ToString('N'))
  try {
    $kit = Join-Path $tmp 'RetryApps'
    New-Item -ItemType Directory -Path (Join-Path $kit 'Apps\Retry-App') -Force | Out-Null
    $marker = Join-Path $tmp 'retry-installed.txt'
    $status = Join-Path $tmp 'Status'
    New-Item -ItemType Directory -Path $status -Force | Out-Null
    @{ id = 'RETRY1'; serial = 'RETRY1'; state = 'Warning'; warnings = @('Retry-App failed (Failed)')
       checks = @(@{ name = 'App: Retry-App'; result = 'Failed'; detail = 'Failed: exit 1' }) } | ConvertTo-Json -Depth 4 | ForEach-Object { Set-StatusFixture (Join-Path $status 'RETRY1.log') $_ }
    $plan = New-AppRetryPlan -Applications @([pscustomobject]@{ name = 'Retry-App'; command = "echo installed> `"$marker`"" }) `
        -AppResults @([pscustomobject]@{ name = 'Retry-App'; ok = $false; status = 'Failed'; message = 'exit 1' }) `
        -Deploy ([pscustomobject]@{ computerName = 'RETRY-PC'; state = 'Succeeded'; driverPack = 'Dell\x' }) `
        -Checks @([pscustomobject]@{ name = 'App: Retry-App'; result = 'Failed'; detail = 'Failed: exit 1' }) -Status ([pscustomobject]@{ folder = $status; id = 'RETRY1' })
    $plan | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $kit 'retry.json') -Encoding utf8
    # A PC deployed before deploy-result.json: the retry starts it from its plan.
    $dataFile = Join-Path $env:ProgramData 'ImagingTool\deploy-result.json'
    Remove-Item -LiteralPath $dataFile -Force -ErrorAction SilentlyContinue
    # The agent's call (Invoke-FailedAppsRetry in ImagingAgent.ps1), in Windows PowerShell like on the PC.
    $retryLogFile = Join-Path $tmp 'retry.log'
    $cmd = "Import-Module '$repo\src\ScriptLog.psm1'; Import-Module '$repo\src\DeployStatus.psm1'; Import-Module '$repo\src\AppPack.psm1'; " +
        "`$log = { param(`$m) Write-ScriptLog -Path '$retryLogFile' -Message `$m }; " +
        "`$null = Invoke-AppRetryPlan -Dir '$kit' -By 'the agent' -WaitMinutes 0 -Log `$log -OnResults { param(`$Plan, `$Results) Publish-AppRetryResults -Plan `$Plan -Results `$Results -By 'the agent' -Log `$log }"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $cmd
    Assert-Equal (Test-Path $dataFile) $true 'the retry keeps what DeployResult.txt is made from'
    Remove-Item -LiteralPath $dataFile -Force -ErrorAction SilentlyContinue
    $retryLog = Get-Content -Raw $retryLogFile
    Assert-Equal (Test-Path $marker) $true "the retry installs the failed app (log: $retryLog)"
    Assert-Equal ($retryLog -match 'Every application is installed now') $true 'the log says it is done'
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    $row = (Read-DeployStatusRecord -Folder $status -Id 'RETRY1').Record
    Assert-Equal "$($row.state)|$(@($row.checks)[0].result)|$(@($row.warnings).Count)" 'Succeeded|Passed|0' 'the Dashboard row is Succeeded, the app passes'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'RETRY1.log')) -match 'Retry-App installed') $true 'its live log says so'
    Assert-Equal ((Get-Content -Raw "$env:WINDIR\Temp\DeployResult.txt") -match '^RETRY-PC - Ready') $true 'DeployResult.txt says Ready now'
    Assert-Equal (Test-Path $kit) $false 'the retry folder is removed once every app is in'
  } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
} else { Write-Host 'SKIP running the retry: it writes to C:\Windows\Temp (set IMAGING_E2E=1).' -ForegroundColor Yellow }

# gpupdate /force can ask "OK to restart? (Y/N)" before the logon screen and wait all night (5CD5486G4X, 2026-12-22):
# it gets "N" on its input and a time limit, and the backup loop never runs gpupdate.exe directly.
$gpFn = $fb.Substring($fb.IndexOf('function Invoke-ComputerGpupdate'))
$gpFn = $gpFn.Substring(0, $gpFn.IndexOf('function Enable-DeployBitLocker'))
Assert-Equal ($gpFn -match '-RedirectStandardInput' -and $gpFn -match 'WaitForExit\(\$Seconds' -and $gpFn -match '\.Kill\(\)') $true 'gpupdate gets an answer on its input and a time limit'
Assert-Equal ($gpFn -match '\.Kill\(\); \[void\]\$p\.WaitForExit\(' -and $gpFn -match 'try \{ if \(\[IO\.File\]::Exists\(\$f\)\) \{ \[IO\.File\]::Delete\(\$f\) \} \} catch \{ Write-RunLog') $true 'a stopped gpupdate is waited for, and its file cleanup never throws'
Assert-Equal ([regex]::Matches($fb, '& gpupdate\.exe').Count) 0 'first boot never waits on gpupdate.exe without a time limit'

& {
    $loop = [scriptblock]::Create($fb).Ast.Find({
        param($node)
        $node -is [Management.Automation.Language.ForEachStatementAst] -and $node.Extent.Text.StartsWith('foreach ($delay in')
    }, $true)
    $probe = [scriptblock]::Create($loop.Extent.Text)
    $plan = @{ status = @{ folder = 'test'; id = 'test' } }
    function Resume-DeployStatus { $trial.calls++; $trial.calls -eq $trial.ready }
    function Start-Sleep { param($Seconds) $trial.wait += $Seconds }
    foreach ($ready in 1, 2, 99) {
        $trial = @{ calls = 0; wait = 0; ready = $ready }
        & $probe
        Assert-Equal "$($trial.calls)|$($trial.wait)" (@{ 1 = '1|0'; 2 = '2|2'; 99 = '6|50' }[$ready]) 'status retry waits only between probes'
    }
}
& {
    $folder = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))))
    try {
        $rp = @{ KeyProtectorId = 'new'; RecoveryPassword = '' }
        Assert-Throws { Save-RecoveryKeyFile $folder.FullName 'pc.txt' '' $rp } '*incomplete*' 'empty recovery password cannot count as escrow'
        $rp.RecoveryPassword = (@('000011') * 8) -join '-'
        $first = Save-RecoveryKeyFile $folder.FullName 'pc.txt' '' $rp
        $rp.KeyProtectorId = 'second'
        $next = Save-RecoveryKeyFile $folder.FullName 'pc.txt' '' $rp
        Assert-Equal ([IO.File]::ReadAllText($first) -match 'ID: new') $true 'redeploy preserves previous recovery record'
        Assert-Equal ([IO.File]::ReadAllText($next) -match 'ID: second') $true 'redeploy stores the second protector separately'
    } finally { $folder.Delete($true) }
}

# Run the real backup loop with no access to drives, AD or encryption.
& {
    $fn = [scriptblock]::Create($fb).Ast.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Enable-DeployBitLocker'
    }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    function Write-RunLog { }
    function Get-BitLockerVolume { @{ VolumeStatus = 'FullyDecrypted' } }
    function Get-Tpm { @{ TpmPresent = $true; TpmReady = $true } }
    function Add-BitLockerKeyProtector { @{ KeyProtector = [pscustomobject]@{ KeyProtectorType = 'RecoveryPassword'; KeyProtectorId = 'mock' } } }
    function Remove-BitLockerKeyProtector { $trial.removed++ }
    function Enable-BitLocker { $trial.enabled++ }
    function Start-Sleep { $trial.sleeps++ }
    # The PC's own policy: $trial.local says whether the domain left it free to set (no OSRecovery value).
    function Set-BitLockerADBackupPolicy { $trial.localSet++; [bool]$trial.local }
    function Invoke-ComputerGpupdate {
        $trial.gp++
        [pscustomobject]@{ ExitCode = $trial.gpExit; Text = $(if ($trial.gpExit) { 'Computer policy could not be updated successfully.' } else { '' }) }
    }
    function Backup-BitLockerKeyProtector {
        $trial.calls++
        if ($trial.calls -le $trial.failures) { throw $trial.message }
    }
    $cfg = @{ backupToAD = $true; requireBackup = $true }
    foreach ($message in 'controller unavailable', 'Group Policy does not permit the storage of recovery information to Active Directory.',
        ('La strat{0}gie de groupe ne permet pas le stockage des informations de r{0}cup{0}ration dans Active Directory.' -f [char]233)) {
        foreach ($local in $false, $true) {
            $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 4; message = $message; gp = 0; gpExit = 0; local = $local; localSet = 0 }
            $script:backupFailure = $null
            Assert-Throws { Enable-DeployBitLocker $cfg } '*could not be backed up*' 'required escrow fails closed'
            $expected = if ($message -like 'controller*') { '4|3|0|0' } elseif ($local) { '3|0|1|1' } else { '2|0|1|1' }
            Assert-Equal "$($trial.calls)|$($trial.sleeps)|$($trial.gp)|$($trial.localSet)" $expected 'sleep only between transient retries; a policy refusal sets the local policy once (when no policy sets it), then fetches Group Policy once, each followed by one more try'
            Assert-Equal "$($trial.removed)|$($trial.enabled)|$($script:backupFailure.result)" '1|0|Failed' 'rollback and report missing backup'
        }
    }
    # The domain has no BitLocker recovery policy (gpupdate brings nothing): the PC's own policy allows the AD backup.
    $script:backupFailure = $null
    $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 2; message = 'Group Policy does not permit the storage of recovery information to Active Directory.'; gp = 0; gpExit = 0; local = $true; localSet = 0 }
    Enable-DeployBitLocker $cfg
    Assert-Equal "$($trial.calls)|$($trial.gp)|$($trial.localSet)|$($trial.enabled)|$($trial.removed)" '3|1|1|1|0' 'no domain recovery policy: local policy set, backup succeeds, BitLocker enabled'
    # Just joined, no policy on the PC yet (GWHZLG3 2026-12-22): the PC's own policy at once, no 3-minute gpupdate.
    $script:backupFailure = $null
    $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 1; message = 'Group Policy does not permit the storage of recovery information to Active Directory.'; gp = 0; gpExit = 0; local = $true; localSet = 0 }
    Enable-DeployBitLocker $cfg
    Assert-Equal "$($trial.calls)|$($trial.gp)|$($trial.localSet)|$($trial.enabled)" '2|0|1|1' 'no policy yet: local policy first, no gpupdate, backup succeeds'
    # A policy on the PC says no: gpupdate fetches the domain's, and the backup then works.
    $script:backupFailure = $null
    $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 1; message = 'Group Policy does not permit the storage of recovery information to Active Directory.'; gp = 0; gpExit = 0; local = $false; localSet = 0 }
    Enable-DeployBitLocker $cfg
    Assert-Equal "$($trial.calls)|$($trial.gp)|$($trial.enabled)|$($trial.removed)" '2|1|1|0' 'policy not there yet: gpupdate, backup succeeds, BitLocker enabled'
    # gpupdate fails or is stopped: logged, the backup is still tried again (it used to end the BitLocker step).
    $script:backupFailure = $null
    $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 1; message = 'Group Policy does not permit the storage of recovery information to Active Directory.'; gp = 0; gpExit = 1; local = $false; localSet = 0 }
    Enable-DeployBitLocker $cfg
    Assert-Equal "$($trial.calls)|$($trial.gp)|$($trial.enabled)|$($trial.removed)" '2|1|1|0' 'a gpupdate error does not stop the BitLocker step'
    $script:backupFailure = $null
    $trial = @{ calls = 0; sleeps = 0; removed = 0; enabled = 0; failures = 1; message = 'network down'; gp = 0; gpExit = 0; local = $false; localSet = 0 }
    Enable-DeployBitLocker $cfg
    Assert-Equal "$($trial.calls)|$($trial.sleeps)|$($trial.enabled)" '2|1|1' 'transient failure recovers before enabling'
    $old = [pscustomobject]@{ KeyProtectorType = 'RecoveryPassword'; KeyProtectorId = 'old' }
    $new = [pscustomobject]@{ KeyProtectorType = 'RecoveryPassword'; KeyProtectorId = 'new' }
    function Get-BitLockerVolume { @{ VolumeStatus = 'FullyDecrypted'; KeyProtector = @($old) } }
    function Add-BitLockerKeyProtector { @{ KeyProtector = $returned } }
    function Backup-BitLockerKeyProtector { param($KeyProtectorId) $trial.id = $KeyProtectorId }
    $returned = @($new, $old)
    Enable-DeployBitLocker $cfg
    Assert-Equal $trial.id 'new' 'the new protector is selected even when the old one is last'
    $returned = @($old)
    $trial.enabled = 0
    Assert-Throws { Enable-DeployBitLocker $cfg } '*unique new*' 'an existing protector is never mistaken for a new one'
    Assert-Equal "$($trial.enabled)|$($trial.removed)|$($script:backupFailure.result)" '0|0|Failed' 'no encryption or removal on ambiguous result'
}

# Exercise first boot's checkpoint logic without invoking encryption cmdlets.
& {
    $block = [scriptblock]::Create($fb).Ast.Find({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Extent.Text.StartsWith('if ($plan.bitlocker -and -not $giveUp')
    }, $true)
    $step = [scriptblock]::Create($block.Extent.Text)
    $progress = New-FirstBootProgress
    $plan = @{ bitlocker = @{ enabled = $true } }
    $giveUp = $false
    $trial = @{ calls = 0; partial = $false }
    function Write-RunLog { }
    function Save-Progress { }
    function Start-Sleep { }
    function Enable-DeployBitLocker {
        $trial.calls++
        $script:protectorChangeStarted = $trial.partial
        if ($trial.calls -eq 1) { throw 'simulated failure' }
    }
    & $step
    Assert-Equal "$($trial.calls)|$(Get-FirstBootStepState $progress 'bitlocker')" '2|Done' 'BitLocker: retry one transient read failure and checkpoint only success'
    $progress = New-FirstBootProgress
    $trial.calls = 0; $trial.partial = $true
    & $step
    Assert-Equal $trial.calls 1 'BitLocker: never repeat an interrupted protector change immediately'
    Assert-Equal ((Get-FirstBootStepState $progress 'bitlocker') -eq 'Done') $false 'BitLocker: a failed change is not marked complete'
}

# BitLocker recovery key file name (2026-12-15 list, item 9): an empty serial threw after the recovery protector was added.
Assert-Equal (Get-RecoveryKeyFileName -ComputerName 'PC01' -Serial ' 5CD123 ') 'PC01_5CD123.txt' 'computer and serial'
Assert-Equal (Get-RecoveryKeyFileName -ComputerName 'PC01' -Serial '') 'PC01.txt' 'no serial: the computer name alone'
Assert-Equal (Get-RecoveryKeyFileName -ComputerName 'PC01' -Serial $null) 'PC01.txt' 'a null serial does not throw'
Assert-Equal (Get-RecoveryKeyFileName -ComputerName 'PC01' -Serial 'AB/12:3') 'PC01_AB-12-3.txt' 'characters a file name cannot hold'
$fb = [IO.File]::ReadAllText((Join-Path $repo 'src/FirstBoot.ps1'))
Assert-Equal ($fb -match 'SerialNumber\.Trim\(\)') $false 'first boot never calls Trim on a serial that can be empty'
Assert-Equal ($fb -match '\$takeOver' -and $fb -match 'Add-BitLockerKeyProtector -MountPoint \$mount -TpmProtector') $true 'Windows device encryption with no protector is taken over (TPM added), not left as is'

Complete-Tests 'All first boot state tests passed.'
