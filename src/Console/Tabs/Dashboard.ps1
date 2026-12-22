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

# All the Dashboard's state in one place (the background refresh worker reads and writes several of these).
$script:dashFilter = 'All'
$script:dashboardLive = @()
$script:dashboardHistory = @()
$script:deploymentStatusCache = @{}
$script:dashReselecting = $false
$script:dashGeneration = 0
$script:pendingDashRefresh = $null
$script:dashLocation = $null
$script:dashFocusId = $null
$script:dashLogRows = $null
$script:dashLogRowsKey = $null
$script:dashNoticeId = $null
$script:dashLastStates = $null
$script:dashNotifyIcon = $null

# Use the same query for PC history and the dashboard refresh worker.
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
    if ($mode -eq 'Refresh') { Set-DashboardRowDisplay -Rows ($live + $history) }
    [pscustomobject]@{ Live = $live; History = $history; Cache = $cache; Problems = $problems; Location = $location }
}

function Get-ConsoleDeploymentRows {
    & $script:deploymentQuery $srcDir $script:root @{} 'Read' $null $null
}

function Update-Dashboard {
    # Coalesce manual refreshes. An earlier read cannot repopulate a removed row.
    $script:dashGeneration++
    # The worker invalidates the cache when the root or settings file changes.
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
        if ($result.Error) { $script:dashFocusId = $null; Show-RefreshProblem $result.Error; return }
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
        if ($context.NoticesOnly) {
            $script:dashboardLive = $data.Live
            Show-DashboardNotices -Rows @($data.Live)
            if ($ui.Tabs.SelectedItem -eq $ui.TabHome) { Update-Home }
            return
        }
        # A notice can name a PC that was absent from the cached list. Give it one fresh snapshot.
        try { Show-DashboardData $data } finally { $script:dashFocusId = $null }
        if ($data.Problems) { Show-RefreshProblem ($data.Problems -join [Environment]::NewLine) }
        if ($ui.Tabs.SelectedItem -eq $ui.TabHome) { Update-Home }
    }
}

function Format-DashboardUpdatedTime([datetime]$UpdatedAt, [datetime]$Now = (Get-Date)) {
    # Live: the console's timer calls this every second, so the age counts up between reads.
    $age = [math]::Max(0, [int][math]::Floor(($Now - $UpdatedAt).TotalSeconds))
    $ago = if ($age -lt 60) { "$age s ago" } else { "$([int][math]::Floor($age / 60)) min ago" }
    'Updated {0:HH:mm:ss} ({1})' -f $UpdatedAt, $ago
}

function Show-DashboardUpdatedTime {
    # A failed read keeps its 'Refresh failed' text until the next read that works.
    if (-not $script:dashUpdatedAt) { $ui.TxtDashRefresh.Text = ''; return }
    if ($ui.TxtDashRefresh.ToolTip) { return }
    $ui.TxtDashRefresh.Text = Format-DashboardUpdatedTime -UpdatedAt $script:dashUpdatedAt
}

function Show-DashboardData($data) {
    $script:dashboardLive = $data.Live
    $script:dashboardHistory = $data.History
    $script:dashUpdatedAt = if ($script:root) { Get-Date } else { $null }
    $ui.TxtDashRefresh.ToolTip = $null
    Show-DashboardUpdatedTime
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
        $subject = if ($silent.Count -eq 1) { '1 agent has' } else { "$($silent.Count) agents have" }
        "$subject not checked in for over a day: $($names -join ', ')$(if ($silent.Count -gt 6) { ', ...' })."
    } else { '' }
    $ui.TxtDashAgents.Visibility = if ($silent) { 'Visible' } else { 'Collapsed' }
    $index = Get-AgentCheckInIndex -CheckIns @($checkIns)
    foreach ($r in @($script:dashboardLive) + @($script:dashboardHistory)) {
        $a = if ($r.Serial) { Find-AgentCheckIn -Index $index -Serial "$($r.Serial)" } else { $null }
        $seen = if ($a -and $a.LastSeen -and (-not $r.Updated -or $a.LastSeen -gt $r.Updated)) { $a.LastSeenText }
                elseif ($r.Updated) { Format-AgentLastSeen -LastSeen $r.Updated } else { '' }
        $r.LastSeenText = $seen
        $r.IpAddress = if ($a -and $a.Online -and $a.ipAddress) { "$($a.ipAddress)" } else { $r.ReportedIpAddress }
        $r.Agent = $a
    }

    Show-DashboardRows
}

function Show-DashboardRows {
    $selectedId = if ($script:dashFocusId) { $script:dashFocusId } else { $ui.GridDash.SelectedItem.Id }
    $rows = @(switch ($script:dashFilter) {
        'All'       { $script:dashboardLive }
        'History'   { $script:dashboardHistory }
        'Attention' { $script:dashboardLive | Where-Object State -in 'Failed', 'Stalled', 'Not ready' }
        default     { $script:dashboardLive | Where-Object State -eq $script:dashFilter }
    })
    $script:dashReselecting = $true
    try {
        Set-ListFilter -Grid $ui.GridDash -Rows $rows -Box $ui.TxtFilterDash
        if ($selectedId) { $ui.GridDash.SelectedItem = $ui.GridDash.ItemsSource | Where-Object Id -eq $selectedId | Select-Object -First 1 }
        if ($script:dashFocusId -and $ui.GridDash.SelectedItem) {
            $script:dashFocusId = $null
            $ui.GridDash.ScrollIntoView($ui.GridDash.SelectedItem)
        }
    } finally { $script:dashReselecting = $false }
    $hasSearch = -not [string]::IsNullOrWhiteSpace($ui.TxtFilterDash.Text)
    $ui.TxtDashEmpty.Text = if ($hasSearch -and $rows.Count) { 'No matches. Press Esc in the search box or try another term.' }
        elseif ($script:dashFilter -eq 'History') { 'No archived deployments yet.' }
        elseif ($script:dashFilter -ne 'All') { 'No deployments with this status.' }
        elseif (-not $script:root) { 'Choose a content root to see deployments.' }
        else { 'No deployments have reported yet.' }
    $ui.BrdDashEmpty.Visibility = if ($ui.GridDash.Items.Count) { 'Collapsed' } else { 'Visible' }
    Update-DashboardDetail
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
        $ui.LstDashChecks.ItemsSource = $null
        return
    }
    if ($ui.PnlDashDetails.Visibility -ne 'Visible') { Set-DashDetailsShown $true }
    if ($ui.DashDetailsScroll.Tag -ne $r.Id) {
        $ui.DashDetailsScroll.Tag = $r.Id
        $ui.DashDetailsScroll.ScrollToTop()
    }
    $ui.TxtDashVerdict.Text = "$($r.ComputerLabel)$(if ($r.Model) { " ($($r.Model))" })".Trim()
    if ($history) {
        # A finished deployment: what its final log says went wrong, not the log itself (What happened has more).
        $ui.TxtDashInfo.Text = "$($r.State)  |  $($r.Started.ToString('yyyy-MM-dd HH:mm'))"
        $ui.LstDashChecks.ItemsSource = @(Get-DashLogRows -Row $r)
    } else {
        $info = @()
        if ($r.Serial -and $r.Serial -ne $r.ComputerLabel) { $info += "Serial $($r.Serial)" }
        if ($r.AnswerFile) { $info += "Template $($r.AnswerFile)" }
        if ($r.MacAddress) { $info += "MAC $($r.MacAddress)" }
        if ($r.Phase)      { $info += "Phase $($r.Phase)" }
        if ($r.Updated)    { $info += "Updated $($r.Updated.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Checked)    { $info += "Checked $($r.Checked.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Agent -and $r.Agent.PSObject.Properties['job'] -and $r.Agent.job -and $r.Agent.job.state) {
            $info += "Agent job: $($r.Agent.job.action) $($r.Agent.job.state)$(if ($r.Agent.job.message) { " ($($r.Agent.job.message))" })"
        }
        $ui.TxtDashInfo.Text = $info -join '  |  '
        $lines = @(Get-DeployChecklist -Row $r)
        if ($r.Message)  { $lines = @([pscustomobject]@{ Item = 'Error'; Result = 'Failed'; Detail = "$($r.Message)" }) + $lines }
        if ($r.Warnings) { $lines += [pscustomobject]@{ Item = 'Warnings'; Result = 'Warning'; Detail = "$($r.Warnings)" } }
        if (-not $lines) { $lines = @([pscustomobject]@{ Item = 'Progress'; Result = 'Info'; Detail = "$($r.StatusText) ($($r.Percent)%)" }) }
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
Add-CompiledType -Namespace ImagingTool -Name TaskbarFlash -MemberDefinition @'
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
            $icon.Icon = if (Test-Path -LiteralPath $ico) { New-Object Drawing.Icon $ico } else { [Drawing.SystemIcons]::Information }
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
    } catch { Write-ConsoleNote $_ }
    try {
        if (-not $window.IsActive) { [ImagingTool.TaskbarFlash]::Flash((New-Object Windows.Interop.WindowInteropHelper $window).Handle) }
    } catch { }
}

function Open-DashboardFromNotice {
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    [void]$window.Activate()
    $ui.Tabs.SelectedItem = $ui.TabDashboard
    if ($script:dashNoticeId) {
        $ui.LstDashStatus.SelectedIndex = 0
        $ui.TxtFilterDash.Clear()
        $script:dashFocusId = $script:dashNoticeId
        Show-DashboardRows
        if ($script:dashFocusId) { Update-Dashboard }
    }
}

#endregion

$ui.LstDashStatus.Add_SelectionChanged({
    Invoke-Safely {
        $script:dashFocusId = $null
        $script:dashFilter = "$($ui.LstDashStatus.SelectedItem.Tag)"
        Show-DashboardRows
    }
})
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
       ToolTip = 'Every deployment of this PC: date, result, template, image and time. The same window as Deploy history on the Computers tab.' }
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
            $script:nextConsoleRefresh.Dashboard = $now.AddSeconds(5)
            Start-DashboardRefresh
        } elseif ($tab -ne $ui.TabDashboard -and $script:nextConsoleRefresh.Notices -le $now) {
            $script:nextConsoleRefresh.Notices = $now.AddSeconds(30)
            Start-DashboardRefresh -NoticesOnly
        }
        if ($tab -eq $ui.TabDashboard) { Show-DashboardUpdatedTime }
        if ($tab -in @($ui.TabDashboard, $ui.TabComputers) -and $script:nextConsoleRefresh.Agents -le $now) {
            $script:nextConsoleRefresh.Agents = $now.AddSeconds(3)
            Start-ConsoleAgentRefresh
        }
    } catch { Show-RefreshProblem "Refresh failed: $($_.Exception.Message)" }
})
$script:consoleRefreshTimer.Start()
# The search box: narrows the list as you type; Esc clears it, as on every tab (Add-FilterBoxEscape).
$ui.TxtFilterDash.Add_TextChanged({
    $script:dashFocusId = $null
    Request-ListFilter $ui.TxtFilterDash ($script:dashboardLive.Count + $script:dashboardHistory.Count) { Show-DashboardRows }
})
Add-FilterBoxEscape $ui.TxtFilterDash

$ui.Tabs.Add_SelectionChanged({
    param($eventSource, $e)
    # SelectionChanged bubbles up from the grids and combo boxes inside the tabs; only react to tab switches.
    # Each tab reloads when it is opened (no Refresh buttons). The Driver Library keeps rows being edited until Save.
    if ($e.OriginalSource -eq $ui.Tabs -and $script:root) {
        $tab = $ui.Tabs.SelectedItem
        try {
            if ($tab -eq $ui.TabDashboard) {
                $script:nextConsoleRefresh.Dashboard = (Get-Date).AddSeconds(5)
                Update-Dashboard
            }
            elseif ($tab -eq $ui.TabImages) { Start-InventoryRefresh -Pages Images -OnOpen }
            elseif ($tab -eq $ui.TabAnswers) { Start-InventoryRefresh -Pages Answers -OnOpen }
            elseif ($tab -eq $ui.TabLibrary) { Start-InventoryRefresh -Pages Library -OnOpen }
            elseif ($tab -eq $ui.TabDrivers -and -not $script:driversEdited -and -not $script:driverCounts) { Update-Drivers }
        } catch { Show-Error "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabMedia) {
        # No Refresh or Check again buttons: the sticks are looked at each time the tab opens, in the background (the
        # list shown last stays until then). Probe the ADK until ready, then check again before a build.
        try {
            if (-not $ui.CmbUsb.Items.Count) { $ui.TxtUsbMode.Text = 'Looking for USB sticks...' }
            $script:nextConsoleRefresh.Usb = (Get-Date).AddSeconds(5)
            Start-UsbDiskRefresh
            Start-AdkProbe
        } catch { $ui.TxtUsbMode.Text = "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabComputers) {
        # The PCs whose agent checks in, read again each time the tab opens (no Active Directory).
        try { Show-ComputerRows } catch { Show-Error "Refresh failed: $($_.Exception.Message)" }
    }
})
# An error in a timer or a queued UI callback (not a button, which runs through Invoke-Safely) would otherwise
# stop the whole console at ShowDialog: log it in full, show one line, and keep the console open.
$window.Dispatcher.Add_UnhandledException({
    param($eventSource, $e)
    $rec = [Management.Automation.ErrorRecord]::new($e.Exception, 'ConsoleUnhandled', 'NotSpecified', $null)
    $log = Write-ConsoleErrorLog $rec
    $e.Handled = $true
    try { Show-Error "$($e.Exception.Message) (details in $log)" } catch { }
})
# Progress windows hide instead of closing while their work runs; when the console closes, they close with it.
$window.Add_Closing({ $script:ConsoleClosing = $true })
$window.Add_Closed({ Close-ProgressHub; Close-ConsoleCalls })
$window.Add_Closed({ if ($script:dashNotifyIcon) { try { $script:dashNotifyIcon.Visible = $false; $script:dashNotifyIcon.Dispose() } catch { } } })
$window.Add_Closed({ foreach ($timer in $script:filterTimers.Values) { $timer.Stop() } })
$window.Add_Closed({ $script:consoleRefreshTimer.Stop() })
