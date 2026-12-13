<#
.SYNOPSIS
    Applies Windows updates (.msu or .cab) to a captured golden image, offline, without a recapture.
.DESCRIPTION
    Runs on the admin PC (elevated, Windows 10/11 or Server with DISM). The console's
    Images > Update image... button runs it hidden, with its steps as a card in the Progress window (-ProgressFile).

    For each edition (index) in the image it mounts the image, adds the packages in the
    order given, optionally cleans up the component store, and commits. The serviced image
    is then exported to a new file, which drops the space left behind by the replaced
    components, and replaces the original. The previous version is always moved to
    Images\Previous\ (a version the Versions window can roll back to).

    The work happens in a local folder (-WorkDir), because mounting from a share is slow and
    a mount must be on a local NTFS volume. It needs about three times the image size free.

    -LatestUpdate first finds the newest cumulative update for the image's Windows version in the Microsoft Update
    Catalog and downloads it into the content root's Updates folder (src/UpdateCatalog.psm1). The catalog has no
    API, so this can break when Microsoft changes its pages: the update last downloaded for that Windows release is
    then used (Updates\latest-<build>.json), and the image's row says so. With none, the packages picked by hand are
    added; with none of those either, the error says to download the .msu by hand.

    Order matters: a standalone servicing stack update (SSU) goes before the cumulative
    update, and the .NET cumulative update after it. Windows 11 24H2 "checkpoint" updates
    must all be in the same folder: DISM finds the earlier checkpoint next to the later one.
.EXAMPLE
    .\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim `
        -PackagePath D:\DeployShare\Updates\windows11.0-kb5044284-x64.msu -Cleanup
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ImagePath,
    [string[]]$PackagePath = @(),                     # applied in this order, after -LatestUpdate's
    [switch]$LatestUpdate,                            # download the newest cumulative update first
    [int[]]$Index,                                    # default: every edition in the image
    [switch]$Cleanup,                                 # DISM /StartComponentCleanup after the updates
    [switch]$ResetBase,                               # with -Cleanup: smaller, but the updates can no longer be removed
    [string]$WorkDir = (Join-Path $env:ProgramData 'ImagingConsole\Servicing'), # parent for per-job folders and the update cache
    [switch]$NoPrompt,
    [string]$ProgressFile,                            # step-by-step progress for the console's Progress window
    [string]$LogPath                                  # default: a job-specific log under -WorkDir
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Console\ConsoleData.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'UpdateCatalog.psm1') -Force

function Copy-ImageFileLive {
    # Copies the image to the work folder in 8 MB pieces and moves step -StepId's bar about once a second: '3.1 of
    # 7.8 GB' (a plain Copy-Item showed nothing for minutes).
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$StepId)
    $in = [IO.File]::OpenRead($Source)
    try {
        $out = [IO.File]::Create($Destination)
        try {
            $total = [double]$in.Length
            $buffer = New-Object byte[] (8MB)
            $copied = 0.0
            $clock = [Diagnostics.Stopwatch]::StartNew()
            while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $out.Write($buffer, 0, $read)
                $copied += $read
                if ($clock.ElapsedMilliseconds -ge 1000 -and $total -gt 0) {
                    Set-BuildStepProgress $StepId -Percent (100 * $copied / $total) -Detail ('{0:N1} of {1:N1} GB' -f ($copied / 1GB), ($total / 1GB))
                    $clock.Restart()
                }
            }
        } finally { $out.Dispose() }
    } finally { $in.Dispose() }
}
if (-not $LatestUpdate -and -not $PackagePath) { throw 'Give -PackagePath, -LatestUpdate or both.' }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this from an elevated PowerShell (DISM needs administrator rights).' }

# DISM exit code for a package that does not apply to this image (wrong version, or already superseded).
$notApplicable = @(-2146498530, 2148468766)   # 0x800F081E
$rebootRequired = 3010

$image = Get-Item -LiteralPath $ImagePath
$name = $image.BaseName
$imagesDir = $image.DirectoryName
if ($image.Extension -eq '.swm') { throw "$($image.Name) is a split image (.swm), which this tool no longer uses. Join it into one .wim first (dism /Export-Image /SWMFile)." }
# An .esd (Smallest compression) cannot be mounted: it is exported to a .wim to service, and back to .esd at the end.
$isEsd = $image.Extension -eq '.esd'

# Logs go to the content root's Logs folder when the image is in <root>\Images, so the console shows them.
$contentRoot = Split-Path $imagesDir -Parent
$logDir = if ((Split-Path $imagesDir -Leaf) -eq 'Images' -and (Test-Path (Join-Path $contentRoot 'Logs'))) { Join-Path $contentRoot 'Logs' } else { $WorkDir }
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$logPath = if ($LogPath) { $LogPath } else { Join-Path $WorkDir "Update-OfflineImage-$([guid]::NewGuid().ToString('N')).log" }
Set-DeployLogPath -Path $logPath -New
$steps = @()
if ($LatestUpdate) { $steps += , @('download', 'Downloading the latest cumulative update') }
Start-BuildProgress -Path $ProgressFile -Title "Updating $($image.Name)" -LogPath $logPath -Steps (@($steps) + @(
    @('copy', 'Copying the image to the work folder'), @('update', 'Adding the updates'),
    @('export', 'Exporting the updated image'), @('save', 'Saving it in Images')))

$jobDir = $null
$mounted = $false
$backup = $null
$published = $false
$publishPath = $null
$status = 'FAILED'
$results = @()

# The content root's Updates folder (the dialog's list), or the work folder's cache for an image outside a content root.
$updatesDir = if ((Split-Path $imagesDir -Leaf) -eq 'Images') { Join-Path $contentRoot 'Updates' } else { Join-Path $WorkDir 'Updates' }
$appliedFiles = @()

try {
    if ($LatestUpdate) {
        # Before anything is copied: when the catalog fails, the image is not touched.
        Start-BuildStep 'download'
        $build = (Get-WindowsImage -ImagePath $image.FullName -Index (@(Get-WindowsImage -ImagePath $image.FullName)[0].ImageIndex)).Version
        try {
            $latest = Save-LatestCumulativeUpdate -Build $build -Folder $updatesDir -OnFile {
                param($FileName, $Number, $Count)
                Write-DeployLog "Downloading $FileName ($Number of $Count)"
                Set-BuildStepProgress 'download' -Percent (100 * ($Number - 1) / $Count) -Detail $FileName
            }
            $fromCatalog = $true
        } catch {
            # The catalog page changed or can't be reached: the update downloaded last time for this release, if any.
            $catalogError = $_.Exception.Message
            Write-DeployLog "Microsoft Update Catalog: $catalogError" -Level WARN
            $latest = Get-SavedCumulativeUpdate -Build $build -Folder $updatesDir
            $fromCatalog = $false
            if (-not $latest) {
                $why = "$catalogError Put its .msu from the Microsoft Update Catalog in $updatesDir and pick it in Update image."
                if (-not $PackagePath) { throw $why }
                Write-DeployLog $why -Level WARN
            }
        }
        if ($latest) {
            Write-DeployLog "$(if ($fromCatalog) { 'Latest' } else { "Catalog unreachable: using the last downloaded ($($latest.Saved))" }) cumulative update for build ${build}: $(if ($latest.Title) { $latest.Title } else { $latest.Kb })"
            # The downloaded files go first; a package chosen by hand that is the same file is not added twice.
            $PackagePath = @($latest.Files) + @($PackagePath | Where-Object { [IO.Path]::GetFileName($_) -notin @($latest.Files | ForEach-Object { [IO.Path]::GetFileName($_) }) })
            if ($fromCatalog) { Complete-BuildStep 'download' -Detail $latest.Kb }
            else { Complete-BuildStep 'download' -State failed -Detail "Catalog unreachable: using $($latest.Kb), downloaded $($latest.Saved)" }
        } else {
            Complete-BuildStep 'download' -State failed -Detail 'Catalog unreachable: only the chosen packages are added (What happened has the details)'
        }
    }

    $packages = foreach ($p in $PackagePath) {
        $f = Get-Item -LiteralPath $p
        if ($f.Extension -notin '.msu', '.cab') { throw "$($f.Name) is not an .msu or .cab update package." }
        $f
    }

    $appliedFiles = @($packages | ForEach-Object FullName)
    $jobDir = New-ImagingWorkDirectory -Root $WorkDir -Kind service
    # The checkpoint update (KB5043080 for 24H2 and later) is not added on its own: DISM gets the newest cumulative
    # update and reads the checkpoint from the same folder (adding it alone fails with 0x80070228).
    $plan = Get-CheckpointPlan -Paths @($packages | ForEach-Object FullName)
    if ($plan.Checkpoints) {
        if (-not $plan.Together) {
            # Picked from different folders: both go into one folder of the work folder.
            $together = Join-Path $jobDir 'Packages'
            New-Item -ItemType Directory -Path $together -Force | Out-Null
            foreach ($f in @($plan.Checkpoints) + @($plan.Newest)) { Copy-Item -LiteralPath $f -Destination $together -Force }
            $moved = Join-Path $together ([IO.Path]::GetFileName($plan.Newest))
            $plan.Apply = @($plan.Apply | ForEach-Object { if ($_ -eq $plan.Newest) { $moved } else { $_ } })
        }
        Write-DeployLog ("Checkpoint update {0}: not added on its own, DISM reads it beside {1}" -f (($plan.Checkpoints | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ', '), [IO.Path]::GetFileName($plan.Newest))
        $packages = @($plan.Apply | ForEach-Object { Get-Item -LiteralPath $_ })
    }
    $mountDir = Join-Path $jobDir 'Mount'
    $scratchDir = Join-Path $jobDir 'Scratch'
    $sourceWim = Join-Path $jobDir 'source.wim'
    $outWim = Join-Path $jobDir 'serviced.wim'
    New-Item -ItemType Directory -Path $mountDir, $scratchDir -Force | Out-Null

    $imageBytes = $image.Length
    $drive = Get-PSDrive -Name (Split-Path $jobDir -Qualifier).TrimEnd(':')
    if ($drive.Free -lt ($imageBytes * 3 + 10GB)) {
        throw ('{0} has {1:N0} GB free; servicing this {2:N1} GB image needs about {3:N0} GB. Use -WorkDir on a bigger drive.' -f `
            $drive.Root, ($drive.Free / 1GB), ($imageBytes / 1GB), (($imageBytes * 3 + 10GB) / 1GB))
    }

    # Work on a local copy.
    Write-DeployLog "Copying $($image.Name) to $jobDir"
    Start-BuildStep 'copy' -Detail $jobDir
    if ($isEsd) {
        $esdIndexes = @((Get-WindowsImage -ImagePath $image.FullName).ImageIndex)
        $n = 0
        foreach ($i in $esdIndexes) {
            Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList @('/Export-Image', "/SourceImageFile:$($image.FullName)", "/SourceIndex:$i",
                "/DestinationImageFile:$sourceWim", '/Compress:max', '/CheckIntegrity') -OnProgress {
                param($pct)
                if ($null -ne $pct) { Set-BuildStepProgress 'copy' -Percent (100 * ($n + $pct / 100) / $esdIndexes.Count) -Detail "Unpacking the .esd: $pct%" }
            }
            $n++
        }
    } else {
        Copy-ImageFileLive -Source $image.FullName -Destination $sourceWim -StepId 'copy'
    }
    Set-ItemProperty -LiteralPath $sourceWim -Name IsReadOnly -Value $false
    Complete-BuildStep 'copy'

    $editions = @(Get-WindowsImage -ImagePath $sourceWim)
    $targets = if ($Index) { @($editions | Where-Object ImageIndex -in $Index) } else { $editions }
    if (-not $targets) { throw "Index $($Index -join ', ') is not in $($image.Name)." }

    Write-DeployLog ("Updating {0} ({1}) with: {2}" -f $image.Name, (($targets | ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" }) -join '; '), ($packages.Name -join ', '))
    if (-not $NoPrompt -and (Read-Host 'Type YES to start') -ne 'YES') { Write-DeployLog 'Cancelled by operator' -Level WARN; $status = 'CANCELLED'; return }

    Start-BuildStep 'update'
    $done = 0
    # Each edition: mount, one DISM run per package, the cleanup, the save. The bar moves after each, and the detail
    # says which (Patrick, 2026-12-12: show that it is doing something).
    $phases = 2 + $packages.Count + $(if ($Cleanup) { 1 } else { 0 })
    $edition = { param($t) if ($targets.Count -gt 1) { "Edition $($done + 1) of $($targets.Count): $($t.ImageName)" } else { "$($t.ImageName)" } }
    $phase = { param($t, [double]$k, [string]$what) Set-BuildStepProgress 'update' -Percent (100 * ($done + $k / $phases) / $targets.Count) -Detail "$(& $edition $t) - $what" }
    # Each DISM run: its own percentage moves the bar and shows in the detail while it works (Patrick, 2026-12-13:
    # "make it live"), read every 2 s from what DISM prints.
    $live = {
        param($t, [int]$k, [string]$what, [string[]]$dismArgs, [switch]$NoThrow)
        & $phase $t $k $what
        Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $dismArgs -NoThrow:$NoThrow -OnProgress {
            param($pct)
            if ($null -ne $pct) { & $phase $t ($k + [Math]::Min(100, $pct) / 100) "$what $pct%" }
        }
    }
    foreach ($t in $targets) {
        $before = (Get-WindowsImage -ImagePath $sourceWim -Index $t.ImageIndex).Version
        Write-DeployLog "Mounting index $($t.ImageIndex) ($($t.ImageName), build $before)"
        & $live $t 0 'mounting' @('/Mount-Image', "/ImageFile:$sourceWim", "/Index:$($t.ImageIndex)", "/MountDir:$mountDir")
        $mounted = $true

        $k = 1
        foreach ($pkg in $packages) {
            $kb = if ($pkg.Name -match '(?i)kb(\d{6,8})') { "KB$($Matches[1])" } else { $pkg.BaseName }
            $code = & $live $t $k $(if ($packages.Count -gt 1) { "adding $kb ($k of $($packages.Count))" } else { "adding $kb" }) `
                @("/Image:$mountDir", '/Add-Package', "/PackagePath:$($pkg.FullName)", "/ScratchDir:$scratchDir") -NoThrow
            $code = @($code)[-1]
            $k++
            $result = if ($code -eq 0 -or $code -eq $rebootRequired) { 'Installed' }
                      elseif ($code -in $notApplicable) { 'Not applicable' }
                      else { throw ("Adding {0} to index {1} failed with DISM code 0x{2:X8}. See {3}." -f $pkg.Name, $t.ImageIndex, $code, $logPath) }
            $level = if ($result -eq 'Installed') { 'INFO' } else { 'WARN' }
            Write-DeployLog "$($pkg.Name): $result" -Level $level
            $results += [pscustomobject]@{ index = $t.ImageIndex; package = $pkg.Name; result = $result }
        }

        if ($Cleanup) {
            $cleanupArgs = @("/Image:$mountDir", '/Cleanup-Image', '/StartComponentCleanup', "/ScratchDir:$scratchDir")
            if ($ResetBase) { $cleanupArgs += '/ResetBase' }
            & $live $t $k 'cleaning up replaced components' $cleanupArgs
            $k++
        }

        & $live $t $k 'saving the edition' @('/Unmount-Image', "/MountDir:$mountDir", '/Commit')
        $mounted = $false
        $after = (Get-WindowsImage -ImagePath $sourceWim -Index $t.ImageIndex).Version
        Write-DeployLog "Index $($t.ImageIndex): build $before -> $after"
        $done++
    }
    Complete-BuildStep 'update' -Detail ('{0} installed, {1} not applicable' -f @($results | Where-Object result -eq 'Installed').Count, @($results | Where-Object result -ne 'Installed').Count)

    # Exporting every edition to a fresh file drops the replaced components still stored in the old one.
    Start-BuildStep 'export'
    $n = 0
    foreach ($e in $editions) {
        $what = if ($editions.Count -gt 1) { "Edition $($n + 1) of $($editions.Count): $($e.ImageName)" } else { "$($e.ImageName)" }
        Set-BuildStepProgress 'export' -Percent (100 * $n / $editions.Count) -Detail $what
        Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList @('/Export-Image', "/SourceImageFile:$sourceWim", "/SourceIndex:$($e.ImageIndex)",
            "/DestinationImageFile:$outWim", '/Compress:max', '/CheckIntegrity') -OnProgress {
            param($pct)
            if ($null -ne $pct) { Set-BuildStepProgress 'export' -Percent (100 * ($n + [Math]::Min(100, $pct) / 100) / $editions.Count) -Detail "$what $pct%" }
        }
        $n++
    }
    if (@(Get-WindowsImage -ImagePath $outWim).Count -ne $editions.Count) { throw 'The exported image is missing editions; the original was left unchanged.' }
    $builds = @(Get-WindowsImage -ImagePath $outWim | ForEach-Object { (Get-WindowsImage -ImagePath $outWim -Index $_.ImageIndex).Version } | Select-Object -Unique)
    $outFile = $outWim
    if ($isEsd) {
        Write-DeployLog 'Compressing the updated image back to .esd (Smallest)'
        $outFile = Convert-ImageToEsd -WimPath $outWim
    }

    Complete-BuildStep 'export' -Detail "build $($builds -join ', ')"
    Start-BuildStep 'save' -Detail $imagesDir
    # Copy to the destination volume before touching the current image. One swap publishes the new image and archives the old.
    $publishPath = Join-Path $imagesDir ".serviced-$([guid]::NewGuid().ToString('N')).tmp"
    Write-DeployLog "Staging the updated image in $imagesDir"
    [IO.File]::Copy($outFile, $publishPath)
    $kept = Save-ImageVersion -ImagePath $image.FullName -ReplacementPath $publishPath -Reason 'Replaced by an offline update' -Note ($packages.Name -join ', ')
    $published = $true
    $backup = $kept.Folder
    Write-DeployLog "Kept the previous version in $backup"

    Add-ImageServicingRecord -ImagePath $image.FullName -Results $results `
        -Builds $builds `
        -Cleanup:$Cleanup -ResetBase:$ResetBase
    if ((Split-Path $imagesDir -Leaf) -eq 'Images') {
        try {
            $pruned = @(Invoke-ImageVersionRetention -ContentRoot $contentRoot -ImagePath $image.FullName)
            if ($pruned) { Write-DeployLog "Deleted older versions beyond the keep limit: $(($pruned.Version) -join ', ')" }
        } catch { Write-DeployLog "Could not apply the keep limit: $($_.Exception.Message)" -Level WARN }
    }
    Write-DeployLog "Updated $($image.Name). Answer files that use it get the updates on the next deploy."
    # The image has them now: the update files in the Updates folder are deleted, so the folder is empty for the next
    # update and the dialog does not add them again (Patrick, 2026-12-13). Only after the image was saved; a failed
    # update keeps them for the next try.
    $removed = Remove-AppliedUpdateFiles -Folder $updatesDir -Paths $appliedFiles
    if ($removed.Deleted) { Write-DeployLog "Deleted from ${updatesDir}: $($removed.Deleted -join ', ')" }
    if ($removed.Failed) { Write-DeployLog "Could not delete from ${updatesDir} (in use?): $($removed.Failed -join ', ')" -Level WARN }
    Complete-BuildStep 'save' -Detail $(if ($backup) { 'Previous version kept' } else { '' })
    Stop-BuildProgress
    $status = 'OK'
}
catch {
    Write-DeployLog $_.Exception.Message -Level ERROR
    Stop-BuildProgress -Message $_.Exception.Message
    if ($mounted) { $mounted = (Invoke-Native dism.exe -NoThrow -ArgumentList @('/Unmount-Image', "/MountDir:$mountDir", '/Discard')) -ne 0 }
    if ($published) { Write-DeployLog "The image was replaced before the error. The previous version is in $backup." -Level WARN }
}
finally {
    if ($publishPath) { Remove-Item -LiteralPath $publishPath -Force -ErrorAction SilentlyContinue }
    if ($jobDir -and -not $mounted) { Remove-Item -LiteralPath $jobDir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($mounted) { Write-DeployLog "DISM still has an image mounted at $mountDir. The job directory was kept for recovery." -Level WARN }
    if ($status -ne 'CANCELLED') {
        Copy-Item $logPath (Join-Path $logDir ("SERVICE-{0}_{1:yyyyMMdd-HHmm}_{2}.log" -f $name, (Get-Date), $status)) -ErrorAction SilentlyContinue
    }
}

if ($status -eq 'FAILED') { exit 1 }
