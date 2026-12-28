# Exercise the real worker code and out-of-order callbacks without WPF or a network share.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$srcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
$root = Join-Path ([IO.Path]::GetTempPath()) ("refresh-" + [guid]::NewGuid())
$ui = @{ Tabs = @{ SelectedItem = 'Dashboard' }; TabHome = 'Home'; GridComputers = @{} }
$dash = Get-Content -Raw (Join-Path $srcDir 'Console/Tabs/Dashboard.ps1')
. ([scriptblock]::Create($dash.Substring(0, $dash.IndexOf('function Show-DashboardData'))))
. (Join-Path $srcDir 'Console/Common/AgentUpdates.ps1')

function Get-ConsoleRunspace($Name) { $Name }
function Start-ConsoleCall($Runspace, $Arguments, $Work, $Done, $Context) {
    @{ Arguments = $Arguments; Work = $Work; Done = $Done; Context = $Context }
}
function Show-DashboardData($data) { $script:displayed = $data.Live[0].State }
function Show-RefreshProblem($Text) { throw $Text }
function Invoke-TestQuery($Call) {
    $ps = [powershell]::Create()
    try {
        [void]$ps.AddScript($Call.Work.ToString())
        foreach ($arg in $Call.Arguments) { [void]$ps.AddArgument($arg) }
        $items = @($ps.Invoke())
        if ($ps.HadErrors) { throw $ps.Streams.Error[0] }
        $items[-1]
    } finally { $ps.Dispose() }
}

try {
    foreach ($dir in 'Images','config','Status','Logs') { [void][IO.Directory]::CreateDirectory((Join-Path $root $dir)) }
    foreach ($name in 'driver-catalog','deploy-settings') { Set-Content (Join-Path $root "config/$name.json") '{}' }
    $row = @{ id='Test'; serial='Test'; driverPack='Test'; state='Succeeded'; updated=(Get-Date).ToString('o') }
    Set-StatusFixture (Join-Path $root 'Status/Test.log') ($row | ConvertTo-Json)
    Start-DashboardRefresh
    $first = $script:pendingDashRefresh
    Update-Dashboard
    $stale = @{ Live = @(@{ State='Running' }); Cache=@{} }
    & $first.Done @{ Output=@($stale) } $first.Context
    Assert-Equal $script:displayed $null 'a delayed worker cannot overwrite the newer manual refresh'
    $next = $script:pendingDashRefresh
    Assert-Equal ($next.Context.Generation -gt $first.Context.Generation) $true 'queued refresh runs next'
    # An isolated worker must never import from real USB drives attached to the test PC.
    $next.Arguments[4] = 'param($folder,$root)'
    $data = Invoke-TestQuery $next
    & $next.Done @{ Output=@($data) } $next.Context
    Assert-Equal $script:displayed 'Succeeded' 'the new snapshot and settings reach the dashboard'
    Assert-Equal $data.Live[0].Tone 'Success' 'the worker prepares the Home and Dashboard badge'
    Start-ConsoleAgentRefresh
    $snapshot = Invoke-TestQuery $script:pendingAgentRefresh
    Assert-Equal $snapshot.Rows.Count 0 'the agent worker reads the same empty fixture'
    Assert-Equal (Get-ConsoleDeploymentRows).Live.Count 1 'export uses the same query'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Import-Module (Join-Path $srcDir 'Console/ConsoleData.psm1') -DisableNameChecking
$rows = @(
    [pscustomobject]@{ State='Running'; Percent=12; Result='Still deploying' }
    [pscustomobject]@{ State='Stalled'; Step='Installing'; Percent=53; Result='Still deploying' }
    [pscustomobject]@{ State='Not ready'; Result='Not ready: VPN failed'; ResultText='VPN failed with exit code 1'; IpAddress='10.0.0.5' }
    [pscustomobject]@{ State='Failed'; Serial='SERIAL-04'; IsHistory=$true; Step='Removed from the Dashboard'; Percent=100 }
)
Set-DashboardRowDisplay -Rows $rows
Assert-Equal ($rows.StatusText -join '|') 'Running|Stalled: Installing|Not ready: VPN failed|Failed' 'status has a fallback and keeps the full verdict'
Assert-Equal $rows[0].StatusTip 'Running (12%)' 'no stray punctuation for a missing step'
Assert-Equal $rows[1].StatusTip 'Stalled: Installing (53%)' 'stalled status keeps the step and progress'
Assert-Equal $rows[2].StatusTip 'VPN failed with exit code 1' 'finished status keeps the diagnostic tooltip'
Assert-Equal $rows[2].ReportedIpAddress '10.0.0.5' 'an agent refresh can restore the deployment address'
Assert-Equal $rows[3].ComputerLabel 'SERIAL-04' 'the computer column identifies a history row by serial'
Assert-Equal $rows[3].ComputerName $null 'display fallback leaves the identity used by computer actions alone'
Assert-Equal $rows[3].Tone 'Error' 'history rows share live status colors'
Assert-Equal "$($rows[2].StatusLabel)|$($rows[2].StatusDetail)" 'Not ready|VPN failed' 'only the verdict is in the badge'
Assert-Equal ($rows.ShowProgress -join '|') 'True|True|False|False' 'only active or stalled rows show progress'
$finished = @(
    [pscustomobject]@{ State='Warning'; Result='Ready, with warnings: Drivers: no pack' }
    [pscustomobject]@{ State='Failed'; Result='Deployment failed: Cannot access C:\Windows' }
    [pscustomobject]@{ State='Succeeded'; Result='Ready' }
)
Set-DashboardRowDisplay -Rows $finished
Assert-Equal ($finished.StatusDetail -join '|') 'Drivers: no pack|Cannot access C:\Windows|' 'a colon in a diagnostic stays with the reason'

# The notification click can arrive before the refresh brings the PC to the dashboard.
$ast = [Management.Automation.Language.Parser]::ParseInput($dash, [ref]$null, [ref]$null)
foreach ($name in 'Show-DashboardRows','Open-DashboardFromNotice') {
    $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Set-ListFilter($Grid, $Rows, $Box) {
    $Grid.ItemsSource = @(Select-ConsoleRows -Rows $Rows -Text $Box.Text)
    $Grid.Items = $Grid.ItemsSource
    $Grid.SelectedItem = $null
}
function Update-DashboardDetail { }
function Show-DashboardData($data) { $script:dashboardLive = $data.Live; Show-DashboardRows }
$window = [pscustomobject]@{}
$window | Add-Member ScriptMethod Activate { }
$ui.TabDashboard = 'Dashboard'
$ui.GridDash = [pscustomobject]@{ ItemsSource=@(); Items=@(); SelectedItem=$null }
$ui.GridDash | Add-Member ScriptMethod ScrollIntoView { param($row) $script:scrolledId = $row.Id }
$ui.LstDashStatus = @{}
$ui.TxtFilterDash = @{ Text='old' }
$ui.TxtDashEmpty = @{}
$ui.BrdDashEmpty = @{}
$script:dashNoticeId = 'new'
Open-DashboardFromNotice
Assert-Equal $script:dashFocusId 'new' 'notice waits for the worker when the PC is missing'
$newRows = @([pscustomobject]@{ Id='old'; State='Succeeded' }, [pscustomobject]@{ Id='new'; State='Stalled' })
$call = $script:pendingDashRefresh
& $call.Done @{ Output=@(@{ Live=$newRows; Cache=@{} }) } $call.Context
Assert-Equal "$($ui.GridDash.SelectedItem.Id)|$script:scrolledId" 'new|new' 'notice selects and reveals the PC once the worker returns'
$script:dashNoticeId = 'removed'
Open-DashboardFromNotice
$call = $script:pendingDashRefresh
& $call.Done @{ Output=@(@{ Live=$newRows; Cache=@{} }) } $call.Context
Assert-Equal $script:dashFocusId $null 'a removed PC cannot steal selection on future refreshes'
$script:dashFilter = 'Attention'
Show-DashboardRows
Assert-Equal "$($ui.GridDash.Items.Count)|$($ui.GridDash.Items[0].Id)" '1|new' 'attention filters stalled deployments'
$ui.TxtFilterDash.Text = 'absent'
Show-DashboardRows
Assert-Equal "$($ui.BrdDashEmpty.Visibility)|$($ui.TxtDashEmpty.Text -like 'No matches*')" 'Visible|True' 'a search with no results explains how to clear it'
$at = [datetime]'2026-12-22 12:56:06'
Assert-Equal (Format-DashboardUpdatedTime -UpdatedAt $at -Now $at.AddSeconds(7)) 'Updated 12:56:06 (7 s ago)' 'the Updated time counts the seconds since the last read'
Assert-Equal (Format-DashboardUpdatedTime -UpdatedAt $at -Now $at.AddMinutes(3)) 'Updated 12:56:06 (3 min ago)' 'an old read shows minutes, so a stopped refresh is visible'
$timer = $dash.Substring($dash.IndexOf('consoleRefreshTimer.Add_Tick'))
Assert-Equal ($timer -match 'TabDashboard\) \{ Show-DashboardUpdatedTime \}') $true 'the one-second timer updates the Updated time on the Dashboard'
Assert-Equal ($timer -match 'nextConsoleRefresh\.Dashboard = \$now\.AddSeconds\(5\)') $true 'the Dashboard reads the status folder every 5 seconds'
Complete-Tests
