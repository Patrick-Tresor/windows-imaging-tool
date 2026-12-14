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
Complete-Tests
