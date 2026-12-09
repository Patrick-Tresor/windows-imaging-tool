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
    $c = if ($s.PSObject.Properties['checks'] -and $s.checks) { $s.checks } else { [pscustomobject]@{} }
    $get = { param($name, $default) if ($c.PSObject.Properties[$name] -and "$($c.$name)" -ne '') { $c.$name } else { $default } }
    $ui.TxtCheckIgnore.Text = @(& $get 'ignoreDevices' @()) -join '; '
    $ui.TxtAdServer.Text = "$((Get-AdSettings).server)"
    $max = if ($s.PSObject.Properties['share'] -and $s.share -and $s.share.PSObject.Properties['maxDeploysAtOnce']) { [int]"$($s.share.maxDeploysAtOnce)" } else { 0 }
    $ui.TxtMaxAtOnce.Text = if ($max -gt 0) { "$max" } else { '' }
    $ui.ChkNetworkSignIn.IsChecked = Test-WiredSignInEnabled $s
    $ui.TxtRadiusServerNames.Text = @($s.network.serverNames) -join '; '
    $ui.TxtRadiusRootThumbprint.Text = "$($s.network.trustedRootThumbprint)"
    $keep = [int]$s.versionsToKeep
    $ui.TxtVersionsToKeep.Text = if ($keep -gt 0) { "$keep" } else { '' }
    # 5. Message when a deploy ends.
    $n = if ($s.PSObject.Properties['notify'] -and $s.notify) { $s.notify } else { [pscustomobject]@{} }
    $nget = { param($k) if ($n.PSObject.Properties[$k] -and $null -ne $n.$k) { "$($n.$k)" } else { '' } }
    $ui.CmbNotifyOnly.SelectedIndex = if ((& $nget 'only') -eq 'all') { 1 } else { 0 }
    $ui.TxtNotifyTeams.Text = & $nget 'teamsWebhook'
    $ui.TxtNotifyTo.Text = & $nget 'to'
    $port = & $nget 'smtpPort'
    $ui.TxtNotifySmtp.Text = (& $nget 'smtpServer') + $(if ((& $nget 'smtpServer') -and $port -and $port -ne '25') { ":$port" } else { '' })
    $ui.TxtNotifyFrom.Text = & $nget 'from'
    $ui.TxtNotifyTest.Text = ''
    # One setting for every deploy-ended message (Patrick, 2026-12-06): Teams/mail when deploy-settings has a
    # "notify"; otherwise this PC's notices, unless console.json says "off".
    $ui.CmbNotifyWhere.SelectedIndex = if ($s.PSObject.Properties['notify'] -and $s.notify) { 1 } elseif ($script:deployNoticesOff) { 2 } else { 0 }
    Update-NotifyWhere
    Update-SettingsState
}

function Get-NotifyWhere { "$($ui.CmbNotifyWhere.SelectedItem.Tag)" }

function Update-NotifyWhere {
    # The Teams and mail boxes and the test button only show for "in Teams or by mail".
    $ui.GrdNotifyRemote.Visibility = if ((Get-NotifyWhere) -eq 'all') { 'Visible' } else { 'Collapsed' }
}

function Get-NotifyPage {
    # The page's message boxes as deploy-settings "notify" (ConvertTo-NotifySettings): Settings and Problems. Nothing
    # unless Tell me is "in Teams or by mail": Save then drops "notify".
    if ((Get-NotifyWhere) -ne 'all') { return [pscustomobject]@{ Settings = $null; Problems = @() } }
    ConvertTo-NotifySettings -Only "$($ui.CmbNotifyOnly.SelectedItem.Tag)" -TeamsUrl $ui.TxtNotifyTeams.Text -To $ui.TxtNotifyTo.Text `
        -SmtpServer $ui.TxtNotifySmtp.Text -From $ui.TxtNotifyFrom.Text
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
    $maxText = $ui.TxtMaxAtOnce.Text.Trim()
    $maxAtOnce = 0
    if ($maxText -and (-not [int]::TryParse($maxText, [ref]$maxAtOnce) -or $maxAtOnce -lt 1 -or $maxAtOnce -gt 500)) {
        $ui.TxtSettingsProblem.Text = 'PCs at once must be a number from 1 to 500, or empty for no limit.'; Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"; return
    }
    $keepText = $ui.TxtVersionsToKeep.Text.Trim()
    $keep = 0
    if ($keepText -and (-not [int]::TryParse($keepText, [ref]$keep) -or $keep -lt 0)) {
        $ui.TxtSettingsProblem.Text = 'Versions to keep must be a whole number of 0 or more, or empty to keep them all.'; Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"; return
    }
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
            $ui.ExpSettingsMore.IsExpanded = $true
            Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"
            return
        }
        # Both boxes blank: sign in without checking the server (Get-WiredSignInTrust gives $null).
        $network = [pscustomobject]@{ signIn = $true; serverNames = @(if ($trust) { $trust.ServerNames }); trustedRootThumbprint = $(if ($trust) { $trust.TrustedRootThumbprint } else { '' }) }
    }
    $options = @{
        MaxAtOnce = $maxAtOnce
        VersionsToKeep = $keep
        Network = $network
        IgnoreDevices = @($ui.TxtCheckIgnore.Text -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        Notify = $notifyPage.Settings
    }
    $r = Save-DeploySettingsPage -ContentRoot $script:root -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -NewPassword $ui.PwdShare.Password -Options $options

    $script:deployNoticesOff = (Get-NotifyWhere) -eq 'off'
    $c = Get-ConsoleConfig
    $c | Add-Member -NotePropertyName deployNotices -NotePropertyValue $(if ($script:deployNoticesOff) { 'off' } else { 'on' }) -Force
    if (-not $c.activeDirectory) { $c | Add-Member -NotePropertyName activeDirectory -NotePropertyValue ([pscustomobject]@{}) -Force }
    $c.activeDirectory | Add-Member -NotePropertyName server -NotePropertyValue $ui.TxtAdServer.Text.Trim() -Force
    Save-ConsoleConfig $c
    # The Computers tab uses this account and share: show the change there too.
    Update-Answers; Update-Settings; Update-Computers; Update-Dashboard
    $script:settingsChangedCache = $null
    Update-StickButton
    Set-Status $(if ($r.MediaOutOfDate) { 'Deploy settings saved. Open Media to update existing USB sticks. Reimage refreshes the network boot image automatically.' } else { 'Deploy settings saved' })
} })

$ui.CmbNotifyWhere.Add_SelectionChanged({ Invoke-Safely { Update-NotifyWhere } })

$ui.BtnNotifyTest.Add_Click({ Invoke-Safely {
    # Sends a sample from this PC, the same way the PCs will (Send-DeployNotice). The PCs send through the same
    # relay, so it must also accept mail from them.
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type a Teams webhook, or a mail server and who gets the mail, first.'; return }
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
