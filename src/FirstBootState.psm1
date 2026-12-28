# Where FirstBoot.ps1 is on the deployed PC, kept in C:\Temp\firstboot-progress.json. When the PC restarts in the
# middle of first boot (an installer or a task that restarts it), the startup task ImagingTool\FirstBoot starts
# FirstBoot.ps1 again and it picks up after the last finished step instead of stopping for good.
# Also the icacls arguments that keep the staged first boot files to Administrators and SYSTEM.
# PowerShell 5.1 compatible; nothing Windows-only runs at import.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

$script:MaxRuns = 5   # the first run and 4 restarts; an installer that restarts the PC every time gives up there
$script:BeforeLogonMinutes = 45   # apps installed from SetupComplete.cmd before the logon screen; the rest after it

# What Deploy-Image stages in <Windows>\Temp for first boot. One list for the copy, the admins-only lock and
# FirstBoot.ps1's cleanup, so a file added here is copied, locked and deleted alike.
$script:FirstBootScripts = @('FirstBoot.ps1', 'FirstBootState.psm1', 'DeployStatus.psm1', 'PostDeployChecks.psm1',
    'AppPack.psm1', 'TaskPack.psm1', 'LibraryPack.psm1', 'ScriptLog.psm1', 'JsonFile.psm1', 'WindowsUpdateDrivers.psm1')
$script:FirstBootDataFiles = @('firstboot.json', 'firstboot-progress.json', 'firstboot.lock')

function Get-FirstBootFileNames {
    # -Scripts: the code copied from src; otherwise that plus the files deploy writes (plan, progress, lock, marker).
    param([switch]$Scripts)
    if ($Scripts) { return $script:FirstBootScripts }
    $script:FirstBootScripts + $script:FirstBootDataFiles
}

function New-FirstBootProgress {
    [pscustomobject]@{ runs = 0; percent = 0; finishedAt = ''; started = @(); done = @(); appResults = @(); taskResults = @() }
}

function Read-FirstBootProgress {
    # Only a missing file starts fresh. Losing an existing checkpoint can replay an installer or task.
    param([Parameter(Mandatory)][string]$Path)
    try { $text = [IO.File]::ReadAllText($Path) }
    catch [IO.FileNotFoundException] { return New-FirstBootProgress }
    catch [IO.DirectoryNotFoundException] { return New-FirstBootProgress }
    if (-not $text.TrimStart().StartsWith('{')) { throw 'The first boot checkpoint must contain a JSON object.' }
    $p = ConvertFrom-Json -InputObject $text -ErrorAction Stop
    $get = { param($n) if ($p.PSObject.Properties[$n]) { @($p.$n | Where-Object { $null -ne $_ }) } else { @() } }
    [pscustomobject]@{
        runs        = if ($p.PSObject.Properties['runs']) { [int]$p.runs } else { 0 }
        percent     = if ($p.PSObject.Properties['percent']) { [int]$p.percent } else { 0 }
        finishedAt  = if ($p.finishedAt -is [datetime]) { $p.finishedAt.ToString('o') } else { "$($p.finishedAt)" }
        started     = @(& $get 'started')
        done        = @(& $get 'done')
        appResults  = @(& $get 'appResults')
        taskResults = @(& $get 'taskResults')
    }
}

function Save-FirstBootProgress {
    # Replace atomically so a restart cannot leave a partial checkpoint. The existing file's ACL is preserved.
    param([Parameter(Mandatory)]$Progress, [Parameter(Mandatory)][string]$Path, [string]$StagingDirectory)
    $o = [ordered]@{
        runs        = [int]$Progress.runs
        percent     = [int]$Progress.percent
        finishedAt  = "$($Progress.finishedAt)"
        started     = @($Progress.started)
        done        = @($Progress.done)
        appResults  = @($Progress.appResults)
        taskResults = @($Progress.taskResults)
    }
    Save-JsonFile -Path $Path -InputObject $o -Depth 6 -StagingDirectory $StagingDirectory
}

function Get-FirstBootStepState {
    # Done (finished in this or an earlier run), Interrupted (started in an earlier run that the PC's restart cut
    # short; only one run goes at a time) or New.
    param([Parameter(Mandatory)]$Progress, [Parameter(Mandatory)][string]$Step)
    if (@($Progress.done) -contains $Step) { return 'Done' }
    if (@($Progress.started) -contains $Step) { return 'Interrupted' }
    'New'
}

function Start-FirstBootStep {
    param([Parameter(Mandatory)]$Progress, [Parameter(Mandatory)][string]$Step)
    if (@($Progress.started) -notcontains $Step) { $Progress.started = @($Progress.started) + $Step }
}

function Complete-FirstBootStep {
    param([Parameter(Mandatory)]$Progress, [Parameter(Mandatory)][string]$Step)
    Start-FirstBootStep -Progress $Progress -Step $Step
    if (@($Progress.done) -notcontains $Step) { $Progress.done = @($Progress.done) + $Step }
}

function Test-FirstBootRunsLeft {
    # False once first boot has started more than -MaxRuns times: something restarts the PC every time.
    param([Parameter(Mandatory)]$Progress, [int]$MaxRuns = $script:MaxRuns)
    [int]$Progress.runs -le $MaxRuns
}

function Get-InterruptedAppResult {
    # The result of an application whose install the PC's restart cut short. It is not run again (an installer that
    # restarts the PC would do it again every time); its detection rule says whether it got installed.
    param([Parameter(Mandatory)]$Detection)
    if ($Detection.HasRules -and $Detection.Detected) {
        return [pscustomobject]@{ Status = 'Installed'; ExitCode = $null; RebootNeeded = $false; Message = 'the PC restarted during the install; found installed afterwards' }
    }
    $why = if ($Detection.HasRules) { 'and it is not detected' } else { 'and it has no detection rule to check it' }
    [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; RebootNeeded = $false; Message = "the PC restarted during the install $why" }
}

function Get-InterruptedTaskResult {
    # The result of a FIRSTBOOT task the PC's restart cut short. It is not run again.
    [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; Message = 'the PC restarted while the task ran; it was not run again' }
}

function Get-FirstBootLock {
    # An open handle no other process can open while this run lasts, or $null when another run holds it. Windows
    # closes it when the process ends, also with a restart, so it never stays stuck.
    param([Parameter(Mandatory)][string]$Path)
    try { [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) } catch { $null }
}

function Get-AdminOnlyAclArgs {
    # icacls arguments that leave only Administrators and SYSTEM on Path, with nothing inherited. A folder made at
    # the root of C: lets every signed-in user change it, and C:\Temp holds installers that
    # run as SYSTEM. A -Folder passes the rights on to what goes in it later. SIDs, so a French Windows
    # (Administrateurs) works the same and WinPE can set them on the offline Windows drive.
    param([Parameter(Mandatory)][string]$Path, [switch]$Folder)
    $r = if ($Folder) { '(OI)(CI)F' } else { 'F' }
    @($Path, '/inheritance:r', '/grant:r', "*S-1-5-32-544:$r", "*S-1-5-18:$r")
}

function New-AppRetryPlan {
    <#
    .SYNOPSIS
        First boot: what the retry needs for the applications that failed to install, or $null when none did.
        Invoke-AppRetryPlan installs them again, silently as SYSTEM (the agent hourly), up to -MaxAttempts tries, and puts the results on the Dashboard and in DeployResult.txt.
        -Applications: firstboot.json's applications (name + app.json fields). -AppResults: { name, ok, status, message }.
        -Deploy and -Checks: what DeployResult.txt was made from. -Status: { folder, id } when the PC reports.
    #>
    param([object[]]$Applications = @(), [object[]]$AppResults = @(), $Deploy, [object[]]$Checks = @(), $Status, [int]$MaxAttempts = 3)
    $failed = @($AppResults | Where-Object { $_ -and -not $_.ok } | ForEach-Object { "$($_.name)" } | Select-Object -Unique)
    $apps = @(foreach ($n in $failed) { @($Applications | Where-Object { "$($_.name)" -eq $n }) | Select-Object -First 1 })
    if (-not $apps) { return $null }
    [pscustomobject][ordered]@{
        apps        = @($apps)
        attempts    = 0
        created     = (Get-Date).ToUniversalTime().ToString('o')
        maxAttempts = $MaxAttempts
        deploy      = $Deploy
        checks      = @($Checks | Where-Object { $_ })
        status      = $Status
    }
}

function Get-RecoveryKeyFileName {
    # The BitLocker recovery key file in the template's folder: <computer>_<serial>.txt, or <computer>.txt when the
    # BIOS has no serial. Characters a file name can't hold become '-'.
    param([Parameter(Mandatory)][string]$ComputerName, [string]$Serial)
    $bad = '[{0}]' -f [regex]::Escape(-join [IO.Path]::GetInvalidFileNameChars() + '/\:*?"<>|')
    $name = ($ComputerName -replace $bad, '-')
    $s = ("$Serial".Trim() -replace $bad, '-')
    if ($s) { "{0}_{1}.txt" -f $name, $s } else { "$name.txt" }
}

function Save-RecoveryKeyFile {
    param([string]$Folder, [string]$FileName, [string]$Serial, $Protector)
    if ("$($Protector.RecoveryPassword)" -notmatch '^[0-9]{6}(-[0-9]{6}){7}\z') {
        throw 'Missing or incomplete recovery password.'
    }
    # Create exclusively, including on write-only shares. Preserve older keys on a redeploy.
    $path = [IO.Path]::Combine($Folder, $FileName)
    try { $stream = [IO.File]::Open($path, 'CreateNew', 'Write', 'None') }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 65535) -notin 17, 80, 183) { throw }
        $name = [IO.Path]::GetFileNameWithoutExtension($FileName)
        $path = [IO.Path]::Combine($Folder, "$($name)_$([guid]::NewGuid().ToString('N')).txt")
        $stream = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
    }
    try {
        $lines = @("Computer: $env:COMPUTERNAME", "Serial: $Serial", "Date: $(Get-Date -Format s)",
            "Recovery key ID: $($Protector.KeyProtectorId)", "Recovery password: $($Protector.RecoveryPassword)")
        $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join [Environment]::NewLine) + [Environment]::NewLine)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    $path
}

function Test-BeforeLogonTimeUp {
    # True when first boot, run by SetupComplete.cmd while Windows shows "Just a moment", has used its time before the
    # logon screen: the apps left go to the startup task after the logon screen, so nobody powers off a PC that looks
    # stuck. Checked between apps only; the startup task's runs ($FromTask) have no limit.
    param([Parameter(Mandatory)][timespan]$Elapsed, [switch]$FromTask, [int]$Minutes = $script:BeforeLogonMinutes)
    -not $FromTask -and $Elapsed.TotalMinutes -ge $Minutes
}

Export-ModuleMember -Function Save-RecoveryKeyFile, Get-RecoveryKeyFileName, Get-FirstBootFileNames, New-AppRetryPlan, New-FirstBootProgress, Read-FirstBootProgress, Save-FirstBootProgress, Get-FirstBootStepState,
    Start-FirstBootStep, Complete-FirstBootStep, Test-FirstBootRunsLeft, Get-InterruptedAppResult, Get-InterruptedTaskResult,
    Get-FirstBootLock, Get-AdminOnlyAclArgs, Test-BeforeLogonTimeUp
