<#
.SYNOPSIS
    The agent on an imaged PC: checks in with the imaging console and takes the jobs it signed (reimage, and
    install apps: Install an app on the Computers tab).
.DESCRIPTION
    Runs as SYSTEM from the scheduled task ImagingTool\Agent (at startup, and every 15 minutes in case it stopped),
    from C:\ProgramData\ImagingTool\Agent (administrators and SYSTEM only). Deploy-Image.ps1 puts it there with
    agent.json; FirstBoot.ps1 runs it once with -Register to make the task. The console can also put it on a PC that
    was imaged before (Computers tab, Reinstall agent).
    Every checkInSeconds (agent.json, 30 by default) it writes Status\Agents\<serial>.json on the share; every 5
    seconds it looks for Status\Agents\Jobs\<serial>\job.json and runs it if the console signed it for this PC
    (ImagingAgent.psm1), so the console sees it and its jobs start close to real time. Every 5 minutes, while the deploy result says BitLocker is off, it checks again and
    updates the result once it is on (a FIRSTLOGON task can turn it on), and installs again the applications that
    failed at first boot (an hour later, then hourly, up to 3 tries: Invoke-AppRetryPlan). Log: C:\Windows\Temp\ImagingAgent.log.
.PARAMETER Register
    Makes (or replaces) the ImagingTool\Agent task from agent-task.xml next to this script, starts it, and exits.
.PARAMETER Once
    One check-in and one look for a job, then exits (to test it by hand, as SYSTEM or an administrator).
#>
param([switch]$Register, [switch]$Once)

$ErrorActionPreference = 'Continue'
$dir = $PSScriptRoot
$log = "$env:WINDIR\Temp\ImagingAgent.log"
Import-Module ([IO.Path]::Combine($dir, 'ScriptLog.psm1')) -Force
# -Once (run by hand) shows each line on the screen too: the agent otherwise only writes its log.
function Write-Log([string]$Message) { Write-ScriptLog -Path $log -Message $Message; if ($Once) { Write-Host $Message } }
# An error that stops the script before the main loop is logged too: D2J14HL3's agent started from its task and
# left no line at all.
trap { Write-Log "The agent stopped while starting: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"; exit 1 }
# The log stays small: over 1 MB, the older half goes.
try {
    $fi = New-Object IO.FileInfo $log
    if ($fi.Exists -and $fi.Length -gt 1MB) {
        $lines = [IO.File]::ReadAllLines($log)
        [IO.File]::WriteAllLines($log, $lines[([int]($lines.Count / 2))..($lines.Count - 1)])
    }
} catch { }

if ($Register) {
    $xml = [IO.Path]::Combine($dir, 'agent-task.xml')
    $out = & schtasks.exe /Create /TN 'ImagingTool\Agent' /XML $xml /F 2>&1
    $code = $LASTEXITCODE
    Write-Log "Task ImagingTool\Agent made: exit $code $(@($out) -join ' ')"
    if ($code -ne 0) { exit $code }
    & schtasks.exe /Run /TN 'ImagingTool\Agent' 2>&1 | Out-Null
    Write-Log "Task ImagingTool\Agent started: exit $LASTEXITCODE"
    exit 0
}

# One agent at a time (the task starts it again every 15 minutes in case it stopped).
$mutex = New-Object Threading.Mutex($false, 'Global\ImagingToolAgent')
$owned = $false
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    $others = @(try { Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop | Where-Object { "$($_.CommandLine)" -match 'ImagingAgent\.ps1' -and $_.ProcessId -ne $PID } | ForEach-Object { "$($_.ProcessId)" } } catch { })
    Write-Log "Another agent is already running on this PC$(if ($others) { " (process $($others -join ', '))" }): this start does nothing."
    exit 0
}
Write-Log "Agent starting: PowerShell $($PSVersionTable.PSVersion) as $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

# RemoteReimage.psm1 here too, not only inside ImagingAgent.psm1: a module's own imports stay inside it, so this
# script could not see Invoke-LocalDiskBoot (GWHZLG3's reimage job: "Invoke-LocalDiskBoot is not recognized").
# DeployStatus.psm1 the same way, before ImagingAgent.psm1 (which then reuses it): Update-LocalDeployResult.
# AppPack.psm1: install apps jobs run the same app pack code first boot runs (Invoke-AppReinstall).
# PcHealth.psm1: the Health column (Get-PcHealth, Get-PatchLevel).
# TaskPack.psm1: run task jobs run a task library script as first boot does (Invoke-TaskPack).
# AnswerFile.psm1: Test-UsableSerial (the check-in refuses a serial many PCs share).
# Each one stops the agent with its reason in the log (an antivirus blocking a module says so here).
foreach ($m in 'JsonFile.psm1', 'AnswerFile.psm1', 'RemoteReimage.psm1', 'DeployStatus.psm1', 'ImagingAgent.psm1', 'AppPack.psm1', 'PcHealth.psm1', 'TaskPack.psm1') {
    try { Import-Module ([IO.Path]::Combine($dir, $m)) -Force -ErrorAction Stop }
    catch { Write-Log "Could not load ${m}: $($_.Exception.Message). The agent stops."; exit 1 }
}

$configPath = [IO.Path]::Combine($dir, 'agent.json')
try { $config = [IO.File]::ReadAllText($configPath) | ConvertFrom-Json }
catch { Write-Log "Could not read ${configPath}: $($_.Exception.Message). The agent stops."; exit 1 }
$statusFolder = "$($config.statusFolder)"
$keys = @($config.publicKeys | Where-Object { $_ })
$installId = if ($config.PSObject.Properties['installId']) { "$($config.installId)" }
# Seconds between check-ins. An agent.json from before (checkInMinutes, 5) is not read: an agent the console
# updates checks in every 30 s from then on, so the console shows it close to real time.
$every = if ($config.PSObject.Properties['checkInSeconds'] -and $config.checkInSeconds) { [Math]::Max(10, [int]$config.checkInSeconds) } else { 30 }

# This install's id: new after every deploy, so a job signed for this PC before it was reimaged is never taken.
$statePath = [IO.Path]::Combine($dir, 'state.json')
$state = Read-JsonFile -Path $statePath
if (-not $state -or -not $state.agentId) { $state = [pscustomobject]@{ agentId = [guid]::NewGuid().ToString(); doneJobs = @(); lastJob = $null } }
if (-not $state.PSObject.Properties['doneJobs']) { $state | Add-Member -NotePropertyName doneJobs -NotePropertyValue @() }
if (-not $state.PSObject.Properties['lastJob']) { $state | Add-Member -NotePropertyName lastJob -NotePropertyValue $null }
function Save-State {
    try { Save-JsonFile -Path $statePath -InputObject $state -Depth 4 -ErrorAction Stop }
    catch { Write-Log "Could not save ${statePath}: $($_.Exception.Message)" }
}
Save-State

function Get-Identity {
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $prod = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
    # PEFirmwareType is only there in WinPE: in Windows the loader it started from says it (winload.efi = UEFI).
    # Reading PEFirmwareType alone made GWHZLG3 (UEFI) report legacy BIOS and refuse the reimage.
    $fw = 'Unknown'; $from = ''
    $bcd = "$(& bcdedit.exe /enum '{current}' 2>$null)"
    if ($bcd -match 'winload\.efi') { $fw = 'UEFI'; $from = 'bcdedit' } elseif ($bcd -match 'winload\.exe') { $fw = 'Legacy'; $from = 'bcdedit' }
    else { try { $null = Confirm-SecureBootUEFI -ErrorAction Stop; $fw = 'UEFI'; $from = 'secureboot' } catch { } }
    [pscustomobject]@{ serial = "$($bios.SerialNumber)".Trim(); uuid = "$($prod.UUID)".Trim(); maker = "$($cs.Manufacturer)".Trim(); model = "$($cs.Model)".Trim()
        firmware = $fw; firmwareFrom = $from; domain = "$($cs.Domain)"; partOfDomain = [bool]$cs.PartOfDomain; user = "$($cs.UserName)" }
}

function Get-Network {
    # The adapters with a gateway first (the one the console reaches), then the rest; IPv4 only.
    $nics = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True' -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress })
    $nics = @($nics | Sort-Object { if ($_.DefaultIPGateway) { 0 } else { 1 } }, InterfaceIndex)
    # Wired: a cable (or dock) is connected. WinPE has no Wi-Fi, so a reimage of a PC on Wi-Fi only can't reach the
    # share from WinPE (GWHZLG3: "System error 53" in WinPE). $null when Windows can't say.
    $wired = $null
    try {
        $up = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { "$($_.Status)" -eq 'Up' })
        $wired = [bool]@($up | Where-Object { "$($_.PhysicalMediaType)" -notmatch '802\.11|Wireless|Wi-?Fi|Bluetooth' }).Count
    } catch { }
    [pscustomobject]@{
        ipAddresses = @($nics | ForEach-Object { $_.IPAddress } | Where-Object { $_ -match '^\d+(\.\d+){3}$' -and $_ -notlike '169.254.*' })
        macAddress  = $(if ($nics) { "$($nics[0].MACAddress)" } else { '' })
        wired       = $wired
    }
}

$script:account = $null; $script:accountSid = $null
function Get-ComputerAccount {
    # DOMAIN\PC$ and its SID: the console limits this PC's job folder to it. As SYSTEM, USERDOMAIN is the domain.
    # Outside a domain the share can't tell who the PC is, so there is no account to give it.
    if ($script:accountSid -or -not $identity.partOfDomain) { return }
    $script:account = "$env:USERDOMAIN\$env:COMPUTERNAME`$"
    foreach ($name in $script:account, "$env:COMPUTERNAME`$") {
        try { $script:accountSid = ([Security.Principal.NTAccount]$name).Translate([Security.Principal.SecurityIdentifier]).Value; break } catch { }
    }
}

function Get-DeployResultLine {
    # The verdict of this PC's deploy (first line of C:\Windows\Temp\DeployResult.txt), or ''.
    try { $l = @([IO.File]::ReadAllLines("$env:WINDIR\Temp\DeployResult.txt") | Where-Object { $_.Trim() }); if ($l) { return $l[0].Trim() } } catch { }
    ''
}

$identity = Get-Identity
$script:agentVersion = if ($config.deploy -and $config.deploy.toolVersion) { "$($config.deploy.toolVersion)" } else { '' }
# This agent's code version: the console compares it with its own and sends an update job when they differ.
$script:agentCode = try { Get-AgentCodeHash -Folder $dir } catch { '' }
# The console keys it takes jobs from, in every check-in: the console sees a PC that would refuse its jobs.
$script:keyIds = @(try { Get-AgentKeyIds $keys } catch { Write-Log "Could not read the console keys: $($_.Exception.Message)" })
Write-Log ("Agent started: {0}, serial {1}, agent id {2}, checks in to {3} every {4} s; {5}" -f $env:COMPUTERNAME, $identity.serial, $state.agentId, $statusFolder, $every,
    $(if ($keys) { "takes jobs signed by console key $($script:keyIds -join ', ')" } else { 'no console key: takes no jobs' }))
if (-not (Test-UsableSerial $identity.serial)) { Write-Log "The BIOS serial '$($identity.serial)' is not unique to this PC: the agent can't check in. It stops."; exit 1 }

$script:lastCheckIn = [datetime]::MinValue
$script:lastError = ''
function Send-CheckIn {
    Get-ComputerAccount
    $net = Get-Network
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $free = try { [int64](Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop).FreeSpace } catch { $null }
    $deploy = if ($config.PSObject.Properties['deploy']) { $config.deploy } else { $null }
    $script:lastCheckIn = Get-Date
    # A problem building the record is logged (once) and tried again at the next check-in: the agent keeps running.
    $record = try { New-AgentCheckIn -Identity $identity -Network $net -Deploy $deploy -AgentId $state.agentId -AgentVersion $script:agentVersion -AgentCode $script:agentCode -KeyIds $script:keyIds -InstallId $installId -CheckInSeconds $every `
        -Account $script:account -AccountSid $script:accountSid -OU (Get-AgentComputerOU) -Os $(if ($os) { "$($os.Caption) $($os.Version)".Trim() }) -UserSignedIn "$($cs.UserName)" `
        -BootTime $(if ($os) { $os.LastBootUpTime }) -FreeC $free -Result (Get-DeployResultLine) -Job $state.lastJob -UserFiles $script:userFiles -Health $script:health -Patch $script:patch -ErrorAction Stop
    } catch {
        $m = "Could not make the check-in: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        if ($script:lastError -ne $m) { Write-Log $m }
        $script:lastError = $m
        return
    }
    try {
        Save-AgentCheckIn -StatusFolder $statusFolder -Record $record
        # The first one is logged: a check-in that works said nothing, so D2J14HL3's log looked like it never did.
        if (-not $script:checkedIn) {
            Write-Log "Checked in to $(Get-AgentFolder $statusFolder) as $($record.serial).json"
            $state | Add-Member -NotePropertyName lastCheckIn -NotePropertyValue ([pscustomobject]@{
                agentId = $record.agentId; lastSeen = $record.lastSeen; keyIds = @($record.keyIds); installId = $record.installId
            }) -Force
            Save-State
            $script:checkedIn = $true
        }
        elseif ($script:lastError) { Write-Log 'Checked in again' }
        $script:lastError = ''
    } catch {
        # Logged once until it works again: the share is down, or the computer account can't write there.
        if ($script:lastError -ne $_.Exception.Message) { Write-Log "Could not check in to ${statusFolder}: $($_.Exception.Message)" }
        $script:lastError = $_.Exception.Message
    }
}

function Set-JobState($Job, [string]$JobState, [string]$Message) {
    $state.lastJob = [pscustomobject][ordered]@{ id = "$($Job.id)"; action = "$($Job.action)"; state = $JobState; message = $Message; at = (Get-Date).ToUniversalTime().ToString('o') }
    Save-State
    Send-CheckIn
}

function Set-JobFailed($Job, $ErrorRecord) {
    Write-Log "Job $($Job.id) FAILED: $($ErrorRecord.Exception.Message)"
    Set-JobState $Job 'Failed' $ErrorRecord.Exception.Message
}

function Copy-JobPayload($Job, [string]$JobDir, [string]$Part, [string]$Destination, [string]$What) {
    # The files the console put next to the job (<job folder>\<Part>), copied to -Destination and checked against
    # the SHA-256 it signed. -What names them in the error ("the task's").
    Copy-AgentFolder -Source ([IO.Path]::Combine($JobDir, $Part)) -Destination $Destination
    $hash = Get-AgentPayloadHash $Destination
    if ($hash -ne "$($Job.payloadSha256)".ToUpperInvariant()) { throw "$What SHA-256 ($hash) is not the one the console signed" }
}

function Invoke-RestartJob($Job) {
    # Computers tab: Restart... and Rename... (Patrick, 2026-12-01). Rename takes the new name now (Windows uses it
    # after the restart); in a domain the computer account renames itself, which the domain may refuse: the job then
    # fails with Windows' reason and nothing changes.
    $delay = [Math]::Max(0, [int]$Job.delaySeconds)
    try {
        if ($Job.action -eq 'rename') {
            $new = "$($Job.newName)"
            Set-JobState $Job 'Running' "Renaming to $new"
            Rename-Computer -NewName $new -Force -ErrorAction Stop -WarningAction SilentlyContinue
            Write-Log "Renamed to $new; restarting in $delay s"
        }
        $msg = "$($Job.message)"
        & shutdown.exe /r /t $delay /c $(if ($msg) { $msg } else { 'IT is restarting this PC.' }) /d p:4:1 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "shutdown.exe exit code $LASTEXITCODE" }
        Set-JobState $Job 'Restarting' "Restarting in $delay s$(if ($Job.action -eq 'rename') { " as $($Job.newName)" })"
    } catch {
        Set-JobFailed $Job $_
    }
}

function Invoke-AppsJob($Job, [string]$JobDir) {
    # Install an app (Computers tab): copy the packs the console put next to the job, check them against the
    # signed hash, install each one as first boot does, and put the results on the Dashboard row, in
    # DeployResult.txt, and out of the hourly retry (so they are not installed again).
    $names = @(Get-AgentJobApps $Job)
    Set-JobState $Job 'Running' "Copying $($names -join ', ')"
    $work = [IO.Path]::Combine($dir, 'Work\Apps')
    $lock = $null
    try {
        if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
        Copy-JobPayload $Job $JobDir 'Apps' $work "the application packs'"
        # Not while the hourly retry installs (two installers at once fail with 1618).
        Set-JobState $Job 'Running' 'Waiting for another install to end'
        $lock = Enter-AppInstallLock -Minutes 30
        if (-not $lock) { throw 'another application install on this PC did not end within 30 minutes' }
        $results = @(Invoke-AppReinstall -AppRoot $work -Names $names -Log { param($m) Write-Log $m } -OnApp { param($n) Set-JobState $Job 'Running' "Installing $n" })
        try { $null = Update-AgentDeployStatus -StatusFolder $statusFolder -Serial $identity.serial -Results $results }
        catch { Write-Log "Could not update the Dashboard: $($_.Exception.Message)" }
        try { $v = Update-LocalDeployResult -Results @(ConvertTo-AppChecks -Results $results -By 'the agent') -AppResults $results; if ($v) { Write-Log "DeployResult.txt now: $v" } }
        catch { Write-Log "Could not update DeployResult.txt: $($_.Exception.Message)" }
        try {
            $ok = @($results | Where-Object ok | ForEach-Object name)
            if ($ok) { $waiting = @(Remove-AppRetry -Names $ok); Write-Log "Hourly retry: $(if ($waiting) { "still to install $($waiting -join ', ')" } else { 'nothing left' })" }
        } catch { Write-Log "Could not update the hourly retry: $($_.Exception.Message)" }
        $bad = @($results | Where-Object { -not $_.ok })
        $text = if ($bad) { (($bad | ForEach-Object { "$($_.name) failed ($($_.status))" }) -join '; ') } else { "Installed $($names -join ', ')" }
        Set-JobState $Job $(if ($bad) { 'Failed' } else { 'Done' }) $text
    } catch {
        Set-JobFailed $Job $_
    } finally {
        Exit-AppInstallLock $lock
        try { [IO.Directory]::Delete($JobDir, $true) } catch { }
        try { if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) } } catch { }
    }
}

function Invoke-TaskJob($Job, [string]$JobDir) {
    # Computers tab, Run a task...: copy the task's folder the console put next to the job, check it against the signed
    # hash, and run it as SYSTEM with its timeout and success codes, as first boot does. Its output goes to
    # C:\ProgramData\ImagingTool\Agent\Logs\Task-<name>.log; the last line shows in the Computers tab.
    $name = "$($Job.task)"
    $work = [IO.Path]::Combine($dir, 'Work\Task', $name)
    try {
        Set-JobState $Job 'Running' "Copying task $name"
        $parent = [IO.Path]::GetDirectoryName($work)
        if ([IO.Directory]::Exists($parent)) { [IO.Directory]::Delete($parent, $true) }
        Copy-JobPayload $Job $JobDir 'Task' $work "the task's"
        $def = Read-TaskPack -TaskRoot $parent -Name $name
        $problems = @(Test-TaskPack -Definition $def -Folder $work)
        if ($problems) { throw $problems[0] }
        $logs = [IO.Path]::Combine($dir, 'Logs')
        [void][IO.Directory]::CreateDirectory($logs)
        $log = [IO.Path]::Combine($logs, "Task-$name.log")
        Set-JobState $Job 'Running' "Running task $name"
        $r = Invoke-TaskPack -Definition $def -Folder $work -LogPath $log -Log { param($m) Write-Log $m }
        Write-Log "Task ${name}: $($r.Status), $($r.Message)"
        Set-JobState $Job $(if ($r.Status -eq 'Succeeded') { 'Done' } else { 'Failed' }) "Task ${name}: $($r.Message)"
    } catch {
        Set-JobFailed $Job $_
    } finally {
        try { [IO.Directory]::Delete($JobDir, $true) } catch { }
        try { $p = [IO.Path]::Combine($dir, 'Work\Task'); if ([IO.Directory]::Exists($p)) { [IO.Directory]::Delete($p, $true) } } catch { }
    }
}

function Invoke-UpdateJob($Job, [string]$JobDir) {
    # The console's new agent: copy its files next to the job, check them against the signed hash, put them in place
    # of this agent's own, and start again (a new run of the task, a few seconds after this one ends).
    $work = [IO.Path]::Combine($dir, 'Work\Update')
    try {
        Set-JobState $Job 'Running' 'Copying the new agent'
        if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
        Copy-JobPayload $Job $JobDir 'Agent' $work "the agent files'"
        $code = Get-AgentCodeHash -Folder $work
        if (-not $code) { throw 'the new agent is missing some of its files' }
        foreach ($f in Get-AgentFileNames) { [IO.File]::Copy([IO.Path]::Combine($work, $f), [IO.Path]::Combine($dir, $f), $true) }
        Write-Log "Agent updated from $script:agentCode to ${code}: starting again"
        Set-JobState $Job 'Done' "Updated to $code"
        Start-Process -FilePath cmd.exe -ArgumentList "/c timeout /t 10 >nul & schtasks /Run /TN `"ImagingTool\Agent`"" -WindowStyle Hidden
        $script:restart = $true
    } catch {
        Set-JobFailed $Job $_
    } finally {
        try { [IO.Directory]::Delete($JobDir, $true) } catch { }
        try { if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) } } catch { }
    }
}

# First boot's result, when first boot could not reach the share (a PC just joined to the domain often can't
# until it restarts): sent once the agent can, so the Dashboard row does not stay on 'Waiting for first boot'.
$script:firstBootSent = $false
function Send-FirstBootReport {
    if ($script:firstBootSent) { return }
    try {
        $r = Sync-AgentFirstBootReport -StatusFolder $statusFolder -Serial $identity.serial
        if ($r -eq 'Sent') { Write-Log "First boot could not reach the share: its result is on the Dashboard now" }
        elseif ($r -eq 'NoRow') { Write-Log 'No Dashboard row for this PC: first boot''s result stays on this PC (DeployResult.txt)' }
        $script:firstBootSent = $true
    } catch {
        $m = "Could not send first boot's result to the Dashboard: $($_.Exception.Message)"
        if ($script:lastReportError -ne $m) { Write-Log $m }
        $script:lastReportError = $m
    }
}

$script:lastSlowRound = [datetime]::MinValue
# Every post-deploy check again once a day while one did not pass: the first an hour after the agent starts (first
# boot runs them itself), then every 24 hours.
$script:nextRecheck = (Get-Date).AddHours(1)
function Invoke-SlowRound {
    # Every 5 minutes, not at each check-in (every 30 s): the BitLocker check and the failed apps.
    if (((Get-Date) - $script:lastSlowRound).TotalMinutes -lt 5) { return }
    $script:lastSlowRound = Get-Date
    # BitLocker again while the result says it is off: a FIRSTLOGON task may have turned it on after first boot.
    try {
        $bl = Sync-AgentBitLockerCheck -StatusFolder $statusFolder -Serial $identity.serial
        if ($bl) { Write-Log "BitLocker is on now ($($bl.detail)): deploy result and Dashboard updated"; Send-CheckIn }
    } catch {
        $m = "Could not update the BitLocker result: $($_.Exception.Message)"
        if ($script:lastBitLockerError -ne $m) { Write-Log $m }
        $script:lastBitLockerError = $m
    }
    Invoke-FailedAppsRetry
    if ((Get-Date) -ge $script:nextRecheck) {
        $script:nextRecheck = (Get-Date).AddHours(24)
        try {
            $fixed = @(Sync-AgentDeployChecks -StatusFolder $statusFolder -Serial $identity.serial)
            if ($fixed) { Write-Log "Checks run again: $(@($fixed | ForEach-Object { "$($_.name) $($_.result)" }) -join ', '): deploy result and Dashboard updated"; Send-CheckIn }
        } catch { Write-Log "Could not run the checks again: $($_.Exception.Message)" }
    }
    # The files people keep only on this PC, counted about once an hour (the Reimage confirmation warns about them).
    if (((Get-Date) - $script:lastUserFiles).TotalMinutes -ge 55) {
        $script:lastUserFiles = Get-Date
        try { $script:userFiles = Get-UserFilesSummary } catch { $script:userFiles = $null }
    }
    # Disk wear, battery and the last Windows update, every 6 hours (they change slowly).
    if (((Get-Date) - $script:lastHealth).TotalHours -ge 6) {
        $script:lastHealth = Get-Date
        try { $script:health = Get-PcHealth } catch { $script:health = $null }
        try { $script:patch = Get-PatchLevel } catch { $script:patch = $null }
        # The installed programs, for the Computers tab's Installed apps window (their own file: they don't change often).
        try { Save-AgentPrograms -StatusFolder $statusFolder -Serial $identity.serial -ComputerName $env:COMPUTERNAME -Programs @(Get-InstalledPrograms) }
        catch { Write-Log "Could not save the list of programs: $($_.Exception.Message)" }
    }
}
$script:lastUserFiles = [datetime]::MinValue
$script:userFiles = $null
$script:lastHealth = [datetime]::MinValue
$script:health = $null
$script:patch = $null

function Invoke-FailedAppsRetry {
    # The applications that failed at first boot (C:\ProgramData\ImagingTool\RetryApps): installed again an hour
    # after first boot, then hourly, up to 3 tries. Skipped while another install runs (it is tried 5 minutes later).
    $r = Invoke-AppRetryPlan -By 'the agent' -WaitMinutes 0 -MinMinutes 60 -Log { param($m) Write-Log $m } `
        -OnResults { param($Plan, $Results) Publish-AppRetryResults -Plan $Plan -Results $Results -By 'the agent' -Log { param($m) Write-Log $m } }
    if ($r.Ran) { Send-CheckIn }
}

function Invoke-AgentJob {
    $job = $null
    try { $job = Get-AgentJob -StatusFolder $statusFolder -Serial $identity.serial } catch { return }
    if (-not $job) { return }
    $ident = [pscustomobject]@{ serial = $identity.serial; uuid = $identity.uuid; agentId = $state.agentId }
    $why = Test-AgentJob -Job $job -PublicKeys $keys -Identity $ident -DoneIds @($state.doneJobs)
    $jobDir = Get-AgentJobFolder -StatusFolder $statusFolder -Serial $identity.serial
    if ($why) {
        # Refused once: the job file goes, so it is not read every 5 seconds. The console sees why in the check-in.
        Write-Log "Job $($job.id) ($($job.action)) refused: $why"
        Remove-AgentJob -StatusFolder $statusFolder -Serial $identity.serial -JobFileOnly
        Set-JobState $job 'Refused' $why
        return
    }
    # A reimage scheduled for later (the Computers tab's When): kept until then, and said once in the check-in.
    $startAt = Get-AgentJobStartTime -Job $job
    if ($startAt) {
        $last = $state.lastJob
        if (-not ($last -and "$($last.id)" -eq "$($job.id)" -and "$($last.state)" -eq 'Scheduled')) {
            Write-Log "Job $($job.id): reimage scheduled for $($startAt.ToString('yyyy-MM-dd HH:mm')), asked by $($job.requestedBy)"
            Set-JobState $job 'Scheduled' "Reimage at $($startAt.ToString('yyyy-MM-dd HH:mm'))"
        }
        return
    }
    # Taken: it can't run twice, even if the restart below does not happen.
    $state.doneJobs = @(@($state.doneJobs) + "$($job.id)" | Select-Object -Last 20)
    Remove-AgentJob -StatusFolder $statusFolder -Serial $identity.serial -JobFileOnly
    Write-Log "Job $($job.id): $($job.action) asked by $($job.requestedBy) at $($job.createdAt)"
    if ($job.action -eq 'installapps') { Invoke-AppsJob $job $jobDir; return }
    if ($job.action -eq 'update') { Invoke-UpdateJob $job $jobDir; return }
    if ($job.action -in 'restart', 'rename') { Invoke-RestartJob $job; return }
    if ($job.action -eq 'runtask') { Invoke-TaskJob $job $jobDir; return }
    Set-JobState $job 'Running' 'Copying the boot image'
    $work = [IO.Path]::Combine($dir, 'Work')
    $wim = [IO.Path]::Combine($work, 'boot.wim')
    try {
        [void][IO.Directory]::CreateDirectory($work)
        [IO.File]::Copy([IO.Path]::Combine($jobDir, 'boot.wim'), $wim, $true)
        $hash = (Get-FileHash -LiteralPath $wim -Algorithm SHA256).Hash
        if ($hash -ne "$($job.bootWimSha256)".ToUpperInvariant()) { throw "the boot image's SHA-256 ($hash) is not the one the console signed" }
        Write-Log 'Boot image copied and checked; adding the one-time WinPE boot entry'
        $r = Invoke-LocalDiskBoot -ComputerName $env:COMPUTERNAME -Method Local -BootWim $wim -DelaySeconds ([int]$job.delaySeconds) -Message "$($job.message)"
        Write-Log "Restarting into WinPE in $($job.delaySeconds) s (boot entry $($r.BootEntry))"
        Set-JobState $job 'Restarting' "Restarting into WinPE in $($job.delaySeconds) s"
        # The share's copy is not needed any more (this PC's account may delete it).
        try { [IO.File]::Delete([IO.Path]::Combine($jobDir, 'boot.wim')) } catch { }
    } catch {
        Set-JobFailed $job $_
    } finally {
        try { [IO.File]::Delete($wim) } catch { }
    }
}

try {
    while ($true) {
        # One bad round is logged (once while it repeats) and the agent carries on: it must never stop by itself.
        try {
            # A job is looked for every 5 seconds (one small file check on the share), so it starts within seconds.
            if (((Get-Date) - $script:lastCheckIn).TotalSeconds -ge $every) { Send-CheckIn }
            if (-not $script:lastError -and $script:checkedIn) { Send-FirstBootReport }
            Invoke-SlowRound
            Invoke-AgentJob
            if ($script:restart) { Write-Log 'The agent stops for its update; the new one starts in a few seconds.'; break }
        } catch {
            $m = "Error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
            if ($script:lastLoopError -ne $m) { Write-Log $m }
            $script:lastLoopError = $m
        }
        if ($Once) { break }
        Start-Sleep -Seconds 5
    }
} catch {
    Write-Log "The agent stopped: $($_.Exception.Message)"
    exit 1
} finally {
    if ($owned) { try { $mutex.ReleaseMutex() } catch { } }
}
