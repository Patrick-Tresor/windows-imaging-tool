<#
.SYNOPSIS
    Lists what changed between an earlier version of an image and the current one: Windows build, updates, Store apps
    and installed programs (Patrick, 2026-12-01).
.DESCRIPTION
    Runs on the admin PC, hidden, from Images > Versions > Compare with current, with its steps in the image's row.
    Each image is mounted read-only once (a few minutes); what it holds is kept as <image>.inventory.json next to it, so
    comparing again is instant. The result stays in Logs\COMPARE-<name>_<date>.txt (or -ReportPath); run by hand it
    opens in Notepad, from the console (-NoOpen) in the console's Details window.
.EXAMPLE
    .\src\Compare-ImageVersions.ps1 -ImagePath D:\DeployShare\Images\Win11-Enterprise.wim -Version 20261022-1530
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ImagePath,
    [Parameter(Mandatory)][string]$Version,   # the earlier version to compare with the current image
    [switch]$NoOpen,
    [string]$ReportPath,   # where to save the changes (the console names it, to show it when the compare ends)
    [string]$ProgressFile,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageInventory.psm1') -Force

$name = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
$imagesDir = Split-Path $ImagePath -Parent
$contentRoot = Split-Path $imagesDir -Parent
$logDir = if ((Split-Path $imagesDir -Leaf) -eq 'Images' -and (Test-Path (Join-Path $contentRoot 'Logs'))) { Join-Path $contentRoot 'Logs' } else { $env:TEMP }
$logPath = if ($LogPath) { $LogPath } else { Join-Path $env:TEMP 'Compare-ImageVersions.log' }
Set-DeployLogPath -Path $logPath -New
Start-BuildProgress -Path $ProgressFile -Title "Comparing $name with $Version" -LogPath $logPath `
    -Steps @(@('old', "Reading version $Version"), @('new', 'Reading the current image'), @('compare', 'Listing the changes'))

function Get-Inventory([string]$Path, [string]$Label) {
    $cached = Read-ImageInventory -ImagePath $Path
    if ($cached) { Write-DeployLog "$Label`: read from $(Split-Path (Get-ImageInventoryPath $Path) -Leaf)"; return $cached }
    $mount = Join-Path $env:TEMP ("ImagingInventory-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($mount)
    Write-DeployLog "$Label`: mounting $Path read-only at $mount"
    $mounted = $false
    try {
        $null = Mount-WindowsImage -ImagePath $Path -Index 1 -Path $mount -ReadOnly -ErrorAction Stop
        $mounted = $true
        $inv = Get-MountedImageInventory -MountPath $mount
        Write-DeployLog ("$Label`: build {0}, {1} update(s), {2} Store app(s), {3} program(s)" -f $inv.build, @($inv.updates).Count, @($inv.apps).Count, @($inv.programs).Count)
        try { Save-ImageInventory -ImagePath $Path -Inventory $inv } catch { Write-DeployLog "Could not keep the inventory next to the image: $($_.Exception.Message)" -Level WARN }
        $inv
    } finally {
        if ($mounted) { try { $null = Dismount-WindowsImage -Path $mount -Discard -ErrorAction Stop } catch { Write-DeployLog "Dismount failed: $($_.Exception.Message). Run dism /Cleanup-Mountpoints." -Level WARN } }
        Remove-Item -LiteralPath $mount -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$status = 'FAILED'
try {
    $old = @(Get-ImageVersions -ImagePath $ImagePath | Where-Object Version -eq $Version)[0]
    if (-not $old) { throw "Version $Version of $(Split-Path $ImagePath -Leaf) was not found in $imagesDir\Previous." }
    if (-not (Test-Path -LiteralPath $ImagePath)) { throw "$ImagePath is not there." }
    Start-BuildStep 'old'
    $before = Get-Inventory -Path $old.ImagePath -Label "Version $Version"
    Complete-BuildStep 'old'
    Start-BuildStep 'new'
    $after = Get-Inventory -Path $ImagePath -Label 'Current image'
    Complete-BuildStep 'new'
    Start-BuildStep 'compare'
    $text = Format-ImageComparison -Comparison (Compare-ImageInventory -Old $before -New $after) -OldLabel "$name version $Version" -NewLabel "the current $name"
    $report = if ($ReportPath) { $ReportPath } else { Join-Path $logDir ("COMPARE-{0}_{1:yyyyMMdd-HHmm}.txt" -f $name, (Get-Date)) }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($report))
    [IO.File]::WriteAllText($report, $text, (New-Object Text.UTF8Encoding $true))
    Write-DeployLog "Changes saved to $report"
    Complete-BuildStep 'compare' -Detail (Split-Path $report -Leaf)
    Stop-BuildProgress
    if (-not $NoOpen) { Start-Process -FilePath notepad.exe -ArgumentList "`"$report`"" }
    $status = 'OK'
}
catch {
    Write-DeployLog $_.Exception.Message -Level ERROR
    Stop-BuildProgress -Message $_.Exception.Message
}
if ($status -eq 'FAILED') { exit 1 }
