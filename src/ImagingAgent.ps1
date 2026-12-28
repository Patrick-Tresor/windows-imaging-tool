<#
.SYNOPSIS
    The agent on an imaged PC: checks in with the imaging console and takes the jobs it signed (reimage, and
    update: the agent's own new files).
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
function Write-RunLog([string]$Message) { Write-ScriptLog -Path $log -Message $Message; if ($Once) { Write-Host $Message } }
# An error that stops the script before the main loop is logged too: an agent that stopped there used to
# leave no line at all.
trap { Write-RunLog "The agent stopped while starting: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"; exit 1 }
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
    Write-RunLog "Task ImagingTool\Agent made: exit $code $(@($out) -join ' ')"
    if ($code -ne 0) { exit $code }
    & schtasks.exe /Run /TN 'ImagingTool\Agent' 2>&1 | Out-Null
    Write-RunLog "Task ImagingTool\Agent started: exit $LASTEXITCODE"
    exit 0
}

# One agent at a time (the task starts it again every 15 minutes in case it stopped).
$mutex = New-Object Threading.Mutex($false, 'Global\ImagingToolAgent')
$owned = $false
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    $others = @(try { Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop | Where-Object { "$($_.CommandLine)" -match 'ImagingAgent\.ps1' -and $_.ProcessId -ne $PID } | ForEach-Object { "$($_.ProcessId)" } } catch { })
    Write-RunLog "Another agent is already running on this PC$(if ($others) { " (process $($others -join ', '))" }): this start does nothing."
    exit 0
}
Write-RunLog "Agent starting: PowerShell $($PSVersionTable.PSVersion) as $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

# RemoteReimage.psm1 here too, not only inside ImagingAgent.psm1: a module's own imports stay inside it, so this
# script could not see Invoke-LocalDiskBoot (a reimage job failed with "Invoke-LocalDiskBoot is not recognized").
# DeployStatus.psm1 the same way, before ImagingAgent.psm1 (which then reuses it): Update-LocalDeployResult.
# AppPack.psm1: the hourly retry of failed apps runs the same app pack code first boot runs.
# AnswerFile.psm1: Test-UsableSerial (the check-in refuses a serial many PCs share).
# Each one stops the agent with its reason in the log (an antivirus blocking a module says so here).
foreach ($m in 'JsonFile.psm1', 'AnswerFile.psm1', 'RemoteReimage.psm1', 'DeployStatus.psm1', 'ImagingAgent.psm1', 'AppPack.psm1') {
    try { Import-Module ([IO.Path]::Combine($dir, $m)) -Force -ErrorAction Stop }
    catch { Write-RunLog "Could not load ${m}: $($_.Exception.Message). The agent stops."; exit 1 }
}

# Recover before checking in or accepting work. The next scheduled invocation
# reloads the restored files together, including this script.
try {
    if (Restore-AgentFiles -Destination $dir) {
        Write-RunLog 'Rolled back an interrupted update. Waiting for the next scheduled start.'
        exit 1
    }
} catch { Write-RunLog "Agent update recovery failed: $($_.Exception.Message)"; exit 1 }

$configPath = [IO.Path]::Combine($dir, 'agent.json')
try { $config = [IO.File]::ReadAllText($configPath) | ConvertFrom-Json }
catch { Write-RunLog "Could not read ${configPath}: $($_.Exception.Message). The agent stops."; exit 1 }
$statusFolder = "$($config.statusFolder)"
$keys = @($config.publicKeys | Where-Object { $_ })
$installId = if ($config.PSObject.Properties['installId']) { "$($config.installId)" }
# Seconds between check-ins (30 by default), so the console shows the PC close to real time.
$every = if ($config.PSObject.Properties['checkInSeconds'] -and $config.checkInSeconds) { [Math]::Max(10, [int]$config.checkInSeconds) } else { 30 }

# This install's id: new after every deploy, so a job signed for this PC before it was reimaged is never taken.
$statePath = [IO.Path]::Combine($dir, 'state.json')
$state = Read-JsonFile -Path $statePath
if (-not $state -or -not $state.agentId) { $state = [pscustomobject]@{ agentId = [guid]::NewGuid().ToString(); doneJobs = @(); lastJob = $null } }
if (-not $state.PSObject.Properties['doneJobs']) { $state | Add-Member -NotePropertyName doneJobs -NotePropertyValue @() }
if (-not $state.PSObject.Properties['lastJob']) { $state | Add-Member -NotePropertyName lastJob -NotePropertyValue $null }
function Save-State {
    try { Save-JsonFile -Path $statePath -InputObject $state -Depth 4 -ErrorAction Stop }
    catch { Write-RunLog "Could not save ${statePath}: $($_.Exception.Message)" }
}
Save-State

function Get-Identity {
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $prod = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
    # Match WinPE on PCs that only fill out the SMBIOS product record.
    $maker = "$($cs.Manufacturer)".Trim()
    $model = "$($cs.Model)".Trim()
    if (-not $maker) { $maker = "$($prod.Vendor)".Trim() }
    if (-not $model) { $model = "$($prod.Name)".Trim() }
    # PEFirmwareType is only there in WinPE: in Windows the loader it started from says it (winload.efi = UEFI).
    # Reading PEFirmwareType alone made a UEFI laptop report legacy BIOS and refuse the reimage.
    $fw = 'Unknown'
    $bcd = "$(& bcdedit.exe /enum '{current}' 2>$null)"
    if ($bcd -match 'winload\.efi') { $fw = 'UEFI' } elseif ($bcd -match 'winload\.exe') { $fw = 'Legacy' }
    else { try { $null = Confirm-SecureBootUEFI -ErrorAction Stop; $fw = 'UEFI' } catch { } }
    [pscustomobject]@{ serial = "$($bios.SerialNumber)".Trim(); uuid = "$($prod.UUID)".Trim(); maker = $maker; model = $model
        firmware = $fw; domain = "$($cs.Domain)"; partOfDomain = [bool]$cs.PartOfDomain; user = "$($cs.UserName)" }
}

function Get-Network {
    # The adapters with a gateway first (the one the console reaches), then the rest; IPv4 only.
    $nics = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True' -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress })
    $nics = @($nics | Sort-Object { if ($_.DefaultIPGateway) { 0 } else { 1 } }, InterfaceIndex)
    # Wired: a cable (or dock) is connected. WinPE has no Wi-Fi, so a reimage of a PC on Wi-Fi only can't reach the
    # share from WinPE ("System error 53" in WinPE). $null when Windows can't say.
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
$script:keyIds = @(try { Get-AgentKeyIds $keys } catch { Write-RunLog "Could not read the console keys: $($_.Exception.Message)" })
Write-RunLog ("Agent started: {0}, serial {1}, agent id {2}, checks in to {3} every {4} s; {5}" -f $env:COMPUTERNAME, $identity.serial, $state.agentId, $statusFolder, $every,
    $(if ($keys) { "takes jobs signed by console key $($script:keyIds -join ', ')" } else { 'no console key: takes no jobs' }))
if (-not (Test-UsableSerial $identity.serial)) { Write-RunLog "The BIOS serial '$($identity.serial)' is not unique to this PC: the agent can't check in. It stops."; exit 1 }

$script:lastCheckIn = [datetime]::MinValue
$script:lastError = ''
$script:osInfo = $null
$script:osInfoRead = [datetime]::MinValue
function Get-OsInfo {
    # The Windows name and version and the start time change only with an update or a restart (which restarts the
    # agent too): read once an hour, not at every 30-second check-in.
    if (-not $script:osInfo -or ((Get-Date) - $script:osInfoRead).TotalMinutes -ge 60) {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) { $script:osInfo = [pscustomobject]@{ Name = "$($os.Caption) $($os.Version)".Trim(); BootTime = $os.LastBootUpTime }; $script:osInfoRead = Get-Date }
    }
    $script:osInfo
}
function Send-CheckIn {
    Get-ComputerAccount
    $net = Get-Network
    $os = Get-OsInfo
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    # Free space on C: from .NET: no WMI query at each check-in.
    $free = try { [int64]([IO.DriveInfo]::new("$env:SystemDrive".TrimEnd(':'))).TotalFreeSpace } catch { $null }
    $deploy = if ($config.PSObject.Properties['deploy']) { $config.deploy } else { $null }
    $script:lastCheckIn = Get-Date
    # A problem building the record is logged (once) and tried again at the next check-in: the agent keeps running.
    $record = try { New-AgentCheckIn -Identity $identity -Network $net -Deploy $deploy -AgentId $state.agentId -AgentVersion $script:agentVersion -AgentCode $script:agentCode -KeyIds $script:keyIds -InstallId $installId -CheckInSeconds $every `
        -Account $script:account -AccountSid $script:accountSid -OU (Get-AgentComputerOU) -Os $(if ($os) { $os.Name }) -UserSignedIn "$($cs.UserName)" `
        -BootTime $(if ($os) { $os.BootTime }) -FreeC $free -Result (Get-DeployResultLine) -Job $state.lastJob -ErrorAction Stop
    } catch {
        $m = "Could not make the check-in: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        if ($script:lastError -ne $m) { Write-RunLog $m }
        $script:lastError = $m
        return
    }
    try {
        Save-AgentCheckIn -StatusFolder $statusFolder -Record $record
        # The first one is logged: a check-in that works said nothing, so the log looked like it never did.
        if (-not $script:checkedIn) {
            Write-RunLog "Checked in to $(Get-AgentFolder $statusFolder) as $($record.serial).json"
            $state | Add-Member -NotePropertyName lastCheckIn -NotePropertyValue ([pscustomobject]@{
                agentId = $record.agentId; lastSeen = $record.lastSeen; keyIds = @($record.keyIds); installId = $record.installId
            }) -Force
            Save-State
            $script:checkedIn = $true
        }
        elseif ($script:lastError) { Write-RunLog 'Checked in again' }
        $script:lastError = ''
    } catch {
        # Logged once until it works again: the share is down, or the computer account can't write there.
        if ($script:lastError -ne $_.Exception.Message) { Write-RunLog "Could not check in to ${statusFolder}: $($_.Exception.Message)" }
        $script:lastError = $_.Exception.Message
    }
}

function Set-JobState($Job, [string]$JobState, [string]$Message) {
    $state.lastJob = [pscustomobject][ordered]@{ id = "$($Job.id)"; action = "$($Job.action)"; state = $JobState; message = $Message; at = (Get-Date).ToUniversalTime().ToString('o') }
    Save-State
    Send-CheckIn
}

function Set-JobFailed($Job, $ErrorRecord) {
    Write-RunLog "Job $($Job.id) FAILED: $($ErrorRecord.Exception.Message)"
    Set-JobState $Job 'Failed' $ErrorRecord.Exception.Message
}

function Copy-JobPayload($Job, [string]$JobDir, [string]$Part, [string]$Destination, [string]$What) {
    # The files the console put next to the job (<job folder>\<Part>), copied to -Destination and checked against
    # the SHA-256 it signed. -What names them in the error ("the task's").
    Copy-AgentFolder -Source ([IO.Path]::Combine($JobDir, $Part)) -Destination $Destination
    $hash = Get-AgentPayloadHash $Destination
    if ($hash -ne "$($Job.payloadSha256)".ToUpperInvariant()) { throw "$What SHA-256 ($hash) is not the one the console signed" }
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
        # All files or none: a failed copy leaves the agent as it was, never half old and half new.
        Install-AgentFiles -Source $work -Destination $dir -Names @(Get-AgentFileNames)
        Write-RunLog "Agent updated from $script:agentCode to ${code}: starting again"
        Set-JobState $Job 'Done' "Updated to $code"
        Start-Process -FilePath cmd.exe -ArgumentList "/c timeout /t 10 >nul & schtasks /Run /TN `"ImagingTool\Agent`"" -WindowStyle Hidden
        $script:restart = $true
    } catch {
        Set-JobFailed $Job $_
    } finally {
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
        if ($r -eq 'Sent') { Write-RunLog "First boot could not reach the share: its result is on the Dashboard now" }
        elseif ($r -eq 'NoRow') { Write-RunLog 'No Dashboard row for this PC: first boot''s result stays on this PC (DeployResult.txt)' }
        $script:firstBootSent = $true
    } catch {
        $m = "Could not send first boot's result to the Dashboard: $($_.Exception.Message)"
        if ($script:lastReportError -ne $m) { Write-RunLog $m }
        $script:lastReportError = $m
    }
}

$script:lastSlowRound = [datetime]::MinValue
# Every post-deploy check again once a day while one did not pass: the first an hour after the agent starts (first
# boot runs them itself), then every 24 hours. While BitLocker has not passed, the first is 10 minutes after the start:
# first boot sees encryption a few minutes in ("Encrypting, 92 % done"), and used space is encrypted within minutes, so
# an hour left the Dashboard showing that percent long after the drive was done (GWHZLG3, 2026-12-22).
$script:nextRecheck = if ($(try { Get-AgentRecheckHours } catch { 24 }) -eq 1) { (Get-Date).AddMinutes(10) } else { (Get-Date).AddHours(1) }
function Invoke-SlowRound {
    # Every 5 minutes, not at each check-in (every 30 s): the failed apps, and the checks once a day (every 10 minutes
    # while BitLocker has not passed).
    if (((Get-Date) - $script:lastSlowRound).TotalMinutes -lt 5) { return }
    $script:lastSlowRound = Get-Date
    Invoke-FailedAppsRetry
    if ((Get-Date) -ge $script:nextRecheck) {
        $script:nextRecheck = (Get-Date).AddHours(24)
        try {
            $fixed = @(Sync-AgentDeployChecks -StatusFolder $statusFolder -Serial $identity.serial)
            # While BitLocker has not passed: every 10 minutes, so the Dashboard row follows the encryption closely.
            $hours = Get-AgentRecheckHours
            $script:nextRecheck = if ($hours -eq 1) { (Get-Date).AddMinutes(10) } else { (Get-Date).AddHours($hours) }
            if ($fixed) { Write-RunLog "Checks run again: $(@($fixed | ForEach-Object { "$($_.name) $($_.result)" }) -join ', '): deploy result and Dashboard updated"; Send-CheckIn }
        } catch { Write-RunLog "Could not run the checks again: $($_.Exception.Message)" }
    }
}

function Invoke-FailedAppsRetry {
    # The applications that failed at first boot (C:\ProgramData\ImagingTool\RetryApps): installed again an hour
    # after first boot, then hourly, up to 3 tries. Skipped while another install runs (it is tried 5 minutes later).
    $r = Invoke-AppRetryPlan -By 'the agent' -WaitMinutes 0 -MinMinutes 60 -Log { param($m) Write-RunLog $m } `
        -OnResults { param($Plan, $Results) Publish-AppRetryResults -Plan $Plan -Results $Results -By 'the agent' -Log { param($m) Write-RunLog $m } }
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
        Write-RunLog "Job $($job.id) ($($job.action)) refused: $why"
        Remove-AgentJob -StatusFolder $statusFolder -Serial $identity.serial -JobFileOnly -RequestId $job.id
        Set-JobState $job 'Refused' $why
        return
    }
    # A reimage scheduled for later (the Computers tab's When): kept until then, and said once in the check-in.
    $startAt = Get-AgentJobStartTime -Job $job
    if ($startAt) {
        $last = $state.lastJob
        if (-not ($last -and "$($last.id)" -eq "$($job.id)" -and "$($last.state)" -eq 'Scheduled')) {
            Write-RunLog "Job $($job.id): reimage scheduled for $($startAt.ToString('yyyy-MM-dd HH:mm')), asked by $($job.requestedBy)"
            Set-JobState $job 'Scheduled' "Reimage at $($startAt.ToString('yyyy-MM-dd HH:mm'))"
        }
        return
    }
    # Taken: it can't run twice, even if the restart below does not happen.
    $state.doneJobs = @(@($state.doneJobs) + "$($job.id)" | Select-Object -Last 20)
    Write-RunLog "Job $($job.id): $($job.action) asked by $($job.requestedBy) at $($job.createdAt)"
    if ($job.action -eq 'update') {
        try { Invoke-UpdateJob $job $jobDir }
        finally { Remove-AgentJob -StatusFolder $statusFolder -Serial $identity.serial -RequestId $job.id }
        return
    }
    Set-JobState $job 'Running' 'Copying the boot image'
    $work = [IO.Path]::Combine($dir, 'Work')
    $wim = [IO.Path]::Combine($work, 'boot.wim')
    try {
        [void][IO.Directory]::CreateDirectory($work)
        $source = [IO.File]::Open([IO.Path]::Combine($jobDir, 'boot.wim'), 'Open', 'Read', 'Read')
        try {
            $destination = [IO.File]::Open($wim, 'Create', 'Write', 'None')
            try {
                $buffer = New-Object byte[] (4MB)
                $progressClock = [Diagnostics.Stopwatch]::StartNew()
                while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $destination.Write($buffer, 0, $read)
                    if ($progressClock.Elapsed.TotalSeconds -ge 20) {
                        $pending = Get-AgentJob -StatusFolder $statusFolder -Serial $identity.serial
                        if ($pending.id -ne $job.id) { throw 'The reimage request was cancelled or replaced.' }
                        Send-CheckIn
                        $progressClock.Restart()
                    }
                }
                $destination.Flush($true)
            } finally { $destination.Dispose() }
        } finally { $source.Dispose() }
        Send-CheckIn
        $hash = (Get-FileHash -LiteralPath $wim -Algorithm SHA256).Hash
        if ($hash -ne "$($job.bootWimSha256)".ToUpperInvariant()) { throw "the boot image's SHA-256 ($hash) is not the one the console signed" }
        # Serialize cancellation and the final boot decision with the console.
        $guard = Open-GuardFile "$jobDir.guard"
        try {
            $pending = Get-AgentJob -StatusFolder $statusFolder -Serial $identity.serial
            $deadline = ConvertFrom-IsoTime $job.expiresAt
            if ($pending.id -ne $job.id -or $pending.signature -ne $job.signature -or
                -not $deadline -or $deadline.ToUniversalTime() -le [datetime]::UtcNow) {
                throw 'The reimage request was cancelled, replaced or expired.'
            }
            Write-RunLog 'Boot image copied and checked; adding the one-time WinPE boot entry'
            $r = Invoke-LocalDiskBoot -ComputerName $env:COMPUTERNAME -Method Local -BootWim $wim -DelaySeconds ([int]$job.delaySeconds) -Message "$($job.message)"
            Write-RunLog "Restarting into WinPE in $($job.delaySeconds) s (boot entry $($r.BootEntry))"
            Set-JobState $job 'Restarting' "Restarting into WinPE in $($job.delaySeconds) s"
            # The share's copy is not needed any more (this PC's account may delete it).
            try { [IO.File]::Delete([IO.Path]::Combine($jobDir, 'boot.wim')) } catch { }
        } finally { $guard.Dispose() }
    } catch {
        Set-JobFailed $job $_
    } finally {
        try { [IO.File]::Delete($wim) } catch { }
        Remove-AgentJob -StatusFolder $statusFolder -Serial $identity.serial -JobFileOnly -RequestId $job.id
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
            if ($script:restart) { Write-RunLog 'The agent stops for its update; the new one starts in a few seconds.'; break }
        } catch {
            $m = "Error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
            if ($script:lastLoopError -ne $m) { Write-RunLog $m }
            $script:lastLoopError = $m
        }
        if ($Once) { break }
        Start-Sleep -Seconds 5
    }
} catch {
    Write-RunLog "The agent stopped: $($_.Exception.Message)"
    exit 1
} finally {
    if ($owned) { try { $mutex.ReleaseMutex() } catch { } }
}
