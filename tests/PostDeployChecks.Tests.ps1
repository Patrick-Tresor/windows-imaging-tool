# Plain-PowerShell tests for the post-deploy checks. Run: pwsh -File tests/PostDeployChecks.Tests.ps1
# Works on Windows and Linux (facts are built by hand); exits non-zero if any check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/PostDeployChecks.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
function Get-Result($Results, $Name) { ($Results | Where-Object name -eq $Name).result }

$answer = [pscustomobject]@{ Name = 'Lab'; Membership = 'Domain'; Domain = 'corp.example.com'; Workgroup = 'WORKGROUP' }
$apps = @(
    [pscustomobject]@{ name = 'Chrome'; command = 'x'; successCodes = @(0); detect = [pscustomobject]@{ displayName = 'Google Chrome*' } }
    [pscustomobject]@{ name = 'Zoom'; command = 'x'; successCodes = @(0); detect = $null }
)

# Plan
$plan = New-PostDeployCheckPlan -Answer $answer -ComputerName 'LAB-5CG1234567890' -AppDefinitions $apps
Assert-Equal "$($plan.membership)|$($plan.domain)|$($plan.bitLocker)|$($plan.deviceErrors)" 'Domain|corp.example.com|Report|Report' 'BitLocker and devices are reported, never required'
Assert-Equal ($plan.applications.name -join ',') 'Chrome,Zoom' 'plan lists the applications'
$bl = [pscustomobject]@{ Name = 'Lab'; Membership = 'Workgroup'; Workgroup = 'LAB'; BitLocker = [pscustomobject]@{ Enabled = $true } }
Assert-Equal (New-PostDeployCheckPlan -Answer $bl).bitLocker 'Report' 'BitLocker is reported even when the answer file turns it on'
$off = [pscustomobject]@{ checks = [pscustomobject]@{ enabled = $false } }
Assert-Equal ($null -ne (New-PostDeployCheckPlan -Answer $answer -Settings $off)) $true 'the checks always run, an older enabled: false is ignored'
$tuned = [pscustomobject]@{ checks = [pscustomobject]@{ bitLocker = 'Off'; deviceErrors = 'Report'; ignoreDevices = @('*Smart Card*') } }
$p2 = New-PostDeployCheckPlan -Answer $answer -Settings $tuned -AppDefinitions $apps
Assert-Equal "$($p2.bitLocker)|$($p2.deviceErrors)|$($p2.ignoreDevices -join ',')" 'Report|Report|*Smart Card*' 'old bitLocker/deviceErrors values are ignored; ignored devices still apply'

# A healthy PC
$good = [pscustomobject]@{
    ComputerName = 'LAB-5CG12345678'; PartOfDomain = $true; Domain = 'corp.example.com'; SecureChannel = $true
    ProblemDevices = @([pscustomobject]@{ Name = 'Disabled NIC'; DeviceId = 'PCI\X'; ErrorCode = 22 })
    InstalledPrograms = @('Google Chrome', 'Zoom Workplace')
    BitLocker = [pscustomobject]@{ VolumeStatus = 'FullyEncrypted'; ProtectionStatus = 'On'; EncryptionPercentage = 100; Protectors = @('Tpm', 'RecoveryPassword') }
}
$appRuns = @([pscustomobject]@{ name = 'Chrome'; exitCode = 0; ok = $true }, [pscustomobject]@{ name = 'Zoom'; exitCode = 0; ok = $true })
$r = Invoke-PostDeployCheck -Plan $plan -Facts $good -AppResults $appRuns
Assert-Equal (($r | ForEach-Object { "$($_.name)=$($_.result)" }) -join ';') 'Computer name=Passed;Domain join=Passed;Device drivers=Passed;App: Chrome=Passed;App: Zoom=Passed;BitLocker=Passed' 'healthy PC passes every check (name cut to 15, disabled device ignored)'
$sum = Get-PostDeployCheckSummary -Results $r
Assert-Equal "$($sum.Result)|$($sum.Text)" 'Passed|Passed 6/6' 'summary of a healthy PC'
Assert-Equal ($null -eq (ConvertTo-CheckWarning $sum)) $true 'no warning when checks pass'

# A PC with problems
$bad = [pscustomobject]@{
    ComputerName = 'MINWINPC'; PartOfDomain = $false; Domain = 'WORKGROUP'; SecureChannel = $null
    ProblemDevices = @(
        [pscustomobject]@{ Name = 'PCI Simple Communications Controller'; DeviceId = 'PCI\VEN_8086'; ErrorCode = 28 }
        [pscustomobject]@{ Name = 'Smart Card Reader'; DeviceId = 'USB\VID_1'; ErrorCode = 28 }
    )
    InstalledPrograms = @('Zoom Workplace')
    BitLocker = [pscustomobject]@{ VolumeStatus = 'FullyDecrypted'; ProtectionStatus = 'Off'; EncryptionPercentage = 0; Protectors = @() }
}
$runs = @([pscustomobject]@{ name = 'Chrome'; exitCode = 0; ok = $true }, [pscustomobject]@{ name = 'Zoom'; exitCode = 1603; ok = $false })
$r = Invoke-PostDeployCheck -Plan $plan -Facts $bad -AppResults $runs
Assert-Equal (Get-Result $r 'Computer name') 'Failed' 'wrong name fails'
Assert-Equal (Get-Result $r 'Domain join') 'Failed' 'not joined fails'
Assert-Equal (($r | Where-Object name -eq 'Device drivers').detail) '2 device(s) with errors: PCI Simple Communications Controller (code 28), Smart Card Reader (code 28)' 'device errors are listed'
Assert-Equal (Get-Result $r 'App: Chrome') 'Failed' 'exit code 0 but not installed fails the detection rule'
Assert-Equal (($r | Where-Object name -eq 'App: Zoom').detail) 'Installer exit code 1603' 'a failed installer fails its check'
Assert-Equal (Get-Result $r 'BitLocker') 'Warning' 'BitLocker off is a warning when only reported'
$sum = Get-PostDeployCheckSummary -Results $r
Assert-Equal $sum.Text 'Failed 0/6: Computer name, Domain join, App: Chrome, App: Zoom, Device drivers, BitLocker' 'summary names failed then warned checks'
Assert-Equal (ConvertTo-CheckWarning $sum) "Post-deploy checks: $($sum.Text)" 'failed checks become a deployment warning'

$p2.computerName = $null
$r = Invoke-PostDeployCheck -Plan $p2 -Facts $bad -AppResults @($runs[0])
Assert-Equal (Get-Result $r 'Device drivers') 'Warning' 'Report mode turns device errors into a warning'
Assert-Equal (($r | Where-Object name -eq 'Device drivers').detail) '1 device(s) with errors: PCI Simple Communications Controller (code 28)' 'ignored devices are left out'
Assert-Equal (Get-Result $r 'BitLocker') 'Warning' 'BitLocker is always checked, as a warning'
Assert-Equal ($null -eq ($r | Where-Object name -eq 'Computer name')) $true 'no expected name, no name check'
Assert-Equal (Get-Result $r 'App: Zoom') 'Failed' 'an app with no run result did not run'

# Why the join failed, from NetSetup.LOG: the last attempt counts (the log also holds the reference PC's history).
$netSetup = @(
    '06/04/2026 18:33:27:722 NetpJoinWorkgroup: joining computer ''WIN-REF'' to workgroup ''WORKGROUP'''
    '06/04/2026 18:33:27:733 NetpDoDomainJoin: status: 0x0'
    '11/02/2026 12:05:05:930 NetpJoinDomain'
    '11/02/2026 12:05:05:930 ' + "`t" + 'MachineAccountOU: (NULL)'
    '11/02/2026 12:05:05:930 ' + "`t" + 'Account: svc\CORP\svc'
    '11/02/2026 12:05:05:938 NetUseAdd to \\dc01.corp.example.com\IPC$ returned 87'
    '11/02/2026 12:05:05:938 NetpDoDomainJoin: status: 0x89A'
)
$je = Get-NetSetupJoinError -Lines $netSetup
Assert-Equal "$($je.Status)|$($je.Account)|$($je.Reason)" '0x89a|svc\CORP\svc|the join account user name is not valid' 'NetSetup.LOG: last failed join, its account and the reason'
Assert-Equal ($null -eq (Get-NetSetupJoinError -Lines $netSetup[0..1])) $true 'NetSetup.LOG: a last attempt that worked is no error'
Assert-Equal ($null -eq (Get-NetSetupJoinError -Lines @())) $true 'NetSetup.LOG: an empty log is no error'
Assert-Equal (Get-NetSetupJoinError -Lines @('x NetpDoDomainJoin: status: 0x1234')).Reason 'Windows could not join the domain' 'NetSetup.LOG: an unknown code still fails'
$notJoined = $bad.PSObject.Copy(); $notJoined | Add-Member -NotePropertyName JoinError -NotePropertyValue $je -Force
$r = Invoke-PostDeployCheck -Plan $plan -Facts $notJoined -AppResults $runs
Assert-Equal (($r | Where-Object name -eq 'Domain join').detail) 'Not joined to corp.example.com: the join account user name is not valid (error 0x89a, account svc\CORP\svc); see C:\Windows\Debug\NetSetup.log' 'a failed join says why'
$r = Invoke-PostDeployCheck -Plan $plan -Facts $bad -AppResults $runs
Assert-Equal (($r | Where-Object name -eq 'Domain join').detail) 'Not joined to corp.example.com (in workgroup WORKGROUP); see C:\Windows\Debug\NetSetup.log' 'no NetSetup.LOG reason keeps the workgroup detail'

# Edge cases
$joined = $good.PSObject.Copy(); $joined.Domain = 'CORP'; $joined.SecureChannel = $false
$r = Invoke-PostDeployCheck -Plan $plan -Facts $joined -AppResults $appRuns
Assert-Equal (Get-Result $r 'Domain join') 'Warning' 'joined (NetBIOS name matches) but no DC answered is a warning'
$joined.Domain = 'corp.different.example'
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $plan -Facts $joined) 'Domain join') 'Failed' 'two DNS names must match beyond their first label'
$enc = $good.PSObject.Copy(); $enc.BitLocker = [pscustomobject]@{ VolumeStatus = 'EncryptionInProgress'; ProtectionStatus = 'Off'; EncryptionPercentage = 40; Protectors = @('Tpm') }
$req = $plan.PSObject.Copy(); $req.bitLocker = 'Required'
$r = Invoke-PostDeployCheck -Plan $req -Facts $enc -AppResults $appRuns
Assert-Equal (Get-Result $r 'BitLocker') 'Failed' 'protection off while encrypting does not satisfy required BitLocker'
Assert-Equal (Get-BitLockerCheck $enc.BitLocker).result 'Warning' 'pending encryption remains eligible for another check'
$on = [pscustomobject]@{ VolumeStatus = 'EncryptionInProgress'; ProtectionStatus = 'On'; EncryptionPercentage = 90; Protectors = @('Tpm', 'RecoveryPassword') }
Assert-Equal (Get-BitLockerCheck $on).result 'Passed' 'encrypting with protection on (TPM + recovery key) passes: the rest finishes in the background'
$enc.BitLocker = $null
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $req -Facts $enc -AppResults $appRuns) 'BitLocker') 'Failed' 'required BitLocker with no status fails'
$wg = [pscustomobject]@{ membership = 'Workgroup'; workgroup = 'LAB'; deviceErrors = 'Off'; applications = @() }
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $wg -Facts $good) 'Workgroup') 'Failed' 'a workgroup PC that joined a domain fails'
$local = $good.PSObject.Copy(); $local.PartOfDomain = $false; $local.Domain = 'lab'
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $wg -Facts $local) 'Workgroup') 'Passed' 'expected workgroup is case insensitive'
$local.Domain = 'STAFF'
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $wg -Facts $local) 'Workgroup') 'Failed' 'wrong workgroup'
$local.PartOfDomain = $null; $local.Domain = 'LAB'
Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $wg -Facts $local) 'Workgroup') 'Failed' 'unknown membership cannot pass'
Assert-Equal (Get-PostDeployCheckSummary -Results @()).Result 'None' 'no checks, no result'

# Dashboard: results on the status record, and a re-run that passes clears the warning
$root = Join-Path ([IO.Path]::GetTempPath()) ("checks-test-" + [guid]::NewGuid())
try {
    Import-Module (Join-Path $repo 'src/AppPack.psm1') -Force
    $file = Join-Path $root 'example.exe'
    $app = ConvertTo-AppDefinition -Name 'Example' -Json @{ command = 'setup'; detection = @{ match = 'all'; rules = @(@{ type = 'file'; target = $file }) } }
    $restartPlan = New-PostDeployCheckPlan -Answer $answer -AppDefinitions @($app) | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $restart = [pscustomobject]@{ name = 'Example'; ok = $true; exitCode = 3010; rebootNeeded = $true }
    $retry = ConvertTo-AppInstallOutcome -Name 'Example' -Result ([pscustomobject]@{ Status = 'Installed'; ExitCode = 3010; RebootNeeded = $true; Message = 'restart required' })
    Assert-Equal (ConvertTo-AppChecks -Results @($retry)).result 'Warning' 'a retry with a restart code also waits for verification'
    $noRules = New-PostDeployCheckPlan -Answer $answer -AppDefinitions @([pscustomobject]@{ name = 'Example' })
    Assert-Equal (Get-Result (Invoke-PostDeployCheck -Plan $noRules -Facts $good -AppResults @($restart)) 'App: Example') 'Warning' 'restart with no detection rule remains unverified'
    $params = @{ Plan = $restartPlan; Facts = $good; AppResults = @($restart) }
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params) 'App: Example') 'Warning' 'restart code without detection is pending'
    New-Item -Path $file -ItemType File -Force | Out-Null
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params) 'App: Example') 'Passed' 'recheck after restart detects the installed file'
    $restartPlan.applications[0].detection.match = 'any'
    $restartPlan.applications[0].detection.rules += [pscustomobject]@{ type='script'; target='unavailable.ps1' }
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params) 'App: Example') 'Passed' 'one valid any rule suffices'
    $restartPlan.applications[0].detection.rules = @($restartPlan.applications[0].detection.rules[0])
    $params.AppResults = @([pscustomobject]@{ name='Example'; ok=$false; exitCode=1 })
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params) 'App: Example') 'Passed' 'recheck recognizes manual repair'
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params -InitialInstall) 'App: Example') 'Failed' 'initial installer failure stays visible'
    Remove-Item -LiteralPath $file
    $params.AppResults = @([pscustomobject]@{ name='Example'; ok=$true; exitCode=0 })
    Assert-Equal (Get-Result (Invoke-PostDeployCheck @params) 'App: Example') 'Failed' 'later verification detects a missing app'
    $folder = Join-Path $root 'Status'
    $hw = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440'; Serial = 'ABC123' }
    $null = Start-DeployStatus -Folder $folder -Identity $hw -LogPath @()
    $failed = Invoke-PostDeployCheck -Plan $plan -Facts $bad -AppResults $appRuns
    $fs = Get-PostDeployCheckSummary -Results $failed
    Set-DeployCheckResult -Results $failed -Summary $fs -Warning (ConvertTo-CheckWarning $fs)
    Set-DeployStatus -Step 'Deployment complete' -Percent 100 -State Succeeded
    $row = @(Get-DeploymentStatus -Folder $folder)[0]
    Assert-Equal "$($row.State)|$($row.ResultState)|$(@($row.CheckResults).Count)" 'Not ready|NotReady|6' 'failed checks show on the dashboard and make the deployment Not ready'
    $statusFile = Join-Path $folder 'ABC123.json'
    $saved = (Read-DeployStatusRecord -Folder $folder -Id 'ABC123').Record
    Assert-Equal $saved.checkSummary $fs.Text 'status records preserve the checks summary for existing consumers'
    $utc = { param($d) ([datetime]$d).ToUniversalTime().ToString('s') }    # PowerShell 7 reads ISO dates back as DateTime
    $finished = & $utc $saved.finished

    Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Force    # the agent runs in a new process
    $null = Resume-DeployStatus -Folder $folder -Id 'ABC123'
    $passed = Invoke-PostDeployCheck -Plan $plan -Facts $good -AppResults $appRuns
    $ps = Get-PostDeployCheckSummary -Results $passed
    Set-DeployCheckResult -Results $passed -Summary $ps -Warning (ConvertTo-CheckWarning $ps)
    $row = @(Get-DeploymentStatus -Folder $folder)[0]
    # State follows the result: Succeeded, or Warning when the result still has one (here no driver pack is recorded).
    $saved = (Read-DeployStatusRecord -Folder $folder -Id 'ABC123').Record
    Assert-Equal "$($row.State -eq $(if ($row.ResultState -eq 'Warning') { 'Warning' } else { 'Succeeded' }))|$($saved.checkResult)|$($row.Warnings)" 'True|Passed|' 'a passing re-run clears the check warning and Not ready'
    Assert-Equal (& $utc $saved.finished) $finished 'a re-run keeps the finish time'
}
finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}

Complete-Tests 'All tests passed'
