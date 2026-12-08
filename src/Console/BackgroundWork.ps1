# One dispatcher watcher for independent console queries.
$script:consoleCalls = [Collections.Generic.List[object]]::new()
$script:consoleCallTimer = [Windows.Threading.DispatcherTimer]::new()
$script:consoleCallTimer.Interval = [timespan]::FromMilliseconds(150)
$script:consoleCallTimer.Add_Tick({
    foreach ($call in @($script:consoleCalls.ToArray())) {
        # A completion can open a modal window and allow another dispatcher tick.
        if (-not $script:consoleCalls.Contains($call) -or -not $call.Handle.IsCompleted) { continue }
        $result = [pscustomobject]@{ Output = @(); Error = '' }
        try {
            $result.Output = @($call.PowerShell.EndInvoke($call.Handle))
            if ($call.PowerShell.HadErrors) { $result.Error = $call.PowerShell.Streams.Error[0].Exception.Message }
        } catch { $result.Error = $_.Exception.Message }
        finally {
            $call.PowerShell.Dispose()
            [void]$script:consoleCalls.Remove($call)
        }
        if (-not $call.Cancelled) {
            try { & $call.Done $result $call.Context }
            catch { Set-Status $_.Exception.Message }
        }
    }
    if (-not $script:consoleCalls.Count) { $script:consoleCallTimer.Stop() }
})

function Start-ConsoleCall {
    param([Parameter(Mandatory)][scriptblock]$Work, [object[]]$Arguments = @(),
        [Parameter(Mandatory)][scriptblock]$Done, $Context)
    $ps = [powershell]::Create()
    try {
        [void]$ps.AddScript($Work.ToString())
        foreach ($argument in $Arguments) { [void]$ps.AddArgument($argument) }
        $call = @{ PowerShell = $ps; Handle = $ps.BeginInvoke(); Done = $Done; Context = $Context; Cancelled = $false }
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
}
