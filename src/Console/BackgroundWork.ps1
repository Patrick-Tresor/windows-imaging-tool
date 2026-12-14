# One dispatcher watcher for independent console queries.
$script:consoleCalls = [Collections.Generic.List[object]]::new()
$script:consoleCallTimer = [Windows.Threading.DispatcherTimer]::new()
$script:consoleCallTimer.Interval = [timespan]::FromMilliseconds(150)
$script:consoleCallTimer.Add_Tick({
    foreach ($call in @($script:consoleCalls.ToArray())) {
        # A completion can open a modal window and allow another dispatcher tick.
        if (-not $script:consoleCalls.Contains($call)) { continue }
        if (-not $call.Handle.IsCompleted) {
            if ($call.Cancelled -or -not $call.Timeout -or $call.Clock.Elapsed.TotalSeconds -lt $call.Timeout) { continue }
            # BeginStop is asynchronous. Retire this runspace so the next refresh can
            # proceed even when a network operation takes a long time to unwind.
            Stop-ConsoleCall $call
            foreach ($name in @($script:consoleRunspaces.Keys)) {
                if ($script:consoleRunspaces[$name] -eq $call.Runspace) {
                    $script:consoleRunspaces.Remove($name)
                    $call.Retired = $true
                }
            }
            try { & $call.Done ([pscustomobject]@{ Output = @(); Error = 'Refresh timed out. Check the connection.' }) $call.Context }
            catch { Show-RefreshProblem $_.Exception.Message }
            continue
        }
        $result = [pscustomobject]@{ Output = @(); Error = '' }
        try {
            $result.Output = @($call.PowerShell.EndInvoke($call.Handle))
            if ($call.PowerShell.HadErrors) { $result.Error = $call.PowerShell.Streams.Error[0].Exception.Message }
        } catch { $result.Error = $_.Exception.Message }
        finally {
            $call.PowerShell.Dispose()
            if ($call.Retired) { $call.Runspace.Dispose() }
            [void]$script:consoleCalls.Remove($call)
        }
        if (-not $call.Cancelled) {
            try { & $call.Done $result $call.Context }
            catch { Show-RefreshProblem $_.Exception.Message }
        }
    }
    if (-not $script:consoleCalls.Count) { $script:consoleCallTimer.Stop() }
})

# Runspaces kept open for the refreshes that repeat every few seconds (agents, Dashboard, USB sticks), so their
# modules are imported once, not at every refresh. One call at a time per runspace: each refresh skips while its
# previous call still runs.
$script:consoleRunspaces = @{}
function Get-ConsoleRunspace([Parameter(Mandatory)][string]$Name) {
    $rs = $script:consoleRunspaces[$Name]
    # A cancelled pipeline may still own its worker during a content-root change.
    if ($rs -and $rs.RunspaceAvailability -ne 'Available') {
        foreach ($call in $script:consoleCalls.ToArray()) {
            if ($call.Runspace -eq $rs -and $call.Cancelled) {
                $call.Retired = $true
                $script:consoleRunspaces.Remove($Name)
                $rs = $null
                break
            }
        }
    }
    if (-not $rs -or $rs.RunspaceStateInfo.State -ne 'Opened') {
        if ($rs) { try { $rs.Dispose() } catch { } }
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $script:consoleRunspaces[$Name] = $rs
    }
    $rs
}

function Start-ConsoleCall {
    param([Parameter(Mandatory)][scriptblock]$Work, [object[]]$Arguments = @(),
        [Parameter(Mandatory)][scriptblock]$Done, $Context,
        # A runspace from Get-ConsoleRunspace: kept after the call (PowerShell.Dispose leaves a runspace it did not create).
        [Management.Automation.Runspaces.Runspace]$Runspace, [int]$TimeoutSeconds = 0)
    $ps = [powershell]::Create()
    if ($Runspace) { $ps.Runspace = $Runspace }
    try {
        [void]$ps.AddScript($Work.ToString())
        foreach ($argument in $Arguments) { [void]$ps.AddArgument($argument) }
        if ($Runspace -and -not $TimeoutSeconds) { $TimeoutSeconds = 60 }
        $call = @{ Timeout = $TimeoutSeconds; Clock = [Diagnostics.Stopwatch]::StartNew(); Runspace = $Runspace; PowerShell = $ps; Handle = $ps.BeginInvoke(); Done = $Done; Context = $Context; Cancelled = $false }
        $script:consoleCalls.Add($call)
        $script:consoleCallTimer.Start()
        $call
    } catch {
        $ps.Dispose()
        throw
    }
}

function Stop-ConsoleCall($Call) {
    if (-not $Call -or $Call.Cancelled) { return }
    $Call.Cancelled = $true
    if (-not $Call.Handle.IsCompleted) { try { $null = $Call.PowerShell.BeginStop($null, $null) } catch { } }
}

function Close-ConsoleCalls {
    $script:consoleCallTimer.Stop()
    foreach ($call in $script:consoleCalls.ToArray()) {
        Stop-ConsoleCall $call
        if ($call.Handle.IsCompleted) { $call.PowerShell.Dispose() }
    }
    $script:consoleCalls.Clear()
    foreach ($rs in @($script:consoleRunspaces.Values)) { try { $rs.CloseAsync() } catch { } }
    $script:consoleRunspaces.Clear()
}
