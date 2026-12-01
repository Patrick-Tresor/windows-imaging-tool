<#
.SYNOPSIS
    Sends the weekly summary of the deployments (Patrick, 2026-12-01) to the Teams channel and mail set on the Deploy
    Settings tab (5. Message when a deploy ends). Run by the scheduled task ImagingTool\WeeklySummary on the console
    PC, Mondays at 8:00, and by the console's Send the summary now button. Writes one line to
    %LOCALAPPDATA%\ImagingConsole\weekly-summary.log each time.
#>
param(
    [Parameter(Mandatory)][string]$ContentRoot,
    [int]$Days = 7
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployStatus.psm1') -Force

$local = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::GetTempPath() }
$logPath = [IO.Path]::Combine($local, 'ImagingConsole', 'weekly-summary.log')
function Write-SummaryLog([string]$Line) {
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($logPath))
        [IO.File]::AppendAllText($logPath, ('{0:yyyy-MM-dd HH:mm:ss} {1}{2}' -f (Get-Date), $Line, [Environment]::NewLine))
    } catch { }
}

try {
    $settings = Get-DeploySettings -ContentRoot $ContentRoot
    $notify = Get-DeployNotifySettings $settings
    if (-not $notify) { Write-SummaryLog 'Not sent: no Teams webhook or mail is set on the Deploy Settings tab.'; Write-Output 'No Teams webhook or mail is set (Deploy Settings, 5).'; exit 2 }
    $folder = Get-StatusFolder -ContentRoot $ContentRoot -Settings $settings
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $ContentRoot -DashboardLogFiles @($live | ForEach-Object LogFile))
    $summary = New-WeeklySummary -Rows (@($live) + @($history)) -Days $Days
    $failed = @(Send-DeployNotice -Notify $notify -Subject $summary.Subject -Body $summary.Body)
    if ($failed) { Write-SummaryLog "Not sent: $($failed -join ' ')"; Write-Output ($failed -join ' '); exit 1 }
    Write-SummaryLog "Sent: $($summary.Subject)"
    Write-Output "Sent: $($summary.Subject)"
} catch {
    Write-SummaryLog "Failed: $($_.Exception.Message)"
    Write-Output "Failed: $($_.Exception.Message)"
    exit 1
}
