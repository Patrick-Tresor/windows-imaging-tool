# Post-deploy checks: after first boot, confirm the PC is ready (name, domain join, no device driver errors,
# applications installed, BitLocker on) and report pass/fail per check to the dashboard.
# Get-PostDeployFacts reads the PC (Windows only); everything else is plain data so it can be tested without Windows.
# PowerShell 5.1 compatible.

#region Plan (WinPE)

function New-PostDeployCheckPlan {
    # What the deployed PC should look like, written into firstboot.json by Deploy-Image.ps1.
    # Settings come from deploy-settings.json "checks": ignoreDevices (wildcards matched against device names and
    # ids). The checks always run. BitLocker and device driver problems are always reported as warnings, never a
    # failed deploy; older settings' bitLocker / deviceErrors values are ignored.
    param(
        [Parameter(Mandatory)]$Answer,
        [string]$ComputerName,
        [object[]]$AppDefinitions = @(),
        $Settings
    )
    $c = if ($Settings -and $Settings.PSObject.Properties['checks']) { $Settings.checks } else { $null }
    $get = { param($name, $default) if ($c -and $c.PSObject.Properties[$name] -and $null -ne $c.$name -and "$($c.$name)" -ne '') { $c.$name } else { $default } }

    [pscustomobject]@{
        computerName  = $ComputerName
        membership    = $Answer.Membership
        domain        = if ($Answer.Membership -eq 'Domain') { $Answer.Domain } else { $null }
        workgroup     = if ($Answer.Membership -ne 'Domain') { $Answer.Workgroup } else { $null }
        bitLocker     = 'Report'
        deviceErrors  = 'Report'
        ignoreDevices = @(& $get 'ignoreDevices' @())
        applications  = @($AppDefinitions | ForEach-Object {
            [pscustomobject]@{
                name = $_.name
                detect = if ($_.PSObject.Properties['detect']) { $_.detect } else { $null }
                detection = if ($_.PSObject.Properties['detection']) { $_.detection } else { $null }
            }
        })
    }
}

#endregion

#region Facts (the deployed PC)

function Get-PostDeployFacts {
    # Reads what the checks need. Each part is independent: one that cannot be read is $null and its check says so.
    $facts = [ordered]@{
        ComputerName = $env:COMPUTERNAME; PartOfDomain = $null; Domain = $null; SecureChannel = $null; JoinError = $null
        ProblemDevices = $null; InstalledPrograms = $null; BitLocker = $null
    }
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $facts.ComputerName = $cs.Name
        if ($null -ne $cs.PartOfDomain) { $facts.PartOfDomain = [bool]$cs.PartOfDomain }
        $facts.Domain = $cs.Domain       # the domain's DNS name when joined, the workgroup name otherwise
    } catch { Write-Verbose "Win32_ComputerSystem unreadable: the join check says so. $($_.Exception.Message)" }
    if ($facts.PartOfDomain) {
        # Joined is not enough: the computer account's secure channel must work, or nobody can log on with a domain account.
        try { $facts.SecureChannel = [bool](Test-ComputerSecureChannel -ErrorAction Stop) } catch { $facts.SecureChannel = $false }
    }
    elseif ($facts.PartOfDomain -eq $false) {
        # Why the join during Windows setup failed, so the dashboard says it without anyone opening the PC.
        try { $facts.JoinError = Get-NetSetupJoinError -Lines (Get-Content -LiteralPath (Join-Path $env:windir 'Debug\NetSetup.LOG') -ErrorAction Stop) }
        catch { Write-Verbose "NetSetup.LOG unreadable: $($_.Exception.Message)" }
    }
    try {
        # ConfigManagerErrorCode is the Device Manager error (28 = no driver, 10 = cannot start, 43 = stopped, ...).
        $facts.ProblemDevices = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction Stop |
            ForEach-Object { [pscustomobject]@{ Name = $_.Name; DeviceId = $_.PNPDeviceID; ErrorCode = [int]$_.ConfigManagerErrorCode } })
    } catch { Write-Verbose "Device list unreadable: the driver check says so. $($_.Exception.Message)" }
    $facts.InstalledPrograms = @(
        foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
            Get-ItemProperty -Path $key -ErrorAction SilentlyContinue | Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName } |
                ForEach-Object DisplayName
        }
    )
    $facts.BitLocker = Get-BitLockerFacts
    [pscustomobject]$facts
}

function Get-BitLockerFacts {
    # The Windows drive's BitLocker state, or $null when it can't be read (edition without BitLocker, no admin rights).
    try {
        $v = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        [pscustomobject]@{
            VolumeStatus         = "$($v.VolumeStatus)"         # FullyEncrypted, EncryptionInProgress, FullyDecrypted, ...
            ProtectionStatus     = "$($v.ProtectionStatus)"     # On, Off
            EncryptionPercentage = [int]$v.EncryptionPercentage
            Protectors           = @($v.KeyProtector | ForEach-Object { "$($_.KeyProtectorType)" })
        }
    } catch { $null }
}

# Windows' domain join errors in plain words. NetSetup.LOG gives them as hex status codes.
$script:JoinErrors = @{
    '0x5'    = 'the join account may not add or change this computer in the domain'
    '0x35'   = 'the domain controller could not be reached on the network'
    '0x52e'  = 'the join account user name or password is wrong'
    '0x532'  = "the join account's password has expired"
    '0x54b'  = 'no domain controller was found (check the network and DNS)'
    '0x576'  = "the PC's clock is too far from the domain controller's"
    '0x6ba'  = 'the domain controller could not be reached (network or firewall)'
    '0x775'  = 'the join account is locked out'
    '0x89a'  = 'the join account user name is not valid'
    '0xaac'  = 'a computer account with this name already exists and Windows will not reuse it (created by another account)'
    '0x216d' = 'the join account has reached its limit of computers it may add to the domain'
}

function Get-NetSetupJoinError {
    <#
    .SYNOPSIS
        The last failed domain join in NetSetup.LOG (C:\Windows\Debug), as status code, account used and plain reason.
        Nothing when the last join attempt worked or there is none. The log also holds the reference PC's history,
        so only the last attempt counts.
    #>
    param([string[]]$Lines = @())
    $status = $null; $account = $null; $lastAccount = $null
    foreach ($line in $Lines) {
        if ($line -match '\sAccount:\s*(.+?)\s*$') { $lastAccount = $Matches[1] }
        elseif ($line -match 'NetpDoDomainJoin: status:\s*(0x[0-9a-fA-F]+)') { $status = $Matches[1].ToLowerInvariant(); $account = $lastAccount; $lastAccount = $null }
    }
    if (-not $status -or $status -eq '0x0') { return $null }
    $reason = $script:JoinErrors[$status]
    [pscustomobject]@{ Status = $status; Account = $account; Reason = $(if ($reason) { $reason } else { 'Windows could not join the domain' }) }
}

#endregion

#region Evaluation

function Invoke-PostDeployCheck {
    # Compares the facts with the plan. One result per check: Passed, Failed, Warning (a Report-only check that
    # did not pass, or something worth a look) or Skipped. AppResults are FirstBoot.ps1's install exit codes.
    # TaskResults are its FIRSTBOOT task results, each a check.
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)]$Facts,
        [object[]]$AppResults = @(),
        [object[]]$TaskResults = @(), [switch]$InitialInstall
    )
    $results = [Collections.Generic.List[object]]::new()
    $add = { param($name, $result, $detail) $results.Add([pscustomobject]@{ name = $name; result = $result; detail = $detail }) }

    # Computer name. Windows cuts names to 15 characters.
    if ($Plan.computerName) {
        $want = $Plan.computerName.Substring(0, [Math]::Min(15, $Plan.computerName.Length))
        if ($Facts.ComputerName -ieq $want) { & $add 'Computer name' 'Passed' $Facts.ComputerName }
        else { & $add 'Computer name' 'Failed' "Named $($Facts.ComputerName), expected $want" }
    }

    # Domain or workgroup membership.
    if ($Plan.membership -eq 'Domain') {
        $actual = "$($Facts.Domain)".Trim().TrimEnd('.')
        $expected = "$($Plan.domain)".Trim().TrimEnd('.')
        # NetBIOS names can match a DNS label, but two DNS names must match in full.
        if (-not ($actual.Contains('.') -and $expected.Contains('.'))) {
            $actual = $actual.Split('.')[0]
            $expected = $expected.Split('.')[0]
        }
        if ($null -eq $Facts.PartOfDomain) { & $add 'Domain join' 'Failed' 'Could not read domain membership' }
        elseif (-not $Facts.PartOfDomain) {
            $why = if ($Facts.PSObject.Properties['JoinError'] -and $Facts.JoinError) {
                $e = $Facts.JoinError
                ": $($e.Reason) (error $($e.Status)$(if ($e.Account) { ", account $($e.Account)" }))"
            } else { " (in workgroup $($Facts.Domain))" }
            & $add 'Domain join' 'Failed' "Not joined to $($Plan.domain)$why; see C:\Windows\Debug\NetSetup.log"
        }
        elseif (-not $actual -or $actual -ine $expected) {
            & $add 'Domain join' 'Failed' "Joined to $($Facts.Domain), expected $($Plan.domain)"
        }
        elseif ($Facts.SecureChannel -eq $false) { & $add 'Domain join' 'Warning' "Joined to $($Facts.Domain), but no domain controller answered (secure channel test failed)" }
        else { & $add 'Domain join' 'Passed' "Joined to $($Facts.Domain)" }
    } elseif ($Plan.membership) {
        if ($null -eq $Facts.PartOfDomain -or [string]::IsNullOrWhiteSpace($Facts.Domain)) {
            & $add 'Workgroup' 'Failed' 'Could not read workgroup membership'
        }
        elseif ($Facts.PartOfDomain) { & $add 'Workgroup' 'Failed' "Joined to domain $($Facts.Domain), expected workgroup $($Plan.workgroup)" }
        elseif ("$($Facts.Domain)".Trim() -ine "$($Plan.workgroup)".Trim()) {
            & $add 'Workgroup' 'Failed' "In workgroup $($Facts.Domain), expected $($Plan.workgroup)"
        }
        else { & $add 'Workgroup' 'Passed' "In workgroup $($Facts.Domain)" }
    }

    # Device Manager errors. Code 22 is a device someone disabled on purpose.
    if ($Plan.deviceErrors -ne 'Off') {
        if ($null -eq $Facts.ProblemDevices) { & $add 'Device drivers' (Get-CheckOutcome $Plan.deviceErrors) 'Could not list devices' }
        else {
            $ignore = @($Plan.ignoreDevices | Where-Object { $_ })
            $bad = @($Facts.ProblemDevices | Where-Object {
                $d = $_
                $d.ErrorCode -ne 22 -and -not ($ignore | Where-Object { $d.Name -like $_ -or $d.DeviceId -like $_ })
            })
            if (-not $bad) { & $add 'Device drivers' 'Passed' 'No device errors' }
            else {
                $list = ($bad | Select-Object -First 5 | ForEach-Object { "$(if ($_.Name) { $_.Name } else { $_.DeviceId }) (code $($_.ErrorCode))" }) -join ', '
                if ($bad.Count -gt 5) { $list += ", and $($bad.Count - 5) more" }
                & $add 'Device drivers' (Get-CheckOutcome $Plan.deviceErrors) "$($bad.Count) device(s) with errors: $list"
            }
        }
    }

    # Applications: the installer's exit code, then the app's detection rule from app.json when it has one.
    foreach ($app in @($Plan.applications)) {
        $name = "App: $($app.name)"
        $run = @($AppResults | Where-Object name -eq $app.name) | Select-Object -Last 1
        $restart = $run -and ($run.rebootNeeded -or $run.exitCode -in 3010, 1641)
        $rules = if ($run.detection) { $run.detection } else { $app.detection }
        if ($run -and -not $run.ok -and ($InitialInstall -or -not $rules.rules)) {
            $why = if ($run.PSObject.Properties['message'] -and $run.message) { "$($run.status): $($run.message)" } else { "Installer exit code $($run.exitCode)" }
            & $add $name 'Failed' $why; continue
        }
        if ($rules.rules) {
            # Script paths belong to the original pack. A missing script cannot
            # defeat an independent match in an any group or prove an all group.
            $safe = @($rules.rules | Where-Object { $_ -and $_.type -ne 'script' })
            $unknown = $safe.Count -lt @($rules.rules).Count
            $matchAny = $rules.match -eq 'any'
            $found = $false
            if ($safe) {
                if (-not (Get-Command Test-AppDetection -ErrorAction SilentlyContinue)) {
                    Import-Module (Join-Path $PSScriptRoot 'AppPack.psm1') -ErrorAction Stop
                }
                $test = Test-AppDetection -Definition ([pscustomobject]@{ detection = @{ match = $rules.match; rules = $safe } })
                $found = $test.Detected
            }
            if ($found -and ($matchAny -or -not $unknown)) { & $add $name 'Passed' 'Installation detected' }
            elseif ($unknown -and ($matchAny -or $found -or -not $safe)) {
                if ($InitialInstall -and $run.detected) { & $add $name 'Passed' 'Detected by the installer check' }
                else { & $add $name 'Warning' 'Detection script requires the original app pack' }
            }
            elseif ($restart) { & $add $name 'Warning' 'Restart requested, installation not detected yet' }
            else { & $add $name 'Failed' 'Installation not detected' }
            continue
        }
        $detect = $app.detect
        if ($detect -and $detect.PSObject.Properties['displayName'] -and $detect.displayName) {
            $hit = @($Facts.InstalledPrograms | Where-Object { $_ -like $detect.displayName }) | Select-Object -First 1
            if ($hit) { & $add $name 'Passed' "Installed: $hit" } else { & $add $name 'Failed' "Not in installed programs (looked for '$($detect.displayName)')" }
        } elseif ($detect -and $detect.PSObject.Properties['path'] -and $detect.path) {
            $path = [Environment]::ExpandEnvironmentVariables($detect.path)
            if (Test-Path -LiteralPath $path) { & $add $name 'Passed' "Found $path" } else { & $add $name 'Failed' "Missing $path" }
        } elseif ($restart) { & $add $name 'Warning' 'Restart requested, no detection rule to verify installation' }
        elseif ($run) { & $add $name 'Passed' "Installer exit code $($run.exitCode)" }
        else { & $add $name 'Failed' 'Did not run' }
    }

    # Library tasks: the result FirstBoot.ps1 recorded (success code, timeout).
    foreach ($t in @($TaskResults | Where-Object { $_ })) {
        if ($t.ok) { & $add "Task: $($t.name)" 'Passed' "$($t.message)" }
        else { & $add "Task: $($t.name)" 'Failed' "$($t.status): $($t.message). See C:\Windows\Temp\Task-$($t.name).log" }
    }

    # BitLocker on the Windows drive. Keep checking until encryption is complete and protection is on.
    if ($Plan.bitLocker -and $Plan.bitLocker -ne 'Off') { $results.Add((Get-BitLockerCheck -BitLocker $Facts.BitLocker -Outcome (Get-CheckOutcome $Plan.bitLocker))) }
    , $results.ToArray()
}

function Get-BitLockerCheck {
    # The BitLocker check from Get-BitLockerFacts. -Outcome is what a drive that is not protected gives (Warning or Failed).
    # Also used by the agent, which checks again later: a FIRSTLOGON task can turn BitLocker on after first boot.
    param($BitLocker, [string]$Outcome = 'Warning')
    $b = $BitLocker
    $r = if (-not $b) { $Outcome, 'BitLocker status unavailable (not supported on this edition, or no access)' }
         elseif ($b.VolumeStatus -eq 'FullyEncrypted' -and $b.ProtectionStatus -eq 'On') { 'Passed', "On ($(@($b.Protectors) -join ', '))" }
         elseif ($b.VolumeStatus -eq 'EncryptionInProgress' -and $b.ProtectionStatus -eq 'On') {
             # Protectors in place and protection on: the rest of the disk is encrypted in the background, nothing to do.
             'Passed', "On, encrypting ($($b.EncryptionPercentage) % done; $(@($b.Protectors) -join ', '))"
         }
         elseif ($b.VolumeStatus -eq 'EncryptionInProgress') {
             $Outcome, "Encrypting, $($b.EncryptionPercentage) % done, protection $($b.ProtectionStatus)"
         }
         elseif ($b.VolumeStatus -eq 'FullyEncrypted') { $Outcome, 'Encrypted but protection is suspended or off' }
         else { $Outcome, "Off ($($b.VolumeStatus))" }
    [pscustomobject]@{ name = 'BitLocker'; result = $r[0]; detail = $r[1] }
}

function Get-CheckOutcome([string]$Mode) { if ($Mode -eq 'Report') { 'Warning' } else { 'Failed' } }

function Get-PostDeployCheckSummary {
    # Overall result for the dashboard: Failed if any check failed, Warning if any warned, otherwise Passed.
    param([object[]]$Results = @())
    $Results = @($Results | Where-Object { $_ })
    $failed = @($Results | Where-Object result -eq 'Failed')
    $warned = @($Results | Where-Object result -eq 'Warning')
    $passed = @($Results | Where-Object result -eq 'Passed')
    $counted = @($Results | Where-Object result -ne 'Skipped').Count
    $result = if (-not $Results) { 'None' } elseif ($failed) { 'Failed' } elseif ($warned) { 'Warning' } else { 'Passed' }
    $text = switch ($result) {
        'None'    { '' }
        'Passed'  { "Passed $($passed.Count)/$counted" }
        default   { "$result $($passed.Count)/$counted`: " + ((@($failed) + @($warned) | ForEach-Object name) -join ', ') }
    }
    [pscustomobject]@{ Result = $result; Passed = $passed.Count; Total = $counted; Failed = @($failed | ForEach-Object name); Text = $text }
}

function Start-PostDeployCheck {
    # Reads the PC and runs the checks. Used by FirstBoot.ps1 and the agent (Sync-AgentDeployChecks), which keep the results in the
    # PC's one result file (deploy-result.json, DeployStatus.psm1).
    param([Parameter(Mandatory)]$Plan, [object[]]$AppResults = @(), [object[]]$TaskResults = @(), [switch]$InitialInstall)
    $results = Invoke-PostDeployCheck -InitialInstall:$InitialInstall -Plan $Plan -Facts (Get-PostDeployFacts) -AppResults $AppResults -TaskResults $TaskResults
    $summary = Get-PostDeployCheckSummary -Results $results
    [pscustomobject]@{ Results = $results; Summary = $summary }
}

function ConvertTo-CheckWarning {
    # The line added to the deployment's warnings when checks do not pass. Starts with a fixed prefix so a re-run can replace it.
    param([Parameter(Mandatory)]$Summary)
    if ($Summary.Result -in 'Passed', 'None') { return $null }
    "Post-deploy checks: $($Summary.Text)"
}

#endregion

Export-ModuleMember -Function Get-NetSetupJoinError, New-PostDeployCheckPlan, Get-PostDeployFacts, Invoke-PostDeployCheck,
    Get-PostDeployCheckSummary, Start-PostDeployCheck, ConvertTo-CheckWarning, Get-BitLockerFacts, Get-BitLockerCheck
