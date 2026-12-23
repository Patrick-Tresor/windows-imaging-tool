# Tests for src/LogProblems.psm1: reading a log and saying what went wrong (the What happened window).
# Run: powershell -File tests/LogProblems.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/LogProblems.psm1') -Force

# Line kinds: the deploy log's levels, first boot's plain lines, transcripts.
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 [INFO] Applying the image').Severity $null 'INFO line is not a problem'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 [INFO] 0 FAILED, 12 copied') $null 'a line with its own INFO level is taken at its word'
$k = Get-LogLineKind '2026-12-13 10:00:00 [ERROR] dism.exe exited with code 2'
Assert-Equal $k.Severity 'Error' 'ERROR line'
Assert-Equal $k.Text 'dism.exe exited with code 2' 'date and level taken off'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 [WARN] BitLocker is off').Severity 'Warning' 'WARN line'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 [ERROR] [Run] sysprep failed').Text 'sysprep failed' 'sysprep stage tag taken off'
Assert-Equal (Get-LogLineKind '  Error: 0x800f081f') $null 'indented tool output is context, not a problem'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 > dism.exe /Apply-Image') $null 'the command itself is not a problem'
Assert-Equal (Get-LogLineKind 'WARNING: No WinPE driver could be added').Severity 'Warning' 'transcript warning'
Assert-Equal (Get-LogLineKind 'ERROR: copype failed').Text 'copype failed' 'transcript error'
Assert-Equal (Get-LogLineKind 'PS>TerminatingError(): "The USB stick would not deploy"').Text 'The USB stick would not deploy' 'transcript terminating error'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00   Zoom FAILED (Failed): exit 1603').Severity 'Error' 'first boot app line (spaces after the time) is a problem'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 Zoom FAILED (Failed): exit 1603').Severity 'Error' 'first boot FAILED line'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 Installed 3 apps, none failed').Severity $null 'lower-case "failed" in a normal sentence is not a problem'
Assert-Equal (Get-LogLineKind '2026-12-13 10:00:00 AD backup attempt 1 failed: no DC').Severity 'Warning' 'a retried attempt is a warning'
Assert-Equal (Get-LogLineKind ('2026-12-23 09:00:00   AD backup attempt 1 refused by policy (normal right after the domain join): La strat{0}gie de groupe ne permet pas le stockage des informations de r{0}cup{0}ration dans Active Directory. L{1}op{0}ration n{1}a pas {0}t{0} tent{0}e.' -f [char]233, [char]0x2019)) $null 'first boot: the expected policy refusal before the local policy is not a problem'
Assert-Equal (Get-LogLineKind '**********************') $null 'transcript header'
Assert-Equal (Get-LogLineKind "WARNING: The names of some imported commands from the module 'ConsoleData' include unapproved verbs that might make them less discoverable.") $null 'PowerShell''s unapproved-verbs notice is noise'

# A transcript header names WinRM (WSManStackVersion, PSRemotingProtocolVersion): it must not explain a problem
# below it as 'remoting is off' (a network boot build log said so on 2026-12-17).
$transcript = @(
    '**********************'
    'Windows PowerShell transcript start'
    'BuildVersion: 10.0.26100.10248'
    'CLRVersion: 4.0.30319.42000'
    'WSManStackVersion: 3.0'
    'PSRemotingProtocolVersion: 2.3'
    'SerializationVersion: 1.1.0.1'
    '**********************'
    "WARNING: The names of some imported commands from the module 'ConsoleData' include unapproved verbs that might make them less discoverable."
    'WARNING: No WinPE driver could be added'
)
$r = Get-LogProblems -Lines $transcript
Assert-Equal $r.Problems.Count 1 'only the real warning is listed'
Assert-Equal $r.Problems[0].Message 'No WinPE driver could be added' 'the real warning'
Assert-Equal ($r.Problems[0].Title -eq "The console can't talk to that PC") $false 'the transcript header does not make it a remoting problem'
Assert-Equal (@($r.Problems[0].Lines | Where-Object { $_ -match 'WSMan|PSRemoting' }).Count) 0 'header lines are not shown as the lines around it'

# Every rule must be true for the line it explains (2026-12-17: check each warning is really what it says).
function Get-RuleTitle([string]$Text, [string[]]$Context = @()) { $r = Find-KnownProblem -Text $Text -Context $Context; if ($r) { $r.Title } }
Assert-Equal (Get-RuleTitle 'No Windows found on the disk. If BitLocker is on in the VM, turn it off there') $null 'a hint that names BitLocker is not "BitLocker was not turned on"'
Assert-Equal (Get-RuleTitle 'BitLocker NOT enabled: TPM present False, ready False.') 'BitLocker was not turned on' 'BitLocker NOT enabled'
Assert-Equal (Get-RuleTitle 'BitLocker FAILED: the TPM is locked out') 'BitLocker was not turned on' 'BitLocker FAILED'
Assert-Equal (Get-RuleTitle 'DotNet-Desktop-Runtime-8 FAILED: .NET 8 download exit 1603') 'A program reported a failure' 'the .NET installer failing is not "an app needs .NET 8"'
Assert-Equal (Get-RuleTitle 'Dell-CommandUpdate FAILED (Failed): exit 4') 'A program reported a failure' 'exit 4 alone is not .NET'
Assert-Equal (Get-RuleTitle 'Dell Command Update FAILED: exit code 4') 'An app needs the .NET 8 Desktop Runtime' 'Dell Command Update exit 4 is .NET'
Assert-Equal (Get-RuleTitle 'Copied 13264 MB, FAILED at the end') 'A program reported a failure' 'a size with 1326 in it is not a bad password'
Assert-Equal (Get-RuleTitle 'Copied 21355 files, FAILED at the end') 'A program reported a failure' 'a count with 1355 in it is not a domain problem'
Assert-Equal (Get-RuleTitle 'net use failed: System error 1326') 'The user name or password was refused' 'error 1326 is a bad password'
Assert-Equal (Get-RuleTitle 'dism.exe exited with code 53') 'The network to the share dropped' 'DISM 53 is the share lost mid-apply (X1 Yoga, 2026-12-21)'
Assert-Equal (Get-RuleTitle 'dism.exe exited with code 5') 'DISM stopped with an error' 'other DISM codes keep the general DISM rule'
Assert-Equal (Get-RuleTitle 'dism.exe exited with code 530') 'DISM stopped with an error' 'a longer code starting with 53 is not the network'
Assert-Equal ((Get-RuleTitle 'Oscdimg exit 5: the ISO file is open in Explorer') -eq 'The Windows ADK is missing or incomplete') $false 'an Oscdimg error is not "ADK missing" by itself'
Assert-Equal (Get-RuleTitle 'copype failed') 'The Windows ADK is missing or incomplete' 'copype failed'
Assert-Equal (Get-RuleTitle 'The Windows PE add-on for the ADK is not installed.') 'The Windows ADK is missing or incomplete' 'WinPE add-on not installed'
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 Trying PowerShell remoting (WinRM) on PC1', '2026-12-13 10:00:01 ERROR: Could not copy the agent: disk is full')
Assert-Equal $r.Problems[0].Title 'A disk ran out of space' 'the message itself decides, not a WinRM step line above it'
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 Checking WinRM on PC1', '2026-12-13 10:00:01 [ERROR] Step stopped')
Assert-Equal $r.Problems[0].Cause '' 'a step line above an unexplained error gives it no reason'
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 > dism.exe /Add-Package', '  Error: 0x800f081f', '2026-12-13 10:00:01 [ERROR] Adding the update stopped')
Assert-Equal $r.Problems[0].Title 'Windows could not find the files it needed' 'the failed program''s own output (indented) still explains it'



# A failed deploy: the error is explained by a known rule, and the lines before it are kept.
$deploy = @(
    '2026-12-13 10:00:00 [INFO] Deploy started'
    '2026-12-13 10:00:05 [INFO] Looking for the internal disk'
    '2026-12-13 10:00:06 [WARN] Disk 1 is USB: skipped'
    '2026-12-13 10:00:07 [ERROR] No internal disk found, so nothing was erased.'
)
$r = Get-LogProblems -Lines $deploy -Noun 'deployment'
Assert-Equal $r.Verdict 'Failed' 'an ERROR line fails the run'
Assert-Equal $r.Problems[0].Title "WinPE can't see the PC's disk" 'known problem title'
Assert-Equal ([bool]$r.Problems[0].Fix) $true 'known problem has a fix'
Assert-Equal $r.Problems[0].Severity 'Error' 'errors come before warnings'
Assert-Equal $r.Problems[1].Severity 'Warning' 'then the warnings'
Assert-Equal ($r.Problems[0].Lines -join '|' -like '*Looking for the internal disk*') $true 'the lines before the problem are kept'
Assert-Equal ($r.Headline -like "The deployment failed. WinPE can't see the PC's disk.") $true "headline: $($r.Headline)"
Assert-Equal $r.Started ([datetime]'2026-12-13 10:00:00') 'first time stamp'
Assert-Equal $r.Ended ([datetime]'2026-12-13 10:00:07') 'last time stamp'

# The same message ten times (a retry loop) is one problem with a count.
$retries = 1..10 | ForEach-Object { "2026-12-13 10:0$($_ % 10):00 [WARN] Download of Dell-CommandUpdate failed: HTTP 403 (try $_ of 10)" }
$r = Get-LogProblems -Lines $retries
Assert-Equal $r.Problems.Count 1 'one problem for the same message repeated'
Assert-Equal $r.Problems[0].Count 10 'with its count'
Assert-Equal $r.Problems[0].Title 'The download was refused (403)' '403 rule'
Assert-Equal $r.Verdict 'Warnings' 'warnings only'
Assert-Equal $r.Headline 'The job finished with 1 warning.' 'warning headline'

# Nothing wrong.
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 [INFO] Done')
Assert-Equal $r.Verdict 'Ok' 'clean log'
Assert-Equal $r.Problems.Count 0 'no problems'

# No log at all.
$r = Get-LogProblems -Path (Join-Path ([IO.Path]::GetTempPath()) "nolog-$([guid]::NewGuid()).log")
Assert-Equal $r.Verdict 'NoLog' 'a missing log'

# The job failed but its log has no error line: the job's own error and step are the problem.
$r = Get-LogProblems -Lines @('Copying files', 'Copied 12 of 40') -Failed -FailedStep 'Copying to the stick' -ErrorMessage 'The volume for a file has been externally altered so that the opened file is no longer valid.' -Noun 'USB stick build'
Assert-Equal $r.Verdict 'Failed' 'job failed'
Assert-Equal $r.Problems[0].Title 'The stick changed while it was being written' 'the job error is explained'
Assert-Equal ($r.Headline -like 'The USB stick build failed while: Copying to the stick.*') $true "headline names the step: $($r.Headline)"

# The job stopped with nothing in the log and no error: say so, and the last lines are there.
$r = Get-LogProblems -Lines @('Step one', 'Step two') -Failed -Noun 'capture'
Assert-Equal $r.Problems.Count 0 'no problem line'
Assert-Equal ($r.Headline -like 'The capture stopped before the end*') $true 'stopped headline'
Assert-Equal $r.LastLines.Count 2 'last lines kept'

# A failed run puts its last error first: that is the one that stopped it.
$r = Get-LogProblems -Lines @('ERROR: first thing', 'ERROR: Access is denied') -Failed
Assert-Equal $r.Problems[0].Title 'Access was denied' 'last error first'

# An unknown message gets a title from its first sentence and no made-up cause.
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 [ERROR] The frobnicator stalled. It was red.')
Assert-Equal $r.Problems[0].Title 'The frobnicator stalled' 'title from the first sentence'
Assert-Equal $r.Problems[0].Cause '' 'no cause invented'

# A context line explains only with a specific rule, never the generic ones.
$r = Get-LogProblems -Lines @('2026-12-13 10:00:00 [INFO] Server timed out once', '2026-12-13 10:00:01 [ERROR] Step stopped')
Assert-Equal $r.Problems[0].Cause '' 'generic rule not taken from a context line'

# The text for Copy.
$r = Get-LogProblems -Lines $deploy -Noun 'deployment' -Path 'X:\Windows\Temp\Deploy.log'
$t = Format-LogProblemsText -Report $r -Title 'PC-0042'
Assert-Equal ($t -like "PC-0042*The deployment failed*Log: X:\Windows\Temp\Deploy.log*1. Problem: WinPE can't see*What to do:*2. Warning:*") $true 'copy text'

# A log being written is still readable (shared read).
$tmp = Join-Path ([IO.Path]::GetTempPath()) "logproblems-$([guid]::NewGuid()).log"
$fs = [IO.File]::Open($tmp, 'Create', 'Write', 'ReadWrite')
try {
    $b = [Text.Encoding]::UTF8.GetBytes("2026-12-13 10:00:00 [ERROR] Access is denied`r`n")
    $fs.Write($b, 0, $b.Length); $fs.Flush()
    $r = Get-LogProblems -Path $tmp
    Assert-Equal $r.Verdict 'Failed' 'reads a log still open for writing'
} finally { $fs.Dispose(); Remove-Item -LiteralPath $tmp -Force }

# Nothing opens a log in Notepad any more except Open full log in the What happened windows.
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' }) {
    if ($f.Name -in 'ProblemWindow.ps1', 'DeployProgress.psm1', 'Requirements.psm1', 'AppPack.psm1') { continue }
    $code = Get-Content -Raw -LiteralPath $f.FullName
    Assert-Equal ($code -match '(?i)notepad(\.exe)?[''"]?\s+-ArgumentList|Start-Process\s+(-FilePath\s+)?[''"]?notepad|Invoke-Item\s+-LiteralPath\s+\$path') $false "$($f.Name): no log opened in Notepad"
}
$dp = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/DeployProgress.psm1')
Assert-Equal ([regex]::Matches($dp, '(?i)notepad\.exe').Count) 1 'WinPE: Notepad only behind Open full log'
$pw = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/ProblemWindow.ps1')
Assert-Equal ($pw -match 'GetNewClosure') $false 'What happened window: handlers read the window''s Tag, no closures'
$console = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/ImagingConsole.ps1')
Assert-Equal ($console -match "LogProblems\.psm1" -and $console -match "ProblemWindow\.ps1") $true 'the console loads the What happened window'
$bp = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/BuildProgress.xaml')
Assert-Equal ($bp -match 'Tag="log"[^>]*Content="What happened"') $true 'Progress cards: What happened button'
$cw = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/CaptureWizard.xaml')
Assert-Equal ($cw -match 'x:Name="BtnCheckLog" Content="What happened"') $true 'capture wizard disk check: What happened button'

# The windows themselves (Windows only: WPF in the console, WinForms in WinPE).
$onWindows = $IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop'
if (-not $onWindows) {
    Write-Host 'SKIP window checks: they need Windows' -ForegroundColor Yellow
} elseif ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host 'SKIP window checks: WPF needs an STA thread' -ForegroundColor Yellow
} else {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Import-Module (Join-Path $repo 'src/Console/XamlWindow.psm1') -Force
    $script:ProblemDot = $null
    . (Join-Path $repo 'src/Console/ProblemWindow.ps1')
    $r = Get-LogProblems -Lines $deploy -Noun 'deployment' -Path 'C:\nowhere\Deploy.log'
    $form = New-ProblemWindow -Report $r -Title 'PC-0042'
    $win = $form.Window
    $win.Left = -10000; $win.ShowInTaskbar = $false
    $win.Show()
    try {
        $c = $form.Controls
        Assert-Equal $c.TxtVerdict.Text 'Failed' 'window: verdict tag'
        Assert-Equal $c.TxtHeadline.Text $r.Headline 'window: headline'
        Assert-Equal $c.LstProblems.Items.Count 2 'window: one card per problem'
        Assert-Equal $c.LstProblems.Items[0].FixVisibility 'Visible' 'window: the known problem has What to do'
        Assert-Equal $c.LstProblems.Items[1].Tone 'Warning' 'window: the warning card'
        Assert-Equal $c.BtnOpenLog.IsEnabled $false 'window: Open full log off when the log is not there'
        Assert-Equal $c.PnlLastLines.Visibility.ToString() 'Collapsed' 'window: no last lines when there are problems'
    } finally { $win.Close() }

    $r = Get-LogProblems -Lines @('Step one', 'Step two') -Failed -Noun 'capture'
    $form = New-ProblemWindow -Report $r -Title 'Capture'
    $form.Window.Left = -10000; $form.Window.ShowInTaskbar = $false
    $form.Window.Show()
    try {
        Assert-Equal $form.Controls.PnlLastLines.Visibility.ToString() 'Visible' 'window: a run that just stopped shows its last lines'
        Assert-Equal $form.Controls.TxtLastLinesHeading.Text 'The last thing it did' 'window: last lines heading'
    } finally { $form.Window.Close() }

    Import-Module (Join-Path $repo 'src/DeployProgress.psm1') -Force
    $wf = New-DeployProblemsForm -Report (Get-LogProblems -Lines $deploy -Noun 'deployment')
    try {
        $texts = @($wf.Controls | ForEach-Object { $_; $_.Controls } | ForEach-Object { "$($_.Text)" }) -join "`n"
        Assert-Equal ($texts -match "WinPE can't see the PC's disk" -and $texts -match 'What to do') $true 'WinPE What happened: the problem and what to do'
    } finally { $wf.Dispose() }
}

# A job still running: never "went fine" (Patrick, 2026-12-13: an update at 96% said it went fine), and DISM's bar
# redraws are not "what it did".
$runLines = @('2026-12-13 06:55:44 [INFO] > dism.exe /Image:C:\M /Add-Package /PackagePath:E:\Updates\windows11.0-kb5143899-x64_d866.msu',
    '  [===========================96.0%======================    ]', '  [===========================96.3%======================    ]')
$run = Get-LogProblems -Lines $runLines -Noun 'update' -Running
Assert-Equal "$($run.Verdict)|$($run.Headline)" 'Running|The update is still running: no problems so far.' 'running job: still running, not went fine'
Assert-Equal (@($run.LastLines).Count) 1 'running job: progress bar redraws are left out of the last lines'
$bar = Get-LogProblems -Lines $runLines -Noun 'update'
Assert-Equal $bar.Verdict 'Ok' 'a finished job with no problem still went fine'
$upd = Get-Content -Raw (Join-Path $repo 'src/Update-OfflineImage.ps1')
$plainDism = @(($upd -split "`n") | Where-Object { $_ -match "Invoke-Native\s+(-FilePath\s+)?'?dism" -and $_ -notmatch '/Discard' })
Assert-Equal "$($plainDism.Count)|$($upd -match '& \$live')" '0|True' 'Update-OfflineImage: every DISM run but the discard shows its percent live'
Assert-Equal ($upd -match 'Copy-ImageFileLive -Source') $true 'Update-OfflineImage: the copy to the work folder shows its progress'
$bp = Get-Content -Raw (Join-Path $repo 'src/Console/BuildProgress.ps1')
Assert-Equal ($bp -match '-Running:\(\[bool\]\(\$Ctx\.Timer') $true 'What happened on a running job says it is still running'

Complete-Tests
