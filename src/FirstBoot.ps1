<#
.SYNOPSIS
    Runs as SYSTEM on the deployed PC from SetupComplete.cmd, before the logon screen (or from the startup task).
.DESCRIPTION
    Deploy-Image.ps1 copies this to C:\Temp with firstboot.json and the answer file's applications.
    Installs the applications in order, applies options, runs FIRSTBOOT tasks, turns on BitLocker, runs the post-deploy checks
    (PostDeployChecks.psm1), then removes what it staged in C:\Temp. The checks and their state stay in C:\ProgramData\ImagingTool,
    where the agent runs them again once a day while one did not pass.
    Each step is recorded in C:\Temp\firstboot-progress.json (FirstBootState.psm1). When the PC restarts in the middle
    (an installer or a task that restarts it), the startup task starts this again and it carries on after the last
    finished step; the step the restart cut short is not run again. It gives up after 5 starts.
    When firstboot.json has a status folder, reports progress to the console's dashboard from 90 to 100 %.
    That folder is a UNC path written as the computer account (SYSTEM), so the share must let Domain Computers
    write to it; if it cannot be reached the deployment still finishes and the dashboard shows it as Stalled.
#>
param(
    # Started by the ImagingTool\FirstBoot startup task (after a restart, or when Windows skipped SetupComplete.cmd).
    # Without it: started by SetupComplete.cmd, before the logon screen.
    [switch]$FromTask
)
$ErrorActionPreference = 'Continue'
$log = "$env:WINDIR\Temp\FirstBoot.log"
Import-Module (Join-Path $PSScriptRoot 'ScriptLog.psm1') -Force
function Write-RunLog([string]$Message) { Write-ScriptLog -Path $log -Message $Message }

$deployDir = $PSScriptRoot
# Only one run goes at a time (firstboot.lock). The task stays until first boot has finished so it can recover after
# an unexpected restart.
$taskName = 'ImagingTool\FirstBoot'
function Get-FirstBootCleanupCommand([string]$Dir, [switch]$KeepScript) {
    # -KeepScript: the startup task could not be deleted, so FirstBoot.ps1 (admins only) stays where the task points;
    # its next start sees first boot finished and tries again. Nobody else can then put a script there.
    # firstboot-progress.json stays as the record that first boot finished.
    $d = $Dir.TrimEnd('\')
    $folders = 'Apps', 'Tasks', '.firstboot-state' | ForEach-Object { "rd /s /q `"$d\$_`"" }
    $keep = @('firstboot.json', 'firstboot-progress.json') + @(if ($KeepScript) { 'FirstBoot.ps1', 'FirstBootState.psm1', 'JsonFile.psm1', 'ScriptLog.psm1', 'firstboot.lock' })
    $names = @(Get-FirstBootFileNames | Where-Object { $keep -notcontains $_ })
    $files = $names | ForEach-Object { "del /f /q `"$d\$_`"" }
    (@($folders) + @($files)) -join ' & '
}
Import-Module ([IO.Path]::Combine($deployDir, 'FirstBootState.psm1')) -Force
Import-Module ([IO.Path]::Combine($deployDir, 'JsonFile.psm1'))
$progressPath = [IO.Path]::Combine($deployDir, 'firstboot-progress.json')
$checkpointStage = [IO.Path]::Combine($deployDir, '.firstboot-state')
$planPath = [IO.Path]::Combine($deployDir, 'firstboot.json')
function Complete-FirstBootCleanup {
    try {
        $pending = Join-Path $env:ProgramData 'ImagingTool\Tasks\firstboot.pending'
        if ([IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }
        [IO.File]::Delete($planPath)
    }
    catch {
        Write-RunLog "Could not clear first-boot markers; the startup task will retry: $($_.Exception.Message)"
        exit 1
    }
    & schtasks.exe /Delete /TN $taskName /F 2>&1 | Out-Null
    $taskDeleted = $LASTEXITCODE -eq 0
    Write-RunLog "Startup task $taskName removed: $taskDeleted"
    # Wait for this process to release its lock before deleting the staged files in the shared Temp directory.
    Start-Process -FilePath cmd.exe -ArgumentList "/c timeout /t 5 >nul & $(Get-FirstBootCleanupCommand $deployDir -KeepScript:(-not $taskDeleted))" -WindowStyle Hidden
}
if ($FromTask) {
    # Keep installers out of Windows Setup even when OOBE takes a long time. Not forever: after 8 hours this run
    # stops and says so; the startup task runs first boot again at the next start.
    $setupWait = [Diagnostics.Stopwatch]::StartNew()
    $setupLogged = $false
    while ($true) {
        $setup = Get-ItemProperty 'HKLM:\SYSTEM\Setup' -ErrorAction SilentlyContinue
        if ($setup -and -not $setup.SystemSetupInProgress -and -not $setup.OOBEInProgress) { break }
        if (-not $setupLogged) { Write-RunLog 'Windows setup (OOBE) is still running; first boot waits for it to finish'; $setupLogged = $true }
        if ($setupWait.Elapsed.TotalHours -ge 8) {
            Write-RunLog 'Windows setup (OOBE) is still running after 8 hours; this run stops and first boot starts again at the next start'
            exit 0
        }
        Start-Sleep -Seconds 30
    }
}
$runTime = [Diagnostics.Stopwatch]::StartNew()
$who = if ($FromTask) { 'first-boot task' } else { 'SetupComplete.cmd, before the logon screen' }
# Held until this process ends (a restart ends it too).
$script:FirstBootLock = Get-FirstBootLock -Path ([IO.Path]::Combine($deployDir, 'firstboot.lock'))
if (-not $script:FirstBootLock) { Write-RunLog "First boot is running already; this run ($who) stops"; exit 0 }
try { $progress = Read-FirstBootProgress -Path $progressPath }
catch {
    Write-RunLog "Could not read first boot progress at $progressPath. The deployment plan and startup task are still in place. $($_.Exception.Message)"
    exit 1
}
if ((Get-FirstBootStepState -Progress $progress -Step 'finished') -eq 'Done') {
    Write-RunLog "First boot finished earlier; resuming cleanup ($who)"
    Complete-FirstBootCleanup
    exit 0
}
function Save-Progress {
    try { Save-FirstBootProgress -Progress $progress -Path $progressPath -StagingDirectory $checkpointStage }
    catch {
        Write-RunLog "Could not save first boot progress; the startup task will retry: $($_.Exception.Message)"
        exit 1
    }
}
$progress.runs = [int]$progress.runs + 1
Save-Progress
$giveUp = -not (Test-FirstBootRunsLeft -Progress $progress)
if ($progress.runs -gt 1) {
    Write-RunLog "Started again by the $who after a restart (start $($progress.runs)); carrying on after the last finished step"
} else {
    Write-RunLog "Started by the $who"
}
if ($giveUp) { Write-RunLog "WARNING: the PC restarted during first boot $($progress.runs - 1) times; the steps left are skipped (see the lines above for the last one that ran)" }
$plan = Read-JsonFile -Path $planPath
if (-not $plan -or -not $plan.answerFile) {
    Write-RunLog 'Could not read the deployment plan; the startup task will retry.'
    exit 1
}
Write-RunLog "First boot for template $($plan.answerFile)"
# A PC that ran sysprep at its first start (image captured without sysprep): its scripts are done. The answer file
# copy in there is normally gone already; the log stays in C:\Windows\Temp\SysprepAtDeploy.log.
Remove-Item -LiteralPath (Join-Path $env:ProgramData 'ImagingTool\Sysprep') -Recurse -Force -ErrorAction SilentlyContinue
# Setup ran, so sysprep did finish: a failure notice the first start left on the logon screen (it gave up waiting
# while sysprep was still busy) is wrong now. Only that notice, never one the organization set.
$noticeKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
if ((Get-ItemProperty -Path $noticeKey -Name legalnoticecaption -ErrorAction SilentlyContinue).legalnoticecaption -eq 'Deployment not finished: sysprep failed') {
    Set-ItemProperty -Path $noticeKey -Name legalnoticecaption -Value '' -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $noticeKey -Name legalnoticetext -Value '' -ErrorAction SilentlyContinue
    Write-RunLog 'Removed the sysprep failure notice from the logon screen: sysprep finished after all.'
}

# Setup has finished. Apply the template's account choice before waiting for
# the status share or starting installers that might restart the machine.
$adminFailure = $null
if (-not $giveUp -and (Get-FirstBootStepState -Progress $progress -Step 'options') -ne 'Done') {
    Start-FirstBootStep -Progress $progress -Step 'options'; Save-Progress
    if ($plan.enableAdministrator) {
        # By SID (RID 500): the account is "Administrateur" on French Windows, and net user Administrator failed there.
        # Get-LocalUser reads this PC's own accounts only. The WMI user account class also lists every domain account on a
        # domain-joined PC, which on a large domain never finished, so first boot stopped here.
        try {
            $admin = Get-LocalUser -ErrorAction Stop | Where-Object { "$($_.SID)" -like 'S-1-5-21-*-500' } | Select-Object -First 1
            if (-not $admin) { throw 'Built-in Administrator account not found.' }
            & net.exe user $admin.Name /active:yes | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "net user failed with exit code $LASTEXITCODE." }
            $verified = Get-LocalUser -SID $admin.SID -ErrorAction Stop
            if (-not $verified.Enabled) { throw 'Could not verify that the built-in Administrator is enabled.' }
            Write-RunLog "Built-in Administrator ($($admin.Name)) enabled."
        } catch {
            $adminFailure = [pscustomobject]@{ name = 'Enable local Administrator'; result = 'Failed'; detail = $_.Exception.Message }
            Write-RunLog "Administrator activation failed: $($adminFailure.detail)"
            # Kept, so a run after a restart still reports it, and not tried again at every restart (the restart
            # limit would then be given as the reason).
            Complete-FirstBootStep -Progress $progress -Step 'options-failed'
        }
    }
    Complete-FirstBootStep -Progress $progress -Step 'options'; Save-Progress
}
if (-not $adminFailure -and (Get-FirstBootStepState -Progress $progress -Step 'options-failed') -eq 'Done') {
    $adminFailure = [pscustomobject]@{ name = 'Enable local Administrator'; result = 'Failed'; detail = 'Could not enable the built-in Administrator (see FirstBoot.log).' }
}

$reporting = $false
if ($plan.PSObject.Properties['status'] -and $plan.status.folder) {
    Import-Module (Join-Path $deployDir 'DeployStatus.psm1') -Force
    # Probe early for a network that is almost ready. Keep six attempts over 50 seconds.
    foreach ($delay in 0, 2, 4, 8, 16, 20) {
        if ($delay) { Start-Sleep -Seconds $delay }
        $reporting = Resume-DeployStatus -Deploy $plan.deploy -Folder $plan.status.folder -Id $plan.status.id -LogPath @("$env:WINDIR\Temp\Deploy.log", $log) 3>$null
        if ($reporting) { break }
    }
    Write-RunLog $(if ($reporting) { "Reporting status to $($plan.status.folder)" } else { "Status folder $($plan.status.folder) unreachable; not reporting" })
}
$script:nextStatusTry = (Get-Date).AddMinutes(2)
function Set-Progress([string]$Step, [int]$Percent, [string]$Warning) {
    if ($Percent -gt $progress.percent) {
        $progress.percent = $Percent
        Save-Progress
    }
    # The status share was not reachable yet (network, domain join, or the computer account's rights still on their
    # way): try again every 2 minutes, so the dashboard picks the PC up instead of leaving it Stalled.
    if (-not $script:reporting -and $plan.PSObject.Properties['status'] -and $plan.status.folder -and (Get-Date) -ge $script:nextStatusTry) {
        $script:nextStatusTry = (Get-Date).AddMinutes(2)
        $script:reporting = Resume-DeployStatus -Deploy $plan.deploy -Folder $plan.status.folder -Id $plan.status.id -LogPath @("$env:WINDIR\Temp\Deploy.log", $log) 3>$null
        if ($script:reporting) { Write-RunLog "Reporting status to $($plan.status.folder)" }
    }
    if ($script:reporting) { Set-DeployStatus -Step $Step -Percent $progress.percent -Phase 'FirstBoot' -Warning $Warning -Fields @{ computerName = $env:COMPUTERNAME } }
}
# A PC deployed with no driver pack of its own (any maker the Driver Library has no pack for): its drivers from
# Windows Update, before the applications (some need the right graphics or network driver). Never fails the deploy.
if ($plan.PSObject.Properties['windowsUpdateDrivers'] -and $plan.windowsUpdateDrivers -and -not $giveUp) {
    $driverState = Get-FirstBootStepState -Progress $progress -Step 'wudrivers'
    if ($driverState -eq 'Interrupted') { Write-RunLog 'Windows Update drivers: the PC restarted during the install; not run again' }
    elseif ($driverState -eq 'New') {
        Start-FirstBootStep -Progress $progress -Step 'wudrivers'; Save-Progress
        Set-Progress 'Adding drivers from Windows Update' 90
        Import-Module (Join-Path $deployDir 'WindowsUpdateDrivers.psm1') -Force
        Write-RunLog 'No driver pack for this model: searching Windows Update for its drivers'
        $wu = Invoke-WindowsUpdateDrivers -TimeoutMinutes 20 -Log { param($m) Write-RunLog $m }
        Write-RunLog $wu.Summary
    }
    if ($driverState -ne 'Done') { Complete-FirstBootStep -Progress $progress -Step 'wudrivers'; Save-Progress }
}
Set-Progress 'Windows setup done; installing applications' 91
# Each app is skipped when its detection rules find it already installed, and checked again after it runs.
# No sleep until first boot ends: a laptop left at the logon screen went to sleep in the middle of the Office install.
Import-Module (Join-Path $deployDir 'LibraryPack.psm1') -Force
Set-SystemAwake -Continuous
Import-Module (Join-Path $deployDir 'AppPack.psm1') -Force
$total = @($plan.applications).Count
$n = 0
# Results of earlier starts (before a restart) are kept.
$appResults = @($progress.appResults)

foreach ($plain in $plan.applications) {
    $app = ConvertTo-AppDefinition -Name $plain.name -Json $plain
    $dir = Join-Path $deployDir "Apps\$($app.name)"
    $n++
    $step = "app:$n"
    $state = Get-FirstBootStepState -Progress $progress -Step $step
    if ($state -eq 'Done') { continue }
    if ($giveUp) {
        $r = [pscustomobject]@{ Status = 'Skipped'; ExitCode = $null; RebootNeeded = $false; Message = 'First boot exhausted its restart limit' }
    } elseif ($state -eq 'Interrupted') {
        Write-RunLog "$($app.name): the PC restarted during its install; not run again"
        $r = try { Get-InterruptedAppResult -Detection (Test-AppDetection -Definition $app -AppFolder $dir) }
             catch { Get-InterruptedAppResult -Detection ([pscustomobject]@{ HasRules = $false; Detected = $false }) }
    } else {
        if (Test-BeforeLogonTimeUp -Elapsed $runTime.Elapsed -FromTask:$FromTask) {
            # Windows has shown "Just a moment" for 45 minutes: let the logon screen come up. The startup task waits for
            # Setup to finish (this run to end), then carries on from this app.
            Write-RunLog "First boot has run for $([int]$runTime.Elapsed.TotalMinutes) minutes before the logon screen; $($app.name) and the steps after it run from the startup task after the logon screen"
            # Lock released first, so the task that starts now is not turned away as "running already".
            $script:FirstBootLock.Dispose()
            & schtasks.exe /Run /TN $taskName 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-RunLog "Could not start $taskName now (exit $LASTEXITCODE); it runs at the next start" }
            exit 0
        }
        Start-FirstBootStep -Progress $progress -Step $step; Save-Progress
        Write-RunLog "Installing $($app.name)"
        Set-Progress "Installing $($app.name) ($n of $total)" (91 + [int](7 * ($n - 1) / [Math]::Max(1, $total)))
        $r = try { Invoke-AppInstall -Definition $app -AppFolder $dir -LogPath "$env:WINDIR\Temp\App-$($app.name).log" -Log { param($m) Write-RunLog $m } }
             catch { [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; RebootNeeded = $false; Message = $_.Exception.Message } }
    }
    $result = ConvertTo-AppInstallOutcome -Name $app.name -Result $r -IncludeExitDetails
    if ($r.RebootNeeded) { $result | Add-Member -NotePropertyName detection -NotePropertyValue $app.detection }
    Write-RunLog "  $($app.name) $(if ($result.ok) { 'OK' } else { 'FAILED' }) ($($result.status)): $($result.message)"
    $appResults += $result
    $progress.appResults = @($appResults)
    Complete-FirstBootStep -Progress $progress -Step $step; Save-Progress
    if (-not $result.ok) {
        Set-Progress "Installed $($app.name)" (91 + [int](7 * $n / [Math]::Max(1, $total))) "$($app.name) failed ($($r.Status))"
    }
}

function Set-BitLockerADBackupPolicy {
    # The local policy values of "Choose how BitLocker-protected operating system drives can be recovered" with
    # "Save BitLocker recovery information to AD DS" ticked (recovery passwords and key packages). Returns $false,
    # and changes nothing, when a policy already sets OSRecovery: that is the domain's choice.
    $key = 'HKLM:\SOFTWARE\Policies\Microsoft\FVE'
    if ($null -ne (Get-ItemProperty -LiteralPath $key -Name OSRecovery -ErrorAction SilentlyContinue)) { return $false }
    if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
    $values = [ordered]@{ OSRecovery = 1; OSManageDRA = 1; OSRecoveryPassword = 2; OSRecoveryKey = 2; OSHideRecoveryPage = 0
                          OSActiveDirectoryBackup = 1; OSActiveDirectoryInfoToStore = 1; OSRequireActiveDirectoryBackup = 0 }
    foreach ($name in $values.Keys) { New-ItemProperty -LiteralPath $key -Name $name -Value $values[$name] -PropertyType DWord -Force | Out-Null }
    $true
}

$script:backupFailure = $null
function Invoke-ComputerGpupdate([int]$Seconds = 240) {
    # gpupdate /force asks "OK to restart? (Y/N)" when a computer policy can only run at startup, then waits for an
    # answer nobody types before the logon screen: 5CD5486G4X sat there from 15:55 to 09:32 the next morning
    # (2026-12-22). "N" answers it, and past the time limit gpupdate is stopped, so first boot always carries on.
    $dir = [IO.Path]::Combine($env:WINDIR, 'Temp')
    $in = [IO.Path]::Combine($dir, 'FirstBoot-gpupdate-in.txt')
    $out = [IO.Path]::Combine($dir, 'FirstBoot-gpupdate-out.txt')
    [IO.File]::WriteAllText($in, "N`r`nN`r`n")
    try {
        $p = Start-Process -FilePath gpupdate.exe -ArgumentList '/target:computer', '/force', '/wait:180' -NoNewWindow -PassThru `
            -RedirectStandardInput $in -RedirectStandardOutput $out -ErrorAction Stop
        $null = $p.Handle   # Windows PowerShell 5.1 gives no ExitCode without it
        if (-not $p.WaitForExit($Seconds * 1000)) {
            try { $p.Kill(); [void]$p.WaitForExit(10000) } catch { Write-RunLog "  Could not stop gpupdate: $($_.Exception.Message)" }
            return [pscustomobject]@{ ExitCode = -1; Text = "no answer after $Seconds s, stopped" }
        }
        $text = if ([IO.File]::Exists($out)) { @([IO.File]::ReadAllLines($out) | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' ' } else { '' }
        [pscustomobject]@{ ExitCode = $p.ExitCode; Text = $text }
    } catch {
        [pscustomobject]@{ ExitCode = -1; Text = $_.Exception.Message }
    } finally {
        # A file gpupdate still holds (stopped a moment ago) stays: its cleanup must never end the BitLocker step.
        foreach ($f in $in, $out) { try { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } } catch { Write-RunLog "  Could not delete ${f}: $($_.Exception.Message)" } }
    }
}

function Enable-DeployBitLocker($cfg) {
    $ErrorActionPreference = 'Stop'
    $script:protectorChangeStarted = $false
    # Recovery password first and backed up before anything is encrypted, then the TPM protector.
    $mount = $env:SystemDrive
    $vol = Get-BitLockerVolume -MountPoint $mount
    # Windows 11's own device encryption can have started already: the drive encrypts with a clear key and no
    # protection ("waiting for activation"), and its recovery key is saved nowhere. That one is taken over below:
    # recovery password backed up, then the TPM protector, which turns protection on.
    $takeOver = $vol.VolumeStatus -ne 'FullyDecrypted' -and "$($vol.ProtectionStatus)" -ne 'On'
    if ($vol.VolumeStatus -ne 'FullyDecrypted' -and -not $takeOver) { Write-RunLog "BitLocker: $mount is already $($vol.VolumeStatus) with protection on; left as is"; return }
    if ($takeOver) { Write-RunLog "BitLocker: Windows already started encrypting $mount ($($vol.VolumeStatus), $($vol.EncryptionMethod)) with no protector: adding the recovery key and the TPM" }
    $tpm = Get-Tpm
    if (-not $tpm.TpmPresent -or -not $tpm.TpmReady) {
        throw "BitLocker NOT enabled: TPM present $($tpm.TpmPresent), ready $($tpm.TpmReady). Turn the TPM on (BIOS settings) and redeploy."
    }
    # KeyProtector is not ordered. Never back up or roll back an older protector.
    $existing = @($vol.KeyProtector | ForEach-Object { $_.KeyProtectorId })
    if ($cfg.requireBackup) {
        $script:backupFailure = [pscustomobject]@{ name = 'BitLocker backup'; result = 'Failed'; detail = 'Required recovery key backup failed. Check FirstBoot.log and verify escrow before handoff.' }
    }
    $script:protectorChangeStarted = $true
    $vol = Add-BitLockerKeyProtector -MountPoint $mount -RecoveryPasswordProtector -WarningAction SilentlyContinue
    $added = @($vol.KeyProtector | Where-Object {
        $_.KeyProtectorType -eq 'RecoveryPassword' -and -not [string]::IsNullOrWhiteSpace($_.KeyProtectorId) -and $_.KeyProtectorId -notin $existing
    })
    if ($added.Count -ne 1) { throw 'BitLocker NOT enabled: could not identify a unique new recovery protector. Check protectors before retrying.' }
    $rp = $added[0]
    $saved = @()
    if ($cfg.backupToAD) {
        # The network and domain controller may not be up yet this early; try for about a minute.
        $policyRefreshed = $false; $policySetHere = $false
        for ($i = 1; $i -le 4 -and 'AD' -notin $saved; $i++) {
            try { Backup-BitLockerKeyProtector -MountPoint $mount -KeyProtectorId $rp.KeyProtectorId -ErrorAction Stop | Out-Null; $saved += 'AD' }
            catch {
                $message = $_.Exception.Message
                # A policy refusal never attempted a network operation. Unknown errors still get retries.
                $policyRefusal = $message -match 'Group Policy does not (permit|allow) (the )?storage of recovery information (to|in) Active Directory|strat\u00e9gie de groupe ne permet pas le stockage des informations de r\u00e9cup\u00e9ration dans Active Directory'
                # The refusal is expected right after the domain join and handled below, so it is not worded as a
                # failure: What happened and the Dashboard listed it as a warning on every deploy (5CD5486G4X,
                # 2026-12-23). If the backup still can't be done, the lines after say so.
                if ($policyRefusal) { Write-RunLog "  AD backup attempt $i refused by policy (normal right after the domain join): $message" }
                else { Write-RunLog "  AD backup attempt $i failed: $message" }
                if ($policyRefusal) {
                    # Right after the domain join (first boot runs before the logon screen) the computer has not
                    # received its Group Policy yet, so the domain's BitLocker policy is not there. The answer file
                    # asks for the AD backup, so the PC's own policy allows it now, as the domain policy "Choose how
                    # BitLocker-protected operating system drives can be recovered" will (5CD5486G4X, 2026-12-18: the
                    # domain has it, the key reached AD days later). Only when no policy sets it yet: a policy that
                    # says no is left alone. This comes first: it takes a second, where gpupdate waited 3 minutes and
                    # timed out (GWHZLG3, 2026-12-22).
                    if (-not $policySetHere) {
                        $policySetHere = $true
                        if (Set-BitLockerADBackupPolicy) {
                            Write-RunLog '  The domain''s BitLocker recovery policy is not on this PC yet: allowed the AD backup in this PC''s own policy, then trying again'
                            continue
                        }
                    }
                    # A policy is there and says no: it may be an old one, so fetch the domain's once.
                    if (-not $policyRefreshed) {
                        $policyRefreshed = $true
                        Write-RunLog '  Fetching the computer Group Policy (gpupdate), then trying again'
                        $gp = Invoke-ComputerGpupdate
                        Write-RunLog "  gpupdate exit $($gp.ExitCode)$(if ($gp.ExitCode -ne 0) { ": $($gp.Text)" })"
                        continue
                    }
                    Write-RunLog 'Check OS drive recovery policy: enable saving BitLocker recovery information to AD DS.'
                    break
                }
                if ($i -lt 4) { Start-Sleep -Seconds 15 }
            }
        }
    }
    if ($cfg.recoveryKeyFolder) {
        # As SYSTEM the share sees the computer account, so Domain Computers need write access to the folder.
        try {
            $serial = "$((Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue).SerialNumber)".Trim()
            $fileName = Get-RecoveryKeyFileName -ComputerName $env:COMPUTERNAME -Serial $serial
            $file = Save-RecoveryKeyFile -Folder $cfg.recoveryKeyFolder -FileName $fileName -Serial $serial -Protector $rp
            $saved += 'folder'
            Write-RunLog "  Recovery key file: $file"
        } catch { Write-RunLog "  Could not write the recovery key to $($cfg.recoveryKeyFolder): $($_.Exception.Message)" }
    }
    if ($saved) { $script:backupFailure = $null }
    Write-RunLog "BitLocker recovery key $($rp.KeyProtectorId) saved to: $(if ($saved) { $saved -join ', ' } else { 'nowhere' })"
    if (-not $saved -and $cfg.requireBackup) {
        Remove-BitLockerKeyProtector -MountPoint $mount -KeyProtectorId $rp.KeyProtectorId | Out-Null
        throw 'BitLocker NOT enabled: the recovery key could not be backed up (bitlocker/requireBackup).'
    }

    if ($takeOver) {
        # Already encrypting: the TPM protector replaces the clear key and turns protection on. The encryption
        # method stays the one Windows picked (changing it would mean decrypting the drive first).
        Add-BitLockerKeyProtector -MountPoint $mount -TpmProtector -WarningAction SilentlyContinue | Out-Null
        Resume-BitLocker -MountPoint $mount -ErrorAction Stop | Out-Null
        $now = Get-BitLockerVolume -MountPoint $mount
        if ("$($now.ProtectionStatus)" -ne 'On') { throw 'BitLocker protection is still off.' }
        Write-RunLog "BitLocker on $mount taken over from Windows' device encryption: protection $($now.ProtectionStatus), $($now.EncryptionMethod)"
        return
    }
    Enable-BitLocker -MountPoint $mount -EncryptionMethod XtsAes256 -UsedSpaceOnly:([bool]$cfg.usedSpaceOnly) -SkipHardwareTest -TpmProtector | Out-Null
    Write-RunLog "BitLocker enabled on $mount (TPM, XtsAes256); encryption continues in the background"
}

# FIRSTBOOT tasks in the answer file's order, all through Invoke-TaskPack: library tasks (Tasks tab) from
# C:\Temp\Tasks\<name>, each with its timeout and success codes.
# Each one logs to C:\Windows\Temp\Task-<name>.log, next to FirstBoot.log.
if (@($plan.tasks).Count -and -not $giveUp) { Set-Progress 'Running first boot tasks' 98 }
Import-Module (Join-Path $deployDir 'TaskPack.psm1') -Force
$taskResults = @($progress.taskResults)
$k = 0
foreach ($t in @($plan.tasks)) {
    $k++
    $step = "task:$k"
    $state = Get-FirstBootStepState -Progress $progress -Step $step
    if ($state -eq 'Done') { continue }
    $def = ConvertTo-TaskDefinition -Name $t.name -Json $t.task
    $label = $def.name
    if ($giveUp) {
        $taskResults += [pscustomobject]@{ name = $label; status = 'Skipped'; ok = $false; exitCode = $null; message = 'First boot exhausted its restart limit' }
    } elseif ($state -eq 'Interrupted') {
        Write-RunLog "FIRSTBOOT task ${label}: the PC restarted while it ran; not run again"
        $r = Get-InterruptedTaskResult
        $taskResults += [pscustomobject]@{ name = $label; status = $r.Status; ok = $false; exitCode = $null; message = $r.Message }
    } else {
        Start-FirstBootStep -Progress $progress -Step $step; Save-Progress
        Write-RunLog "FIRSTBOOT task $label"
        Set-Progress "Running task $label" 98
        $folder = Join-Path $deployDir "Tasks\$label"
        $r = try { Invoke-TaskPack -Definition $def -Folder $folder -ExtraArguments $t.arguments `
                       -LogPath "$env:WINDIR\Temp\$(Get-TaskLogName $label)" -Log { param($m) Write-RunLog $m } }
             catch { [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; Message = $_.Exception.Message } }
        $ok = $r.Status -eq 'Succeeded'
        Write-RunLog "  $label $(if ($ok) { 'OK' } else { 'FAILED' }) ($($r.Status)): $($r.Message)"
        $taskResults += [pscustomobject]@{ name = $label; status = $r.Status; ok = $ok; exitCode = $r.ExitCode; message = $r.Message }
        if (-not $ok) { Set-Progress "Ran task $label" 98 "Task $label failed ($($r.Status))" }
    }
    $progress.taskResults = @($taskResults)
    Complete-FirstBootStep -Progress $progress -Step $step; Save-Progress
}

# Run again when a restart cut it short: it leaves a drive that is already encrypting as it is.
if ($plan.bitlocker -and -not $giveUp -and (Get-FirstBootStepState -Progress $progress -Step 'bitlocker') -ne 'Done') {
    Start-FirstBootStep -Progress $progress -Step 'bitlocker'; Save-Progress
    # Retry a transient read failure once. Never repeat a partially applied protector change.
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            Enable-DeployBitLocker $plan.bitlocker
            Complete-FirstBootStep -Progress $progress -Step 'bitlocker'
            break
        } catch {
            Write-RunLog "BitLocker FAILED: $($_.Exception.Message)"
            if ($script:protectorChangeStarted -or $attempt -eq 2) { break }
            Start-Sleep -Seconds 2
        }
    }
    Save-Progress
}
if ($plan.bitlocker -and $giveUp -and (Get-FirstBootStepState -Progress $progress -Step 'bitlocker') -ne 'Done') { Write-RunLog 'BitLocker NOT enabled: first boot gave up after too many restarts' }

# Post-deploy checks. Their result stays in C:\ProgramData\ImagingTool (deploy-result.json) after C:\Temp is cleared:
# the agent runs them again from it once a day while one did not pass (a missing driver added later, say).
$run = $null
$verificationFailure = $null
$retryFields = @{}
if ($plan.PSObject.Properties['checks'] -and $plan.checks) {
    $retryFields = @{ plan = $plan.checks; status = $(if ($plan.PSObject.Properties['status']) { $plan.status } else { $null })
        appResults = @($appResults); taskResults = @($taskResults) }
    Set-Progress 'Running post-deploy checks' 99
    try {
        $toolDir = "$env:ProgramData\ImagingTool"
        New-Item -ItemType Directory -Path $toolDir -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $deployDir 'PostDeployChecks.psm1'), (Join-Path $deployDir 'DeployStatus.psm1'), (Join-Path $deployDir 'JsonFile.psm1') $toolDir -Force -ErrorAction Stop
        Import-Module (Join-Path $toolDir 'PostDeployChecks.psm1') -Force -ErrorAction Stop
        $run = Start-PostDeployCheck -InitialInstall -Plan $plan.checks -AppResults $appResults -TaskResults $taskResults
        if (-not $run.Results) { throw 'No verification results returned' }
        if ($adminFailure -or $script:backupFailure) {
            if ($adminFailure) { $run.Results = @($run.Results) + $adminFailure }
            if ($script:backupFailure) { $run.Results = @($run.Results) + $script:backupFailure }
            $run.Summary = Get-PostDeployCheckSummary -Results $run.Results
        }
        foreach ($r in $run.Results) { Write-RunLog ("  check {0,-8} {1}: {2}" -f $r.result, $r.name, $r.detail) }
        Write-RunLog "Post-deploy checks: $($run.Summary.Text)"
        $script:nextStatusTry = Get-Date; Set-Progress 'Post-deploy checks done' 99   # one more try at the status share first
        if ($reporting) { Set-DeployCheckResult -Results $run.Results -Summary $run.Summary -Warning (ConvertTo-CheckWarning $run.Summary) }
    } catch {
        Write-RunLog "Post-deploy checks could not finish: $($_.Exception.Message)"
        if (-not $run.Results) {
            $verificationFailure = [pscustomobject]@{ name = 'Deployment verification'; result = 'Failed'; detail = 'Checks incomplete. See FirstBoot.log' }
        }
    }
}

# Keep C:\Windows\Panther\unattend.xml intact. A SYSTEM task runs Clear-UnattendPasswords.ps1, which waits until OOBE
# is over, removes every password value, then deletes itself and the task.
# A copy with every password value removed is also kept in C:\Windows\Temp\unattend-deployed.xml.
$clearScript = "$env:ProgramData\ImagingTool\Clear-UnattendPasswords.ps1"
if (Test-Path -LiteralPath $clearScript) {
    & schtasks.exe /Create /F /TN 'ImagingTool\ClearUnattend' /SC ONLOGON /RU SYSTEM /RL HIGHEST /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$clearScript`"" 2>&1 | Out-Null
    Write-RunLog "Logon task ImagingTool\ClearUnattend (removes the passwords from unattend.xml after OOBE) created: exit $LASTEXITCODE"
    # Started by the startup task after OOBE: nobody may log on for a while, so clean now (the task stays if this fails).
    $setupNow = Get-ItemProperty 'HKLM:\SYSTEM\Setup' -ErrorAction SilentlyContinue
    if ($setupNow -and -not $setupNow.SystemSetupInProgress -and -not $setupNow.OOBEInProgress) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $clearScript -LogPath $log
    }
} else { Write-RunLog "No ${clearScript}: the passwords in unattend.xml are left to Windows Setup" }
$unattend = "$env:WINDIR\Panther\unattend.xml"
if (Test-Path -LiteralPath $unattend) {
    try {
        # The same remover Clear-UnattendPasswords.ps1 uses (ScriptLog.psm1), so the copy never keeps a password it would clear.
        (Remove-UnattendPasswordText (Get-Content -Raw $unattend)).Text |
            Set-Content -LiteralPath "$env:WINDIR\Temp\unattend-deployed.xml" -Encoding utf8
        Write-RunLog 'Copy of unattend.xml without passwords kept in C:\Windows\Temp\unattend-deployed.xml'
    } catch { Write-RunLog "Could not keep a copy of unattend.xml: $($_.Exception.Message)" }
}
# One clear result for this PC: ready or not, drivers, applications, tasks, join, BitLocker and total time.
# Kept in C:\Windows\Temp\DeployResult.txt next to FirstBoot.log; the Dashboard shows the same lines.
try {
    # Not -Force: importing it again would drop the status record that reporting to the dashboard uses.
    if (-not (Get-Command Get-DeployResultSummary -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $deployDir 'DeployStatus.psm1') }
    $deployInfo = if ($plan.PSObject.Properties['deploy'] -and $plan.deploy) { $plan.deploy } else { [pscustomobject]@{ answerFile = $plan.answerFile } }
    if (-not $progress.finishedAt) {
        $progress.finishedAt = (Get-Date).ToString('o')
        Save-FirstBootProgress -Progress $progress -Path $progressPath -StagingDirectory $checkpointStage
    }
    $deployInfo | Add-Member -NotePropertyName finished -NotePropertyValue $progress.finishedAt -Force
    $deployInfo | Add-Member -NotePropertyName state -NotePropertyValue 'Succeeded' -Force
    if (-not $deployInfo.PSObject.Properties['computerName'] -or -not $deployInfo.computerName) { $deployInfo | Add-Member -NotePropertyName computerName -NotePropertyValue $env:COMPUTERNAME -Force }
    # Without post-deploy checks, the install and task results alone.
    $checkResults = @(if ($run.Results) { $run.Results } else {
        @(@($appResults) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ name = "App: $($_.name)"; result = $(if (-not $_.ok) { 'Failed' } elseif ($_.rebootNeeded) { 'Warning' } else { 'Passed' }); detail = "$($_.status): $($_.message)" } }) +
        @(@($taskResults) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ name = "Task: $($_.name)"; result = $(if ($_.ok) { 'Passed' } else { 'Failed' }); detail = "$($_.message)" } })
        if ($verificationFailure) { $verificationFailure }
        if ($script:backupFailure) { $script:backupFailure }
        if ($adminFailure) { $adminFailure }
    })
    if ($giveUp) {
        $unfinished = @(
            if ($plan.enableAdministrator -and (Get-FirstBootStepState -Progress $progress -Step 'options') -ne 'Done') { 'Enable local Administrator' }
            if ($plan.bitlocker -and (Get-FirstBootStepState -Progress $progress -Step 'bitlocker') -ne 'Done') { 'Enable BitLocker' }
        )
        if ($unfinished) { $checkResults += [pscustomobject]@{ name = 'First boot'; result = 'Failed'; detail = "Restart limit reached before: $($unfinished -join ', ')" } }
    }
    $summary = Get-DeployResultSummary -Deploy $deployInfo -Checks $checkResults
    Save-AtomicTextFile -Path "$env:WINDIR\Temp\DeployResult.txt" -Text ($summary.Text + [Environment]::NewLine) -StagingDirectory $checkpointStage
    Write-RunLog ('Deployment result:' + [Environment]::NewLine + $summary.Text)
    # What it was made from: an app installed again later (by the agent) or BitLocker turned on makes it again whole.
    Save-LocalDeployResult -Deploy $deployInfo -Checks $checkResults -Fields $retryFields
} catch {
    Write-RunLog "Could not write the deployment result; the startup task will retry: $($_.Exception.Message)"
    exit 1
}

# Applications that failed are installed again later, silently as SYSTEM, by the agent at its check-ins (an hour from
# now, then hourly: Invoke-AppRetryPlan). Their packs move to C:\ProgramData\ImagingTool\RetryApps before C:\Temp is
# cleared. A PC without the agent (deployed with no network share) gets no retry: the result says which app failed.
try {
    $retry = New-AppRetryPlan -Applications @($plan.applications) -AppResults @($appResults) -Deploy $deployInfo -Checks @($checkResults) `
        -Status $(if ($plan.PSObject.Properties['status']) { $plan.status } else { $null })
    $agentHere = Test-Path -LiteralPath "$env:ProgramData\ImagingTool\Agent\ImagingAgent.ps1"
    if ($retry -and -not $agentHere) { Write-RunLog "$(@($retry.apps | ForEach-Object name) -join ', ') failed: no agent on this PC to install them again" }
    elseif ($retry -and (Get-FirstBootStepState -Progress $progress -Step 'retry-staged') -ne 'Done') {
        $retryDir = "$env:ProgramData\ImagingTool\RetryApps"
        if (Test-Path -LiteralPath $retryDir) { Remove-Item -LiteralPath $retryDir -Recurse -Force -ErrorAction Stop }
        New-Item -ItemType Directory -Path "$retryDir\Apps" -Force -ErrorAction Stop | Out-Null
        $acl = Get-AdminOnlyAclArgs -Path $retryDir -Folder
        & icacls.exe @acl 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not protect the application retry folder.' }
        foreach ($a in @($retry.apps)) {
            $src = Join-Path $deployDir "Apps\$($a.name)"
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination "$retryDir\Apps\" -Recurse -Force -ErrorAction Stop }
        }
        Save-JsonFile -Path (Join-Path $retryDir 'retry.json') -InputObject $retry -Depth 8
        Complete-FirstBootStep -Progress $progress -Step 'retry-staged'
        Save-FirstBootProgress -Progress $progress -Path $progressPath -StagingDirectory $checkpointStage
        Write-RunLog "$(@($retry.apps | ForEach-Object name) -join ', ') failed: the agent installs them again (in an hour, then hourly, up to $($retry.maxAttempts) tries)"
    }
} catch {
    Write-RunLog "Could not set up application retries; the startup task will retry: $($_.Exception.Message)"
    exit 1
}
if (-not $reporting) { $script:nextStatusTry = Get-Date; Set-Progress 'Finishing first boot' 99 }   # a last try at the status share
if ($reporting) {
    Set-DeployStatus -Step 'Deployment complete' -Percent 100 -State Succeeded -PreserveFinished -Fields @{
        computerName = $env:COMPUTERNAME
        finished = $progress.finishedAt
        checks = @($checkResults)
    }
}
# Start the staged agent after its local result and retry queue are ready.
$agentScript = "$env:ProgramData\ImagingTool\Agent\ImagingAgent.ps1"
if (Test-Path -LiteralPath $agentScript) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $agentScript -Register
    Write-RunLog "Agent task ImagingTool\Agent made and started: exit $LASTEXITCODE"
}
# Keep the recovery task and staged files until the completion checkpoint is durable.
try {
    Complete-FirstBootStep -Progress $progress -Step 'finished'
    Save-FirstBootProgress -Progress $progress -Path $progressPath -StagingDirectory $checkpointStage
} catch {
    Write-RunLog "Could not save the completion checkpoint; the startup task will retry: $($_.Exception.Message)"
    exit 1
}
Write-RunLog "First boot finished; removing what deploy staged in $deployDir"
Complete-FirstBootCleanup
