# Settings tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Settings {
    if (-not (Test-ContentRoot $script:root)) { return }
    $s = Get-DeploySettings -ContentRoot $script:root
    $v = Get-DeploySettingsView -ContentRoot $script:root -Settings $s
    $ui.TxtSharePath.Text = $v.SharePath
    $ui.TxtShareUser.Text = $v.ShareUser
    $ui.PwdShare.Password = ''
    $script:sharePwSaved = $v.PasswordSaved
    $script:sharePwOtherKey = $v.PasswordOtherKey
    $ui.TxtShareTest.Text = ''
    $ui.TxtSettingsProblem.Text = ''
    $ui.ChkNetworkSignIn.IsChecked = Test-WiredSignInEnabled $s
    $ui.TxtRadiusServerNames.Text = @($s.network.serverNames) -join '; '
    $ui.TxtRadiusRootThumbprint.Text = "$($s.network.trustedRootThumbprint)"
    # Message when a deploy fails: the Teams webhook (this PC's notification is always on).
    $ui.TxtNotifyTeams.Text = if ($s.PSObject.Properties['notify'] -and $s.notify -and $s.notify.PSObject.Properties['teamsWebhook']) { "$($s.notify.teamsWebhook)" } else { '' }
    $ui.TxtNotifyTest.Text = ''
    Update-SettingsState
}

function Get-NotifyPage {
    # The Teams box as deploy-settings "notify" (ConvertTo-NotifySettings): Settings and Problems. Empty: Save drops "notify".
    ConvertTo-NotifySettings -TeamsUrl $ui.TxtNotifyTeams.Text
}

function Update-SettingsState {
    # Greys out the account without a share, and says whether the share password is saved.
    $share = [bool]$ui.TxtSharePath.Text.Trim()
    $ui.PnlShareAccount.IsEnabled = $share
    $ui.PnlShareAccount.Opacity = if ($share) { 1 } else { 0.5 }
    $ui.TxtSharePwState.Text = if ($ui.PwdShare.Password) { 'New password, saved when you click Save.' }
                               elseif ($script:sharePwSaved) { 'Password saved.' }
                               elseif ($script:sharePwOtherKey) { 'Saved with the old content root''s key: type it again and Save.' }
                               elseif ($ui.TxtShareUser.Text.Trim()) { 'No password saved yet.' }
                               else { '' }
    # No gap right of the password box when there is nothing to say, so it lines up with the boxes above it.
    $ui.TxtSharePwState.Margin = [Windows.Thickness]::new($(if ($ui.TxtSharePwState.Text) { 10 } else { 0 }), 0, 0, 0)
}

function Set-ShareTestText([string]$Text, [string]$Brush) {
    $ui.TxtShareTest.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $Brush)
    $ui.TxtShareTest.Text = $Text
}
$ui.TxtSharePath.Add_TextChanged({ Update-SettingsState })
$ui.PwdShare.Add_PasswordChanged({ Update-SettingsState })
$ui.TxtShareUser.Add_TextChanged({ Update-SettingsState })

$ui.BtnShareTest.Add_Click({ Invoke-Safely {
    $target = $ui.TxtSharePath.Text.Trim()
    if (-not (Get-UncRoot $target)) { Set-ShareTestText 'Type a share like \\SERVER01\Deploy first.' 'ErrorBrush'; return }
    $user = $ui.TxtShareUser.Text.Trim()
    $pw = $ui.PwdShare.Password
    if ($user -and -not $pw -and $script:sharePwSaved) { $pw = Get-SharePassword -ContentRoot $script:root }
    Set-ShareTestText "Connecting to $target..." 'MutedBrush'
    $ui.BtnShareTest.IsEnabled = $false
    $context = @{ Root = $script:root; Target = $target }
    $null = Start-ConsoleCall -Arguments @((Join-Path $script:consoleDir 'ConsoleData.psm1'), $target, $user, $pw) -Context $context -Work {
        param($module, $target, $user, $password)
        Import-Module $module -DisableNameChecking -ErrorAction Stop
        Test-ShareConnection -SharePath $target -User $user -Password $password
    } -Done {
        param($result, $context)
        $ui.BtnShareTest.IsEnabled = $true
        if ($context.Root -ne $script:root -or $context.Target -ne $ui.TxtSharePath.Text.Trim()) { return }
        $r = $result.Output | Select-Object -Last 1
        if ($result.Error) { Set-ShareTestText $result.Error 'ErrorBrush'; return }
        Set-ShareTestText $r.Message $(if ($r.Ok) { 'SuccessBrush' } else { 'ErrorBrush' })
        Set-Status $(if ($r.Ok) { 'Share connection works' } else { 'Share connection failed' })
    }
} })

$ui.BtnSettingsSave.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $notifyPage = Get-NotifyPage
    $problems = @(@(Get-DeploySettingsProblems -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -PasswordSaved $script:sharePwSaved -NewPassword $ui.PwdShare.Password) + @($notifyPage.Problems) | Where-Object { $_ })
    if ($problems) { $ui.TxtSettingsProblem.Text = $problems[0]; Set-Status "Not saved: $($problems[0])"; return }
    $ui.TxtSettingsProblem.Text = ''
    $network = $null
    if ($ui.ChkNetworkSignIn.IsChecked) {
        $names = @($ui.TxtRadiusServerNames.Text -split '[;,\s]+')
        try { $trust = Get-WiredSignInTrust -ServerNames $names -TrustedRootThumbprint $ui.TxtRadiusRootThumbprint.Text }
        catch {
            $ui.TxtSettingsProblem.Text = $_.Exception.Message
            $ui.ExpSettingsShare.IsExpanded = $true
            Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"
            return
        }
        # Both boxes blank: sign in without checking the server (Get-WiredSignInTrust gives $null).
        $network = [pscustomobject]@{ signIn = $true; serverNames = @(if ($trust) { $trust.ServerNames }); trustedRootThumbprint = $(if ($trust) { $trust.TrustedRootThumbprint } else { '' }) }
    }
    $options = @{
        Network = $network
        Notify = $notifyPage.Settings
    }
    $r = Save-DeploySettingsPage -ContentRoot $script:root -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -NewPassword $ui.PwdShare.Password -Options $options

    # The Computers tab uses this account and share: show the change there too.
    Update-Answers; Update-Settings; Update-Computers; Update-Dashboard
    $script:settingsChangedCache = $null
    Update-StickButton
    Set-Status $(if ($r.MediaOutOfDate) { 'Deploy settings saved. Open Media to update existing USB sticks. Reimage refreshes the network boot image automatically.' } else { 'Deploy settings saved' })
} })

$ui.BtnNotifyTest.Add_Click({ Invoke-Safely {
    # Sends a sample from this PC, the same way the PCs will (Send-DeployNotice).
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type the Teams webhook first.'; return }
    $ui.BtnNotifyTest.IsEnabled = $false
    $ui.TxtNotifyTest.Text = 'Sending a test...'
    $null = Start-ConsoleCall -Arguments @((Join-Path $srcDir 'DeployStatus.psm1'), $n, $env:COMPUTERNAME) -Context $script:root -Work {
        param($module, $settings, $computer)
        Import-Module $module -DisableNameChecking -ErrorAction Stop
        Send-DeployNotice -Notify $settings -Subject "$computer - Test message from the imaging console" -Body 'This is a test deployment notification.'
    } -Done {
        param($result, $root)
        $ui.BtnNotifyTest.IsEnabled = $true
        if ($root -ne $script:root) { return }
        $ui.TxtNotifyTest.Text = if ($result.Error) { $result.Error }
            elseif ($result.Output) { $result.Output -join '; ' }
            else { 'Test sent. Use Save to keep this configuration.' }
    }
} })
