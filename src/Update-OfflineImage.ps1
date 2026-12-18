<#
.SYNOPSIS
    Applies Windows updates (.msu or .cab) to a captured golden image, offline, without a recapture.
.DESCRIPTION
    Runs on the admin PC (elevated, Windows 10/11 or Server with DISM). The console's
    Images > Update image... button runs it hidden, with its steps as a card in the Progress window (-ProgressFile).

    For each edition (index) in the image it mounts the image, adds the packages in the
    order described below, optionally cleans up the component store, and commits. The serviced image
    is then exported to a new file, which drops the space left behind by the replaced
    components, and replaces the original. The previous version is always moved to
    Images\Previous\ (a version the Versions window can roll back to).

    The work happens in a local folder (-WorkDir), because mounting from a share is slow and
    a mount must be on a local NTFS volume. Allow three times the image size plus 10 GB and space for the staged update bundle.

    -LatestUpdate first finds the newest cumulative update for the image's Windows version in the Microsoft Update
    Catalog and downloads it into the content root's Updates folder (src/UpdateCatalog.psm1). The catalog has no
    API, so this can break when Microsoft changes its pages: the update last downloaded for that Windows release is
    then used from Updates\Catalog\<build> with a warning. With none, the packages picked by hand are
    added; with none of those either, the error says to download the .msu by hand.

    -UpgradeTo explicitly selects a supported enablement release. Without it the job excludes known
    enablement packages. Supply the original signed CAB or MSU with -PackagePath, or the job tries the
    servicing PC's Windows Update service. It never upgrades the servicing PC.

    Order matters: a standalone servicing stack update (SSU) goes before the cumulative
    update, an enablement package (KB5121794 for 26H2) after the cumulative update it needs, and the .NET
    cumulative update after them. Windows 11 24H2 "checkpoint" updates
    must all be in the same folder: DISM finds the earlier checkpoint next to the later one.
.EXAMPLE
    .\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-20261213.wim -UpgradeTo 26H2 -LatestUpdate -Cleanup
.EXAMPLE
    .\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim `
        -PackagePath D:\DeployShare\Updates\windows11.0-kb5044284-x64.msu -Cleanup
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ImagePath,
    [string[]]$PackagePath = @(),                     # ordered by Get-CheckpointPlan with any catalog packages
    [switch]$LatestUpdate,                            # download the newest cumulative update first
    [ValidatePattern('^\d{2}H[12]$')][string]$UpgradeTo, # explicit target release, for example 26H2
    [int[]]$Index,                                    # default: every edition in the image
    [switch]$Cleanup,                                 # DISM /StartComponentCleanup after the updates
    [switch]$ResetBase,                               # with -Cleanup: smaller, but the updates can no longer be removed
    [switch]$Reinstall,                               # add updates again even when the image's history says it has them
    [string]$WorkDir = (Join-Path $env:ProgramData 'ImagingConsole\Servicing'), # parent for per-job folders and the update cache
    [string]$ProgressFile,                            # step-by-step progress for the console's Progress window
    [string]$LogPath                                  # default: a job-specific log under -WorkDir
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Console\ConsoleData.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Format.psm1') -Force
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
                    Set-BuildStepProgress $StepId -Percent (99 * $copied / $total) -Detail "$(Format-ByteSize $copied) of $(Format-ByteSize $total)"
                    $clock.Restart()
                }
            }
            if ($copied -ne $total -or $copied -eq 0) { throw "Incomplete image copy from $Source." }
        } finally { $out.Dispose() }
    } finally { $in.Dispose() }
}
if (-not $LatestUpdate -and -not $PackagePath -and -not $UpgradeTo) { throw 'Choose -LatestUpdate, -PackagePath or -UpgradeTo.' }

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
# An .esd (Smallest compression) cannot be mounted: it is exported to a .wim to service, and back to .esd at the end.
$isEsd = $image.Extension -eq '.esd'

$contentRoot = Split-Path $imagesDir -Parent
$logDir = Get-ImageJobLogFolder -ImagePath $image.FullName -Fallback $WorkDir
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$logPath = if ($LogPath) { $LogPath } else { Join-Path $WorkDir "Update-OfflineImage-$([guid]::NewGuid().ToString('N')).log" }
Set-DeployLogPath -Path $logPath -New
$steps = @()
if ($UpgradeTo) { $steps += , @('upgrade', "Checking the $UpgradeTo upgrade") }
if ($LatestUpdate) { $steps += , @('download', 'Downloading the latest cumulative update') }
Start-BuildProgress -Path $ProgressFile -Title "Updating $($image.Name)" -LogPath $logPath -Steps (@($steps) + @(
    @('copy', 'Copying the image to the work folder'), @('update', 'Adding the updates'),
    @('export', 'Exporting the updated image'), @('verify', 'Checking the updated image'), @('save', 'Saving it in Images')))

$jobDir = $null
$mounted = $false
$backup = $null
$published = $false
$publishPath = $null
$status = 'FAILED'
$results = @()
$upgrade = $null
$upgradeFile = $null
$upgradeStatus = ''
$originalVersions = @{}
$packageStates = @{}
$restartIndexes = @()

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
    $details = @($info)
    foreach ($edition in @($indices | Select-Object -Skip 1)) {
        $other = Get-WindowsImage -ImagePath $image.FullName -Index $edition.ImageIndex
        $details += $other
        if ($other.Architecture -ne $info.Architecture -or ([version]$other.Version).Build -ne ([version]$build).Build) {
            throw 'Select editions with the same build and architecture for one update job.'
        }
    }
    # A KB an earlier update job installed in every selected edition is not downloaded or added again
    # (the 4 GB KB5143899 was downloaded again for an image that already had it).
    # The history is read once, before the image file is replaced, so the record written after the swap keeps it.
    $priorHistory = @(Get-ImageServicingHistory -ImagePath $image.FullName -VerifyContent)
    $have = @(if (-not $Reinstall) { Get-ImageInstalledKBs -ImagePath $image.FullName -Index @($indices.ImageIndex) -History $priorHistory })
    if ($Reinstall) { Write-DeployLog 'Reinstall anyway: updates the image history lists as installed are added again.' }
    # Enablement is opt-in even when someone left a package in the shared Updates folder.
    $enablement = @($PackagePath | Where-Object { Test-EnablementPackage ([IO.Path]::GetFileName($_)) })
    $PackagePath = @($PackagePath | Where-Object { $_ -and $_ -notin $enablement })
    if ($UpgradeTo) {
        Start-BuildStep 'upgrade' -Detail "Checking all selected editions for $UpgradeTo"
        $upgrade = Get-ImageUpgradeOptions -Target $UpgradeTo -Versions @($details.Version) -Editions $details
        if (-not $upgrade) { throw "No supported enablement path from $build to $UpgradeTo for these editions." }
        if ($upgrade.KB -in $have) {
            throw "$($upgrade.KB) was already staged. Check the release after the deployed PC restarts."
        }
        if ($ResetBase) { throw 'Leave ResetBase off for a feature upgrade.' }
        if ($enablement.Count -gt 1 -or ($enablement -and (Get-UpdatePackageInfo -Path $enablement[0]).KB -ne $upgrade.KB)) {
            throw "Select only the $($upgrade.KB) enablement package for $UpgradeTo."
        }
        $jobDir = New-ImagingWorkDirectory -Root $WorkDir -Kind service
        $stage = Join-Path $jobDir 'Enablement'
        [void][IO.Directory]::CreateDirectory($stage)
        if ($enablement) {
            $upgradeFile = Join-Path $stage ([IO.Path]::GetFileName($enablement[0]))
            Copy-Item -LiteralPath $enablement[0] -Destination $upgradeFile -ErrorAction Stop
            if (-not (Test-SameFileContent -Path $upgradeFile -Other $enablement[0])) { throw 'The enablement package changed while staging.' }
        } else {
            Set-BuildStepProgress 'upgrade' -Detail "Looking for $($upgrade.KB) through Windows Update or WSUS"
            $upgradeFile = Save-EnablementPackage -Upgrade $upgrade -Architecture $info.Architecture -Folder $stage
        }
        Assert-EnablementFile -Path $upgradeFile -Upgrade $upgrade -Architecture $info.Architecture
        Write-DeployLog "Requested $UpgradeTo for $build using $($upgrade.KB), SHA-256 $(Get-FileSha256 -Path $upgradeFile)"
        Complete-BuildStep 'upgrade' -Detail "$($upgrade.KB) verified for $UpgradeTo"
    } elseif ($enablement) {
        Write-DeployLog 'Skipped enablement packages. A version change requires an explicit upgrade target.' -Level WARN
        if (-not $LatestUpdate -and -not $PackagePath) { throw 'Choose Upgrade to in the dialog or specify -UpgradeTo to apply an enablement package.' }
    }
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
            # Never "up to date" from cached info alone: a newer update may be out that the catalog could not show.
            $fallback = if ($alreadyHas) { "Catalog unreachable, used cached info: the image has $($alreadyHas.Kb), the last one downloaded ($($alreadyHas.Saved)). A newer update may exist." }
                        elseif ($latest) { "Catalog unreachable, used cached info: $($latest.Kb) from $($latest.Saved)." } elseif ($PackagePath -or $upgradeFile) { 'Catalog unreachable. Using only the other selected packages.' }
            Write-DeployLog "Microsoft Update Catalog: $catalogError $fallback" -Level WARN
            $fromCatalog = $false
            if (-not $latest -and -not $alreadyHas) {
                $why = "$catalogError Put its .msu from the Microsoft Update Catalog in $updatesDir and pick it in Update image."
                if (-not $PackagePath -and -not $upgradeFile) { throw $why }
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
            # Only drop an exact repeat. Equal filenames in different folders are checked below.
            # A Windows cumulative update left in Updates (an earlier failed update) is replaced by the catalog's.
            $pick = Select-ManualUpdatePackages -Paths @($PackagePath) -CatalogFiles @($latest.Files)
            if ($pick.Skipped) { Write-DeployLog "Left out, the catalog's $($latest.Kb) replaces them (delete them from ${updatesDir}): $($pick.Skipped -join ', ')" -Level WARN }
            $PackagePath = @($latest.Files) + @($pick.Keep)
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
    if ($upgradeFile) { $PackagePath = @($PackagePath) + @($upgradeFile) }
    if (@($PackagePath | Where-Object { $_ -ne $upgradeFile -and (Test-EnablementPackage ([IO.Path]::GetFileName($_))) })) {
        throw 'An unexpected enablement package was included in the cumulative download. Image unchanged.'
    }
    if (-not @($PackagePath | Where-Object { $_ }).Count) {
        # Nothing left to add: the image is left as it is, with no new version and no history entry. Only the catalog
        # itself can say the image is up to date; with cached info the log and the card say so.
        $checked = $LatestUpdate -and $fromCatalog
        $why = if (-not $LatestUpdate) { 'Selected packages already installed' } elseif ($checked) { 'Cumulative update already up to date' } else { 'Catalog unreachable, used cached info' }
        foreach ($step in 'copy', 'update', 'export', 'verify', 'save') { Complete-BuildStep $step -State skipped -Detail $why }
        if (-not $LatestUpdate) { Write-DeployLog "$why. The image was not changed." }
        elseif ($checked) { Write-DeployLog "$($image.Name) is already up to date for cumulative updates. The Windows version was not changed." }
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
    # An update stopped half way leaves its copy mounted and DISM refuses the next mount.
    foreach ($line in @(Clear-StaleImageMounts -WorkRoot $WorkDir)) { Write-DeployLog $line -Level WARN }
    if (-not $jobDir) { $jobDir = New-ImagingWorkDirectory -Root $WorkDir -Kind service }
    # The checkpoint update (KB5043080 for 24H2 and later) is not added on its own: DISM gets the newest cumulative
    # update and reads the checkpoint from the same folder (adding it alone fails with 0x80070228).
    $plan = Get-CheckpointPlan -Paths @($packages | ForEach-Object FullName) -Build $build -Architecture $info.Architecture -CatalogKb $latest.Kb -CatalogFiles $latest.Files
    if ($upgrade -and -not $upgrade.Ready -and -not $plan.Newest) {
        throw "$UpgradeTo requires $($upgrade.Prerequisite) or later. Add the latest cumulative update first."
    }
    # Reserve space for every package copied into this job before the first large copy.
    $bundle = @(if ($plan.Newest) { $plan.Checkpoints; $plan.Newest })
    $required = $imageBytes * 3 + 10GB
    foreach ($file in $inputs) {
        if ($file.FullName -in $bundle) { $required += $file.Length }
    }
    $drive = Get-PSDrive -Name (Get-Item -LiteralPath $jobDir).PSDrive.Name
    if (-not ($drive.Free -ge $required)) {
        throw "Cannot confirm enough space on $($drive.Root). Servicing this image including staged packages needs about $(Format-ByteSize $required). Use -WorkDir on a bigger drive."
    }
    if ($plan.Newest) {
        # Isolate the bundle from unrelated updates in the shared download cache.
        $together = Join-Path $jobDir 'Packages'
        New-Item -ItemType Directory -Path $together -Force | Out-Null
        foreach ($f in $bundle) { Copy-Item -LiteralPath $f -Destination $together -Force }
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

    Start-BuildStep 'update'
    $done = 0
    # Each edition: mount, one DISM run per package, the cleanup, the save. The bar moves after each, and the detail
    # says which (show that it is doing something).
    $phases = 2 + $packages.Count + $(if ($Cleanup) { 1 } else { 0 })
    $edition = { param($t) if ($targets.Count -gt 1) { "Edition $($done + 1) of $($targets.Count): $($t.ImageName)" } else { "$($t.ImageName)" } }
    $phase = { param($t, [double]$k, [string]$what) Set-BuildStepProgress 'update' -Percent (100 * ($done + $k / $phases) / $targets.Count) -Detail "$(& $edition $t) - $what" }
    # Each DISM run: its own percentage moves the bar and shows in the detail while it works, read every 2 s from
    # what DISM prints.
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
        $originalVersions[$t.ImageIndex] = $before
        Write-DeployLog "Mounting index $($t.ImageIndex) ($($t.ImageName), build $before)"
        & $live $t 0 'mounting' @('/Mount-Image', "/ImageFile:$sourceWim", "/Index:$($t.ImageIndex)", "/MountDir:$mountDir")
        $mounted = $true

        $k = 1
        foreach ($pkg in $packages) {
            $kb = if ($pkg.Name -match '(?i)kb(\d{6,8})') { "KB$($Matches[1])" } else { $pkg.BaseName }
            $isUpgrade = $upgrade -and $pkg.FullName -eq $upgradeFile
            if ($isUpgrade -and ([version]$before).Revision -lt $upgrade.Minimum) {
                Assert-UpgradePrerequisite -Upgrade $upgrade -Version $before -Packages @(Get-WindowsPackage -Path $mountDir -ErrorAction Stop)
            }
            $code = & $live $t $k $(if ($packages.Count -gt 1) { "adding $kb ($k of $($packages.Count))" } else { "adding $kb" }) `
                @("/Image:$mountDir", '/Add-Package', "/PackagePath:$($pkg.FullName)", "/ScratchDir:$scratchDir") -NoThrow
            $code = @($code)[-1]
            if ($null -eq $code) { throw "No DISM result for $($pkg.Name)." }
            if ($code -eq $rebootRequired) { $restartIndexes += $t.ImageIndex }
            if ($isUpgrade -and $code -in $notApplicable) {
                throw "$($upgrade.KB) does not apply to index $($t.ImageIndex). Discarding all changes."
            }
            $k++
            $result = if ($code -eq 0 -or $code -eq $rebootRequired) { 'Installed' }
                      elseif ($code -in $notApplicable) { 'Not applicable' }
                      else { throw ("Adding {0} to index {1} failed with DISM code 0x{2:X8}. See {3}." -f $pkg.Name, $t.ImageIndex, $code, $logPath) }
            $level = if ($result -eq 'Installed') { 'INFO' } else { 'WARN' }
            Write-DeployLog "$($pkg.Name): $result" -Level $level
            $results += [pscustomobject]@{ index = $t.ImageIndex; package = $pkg.Name; result = $result }
        }

        if ($upgrade) {
            $stateRow = Get-WindowsPackage -Path $mountDir -ErrorAction Stop | Where-Object {
                $_.PackageName -match "(?:^|[_-])$($upgrade.KB)(?:~|[_-])" -and $_.PackageState -in 'Installed','InstallPending'
            } | Select-Object -First 1
            $packageStates[$t.ImageIndex] = "$($stateRow.PackageState)"
            if ($stateRow.PackageState -eq 'InstallPending') { $restartIndexes += $t.ImageIndex }
        }
        if (-not ($results | Where-Object { $_.index -eq $t.ImageIndex -and $_.result -eq 'Installed' })) {
            & $live $t $k 'no applicable updates' @('/Unmount-Image', "/MountDir:$mountDir", '/Discard')
            $mounted = $false
            $done++
            continue
        }
        if ($Cleanup -and $upgrade -and $t.ImageIndex -in $restartIndexes) {
            Write-DeployLog 'Component cleanup deferred because package installation requires a restart.'
        } elseif ($Cleanup) {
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
        Complete-BuildStep 'verify' -State skipped -Detail $reason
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

    # Validate the final format, including the compressed ESD. Do not publish
    # mixed success across indexes or confuse an accepted package with a new build.
    $outcomes = @(foreach ($t in $targets) {
        $version = [version](Get-WindowsImage -ImagePath $outFile -Index $t.ImageIndex -ErrorAction Stop).Version
        if ($upgrade) {
            $outcome = Get-UpgradeOutcome -Upgrade $upgrade -Version $version -Original $originalVersions[$t.ImageIndex] -PackageState $packageStates[$t.ImageIndex] -Restart ($t.ImageIndex -in $restartIndexes)
            Write-DeployLog "Index $($t.ImageIndex) exported as $version. $UpgradeTo - $outcome."
            $outcome
        } elseif ($version.Build -ne ([version]$build).Build) {
            throw "An update unexpectedly changed the Windows release to $version. Select a feature upgrade explicitly."
        }
    })
    if ($upgrade) {
        $upgradeStatus = "$UpgradeTo ($($upgrade.KB)) - " + $(if ('Pending first boot' -in $outcomes) { 'Pending first boot. Confirm the release after deployment.' }
            elseif ('Restart required' -in $outcomes) { 'Build verified. Restart required after deployment.' } else { 'Build verified.' })
        Write-DeployLog $upgradeStatus
    }

    Complete-BuildStep 'export' -Detail "build $($builds -join ', ')"
    # The full check of the new file before it replaces the image: every chunk against its checksums, every edition
    # opens. The deploy does not check it again (Patrick, 2026-12-17: just apply the image).
    Start-BuildStep 'verify'
    $integrity = Test-ImageIntegrity -ImagePath $outFile -OnProgress { param($pct) Set-BuildStepProgress 'verify' -Percent $pct }
    Write-DeployLog "Image check passed: $($integrity.Checked)"
    Complete-BuildStep 'verify' -Detail $(if ($integrity.NoChecksums) { 'Readable only (no checksums)' } else { 'No damage found' })
    Start-BuildStep 'save' -Detail $imagesDir
    # Copy to the destination volume before touching the current image. One swap publishes the new image and archives the old.
    $publishPath = Join-Path $imagesDir ".serviced-$([guid]::NewGuid().ToString('N')).tmp"
    Write-DeployLog "Staging the updated image in $imagesDir"
    Copy-ImageFileLive -Source $outFile -Destination $publishPath -StepId 'save'
    Set-BuildStepProgress 'save' -Detail 'Verifying the staged image (SHA-256)'
    if (-not (Test-SameFileContent -Path $outFile -Other $publishPath)) {
        throw 'The staged image could not be verified. The original image was left unchanged.'
    }
    & $assertUnchanged
    Assert-ImageLock $imageLock
    $kept = Save-ImageVersion -ImagePath $image.FullName -ReplacementPath $publishPath -Reason 'Replaced by an offline update' -Note ($packages.Name -join ', ')
    $published = $true
    $backup = $kept.Folder
    Write-DeployLog "Kept the previous version in $backup"
    # The published file is the checked one (same SHA-256, compared above).
    try { Save-ImageCheckRecord -ImagePath $image.FullName -Ok $true -Detail $integrity.Checked }
    catch { Write-DeployLog "Could not record the image check: $($_.Exception.Message)" -Level WARN }

    try {
        Add-ImageServicingRecord -ImagePath $image.FullName -Results $results -UpgradeStatus $upgradeStatus `
            -Builds $builds -Captured $image.LastWriteTime -History $priorHistory `
            -Cleanup:$Cleanup -ResetBase:$ResetBase
    } catch {
        # Publication succeeded but its history could not be recorded. Roll back
        # only this job's unchanged output while it still owns the image lock.
        $recordError = $_.Exception.Message
        Assert-ImageLock $imageLock
        if (-not (Test-SameFileContent -Path $outFile -Other $image.FullName)) {
            throw "Could not record the update. The published file changed, so automatic rollback stopped. $recordError"
        }
        $null = Restore-ImageVersion -ImagePath $image.FullName -Version $kept.Version
        $published = $false
        throw "Could not record the update. Restored the previous image. $recordError"
    }
    if ((Split-Path $imagesDir -Leaf) -eq 'Images') {
        try {
            $pruned = @(Invoke-ImageVersionRetention -ContentRoot $contentRoot -ImagePath $image.FullName -Protect @($kept.Version))
            if ($pruned) { Write-DeployLog "Deleted older versions beyond the keep limit: $(($pruned.Version) -join ', ')" }
        } catch { Write-DeployLog "Could not apply the keep limit: $($_.Exception.Message)" -Level WARN }
    }
    Write-DeployLog "Updated $($image.Name). Templates that use it get the updates on the next deploy."
    # Keep a package and its checkpoints for an offline retry if any selected edition still lacks it.
    $installed = @(foreach ($pkg in $packages) {
        $covered = @($results | Where-Object { $_.package -eq $pkg.Name -and $_.result -eq 'Installed' } | ForEach-Object index)
        if (-not @($targets | Where-Object { $_.ImageIndex -notin $covered }).Count) { $pkg.Name }
        elseif ($covered.Count) { Write-DeployLog "Kept $($pkg.Name) for editions without a confirmed installation." -Level WARN }
    })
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
    Complete-BuildStep 'save' -Detail $(if ($upgradeStatus) { $upgradeStatus } elseif ($backup) { 'Previous version kept' } else { '' })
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
    Save-ImageJobLog -LogPath $logPath -Folder $logDir -Kind 'SERVICE' -Name $name -Status $status
}

if ($status -eq 'FAILED') { exit 1 }
