# Dashboard tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Get-DashboardFolder {
    if (-not (Test-ContentRoot $script:root)) { return $null }
    Get-StatusFolder -ContentRoot $script:root -Settings (Get-DeploySettings -ContentRoot $script:root)
}

function Import-StickDashboard([string]$Folder) {
    # PCs deployed from a USB stick with no network folder to report to left their status on the stick: move it into
    # the dashboard whenever a DEPLOY stick is plugged into this PC. Never fails the refresh.
    $n = 0
    foreach ($stick in Get-DeployStickRoots) {
        try { $n += Import-StickDeployStatus -StickRoot $stick -Folder $Folder -LogFolder (Join-Path $script:root 'Logs') }
        catch { Set-Status "Could not read the deployments on the USB stick $stick : $($_.Exception.Message)" }
    }
    if ($n) {
        Set-Status "Added $n deployment(s) from the USB stick to the dashboard"
    }
}

$script:dashFilter = 'All'
$script:dashboardLive = @()
$script:dashboardHistory = @()
$script:deploymentStatusCache = @{}
$script:dashReselecting = $false

function Get-ConsoleDeploymentRows {
    param([switch]$Housekeeping)
    $folder = Get-DashboardFolder
    if ($folder -and $Housekeeping) { Import-StickDashboard $folder }
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder -Cache $script:deploymentStatusCache })
    if ($Housekeeping) {
        $expired = @(Get-ExpiredDeployments -Rows $live)
        if ($expired) { Remove-DeploymentStatus -Rows $expired; $live = @($live | Where-Object { $expired -notcontains $_ }) }
    }
    $history = @(if (Test-ContentRoot $script:root) {
        Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile)
    })
    [pscustomobject]@{ Live = $live; History = $history }
}
function Update-Dashboard {
    try { $data = Get-ConsoleDeploymentRows -Housekeeping }
    catch {
        $ui.TxtDashRefresh.Text = 'Refresh failed'
        $ui.TxtDashRefresh.ToolTip = $_.Exception.Message
        throw
    }
    $script:dashboardLive = $data.Live
    $script:dashboardHistory = $data.History
    $ui.TxtDashRefresh.Text = if ($script:root) { 'Updated {0:HH:mm:ss}' -f (Get-Date) } else { '' }
    $ui.TxtDashRefresh.ToolTip = $null
    $sum = Get-DeploymentSummary -Rows $data.Live
    $counts = @{ Running = $sum.Running; Succeeded = $sum.Succeeded; Warning = $sum.Warning; Attention = $sum.Failed
        All = $sum.Total; History = $data.History.Count }
    foreach ($item in $ui.LstDashStatus.Items) {
        [Windows.Automation.AutomationProperties]::SetItemStatus($item, [string]$counts[[string]$item.Tag])
    }
    Show-DashboardNotices -Rows $data.Live

    # One Last seen: the agent's last check-in (by serial) when it is newer than the deployment's last report,
    # otherwise that report; and the address the agent has now.
    $checkIns = Get-ConsoleAgentCheckIns
    Send-AgentUpdates $checkIns
    Update-DashboardAgentRows @($checkIns)
}

function Update-DashboardAgentRows([object[]]$CheckIns) {
    # Agents gone quiet for over a day: a reimage or an app install would not reach those PCs.
    $silent = @(Get-SilentAgents -CheckIns @($checkIns))
    $ui.TxtDashAgents.Text = if ($silent) {
        $names = @($silent | Select-Object -First 6 | ForEach-Object { "$($_.computerName) ($("$($_.LastSeenText)".ToLowerInvariant()))" })
        "$($silent.Count) agent(s) have not checked in for over a day: $($names -join ', ')$(if ($silent.Count -gt 6) { ', ...' }). The PC is off or its agent stopped."
    } else { '' }
    $ui.TxtDashAgents.Visibility = if ($silent) { 'Visible' } else { 'Collapsed' }
    $index = Get-AgentCheckInIndex -CheckIns @($checkIns)
    foreach ($r in @($script:dashboardLive) + @($script:dashboardHistory)) {
        $a = if ($r.Serial) { Find-AgentCheckIn -Index $index -Serial "$($r.Serial)" } else { $null }
        $seen = if ($a -and $a.LastSeen -and (-not $r.Updated -or $a.LastSeen -gt $r.Updated)) { $a.LastSeenText }
                elseif ($r.Updated) { Format-AgentLastSeen -LastSeen $r.Updated } else { '' }
        $r | Add-Member -NotePropertyName LastSeenText -NotePropertyValue $seen -Force
        if (-not $r.PSObject.Properties['ReportedIpAddress']) { $r | Add-Member -NotePropertyName ReportedIpAddress -NotePropertyValue "$($r.IpAddress)" }
        $address = if ($a -and $a.Online -and $a.ipAddress) { "$($a.ipAddress)" } else { $r.ReportedIpAddress }
        $r | Add-Member -NotePropertyName IpAddress -NotePropertyValue $address -Force
        $r | Add-Member -NotePropertyName Agent -NotePropertyValue $a -Force
        # The Status column: the step while it deploys, the state once it ends; the tooltip has both and the percent.
        $step = "$(if ($r.PSObject.Properties['Step']) { $r.Step })"
        $text = switch ("$($r.State)") { 'Running' { $step } 'Stalled' { "Stalled: $step" } default { "$($r.State)" } }
        $r | Add-Member -NotePropertyName StatusText -NotePropertyValue $text -Force
        $r | Add-Member -NotePropertyName StatusTip -NotePropertyValue ("$($r.State): $step ($($r.Percent) %)".Replace(':  (', ': (')) -Force
        $r | Add-Member -NotePropertyName ProgressValue -NotePropertyValue ([double]$r.Percent) -Force
    }

    Show-DashboardRows
}

function Show-DashboardRows {
    $selectedId = if ($script:dashFocusId) { $script:dashFocusId } else { $ui.GridDash.SelectedItem.Id }
    $rows = $script:dashboardLive
    if ($script:dashFilter -eq 'History') { $rows = $script:dashboardHistory }
    else {
        $states = @(Get-DashboardFilterStates $script:dashFilter)
        if ($states) { $rows = @($rows | Where-Object State -in $states) }
    }
    $script:rowsDash = @($rows)
    $script:dashReselecting = $true
    try {
        Set-ListFilter -Grid $ui.GridDash -Rows $script:rowsDash -Box $ui.TxtFilterDash
        if ($selectedId) { $ui.GridDash.SelectedItem = $ui.GridDash.ItemsSource | Where-Object Id -eq $selectedId | Select-Object -First 1 }
        if ($script:dashFocusId -and $ui.GridDash.SelectedItem) {
            $script:dashFocusId = $null
            $ui.GridDash.ScrollIntoView($ui.GridDash.SelectedItem)
        }
    } finally { $script:dashReselecting = $false }
    $hasSearch = -not [string]::IsNullOrWhiteSpace($ui.TxtFilterDash.Text)
    $ui.BtnDashClearSearch.Visibility = if ($hasSearch) { 'Visible' } else { 'Collapsed' }
    $ui.TxtDashEmpty.Text = if ($hasSearch -and $script:rowsDash.Count) { 'No matches. Clear the search or try another term.' }
        elseif ($script:dashFilter -eq 'History') { 'No archived deployments yet.' }
        elseif ($script:dashFilter -ne 'All') { 'No deployments with this status.' }
        elseif (-not $script:root) { 'Choose a content root to see deployments.' }
        else { 'No deployments have reported yet.' }
    $ui.BrdDashEmpty.Visibility = if ($ui.GridDash.Items.Count) { 'Collapsed' } else { 'Visible' }
    Update-DashboardDetail
}

function Get-DashboardFilterStates([string]$Filter) {
    switch ($Filter) {
        'Running'   { 'Running' }
        'Succeeded' { 'Succeeded' }
        'Warning'   { 'Warning' }
        'Attention' { 'Failed', 'Stalled', 'Not ready' }
    }
}

function Update-DashboardDetail {
    $r = $ui.GridDash.SelectedItem
    $history = $r -and $r.PSObject.Properties['IsHistory']
    $ui.BtnDashOpenLog.IsEnabled = [bool]($r -and $r.LogPath)
    if (-not $r) {
        $ui.PnlDashDetails.Visibility = 'Collapsed'
        $ui.DashDetailsSplitter.Visibility = 'Collapsed'
        $ui.DashDetailsRow.MinHeight = 0
        $ui.DashDetailsRow.Height = [Windows.GridLength]::new(0)
        $ui.TxtDashVerdict.Text = 'Select a PC to see its details.'; $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = $null; $ui.TxtDashLog.Text = ''; return
    }
    if ($ui.PnlDashDetails.Visibility -ne 'Visible') {
        $ui.PnlDashDetails.Visibility = 'Visible'
        $ui.DashDetailsSplitter.Visibility = 'Visible'
        $ui.DashDetailsRow.MinHeight = 90
        $ui.DashDetailsRow.Height = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
    }
    if ($history) {
        $ui.TxtDashVerdict.Text = "Final log of $($r.Serial), $($r.State), $($r.Started.ToString('yyyy-MM-dd HH:mm'))"
        $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = $null
        Set-DashboardLogVisible $true
    } else {
        $name = (@($r.ComputerName, $(if ($r.Model) { "($($r.Model))" })) | Where-Object { $_ }) -join ' '
        $ui.TxtDashVerdict.Text = (@($name, $(if ($r.Result) { $r.Result } else { $r.StatusText })) | Where-Object { $_ }) -join ' - '
        $info = @()
        if ($r.Serial)     { $info += "Serial $($r.Serial)" }
        if ($r.AnswerFile) { $info += "Answer file $($r.AnswerFile)" }
        if ($r.MacAddress) { $info += "MAC $($r.MacAddress)" }
        if ($r.Phase)      { $info += "Phase $($r.Phase)" }
        if ($r.Updated)    { $info += "Updated $($r.Updated.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Checked)    { $info += "Checked $($r.Checked.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Agent -and $r.Agent.PSObject.Properties['job'] -and $r.Agent.job -and $r.Agent.job.state) {
            $info += "Agent job: $($r.Agent.job.action) $($r.Agent.job.state)$(if ($r.Agent.job.message) { " ($($r.Agent.job.message))" })"
        }
        $ui.TxtDashInfo.Text = $info -join '    '
        $lines = @(Get-DeployChecklist -Row $r)
        if ($r.Message)  { $lines = @([pscustomobject]@{ Item = 'Error'; Result = 'Failed'; Detail = "$($r.Message)" }) + $lines }
        if ($r.Warnings) { $lines += [pscustomobject]@{ Item = 'Warnings'; Result = 'Warning'; Detail = "$($r.Warnings)" } }
        if (-not $lines) { $lines = @([pscustomobject]@{ Item = 'Progress'; Result = 'Info'; Detail = "$($r.StatusText) ($($r.Percent) %)" }) }
        $ui.LstDashChecks.ItemsSource = $lines
        # The details only; the whole log opens with Open log (History shows the final log here).
        Set-DashboardLogVisible $false
    }
    if ($ui.TxtDashLog.Visibility -eq 'Visible') {
        $text = if ($r.LogPath) { try { [IO.File]::ReadAllText($r.LogPath) } catch { '' } } else { 'No log reported yet.' }
        if ($text -ne $ui.TxtDashLog.Text) { $ui.TxtDashLog.Text = $text; $ui.TxtDashLog.ScrollToEnd() }
    }
}

function Set-DashboardLogVisible([bool]$Show) {
    $ui.TxtDashLog.Visibility = if ($Show) { 'Visible' } else { 'Collapsed' }
    $ui.ScrDashChecks.Visibility = if ($Show) { 'Collapsed' } else { 'Visible' }
}

#region Dashboard notices

# A Windows notification (tray balloon: it needs no Start menu shortcut) and a flashing taskbar button when a PC
# finishes or fails, while the console is not in front on the Dashboard.
$script:dashLastStates = $null
$script:dashNotifyIcon = $null
# Deploy Settings > Tell me > Nowhere (console.json deployNotices = off): no notification, no flashing button.
$script:deployNoticesOff = $config.PSObject.Properties['deployNotices'] -and "$($config.deployNotices)" -eq 'off'
Add-Type -Namespace ImagingTool -Name TaskbarFlash -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
[DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
public static void Flash(IntPtr hwnd) {
    FLASHWINFO f = new FLASHWINFO(); f.cbSize = (uint)Marshal.SizeOf(f); f.hwnd = hwnd; f.dwFlags = 3 | 12; f.uCount = 0; f.dwTimeout = 0;
    FlashWindowEx(ref f);
}
'@ -ErrorAction SilentlyContinue

function Show-DashboardNotices([object[]]$Rows) {
    $notices = @(Get-DeployNotices -Rows $Rows -Previous $script:dashLastStates)
    $script:dashLastStates = @{}
    foreach ($r in $Rows) { $script:dashLastStates["$($r.Id)"] = "$($r.State)" }
    if (-not $notices -or $script:deployNoticesOff) { return }
    if ($window.IsActive -and $ui.Tabs.SelectedItem -eq $ui.TabDashboard) { return }
    try {
        if (-not $script:dashNotifyIcon) {
            $icon = New-Object Windows.Forms.NotifyIcon
            $ico = Join-Path $srcDir 'Assets\logo.ico'
            $icon.Icon = if (Test-Path $ico) { New-Object Drawing.Icon $ico } else { [Drawing.SystemIcons]::Information }
            $icon.Text = 'Imaging Console'
            $icon.Add_BalloonTipClicked({ Invoke-Safely { Open-DashboardFromNotice } })
            $icon.Add_MouseClick({ Invoke-Safely { Open-DashboardFromNotice } })
            $script:dashNotifyIcon = $icon
        }
        $script:dashNotifyIcon.Visible = $true
        $n = $notices[-1]
        $title = if ($notices.Count -gt 1) { "$($notices.Count) PCs finished or need attention" } else { $n.Title }
        $text = if ($notices.Count -gt 1) { ($notices | ForEach-Object Title) -join "`n" } else { $n.Text }
        $script:dashNoticeId = $n.Id
        $script:dashNotifyIcon.ShowBalloonTip(10000, $title, $(if ($text) { $text } else { ' ' }), $(if (@($notices | Where-Object Bad)) { 'Warning' } else { 'Info' }))
    } catch { }
    try {
        if (-not $window.IsActive) { [ImagingTool.TaskbarFlash]::Flash((New-Object Windows.Interop.WindowInteropHelper $window).Handle) }
    } catch { }
}

function Open-DashboardFromNotice {
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    [void]$window.Activate()
    $ui.Tabs.SelectedItem = $ui.TabDashboard
    if ($script:dashNoticeId) {
        $script:dashFocusId = $script:dashNoticeId
        $ui.LstDashStatus.SelectedIndex = 0
        $ui.TxtFilterDash.Clear()
        Show-DashboardRows
        if ($script:dashFocusId) { Update-Dashboard }
        # Still not listed (archived or removed): stop forcing it, or every refresh would clear the operator's selection.
        $script:dashFocusId = $null
    }
}

#endregion

$ui.LstDashStatus.Add_SelectionChanged({
    Invoke-Safely {
        $script:dashFilter = "$($ui.LstDashStatus.SelectedItem.Tag)"
        Show-DashboardRows
    }
})
$ui.BtnDashExport.Add_Click({ Invoke-Safely {
    # Every deployment, on the Dashboard and in History, to a CSV for Excel (its list separator: ; on a French PC).
    if (-not (Test-RootReady)) { return }
    $deployments = Get-ConsoleDeploymentRows
    $report = @(ConvertTo-DeploymentReportRows -Rows (@($deployments.Live) + @($deployments.History)))
    if (-not $report) { Show-Error 'There is no deployment to export yet.'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'CSV file (*.csv)|*.csv'
    $dlg.FileName = 'Deployments-{0:yyyy-MM-dd}.csv' -f (Get-Date)
    if (-not $dlg.ShowDialog($window)) { return }
    $report | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -UseCulture -Encoding UTF8
    Set-Status "Exported $($report.Count) deployment(s) to $($dlg.FileName)"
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
    if (@($script:rowsAd | Where-Object Name -eq $name)) { Select-AdRow $name; return }
    # Not listed yet: searched in the background, selected when the list shows.
    $ui.TxtAdSearch.Text = $name
    Search-AdComputers -Select $name
}

$ui.GridDash.Add_SelectionChanged({
    if ($script:dashReselecting) { return }
    if ($ui.GridDash.SelectedItem) { $script:dashFocusId = $null }
    Invoke-Safely { Update-DashboardDetail }
})
$ui.BtnDashOpenLog.Add_Click({ Invoke-Safely { Open-DashLog } })

function Remove-DashRow {
    $r = $ui.GridDash.SelectedItem
    if (-not $r) { Set-Status 'Select a PC first.'; return }
    if ($r.PSObject.Properties['IsHistory']) { Show-Error 'This deployment is already off the Dashboard.'; return }
    if ($r.State -eq 'Running' -and -not (Confirm-Action "$($r.ComputerName) ($($r.Serial)) is still deploying. Remove it from the dashboard anyway? It reappears at its next update.")) { return }
    Remove-DeploymentStatus -Rows @($r)
    Update-Dashboard
    Set-Status "Removed $($r.Serial) from the dashboard. History has its final log."
}
# Right-click a PC: Open log, Deploy history, Reimage..., Remove (also the Delete key). Each is greyed out when it
# does not apply to that PC.
$dashLive = { param($r) [bool]($r -and -not $r.PSObject.Properties['IsHistory']) }
[void](Add-RowMenu -DataGrid $ui.GridDash -Items @(
    @{ Header = 'Open log'; Click = { Open-DashLog }; When = { param($r) [bool]($r -and $r.LogPath) } }
    @{ Header = 'Deploy history'; Click = { Show-DashDeployHistory }; When = { param($r) [bool]($r -and ($r.Serial -or $r.ComputerName)) }
       ToolTip = 'Every deployment of this PC: date, result, answer file, image and time. The same window as Look up > Deploy history on the Computers tab.' }
    @{ Header = 'Open in Computers'; Click = { Show-DashPcOnComputers }; Data = $dashLive
       ToolTip = 'Opens this PC on the Computers tab, where you choose the answer file and reimage it.'
       When = { param($r, $live) [bool]((& $live $r) -and $r.ComputerName -and $r.State -ne 'Running') } }
    @{ Separator = $true }
    @{ Header = 'Remove from the Dashboard'; Click = { Remove-DashRow }; Data = $dashLive; When = { param($r, $live) & $live $r } }
))
Add-RowDeleteKey -DataGrid $ui.GridDash -Action { Remove-DashRow }

$ui.BtnDashActions.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $folder = Get-DashboardFolder
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Invoke-Item $folder
} })

# Coordinate periodic refreshes without resetting the selection or blocking inactive views.
$script:consoleRefreshTimer = [Windows.Threading.DispatcherTimer]::new()
$script:consoleRefreshTimer.Interval = [timespan]::FromSeconds(1)
$script:nextConsoleRefresh = @{}
$script:consoleRefreshTimer.Add_Tick({
    try {
        $tab = $ui.Tabs.SelectedItem
        $now = Get-Date
        if ($tab -eq $ui.TabMedia -and $script:nextConsoleRefresh.Usb -le $now) {
            $script:nextConsoleRefresh.Usb = $now.AddSeconds(5)
            try { Update-UsbDisks }
            catch {
                $script:nextConsoleRefresh.Usb = $now.AddSeconds(15)
                Set-Status "USB device refresh failed. Retrying: $($_.Exception.Message)"
            }
        }
        if ($tab -eq $ui.TabDashboard -and $script:nextConsoleRefresh.Dashboard -le $now) {
            $script:nextConsoleRefresh.Dashboard = $now.AddSeconds(10)
            Update-Dashboard
        } elseif ($tab -ne $ui.TabDashboard -and $script:nextConsoleRefresh.Notices -le $now) {
            $script:nextConsoleRefresh.Notices = $now.AddSeconds(30)
            $folder = Get-DashboardFolder
            if ($folder) { Show-DashboardNotices -Rows @(Get-DeploymentStatus -Folder $folder -Cache $script:deploymentStatusCache) }
        }
        if ($tab -eq $ui.TabComputers -and $script:nextConsoleRefresh.Computers -le $now) {
            $script:nextConsoleRefresh.Computers = $now.AddSeconds(30)
            Update-AdRowsLive
        }
        if ($tab -in @($ui.TabDashboard, $ui.TabComputers) -and $script:nextConsoleRefresh.Agents -le $now) {
            $script:nextConsoleRefresh.Agents = $now.AddSeconds(3)
            Start-ConsoleAgentRefresh
        }
    } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
})
$script:consoleRefreshTimer.Start()
# The "Filter rows" boxes: narrow the grid as you type; the full list stays in the $script:rows* variable.
$ui.TxtFilterDrivers.Add_TextChanged({ Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers })
$ui.TxtFilterLibrary.Add_TextChanged({ Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary })
$ui.TxtFilterAd.Add_TextChanged({ Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd })
$ui.TxtFilterDash.Add_TextChanged({ Invoke-Safely { Show-DashboardRows } })
$ui.BtnDashClearSearch.Add_Click({ $ui.TxtFilterDash.Clear(); [void]$ui.TxtFilterDash.Focus() })
$ui.TxtFilterDash.Add_PreviewKeyDown({
    param($sender, $e)
    if ($e.Key -eq 'Escape' -and $sender.Text) {
        $sender.Clear()
        $e.Handled = $true
    }
})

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
$window.Add_Closed({ Close-ProgressHub; Close-ConsoleCalls })
$window.Add_Closed({ if ($script:dashNotifyIcon) { try { $script:dashNotifyIcon.Visible = $false; $script:dashNotifyIcon.Dispose() } catch { } } })
$window.Add_Closed({ $script:consoleRefreshTimer.Stop(); Stop-AdOnlineCheck; Stop-AdSearch })
