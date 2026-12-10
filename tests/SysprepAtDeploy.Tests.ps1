# Plain-PowerShell tests for sysprep at deploy time (src/SysprepAtDeploy.psm1): the one-time startup command WinPE
# writes into the new Windows, Fast Startup detection on a captured disk, and what a PC reports when sysprep fails.
# Run: powershell -File tests\SysprepAtDeploy.Tests.ps1; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/SysprepAtDeploy.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# The startup command: SYSTEM\Setup SetupType 2 + CmdLine, and device encryption held off for that boot.
$cmd = Get-SysprepHookCommand
Assert-Equal $cmd 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\ImagingTool\Sysprep\Invoke-SysprepAtDeploy.ps1" -Stage Hook' 'hook command runs the script from the deployed C: drive'
$regArgs = @(Get-SysprepHookRegArgs -HiveKey 'HKLM\T' -Command $cmd -ControlSet 'ControlSet001' -PreventDeviceEncryption)
Assert-Equal $regArgs.Count 3 'three registry writes with device encryption held off'
Assert-Equal ($regArgs[0] -join ' ') 'add HKLM\T\Setup /v SetupType /t REG_DWORD /d 2 /f' 'SetupType 2 runs CmdLine before the logon screen'
Assert-Equal $regArgs[1][1] 'HKLM\T\Setup' 'CmdLine goes to the Setup key'
Assert-Equal $regArgs[1][7] $cmd 'CmdLine is the hook command, as one argument'
Assert-Equal ($regArgs[2] -join ' ') 'add HKLM\T\ControlSet001\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f' 'device encryption held off in the current control set'
$regArgs = @(Get-SysprepHookRegArgs -HiveKey 'HKLM\T' -Command $cmd -ControlSet 'ControlSet001')
Assert-Equal $regArgs.Count 2 'a value the reference already had is left alone'

Assert-Equal (Get-ControlSetName -Lines @('', 'HKEY_LOCAL_MACHINE\T\Select', '    Current    REG_DWORD    0x2', '')) 'ControlSet002' 'control set from Select\Current'
Assert-Equal (Get-ControlSetName -Lines @()) 'ControlSet001' 'control set defaults to 001 when unreadable'
Assert-Equal (Test-RegQueryHasValue -Name 'PreventDeviceEncryption' -Lines @('HKEY_LOCAL_MACHINE\T\X', '    PreventDeviceEncryption    REG_DWORD    0x0')) $true 'a listed value is found'
Assert-Equal (Test-RegQueryHasValue -Name 'PreventDeviceEncryption' -Lines @()) $false 'a missing key has no value'

Assert-Equal ((Get-SysprepArguments -UnattendPath 'C:\ProgramData\ImagingTool\Sysprep\unattend.xml') -join ' ') '/generalize /oobe /quit /quiet /unattend:C:\ProgramData\ImagingTool\Sysprep\unattend.xml' 'sysprep generalizes, goes to OOBE with the answer file, and quits (the script fixes the boot entry, then restarts)'
$repair = @(Get-BootEntryRepairArgs -SystemDrive 'C:')
Assert-Equal $repair.Count 2 'two bcdedit calls repair the boot entry'
Assert-Equal ($repair[0] -join ' ') '/set {default} device partition=C:' 'boot entry device back on C: (sysprep leaves locate=)'
Assert-Equal ($repair[1] -join ' ') '/set {default} osdevice partition=C:' 'boot entry osdevice back on C:'
Assert-Equal ((Get-BootEntryRepairArgs -SystemDrive 'C:\')[0] -join ' ') '/set {default} device partition=C:' 'a trailing backslash is dropped'
$script = Get-Content (Join-Path $PSScriptRoot '..\src\Invoke-SysprepAtDeploy.ps1') -Raw
Assert-Equal ($script -match "Repair-BootEntry\s*\r?\n\s*Write-Log 'Sysprep finished") $true 'the boot entry is repaired after sysprep, before the restart'

$cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$wu = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
Assert-Equal (@(Get-PendingRebootMarkers -ExistingKeys @($cbs, $wu)) -join ',') 'servicing,windowsupdate' 'both restart markers are named'
Assert-Equal (@(Get-PendingRebootMarkers -ExistingKeys @()).Count) 0 'no key, no marker'
Assert-Equal (@(Get-PendingRebootMarkers -ExistingKeys @($cbs)) -join ',') 'servicing' 'one key, one marker'
Assert-Equal (Test-RebootPendingFor -Markers @('servicing') -Attempt 1) $true 'pending servicing restarts before sysprep'
Assert-Equal (Test-RebootPendingFor -Markers @('servicing', 'windowsupdate') -Attempt 2) $true 'a second restart is allowed'
Assert-Equal (Test-RebootPendingFor -Markers @('servicing') -Attempt 3) $false 'restarts stop after two, sysprep is tried'
Assert-Equal (Test-RebootPendingFor -Markers @('windowsupdate') -Attempt 1) $false 'the Windows Update flag alone does not restart'
Assert-Equal (Test-RebootPendingFor -Markers @() -Attempt 1) $false 'no restart when none is pending'

# The Run stage handles the pending restart itself; the checks before sysprep must not stop on it again.
$run = Get-Content -Raw (Join-Path $repo 'src/Invoke-SysprepAtDeploy.ps1')
Assert-Equal ($run -match '-File \$prepare -CheckOnly -RemoveUserApps -SkipRebootCheck') $true 'sysprep at deploy runs the checks with -SkipRebootCheck'
Assert-Equal ($run -match "Set-StartupHook\r?\n\s*& shutdown\.exe /r") $true 'the startup hook is set again before each restart'
$prep = Get-Content -Raw (Join-Path $repo 'src/Prepare-Reference.ps1')
Assert-Equal ($prep -match 'if \(\$SkipRebootCheck\) \{ \$warnings\.Add') $true 'Prepare-Reference -SkipRebootCheck only warns about a pending restart'

$ok = Get-SysprepOutcome -ImageState 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE' -ExitCode 0
Assert-Equal $ok.Ok $true 'generalized Windows is a success'
$bad = Get-SysprepOutcome -ImageState 'IMAGE_STATE_COMPLETE' -ExitCode 1 -ErrorLines @(
    '2026-11-10 10:00:00, Error                 SYSPRP Package Microsoft.Foo_1.0 was installed for a user, but not provisioned for all users.',
    '2026-11-10 10:00:01, Error                 [0x0f0082] SYSPRP ActionPlatform::LaunchModule: Failure occurred while executing SysprepGeneralizeValidate')
Assert-Equal $bad.Ok $false 'not generalized is a failure'
Assert-Equal ($bad.Reason -like 'sysprep exited with code 1 and Windows is still IMAGE_STATE_COMPLETE. Last error: *SysprepGeneralizeValidate') $true 'the reason has the exit code and the last SYSPRP line'

$notice = Get-SysprepFailureNotice -Reason ("x" * 400)
Assert-Equal $notice.Caption 'Deployment not finished: sysprep failed' 'failure notice caption'
Assert-Equal ($notice.Text.Length -lt 600) $true 'a long reason is shortened on the logon screen'
Assert-Equal ($notice.Text -like '*C:\Windows\Temp\SysprepAtDeploy.log*') $true 'the notice points at the log'

# Fast Startup leaves 'hibr' at the start of hiberfil.sys; a full shutdown or a resume does not.
$dir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-sysprep-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    Assert-Equal (Test-HibernatedWindows -Root $dir) $false 'no hiberfil.sys: not hibernated'
    $hib = [IO.Path]::Combine($dir, 'hiberfil.sys')
    [IO.File]::WriteAllBytes($hib, [byte[]](0x68, 0x69, 0x62, 0x72, 0, 0, 0, 0))
    Assert-Equal (Test-HibernatedWindows -Root $dir) $true 'hibr signature: hibernated'
    [IO.File]::WriteAllBytes($hib, [byte[]](0x48, 0x49, 0x42, 0x52, 0, 0))
    Assert-Equal (Test-HibernatedWindows -Root $dir) $true 'HIBR signature: hibernated'
    [IO.File]::WriteAllBytes($hib, [byte[]](0, 0, 0, 0, 0, 0))
    Assert-Equal (Test-HibernatedWindows -Root $dir) $false 'an empty header: shut down fully'
    [IO.File]::WriteAllBytes($hib, [byte[]](0x77, 0x61, 0x6B, 0x65))
    Assert-Equal (Test-HibernatedWindows -Root $dir) $false 'wake signature: resumed, not hibernated'

    # WinPE tells a not-sysprepped image apart after applying it (Get-OfflineImageState on W:\).
    $stateDir = [IO.Path]::Combine($dir, 'Windows', 'Setup', 'State')
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    [IO.File]::WriteAllText([IO.Path]::Combine($stateDir, 'State.ini'), "[State]`r`nImageState=IMAGE_STATE_COMPLETE`r`n")
    Assert-Equal (Get-OfflineImageState -Root $dir).Generalized $false 'an applied image that was not sysprepped is detected'
    [IO.File]::WriteAllText([IO.Path]::Combine($stateDir, 'State.ini'), "[State]`r`nImageState=IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE`r`n")
    Assert-Equal (Get-OfflineImageState -Root $dir).Generalized $true 'a sysprepped image takes the usual route'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

# Deploy-Image sets the hook only for a not-sysprepped image, after the unattend and before the boot files.
$deploy = Get-DeployImageCode
$detect = $deploy.IndexOf('$sysprepOnPC = -not $imageState.Generalized')
$hook = $deploy.IndexOf('Set-SysprepAtDeploy -UnattendXml $content.UnattendXml')
$boot = $deploy.IndexOf('Write-DeployBootFiles -Hardware $hw')
Assert-Equal ($detect -gt 0 -and $hook -gt $detect -and $boot -gt $hook) $true 'deploy: detect, then hook, then boot files'
$bootFn = $deploy.Substring($deploy.IndexOf('function Write-DeployBootFiles'))
Assert-Equal ($bootFn.Contains("Invoke-Native -FilePath 'W:\Windows\System32\bcdboot.exe'")) $true 'deploy: the boot files step runs bcdboot'
# The scripts the PC runs are copied with it.
foreach ($f in 'Invoke-SysprepAtDeploy.ps1', 'SysprepAtDeploy.psm1', 'Prepare-Reference.ps1') {
    Assert-Equal ($deploy.Contains("(Join-Path `$PSScriptRoot '$f')")) $true "deploy copies $f to the PC"
}
# The hook removes everything of its own before sysprep, so nothing reaches the generalized Windows.
$script = [IO.File]::ReadAllText((Join-Path $repo 'src/Invoke-SysprepAtDeploy.ps1'))
$sysprepAt = $script.IndexOf('$proc = Start-Process -FilePath $sysprep')
foreach ($cleanup in '& schtasks.exe /Delete /TN $taskName /F', "-Name PreventDeviceEncryption") {
    $at = $script.LastIndexOf($cleanup, $sysprepAt)
    Assert-Equal ($at -gt 0 -and $at -lt $sysprepAt) $true "the run stage cleans up before sysprep: $cleanup"
}

# Nothing on screen while sysprep runs; the logon screen only speaks up when it failed.
Assert-Equal ($script.Contains('Get-SysprepBusyNotice') -or $script.Contains('Preparing this PC')) $false 'no notice on the logon screen while sysprep runs'
$hookAt = $script.IndexOf("if (`$Stage -eq 'Hook')")
Assert-Equal ($script.IndexOf('Set-Notice', $hookAt) -lt 0) $true 'the hook stage sets no logon notice'

# Seamless: the hook waits for the Run stage (no logon screen meanwhile) and keeps the startup command until the end.
Assert-Equal (Test-SysprepHookDone -State 'running') $false 'hook keeps waiting while the checks run'
Assert-Equal (Test-SysprepHookDone -State 'sysprep') $false 'hook keeps waiting while sysprep runs'
foreach ($st in 'done', 'failed', 'restart') { Assert-Equal (Test-SysprepHookDone -State $st) $true "hook stops waiting: $st" }

# Reserved storage in use stops sysprep (hr 0x800F0975): the Run stage turns it off first.
Assert-Equal (Test-ReservedStorageInUse -Values $null) $false 'reserved storage: no ReserveManager key'
Assert-Equal (Test-ReservedStorageInUse -Values ([pscustomobject]@{ ActiveScenario = 0; ShippedWithReserves = 0 })) $false 'reserved storage: off'
Assert-Equal (Test-ReservedStorageInUse -Values ([pscustomobject]@{ ActiveScenario = 1; ShippedWithReserves = 0 })) $true 'reserved storage: an active scenario'
Assert-Equal (Test-ReservedStorageInUse -Values ([pscustomobject]@{ ShippedWithReserves = 1 })) $true 'reserved storage: shipped with reserves'
$runText = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Invoke-SysprepAtDeploy.ps1')
Assert-Equal ($runText -match '(?s)Disable-ReservedStorage\s+\$unattend') $true 'reserved storage is turned off right before sysprep'
$hookPart = $script.Substring($hookAt)
Assert-Equal ($hookPart.Contains('Clear-StartupHook') -or $hookPart.Contains("-Name SetupType")) $false 'the hook does not turn the startup command off before sysprep'
Assert-Equal ($hookPart.Contains('while ($clock.Elapsed.TotalMinutes -lt (Get-SysprepWaitMinutes -State $state))')) $true 'the hook waits for the task'
# A slow sysprep is not called failed: the limit grows once sysprep itself runs.
Assert-Equal (Get-SysprepWaitMinutes -State 'running') 45 'the checks before sysprep get 45 minutes'
Assert-Equal (Get-SysprepWaitMinutes -State '') 45 'a task that has not started gets 45 minutes'
Assert-Equal (Get-SysprepWaitMinutes -State 'sysprep') 180 'sysprep itself gets 3 hours'
# First boot means sysprep finished: it clears our failure notice (and only ours) if the hook gave up too early.
$firstBoot = [IO.File]::ReadAllText((Join-Path $repo 'src/FirstBoot.ps1'))
Assert-Equal ($firstBoot.Contains("-eq '$((Get-SysprepFailureNotice -Reason 'x').Caption)'")) $true 'first boot clears the sysprep failure notice by its exact caption'
$failAt = $script.IndexOf('function Stop-WithFailure')
Assert-Equal ($script.IndexOf('Clear-StartupHook', $failAt) -lt $script.IndexOf('function Invoke-RunStage')) $true 'a failure turns the startup command off'
# The deploy screen says nothing about sysprep: only the log file does.
$setPart = $deploy.Substring($deploy.IndexOf('function Set-SysprepAtDeploy'), $deploy.IndexOf('function Invoke-Phase(') - $deploy.IndexOf('function Set-SysprepAtDeploy'))
Assert-Equal ($setPart.Contains('Write-DeployLog ''Sysprep') -or $setPart.Contains("Invoke-Native -FilePath 'reg.exe'")) $false 'setting up sysprep prints nothing on the deploy screen'
Assert-Equal ($deploy.Contains("Set-DeployStatus -Step 'Setting up sysprep")) $false 'no sysprep step in the deploy progress'

# A task that never starts (on battery: 2J14HL3 waited 35 minutes, 2026-11-22): allowed on battery, and the hook runs
# the Run stage itself after 3 minutes with no state.
Assert-Equal (Test-SysprepTaskNeverStarted -State '' -Minutes 3.1) $true 'no state after 3 minutes: the hook takes over'
Assert-Equal (Test-SysprepTaskNeverStarted -State '' -Minutes 1) $false 'no state yet after 1 minute: keep waiting'
Assert-Equal (Test-SysprepTaskNeverStarted -State 'running' -Minutes 30) $false 'a running task is waited for'
$hookText = [IO.File]::ReadAllText((Join-Path $repo 'src/Invoke-SysprepAtDeploy.ps1'))
Assert-Equal ($hookText.Contains('-AllowStartIfOnBatteries -DontStopIfGoingOnBatteries')) $true 'the sysprep task may start on battery'
Assert-Equal ($hookText.Contains('Test-SysprepTaskNeverStarted -State $state')) $true 'the hook checks that the task started'

# Sysprep stops on a Store app installed for a user but not provisioned (hr 0x80073cf2, the 5521 on 2026-11-23):
# the Run stage reads the package from the Panther logs, removes it for every user and runs sysprep again.
$pantherLines = @(
    '2026-11-23 10:40:00, Error                 SYSPRP Package Microsoft.Old_1.0.0.0_x64__8wekyb3d8bbwe was installed for a user, but not provisioned for all users. This package will not function properly in the sysprep image.',
    '2026-11-23 10:53:06, Info                  SYSPRP ========================================================',
    '2026-11-23 10:53:07, Error                 SYSPRP Package Microsoft.OneDrive.Photos_26.212.1029.6_neutral__8wekyb3d8bbwe was installed for a user, but not provisioned for all users. This package will not function properly in the sysprep image.',
    '2026-11-23 10:53:07, Error                 SYSPRP Failed to remove apps for the current user: 0x80073cf2.',
    '2026-11-23 10:53:07, Error                 SYSPRP Package Microsoft.OneDrive.Photos_26.212.1029.6_neutral__8wekyb3d8bbwe was installed for a user, but not provisioned for all users. This package will not function properly in the sysprep image.',
    '2026-11-23 10:53:07, Error      [0x0f00d8] SYSPRP WinMain:Hit failure while pre-validate sysprep generalize internal providers; hr = 0x80073cf2')
$since = [datetime]::ParseExact('2026-11-23 10:53:05', 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
Assert-Equal ((@(Get-SysprepBlockingPackages -Lines $pantherLines -Since $since)) -join ',') 'Microsoft.OneDrive.Photos_26.212.1029.6_neutral__8wekyb3d8bbwe' 'the package of this sysprep run, once, not an older run''s'
Assert-Equal (@(Get-SysprepBlockingPackages -Lines $pantherLines).Count) 2 'without a start time every named package counts'
Assert-Equal (@(Get-SysprepBlockingPackages -Lines @('2026-11-23 10:53:07, Error [0x0f0082] SYSPRP other failure')).Count) 0 'another sysprep failure names no package'
Assert-Equal (Get-AppxPackageNameFromFullName -FullName 'Microsoft.OneDrive.Photos_26.212.1029.6_neutral__8wekyb3d8bbwe') 'Microsoft.OneDrive.Photos' 'package name from the full name'
$loopText = [IO.File]::ReadAllText((Join-Path $repo 'src/Invoke-SysprepAtDeploy.ps1'))
Assert-Equal ($loopText -match '(?s)for \(\$round = 1;.*Start-Process -FilePath \$sysprep.*Get-SysprepBlockingPackages.*Remove-AppxForEveryUser -FullName \$pkg') $true 'sysprep runs again after removing the package it stopped on'
Assert-Equal ($loopText.Contains('if ($removed.ContainsKey($pkg))')) $true 'a package that comes back after removal stops the retries'
Assert-Equal ($loopText -match '(?s)function Remove-AppxForEveryUser.*-AllUsers.*-User \$sid') $true 'the package is removed for all users, then for each user still holding it'
Assert-Equal ($loopText -match '(?s)function Remove-AppxForEveryUser.*Remove-AppxProvisionedPackage') $false 'the provisioned copy is never removed'

Assert-Equal ($prep.Contains('Get-AppxPackage -AllUsers -PackageTypeFilter Main, Framework, Optional')) $true 'the checks also see optional packages (Microsoft.OneDrive.Photos)'

Complete-Tests 'All sysprep at deploy tests passed.'
