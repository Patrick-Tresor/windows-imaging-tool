# Settings tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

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
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $window.Dispatcher.Invoke([action]{}, 'Background')   # let the line paint before net use blocks
        $r = Test-ShareConnection -SharePath $target -User $user -Password $pw
    } finally { $window.Cursor = $null; $pw = $null }
    Set-ShareTestText $r.Message $(if ($r.Ok) { 'SuccessBrush' } else { 'ErrorBrush' })
    Set-Status $(if ($r.Ok) { 'Share connection works' } else { 'Share connection failed' })
} })

$ui.BtnScanTipOpen.Add_Click({ Invoke-Safely { Start-Process 'windowsdefender://threatsettings' } })
$ui.BtnScanTipCopy.Add_Click({ Invoke-Safely {
    $tip = Get-ScanExclusionTip -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root } else { '' })
    if ($tip) { [Windows.Clipboard]::SetText(($tip.Folders -join [Environment]::NewLine)); Set-Status 'Folders copied: paste each one in Windows Security, Add an exclusion, Folder.' }
} })
$ui.BtnScanTipDone.Add_Click({ Invoke-Safely {
    $c = Get-ConsoleConfig
    $tip = Get-ScanExclusionTip -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root } else { '' }) -Config $c
    $hide = @(@(if ($c.PSObject.Properties['scanTipDismissed']) { @($c.scanTipDismissed) }) + @(if ($tip) { $tip.Folders }) | Where-Object { $_ } | Select-Object -Unique)
    $c | Add-Member -NotePropertyName scanTipDismissed -NotePropertyValue $hide -Force
    Save-ConsoleConfig $c
    Update-ScanTip
} })


$ui.BtnSettingsSave.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $notifyPage = Get-NotifyPage
    $maxText = $ui.TxtMaxAtOnce.Text.Trim()
    $maxAtOnce = 0
    if ($maxText -and (-not [int]::TryParse($maxText, [ref]$maxAtOnce) -or $maxAtOnce -lt 1 -or $maxAtOnce -gt 500)) {
        $ui.TxtSettingsProblem.Text = 'PCs at once must be a number from 1 to 500, or empty for no limit.'; Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"; return
    }
    $problems = @(@(Get-DeploySettingsProblems -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -PasswordSaved $script:sharePwSaved -NewPassword $ui.PwdShare.Password) + @($notifyPage.Problems) | Where-Object { $_ })
    if ($problems) { $ui.TxtSettingsProblem.Text = $problems[0]; Set-Status "Not saved: $($problems[0])"; return }
    $ui.TxtSettingsProblem.Text = ''
    $r = Save-DeploySettingsPage -ContentRoot $script:root -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -NewPassword $ui.PwdShare.Password
    $s = Get-DeploySettings -ContentRoot $script:root
    $checks = [pscustomobject]@{
        enabled       = $true
        ignoreDevices = @($ui.TxtCheckIgnore.Text -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    if ($s.PSObject.Properties['checks']) { $s.checks = $checks } else { $s | Add-Member -NotePropertyName checks -NotePropertyValue $checks }
    # PCs at once: share.maxDeploysAtOnce, read by WinPE (Get-MaxDeploysAtOnce).
    if ($s.PSObject.Properties['share'] -and $s.share) {
        $oldMax = if ($s.share.PSObject.Properties['maxDeploysAtOnce']) { [int]"$($s.share.maxDeploysAtOnce)" } else { 0 }
        $s.share.PSObject.Properties.Remove('maxDeploysAtOnce')
        if ($maxAtOnce -gt 0) { $s.share | Add-Member -NotePropertyName maxDeploysAtOnce -NotePropertyValue $maxAtOnce }
        if ($oldMax -ne $maxAtOnce) { $r.MediaOutOfDate = $true }
    }
    # The HTTP content service was removed (Patrick, 2026-12-06): an old contentService entry goes on the next Save.
    if ($s.PSObject.Properties['contentService']) { $s.PSObject.Properties.Remove('contentService'); $r.MediaOutOfDate = $true }
    # Wired network sign-in (802.1X) in WinPE: network.signIn, read by Find-ContentRoot.
    $signIn = [bool]$ui.ChkNetworkSignIn.IsChecked
    if ($signIn -ne (Test-WiredSignInEnabled $s)) { $r.MediaOutOfDate = $true }
    $s.PSObject.Properties.Remove('network')
    if ($signIn) { $s | Add-Member -NotePropertyName network -NotePropertyValue ([pscustomobject]@{ signIn = $true }) }
    # Tell me: this PC's notices are a console.json choice (each console PC decides for itself).
    $script:deployNoticesOff = (Get-NotifyWhere) -eq 'off'
    $c = Get-ConsoleConfig
    $c | Add-Member -NotePropertyName deployNotices -NotePropertyValue $(if ($script:deployNoticesOff) { 'off' } else { 'on' }) -Force
    Save-ConsoleConfig $c
    $notifyBefore = if ($s.PSObject.Properties['notify']) { $s.notify | ConvertTo-Json -Compress } else { '' }
    $s.PSObject.Properties.Remove('notify')
    if ($notifyPage.Settings) { $s | Add-Member -NotePropertyName notify -NotePropertyValue $notifyPage.Settings }
    $notifyChanged = $notifyBefore -ne $(if ($notifyPage.Settings) { $notifyPage.Settings | ConvertTo-Json -Compress } else { '' })
    if ($notifyChanged) { $r.MediaOutOfDate = $true }
    Save-DeploySettings -ContentRoot $script:root -Settings $s
    # The weekly summary: a scheduled task on this PC (Send-WeeklySummary.ps1), only when a message is set up.
    $weekly = [bool]$ui.ChkNotifyWeekly.IsChecked -and [bool]$notifyPage.Settings
    if ($weekly -ne (Test-WeeklySummaryTask)) {
        try { Set-WeeklySummaryTask -Enable:$weekly -ScriptPath (Join-Path $script:consoleDir 'Send-WeeklySummary.ps1') -ContentRoot $script:root }
        catch { Show-Error "The weekly summary task could not be $(if ($weekly) { 'created' } else { 'removed' }): $($_.Exception.Message)" }
    }
    Update-MediaKind   # the Media tab names the share a WinPE-only stick loads from
    # The domain controller is this console's own (console.json). The Computers tab's next Search uses this account
    # and domain controller.
    Save-AdSettings -Server $ui.TxtAdServer.Text
    # The Computers tab uses this account and share: show the change there too.
    Update-Answers; Update-Settings; Update-Computers; Update-Dashboard
    $null = Get-SettingsChangedAt -Fresh
    Update-StickButton
    Set-Status $(if ($r.MediaOutOfDate) { 'Deploy settings saved. WinPE reads them from the boot image: a stick built before now turns the Media tab''s Check / Update the stick button blue when it is plugged in (Reimage rebuilds the network boot image by itself).' } else { 'Deploy settings saved' })
} })

$ui.CmbNotifyWhere.Add_SelectionChanged({ Invoke-Safely { Update-NotifyWhere } })

$ui.BtnNotifyTest.Add_Click({ Invoke-Safely {
    # Sends a sample from this PC, the same way the PCs will (Send-DeployNotice). The PCs send through the same
    # relay, so it must also accept mail from them.
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type a Teams webhook, or a mail server and who gets the mail, first.'; return }
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $failed = @(Send-DeployNotice -Notify $n -Subject "$env:COMPUTERNAME - Test message from the imaging console" `
            -Body "Each PC sends a message like this when its deployment ends.$([Environment]::NewLine)Sent for: $(if ($n.Only -eq 'all') { 'every deploy' } else { 'problems only' })")
    } finally { $window.Cursor = $null }
    $ui.TxtNotifyTest.Text = if ($failed) { $failed -join ' ' } else { 'Sent. Check Teams or the mailbox. Click Save to keep it.' }
} })
