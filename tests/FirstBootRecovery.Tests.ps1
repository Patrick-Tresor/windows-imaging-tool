# Run successive FirstBoot.ps1 processes against a disposable copy of the files staged by WinPE.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Complete-Tests 'Skipped: first boot runs on Windows.' }

$src = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
Import-Module (Join-Path $src 'FirstBootState.psm1')
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixture = Join-Path $tempRoot ('FirstBoot-Recovery-' + [guid]::NewGuid().ToString('N'))
$stage = Join-Path $fixture 'Stage'
$windows = Join-Path $fixture 'Windows'
$programData = Join-Path $fixture 'ProgramData'
$progressPath = Join-Path $stage 'firstboot-progress.json'
$planPath = Join-Path $stage 'firstboot.json'
$log = Join-Path $windows 'Temp\FirstBoot.log'
$shell = (Get-Process -Id $PID).Path
$runner = Join-Path $fixture 'Run-FirstBoot.ps1'
$logonDir = Join-Path $programData 'ImagingTool\Tasks'
$pending = Join-Path $logonDir 'firstboot.pending'

try {
    foreach ($dir in $stage, "$stage\.firstboot-state", "$windows\Temp", $logonDir) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    New-Item -ItemType File -Path $pending | Out-Null
    Copy-Item (Get-FirstBootFileNames -Scripts | ForEach-Object { Join-Path $src $_ }) $stage
    '{}' | Set-Content -LiteralPath $progressPath -Encoding ascii

    # Finish one real installer, interrupt the next after it writes a marker, then run the last on recovery.
    $apps = foreach ($name in 'BeforeRestart', 'Interrupted', 'AfterRestart') {
        New-Item -ItemType Directory -Path (Join-Path $stage "Apps\$name") -Force | Out-Null
        @{ name = $name; command = ('echo ran>>"{0}\{1}.txt"' -f $fixture, $name) }
    }
    'function Start-PostDeployCheck { throw "Simulated verification failure" }' | Set-Content (Join-Path $stage 'PostDeployChecks.psm1') -Encoding ascii
    @{ answerFile = 'Recovery'; applications = @($apps); tasks = @(); checks = @{ computerName = 'TEST' } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $planPath -Encoding ascii

    $firstBootPath = Join-Path $stage 'FirstBoot.ps1'
    $scriptText = [IO.File]::ReadAllText($firstBootPath)
    $install = '        $r = try { Invoke-AppInstall -Definition $app '
    if (-not $scriptText.Contains($install)) { throw 'Could not find the first boot install call.' }
    $interrupt = @'
        if ($env:IMAGING_TEST_INTERRUPT -eq '1' -and $app.name -eq 'Interrupted') {
            [IO.File]::AppendAllText((Join-Path $env:IMAGING_TEST_ROOT 'Interrupted.txt'), "started`r`n")
            [Environment]::Exit(87)
        }
'@
    [IO.File]::WriteAllText($firstBootPath, $scriptText.Replace($install, $interrupt + [Environment]::NewLine + $install))

    # Use the real checkpoint, result, and app code. Keep OS setup and scheduler changes inside the fixture.
    @'
param([switch]$FromTask, [switch]$Interrupt)
$env:WINDIR = Join-Path $PSScriptRoot 'Windows'
$env:ProgramData = Join-Path $PSScriptRoot 'ProgramData'
$env:IMAGING_TEST_ROOT = $PSScriptRoot
$env:IMAGING_TEST_INTERRUPT = [int]$Interrupt.IsPresent
$script:setupPolls = 0
function Get-ItemProperty {
    param($Path, $Name)
    if ($Path -eq 'HKLM:\SYSTEM\Setup') {
        $script:setupPolls++
        [pscustomobject]@{ SystemSetupInProgress = [int]($script:setupPolls -eq 1); OOBEInProgress = [int]($script:setupPolls -eq 2) }
    }
}
function Start-Sleep {
    param($Seconds)
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'AfterRestart.txt')) { throw 'An installer ran while Windows Setup was active.' }
    if ($Seconds -ne 30) { throw "Unexpected wait: $Seconds" }
    Add-Content -LiteralPath (Join-Path $PSScriptRoot 'setup-waits.txt') -Value $Seconds
}
function schtasks.exe {
    Add-Content -LiteralPath (Join-Path $env:IMAGING_TEST_ROOT 'scheduler.txt') -Value ($args -join ' ')
    $global:LASTEXITCODE = 0
}
function Start-Process { param($FilePath, $ArgumentList, $WindowStyle) }
& (Join-Path $PSScriptRoot 'Stage\FirstBoot.ps1') -FromTask:$FromTask
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $runner -Encoding ascii

    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $runner -Interrupt 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 87) { Write-Host ($out | Out-String); throw "Expected first boot to be interrupted (exit 87), got $code." }
    $checkpoint = Read-FirstBootProgress -Path $progressPath
    Assert-Equal ($checkpoint.done -join ',') 'options,app:1' 'the Administrator step and the completed install are checkpointed before the interruption'
    Assert-Equal ($checkpoint.started -join ',') 'options,app:1,app:2' 'the installer in progress is recorded'
    Assert-Equal (Test-Path (Join-Path $fixture 'scheduler.txt')) $false 'the interrupted run leaves the recovery task available'
    Assert-Equal (Test-Path (Join-Path $fixture 'AfterRestart.txt')) $false 'the later installer has not run'
    Assert-Equal (Test-Path -LiteralPath $pending) $true 'first-logon tasks are held while first boot is unfinished'

    $saved = [IO.File]::ReadAllBytes($progressPath)
    $broken = '{"runs":1,"started":['
    [IO.File]::WriteAllText($progressPath, $broken)
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $runner -FromTask 2>&1
    Assert-Equal $LASTEXITCODE 1 'recovery stops if its existing checkpoint cannot be read'
    Assert-Equal ([IO.File]::ReadAllText($progressPath)) $broken 'the unreadable checkpoint is preserved for recovery'
    Assert-Equal (@(Get-Content (Join-Path $fixture 'BeforeRestart.txt')).Count) 1 'an unreadable checkpoint cannot rerun a completed install'
    Assert-Equal (Test-Path $planPath) $true 'the plan stays available'
    if (-not (Test-Path $planPath)) {
        Write-Host ($out | Out-String)
        throw 'First boot discarded the deployment plan after replaying the installs.'
    }
    Assert-Equal (Test-Path (Join-Path $fixture 'scheduler.txt')) $false 'a checkpoint error leaves the recovery task available'
    Assert-Equal ((Get-Content -Raw $log) -match 'Could not read first boot progress') $true 'the log explains why recovery stopped'

    [IO.File]::WriteAllBytes($progressPath, $saved)
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $runner -FromTask 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) { Write-Host ($out | Out-String); Write-Host (Get-Content -Raw $log) }
    Assert-Equal $code 0 'the startup task entry point completes after the checkpoint is restored'
    Assert-Equal (@(Get-Content -LiteralPath (Join-Path $fixture 'setup-waits.txt')).Count) 4 'both recovery starts wait for Setup and OOBE to finish'
    $checkpoint = Read-FirstBootProgress -Path $progressPath
    Assert-Equal $checkpoint.runs 2 'only runs with readable checkpoints count'
    Assert-Equal (($checkpoint.appResults | ForEach-Object { "$($_.name)=$($_.status)" }) -join ',') 'BeforeRestart=Installed,Interrupted=Failed,AfterRestart=Installed' 'recovery preserves finished work, reports the interrupted installer, and runs the later installer'
    foreach ($name in 'BeforeRestart', 'Interrupted', 'AfterRestart') {
        Assert-Equal (@(Get-Content (Join-Path $fixture "$name.txt")).Count) 1 "$name ran once"
    }
    Assert-Equal ('finished' -in $checkpoint.done) $true 'the completion checkpoint is durable'
    Assert-Equal (Test-Path $planPath) $false 'recovery removes the plan after completion'
    Assert-Equal (Test-Path -LiteralPath $pending) $false 'recovery releases first-logon tasks after completion'
    Assert-Equal (Get-Content (Join-Path $fixture 'scheduler.txt')) '/Delete /TN ImagingTool\FirstBoot /F' 'recovery removes the startup task after completion'
    $result = Get-Content -Raw (Join-Path $windows 'Temp\DeployResult.txt')
    Assert-Equal ($result -match 'Deployment verification') $true 'a thrown check is visible in the final result'
    $saved = Get-Content -Raw (Join-Path $programData 'ImagingTool\deploy-result.json') | ConvertFrom-Json
    Assert-Equal ($saved.checks | Where-Object name -eq 'Deployment verification').result 'Failed' 'verification failure retained for agent retry'
    Assert-Equal ($result -match 'Applications\s+2 of 3 installed') $true 'the final result includes every app outcome'
} finally {
    if ([IO.Path]::GetFullPath($fixture).StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Complete-Tests
