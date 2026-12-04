<#
.SYNOPSIS
    The content service: lets WinPE load the deployment content over HTTP from this server (ContentService.psm1).
.DESCRIPTION
    Runs as the SYSTEM scheduled task ImagingTool\ContentService that Install-ContentService.ps1 makes, at startup.
    Answers on one TCP port: read only for the images, drivers, apps, tasks, answer files and language packs, writes
    only into Status and Logs, and takes reimage jobs. Every request must be signed with this content root's answer
    file key. Several PCs download at once (one thread each, up to -Threads).
    Log: <this folder>\ContentService.log (kept under 5 MB).
.EXAMPLE
    powershell -File ContentService.ps1 -Root D:\Deploy -Port 8080
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Root,
    [int]$Port = 8080,
    [int]$Threads = 24,
    [string]$LogPath    # default: ContentService.log next to this script
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 leaves $PSScriptRoot empty in param defaults, so paths next to the script are made here.
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $LogPath) { $LogPath = [IO.Path]::Combine($here, 'ContentService.log') }

function Write-ServiceLog([string]$Text) {
    try {
        if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 5MB) {
            Move-Item -LiteralPath $LogPath -Destination "$LogPath.old" -Force
        }
        Add-Content -LiteralPath $LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Text)
    } catch { }
}

# Any error before the service listens goes to the log too (it runs as a hidden SYSTEM task, so nobody sees a window).
trap { Write-ServiceLog "Content service could not start: $($_.Exception.Message) (ContentService.ps1 line $($_.InvocationInfo.ScriptLineNumber))"; exit 1 }

$Root = $Root.TrimEnd('\')
if (-not [IO.Directory]::Exists($Root)) { Write-ServiceLog "Content root $Root not found: stopping"; exit 1 }

# Each request runs in a runspace of its own with the service's modules loaded, so a slow download never holds up
# the next PC.
$modules = @('ContentService.psm1', 'RemoteReimage.psm1') | ForEach-Object { [IO.Path]::Combine($here, $_) }
$iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
$iss.ImportPSModule([string[]]$modules)
$pool = [RunspaceFactory]::CreateRunspacePool(1, $Threads, $iss, $Host)
$pool.Open()

$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://+:$Port/")
try { $listener.Start() }
catch { Write-ServiceLog "Could not listen on port ${Port}: $($_.Exception.Message)"; exit 1 }
Write-ServiceLog "Content service started: $Root on port $Port"

$handler = {
    param($Context, $Root)
    Invoke-ContentServiceHandler -Context $Context -Root $Root
}
$running = [Collections.Generic.List[object]]::new()
try {
    while ($listener.IsListening) {
        $wait = $listener.BeginGetContext($null, $null)
        while (-not $wait.AsyncWaitHandle.WaitOne(1000)) {
            # Meanwhile, collect what finished requests wrote for the log.
            foreach ($r in @($running | Where-Object { $_.Handle.IsCompleted })) {
                try { foreach ($line in $r.Shell.EndInvoke($r.Handle)) { Write-ServiceLog $line } } catch { Write-ServiceLog "Request failed: $($_.Exception.Message)" }
                $r.Shell.Dispose(); [void]$running.Remove($r)
            }
        }
        $context = $listener.EndGetContext($wait)
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($context).AddArgument($Root)
        $running.Add([pscustomobject]@{ Shell = $ps; Handle = $ps.BeginInvoke() })
    }
} catch {
    Write-ServiceLog "Content service stopped: $($_.Exception.Message)"
} finally {
    try { $listener.Stop() } catch { }
    $pool.Close()
}
