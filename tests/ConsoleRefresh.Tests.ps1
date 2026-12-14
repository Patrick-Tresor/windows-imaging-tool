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
    $row | ConvertTo-Json | Set-Content (Join-Path $root 'Status/Test.json')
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
    Start-ConsoleAgentRefresh
    $snapshot = Invoke-TestQuery $script:pendingAgentRefresh
    Assert-Equal $snapshot.Rows.Count 0 'the agent worker reads the same empty fixture'
    Assert-Equal (Get-ConsoleDeploymentRows).Live.Count 1 'export uses the same query'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Complete-Tests
