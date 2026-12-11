<#
.SYNOPSIS
    Puts the agent on running PCs that were imaged before it existed, and waits for each one to check in.
.DESCRIPTION
    Run by the console's Computers tab (Reinstall agent, hidden, with its progress in a progress window), or by hand.
    For each PC: reaches it over PowerShell remoting, or when that is off its admin share and a one-time SYSTEM
    service (RemoteReimage.psm1), copies the agent to C:\ProgramData\ImagingTool\Agent (administrators and SYSTEM
    only) with agent.json (the status folder and the console's public key), makes the SYSTEM task ImagingTool\Agent
    and starts it (ImagingAgent.psm1, Install-AgentOnRemotePC). Then waits up to 3 minutes for its first check-in.
    Newly deployed PCs get the agent at deploy; this is only for the ones already out there.

    -Here installs it on this PC instead, for a PC the console cannot reach (WinRM and the admin share blocked): the
    console keeps a copy of this script, the agent files and agent.json (where to check in, the console's public key)
    in <share>\Agent. On the PC, right-click \\server\share\Agent\Install-Agent.cmd and pick Run as administrator.
    One installer for both (Patrick, 2026-12-06): the same Install-AgentOnRemotePC, over the local channel.
.EXAMPLE
    .\src\Install-RemoteAgent.ps1 -ContentRoot \\server\Deploy -StatusFolder \\server\Deploy\Status -Computers PC01,PC02
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File \\server\Deploy\Agent\Install-RemoteAgent.ps1 -Here
#>
[CmdletBinding()]
param(
    [string]$ContentRoot,           # holds config\agent-public-key.xml (made here the first time); not with -Here
    [string]$StatusFolder,          # where the agents check in (a UNC path); not with -Here
    [switch]$Here,                  # this PC, from <share>\Agent (agent.json next to this script)
    [string]$TargetsFile,           # JSON from the console: [{ name, address }]; deleted once read
    [string[]]$Computers,
    [string]$CredentialFile,        # Export-Clixml of a PSCredential (only this user can read it); deleted once read
    [int]$WaitMinutes = 3,
    [string]$ProgressFile,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'

if ($Here) {
    # Install-Agent.cmd on a PC the console cannot reach. Only the agent files are in <share>\Agent, not BuildSteps.
    function Write-Step([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

    try {
        $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run it as administrator: right-click Install-Agent.cmd, then Run as administrator.'
        }
        $cs = Get-CimInstance Win32_ComputerSystem
        if (-not $cs.PartOfDomain) { throw 'This PC is not in the domain: the agent checks in as the computer account, so it only works on domain PCs.' }
        $configPath = [IO.Path]::Combine($PSScriptRoot, 'agent.json')
        if (-not [IO.File]::Exists($configPath)) { throw "No agent.json next to this script ($PSScriptRoot). Open the console once so it puts it there." }
        $config = [IO.File]::ReadAllText($configPath) | ConvertFrom-Json
        Import-Module ([IO.Path]::Combine($PSScriptRoot, 'JsonFile.psm1')) -Force
        Import-Module ([IO.Path]::Combine($PSScriptRoot, 'RemoteReimage.psm1')) -Force
        Import-Module ([IO.Path]::Combine($PSScriptRoot, 'ImagingAgent.psm1')) -Force

        Write-Step "Installing the agent on $env:COMPUTERNAME; it will check in to $($config.statusFolder)" Cyan
        $expectedKeys = @(Get-AgentKeyIds $config.publicKeys)
        $installId = [guid]::NewGuid().ToString('N')
        $config | Add-Member -NotePropertyName installId -NotePropertyValue $installId -Force
        $started = Get-Date
        $ch = Open-RemoteChannel -ComputerName $env:COMPUTERNAME -Method Local
        Install-AgentOnRemotePC -Channel $ch -SourceDir $PSScriptRoot -Config $config
        Write-Step 'Agent installed and started. Waiting for its first check-in...'

        $serial = "$((Get-CimInstance Win32_BIOS).SerialNumber)".Trim()
        $checkIn = [IO.Path]::Combine((Get-AgentFolder $config.statusFolder), "$(ConvertTo-SerialKey $serial).json")
        $log = "$env:WINDIR\Temp\ImagingAgent.log"
        $ok = $false
        while (((Get-Date) - $started).TotalMinutes -lt $WaitMinutes) {
            Start-Sleep -Seconds 5
            try {
                $fi = [IO.FileInfo]::new($checkIn)
                if ($fi.Exists -and (Test-AgentInstallCheckIn -Agent (Read-JsonFile -Path $checkIn) -Since $started -KeyIds $expectedKeys -InstallId $installId -ReceivedAt $fi.LastWriteTimeUtc)) {
                    $ok = $true; break
                }
            } catch { }
            # This account may not read the Status folder. The agent persists proof after its first successful report.
            if (Test-AgentInstallCheckIn -Agent (Get-LocalAgentCheckIn) -Since $started -KeyIds $expectedKeys -InstallId $installId) { $ok = $true; break }
        }
        if ($ok) {
            Write-Step "Done: $env:COMPUTERNAME checked in. The console's Computers tab shows it in the Agent column." Green
            exit 0
        }
        $state = Get-AgentLocalState
        foreach ($l in @($state.Lines)) { Write-Step "  agent log: $l" }
        $why = Get-AgentLogProblem -State $state
        Write-Step "No check-in seen within $WaitMinutes min. $why (log: $log)" Yellow
        if ($state.State) { Write-Step "  task ImagingTool\Agent: $($state.State)$(if ($state.Result) { ", last result $($state.Result)" })" }
        # Read only: an antivirus that blocked one of the agent's files in the last hour.
        try {
            foreach ($d in @(Get-MpThreatDetection -ErrorAction Stop | Where-Object { $_.InitialDetectionTime -gt $started.AddHours(-1) -and "$($_.Resources)" -match 'ImagingTool|ImagingAgent' })) {
                Write-Step "  Microsoft Defender blocked: $($d.Resources -join ', ') at $($d.InitialDetectionTime)" Yellow
            }
        } catch { }
        Write-Step 'If the log says it checked in, this account just may not read the Status folder: look at the console instead.' Yellow
        exit 1
    } catch {
        Write-Step $_.Exception.Message Red
        exit 1
    }
}

if (-not $ContentRoot -or -not $StatusFolder) { throw 'Give -ContentRoot and -StatusFolder, or -Here on the PC itself.' }
Import-Module (Join-Path $PSScriptRoot 'RemoteReimage.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImagingAgent.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force

$LogPath = Start-BuildLog -LogPath $LogPath
$credential = $null
if ($CredentialFile) {
    try { $credential = Import-Clixml -LiteralPath $CredentialFile } finally { Remove-Item -LiteralPath $CredentialFile -Force -ErrorAction SilentlyContinue }
}
$targets = @(Get-ReimageTargetList -TargetsFile $TargetsFile -Computers $Computers)
if (-not $targets) { throw 'No computers to put the agent on.' }

$pcs = @(for ($i = 0; $i -lt $targets.Count; $i++) {
    [pscustomobject]@{ Id = "pc$i"; Name = "$($targets[$i].name)".ToUpperInvariant(); Address = $(if ($targets[$i].address) { "$($targets[$i].address)" } else { "$($targets[$i].name)" }); State = 'Pending'; Since = $null; Reached = $null; Method = $null; InstallId = [guid]::NewGuid().ToString('N') }
})
Start-BuildProgress -Path $ProgressFile -Title "Installing the agent on $($pcs.Count) PC$(if ($pcs.Count -ne 1) { 's' })" -LogPath $LogPath -Steps @($pcs | ForEach-Object { , @($_.Id, $_.Name) })

function Get-RemoteAgentProblem($p) {
    # The last lines of the agent's log and its task's state, over the same way in as the install.
    $ch = Open-RemoteChannel -ComputerName $p.Reached -Credential $credential -Method $p.Method
    try {
        $r = @(Invoke-RemoteChannel -Channel $ch -ScriptBlock (Get-AgentStateScript))[0]
    } finally { Close-RemoteChannel $ch }
    foreach ($l in @($r.Lines)) { Write-Host "  $($p.Name) agent log: $l" }
    Get-AgentLogProblem -State $r
}

try {
    $publicKey = Get-AgentPublicKey -ContentRoot $ContentRoot -Create
    $expectedKey = Get-AgentKeyId $publicKey
    Write-Host "Console key $expectedKey; the agents check in to $StatusFolder every 30 s" -ForegroundColor Cyan
    # The agents write there as their computer accounts: when the share is on this PC, make sure Domain Computers may.
    try { foreach ($l in (Grant-StatusFolderAccess -StatusFolder $StatusFolder).Lines) { Write-Host $l } }
    catch { Write-Host "Could not check the rights on ${StatusFolder}: $($_.Exception.Message)" -ForegroundColor Yellow }
    $up = Get-RemoteOnlineState -ComputerName @($pcs | ForEach-Object Address)
    foreach ($p in $pcs) {
        Start-BuildStep $p.Id -Detail 'Reaching the PC'
        $check = $up[$p.Address]
        if (-not $check -or -not $check.Online) { Stop-PcStep $p "Not reached: $(if ($check) { $check.Detail } else { 'not checked' })"; continue }
        $method = $check.Method
        if ($method -eq 'WinRM' -and $check.Smb -and $check.Address -match '^\d{1,3}(\.\d{1,3}){3}$') { $method = 'Smb' }
        $ch = $null
        try {
            try { $ch = Open-RemoteChannel -ComputerName $check.Address -Credential $credential -Method $method }
            catch {
                $next = if ($check.Smb) { 'Smb' } else { '' }
                if ($method -ne 'WinRM' -or -not $next -or -not (Test-WinRMSignInError $_.Exception.Message)) { throw }
                Write-Host "$($p.Name): WinRM would not sign in from this PC; going through its admin share instead"
                $ch = Open-RemoteChannel -ComputerName $check.Address -Credential $credential -Method $next
            }
            Set-BuildStepProgress $p.Id -Percent 30 -Detail 'Copying the agent'
            $config = New-AgentConfig -StatusFolder $StatusFolder -PublicKeys @($publicKey) `
                -Deploy ([pscustomobject]@{ answerFile = ''; image = ''; toolVersion = ''; deployedAt = '' })
            $config | Add-Member -NotePropertyName installId -NotePropertyValue $p.InstallId
            $p.Since = Get-Date
            Install-AgentOnRemotePC -Channel $ch -SourceDir $PSScriptRoot -Config $config
            Write-Host "$($p.Name): agent installed over $($ch.Method); waiting for its first check-in"
            $p.State = 'Waiting'; $p.Reached = $ch.ComputerName; $p.Method = $ch.Method
            Set-BuildStepProgress $p.Id -Percent 70 -Detail 'Waiting for its first check-in'
        } catch {
            Write-Host "$($p.Name): $($_.Exception.Message)"
            Stop-PcStep $p (Get-RemotingProblemText -Message $_.Exception.Message -Account $(if ($credential) { $credential.UserName } else { "$env:USERDOMAIN\$env:USERNAME" }))
        } finally { Close-RemoteChannel $ch }
    }

    $checkInCache = @{}
    while ($true) {
        $waiting = @($pcs | Where-Object State -eq 'Waiting')
        if (-not $waiting) { break }
        $index = Get-AgentCheckInIndex -CheckIns @(try { Get-AgentCheckIns -StatusFolder $StatusFolder -Cache $checkInCache } catch { })
        foreach ($p in $waiting) {
            $a = Find-AgentCheckIn -Index $index -ComputerName $p.Name
            if ($a -and (Test-AgentInstallCheckIn -Agent $a -Since $p.Since -KeyIds $expectedKey -InstallId $p.InstallId -ReceivedAt $a.ReceivedAt)) {
                $p.State = 'Done'
                Write-Host "$($p.Name): checked in from $($a.ipAddress)" -ForegroundColor Green
                Complete-BuildStep $p.Id -Detail "Checked in from $($a.ipAddress)"
            } elseif ((Get-Date) -gt $p.Since.AddMinutes($WaitMinutes)) {
                # Installed, but no check-in: read why from the agent's own log and task on the PC.
                $why = try { Get-RemoteAgentProblem $p } catch { "its log could not be read ($($_.Exception.Message))" }
                Stop-PcStep $p "No check-in within $WaitMinutes min. $why (C:\Windows\Temp\ImagingAgent.log on the PC)"
            }
        }
        Start-Sleep -Seconds 5
    }
    $null = Complete-PcRun -Pcs $pcs -DoneState 'Done' -DoneText 'PCs checked in' -OneFailed 'The agent is not working on this PC, see the row below.' -ManyFailed '{0} of {1} PCs have no working agent, see the rows below.'
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    Stop-BuildProgress -Message $_.Exception.Message
    throw
} finally {
    Stop-BuildLog -LogPath $LogPath
}
if (@($pcs | Where-Object State -ne 'Done').Count) { exit 1 }
