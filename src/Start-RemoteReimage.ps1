<#
.SYNOPSIS
    Reimages running PCs through their agent: for each one, queues a job on the deployment share, has its agent
    start WinPE from the PC's own disk, and waits until its deploy has started.
.DESCRIPTION
    Run by the console's Computers tab (hidden, with its progress in a progress window), or by hand on an admin PC.
    For each PC:
      1. Its agent must have checked in lately (ImagingAgent.psm1). A PC without one (Reinstall agent on the
         Computers tab puts it there), whose agent is silent, that answers with another name, starts in legacy BIOS
         mode, has a serial many PCs share or is on Wi-Fi only is skipped, with nothing changed on it.
      2. Writes Reimage\<serial>.json on the share: the answer file (it names the PC) and the OU to join it back into.
      3. Puts a job the console signed and the network boot image in Status\Agents\Jobs\<serial>: the agent copies
         WinPE to C:\_ImagingBoot, adds a one-time boot entry, suspends BitLocker for one restart, and restarts
         the PC after a warning. No WinRM or file sharing on the PC is needed.
      4. Waits until WinPE on that PC has taken the job (Reimage\Started). From there the deploy shows on the
         Dashboard like any other.
    Needs the console's agent signing key and a deployment share (deploy-settings.json share.path) that WinPE maps.
.EXAMPLE
    .\src\Start-RemoteReimage.ps1 -ContentRoot \\server\Deploy -BootWim D:\Deploy\Boot\boot.wim -AnswerFile Staff-W11 -Computers PC01,PC02
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ContentRoot,     # the deployment share WinPE maps (jobs go there)
    [Parameter(Mandatory)][string]$BootWim,         # the network boot image to start on each PC
    [Parameter(Mandatory)][string]$AnswerFile,
    [string]$SourceStamp,
    [string]$TargetsFile,           # JSON from the console: [{ name, address, ou }]; deleted once read. Each PC joins back into its OU
    [string[]]$Computers,           # or names/addresses (these join the answer file's OU)
    [int]$TimeoutMinutes = 20,      # how long to wait for each PC to start its deploy
    [string]$StatusFolder,          # where the agents check in (the Dashboard's folder); default <ContentRoot>\Status
    [string]$KeyRoot,               # the content root whose config\secrets holds the agent signing key; default ContentRoot
    [string]$StartAt,               # a scheduled reimage ('o' date): each agent keeps its job and restarts the PC then
    [string]$ProgressFile,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'MediaContent.psm1')
Import-Module (Join-Path $PSScriptRoot 'RemoteReimage.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1') -Force   # Get-TemplateFolder
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImagingAgent.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1') -Force    # ConvertFrom-IsoTime

$LogPath = Start-BuildLog -LogPath $LogPath
$RestartDelay = 60          # seconds of warning for anyone logged on
$AgentPickupMinutes = 10   # how long an agent has to take its job
$startTime = $null
if ($StartAt) {
    $startTime = ConvertFrom-IsoTime $StartAt -Local
    if (-not $startTime) { throw "-StartAt '$StartAt' is not a time (yyyy-MM-ddTHH:mm:ss)." }
    if ($startTime -le (Get-Date)) { $startTime = $null }
}
$whenText = if ($startTime) { Format-ReimageStartTime $startTime } else { '' }

$targets = @(Get-ReimageTargetList -TargetsFile $TargetsFile -Computers $Computers)
if (-not $targets) { throw 'No computers to reimage.' }

$pcs = @(for ($i = 0; $i -lt $targets.Count; $i++) {
    $t = $targets[$i]
    [pscustomobject]@{
        Id = "pc$i"; Name = "$($t.name)".ToUpperInvariant(); OU = "$($t.ou)"
        ExpectedSerial = "$($t.serial)"; ExpectedUuid = "$($t.uuid)"
        State = 'Pending'; Serial = $null; RequestId = $null; RequestedAt = $null; RestartAt = $null
        AgentJob = $null; QueuedAt = $null
    }
})
$reimageSteps = @($pcs | ForEach-Object { , @($_.Id, $_.Name) })
Start-BuildProgress -Path $ProgressFile -Title "Reimaging $($pcs.Count) PC$(if ($pcs.Count -ne 1) { 's' }) with $AnswerFile" -LogPath $LogPath -Steps $reimageSteps
Write-Host "Reimaging $($pcs.Count) PC(s) with template $AnswerFile from $ContentRoot$(if ($startTime) { " at $($startTime.ToString('yyyy-MM-dd HH:mm'))" })" -ForegroundColor Cyan

try {
    if (-not (Test-Path -LiteralPath ([IO.Path]::Combine((Get-TemplateFolder -Root $ContentRoot), "$AnswerFile.xml")))) { throw "Template $AnswerFile is not on $ContentRoot." }
    if ($SourceStamp -and (Get-ReimageSourceStamp -Share $ContentRoot -Name $AnswerFile) -ne $SourceStamp) {
        throw 'The selected template or image changed. Confirm the reimage again.'
    }
    # The agents that checked in lately, and the console's key to sign their jobs.
    $checkIns = @(); $bootHash = $null
    $checkInCache = @{}
    $startedJobCache = @{}
    if (-not $StatusFolder) { $StatusFolder = Join-Path $ContentRoot 'Status' }
    $agentKey = Get-AgentSigningKey -ContentRoot $(if ($KeyRoot) { $KeyRoot } else { $ContentRoot })
    if (-not $agentKey) { throw 'No agent signing key (config\secrets\agent-key.xml) on this content root: click Reinstall agent on the Computers tab once, it makes the key.' }
    $keyId = Get-AgentKeyId (ConvertTo-AgentPublicKey $agentKey)
    Write-Host "Jobs are signed with console key $keyId ($(if ($KeyRoot) { $KeyRoot } else { $ContentRoot })\config\secrets\agent-key.xml)"
    try { $checkIns = @(Get-AgentCheckIns -StatusFolder $StatusFolder -Cache $checkInCache) } catch { Write-Host "Could not read the agents' check-ins in ${StatusFolder}: $($_.Exception.Message)" }
    # The agents write their job's progress there as their computer accounts.
    if ($checkIns) { try { $null = Grant-StatusFolderAccess -StatusFolder $StatusFolder } catch { Write-Warning "Cannot verify Status permissions. $($_.Exception.Message)" } }
    $index = Get-AgentCheckInIndex -CheckIns $checkIns

    # One PC at a time up to its restart: each copy of boot.wim is a few hundred MB.
    $queuedSerials = @{}
    foreach ($p in $pcs) {
        Start-BuildStep $p.Id -Detail 'Reading the PC'
        if ($p.Name -match ':' -or $p.Name -match '^\d+(\.\d+){3}$') {
            $ip = $p.Name -as [ipaddress]
            $matchesByIp = @($checkIns | Where-Object { $ip -and $_.Online -and ($_.ipAddress -as [ipaddress]) -eq $ip })
            if ($matchesByIp.Count -ne 1) {
                Stop-PcStep $p 'Not reimaged: the address must match exactly one active agent.'
                continue
            }
            $agent = $matchesByIp[0]
            $p.Name = $agent.computerName
        } else { $agent = Find-AgentCheckIn -Index $index -ComputerName $p.Name }
        if (-not $agent -or -not $agent.agentId) {
            Write-Host "$($p.Name): no agent has checked in from it. Select it and click Reinstall agent on the Computers tab (or run <share>\Agent\Install-Agent.cmd on it as administrator), then reimage it."
            Stop-PcStep $p 'Not reimaged: it has no agent; click Reinstall agent first'; continue
        }
        if (($SourceStamp -and -not $p.ExpectedSerial) -or ($p.ExpectedSerial -and $p.ExpectedSerial -ne $agent.serial) -or
            (($SourceStamp -or $p.ExpectedUuid) -and $p.ExpectedUuid -ne "$($agent.uuid)")) {
            Stop-PcStep $p 'Not reimaged: the hardware identity changed. Verify this computer and select it again.'
            continue
        }
        if ($queuedSerials["$($agent.serial)"]) {
            Stop-PcStep $p 'Skipped duplicate target for this serial.'
            continue
        }
        if ($agent.AmbiguousName) {
            Stop-PcStep $p 'Not reimaged: multiple active agents report this computer name. Verify their serial numbers.'
            continue
        }
        if (-not $agent.Online) {
            Write-Host "$($p.Name): its agent last checked in $($agent.LastSeenText): the PC is off, asleep or off the network."
            Stop-PcStep $p "Not reimaged: its agent last checked in $($agent.LastSeenText); turn the PC on and try again"; continue
        }
        # TES: its agent trusted another console key and refused the job as "not signed by the console".
        if (Test-AgentKeyMismatch -Agent $agent -KeyId $keyId) {
            $trusts = if ($agent.PSObject.Properties['keyIds']) { "console key $(@($agent.keyIds) -join ', ')" } else { 'another console key (its last job was refused as not signed)' }
            Write-Host "$($p.Name): its agent trusts $trusts, not this console's key $keyId, so it refuses this console's jobs. The agent was put there by another console or content root. Select the PC and click Reinstall agent: that gives it this console's key. Then reimage it."
            Stop-PcStep $p 'Not reimaged: its agent trusts another console key; click Reinstall agent on it, then Reimage'; continue
        }
        try {
            $problems = @(Test-RemoteTarget -Info (ConvertTo-AgentTargetInfo $agent) -ExpectedName $p.Name)
            if ($problems) { Stop-PcStep $p "Not reimaged: $($problems[0])"; continue }
            # WinPE has no Wi-Fi: on Wi-Fi only, the PC would restart into WinPE and not reach the share.
            if ($agent.PSObject.Properties['wired'] -and $agent.wired -eq $false) {
                Write-Host "$($p.Name): its agent says it has no network cable connected (Wi-Fi only). WinPE has no Wi-Fi, so it could not reach the share. Connect a cable or a dock, wait for its next check-in (about $(if ($agent.CheckInSeconds -ge 120) { "$([int]($agent.CheckInSeconds / 60)) min" } else { 'a minute' })), then try again."
                Stop-PcStep $p 'Not reimaged: it is on Wi-Fi only; WinPE needs a network cable or dock'; continue
            }
            # An agent from before scheduled jobs would refuse one (it can't check its signature): it updates itself
            # within minutes while the console is open.
            if ($startTime -and -not (Test-AgentFeature -Agent $agent -Feature 'startAt')) {
                Write-Host "$($p.Name): its agent is older than scheduled reimages. The console updates it within a few minutes while it is open; then schedule it again, or reimage it now."
                Stop-PcStep $p 'Not scheduled: its agent is too old for a later time; try again in a few minutes, or reimage now'; continue
            }
            Set-BuildStepProgress $p.Id -Percent 20 -Detail 'Giving the job to its agent'
            if (-not $bootHash) { $bootHash = (Get-FileHash -LiteralPath $BootWim -Algorithm SHA256).Hash }
            $p.Serial = "$($agent.serial)"
            $queued = (New-ReimageJob -ContentRoot $ContentRoot -Serial $p.Serial -Uuid "$($agent.uuid)" -AnswerFile $AnswerFile `
                -ComputerName $p.Name -OU "$($p.OU)" -ExpiresHours ([Math]::Max(2, [Math]::Ceiling($TimeoutMinutes / 60) + 1)) -StartAt $startTime)
            $p.RequestedAt = "$($queued.requestedAt)"
            $p.RequestId = $queued.id
            $queuedSerials[$p.Serial] = $true
            $p.AgentJob = New-AgentJob -RequestId $p.RequestId -StatusFolder $StatusFolder -PrivateKey $agentKey -CheckIn $agent -BootWim $BootWim -BootWimSha256 $bootHash -DelaySeconds $RestartDelay -StartAt $startTime
            $p.State = 'AgentQueued'; $p.QueuedAt = Get-Date
            Write-Host "$($p.Name): job given to its agent (last check-in $($agent.LastSeenText), $($agent.ipAddress))"
            Set-BuildStepProgress $p.Id -Percent 40 -Detail 'Waiting for its agent to take the job'
        } catch {
            Write-Host "$($p.Name): could not give the job to its agent: $($_.Exception.Message)"
            if ($p.RequestId) { Remove-ReimageJob -ContentRoot $ContentRoot -Serial $p.Serial -RequestId $p.RequestId; Remove-AgentJob -StatusFolder $StatusFolder -Serial $p.Serial -RequestId $p.RequestId }
            Stop-PcStep $p "Not reimaged: could not give the job to its agent"
        }
    }

    # Then wait for WinPE on each PC to take its job.
    while ($true) {
        $waiting = @($pcs | Where-Object { $_.State -in 'Restarting', 'AgentQueued' })
        if (-not $waiting) { break }
        if (@($waiting | Where-Object State -eq 'AgentQueued')) {
            $index = Get-AgentCheckInIndex -CheckIns @(try { Get-AgentCheckIns -StatusFolder $StatusFolder -Cache $checkInCache } catch { })
        }
        foreach ($p in $waiting) {
            if ($p.State -eq 'AgentQueued') {
                # The agent says what it did with the job in its check-in.
                $now = Find-AgentCheckIn -Index $index -Serial $p.Serial
                $js = if ($now -and $now.job -and "$($now.job.id)" -eq "$($p.AgentJob.id)") { $now.job } else { $null }
                if ($js -and $js.state -eq 'Scheduled') {
                    # Its agent has the job and restarts the PC at that time by itself: nothing more to wait for here.
                    $p.State = 'Started'
                    Write-Host "$($p.Name): its agent has the job and reimages it at $($startTime.ToString('yyyy-MM-dd HH:mm'))" -ForegroundColor Green
                    Complete-BuildStep $p.Id -Detail "Scheduled for ${whenText}: follow it on the Dashboard then"
                    continue
                }
                if ($js -and $js.state -eq 'Restarting') {
                    $p.State = 'Restarting'; $p.RestartAt = (Get-Date).AddSeconds($RestartDelay)
                    Write-Host "$($p.Name): its agent restarts it into WinPE in $RestartDelay s"
                    Set-BuildStepProgress $p.Id -Percent 70 -Detail 'Restarting into WinPE'
                    continue
                }
                $copyExpired = $false
                if ($js -and $js.state -eq 'Running') {
                    $copyExpired = Test-AgentCopyTimeout -QueuedAt $p.QueuedAt -ReceivedAt $now.ReceivedAt -IdleMinutes $AgentPickupMinutes -TimeoutMinutes $TimeoutMinutes
                    if (-not $copyExpired) {
                        Set-BuildStepProgress $p.Id -Percent 55 -Detail 'Its agent is copying WinPE'
                        continue
                    }
                }
                if ($copyExpired -or ($js -and $js.state -in 'Refused', 'Failed') -or (Get-Date) -gt $p.QueuedAt.AddMinutes($AgentPickupMinutes)) {
                    $why = if ($copyExpired) { 'Timed out waiting for the agent to finish copying WinPE. Check the PC and share.' }
                           elseif ($js) { "its agent: $($js.state), $($js.message)" } else { "its agent did not take the job within $AgentPickupMinutes min" }
                    Write-Host "$($p.Name): $why"
                    if ($js -and "$($js.message)" -match 'not signed by the console|another console key') {
                        Write-Host "$($p.Name): its agent does not trust this console's key $keyId (agent put there by another console or content root, or before a key change). Select the PC and click Reinstall agent, then reimage it. Its log: C:\Windows\Temp\ImagingAgent.log."
                    }
                    Remove-AgentJob -StatusFolder $StatusFolder -Serial $p.Serial -RequestId $p.RequestId
                    Remove-ReimageJob -ContentRoot $ContentRoot -Serial $p.Serial -RequestId $p.RequestId
                    Stop-PcStep $p $(if ($copyExpired) { "Reimage unconfirmed. $why" } else { "Not reimaged: $why" })
                }
                continue
            }
            if (Get-StartedJob -ContentRoot $ContentRoot -Serial $p.Serial -RequestedAt $p.RequestedAt -RequestId $p.RequestId -Cache $startedJobCache) {
                $p.State = 'Started'
                Write-Host "$($p.Name): deploy started" -ForegroundColor Green
                Complete-BuildStep $p.Id -Detail 'Deploy started: follow it on the Dashboard'
                Remove-AgentJob -StatusFolder $StatusFolder -Serial $p.Serial -RequestId $p.RequestId
            } elseif ((Get-Date) -gt $p.RestartAt.AddMinutes($TimeoutMinutes)) {
                Remove-ReimageJob -ContentRoot $ContentRoot -Serial $p.Serial -RequestId $p.RequestId
                # Its startup task takes WinPE off the disk at the next Windows start.
                Remove-AgentJob -StatusFolder $StatusFolder -Serial $p.Serial -RequestId $p.RequestId
                Stop-PcStep $p "WinPE did not start the deploy within $TimeoutMinutes min: check the PC's screen (network, share)"
            } elseif ((Get-Date) -gt $p.RestartAt) {
                Set-BuildStepProgress $p.Id -Percent 85 -Detail 'Waiting for WinPE to start the deploy'
            }
        }
        Start-Sleep -Seconds 5
    }

    Write-Host ''
    $null = Complete-PcRun -Pcs $pcs -DoneState 'Started' -DoneText 'started' -OneFailed 'The PC was not reimaged, see the row below.' -ManyFailed '{0} of {1} PCs were not reimaged, see the rows below.'
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    Stop-BuildProgress -Message $_.Exception.Message
    throw
} finally {
    Stop-BuildLog -LogPath $LogPath
}
if (@($pcs | Where-Object State -ne 'Started').Count) { exit 1 }
