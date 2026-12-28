<#
.SYNOPSIS
    Deploys a Windows image to this PC from WinPE, driven by an answer file, and injects the matching OEM drivers.
.DESCRIPTION
    Launched by startnet.cmd. Finds content on a USB volume labelled DEPLOY, or on the network share in
    deploy-settings.json (ISO or network boot). Reads an answer file
    from <content root>\Templates: image, applications, disk, regional settings, naming,
    domain join, tasks and BitLocker.
    A reimage started from the console's Computers tab left a job for this PC's BIOS serial in Reimage\ on the
    share (RemoteReimage.psm1): its answer file and OU (and its computer name when the job keeps it) are used without asking, after a countdown.
    With several templates the operator only picks one, and the deploy starts with everything from it. Unless
    -NoPrompt, an Unattended answer file or such a job starts it, a graphical wizard (DeployWizard.psm1) lets the
    operator pick the answer file, name, OU, disk and applications. A WinPE-only stick deploys like any stick; a
    network boot with no request from the console waits in the wizard.
    Wipes the target disk and partitions it GPT for UEFI. WinPE must be booted in UEFI mode.
.EXAMPLE
    X:\Deploy\Deploy-Image.ps1 -AnswerFile W11-Office-FR -NoPrompt
#>
[CmdletBinding()]
param(
    [string]$SettingsPath = 'X:\Deploy\config\deploy-settings.json',
    [string]$AnswerFile,        # name in Templates\ without .xml; otherwise a reimage job's, the only one, or the wizard asks
    [string]$ComputerName,      # overrides the answer file's naming (the wizard still lets the operator change it)
    [switch]$NoPrompt           # no wizard, countdown or confirmation, whatever the answer file's mode
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DeployStatus.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'PostDeployChecks.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'LibraryPack.psm1') -Force   # Test-PackRequirement
Import-Module (Join-Path $PSScriptRoot 'AppPack.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'TaskPack.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DeployWizard.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SecretVault.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SysprepAtDeploy.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'RemoteReimage.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImagingAgent.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FirstBootState.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ToolVersion.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'WindowsUpdateDrivers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Requirements.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'MicrosoftImage.psm1') -Force

# The deploy's parts. Dot-sourced, not modules: they share this script's scope (its $script: state and the end-to-end
# test's stand-ins), and each can be dot-sourced on its own by a test.
#   Secrets: the passwords. Plan: every check before the disk is wiped. Status: the screen, the dashboard and the
#   end of a run. Apply: what writes to the disks. Stage: what goes onto the new Windows for its first start.
. (Join-Path $PSScriptRoot 'Deploy-Image.Secrets.ps1')
. (Join-Path $PSScriptRoot 'Deploy-Image.Plan.ps1')
. (Join-Path $PSScriptRoot 'Deploy-Image.Status.ps1')
. (Join-Path $PSScriptRoot 'Deploy-Image.Apply.ps1')
. (Join-Path $PSScriptRoot 'Deploy-Image.Stage.ps1')

# The deploy windows fill the screen and show the log, so the console window behind them is hidden in WinPE.
# Whatever stops this script before its own end (the trap) or makes it fail with no progress window brings the
# console back, so startnet.cmd's command prompt and the error can be seen.
[void](Set-DeployConsoleWindow)
trap { [void](Set-DeployConsoleWindow -Show); break }

# Deploy steps start here (tests/DeployEndToEnd.Tests.ps1 puts its stand-ins above this line).

# Thrown when the wizard was cancelled or erased the PC: the deploy steps are skipped, the end of the script still runs.
if (-not ('ImagingTool.DeployEnded' -as [type])) { Add-Type -TypeDefinition 'namespace ImagingTool { public class DeployEnded : System.Exception { } }' }
$root = $null; $hw = $null; $answer = $null; $plan = $null; $statusTarget = $null; $settings = $null; $statusId = $null
$progressWindow = $false; $onStick = $false; $job = $null
$status = 'FAILED'; $failure = $null
try {
    # A wide console whose lines wrap instead of running off the right edge.
    Set-DeployConsole
    # Which version of the tool built this media: the first thing to check when a fix "did not work" (old stick).
    $toolVersion = Get-ToolVersion -SourceRoot $PSScriptRoot
    $deployStarted = Get-Date
    $script:DriversInjected = $null
    Write-DeployLog "Imaging tool version $($toolVersion.Text)"
    $hw = Get-HardwareIdentity
    Write-DeployLog ("Hardware: {0} | {1} | type {2} | SKU {3} | serial {4} | UEFI {5}" -f
        $hw.Maker, $hw.Model, $hw.MachineType, $hw.Sku, $hw.Serial, $hw.IsUefi)

    # Every Set-DeployStatus from here on also updates the progress window on this PC's screen.
    $progressPath = 'X:\Windows\Temp\DeployProgress.json'
    Start-LocalProgress -Path $progressPath -Identity $hw
    $progressWindow = Start-ProgressWindow -ProgressPath $progressPath

    Set-DeployStatus -LocalOnly -Step 'Looking for the deployment content (USB DEPLOY volume or network share)' -Percent 1
    $root = Find-ContentRoot -SettingsPath $SettingsPath -Decrypt $script:DecryptShare
    # Which WinPE drivers this boot image was built with, so "no internal disk" can be explained from the log.
    Write-WinPEDriverReport -Path (Join-Path $PSScriptRoot 'config\winpe-drivers.json')
    Set-DeployStatus -LocalOnly -Step 'Reading the templates' -Percent 3

    # Settings on the content root (edited in the console) win over the copy baked into the media.
    $rootSettings = Join-Path $root 'config\deploy-settings.json'
    $settings = Get-Content -Raw $(if (Test-Path -LiteralPath $rootSettings) { $rootSettings } else { $SettingsPath }) | ConvertFrom-Json

    # Report to the dashboard from here on, so even the checks below show up as failures in the console.
    # -SettingsPath: the share account's password is read from it (without it a stick deploy never reached the share).
    $statusTarget = Connect-StatusFolder -Root $root -Settings $settings -SettingsPath $SettingsPath
    if ($statusTarget) {
        $net = Get-PrimaryNetworkAddress
        $statusId = Start-DeployStatus -Started $deployStarted -Folder $statusTarget.Local -Identity $hw -MacAddress $net.MacAddress -IpAddress $net.IpAddress
        Write-DeployLog "Reporting status to $($statusTarget.Local) as $statusId"
    }
    # Every Windows tool this deploy runs is in this WinPE (a boot image built wrong would otherwise stop halfway).
    Assert-WinPETools
    # Only UEFI deploys (GPT disk). A PC whose USB stick or network boot started WinPE through CSM/legacy BIOS stops here,
    # before anything is erased.
    if (-not $hw.IsUefi) {
        Write-DeployLog 'Legacy BIOS deploys are not supported. Restart, and in the boot menu pick the UEFI entry for the USB stick or network (or turn off CSM/legacy boot in the firmware settings).' -Level ERROR
        throw 'WinPE started in legacy BIOS mode. Boot it in UEFI mode.'
    }

    # A reimage from the console's Computers tab: a job for this PC's serial on the share. Taking it moves it to
    # Reimage\Started, so WinPE starting again on this PC does not reimage it a second time.
    $networkBoot = $null -eq (Get-ContentDiskNumber $root)
    $wizardNotice = $null
    # Nobody may be at a PC the console network-booted, so with no request for it, it waits in the wizard. A WinPE-only
    # stick was put in by someone at the PC: it deploys like any other stick (countdown, no questions).
    $mustConfirm = $false
    if ($networkBoot) {
        try {
            $uuid = "$((Get-CimInstance Win32_ComputerSystemProduct).UUID)".Trim()
            $job = Receive-ReimageJob -ContentRoot $root -Serial "$($hw.Serial)" -Uuid $uuid -OnNote { param($m) throw $m }
        } catch { throw "Cannot accept a remote reimage request. Nothing was erased. $($_.Exception.Message)" }
        # A cancelled request and a regular network boot with no request look identical.
        # Require the wizard unless an operator explicitly invoked the command with -NoPrompt.
        if (-not $job -and -not $NoPrompt -and -not (Get-NetworkStickRoot)) {
            $mustConfirm = $true
            $wizardNotice = 'No matching remote request. Confirm this network deployment at the PC.'
        }
    }
    if ($job) {
        Write-DeployLog ("Reimage requested by {0} at {1}: template {2}, name '{3}', OU '{4}'" -f $job.requestedBy, $job.requestedAt, $job.answerFile, $job.computerName, $job.ou)
        $AnswerFile = $job.answerFile   # the answer file names the PC
    }
    $givenName = $ComputerName
    # Someone is at this PC to type a password that is not on the media, unless -NoPrompt or a reimage job started it.
    $script:CanAskSecrets = -not $NoPrompt -and -not $job

    # A reimage puts the PC back into the OU it was in, whatever the answer file says.
    $jobOU = if ($job) { "$($job.ou)" } else { '' }

    $names = @(Get-AnswerFileNames -ContentRoot $root -Required)
    $readAnswer  = { param($Name) Read-DeployAnswer -Root $root -Name $Name -JobOU $jobOU }
    $missingSecrets = { param($Answer) Get-MissingDeploySecrets -Answer $Answer }
    $saveSecrets = { param($Values, $Secrets) Save-TypedSecrets -Values $Values -Secrets $Secrets }
    $preparePlan = { param($Answer, [switch]$ChoosingDisk) Get-DeployPlan -Root $root -Answer $Answer -Hardware $hw -ChoosingDisk:$ChoosingDisk }
    $targetDisks = { @(Get-TargetDisks -Exclude @(Get-ContentDiskNumber $root)) }
    # The template picked on the first page and nothing else asked: the name, disk and applications come from it.
    $pickedTemplate = $false
    if (-not $AnswerFile) {
        if ($names.Count -eq 1) { $AnswerFile = $names[0] }
        elseif ($NoPrompt) { throw "There are $($names.Count) templates ($($names -join ', ')): pass -AnswerFile to choose one." }
        elseif (-not $mustConfirm) {
            Set-DeployStatus -Step 'Waiting for the operator to pick a template' -Percent 5
            $choice = Show-DeployWizard -Hardware $hw -AnswerFiles $names -ReadAnswer $readAnswer -PreparePlan $preparePlan -Disks @(& $targetDisks) -TemplateOnly
            if (-not $choice) { Write-DeployLog 'Cancelled by operator' -Level WARN; $status = 'CANCELLED' }
            elseif ($choice.PSObject.Properties['Erase'] -and $choice.Erase) {
                Invoke-PcErase -Disks @($choice.Disks) -Hardware $hw -Root $root -ToolVersionText $toolVersion.Text
                $status = 'ERASED'
            } else {
                $AnswerFile = $choice.TemplateName; $pickedTemplate = $true
                Write-DeployLog "Template $AnswerFile picked by the operator"
            }
            if ($status -in 'CANCELLED', 'ERASED') { throw [ImagingTool.DeployEnded]::new() }
        }
    }

    # Templates start without the wizard. A key pressed during
    # the countdown opens the wizard instead, so the operator can change anything.
    $deployPlan = $null; $confirmed = $false; $waitStep = 'Waiting for the operator'
    if ($AnswerFile) {
        $answer = & $readAnswer $AnswerFile
        # Passwords are typed only on the wizard's Passwords page: a template that needs one opens the wizard instead
        # of counting down.
        $needsPasswords = -not $NoPrompt -and -not $job -and @(& $missingSecrets $answer).Count
        if ($needsPasswords) {
            Write-DeployLog 'The template needs passwords that are not on this media: opening the wizard instead of the countdown' -Level WARN
            if (-not $wizardNotice) { $wizardNotice = 'Some passwords are not on this USB stick: type them on the Passwords page.' }
        }
        if ($NoPrompt) { $confirmed = $true }
        # An Unattended template starts by itself (a 10 second countdown, none after the operator picked it); an
        # Interactive one, or one whose naming is "Ask the technician", opens the wizard (Patrick, 2026-12-18).
        elseif (($answer.Mode -ne 'Interactive' -and -not $mustConfirm -and -not $needsPasswords -and $answer.NamingMode -ne 'Prompt') -or $job) {
            $deployPlan = & $preparePlan $answer
            if ($deployPlan.ConfirmationReason) {
                $wizardNotice = $deployPlan.ConfirmationReason
                $waitStep = "Waiting for the operator. $wizardNotice"
                $deployPlan = $null
            } elseif (@($deployPlan.SameLookingDisks).Count) {
                # Disks that can't be told apart: no countdown, the operator picks the disk in the wizard.
                # A reimage job too: it waits in the wizard, and the Dashboard and Computers tab say
                # someone has to pick the disk at this PC, instead of the job failing.
                Write-DeployLog 'Disks that look the same: opening the wizard instead of the countdown, so the operator picks the disk' -Level WARN
                if (-not $wizardNotice) { $wizardNotice = Format-SameLookingDisks -Disks @($deployPlan.SameLookingDisks) }
                if ($job) { $waitStep = Get-SameLookingDisksWaitStep -Disks @($deployPlan.SameLookingDisks) }
                $deployPlan = $null
            }
        }
        if ($deployPlan -and -not $confirmed) {
            $name = if ($ComputerName) { $ComputerName } else { $deployPlan.DefaultName }
            Write-Host ''
            Get-DeploySummary -Answer $answer -Plan $deployPlan -ComputerName $name -Disk $deployPlan.TargetDisk -Applications $answer.Applications |
                ForEach-Object { Write-Host $_ }
            Set-DeployStatus -Step 'Counting down' -Percent 5
            # Nobody may be at a PC reimaged from the console: count down, so someone who is can still stop it.
            # Unattended: 10 seconds; a reimage from the console 15, for someone who happens to be at the PC.
            # No countdown after the operator picked the template: they are at the PC and just said which one.
            $confirmed = if ($pickedTemplate) { $true } else { Wait-Countdown $(if ($job) { 15 } else { 10 }) }
            if ($confirmed) { $ComputerName = $name } else { Write-DeployLog 'Countdown cancelled by operator' -Level WARN }
        }
    }

    if (-not $confirmed) {
        Set-DeployStatus -Step $waitStep -Percent 5
        $choice = Show-DeployWizard -Hardware $hw -AnswerFiles $names -Default $AnswerFile -ComputerName $ComputerName `
            -ReadAnswer $readAnswer -PreparePlan $preparePlan -MissingSecrets $missingSecrets -SaveSecrets $saveSecrets -Disks @(& $targetDisks) -Notice $wizardNotice -TemplatePicked:$pickedTemplate
        # Not "return" here: that would also skip the end of this script (the window's result, the console coming back,
        # the exit code startnet.cmd reads).
        if (-not $choice) { Write-DeployLog 'Cancelled by operator' -Level WARN; $status = 'CANCELLED' }
        elseif ($choice.PSObject.Properties['Erase'] -and $choice.Erase) {
            Invoke-PcErase -Disks @($choice.Disks) -Hardware $hw -Root $root -ToolVersionText $toolVersion.Text
            $status = 'ERASED'
        } else {
            $answer = $choice.Answer; $deployPlan = $choice.Plan; $ComputerName = $choice.ComputerName
            $confirmed = $true
        }
    }
    if ($status -in 'CANCELLED', 'ERASED') { throw [ImagingTool.DeployEnded]::new() }

    if (-not $deployPlan) { $deployPlan = & $preparePlan $answer }
    if (-not $ComputerName) { $ComputerName = $deployPlan.DefaultName }
    $nameSource = if ($givenName -and $ComputerName -eq $givenName) { 'parameter' }
                  elseif ($ComputerName -eq $deployPlan.DefaultName) { $deployPlan.NameSource } else { 'typed by the operator' }
    Write-DeployLog "Template: $($answer.Name) ($($answer.Mode)), name $ComputerName ($nameSource), disk $($answer.DiskNumber)"
    Set-DeployStatus -Step 'Checking the template' -Percent 6 -Fields @{ answerFile = $answer.Name; image = (Get-DeployImageName $answer); computerName = $ComputerName; toolVersion = $toolVersion.Text }

    $content = Get-DeployContent -Root $root -Answer $answer -DeployPlan $deployPlan -Hardware $hw -ComputerName $ComputerName
    $deployPlan.StagingBytes = Get-DeployStagingBytes -Content $content -AppRoot $deployPlan.AppRoot
    $summary = @(Get-DeploySummary -Answer $answer -Plan $deployPlan -ComputerName $ComputerName -Disk $deployPlan.TargetDisk -Applications @($content.Apps | ForEach-Object name))
    foreach ($line in $summary) { Write-DeployLog $line -Level $(if ($line -like 'Warning:*') { 'WARN' } else { 'INFO' }) }

    # Nothing was written to a disk until here.
    Install-DeployImage -Answer $answer -DeployPlan $deployPlan -Root $root
    Add-DeployDrivers -DriverPack $deployPlan.DriverPack -DriverMatch $deployPlan.DriverMatch -DriverPackName $content.DriverPackName -Hardware $hw
    Add-DeployLanguagePacks -Answer $answer -Root $root

    # An image captured from a VM that was only shut down (the capture wizard's "sysprep on each PC" choice) is
    # generalized by this PC at its first start; everything below is the same as for a sysprepped image.
    $imageState = Get-OfflineImageState -Root 'W:\'
    $sysprepOnPC = -not $imageState.Generalized
    # Only the log says so: whoever deploys sees the usual steps.
    if ($sysprepOnPC) { Add-Content -Path 'X:\Windows\Temp\Deploy.log' -Value ('{0:yyyy-MM-dd HH:mm:ss} [INFO] The image was not sysprepped ({1}), so this PC runs sysprep at its first start.' -f (Get-Date), $imageState.ImageState) -ErrorAction SilentlyContinue }

    Write-DeployUnattend -Answer $answer -ComputerName $ComputerName -UnattendXml $content.UnattendXml
    $plan = Copy-FirstBootContent -Root $root -Answer $answer -ComputerName $ComputerName -DeployPlan $deployPlan -Content $content -Hardware $hw `
        -Settings $settings -StatusTarget $statusTarget -StatusId $statusId -ToolVersionText $toolVersion.Text -Started $deployStarted
    if ($sysprepOnPC) {
        Set-SysprepAtDeploy -UnattendXml $content.UnattendXml
    }

    # 6. POSTIMAGE tasks, then boot files.
    Set-DeployStatus -Step 'Running post-image tasks' -Percent 86
    Invoke-Phase -Phase 'POSTIMAGE' -Tasks $content.Tasks -Root $root
    Set-DeployRecovery -DiskNumber $answer.DiskNumber
    Write-DeployBootFiles

    Write-DeployLog 'Deployment finished'
    $status = 'OK'
}
catch [ImagingTool.DeployEnded] {
    # Cancelled or erased in the wizard: $status says which; nothing more to do before the end below.
}
catch {
    $failure = $_.Exception.Message
    Write-DeployLog $failure -Level ERROR
}
finally {
    $onStick = Complete-DeployRun -Status $status -Failure $failure -Root $root -Hardware $hw -Answer $answer -Plan $plan -Job $job
}

# Let the window show the result before the screen goes dark. From a USB stick, give the operator time to pull it
# out first (WinPE runs from memory, so that is safe now): the next start then cannot come back to WinPE.
if ($status -eq 'OK' -and ($answer.Shutdown -or $answer.Reboot)) {
    if ($onStick) { Wait-MediaRemoval -Root $root -Seconds 60 }
    elseif ($progressWindow) { Start-Sleep -Seconds 5 }
}
if ($status -eq 'OK' -and $answer.Shutdown) { & wpeutil.exe shutdown }
elseif ($status -eq 'OK' -and $answer.Reboot) { & wpeutil.exe reboot }
# The progress window shows the result with What happened, Command prompt, Restart and Shut down. Once it is closed (or
# when there is none), the console comes back: startnet.cmd leaves a command prompt there, and an empty screen
# would look like the PC hung.
if ($progressWindow -is [Diagnostics.Process]) { try { $progressWindow.WaitForExit() } catch { } }
[void](Set-DeployConsoleWindow -Show)
# startnet.cmd: 2 = cancelled (a command prompt, no failure text), 1 = failed.
if ($status -eq 'CANCELLED') { exit 2 }
if ($status -notin 'OK', 'ERASED') { exit 1 }