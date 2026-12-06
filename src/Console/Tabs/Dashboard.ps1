# Dashboard tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

# The count boxes filter the list (PCs listed: all); History shows deployments removed or cleared from here.
foreach ($card in $ui.CardDashRunning, $ui.CardDashSucceeded, $ui.CardDashWarning, $ui.CardDashFailed, $ui.CardDashTotal) {
    $card.Add_MouseLeftButtonUp({ param($sender, $e) Invoke-Safely { $script:dashFilter = "$($sender.Tag)"; Update-Dashboard } })
}
$ui.BtnDashHistory.Add_Click({ Invoke-Safely { $script:dashFilter = 'History'; Update-Dashboard } })
$ui.BtnDashExport.Add_Click({ Invoke-Safely {
    # Every deployment, on the Dashboard and in History, to a CSV for Excel (its list separator: ; on a French PC).
    if (-not (Test-RootReady)) { return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $report = @(ConvertTo-DeploymentReportRows -Rows (@($live) + @($history)))
    if (-not $report) { Show-Error 'There is no deployment to export yet.'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'CSV file (*.csv)|*.csv'
    $dlg.FileName = 'Deployments-{0:yyyy-MM-dd}.csv' -f (Get-Date)
    if (-not $dlg.ShowDialog($window)) { return }
    $report | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -UseCulture -Encoding UTF8
    Set-Status "Exported $($report.Count) deployment(s) to $($dlg.FileName)"
} })

$ui.BtnNotifyWeeklyNow.Add_Click({ Invoke-Safely {
    # The weekly summary right now, with the boxes as they are (saved or not).
    if (-not (Test-RootReady)) { return }
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type a Teams webhook, or a mail server and who gets the mail, first.'; return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $summary = New-WeeklySummary -Rows (@($live) + @($history))
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $failed = @(Send-DeployNotice -Notify $n -Subject $summary.Subject -Body $summary.Body) } finally { $window.Cursor = $null }
    $ui.TxtNotifyTest.Text = if ($failed) { $failed -join ' ' } else { "Sent: $($summary.Subject)" }
} })

function Open-DashLog {
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.LogPath) { Show-Error 'This PC has not sent a log yet.'; return }
    Start-Process -FilePath notepad.exe -ArgumentList (ConvertTo-Arg $r.LogPath)
}

function Show-DashPcOnComputers {
    # The Computers tab has the answer file, the boot image and the confirmation: open the PC there.
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.ComputerName) { return }
    $name = "$($r.ComputerName)".ToUpperInvariant()
    $ui.Tabs.SelectedItem = $ui.TabComputers
    if (@($ui.GridAd.ItemsSource | Where-Object { "$($_.Name)" -eq $name })) { Select-AdRow $name; return }
    # Not listed yet: searched in the background, selected when the list shows.
    $ui.TxtAdName.Text = $name
    Search-AdComputers -Select $name
}

function Start-DashRetry {
    if (-not (Test-RootReady)) { return }
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or $r.PSObject.Properties['IsHistory']) { return }
    $apps = @(Get-FailedApps -Row $r)
    if (-not $apps) { Set-Status 'No application failed on this PC.'; return }
    $statusFolder = Get-DashboardFolder
    $agent = if ($r.Agent) { $r.Agent } else { Find-AgentCheckIn -CheckIns (Get-ConsoleAgentCheckIns) -Serial "$($r.Serial)" }
    if (-not $agent) { Show-Error "$($r.ComputerName) has no agent checking in. Install it from the Computers tab (Install agent), then try again."; return }
    if (-not $agent.Online) { Show-Error "$($r.ComputerName)'s agent last checked in $("$($agent.LastSeenText)".ToLowerInvariant()). Turn the PC on (and connect it to the network), then try again."; return }
    $appRoot = Join-Path $script:root 'Applications'
    $missing = @($apps | Where-Object { -not (Test-Path -LiteralPath (Join-Path $appRoot $_)) })
    if ($missing) { Show-Error "The application pack $($missing -join ', ') is not in $appRoot."; return }
    if (-not (Confirm-Action "Install $($apps -join ', ') again on $($r.ComputerName)?`n`nIts agent takes the job within a minute and installs in the background; whoever is signed in can keep working. The result shows here when it is done.")) { return }
    $key = Get-AgentSigningKey -ContentRoot $script:root
    if (-not $key) { Show-Error 'This content root has no agent key (config\secrets\agent-key.xml): the PCs would not trust the job.'; return }
    $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action installapps -Apps $apps -AppRoot $appRoot `
        -Message "IT is installing $($apps -join ', ') on this PC."
    $script:agentCache = $null
    Set-Status "Sent $($r.ComputerName) a job to install $($apps -join ', ') (job $($job.id.Substring(0, 8))). Agent job shows its progress under the list."
}
$ui.GridDash.Add_SelectionChanged({ Invoke-Safely { Update-DashboardDetail } })

function Remove-DashRow {
    $r = $ui.GridDash.SelectedItem
    if (-not $r) { Set-Status 'Select a PC first.'; return }
    if ($r.PSObject.Properties['IsHistory']) { Show-Error 'This deployment is already off the Dashboard.'; return }
    if ($r.State -eq 'Running' -and -not (Confirm-Action "$($r.ComputerName) ($($r.Serial)) is still deploying. Remove it from the dashboard anyway? It reappears at its next update.")) { return }
    Remove-DeploymentStatus -Rows @($r)
    Update-Dashboard
    Set-Status "Removed $($r.Serial) from the dashboard. History has its final log."
}
# Right-click a PC: Open log, Deploy history, Retry failed apps, Reimage..., Remove (also the Delete key). Each is greyed out when it
# does not apply to that PC.
$dashLive = { param($r) [bool]($r -and -not $r.PSObject.Properties['IsHistory']) }
[void](Add-RowMenu -DataGrid $ui.GridDash -Items @(
    @{ Header = 'Open log'; Click = { Open-DashLog }; When = { param($r) [bool]($r -and $r.LogPath) } }
    @{ Header = 'Deploy history'; Click = { Show-DashDeployHistory }; When = { param($r) [bool]($r -and ($r.Serial -or $r.ComputerName)) }
       ToolTip = 'Every deployment of this PC: date, result, answer file, image and time. The same window as Look up > Deploy history on the Computers tab.' }
    @{ Header = 'Retry failed apps'; Click = { Start-DashRetry }; Data = $dashLive
       ToolTip = 'Sends this PC''s agent a signed job to install again only the applications that failed, without reimaging. The PC must be on with its agent checking in.'
       When = { param($r, $live) $failed = @(if (& $live $r) { Get-FailedApps -Row $r }); [bool]($failed -and $r.State -notin 'Running', 'Stalled') }
       Text = { param($r, $live) $failed = @(if (& $live $r) { Get-FailedApps -Row $r }); if ($failed.Count -eq 1) { "Retry $($failed[0])" } else { 'Retry failed apps' } } }
    @{ Header = 'Reimage...'; Click = { Show-DashPcOnComputers }; Data = $dashLive
       ToolTip = 'Opens this PC on the Computers tab, where you choose the answer file and reimage it.'
       When = { param($r, $live) [bool]((& $live $r) -and $r.ComputerName -and $r.State -ne 'Running') } }
    @{ Separator = $true }
    @{ Header = 'Remove from the Dashboard'; Click = { Remove-DashRow }; Data = $dashLive; When = { param($r, $live) & $live $r } }
))
Add-RowDeleteKey -DataGrid $ui.GridDash -Action { Remove-DashRow }

$ui.BtnDashOpen.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $folder = Get-DashboardFolder
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Invoke-Item $folder
} })

# Live refresh while the Dashboard tab is open. Errors go to the status bar, not a dialog every 10 seconds.
$script:dashTimer = [Windows.Threading.DispatcherTimer]::new()
$script:dashTimer.Interval = [timespan]::FromSeconds(10)
$script:dashTick = 0
$script:dashTimer.Add_Tick({
    $script:dashTick++
    if ($ui.Tabs.SelectedItem -eq $ui.TabComputers -and -not ($script:dashTick % 3)) {
        try { Update-AdRowsLive } catch { Set-Status "Computers refresh failed: $($_.Exception.Message)" }
    }
    if ($ui.Tabs.SelectedItem -ne $ui.TabDashboard) {
        # On another tab: every 30 seconds, only look for PCs that finished or failed, to tell you.
        if ($script:dashTick % 3) { return }
        try { $f = Get-DashboardFolder; if ($f) { Show-DashboardNotices -Rows @(Get-DeploymentStatus -Folder $f) } } catch { }
        return
    }
    try { Update-Dashboard } catch { Set-Status "Dashboard refresh failed: $($_.Exception.Message)" }
})
$script:dashTimer.Start()
# Close to real time: every 3 seconds, while the Dashboard or Computers tab is open, a new check-in refreshes it.
$script:agentTimer = [Windows.Threading.DispatcherTimer]::new()
$script:agentTimer.Interval = [timespan]::FromSeconds(3)
$script:agentTimer.Add_Tick({
    $tab = $ui.Tabs.SelectedItem
    if ($tab -ne $ui.TabComputers -and $tab -ne $ui.TabDashboard) { return }
    try {
        if (-not (Test-AgentFolderChanged)) { return }
        if ($tab -eq $ui.TabComputers) { Update-AdRowsLive } else { Update-Dashboard }
    } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
})
$script:agentTimer.Start()
# The "Filter rows" boxes: narrow the grid as you type; the full list stays in the $script:rows* variable.
$ui.TxtFilterDrivers.Add_TextChanged({ Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers })
$ui.TxtFilterLibrary.Add_TextChanged({ Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary })
$ui.TxtFilterAd.Add_TextChanged({ Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd })
$ui.TxtFilterDash.Add_TextChanged({ Set-ListFilter -Grid $ui.GridDash -Rows $script:rowsDash -Box $ui.TxtFilterDash })

$ui.Tabs.Add_SelectionChanged({
    param($sender, $e)
    # SelectionChanged bubbles up from the grids and combo boxes inside the tabs; only react to tab switches.
    # Each tab reloads when it is opened (no Refresh buttons). The Driver Library keeps rows being edited until Save.
    if ($e.OriginalSource -eq $ui.Tabs -and (Test-ContentRoot $script:root)) {
        $tab = $ui.Tabs.SelectedItem
        try {
            if ($tab -eq $ui.TabDashboard) { Update-Dashboard }
            elseif ($tab -eq $ui.TabImages) { Update-Images }
            elseif ($tab -eq $ui.TabAnswers) { Update-Answers }
            elseif ($tab -eq $ui.TabLibrary) { Update-Library }
            elseif ($tab -eq $ui.TabDrivers -and -not $script:driversEdited) { Update-Drivers }
        } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabMedia) {
        # No Refresh or Check again buttons: the sticks and the ADK are looked at each time the tab opens.
        try { Update-UsbDisks; Update-AdkStatus | Out-Null } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabComputers -and -not $script:adAutoTried) {
        # Once per console session, after the tab has painted.
        $script:adAutoTried = $true
        # Priority first: BeginInvoke(action, 'Background') passes 'Background' as an argument to the action, which
        # takes none, and WPF then stops the console with 'Parameter count mismatch'.
        [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{
            try { Invoke-AdAutoConnect } catch { Set-Status "Could not connect to Active Directory by itself: $($_.Exception.Message)" }
        })
    }
})
# An error in a timer or a queued UI callback (not a button, which runs through Invoke-Safely) would otherwise
# stop the whole console at ShowDialog: log it in full, show one line, and keep the console open.
$window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $rec = [Management.Automation.ErrorRecord]::new($e.Exception, 'ConsoleUnhandled', 'NotSpecified', $null)
    $log = Write-ConsoleErrorLog $rec
    $e.Handled = $true
    try { Show-Error "$($e.Exception.Message) (details in $log)" } catch { }
})
# Progress windows hide instead of closing while their work runs; when the console closes, they close with it.
$window.Add_Closing({ $script:ConsoleClosing = $true })
$window.Add_Closed({ Close-ProgressHub })
$window.Add_Closed({ if ($script:dashNotifyIcon) { try { $script:dashNotifyIcon.Visible = $false; $script:dashNotifyIcon.Dispose() } catch { } } })
$window.Add_Closed({ $script:dashTimer.Stop(); $script:agentTimer.Stop(); $script:scanTimer.Stop(); $script:stickTimer.Stop(); Stop-AdOnlineCheck; Stop-AdSearch })

# A stick can be plugged in at any time: look every 5 seconds (DriveInfo only, no disk queries).
$script:stickTimer = [Windows.Threading.DispatcherTimer]::new()
$script:stickTimer.Interval = [timespan]::FromSeconds(5)
$script:usbKey = Get-RemovableDriveKey
$script:stickTimer.Add_Tick({ try {
    Update-StickButton
    $k = Get-RemovableDriveKey
    if ($k -ne $script:usbKey) { $script:usbKey = $k; Update-UsbDisks }
} catch { $script:stickTimer.Stop(); Set-Status "USB stick version check failed: $($_.Exception.Message)" } })
$script:stickTimer.Start()
