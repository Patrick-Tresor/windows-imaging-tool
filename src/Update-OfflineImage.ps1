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
    then used from Updates\Catalog\<build> with a warning. With none, the packages picked by hand are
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
    [switch]$Reinstall,                               # add updates again even when the image's history says it has them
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
    # Copy to a new work or staging file. Keep the last percent for verification and publication.
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$StepId)
    $in = [IO.File]::OpenRead($Source)
    try {
        $out = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $total = [double]$in.Length
            $buffer = New-Object byte[] (8MB)
            $copied = 0.0
            $clock = [Diagnostics.Stopwatch]::StartNew()
            while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $out.Write($buffer, 0, $read)
                $copied += $read
                if ($clock.ElapsedMilliseconds -ge 1000 -or $copied -eq $total) {
                    Set-BuildStepProgress $StepId -Percent (99 * $copied / $total) -Detail ('{0:N1} of {1:N1} GB' -f ($copied / 1GB), ($total / 1GB))
                    $clock.Restart()
                }
            }
            if ($copied -ne $total -or $copied -eq 0) { throw "Incomplete image copy from $Source." }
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
# Another console can publish a capture or rollback while this job works on its local copy.
$imageBytes = $image.Length
$originalTime = $image.LastWriteTimeUtc
$assertUnchanged = {
    $now = Get-Item -LiteralPath $image.FullName -ErrorAction Stop
    if ($now.Length -ne $imageBytes -or $now.LastWriteTimeUtc -ne $originalTime) {
        throw "The source image changed during servicing. Discarding this job's changes. Refresh Images and try again."
    }
}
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
$cache = $null
$imageLock = $null
$cacheLock = $null

try {
    # One console at a time changes an image: another console's update, capture or rollback of it stops this one.
    $imageLock = Lock-Image -ImagePath $image.FullName -Operation 'Update image' -OnNote { param($m) Write-DeployLog $m -Level WARN }
    $latest = $null
    $fromCatalog = $false
    $original = @(Get-VerifiedImageEditions -ImagePath $image.FullName)
    foreach ($requested in $Index) {
        if ($requested -notin $original.ImageIndex) { throw "Index $requested is not in $($image.Name)." }
    }
    $indices = @($original | Where-Object { -not $Index -or $_.ImageIndex -in $Index })
    if (-not $indices) { throw "No selected edition in $($image.Name)." }
    $info = Get-WindowsImage -ImagePath $image.FullName -Index $indices[0].ImageIndex
    $build = $info.Version
    if (-not $build -or [string]::IsNullOrWhiteSpace("$($info.Architecture)")) { throw 'Cannot verify the Windows build and architecture.' }
    if ($LatestUpdate -and "$($info.Architecture)" -notin '9', 'amd64', 'x64') {
        throw 'Automatic catalog lookup supports x64 images. Turn it off and select packages for this architecture.'
    }
    foreach ($edition in @($indices | Select-Object -Skip 1)) {
        $other = Get-WindowsImage -ImagePath $image.FullName -Index $edition.ImageIndex
        if ($other.Architecture -ne $info.Architecture -or ([version]$other.Version).Build -ne ([version]$build).Build) {
            throw 'Select editions with the same build and architecture for one update job.'
        }
    }
    # A KB an earlier update job installed in every selected edition is not downloaded or added again
    # (Patrick, 2026-12-13: the 4 GB KB5143899 was downloaded again for an image that already had it).
    # The history is read once, before the image file is replaced, so the record written after the swap keeps it.
    $priorHistory = @(Get-ImageServicingHistory -ImagePath $image.FullName)
    $have = @(if (-not $Reinstall) { Get-ImageInstalledKBs -ImagePath $image.FullName -Index @($indices.ImageIndex) -History $priorHistory })
    if ($Reinstall) { Write-DeployLog 'Reinstall anyway: updates the image history lists as installed are added again.' }
    if ($LatestUpdate) {
        # Before anything is copied: when the catalog fails, the image is not touched.
        Start-BuildStep 'download'
        # Top-level MSUs are manual choices. Automatic downloads never become manual selections on a later job.
        $cache = Join-Path (Join-Path $updatesDir 'Catalog') (([version]$build).ToString(3))
        # Hold the build's cache through staging and cleanup, including jobs on other images.
        [void][IO.Directory]::CreateDirectory($cache)
        try { $cacheLock = [IO.File]::Open((Join-Path $cache 'servicing.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch { throw "Cannot lock the update cache at $cache. Retry after other updates finish. $($_.Exception.Message)" }
        $alreadyHas = $null
        try {
            $found = Find-LatestCumulativeUpdate -Build $build
            if ($found.Kb -and $found.Kb -in $have) {
                $alreadyHas = $found
            } else {
                $latest = Save-LatestCumulativeUpdate -Build $build -Folder $cache -Find { param($Build) $found }.GetNewClosure() -OnFile {
                    param($FileName, $Number, $Count)
                    Write-DeployLog "Downloading $FileName ($Number of $Count)"
                    Set-BuildStepProgress 'download' -Percent (100 * ($Number - 1) / $Count) -Detail $FileName
                }
            }
            $fromCatalog = $true
        } catch {
            # The catalog page changed or can't be reached: the update downloaded last time for this release, if any.
            $catalogError = $_.Exception.Message
            $latest = Get-SavedCumulativeUpdate -Build $build -Folder $cache
            if (-not $latest) { $latest = Get-SavedCumulativeUpdate -Build $build -Folder $updatesDir }
            if ($latest -and $latest.Kb -in $have) { $alreadyHas = $latest; $latest = $null }
            # Never "up to date" from cached info alone: a newer update may be out that the catalog could not show
            # (2026-12-13 list, item 7).
            $fallback = if ($alreadyHas) { "Catalog unreachable, used cached info: the image has $($alreadyHas.Kb), the last one downloaded ($($alreadyHas.Saved)). A newer update may exist." }
                        elseif ($latest) { "Catalog unreachable, used cached info: $($latest.Kb) from $($latest.Saved)." } elseif ($PackagePath) { 'Catalog unreachable: using manual packages only.' }
            Write-DeployLog "Microsoft Update Catalog: $catalogError $fallback" -Level WARN
            $fromCatalog = $false
            if (-not $latest -and -not $alreadyHas) {
                $why = "$catalogError Put its .msu from the Microsoft Update Catalog in $updatesDir and pick it in Update image."
                if (-not $PackagePath) { throw $why }
            }
        }
        if ($alreadyHas) {
            # Ignore a standalone checkpoint left behind after the target was installed.
            $pick = Select-ManualUpdatePackages -Paths @($PackagePath)
            if ($pick.Skipped) { Write-DeployLog "Already has $($alreadyHas.Kb). Skipped: $($pick.Skipped -join ', ')" }
            $PackagePath = @($pick.Keep)
            $has = if ($fromCatalog) { "Already has $($alreadyHas.Kb)" } else { 'Catalog unreachable, used cached info' }
            Write-DeployLog "$($image.Name) already has $($alreadyHas.Kb)$(if ($alreadyHas.Title) { " ($($alreadyHas.Title))" }), installed by an earlier update: not downloaded or added again."
            Complete-BuildStep 'download' -State skipped -Detail $has
        }
        elseif ($latest) {
            Write-DeployLog "$(if ($fromCatalog) { 'Latest' } else { "Catalog unreachable: using the last downloaded ($($latest.Saved))" }) cumulative update for build ${build}: $(if ($latest.Title) { $latest.Title } else { $latest.Kb })"
            # Standalone servicing stack updates must precede the catalog bundle.
            # Only drop an exact repeat. Equal filenames in different folders are checked below.
            # A Windows cumulative update left in Updates (an earlier failed update) is replaced by the catalog's.
            $pick = Select-ManualUpdatePackages -Paths @($PackagePath) -CatalogFiles @($latest.Files)
            if ($pick.Skipped) { Write-DeployLog "Left out, the catalog's $($latest.Kb) replaces them (delete them from ${updatesDir}): $($pick.Skipped -join ', ')" -Level WARN }
            $manual = @($pick.Keep)
            $stack = @($manual | Where-Object { [IO.Path]::GetFileName($_) -match '(^|[-_.])ssu([-_.]|$)' })
            $PackagePath = $stack + @($latest.Files) + @($manual | Where-Object { $_ -notin $stack })
            if ($fromCatalog) { Complete-BuildStep 'download' -Detail $latest.Kb }
            else { Complete-BuildStep 'download' -State reused -Detail $fallback }
        } else {
            Complete-BuildStep 'download' -State skipped -Detail $fallback
        }
    }

    # A package picked by hand (or left in Updates) whose KB the image already has is left out as well.
    $repeat = @($PackagePath | Where-Object { $_ -and $_ -notin @($latest.Files) -and (Get-UpdateKB ([IO.Path]::GetFileName($_))) -in $have })
    if ($repeat) {
        Write-DeployLog "Left out, the image already has them: $(($repeat | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ', ')"
        $PackagePath = @($PackagePath | Where-Object { $_ -notin $repeat })
    }
    if (-not @($PackagePath | Where-Object { $_ }).Count) {
        # Nothing left to add: the image is left as it is, with no new version and no history entry. Only the catalog
        # itself can say the image is up to date; with cached info the log and the card say so (2026-12-13 list, item 7).
        $checked = $LatestUpdate -and $fromCatalog
        $why = if (-not $LatestUpdate) { 'Selected packages already installed' } elseif ($checked) { 'Image already up to date' } else { 'Catalog unreachable, used cached info' }
        foreach ($step in 'copy', 'update', 'export', 'save') { Complete-BuildStep $step -State skipped -Detail $why }
        if (-not $LatestUpdate) { Write-DeployLog "$why. The image was not changed." }
        elseif ($checked) { Write-DeployLog "$($image.Name) is already up to date. The image was not changed." }
        else { Write-DeployLog "Catalog unreachable, used cached info: $($image.Name) has every update downloaded so far, but a newer one may exist. The image was not changed. Try Update image again when the Microsoft Update Catalog can be reached." -Level WARN }
        Stop-BuildProgress
        $status = 'OK'
        return
    }

    $packages = foreach ($p in $PackagePath) {
        $f = Get-Item -LiteralPath $p
        if ($f.PSIsContainer -or $f.Length -eq 0) { throw "Empty or invalid package: $p" }
        if ($f.Extension -notin '.msu', '.cab') { throw "$($f.Name) is not an .msu or .cab update package." }
        $f
    }

    # Preserve the source file metadata before staging and check it again before cleanup.
    $inputs = @($packages)
    if (@($inputs | Group-Object Name | Where-Object { @($_.Group.FullName | Select-Object -Unique).Count -gt 1 }).Count) {
        throw 'Two packages have the same filename in different folders. Select a single copy.'
    }
    $jobDir = New-ImagingWorkDirectory -Root $WorkDir -Kind service
    # The checkpoint update (KB5043080 for 24H2 and later) is not added on its own: DISM gets the newest cumulative
    # update and reads the checkpoint from the same folder (adding it alone fails with 0x80070228).
    $plan = Get-CheckpointPlan -Paths @($packages | ForEach-Object FullName) -Build $build -Architecture $info.Architecture -CatalogKb $latest.Kb -CatalogFiles $latest.Files
    if ($plan.Newest) {
        # Isolate the bundle from unrelated updates in the shared download cache.
        $together = Join-Path $jobDir 'Packages'
        New-Item -ItemType Directory -Path $together -Force | Out-Null
        foreach ($f in @($plan.Checkpoints) + @($plan.Newest)) { Copy-Item -LiteralPath $f -Destination $together -Force }
        $moved = Join-Path $together ([IO.Path]::GetFileName($plan.Newest))
        $plan.Apply = @($plan.Apply | ForEach-Object { if ($_ -eq $plan.Newest) { $moved } else { $_ } })
        if ($plan.Checkpoints) {
            Write-DeployLog ("Checkpoint update {0}: not added on its own, DISM reads it beside {1}" -f (($plan.Checkpoints | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ', '), [IO.Path]::GetFileName($plan.Newest))
        }
    }
    $packages = @($plan.Apply | ForEach-Object { Get-Item -LiteralPath $_ })
    $mountDir = Join-Path $jobDir 'Mount'
    $scratchDir = Join-Path $jobDir 'Scratch'
    $sourceWim = Join-Path $jobDir 'source.wim'
    $outWim = Join-Path $jobDir 'serviced.wim'
    New-Item -ItemType Directory -Path $mountDir, $scratchDir -Force | Out-Null

    $drive = Get-PSDrive -Name (Get-Item -LiteralPath $jobDir).PSDrive.Name
    if ($drive.Free -lt ($imageBytes * 3 + 10GB)) {
        throw ('{0} has {1:N0} GB free; servicing this {2:N1} GB image needs about {3:N0} GB. Use -WorkDir on a bigger drive.' -f `
            $drive.Root, ($drive.Free / 1GB), ($imageBytes / 1GB), (($imageBytes * 3 + 10GB) / 1GB))
    }

    # Work on a local copy.
    Write-DeployLog "Copying $($image.Name) to $jobDir"
    Start-BuildStep 'copy' -Detail $jobDir
    if ($isEsd) {
        $esdIndexes = @($original.ImageIndex)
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

    $editions = @(Get-VerifiedImageEditions -ImagePath $sourceWim -Expected $original)
    $targets = @($editions | Where-Object { -not $Index -or $_.ImageIndex -in $Index })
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

        if (-not ($results | Where-Object { $_.index -eq $t.ImageIndex -and $_.result -eq 'Installed' })) {
            & $live $t $k 'no applicable updates' @('/Unmount-Image', "/MountDir:$mountDir", '/Discard')
            $mounted = $false
            $done++
            continue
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

    if (-not ($results | Where-Object result -eq 'Installed')) {
        # A servicing attempt belongs in the history but must not replace or redate the image.
        & $assertUnchanged
        $reason = 'No packages applied. The original image was left unchanged.'
        Write-DeployLog $reason -Level WARN
        Add-ImageServicingRecord -ImagePath $image.FullName -Results $results -Captured $image.LastWriteTime -History $priorHistory
        Complete-BuildStep 'export' -State skipped -Detail $reason
        Complete-BuildStep 'save' -State skipped -Detail $reason
        Stop-BuildProgress
        $status = 'OK'
        return
    }

    # Exporting every edition to a fresh file drops the replaced components still stored in the old one.
    Start-BuildStep 'export'
    # For an ESD, reserve the second half of this step for recovery compression.
    $exportShare = if ($isEsd) { 50 } else { 100 }
    $n = 0
    foreach ($e in $editions) {
        $what = if ($editions.Count -gt 1) { "Edition $($n + 1) of $($editions.Count): $($e.ImageName)" } else { "$($e.ImageName)" }
        Set-BuildStepProgress 'export' -Percent ($exportShare * $n / $editions.Count) -Detail $what
        Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList @('/Export-Image', "/SourceImageFile:$sourceWim", "/SourceIndex:$($e.ImageIndex)",
            "/DestinationImageFile:$outWim", '/Compress:max', '/CheckIntegrity') -OnProgress {
            param($pct)
            if ($null -ne $pct) { Set-BuildStepProgress 'export' -Percent ($exportShare * ($n + [Math]::Min(100, $pct) / 100) / $editions.Count) -Detail "$what $pct%" }
        }
        $n++
    }
    $exported = @(Get-VerifiedImageEditions -ImagePath $outWim -Expected $editions)
    $builds = @($exported | ForEach-Object { (Get-WindowsImage -ImagePath $outWim -Index $_.ImageIndex).Version } | Select-Object -Unique)
    $outFile = $outWim
    if ($isEsd) {
        Write-DeployLog 'Compressing the updated image back to .esd (Smallest)'
        $outFile = Convert-ImageToEsd -WimPath $outWim -OnProgress {
            param($percent, $number, $count, $pct)
            Set-BuildStepProgress 'export' -Percent (50 + $percent / 2) -Detail "Compressing .esd edition $number of $count ($pct%)"
        } -Expected $editions
    }

    Complete-BuildStep 'export' -Detail "build $($builds -join ', ')"
    Start-BuildStep 'save' -Detail $imagesDir
    # Copy to the destination volume before touching the current image. One swap publishes the new image and archives the old.
    $publishPath = Join-Path $imagesDir ".serviced-$([guid]::NewGuid().ToString('N')).tmp"
    Write-DeployLog "Staging the updated image in $imagesDir"
    Copy-ImageFileLive -Source $outFile -Destination $publishPath -StepId 'save'
    & $assertUnchanged
    $kept = Save-ImageVersion -ImagePath $image.FullName -ReplacementPath $publishPath -Reason 'Replaced by an offline update' -Note ($packages.Name -join ', ')
    $published = $true
    $backup = $kept.Folder
    Write-DeployLog "Kept the previous version in $backup"

    Add-ImageServicingRecord -ImagePath $image.FullName -Results $results `
        -Builds $builds -Captured $image.LastWriteTime -History $priorHistory `
        -Cleanup:$Cleanup -ResetBase:$ResetBase
    if ((Split-Path $imagesDir -Leaf) -eq 'Images') {
        try {
            $pruned = @(Invoke-ImageVersionRetention -ContentRoot $contentRoot -ImagePath $image.FullName)
            if ($pruned) { Write-DeployLog "Deleted older versions beyond the keep limit: $(($pruned.Version) -join ', ')" }
        } catch { Write-DeployLog "Could not apply the keep limit: $($_.Exception.Message)" -Level WARN }
    }
    Write-DeployLog "Updated $($image.Name). Templates that use it get the updates on the next deploy."
    # A checkpoint is used only if DISM installed its target cumulative update.
    $installed = @($results | Where-Object result -eq 'Installed' | ForEach-Object package)
    $appliedFiles = @(foreach ($file in $inputs) {
        if ($file.Name -in $installed -or ($file.FullName -in $plan.Checkpoints -and [IO.Path]::GetFileName($plan.Newest) -in $installed)) {
            $current = Get-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue
            if ($current -and $current.Length -eq $file.Length -and $current.LastWriteTimeUtc -eq $file.LastWriteTimeUtc) {
                $file.FullName
            }
        }
    })
    try {
        $removed = @(
            Remove-AppliedUpdateFiles -Folder $updatesDir -Paths $appliedFiles
            if ($cache) { Remove-AppliedUpdateFiles -Folder $cache -Paths $appliedFiles }
        )
        foreach ($r in $removed) {
            if ($r.Deleted) { Write-DeployLog "Deleted from $($updatesDir): $($r.Deleted -join ', ')" }
            if ($r.Failed) { Write-DeployLog "Could not delete from $($updatesDir): $($r.Failed -join ', ')" -Level WARN }
        }
    } catch { Write-DeployLog "The image was saved but package cleanup failed: $($_.Exception.Message)" -Level WARN }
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
    if ($cacheLock) { $cacheLock.Dispose() }
    Unlock-Image $imageLock
    if ($publishPath) { Remove-Item -LiteralPath $publishPath -Force -ErrorAction SilentlyContinue }
    if ($jobDir -and -not $mounted) { Remove-Item -LiteralPath $jobDir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($mounted) { Write-DeployLog "DISM still has an image mounted at $mountDir. The job directory was kept for recovery." -Level WARN }
    if ($status -ne 'CANCELLED') {
        Copy-Item $logPath (Join-Path $logDir ("SERVICE-{0}_{1:yyyyMMdd-HHmm}_{2}.log" -f $name, (Get-Date), $status)) -ErrorAction SilentlyContinue
    }
}

if ($status -eq 'FAILED') { exit 1 }
