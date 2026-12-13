<#
.SYNOPSIS
    Runs one FIRSTLOGON task from the task library when the first user logs on (unattend FirstLogonCommands).
.DESCRIPTION
    Deploy-Image.ps1 copies this, TaskPack.psm1, LibraryPack.psm1, logon-tasks.json and each task's folder to
    C:\ProgramData\ImagingTool\Tasks. Runs as the user who logs on, with the task's timeout and success codes,
    and logs to C:\Windows\Temp\Task-<name>-<user>.log (the user's %TEMP% when that folder can't be written).
#>
param([Parameter(Mandatory)][int]$Index, [switch]$AfterFirstBoot)
$ErrorActionPreference = 'Continue'
# Give Windows its first-logon command back promptly if the task has to wait for first boot.
$pending = Join-Path $PSScriptRoot 'firstboot.pending'
if (-not $AfterFirstBoot -and (Test-Path -LiteralPath $pending)) {
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Index $Index -AfterFirstBoot"
    Start-Process -FilePath powershell.exe -ArgumentList $arguments -WindowStyle Hidden -ErrorAction Stop
    exit 0
}
# At most 2 hours: a first boot that never finishes (it stopped, or kept failing) must not hold the task forever.
$waitUntil = (Get-Date).AddHours(2)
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
    Add-Content -Path $log -Value ('{0:yyyy-MM-dd HH:mm:ss} First boot had not finished after 2 hours: running this task anyway' -f (Get-Date)) -Encoding UTF8 -ErrorAction SilentlyContinue
}
$folder = Join-Path $PSScriptRoot $def.name
$r = try { Invoke-TaskPack -Definition $def -Folder $folder -ExtraArguments $t.arguments -LogPath $log -Log { param($m) } }
     catch { [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; Message = $_.Exception.Message } }
Add-Content -Path $log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}: {2}' -f (Get-Date), $r.Status, $r.Message) -Encoding UTF8 -ErrorAction SilentlyContinue
exit $(if ($r.Status -eq 'Succeeded') { 0 } else { 1 })
