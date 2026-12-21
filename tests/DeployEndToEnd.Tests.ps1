# End-to-end test of a whole deployment: Deploy-Image.ps1 from start to finish, then FirstBoot.ps1, as on a PC.
#
# Everything runs for real (answer file, driver matching, unattend, first boot plan, staging, status,
# logs, applications, post-deploy checks, the result) except what needs WinPE and a disk to erase: the hardware,
# diskpart, DISM, bcdboot and BootNext are replaced by stand-ins that record what they were asked to do.
# Stop the first run during image application, then run a fresh deployment through first boot.
# X:, W: and S: are folders under TEMP (subst), so the scripts' fixed WinPE paths work.
#
# It reserves drive letters while it runs, so it runs only on the CI runner or with IMAGING_E2E=1.
# Run: powershell -File tests/DeployEndToEnd.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$onWindows = [Environment]::OSVersion.Platform -eq 'Win32NT'
if (-not $onWindows -or -not ($env:GITHUB_ACTIONS -eq 'true' -or $env:IMAGING_E2E -eq '1')) {
    Write-Host 'SKIP end-to-end deploy test: it runs on the CI runner, or with IMAGING_E2E=1 (it uses X:, W:, S:).' -ForegroundColor Yellow
    Complete-Tests 'Skipped.'
}
$letters = 'X', 'W', 'S'
$taken = @($letters | Where-Object { [IO.Directory]::Exists("${_}:\") })
if ($taken) {
    Write-Host "SKIP end-to-end deploy test: drive letter(s) $($taken -join ', ') in use." -ForegroundColor Yellow
    Complete-Tests 'Skipped.'
}

$shell = (Get-Process -Id $PID).Path
$base = Join-Path ([IO.Path]::GetTempPath()) ('E2E-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$root = Join-Path $base 'Content'          # the stick's DEPLOY partition / the share
$pe = Join-Path $base 'X'                  # WinPE's X:
$win = Join-Path $base 'W'                 # the new Windows partition
$sys = Join-Path $base 'S'                 # the EFI partition
$calls = Join-Path $base 'native-calls.txt'
$appMarker = Join-Path $win 'Windows\Temp\e2e-app-installed.txt'
$resultFile = Join-Path $win 'Windows\Temp\DeployResult.txt'
$serial = 'E2E' + (Get-Random -Minimum 10000 -Maximum 99999)
$statusFolder = Join-Path $root 'Status'
$mapped = @()

try {
    foreach ($d in $root, "$pe\Windows\Temp", $win, $sys) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    foreach ($l in $letters) {
        & subst.exe "${l}:" (Join-Path $base $l) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "subst ${l}: failed" }
        $mapped += $l
    }
    # The tool as the media build puts it in WinPE: X:\Deploy with its config.
    Copy-Item (Join-Path $repo 'src') 'X:\Deploy' -Recurse
    New-Item -ItemType Directory -Path 'X:\Deploy\config' -Force | Out-Null
    '{ "commit": "e2e1234", "date": "2026-11-20T10:00:00Z", "built": "2026-11-20 10:05", "target": "Usb" }' | Set-Content 'X:\Deploy\config\tool-version.json'

    # The content: settings, answer file, image, driver pack, application.
    foreach ($d in 'config', 'Templates', 'Images', 'Drivers\Dell\Latitude 5521', 'Applications\E2E-App', 'Logs') { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
    $settings = Get-Content -Raw (Join-Path $repo 'config\deploy-settings.json') | ConvertFrom-Json
    $settings.share.path = ''; $settings.share.user = ''
    $settings | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $root 'config\deploy-settings.json')
    Copy-Item (Join-Path $root 'config\deploy-settings.json') 'X:\Deploy\config\deploy-settings.json'
    $xml = Get-Content -Raw (Join-Path $repo 'config\templates\Default.xml')
    $xml = $xml -replace '<file>Images\\Win11-Enterprise\.wim</file>', '<file>Images\E2E.wim</file>' `
                -replace '<!-- <application order="1">Dell-Command-Update</application> -->', '<application order="1">E2E-App</application>' `
                -replace '<reboot>true</reboot>', '<reboot>false</reboot>'
    Set-Content -Path (Join-Path $root 'Templates\E2E.xml') -Value $xml -Encoding utf8
    Set-Content -Path (Join-Path $root 'Images\E2E.wim') -Value 'not a real image: DISM is a stand-in here'
    '{ "entries": [ { "maker": "Dell", "model": "Latitude 5521", "path": "Dell\\Latitude 5521" } ], "fallbacks": {} }' |
        Set-Content (Join-Path $root 'config\driver-catalog.json')
    Set-Content -Path (Join-Path $root 'Drivers\Dell\Latitude 5521\e2e.inf') -Value '[Version]'
    @{ command = "echo installed> `"$appMarker`"" } | ConvertTo-Json | Set-Content (Join-Path $root 'Applications\E2E-App\app.json')

    # Stand-ins for the hardware and the native tools, dot-sourced into Deploy-Image.ps1 after its own functions.
    $hooks = Join-Path $base 'hooks.ps1'
    @'
function Set-DeployConsole { }
function Assert-WinPETools { }   # wpeutil.exe and drvload.exe are WinPE's own; the runner is full Windows
function Start-ProgressWindow { $false }
function Find-ContentRoot { $env:E2E_ROOT }
function Get-Volume { param($DriveLetter) [pscustomobject]@{ FileSystem=$(if ($DriveLetter -eq 'S') {'FAT32'} else {'NTFS'}) } }
function Update-HostStorageCache { }   # the runner's real disks must not be read
function Get-DriveVolumePath { }
function Get-Partition { param($DriveLetter) [pscustomobject]@{ DiskNumber=0; PartitionNumber=$(if ($DriveLetter -eq 'S') {1} else {3})
        GptType=$(if ($DriveLetter -eq 'S') {'{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'} else {'{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'}) } }
function Get-ContentDiskNumber { }   # a network share: no disk (no output, as the real one)
function Connect-StatusFolder {
    param([string]$Root, $Settings, [string]$SettingsPath)
    # The share password is read from the settings file: a call without it never reached the share (2026-12-10 split).
    if (-not $SettingsPath) { throw 'Connect-StatusFolder was called without -SettingsPath' }
    $folder = Join-Path $env:E2E_ROOT 'Status'
    [pscustomobject]@{ Local = $folder; Unc = $folder }
}
function Get-AgentStatusFolder { }   # no real share or agent registration in this fixture
function Get-HardwareIdentity { [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; MachineType = $null; Sku = '0A20'; Serial = $env:E2E_SERIAL; IsUefi = $true } }
function Get-ImageAppliedSize { 20GB }   # the test image is a placeholder, as DISM is mocked
function Test-ImageFile { [pscustomobject]@{ Ok = $true; Problem = ''; Checked = 'placeholder' } }   # ImageFileCheck.Tests.ps1 tests it
function Get-Disk { param([int]$Number = -1)
    $d = [pscustomobject]@{ Number = 0; UniqueId = 'E2E-id'; FriendlyName = 'E2E NVMe SSD'; Size = 256GB; BusType = 'NVMe'; PartitionStyle = 'GPT'; Model = 'E2E NVMe SSD' }
    if ($Number -ge 0 -and $Number -ne 0) { return }
    $d }
function Add-E2ECall([string]$Text) { Add-Content -Path $env:E2E_CALLS -Value $Text }
function Invoke-Native { param([string]$FilePath, [string[]]$ArgumentList, [switch]$NoThrow) Add-E2ECall ("$([IO.Path]::GetFileName($FilePath)) $($ArgumentList -join ' ')"); 0 }
function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
    Add-E2ECall ("$([IO.Path]::GetFileName($FilePath)) $($ArgumentList -join ' ')")
    if ($ArgumentList -contains '/Apply-Image' -and ($ArgumentList -match '^/ApplyDir:W:\\$')) {
        & $OnProgress 50
        if ($env:E2E_INTERRUPT_WINPE -eq '1') { [Environment]::Exit(86) }
        # A generalized Windows: what the reference PC's sysprep leaves.
        foreach ($d in 'W:\Windows\System32', 'W:\Windows\Temp', 'W:\Windows\Setup\State') { [void][IO.Directory]::CreateDirectory($d) }
        [void][IO.Directory]::CreateDirectory('W:\Windows\System32\config')
        foreach ($part in 'config\SYSTEM','config\SOFTWARE','ntoskrnl.exe','winload.efi') {
            [IO.File]::WriteAllText("W:\Windows\System32\$part", 'placeholder')
        }
        [IO.File]::WriteAllText('W:\Windows\Setup\State\State.ini', "[State]`r`nImageState=IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE`r`n")
        & $OnProgress 100
    } elseif ($ArgumentList -contains '/Add-Driver') {
        & $OnProgress 100 ([pscustomobject]@{ Done = 1; Total = 1; Percent = 100 })
    } elseif ($OnProgress) { & $OnProgress 100 }
    0 }
function Set-WindowsBootNext { param([string]$SystemDrive) Add-E2ECall "bootnext $SystemDrive"; [pscustomobject]@{ Ok = $true; Message = 'BootNext set (test stand-in)' } }
'@ | Set-Content -Path $hooks -Encoding ascii
    $deployScript = 'X:\Deploy\Deploy-Image.ps1'
    $text = [IO.File]::ReadAllText($deployScript)
    $marker = [regex]::Match($text, '(?m)^# Deploy steps start here')
    Assert-Equal $marker.Success $true 'Deploy-Image.ps1 still marks where the deploy steps start (where the stand-ins go in)'
    [IO.File]::WriteAllText($deployScript, $text.Insert($marker.Index, ". '$hooks'`r`n"))

    $env:E2E_ROOT = $root; $env:E2E_SERIAL = $serial; $env:E2E_CALLS = $calls
    $deployArgs = @('-SettingsPath', 'X:\Deploy\config\deploy-settings.json', '-ComputerName', 'E2E-PC01', '-NoPrompt')
    # A check that fails before the erase (here: the template's image is missing) stops the deploy with nothing erased:
    # the disk tools are never called.
    $wim = Join-Path $root 'Images\E2E.wim'
    Rename-Item -LiteralPath $wim -NewName 'E2E.wim.away'
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $deployScript @deployArgs 2>&1
    $exit = $LASTEXITCODE
    Rename-Item -LiteralPath "$wim.away" -NewName 'E2E.wim'
    $failedCalls = if (Test-Path $calls) { @(Get-Content $calls) } else { @() }
    if ($exit -ne 1) { Write-Host ($out | Out-String) }
    Assert-Equal $exit 1 'a missing image: the deploy fails (exit 1)'
    Assert-Equal ($failedCalls -join ' | ') '' 'a missing image: no diskpart, DISM or bcdboot, nothing is erased'
    $failLog = if (Test-Path 'X:\Windows\Temp\Deploy.log') { Get-Content -Raw 'X:\Windows\Temp\Deploy.log' } else { '' }
    Assert-Equal ($failLog -match 'Image not found') $true 'a missing image: Deploy.log says why'
    # Start the next runs from a clean share.
    Get-ChildItem -LiteralPath $statusFolder -File -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force
    Get-ChildItem -LiteralPath (Join-Path $root 'Logs') -File -ErrorAction SilentlyContinue | Remove-Item -Force
    Remove-Item -LiteralPath 'X:\Windows\Temp\Deploy.log' -Force -ErrorAction SilentlyContinue
    if (Test-Path $calls) { Clear-Content -LiteralPath $calls }

    $env:E2E_INTERRUPT_WINPE = '1'
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $deployScript @deployArgs 2>&1
    $exit = $LASTEXITCODE
    Remove-Item Env:E2E_INTERRUPT_WINPE
    if ($exit -ne 86) { Write-Host ($out | Out-String); throw "Expected WinPE image apply to be interrupted (exit 86), got $exit." }
    Import-Module (Join-Path $repo 'src\DeployStatus.psm1') -Force
    $row = @(Get-DeploymentStatus -Folder $statusFolder)[0]
    Assert-Equal "$($row.State)|$($row.Percent)|$($row.Step)" 'Running|40|Applying the image: 50 %' 'the dashboard retains the last image-apply checkpoint after a hard stop'
    Assert-Equal (@(Get-DeploymentStatus -Folder $statusFolder -Now $row.Updated.AddMinutes(46))[0].State) 'Stalled' 'an interrupted WinPE deployment ages into Stalled'
    Assert-Equal (Test-Path 'W:\Temp\firstboot.json') $false 'the interrupted image never stages first boot'
    $interruptedSteps = @((Get-Content $calls) | ForEach-Object { ($_ -split ' ')[0] })
    Assert-Equal ($interruptedSteps -join ',') 'diskpart.exe,dism.exe' 'the interrupted image never reaches driver injection or writes boot files'
    Clear-Content -LiteralPath $calls

    # A new WinPE run starts a fresh deployment after an interrupted apply.
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $deployScript @deployArgs 2>&1
    $exit = $LASTEXITCODE
    $deployLog = if (Test-Path 'X:\Windows\Temp\Deploy.log') { Get-Content -Raw 'X:\Windows\Temp\Deploy.log' } else { '' }
    if ($exit -ne 0) { Write-Host ($out | Out-String); Write-Host $deployLog }
    Assert-Equal $exit 0 'Deploy-Image.ps1 finishes with exit code 0'
    Assert-Equal ($deployLog -match 'Imaging tool version e2e1234') $true 'Deploy.log starts with the tool version'
    Assert-Equal ($deployLog -match 'Deployment finished') $true 'Deploy.log ends with Deployment finished'

    $native = if (Test-Path $calls) { @(Get-Content $calls) } else { @() }
    Assert-Equal (@($native | Where-Object { $_ -like 'diskpart.exe /s *' }).Count) 1 'the disk is partitioned once'
    Assert-Equal (@($native | Where-Object { $_ -like "dism.exe /Apply-Image /ImageFile:$root\Images\E2E.wim /Index:1 /ApplyDir:W:\*" }).Count) 1 'the answer file''s image is applied to W:'
    Assert-Equal (@($native | Where-Object { $_ -like 'dism.exe *Add-Driver*Latitude 5521*' }).Count) 1 'the Latitude 5521 driver pack is injected'
    Assert-Equal (@($native | Where-Object { $_ -like 'bcdboot.exe W:\Windows /s S: /f UEFI' }).Count) 1 'boot files written for UEFI'
    $order = @($native | ForEach-Object { ($_ -split ' ')[0] + $(if ($_ -match '/(Apply-Image|Add-Driver)') { " $($Matches[1])" }) })
    Assert-Equal ($order -join ', ') 'diskpart.exe, dism.exe Apply-Image, dism.exe Add-Driver, bcdboot.exe, bootnext' 'partition, apply, drivers, boot files, BootNext, in that order'

    $unattend = Get-Content -Raw 'W:\Windows\Panther\unattend.xml'
    Assert-Equal ($unattend -match '<ComputerName>E2E-PC01</ComputerName>') $true 'unattend.xml names the PC as given'
    Assert-Equal ($unattend -match '<JoinWorkgroup>WORKGROUP</JoinWorkgroup>') $true 'unattend.xml joins the workgroup'
    $fb = Get-Content -Raw 'W:\Temp\firstboot.json' | ConvertFrom-Json
    Assert-Equal (@($fb.applications | ForEach-Object name) -join ',') 'E2E-App' 'first boot installs the answer file''s application'
    Assert-Equal $fb.deploy.driversAdded 1 'first boot plan knows how many drivers were added'
    Assert-Equal $fb.deploy.computerName 'E2E-PC01' 'first boot plan has the computer name'
    foreach ($f in 'FirstBoot.ps1', 'DeployStatus.psm1', 'PostDeployChecks.psm1', 'AppPack.psm1', 'LibraryPack.psm1', 'ScriptLog.psm1', 'FirstBootState.psm1', 'JsonFile.psm1', '.firstboot-state', 'Apps\E2E-App\app.json') {
        Assert-Equal (Test-Path (Join-Path 'W:\Temp' $f)) $true "staged: C:\Temp\$f"
    }
    $setupComplete = @(Get-Content -LiteralPath 'W:\Windows\Setup\Scripts\SetupComplete.cmd')
    Assert-Equal ($setupComplete -join '|') '@echo off|powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\FirstBoot.ps1' 'SetupComplete.cmd runs first boot before the logon screen'
    Assert-Equal (Test-Path 'W:\ProgramData\ImagingTool\Clear-UnattendPasswords.ps1') $true 'the unattend password cleanup is staged'
    Assert-Equal (Test-Path 'W:\ProgramData\ImagingTool\ScriptLog.psm1') $true 'with the log writer it imports'
    Assert-Equal (@(Get-ChildItem (Join-Path $root 'Logs') -Filter "${serial}_*_OK.log").Count) 1 'Deploy.log copied to the content root''s Logs as OK'

    $statusFile = @(Get-ChildItem $statusFolder -Filter *.json)[0]
    Assert-Equal ([bool]$statusFile) $true 'the deployment reported to the Status folder'
    $status = Get-Content -Raw $statusFile.FullName | ConvertFrom-Json
    Assert-Equal "$($status.computerName)|$($status.driverPack)|$($status.driversAdded)" 'E2E-PC01|Dell\Latitude 5521|1' 'status record: name, driver pack, drivers added'
    Assert-Equal ($status.toolVersion -like 'e2e1234*') $true 'status record carries the tool version'
    Assert-Equal "$($status.state)|$($status.percent)|$($fb.status.id)" "Running|90|$($status.id)" 'WinPE leaves the deployment at 90 percent and gives first boot the same status record'

    # First boot on the staged Windows files. Avoid changing the test host's task scheduler or setup registry.
    $runner = Join-Path $base 'Run-FirstBoot.ps1'
    @'
function schtasks.exe { $global:LASTEXITCODE = 0 }
function Get-ItemProperty {
    param($Path, $Name)
    if ($Path -eq 'HKLM:\SYSTEM\Setup') { [pscustomobject]@{ SystemSetupInProgress = 0; OOBEInProgress = 0 } }
}
& 'W:\Temp\FirstBoot.ps1' -FromTask
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $runner -Encoding ascii
    $savedWinDir = $env:WINDIR
    $savedProgramData = $env:ProgramData
    try {
        $env:WINDIR = 'W:\Windows'
        $env:ProgramData = Join-Path $base 'FirstBootProgramData'
        $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $runner 2>&1
        $firstBootExit = $LASTEXITCODE
    } finally {
        $env:WINDIR = $savedWinDir
        $env:ProgramData = $savedProgramData
    }
    $fbLog = if (Test-Path 'W:\Windows\Temp\FirstBoot.log') { Get-Content -Raw 'W:\Windows\Temp\FirstBoot.log' } else { '' }
    Assert-Equal $firstBootExit 0 'first boot finishes with exit code 0'
    Assert-Equal (Test-Path $appMarker) $true 'first boot installed the application'
    if (-not (Test-Path $resultFile)) { Write-Host ($out | Out-String); Write-Host $fbLog }
    Assert-Equal (Test-Path $resultFile) $true 'first boot wrote DeployResult.txt'
    $result = if (Test-Path $resultFile) { Get-Content -Raw $resultFile } else { '' }
    Assert-Equal ($result -match '(?m)^E2E-PC01 \(Dell Latitude 5521\) - ') $true 'the result names the PC'
    Assert-Equal ($result -match 'Drivers\s+Dell\\Latitude 5521, 1 driver\(s\) added') $true 'the result has the driver pack and count'
    Assert-Equal ($result -match 'OK\s+Applications\s+1 of 1 installed') $true 'the result has the application'
    Assert-Equal ($result -match 'Tool version\s+e2e1234') $true 'the result has the tool version'
    Assert-Equal (Test-Path (Join-Path $base 'FirstBootProgramData\ImagingTool\deploy-result.json')) $true 'first boot saved its result to the deployed PC data folder'
    $checkpoint = Get-Content -Raw 'W:\Temp\firstboot-progress.json' | ConvertFrom-Json
    Assert-Equal ('finished' -in $checkpoint.done) $true 'first boot persisted its completion checkpoint'
    # The order first boot really ran its steps in (each is added to done when it ends).
    $done = @($checkpoint.done)
    Assert-Equal ($done.IndexOf('options') -ge 0 -and $done.IndexOf('options') -lt $done.IndexOf('app:1')) $true "first boot: the built-in Administrator is set before the first application ($($done -join ', '))"
    Assert-Equal $done[-1] 'finished' "first boot: finished is the last step ($($done -join ', '))"
    $fbLines = @(Get-Content 'W:\Windows\Temp\FirstBoot.log')
    $installAt = @(0..($fbLines.Count - 1) | Where-Object { $fbLines[$_] -match 'Installing E2E-App' })[0]
    $completeAt = @(0..($fbLines.Count - 1) | Where-Object { $fbLines[$_] -match 'Deployment result:' })[0]
    Assert-Equal ($null -ne $installAt -and $null -ne $completeAt -and $installAt -lt $completeAt) $true 'first boot log: the application is installed before the deployment result is written'
    Assert-Equal (Test-Path 'W:\Temp\firstboot.json') $false 'first boot removed its deployment plan'

    $row = @(Get-DeploymentStatus -Folder $statusFolder)[0]
    Assert-Equal "$($row.Percent)|$($row.Step)" '100|Deployment complete' 'the dashboard shows the deployment complete'
    Assert-Equal ($row.State -in 'Succeeded', 'Warning', 'Not ready') $true "the dashboard state is a finished one, Not ready here (this CI PC is not E2E-PC01, so the name check fails): $($row.State)"
    Assert-Equal ([bool]$row.Result) $true 'the dashboard row has a result'
    Assert-Equal ($row.ResultText -match 'Applications\s+1 of 1 installed') $true 'the dashboard result lists the application'
}
finally {
    Start-Sleep -Seconds 6   # first boot's cleanup waits for the script to release its lock
    foreach ($l in $mapped) { & subst.exe "${l}:" /D 2>&1 | Out-Null }
    Remove-Item Env:E2E_ROOT, Env:E2E_SERIAL, Env:E2E_CALLS, Env:E2E_INTERRUPT_WINPE -ErrorAction SilentlyContinue
    if ([IO.Path]::GetFullPath($base).StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Complete-Tests
