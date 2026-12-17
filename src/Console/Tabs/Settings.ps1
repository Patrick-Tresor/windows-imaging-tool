# Settings tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

$script:shareTestRevision = 0

function Update-Settings {
    if (-not (Test-ContentRoot $script:root)) { return }
    $s = Get-DeploySettings -ContentRoot $script:root
    $v = Get-DeploySettingsView -ContentRoot $script:root -Settings $s
    $ui.TxtSharePath.Text = $v.SharePath
    $ui.TxtShareUser.Text = $v.ShareUser
    $ui.PwdShare.Password = ''
    $script:savedShare = $v
    $ui.TxtSettingsProblem.Text = ''
    $ui.ChkNetworkSignIn.IsChecked = Test-WiredSignInEnabled $s
    $ui.TxtRadiusServerNames.Text = @($s.network.serverNames) -join '; '
    $ui.TxtRadiusRootThumbprint.Text = "$($s.network.trustedRootThumbprint)"
    Update-SettingsState
    Update-WiredWarning
}

function Update-SettingsState {
    # A password edit can leave every other field unchanged. Invalidate by
    # revision so late replies cannot restore a previous result.
    $script:shareTestRevision++
    $ui.TxtShareTest.Text = ''
    $ui.TxtShareWarning.Text = ''
    $ui.TxtSettingsProblem.Text = ''
    $share = [bool]$ui.TxtSharePath.Text.Trim()
    $sameAccount = $ui.TxtShareUser.Text.Trim() -eq $script:savedShare.ShareUser -and
        $ui.TxtSharePath.Text.Trim().TrimEnd('\') -eq "$($script:savedShare.SharePath)".TrimEnd('\')
    $script:sharePwSaved = $sameAccount -and $script:savedShare.PasswordSaved
    $ui.PnlShareAccount.IsEnabled = $share
    $ui.PnlShareAccount.Opacity = if ($share) { 1 } else { 0.5 }
    $ui.TxtSharePwState.Text = if (-not $ui.TxtShareUser.Text.Trim()) { '' }
                               elseif ($ui.PwdShare.Password) { 'New password. Click Save to keep it.' }
                               elseif ($script:sharePwSaved) { 'Password saved.' }
                               elseif ($script:savedShare.PasswordOtherKey) { 'The saved password uses another key. Enter it again.' }
                               else { 'Enter the account password.' }
}

function Update-WiredWarning {
    $ui.TxtSettingsProblem.Text = ''
    $ui.TxtWiredWarning.Text = ''
    if (-not $ui.ChkNetworkSignIn.IsChecked) { return }
    try {
        $trust = Get-WiredSignInTrust -ServerNames ($ui.TxtRadiusServerNames.Text -split '[;,\s]+') -TrustedRootThumbprint $ui.TxtRadiusRootThumbprint.Text
        if (-not $trust) {
            $ui.TxtWiredWarning.Text = 'Server verification is off. A fake server could collect sign-in responses. Enter the RADIUS names and trusted root CA thumbprint.'
        }
    } catch { $ui.TxtWiredWarning.Text = $_.Exception.Message }
}

function Set-ShareTestText([string]$Text, [string]$Brush) {
    $ui.TxtShareTest.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $Brush)
    $ui.TxtShareTest.Text = $Text
}
$ui.TxtSharePath.Add_TextChanged({ Update-SettingsState })
$ui.PwdShare.Add_PasswordChanged({ Update-SettingsState })
$ui.TxtShareUser.Add_TextChanged({ Update-SettingsState })
$ui.ChkNetworkSignIn.Add_Checked({ Update-WiredWarning })
$ui.ChkNetworkSignIn.Add_Unchecked({ Update-WiredWarning })
$ui.TxtRadiusServerNames.Add_TextChanged({ Update-WiredWarning })
$ui.TxtRadiusRootThumbprint.Add_TextChanged({ Update-WiredWarning })

$ui.BtnShareTest.Add_Click({ Invoke-Safely {
    $target = $ui.TxtSharePath.Text.Trim()
    if (-not (Get-UncRoot $target)) { Set-ShareTestText 'Type a share like \\SERVER01\Deploy first.' 'ErrorBrush'; return }
    $user = $ui.TxtShareUser.Text.Trim()
    $pw = $ui.PwdShare.Password
    $problems = @(Get-DeploySettingsProblems -SharePath $target -ShareUser $user -PasswordSaved $script:sharePwSaved -NewPassword $pw)
    if ($problems) { Set-ShareTestText $problems[0] 'ErrorBrush'; return }
    $ui.TxtShareWarning.Text = ''
    Set-ShareTestText 'Checking the share and permissions...' 'MutedBrush'
    $ui.BtnShareTest.IsEnabled = $false
    $context = @{ Root = $script:root; Revision = $script:shareTestRevision }
    try {
        $null = Start-ConsoleCall -Arguments @((Join-Path $script:consoleDir 'ConsoleData.psm1'), $target, $user, $pw, $script:root) -Context $context -TimeoutSeconds 60 -Work {
            param($module, $target, $user, $password, $root)
            Import-Module $module -DisableNameChecking -ErrorAction Stop
            if ($user -and -not $password) {
                $password = Get-SharePassword -ContentRoot $root -ExpectedShare $target -ExpectedUser $user
            }
            Test-ShareConnection -SharePath $target -User $user -Password $password
        } -Done {
            param($result, $context)
            $ui.BtnShareTest.IsEnabled = $true
            if ($context.Root -ne $script:root -or $context.Revision -ne $script:shareTestRevision) { return }
            $r = $result.Output | Select-Object -Last 1
            if ($result.Error) { Set-ShareTestText $result.Error 'ErrorBrush'; return }
            if (-not $r) { Set-ShareTestText 'Could not verify this connection.' 'ErrorBrush'; return }
            Set-ShareTestText $r.Message $(if (-not $r.Ok) { 'ErrorBrush' } elseif ($r.Warning -or -not $r.AccountTested) { 'TextBrush' } else { 'SuccessBrush' })
            $ui.TxtShareWarning.Text = "$($r.Warning)"
        }
    } catch {
        $ui.BtnShareTest.IsEnabled = $true
        Set-ShareTestText 'Could not start the connection test.' 'ErrorBrush'
    }
} })

$ui.BtnSettingsSave.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $problems = @(Get-DeploySettingsProblems -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -PasswordSaved $script:sharePwSaved -NewPassword $ui.PwdShare.Password | Where-Object { $_ })
    if ($problems) { $ui.TxtSettingsProblem.Text = $problems[0]; return }
    $ui.TxtSettingsProblem.Text = ''
    $network = $null
    if ($ui.ChkNetworkSignIn.IsChecked) {
        if (-not $ui.TxtSharePath.Text.Trim() -or -not $ui.TxtShareUser.Text.Trim()) {
            $ui.ExpSettingsShare.IsExpanded = $true
            $ui.TxtSettingsProblem.Text = 'Wired sign-in needs a content share and account. Enter both or turn off 802.1X.'
            return
        }
        $names = @($ui.TxtRadiusServerNames.Text -split '[;,\s]+')
        try { $trust = Get-WiredSignInTrust -ServerNames $names -TrustedRootThumbprint $ui.TxtRadiusRootThumbprint.Text }
        catch {
            $ui.TxtSettingsProblem.Text = $_.Exception.Message
            $ui.ExpSettingsShare.IsExpanded = $true
            return
        }
        if (-not $trust) {
            $ui.ExpSettingsShare.IsExpanded = $true
            if ($script:selfTest) { Write-SelfTestLine 'ASKED: unverified wired sign-in'; return }
            $question = 'WinPE cannot verify the RADIUS server. A fake server could collect sign-in responses. Save with server verification off?'
            if ([Windows.MessageBox]::Show($window, $question, 'Wired sign-in', 'YesNo', 'Warning', 'No') -ne 'Yes') { return }
        }
        $network = [pscustomobject]@{ signIn = $true; serverNames = @(if ($trust) { $trust.ServerNames }); trustedRootThumbprint = $(if ($trust) { $trust.TrustedRootThumbprint } else { '' }) }
    }
    $options = @{ Network = $network }
    $r = Save-DeploySettingsPage -ContentRoot $script:root -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -NewPassword $ui.PwdShare.Password -Options $options

    # The Computers tab uses this account and share: show the change there too.
    Update-Answers; Update-Settings; Update-Dashboard; Update-Computers
    $script:settingsChangedCache = $null
    Update-StaleStickNote
    if ($r.MediaOutOfDate) { $ui.TxtSettingsProblem.Text = 'Open Media to update existing USB sticks.' }
} })

