# Deploy-Image.ps1, part: what the operator and the console see (dot-sourced into Deploy-Image.ps1, so it shares
# its scope): the countdown, the progress window on this PC's screen, the dashboard's status folder, and the end
# of every run (logs, final state, the failure message).

function Wait-Countdown([int]$Seconds) {
    # Unattended mode: start after a short countdown that any key, or Change settings in the progress window, cancels.
    try {
        for ($s = $Seconds; $s -gt 0; $s--) {
            Write-Host -NoNewline "`rStarting in $s s. Press any key to cancel. "
            Set-DeployStatus -LocalOnly -Fields @{ countdown = $s }
            for ($t = 0; $t -lt 10; $t++) {
                if ([Console]::KeyAvailable) { [void][Console]::ReadKey($true); Write-Host ''; return $false }
                if (Receive-ProgressCancel) { Write-Host ''; return $false }
                Start-Sleep -Milliseconds 100
            }
        }
        Write-Host ''
        $true
    }
    finally { Set-DeployStatus -LocalOnly -Fields @{ countdown = 0 } }
}

function Wait-MediaRemoval([string]$Root, [int]$Seconds = 60) {
    # Waits until the USB stick holding the content is pulled out, at most $Seconds. The progress window counts down.
    try {
        for ($s = $Seconds; $s -gt 0; $s--) {
            if (-not (Test-Path -LiteralPath $Root)) { Write-Host ''; Write-DeployLog 'USB stick removed'; return }
            Write-Host -NoNewline "`rRemove the USB stick now. Continuing in $s s. "
            Set-DeployStatus -LocalOnly -Fields @{ removeMedia = $s }
            Start-Sleep -Seconds 1
        }
        Write-Host ''
        Write-DeployLog 'USB stick still in; continuing (the next boot is set to Windows Boot Manager on UEFI PCs)' -Level WARN
    }
    finally { Set-DeployStatus -LocalOnly -Fields @{ removeMedia = 0 } }
}

function Start-ProgressWindow([string]$ProgressPath) {
    # The window on this PC's screen (DeployProgressWindow.ps1), in its own process so it keeps redrawing while DISM runs.
    try {
        $script = Join-Path $PSScriptRoot 'DeployProgressWindow.ps1'
        # The process, so the end of this script can tell whether the window is still there to show a failure.
        Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$script`"",
            '-ProgressPath', "`"$ProgressPath`"", '-DeployProcessId', $PID)
    } catch {
        Write-DeployLog "Progress window not started: $($_.Exception.Message)" -Level WARN
        $false
    }
}

$script:LastDashboardWrite = [datetime]::MinValue
function Update-NativeStepStatus([string]$Step, [Nullable[int]]$Percent) {
    # Progress of a running DISM step. The local window gets every update; the dashboard (a file on a share)
    # every 15 s, which is also its heartbeat.
    $update = @{}
    if ($Step) { $update.Step = $Step }
    if ($null -ne $Percent) { $update.Percent = $Percent }
    if (((Get-Date) - $script:LastDashboardWrite).TotalSeconds -ge 15) {
        $script:LastDashboardWrite = Get-Date
        Set-DeployStatus @update
    } else { Set-DeployStatus -LocalOnly @update }
}

function Connect-StatusFolder([string]$Root, $Settings, [string]$SettingsPath) {
    # Where this PC reports progress for the console's dashboard (see Resolve-StatusTarget). $null if unreachable.
    $target = Resolve-StatusTarget -ContentRoot $Root -SharePath $Settings.share.path
    if (-not $target.Map) { return $target }
    try {
        # The share's Status folder (USB deployments reporting to the server): needs the network and the share account.
        & wpeutil.exe WaitForNetwork | Out-Null
        $user = $null; $pw = $null
        if ($Settings.share.user) {
            # The password the console encrypted into the settings. Without a password net use would stop and prompt,
            # so the account is only passed when its password is known.
            $cred = Get-ShareCredential -SettingsPath $SettingsPath -Decrypt $script:DecryptShare
            if ($cred.Password) { $user = $Settings.share.user; $pw = $cred.Password }
        }
        Mount-NetworkShare -LocalName 'R:' -RemoteName $target.Map -User $user -Password $pw
        $target
    } catch {
        # A USB deploy (content on the stick, not the share's Z:) keeps its status on the stick instead, so the
        # console still shows it once the stick is plugged in there (Import-StickDeployStatus). No first boot reporting.
        if ($Root.TrimEnd('\') -ne 'Z:') {
            Write-DeployLog "Status share $($target.Map) unavailable ($($_.Exception.Message)); keeping the status on the USB stick for the console's dashboard" -Level WARN
            return Resolve-StatusTarget -ContentRoot $Root
        }
        Write-DeployLog "Status share $($target.Map) unavailable, no progress reporting: $($_.Exception.Message)" -Level WARN
        $null
    }
}

function Complete-DeployRun([string]$Status, [string]$Failure, [string]$Root, $Hardware, $Answer, $Plan, $Settings, [string]$ComputerName, $Job) {
    # The end of every run, whatever happened: the log kept, the dashboard's final state, a failure message sent.
    # Returns whether the content is on a USB stick (a finished deploy waits for it to be pulled out).
    $logName = $null; $onStick = $false
    # Keep the log on the deployed disk and, when available, on the content root for central review.
    if (Test-Path 'W:\Windows') { Copy-Item 'X:\Windows\Temp\Deploy.log' 'W:\Windows\Temp\' -ErrorAction SilentlyContinue }
    if ($root -and $Hardware -and $status -ne 'CANCELLED') {
        $logDir = Join-Path $root 'Logs'
        New-Item -ItemType Directory -Path $logDir -Force -ErrorAction SilentlyContinue | Out-Null
        $logName = "{0}_{1:yyyyMMdd-HHmm}_{2}.log" -f $Hardware.Serial, (Get-Date), $status
        Copy-Item 'X:\Windows\Temp\Deploy.log' (Join-Path $logDir $logName) -ErrorAction SilentlyContinue
    }
    $final = @{ logFile = $logName }
    switch ($status) {
        'OK' {
            if ($plan -and $plan.PSObject.Properties['status']) {
                # FirstBoot.ps1 takes over from 90 % and marks the deployment finished.
                Set-DeployStatus -Step 'Waiting for first boot in Windows' -Percent 90 -Phase 'FirstBoot' -Fields $final
            } else {
                Set-DeployStatus -Step 'Image applied; applications install at first boot' -Percent 100 -State Succeeded -Fields $final
            }
        }
        'CANCELLED' { Set-DeployStatus -Step 'Cancelled by operator' -State Cancelled -Fields $final }
        'ERASED'    { Set-DeployStatus -Step 'PC erased (no Windows installed): turn it off' -Percent 100 -State Succeeded -Fields $final }
        default     { Set-DeployStatus -Message $failure -State Failed -Fields $final }
    }
    if ($status -eq 'FAILED') {
        # The Teams or mail message (deploy-settings "notify"): a failure in WinPE is always sent. Best effort.
        try {
            $notify = Get-DeployNotifySettings $settings
            if ($notify) {
                $who = @($(if ($ComputerName) { $ComputerName }), $(if ($Hardware) { "($($Hardware.Maker) $($Hardware.Model), serial $($Hardware.Serial))" })) -join ' '
                $body = @("Error: $failure", $(if ($answer) { "Answer file: $($answer.Name)" }), $(if ($logName) { "Log: $(Join-Path $root "Logs\$logName")" })) | Where-Object { $_ }
                foreach ($e in @(Send-DeployNotice -Notify $notify -Subject "$("$who".Trim()) - Deployment failed in WinPE" -Body ($body -join [Environment]::NewLine))) { Write-DeployLog $e -Level WARN }
            }
        } catch { Write-DeployLog "Deployment message not sent: $($_.Exception.Message)" -Level WARN }
    }
    if ($status -eq 'OK') {
        # A PC reimaged from the console restarts into Windows by itself: nobody may be there to do it.
        if ($job -and -not $answer.Shutdown -and -not $answer.Reboot) { $answer.Reboot = $true; Write-DeployLog 'Reimage job: restarting into Windows' }
        # The dashboard waits for first boot; the window on this PC is done with its part.
        $whenDone = if ($answer.Shutdown) { 'shutdown' } elseif ($answer.Reboot) { 'restart' } else { 'stay' }
        # Content on a disk of this PC is the USB stick (a network share has no disk number).
        $onStick = $null -ne (Get-ContentDiskNumber $root)
        Set-DeployStatus -LocalOnly -Step 'Image applied' -Percent 100 -State Succeeded -Fields @{ whenDone = $whenDone; removableMedia = $onStick }
    }
    $onStick
}
