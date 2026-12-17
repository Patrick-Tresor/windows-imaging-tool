<#
.SYNOPSIS
    Checks a golden image file for damage: every chunk against the checksums DISM stored at capture, every edition.
.DESCRIPTION
    Runs on the admin PC. The console's Images > right-click > Check image runs it hidden, with its step on the image's
    card (-ProgressFile). The same check runs by itself after every capture and every Update image, before the file is
    published; the deploy does not repeat it (Patrick, 2026-12-17: just apply the image). Use this to make sure an
    image is still right later, for example after it was copied to another server or disk.

    The result goes to Images\<name>.check.json (ImageVersions.psm1, Save-ImageCheckRecord) and shows on the card.
    Nothing in the image is changed.
.EXAMPLE
    .\src\Test-GoldenImage.ps1 -ImagePath D:\DeployShare\Images\Win11-Enterprise.wim
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ImagePath,
    [string]$ProgressFile,  # step-by-step progress for the console
    [string]$LogPath        # default: Test-GoldenImage.log in TEMP
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Format.psm1') -Force

$name = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
$logDir = Get-ImageJobLogFolder -ImagePath $ImagePath -Fallback $env:TEMP
$logPath = if ($LogPath) { $LogPath } else { Join-Path $env:TEMP 'Test-GoldenImage.log' }
Set-DeployLogPath -Path $logPath -New
Start-BuildProgress -Path $ProgressFile -Title "Checking $name" -LogPath $logPath -Steps @(, @('verify', 'Checking the image for damage'))

$status = 'FAILED'
$imageLock = $null
try {
    if (-not [IO.File]::Exists($ImagePath)) { throw "Image not found: $ImagePath" }
    # Held for the whole check, so an update or rollback cannot replace the file while it is being read.
    $imageLock = Lock-Image -ImagePath $ImagePath -Operation 'Check' -OnNote { param($m) Write-DeployLog $m -Level WARN }
    Start-BuildStep 'verify'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Write-DeployLog "Checking $(Split-Path $ImagePath -Leaf) ($(Format-ByteSize ([IO.FileInfo]::new($ImagePath).Length))) for damage"
    try {
        $integrity = Test-ImageIntegrity -ImagePath $ImagePath -OnProgress { param($pct) Set-BuildStepProgress 'verify' -Percent $pct }
    } catch {
        try { Save-ImageCheckRecord -ImagePath $ImagePath -Ok $false -Detail $_.Exception.Message } catch { }
        throw
    }
    Save-ImageCheckRecord -ImagePath $ImagePath -Ok $true -Detail $integrity.Checked
    Write-DeployLog ("Image check passed in {0:hh\:mm\:ss}: {1}" -f $clock.Elapsed, $integrity.Checked)
    Complete-BuildStep 'verify' -Detail $(if ($integrity.NoChecksums) { 'Readable, but it has no checksums to compare' } else { 'No damage found' })
    Stop-BuildProgress
    $status = 'OK'
}
catch {
    Write-DeployLog $_.Exception.Message -Level ERROR
    Stop-BuildProgress -Message $_.Exception.Message
}
finally {
    Unlock-Image $imageLock
    Save-ImageJobLog -LogPath $logPath -Folder $logDir -Kind 'CHECK' -Name $name -Status $status
}

if ($status -eq 'FAILED') { exit 1 }
