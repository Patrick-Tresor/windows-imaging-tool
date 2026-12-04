<#
.SYNOPSIS
    Installs the content service on the server that holds the content root, so WinPE can load the deployment over HTTP.
.DESCRIPTION
    The console keeps this script, the service and contentservice.json (the port from Deploy Settings) in
    <content root>\ContentService. On the server, right-click Install-ContentService.cmd there and pick Run as
    administrator (from the share or from the server's own folder). It:
      - finds the content root's folder on this server (the share's local path),
      - copies the service to C:\ProgramData\ImagingTool\ContentService (administrators and SYSTEM only),
      - makes the SYSTEM task ImagingTool\ContentService, which starts with Windows, and starts it,
      - lets the port in through Windows Firewall (rule "Imaging content service"),
      - checks that the service answers.
    Run it again after updating the tool, or to change the port.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File \\IMAGER\imager\ContentService\Install-ContentService.ps1
#>
[CmdletBinding()]
param([string]$ContentRoot, [int]$Port)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$dest = Join-Path $env:ProgramData 'ImagingTool\ContentService'
$taskName = 'ContentService'
$taskPath = '\ImagingTool\'
$ruleName = 'Imaging content service'

function Write-Step([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

try {
    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run it as administrator: right-click Install-ContentService.cmd, then Run as administrator.'
    }
    Import-Module (Join-Path $here 'ContentService.psm1') -Force

    # The content root: the folder above this one, as a path on this server.
    if (-not $ContentRoot) {
        $above = Split-Path $here -Parent
        if ($above -match '^\\\\([^\\]+)\\([^\\]+)(\\.*)?$') {
            $shareName = $Matches[2]; $rest = "$($Matches[3])".TrimStart('\')
            $share = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue
            if (-not $share) { throw "Run this on the server that has the share $shareName (or pass -ContentRoot D:\Deploy)." }
            $ContentRoot = if ($rest) { Join-Path $share.Path $rest } else { $share.Path }
        } else { $ContentRoot = $above }
    }
    $ContentRoot = $ContentRoot.TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $ContentRoot 'AnswerFiles'))) { throw "$ContentRoot is not a content root (no AnswerFiles folder)." }
    if (-not (Test-Path -LiteralPath (Join-Path $ContentRoot 'config\secrets\answer-key.txt'))) { throw "$ContentRoot has no answer file key yet: open it in the console once, then run this again." }
    if (-not $Port) {
        $cfg = Join-Path $here 'contentservice.json'
        $Port = if (Test-Path -LiteralPath $cfg) { [int](Get-Content -Raw -LiteralPath $cfg | ConvertFrom-Json).port } else { 8080 }
    }
    if ($Port -lt 1 -or $Port -gt 65535) { throw "Port $Port is not a TCP port." }
    Write-Step "Content service for $ContentRoot on port $Port" Cyan

    # Stop the one running now, so its files can be replaced.
    $old = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
    if ($old) { try { Stop-ScheduledTask -TaskName $taskName -TaskPath $taskPath } catch { } ; Start-Sleep -Seconds 2 }

    Write-Step "Copying the service to $dest"
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    foreach ($f in Get-ContentServiceInstallerFiles) {
        $src = Join-Path $here $f
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination $dest -Force }
    }
    # Administrators and SYSTEM only: the task runs these files as SYSTEM.
    & icacls.exe $dest /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null

    Write-Step "Making the task $taskPath$taskName (SYSTEM, at startup)"
    $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$dest\ContentService.ps1`" -Root `"$ContentRoot`" -Port $Port"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

    Write-Step "Letting TCP $Port in through Windows Firewall (rule '$ruleName')"
    Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Any | Out-Null

    Start-ScheduledTask -TaskName $taskName -TaskPath $taskPath
    Write-Step 'Started. Checking that it answers...'
    $key = (Get-Content -Raw -LiteralPath (Join-Path $ContentRoot 'config\secrets\answer-key.txt')).Trim()
    $ok = $false; $last = ''
    for ($i = 0; $i -lt 15 -and -not $ok; $i++) {
        Start-Sleep -Seconds 2
        try { $r = Invoke-ContentServiceRequest -Url "http://localhost:$Port" -Key $key -Op 'ping' -TimeoutSec 5 | ConvertFrom-Json; $ok = [bool]$r.ok }
        catch { $last = $_.Exception.Message }
    }
    if (-not $ok) {
        # Show why: the end of the service's log, or the task's result when it wrote nothing.
        $log = Join-Path $dest 'ContentService.log'
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 5 | ForEach-Object { Write-Step "  log: $_" Yellow } }
        else {
            $info = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
            Write-Step "  The service wrote no log (task result $($info.LastTaskResult))." Yellow
        }
        throw "The service does not answer on port $Port ($last). See $log."
    }
    Write-Step "Done: the content service answers on port $Port. Rebuild the WinPE-only stick (Media tab) so it uses it." Green
    exit 0
} catch {
    Write-Step $_.Exception.Message Red
    exit 1
}
