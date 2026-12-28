# Drivers from Windows Update at first boot for a PC deployed with no driver pack (any maker the library has no
# pack for): src/WindowsUpdateDrivers.psm1, and how deploy and first boot use it.
# Run: pwsh -File tests/WindowsUpdateDrivers.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/WindowsUpdateDrivers.psm1') -Force

# Which deploys get it.
foreach ($s in 'None', 'Fallback', 'MissingFolder') {
    Assert-Equal (Test-WindowsUpdateDriversNeeded -DriverMatch ([pscustomobject]@{ Status = $s })) $true "needed: $s"
}
foreach ($s in 'Matched', 'InboxOnly') {
    Assert-Equal (Test-WindowsUpdateDriversNeeded -DriverMatch ([pscustomobject]@{ Status = $s })) $false "not needed: $s (its own pack, or inbox only on purpose)"
}

# The script the separate process runs parses, searches drivers only, on Windows Update, and writes its result.
$path = "C:\Windows\Temp\it's.json"
$script = Get-WindowsUpdateDriverScript -ResultPath $path
$errors = $null
[void][Management.Automation.Language.Parser]::ParseInput($script, [ref]$null, [ref]$errors)
Assert-Equal @($errors).Count 0 'the Windows Update script parses'
Assert-Equal ($script.Contains("Type='Driver'")) $true 'searches drivers only'
Assert-Equal ($script.Contains('ServerSelection = 2')) $true 'searches Windows Update, not a WSUS server without drivers'
Assert-Equal ($script.Contains("WriteAllText('C:\Windows\Temp\it''s.json'")) $true 'result path quoted'

# The log line.
Assert-Equal (ConvertTo-WindowsUpdateDriverSummary -Result ([pscustomobject]@{ found = 0; error = '' })) 'Windows Update drivers: none needed' 'summary: none'
Assert-Equal (ConvertTo-WindowsUpdateDriverSummary -Result ([pscustomobject]@{ found = 5; installed = 4; failed = 1; reboot = $true; error = '' })) 'Windows Update drivers: 4 of 5 installed, 1 failed (active after the next restart)' 'summary: installed'
Assert-Equal ((ConvertTo-WindowsUpdateDriverSummary -Result ([pscustomobject]@{ error = '0x8024402C' })) -like '*could not search (0x8024402C)*') $true 'summary: no network'
Assert-Equal ((ConvertTo-WindowsUpdateDriverSummary -Result $null -TimedOut) -like '*time limit*') $true 'summary: timed out'

# Deploy marks the plan; first boot runs it once, before the applications, and a restart in the middle doesn't run it again.
$stage = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.Stage.ps1')
Assert-Equal ($stage.Contains('Test-WindowsUpdateDriversNeeded -DriverMatch $DeployPlan.DriverMatch')) $true 'deploy: plan marked when there is no pack'
$fb = Get-Content -Raw (Join-Path $repo 'src/FirstBoot.ps1')
$wu = $fb.IndexOf('Invoke-WindowsUpdateDrivers')
Assert-Equal ($wu -gt 0 -and $wu -lt $fb.IndexOf("Set-Progress 'Windows setup done; installing applications'")) $true 'first boot: drivers before the applications'
Assert-Equal ($fb.Contains("Get-FirstBootStepState -Progress `$progress -Step 'wudrivers'")) $true 'first boot: a step of its own (resumes after a restart)'
Import-Module (Join-Path $repo 'src/FirstBootState.psm1') -Force
Assert-Equal ((Get-FirstBootFileNames -Scripts) -contains 'WindowsUpdateDrivers.psm1') $true 'first boot: the module is staged'

Complete-Tests 'All tests passed'
