<#
.SYNOPSIS
    Runs one FIRSTLOGON task from the task library when the first user logs on (unattend FirstLogonCommands).
.DESCRIPTION
    Deploy-Image.ps1 copies this, TaskPack.psm1, LibraryPack.psm1, logon-tasks.json and each task's folder to
    C:\ProgramData\ImagingTool\Tasks. Runs as the user who logs on, with the task's timeout and success codes,
    and logs to C:\Windows\Temp\Task-<name>-<user>.log (the user's %TEMP% when that folder can't be written).

    A FIRSTLOGON task runs after first boot (its apps and FIRSTBOOT tasks), which it may need. It waits for first boot
    at most -WaitSeconds (2 hours); when first boot still has not finished then, the task is NOT run: its log says
    Failed and why, and it exits 1 (2026-12-13 list, item 12). Running it anyway could act on a PC first boot left
    half done.
#>
param([Parameter(Mandatory)][int]$Index, [switch]$AfterFirstBoot, [int]$WaitSeconds = 7200)
$ErrorActionPreference = 'Continue'
# Give Windows its first-logon command back promptly if the task has to wait for first boot.
$pending = Join-Path $PSScriptRoot 'firstboot.pending'
if (-not $AfterFirstBoot -and (Test-Path -LiteralPath $pending)) {
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Index $Index -AfterFirstBoot -WaitSeconds $WaitSeconds"
    Start-Process -FilePath powershell.exe -ArgumentList $arguments -WindowStyle Hidden -ErrorAction Stop
    exit 0
}
# At most 2 hours: a first boot that never finishes (it stopped, or kept failing) must not hold the task forever.
$waitUntil = (Get-Date).AddSeconds($WaitSeconds)
while ((Test-Path -LiteralPath $pending) -and (Get-Date) -lt $waitUntil) { Start-Sleep -Seconds 5 }
$waitedOut = Test-Path -LiteralPath $pending
Import-Module (Join-Path $PSScriptRoot 'TaskPack.psm1') -Force
# Assigned first: Windows PowerShell 5.1's ConvertFrom-Json writes a JSON array as one object, so @(...) around
# the pipeline would wrap it again.
$all = Get-Content -Raw (Join-Path $PSScriptRoot 'logon-tasks.json') | ConvertFrom-Json
$t = @($all)[$Index]
$def = ConvertTo-TaskDefinition -Name $t.name -Json $t.task
$log = "$env:WINDIR\Temp\$(Get-TaskLogName $def.name -Suffix $env:USERNAME)"
try { [IO.File]::AppendAllText($log, '') } catch { $log = Join-Path $env:TEMP (Get-TaskLogName $def.name) }
if ($waitedOut) {
    # Not run: it depends on first boot, which did not finish. A failure, not a silent skip.
    $hours = [Math]::Round($WaitSeconds / 3600, 1)
    Add-Content -Path $log -Value ('{0:yyyy-MM-dd HH:mm:ss} Failed: not run, first boot had not finished after {1} hour(s) (see C:\Windows\Temp\FirstBoot.log). Run the task by hand once first boot is done.' -f (Get-Date), $hours) -Encoding UTF8 -ErrorAction SilentlyContinue
    exit 1
}
$folder = Join-Path $PSScriptRoot $def.name
$r = try { Invoke-TaskPack -Definition $def -Folder $folder -ExtraArguments $t.arguments -LogPath $log -Log { param($m) } }
     catch { [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; Message = $_.Exception.Message } }
Add-Content -Path $log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}: {2}' -f (Get-Date), $r.Status, $r.Message) -Encoding UTF8 -ErrorAction SilentlyContinue
exit $(if ($r.Status -eq 'Succeeded') { 0 } else { 1 })
