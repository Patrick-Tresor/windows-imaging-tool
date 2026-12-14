# Dashboard tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Get-DashboardFolder {
    if (-not (Test-ContentRoot $script:root)) { return $null }
    Get-StatusFolder -ContentRoot $script:root -Settings (Get-DeploySettings -ContentRoot $script:root)
}

function Import-StickDashboard([string]$Folder, [string]$Root = $script:root) {
    foreach ($stick in Get-DeployStickRoots) {
        try { $null = Import-StickDeployStatus -StickRoot $stick -Folder $Folder -LogFolder ([IO.Path]::Combine($Root, 'Logs')) }
        catch { "Could not import deployments from $stick. $($_.Exception.Message)" }
    }
}

$script:dashFilter = 'All'
$script:dashboardLive = @()
$script:dashboardHistory = @()
$script:deploymentStatusCache = @{}
$script:dashReselecting = $false
$script:dashGeneration = 0
$script:pendingDashRefresh = $null

# Run this same query on demand (export and history) and in the refresh worker.
$script:deploymentQuery = {
    param($srcDir, $root, $cache, $mode, $importCode, $previous)
    $ErrorActionPreference = 'Stop'
    if (-not (Get-Module DeployStatus)) { Import-Module ([IO.Path]::Combine($srcDir, 'DeployStatus.psm1')) -DisableNameChecking }
    if (-not (Get-Module ConsoleData)) { Import-Module ([IO.Path]::Combine($srcDir, 'Console', 'ConsoleData.psm1')) -DisableNameChecking }
    $live = @(); $history = @(); $problems = @(); $location = $null
    if ($root -and (Test-ContentRoot $root)) {
        $file = [IO.FileInfo]::new([IO.Path]::Combine($root,'config','deploy-settings.json'))
        $key = "$root|$($file.LastWriteTimeUtc.Ticks)|$($file.Length)"
        $location = $previous
        if (-not $previous -or $previous.Key -ne $key) {
            $settings = Get-DeploySettings -ContentRoot $root
            $location = [pscustomobject]@{ Key = $key; Root = $root; Folder = Get-StatusFolder -ContentRoot $root -Settings $settings; Share = "$($settings.share.path)".Trim(); SettingsChanged = "$($settings.winpeChangedAt)" }
            $cache = @{}
        }
        $folder = $location.Folder
        if ($mode -eq 'Refresh') { $problems = @(& ([scriptblock]::Create($importCode)) $folder $root) }
        $live = @(Get-DeploymentStatus -Folder $folder -Cache $cache)
        if ($mode -eq 'Refresh') {
            $expired = @(Get-ExpiredDeployments -Rows $live)
            if ($expired) {
                Remove-DeploymentStatus -Rows $expired
                $live = @(Get-DeploymentStatus -Folder $folder)
            }
        }
        if ($mode -ne 'Notices') { $history = @(Get-DeploymentHistoryRows -ContentRoot $root -DashboardLogFiles @($live | ForEach-Object LogFile)) }
    } elseif ($root) { throw "Cannot access $root" }
    [pscustomobject]@{ Live = $live; History = $history; Cache = $cache; Problems = $problems; Location = $location }
}

function Get-ConsoleDeploymentRows {
    & $script:deploymentQuery $srcDir $script:root @{} 'Read' $null $null
}

function Update-Dashboard {
    # Coalesce manual refreshes. An earlier read cannot repopulate a removed row.
    $script:dashGeneration++
    $script:dashLocation = $null
    Start-DashboardRefresh
}

function Start-DashboardRefresh {
    param([switch]$NoticesOnly)
    if ($script:pendingDashRefresh) { return }
    $mode = if ($NoticesOnly) { 'Notices' } else { 'Refresh' }
    $context = [pscustomobject]@{ Generation = $script:dashGeneration; Root = $script:root; NoticesOnly = [bool]$NoticesOnly }
    $script:pendingDashRefresh = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'dashboard') -Context $context `
        -Work $script:deploymentQuery -Arguments @($srcDir, $script:root, $script:deploymentStatusCache.Clone(), $mode, ${function:Import-StickDashboard}.ToString(), $script:dashLocation) -Done {
        param($result, $context)
        $script:pendingDashRefresh = $null
        if ($script:root -ne $context.Root -or $script:dashGeneration -ne $context.Generation) {
            Start-DashboardRefresh
            return
        }
        if ($result.Error) { Show-RefreshProblem $result.Error; return }
        $data = $result.Output | Select-Object -Last 1
        if (-not $data) { return }
        if ($script:agentCache.Folder -ne $data.Location.Folder) {
            $script:agentCache = $null
            $script:computerSnapshot = $null
            $script:computerRows = @()
            $ui.GridComputers.ItemsSource = $null
        }
        $script:dashLocation = $data.Location
        if ($data.Location) { $script:settingsChangedCache = [pscustomobject]@{ Root = $context.Root; At = Get-Date; Value = $data.Location.SettingsChanged } }
        $script:deploymentStatusCache = $data.Cache
        if ($context.NoticesOnly) { Show-DashboardNotices -Rows @($data.Live); return }
        Show-DashboardData $data
        if ($data.Problems) { Show-RefreshProblem ($data.Problems -join [Environment]::NewLine) }
        if ($ui.Tabs.SelectedItem -eq $ui.TabHome) { Update-Home }
    }
}

function Show-DashboardData($data) {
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
    $checkIns = @(if ($script:dashLocation -and $script:agentCache.Folder -eq $script:dashLocation.Folder) { $script:agentCache.Rows })
    Start-ConsoleAgentRefresh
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
        if ($r.Result -and $r.State -notin 'Running','Stalled') { $text = $r.Result }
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
    $ui.TxtDashEmpty.Text = if ($hasSearch -and $script:rowsDash.Count) { 'No matches. Press Esc in the search box or try another term.' }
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

function Set-DashDetailsShown([bool]$Shown) {
    # With a PC selected, its details sit right under the list's last row: the list takes what its rows need, up to
    # two thirds of the page (Update-DashListMaxHeight), and the details the rest. With none, the list has the page.
    # Dragging the bar between them sets the list's height until the details close.
    $ui.PnlDashDetails.Visibility = $(if ($Shown) { 'Visible' } else { 'Collapsed' })
    $ui.DashDetailsSplitter.Visibility = $ui.PnlDashDetails.Visibility
    if ($Shown) {
        $ui.DashListRow.Height = [Windows.GridLength]::Auto
        $ui.DashDetailsRow.MinHeight = 90
        $ui.DashDetailsRow.Height = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        Update-DashListMaxHeight
    } else {
        $ui.DashListRow.Height = [Windows.GridLength]::new(2, [Windows.GridUnitType]::Star)
        $ui.DashDetailsRow.MinHeight = 0
        $ui.DashDetailsRow.Height = [Windows.GridLength]::new(0)
        $ui.GridDash.MaxHeight = [double]::PositiveInfinity
    }
}

function Update-DashListMaxHeight {
    # A long list stops at two thirds of the page while the details show, and scrolls.
    if (-not $ui.DashListRow.Height.IsAuto) { return }
    $h = $ui.DashListHost.ActualHeight
    if ($h -gt 0) { $ui.GridDash.MaxHeight = [Math]::Max(120, [Math]::Floor($h * 2 / 3)) }
}

function Update-DashboardDetail {
    $r = $ui.GridDash.SelectedItem
    $history = $r -and $r.PSObject.Properties['IsHistory']
    $ui.BtnDashOpenLog.IsEnabled = [bool]($r -and $r.LogPath)
    if (-not $r) {
        Set-DashDetailsShown $false
        $ui.TxtDashVerdict.Text = 'Select a PC to see its details.'; $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = $null; return
    }
    if ($ui.PnlDashDetails.Visibility -ne 'Visible') { Set-DashDetailsShown $true }
    if ($history) {
        # A finished deployment: what its final log says went wrong, not the log itself (What happened has more).
        $ui.TxtDashVerdict.Text = "$($r.Serial), $($r.State), $($r.Started.ToString('yyyy-MM-dd HH:mm'))"
        $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = @(Get-DashLogRows -Row $r)
    } else {
        $name = (@($r.ComputerName, $(if ($r.Model) { "($($r.Model))" })) | Where-Object { $_ }) -join ' '
        $ui.TxtDashVerdict.Text = if ($name) { $name } else { $r.Serial }
        $info = @()
        if ($r.Serial)     { $info += "Serial $($r.Serial)" }
        if ($r.AnswerFile) { $info += "Template $($r.AnswerFile)" }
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
        # The details only; What happened reads the PC's log for problems (ProblemWindow.ps1).
    }
}

function Get-DashLogRows {
    # A finished deployment's log as the details list: the verdict, then one line per problem with what to do.
    # Read once per log file and size (the Dashboard refreshes while it is open).
    param([Parameter(Mandatory)]$Row)
    if (-not $Row.LogPath) { return @([pscustomobject]@{ Item = 'Log'; Result = 'Info'; Detail = 'No log reported yet.' }) }
    $size = try { ([IO.FileInfo]$Row.LogPath).Length } catch { -1 }
    $key = "$($Row.LogPath)|$size"
    if ($script:dashLogRowsKey -ne $key) {
        $report = Get-LogProblems -Path $Row.LogPath -Noun 'deployment' -Failed:("$($Row.State)" -in 'Failed', 'Stalled')
        $rows = @([pscustomobject]@{ Item = 'Result'; Result = $(switch ($report.Verdict) { 'Failed' { 'Failed' } 'Warnings' { 'Warning' } 'Ok' { 'OK' } default { 'Info' } }); Detail = $report.Headline })
        foreach ($p in $report.Problems) {
            $rows += [pscustomobject]@{ Item = $p.Title; Result = $(if ($p.Severity -eq 'Error') { 'Failed' } else { 'Warning' })
                Detail = $(if ($p.Fix) { "What to do: $($p.Fix)" } else { $p.Message }) }
        }
        $script:dashLogRows = $rows; $script:dashLogRowsKey = $key
    }
    @($script:dashLogRows)
}

#region Dashboard notices

# A Windows notification (tray balloon: it needs no Start menu shortcut) and a flashing taskbar button when a PC
# finishes or fails, while the console is not in front on the Dashboard.
$script:dashLastStates = $null
$script:dashNotifyIcon = $null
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
    if (-not $notices) { return }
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
} })

function Open-DashLog {
    # What happened: the PC's log read for problems, with why and what to do (ProblemWindow.ps1), not Notepad.
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.LogPath) { Show-Error 'This PC has not sent a log yet.'; return }
    $who = (@($r.ComputerName, $r.Serial) | Where-Object { $_ }) -join ', '
    Show-LogReport -Owner $window -Path $r.LogPath -Title $(if ($who) { $who } else { 'Deployment' }) -Noun 'deployment' `
        -Failed:("$($r.State)" -in 'Failed', 'Stalled') -ErrorMessage "$(if ($r.PSObject.Properties['Message']) { $r.Message })"
}

function Show-DashPcOnComputers {
    # The Computers tab has the answer file, the boot image and the confirmation: open the PC there.
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.ComputerName) { return }
    $name = "$($r.ComputerName)".ToUpperInvariant()
    $ui.Tabs.SelectedItem = $ui.TabComputers
    if (-not @($script:rowsComputers | Where-Object Name -eq $name)) { Show-ComputerRows }
    Select-ComputerRow $name
}

$ui.GridDash.Add_SelectionChanged({
    if ($script:dashReselecting) { return }
    if ($ui.GridDash.SelectedItem) { $script:dashFocusId = $null }
    Invoke-Safely { Update-DashboardDetail }
})
$ui.BtnDashOpenLog.Add_Click({ Invoke-Safely { Open-DashLog } })
$ui.DashListHost.Add_SizeChanged({ Update-DashListMaxHeight })
$ui.DashDetailsSplitter.Add_DragStarted({ $ui.GridDash.MaxHeight = [double]::PositiveInfinity })

function Remove-DashRow {
    $r = $ui.GridDash.SelectedItem
    if (-not $r) { return }
    if ($r.PSObject.Properties['IsHistory']) { Show-Error 'This deployment is already off the Dashboard.'; return }
    if ($r.State -eq 'Running' -and -not (Confirm-Action "$($r.ComputerName) ($($r.Serial)) is still deploying. Remove it from the dashboard anyway? It reappears at its next update.")) { return }
    Remove-DeploymentStatus -Rows @($r)
    Update-Dashboard
}
# Right-click a PC: What happened, Deploy history, Reimage..., Remove (also the Delete key). Each is greyed out when it
# does not apply to that PC.
$dashLive = { param($r) [bool]($r -and -not $r.PSObject.Properties['IsHistory']) }
[void](Add-RowMenu -DataGrid $ui.GridDash -Items @(
    @{ Header = 'What happened'; Click = { Open-DashLog }; When = { param($r) [bool]($r -and $r.LogPath) } }
    @{ Header = 'Deploy history'; Click = { Show-DashDeployHistory }; When = { param($r) [bool]($r -and ($r.Serial -or $r.ComputerName)) }
       ToolTip = 'Every deployment of this PC: date, result, template, image and time. The same window as Look up > Deploy history on the Computers tab.' }
    @{ Header = 'Open in Computers'; Click = { Show-DashPcOnComputers }; Data = $dashLive
       ToolTip = 'Opens this PC on the Computers tab, where you choose the template and reimage it.'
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
            try { Start-UsbDiskRefresh }
            catch {
                $script:nextConsoleRefresh.Usb = $now.AddSeconds(15)
                $ui.TxtUsbMode.Text = "USB device refresh failed. Retrying: $($_.Exception.Message)"
            }
        }
        # Read in the background (Start-DashboardRefresh): a slow status share no longer freezes the console.
        if ($tab -eq $ui.TabDashboard -and $script:nextConsoleRefresh.Dashboard -le $now) {
            $script:nextConsoleRefresh.Dashboard = $now.AddSeconds(10)
            Start-DashboardRefresh
        } elseif ($tab -ne $ui.TabDashboard -and $script:nextConsoleRefresh.Notices -le $now) {
            $script:nextConsoleRefresh.Notices = $now.AddSeconds(30)
            Start-DashboardRefresh -NoticesOnly
        }
        if ($tab -eq $ui.TabComputers -and $script:nextConsoleRefresh.Computers -le $now) {
            $script:nextConsoleRefresh.Computers = $now.AddSeconds(30)
            Start-ConsoleAgentRefresh
        }
        if ($tab -in @($ui.TabDashboard, $ui.TabComputers) -and $script:nextConsoleRefresh.Agents -le $now) {
            $script:nextConsoleRefresh.Agents = $now.AddSeconds(3)
            Start-ConsoleAgentRefresh
        }
    } catch { Show-RefreshProblem "Refresh failed: $($_.Exception.Message)" }
})
$script:consoleRefreshTimer.Start()
# The search box: narrows the list as you type; Esc clears it, as on every tab (Add-FilterBoxEscape).
$ui.TxtFilterDash.Add_TextChanged({ Invoke-Safely { Show-DashboardRows } })
Add-FilterBoxEscape $ui.TxtFilterDash

$ui.Tabs.Add_SelectionChanged({
    param($sender, $e)
    # SelectionChanged bubbles up from the grids and combo boxes inside the tabs; only react to tab switches.
    # Each tab reloads when it is opened (no Refresh buttons). The Driver Library keeps rows being edited until Save.
    if ($e.OriginalSource -eq $ui.Tabs -and $script:root) {
        $tab = $ui.Tabs.SelectedItem
        try {
            if ($tab -eq $ui.TabDashboard) { Update-Dashboard }
            elseif ($tab -eq $ui.TabImages) { Update-Images }
            elseif ($tab -eq $ui.TabAnswers) { Update-Answers }
            elseif ($tab -eq $ui.TabLibrary) { Update-Library }
            elseif ($tab -eq $ui.TabDrivers -and -not $script:driversEdited) { Update-Drivers }
        } catch { Show-Error "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabMedia) {
        # No Refresh or Check again buttons: the sticks and the ADK are looked at each time the tab opens.
        try { Update-UsbDisks; Update-AdkStatus | Out-Null } catch { $ui.TxtUsbMode.Text = "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabComputers) {
        # The PCs whose agent checks in, read again each time the tab opens (no Active Directory).
        try { Show-ComputerRows } catch { Show-Error "Refresh failed: $($_.Exception.Message)" }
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
$window.Add_Closed({ $script:consoleRefreshTimer.Stop() })
