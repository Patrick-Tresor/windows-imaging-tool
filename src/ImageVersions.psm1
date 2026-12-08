# Image versions: earlier copies of a golden image kept in Images\Previous\<name>_<yyyyMMdd-HHmm>\, so a bad
# capture or update can be rolled back and an answer file can stay on a known-good version.
# Used by Capture-VMImage.ps1, by Deploy-Image.ps1 in WinPE and by the admin console. PowerShell 5.1 compatible.
#
# A version folder holds the image's parts with their original names, the image's <name>.updates.json when it
# had one, and version.json (archived date, reason, note). Update-OfflineImage.ps1 (offline updates) moves the
# old image to the same place, so its backups show up as versions too, just without version.json.

Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

$script:StampFormat = 'yyyyMMdd-HHmm'
$script:VersionPattern = '^\d{8}-\d{4}(-\d+)?$'

function Test-ImageVersionName {
    # A version is the folder's time stamp, e.g. 20261022-1530 (or 20261022-1530-2 for a second one that minute).
    param([string]$Version)
    $Version -match $script:VersionPattern
}

function Get-ExistingImageFiles {
    # The image files named -Name in -ImagesDir, whatever their kind: Name.wim or Name.esd (Smallest compression).
    param([Parameter(Mandatory)][string]$ImagesDir, [Parameter(Mandatory)][string]$Name)
    @(foreach ($ext in '.wim', '.esd') {
        $p = [IO.Path]::Combine($ImagesDir, "$Name$ext")
        if ([IO.File]::Exists($p)) { $p }
    })
}

function Get-ImageFileExtension {
    # The extension a capture ends up with: .esd with the Smallest (recovery) compression, else .wim.
    param([string]$Compression)
    if ($Compression -eq 'recovery') { '.esd' } else { '.wim' }
}

function Get-CaptureImageArgs {
    # DISM's /Capture-Image arguments for Capture-VMImage.ps1. Smallest (recovery) captures with max first:
    # DISM cannot capture to recovery directly, Convert-ImageToEsd recompresses it after.
    param(
        [Parameter(Mandatory)][string]$WimPath,
        [Parameter(Mandatory)][string]$CaptureDir,
        [Parameter(Mandatory)][string]$Name,
        [string]$Compression = 'max',
        [string]$Description,
        [string]$ConfigFile          # exclusion list from New-CaptureConfigFile
    )
    $a = @('/Capture-Image', "/ImageFile:$WimPath", "/CaptureDir:$CaptureDir", "/Name:$Name",
        "/Compress:$(if ($Compression -eq 'recovery') { 'max' } else { $Compression })", '/CheckIntegrity')
    if ($Description) { $a += "/Description:$Description" }
    if ($ConfigFile) { $a += "/ConfigFile:$ConfigFile" }
    $a
}

function Get-CaptureExclusionList {
    # Files and folders left out of every capture: junk Windows makes again by itself, so the image is smaller and a
    # deployed PC loses nothing it needs. A config file replaces DISM's own list, so DISM's defaults come first.
    # Whole paths from the root only: DISM allows a wildcard only in the last part of a path with no leading '\'.
    @(
        # DISM's default list
        '\$ntfs.log', '\hiberfil.sys', '\pagefile.sys', '\swapfile.sys', '\System Volume Information', '\RECYCLER',
        '\Windows\CSC',
        # Recycle bin, Windows Update downloads (already installed), Delivery Optimization cache
        '\$Recycle.Bin',
        '\Windows\SoftwareDistribution\Download',
        '\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache',
        # Old Windows and upgrade leftovers
        '\Windows.old', '\$Windows.~BT', '\$Windows.~WS', '\$WinREAgent', '\$GetCurrent',
        # Crash dumps
        '\Windows\MEMORY.DMP', '\Windows\Minidump', '\Windows\LiveKernelReports'
    )
}

function New-CaptureConfigFile {
    # Writes DISM's configuration list for /ConfigFile: Get-CaptureExclusionList, then DISM's default compression
    # exclusions. Returns the path.
    param([Parameter(Mandatory)][string]$Path)
    $lines = @('[ExclusionList]') + @(Get-CaptureExclusionList) +
        @('', '[CompressionExclusionList]', '*.mp3', '*.zip', '*.cab', '\WINDOWS\inf\*.pnf')
    [IO.File]::WriteAllLines($Path, [string[]]$lines, [Text.Encoding]::ASCII)
    $Path
}

function Convert-ImageToEsd {
    <#
    .SYNOPSIS
        Recompresses a captured .wim into Name.esd with DISM's recovery compression (about a quarter smaller than
        Maximum, so less to copy to a stick; the capture takes longer and applying it a bit longer). Deletes the .wim.
    .DESCRIPTION
        Needs DeployCommon.psm1 (Invoke-Native / Invoke-NativeWithProgress) imported by the caller. Returns the .esd path.
    #>
    param([Parameter(Mandatory)][string]$WimPath, [scriptblock]$OnProgress)
    $esd = [IO.Path]::ChangeExtension($WimPath, '.esd')
    if ([IO.File]::Exists($esd)) { [IO.File]::Delete($esd) }
    $count = 1
    if (Get-Command Get-WindowsImage -ErrorAction SilentlyContinue) {
        try { $count = @(Get-WindowsImage -ImagePath $WimPath -ErrorAction Stop).Count } catch { $count = 1 }
    }
    for ($i = 1; $i -le [Math]::Max(1, $count); $i++) {
        $exportArgs = @('/Export-Image', "/SourceImageFile:$WimPath", "/SourceIndex:$i", "/DestinationImageFile:$esd", '/Compress:recovery', '/CheckIntegrity')
        if ($OnProgress) { Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $exportArgs -OnProgress $OnProgress }
        else { Invoke-Native -FilePath 'dism.exe' -ArgumentList $exportArgs }
    }
    [IO.File]::Delete($WimPath)
    $esd
}

function Get-ImageFileItem {
    # One literal image file, or no result. A directory with an image suffix is not an image.
    param([Parameter(Mandatory)][string]$ImagePath)
    $file = Get-Item -LiteralPath $ImagePath -ErrorAction SilentlyContinue
    if ($file -is [IO.FileInfo]) { $file }
}

function Get-ImageSidecarFiles {
    # Files next to the image that describe it and travel with it between versions.
    param([Parameter(Mandatory)][string]$ImagePath)
    $dir = Split-Path $ImagePath -Parent
    $base = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
    @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "$base.updates.json" -or $_.Name -eq "$base.inventory.json" })
}

function Get-ImageVersionFolder {
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Version)
    $base = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
    Join-Path (Join-Path (Split-Path $ImagePath -Parent) 'Previous') "$($base)_$Version"
}

function Get-ImageVersions {
    <#
    .SYNOPSIS
        The archived versions of an image, newest first. Folders without the image file in them are skipped.
    #>
    param([Parameter(Mandatory)][string]$ImagePath)
    $previous = Join-Path (Split-Path $ImagePath -Parent) 'Previous'
    if (-not (Test-Path -LiteralPath $previous)) { return @() }
    $leaf = Split-Path $ImagePath -Leaf
    $base = [IO.Path]::GetFileNameWithoutExtension($leaf)
    $versions = foreach ($d in Get-ChildItem -LiteralPath $previous -Directory) {
        if ($d.Name -notmatch "^$([regex]::Escape($base))_(\d{8}-\d{4}(-\d+)?)$") { continue }
        $version = $Matches[1]
        $file = Get-ImageFileItem -ImagePath (Join-Path $d.FullName $leaf)
        if (-not $file) { continue }
        $info = $null
        $infoPath = Join-Path $d.FullName 'version.json'
        if (Test-Path -LiteralPath $infoPath) { try { $info = Get-Content -Raw -LiteralPath $infoPath | ConvertFrom-Json } catch { } }
        $archived = [datetime]::ParseExact($version.Substring(0, 13), $script:StampFormat, [Globalization.CultureInfo]::InvariantCulture)
        [pscustomobject]@{
            Version   = $version
            Archived  = $archived
            Reason    = if ($info -and $info.reason) { $info.reason } else { 'Kept by an offline update' }
            Note      = if ($info -and $info.note) { $info.note } else { '' }
            SizeGB    = [Math]::Round($file.Length / 1GB, 2)
            ImagePath = $file.FullName
            Folder    = $d.FullName
        }
    }
    @($versions | Sort-Object Archived, Version -Descending)
}

function Get-ImageVersionUsage {
    # Version -> names of the answer files deploying it, for one image. '' is the current image.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -Keys {
        param($a) if ((Split-Path ($a.ImageFile -replace '\\', '/') -Leaf) -eq $ImageName) { "$($a.ImageVersion)" }
    }.GetNewClosure()
}

function Get-VersionsToKeep {
    # How many earlier versions to keep of each image: versionsToKeep in deploy-settings.json, else 0 (keep all).
    # One number for every image, set on Deploy Settings > More settings. (An older per-image Images\<name>.versions.json is
    # no longer read.)
    # Keep the obsolete parameter out of completion while old callers move to the content-root setting.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(DontShow=$true)][string]$ImagePath)
    $settingsPath = Join-Path (Join-Path $ContentRoot 'config') 'deploy-settings.json'
    if (-not (Test-Path -LiteralPath $settingsPath)) { return 0 }
    $settings = Get-Content -Raw -LiteralPath $settingsPath | ConvertFrom-Json
    if ($settings.PSObject.Properties['versionsToKeep']) { [int]$settings.versionsToKeep } else { 0 }
}

function Invoke-ImageVersionRetention {
    # Deletes the oldest unpinned versions beyond the newest N (N from Get-VersionsToKeep unless -Keep is given).
    # Versions an answer file is pinned to, and -Protect (e.g. the version just rolled back to), are never deleted.
    # Returns the versions deleted.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImagePath, [int]$Keep = -1, [string[]]$Protect = @())
    if ($Keep -lt 0) { $Keep = Get-VersionsToKeep -ContentRoot $ContentRoot }
    if ($Keep -le 0) { return @() }
    $pinned = @((Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName (Split-Path $ImagePath -Leaf)).Keys) + $Protect
    $old = @(Get-ImageVersionsToPrune -ImagePath $ImagePath -Keep $Keep -Pinned $pinned)
    foreach ($v in $old) { Remove-ImageVersion -ImagePath $ImagePath -Version $v.Version }
    $old
}

function Test-ImageHardLinks {
    # True when the folder's volume can make hard links, so a rollback links the image instead of copying it.
    param([Parameter(Mandatory)][string]$Path)
    $a = Join-Path $Path ('.linktest-' + [guid]::NewGuid().ToString('N'))
    $b = "$a-link"
    try {
        Set-Content -LiteralPath $a -Value 'x'
        New-Item -ItemType HardLink -Path $b -Target $a -ErrorAction Stop | Out-Null
        $true
    }
    catch { $false }
    finally { Remove-Item -LiteralPath $a, $b -Force -ErrorAction SilentlyContinue }
}

function Get-ImageVersionPath {
    # Path of an archived version's image file, for Deploy-Image.ps1. Empty version = the current image.
    param([Parameter(Mandatory)][string]$ImagePath, [string]$Version)
    if (-not $Version) { return $ImagePath }
    if (-not (Test-ImageVersionName $Version)) { throw "'$Version' is not an image version (expected a time stamp like 20261022-1530)." }
    $path = Join-Path (Get-ImageVersionFolder -ImagePath $ImagePath -Version $Version) (Split-Path $ImagePath -Leaf)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Version $Version of $(Split-Path $ImagePath -Leaf) is not in $(Split-Path $ImagePath -Parent)\Previous." }
    $path
}

function Save-ImageVersion {
    <#
    .SYNOPSIS
        Archives the current image as a version. -Move empties the current slot; -ReplacementPath atomically installs
        a staged image on the same volume. With neither option the current image is copied. Returns the new version.
    #>
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [string]$Reason = 'Kept a copy',
        [string]$Note,
        [switch]$Move,
        [datetime]$Date = (Get-Date),
        [string]$ReplacementPath
    )
    if ($Move -and $ReplacementPath) { throw 'Use -Move or -ReplacementPath, not both.' }
    $current = Get-ImageFileItem -ImagePath $ImagePath
    if (-not $current) { throw "Image not found: $ImagePath" }
    $ImagePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ImagePath)
    if ($ReplacementPath) { $ReplacementPath = (Get-Item -LiteralPath $ReplacementPath -ErrorAction Stop).FullName }

    $stamp = $Date.ToString($script:StampFormat, [Globalization.CultureInfo]::InvariantCulture)
    $version = $stamp
    $n = 1
    while (Test-Path -LiteralPath (Get-ImageVersionFolder -ImagePath $ImagePath -Version $version)) { $n++; $version = "$stamp-$n" }
    $folder = Get-ImageVersionFolder -ImagePath $ImagePath -Version $version
    $archivedPath = Join-Path $folder $current.Name
    $result = [pscustomobject]@{
        Version   = $version
        Archived  = [datetime]::ParseExact($stamp, $script:StampFormat, [Globalization.CultureInfo]::InvariantCulture)
        Reason    = $Reason
        Note      = "$Note"
        SizeGB    = [Math]::Round($current.Length / 1GB, 2)
        ImagePath = $archivedPath
        Folder    = $folder
    }
    New-Item -ItemType Directory -Path $folder -ErrorAction Stop | Out-Null

    try {
        # Finish the archive metadata before moving any image data out of the current slot.
        Save-JsonFile -Path (Join-Path $folder 'version.json') -InputObject ([pscustomobject]@{ image = (Split-Path $ImagePath -Leaf)
            archived = $Date.ToString('yyyy-MM-dd HH:mm'); reason = $Reason; note = "$Note" })
        foreach ($f in Get-ImageSidecarFiles -ImagePath $ImagePath) {
            Copy-Item -LiteralPath $f.FullName -Destination $folder -ErrorAction Stop
        }
        if ($ReplacementPath) {
            [IO.File]::Replace($ReplacementPath, $current.FullName, $archivedPath)
        } elseif ($Move) {
            [IO.File]::Move($current.FullName, $archivedPath)
        } else {
            [IO.File]::Copy($current.FullName, $archivedPath)
        }
    } catch {
        if ($ReplacementPath -and [IO.File]::Exists($archivedPath) -and -not [IO.File]::Exists($current.FullName)) {
            try { [IO.File]::Move($archivedPath, $current.FullName) } catch { }
        }
        # Preserve any archive that contains an image, even if the file system reported an error during the swap.
        if ((-not $Move -and -not $ReplacementPath) -or -not [IO.File]::Exists($archivedPath)) {
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
    $result
}

function Set-ImageFileLink {
    # Makes Destination the same file as Source when the volume allows a hard link, else a copy. A rollback then takes
    # no time and no extra space. Nothing writes an image file in place (captures, updates and rollbacks all write new
    # files), so the two names can share the data safely. Don't add an in-place writer for the current image.
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)
    try { New-Item -ItemType HardLink -Path $Destination -Target $Source -ErrorAction Stop | Out-Null }
    catch { Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop }
}

function Enter-ImageWriteLease {
    param([Parameter(Mandatory)][string]$ImagePath)
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ImagePath)
    $lock = Join-Path (Split-Path $path -Parent) ('.image-write-' + [IO.Path]::GetFileNameWithoutExtension($path) + '.lock')
    try {
        [IO.FileStream]::new($lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
    } catch [IO.IOException] { throw "Could not lock the image for publication: $path. Check whether another image job is running." }
}

function Publish-ImageReplacement {
    # Read staged metadata before touching the image. Restore the last image when a sidecar cannot be published.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$ReplacementPath,
        [string]$SidecarFolder, [Parameter(Mandatory)][string]$Reason, [string]$Note, [datetime]$Date = (Get-Date))
    $ImagePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ImagePath)
    $dir = Split-Path $ImagePath -Parent
    $new = @{}
    if ($SidecarFolder) {
        foreach ($file in Get-ImageSidecarFiles -ImagePath (Join-Path $SidecarFolder (Split-Path $ImagePath -Leaf))) {
            $new[$file.Name] = [IO.File]::ReadAllText($file.FullName)
        }
    }
    $old = @{}
    foreach ($file in Get-ImageSidecarFiles -ImagePath $ImagePath) { $old[$file.Name] = [IO.File]::ReadAllText($file.FullName) }
    $archived = if ([IO.File]::Exists($ImagePath)) {
        Save-ImageVersion -ImagePath $ImagePath -ReplacementPath $ReplacementPath -Reason $Reason -Note $Note -Date $Date
    } else { [IO.File]::Move($ReplacementPath, $ImagePath) }
    $applied = [Collections.Generic.List[string]]::new()
    try {
        foreach ($name in @(@($old.Keys) + @($new.Keys) | Sort-Object -Unique)) {
            $file = Join-Path $dir $name
            if ($new.ContainsKey($name)) { Save-AtomicTextFile -Path $file -Text $new[$name] }
            else { [IO.File]::Delete($file) }
            $applied.Add($name)
        }
    } catch {
        $publicationError = $_
        if ($archived) { [IO.File]::Replace($archived.ImagePath, $ImagePath, [NullString]::Value) }
        else { [IO.File]::Move($ImagePath, $ReplacementPath) }
        foreach ($name in $applied) {
            $file = Join-Path $dir $name
            if ($old.ContainsKey($name)) { Save-AtomicTextFile -Path $file -Text $old[$name] }
            else { [IO.File]::Delete($file) }
        }
        throw $publicationError
    }
    $archived
}

function Restore-ImageVersion {
    # The selected archive remains available to pinned answers. Use a hard link where supported.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Version, [datetime]$Date = (Get-Date))
    $source = Get-ImageVersionPath -ImagePath $ImagePath -Version $Version
    $sourceFile = Get-ImageFileItem -ImagePath $source
    if (-not $sourceFile) { throw "Version $Version of $(Split-Path $ImagePath -Leaf) is not a file." }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ImagePath)
    $staged = Join-Path (Split-Path $path -Parent) ('.rollback-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Set-ImageFileLink -Source $sourceFile.FullName -Destination $staged
        Publish-ImageReplacement -ImagePath $path -ReplacementPath $staged -SidecarFolder $sourceFile.DirectoryName -Date $Date -Reason "Replaced by a rollback to $Version"
    } finally { try { [IO.File]::Delete($staged) } catch { } }
}

function Remove-ImageVersion {
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Version)
    $v = Get-ImageVersions -ImagePath $ImagePath | Where-Object Version -eq $Version
    if (-not $v) { throw "Version $Version of $(Split-Path $ImagePath -Leaf) was not found." }
    Remove-Item -LiteralPath $v.Folder -Recurse -Force
}

function Get-ImageVersionsToPrune {
    # Versions beyond the newest -Keep, leaving out the ones answer files are pinned to.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][int]$Keep, [string[]]$Pinned = @())
    if ($Keep -lt 0) { throw 'Keep must be 0 or more.' }
    @(Get-ImageVersions -ImagePath $ImagePath | Select-Object -Skip $Keep | Where-Object { $_.Version -notin $Pinned })
}

function Publish-CapturedImage {
    <#
    .SYNOPSIS
        After a capture into -Staging: keeps the image it replaces (-Existing) as a version, publishes the new image to
        -ImagesDir and applies the image's keep limit. Returns the new file name (Name.wim or Name.esd).
    .DESCRIPTION
        Used by Capture-VMImage.ps1, which imports DeployCommon.psm1 for Write-DeployLog.
        $State.Swapping turns true when publication begins. On failure the caller keeps the staging folder for recovery.
    #>
    param(
        [Parameter(Mandatory)][string]$Staging,
        [Parameter(Mandatory)][string]$ImagesDir,
        [Parameter(Mandatory)][string]$Name,
        [string]$Compression,
        [string[]]$Existing,
        [string]$ContentRoot,
        [Parameter(Mandatory)][hashtable]$State
    )
    $ImagesDir = (Get-Item -LiteralPath $ImagesDir -ErrorAction Stop).FullName
    $Staging = (Get-Item -LiteralPath $Staging -ErrorAction Stop).FullName
    $newLeaf = $Name + (Get-ImageFileExtension -Compression $Compression)
    $destination = Join-Path $ImagesDir $newLeaf
    if ($Staging -ne $ImagesDir) {
        $incoming = Join-Path $Staging $newLeaf
        $destinationStage = $null
        $State.Swapping = $true
        try {
            if ((Split-Path $Staging -Parent) -ne $ImagesDir.TrimEnd('\', '/')) {
                $destinationStage = Join-Path $ImagesDir ".capture-$([guid]::NewGuid().ToString('N')).tmp"
                [IO.File]::Copy($incoming, $destinationStage)
                $incoming = $destinationStage
            }
            if ([IO.File]::Exists($destination)) {
                $v = Publish-ImageReplacement -ImagePath $destination -ReplacementPath $incoming -Reason 'Replaced by a new capture'
                Write-DeployLog "Kept the previous $newLeaf as version $($v.Version)"
            } else {
                [IO.File]::Move($incoming, $destination)
            }
            # A compression change uses a new filename. Publish that file before archiving the previous extension.
            foreach ($old in $Existing | Where-Object { (Split-Path $_ -Leaf) -ne $newLeaf }) {
                if (-not (Test-Path -LiteralPath $old -PathType Leaf)) { continue }
                $v = Save-ImageVersion -ImagePath $old -Move -Reason 'Replaced by a new capture'
                Write-DeployLog "Kept the previous $(Split-Path $old -Leaf) as version $($v.Version)"
            }
            # The name has new contents. Sidecars archived with a previous format must not describe the new capture.
            foreach ($file in Get-ImageSidecarFiles -ImagePath $destination) { [IO.File]::Delete($file.FullName) }
        } finally {
            if ($destinationStage) { Remove-Item -LiteralPath $destinationStage -Force -ErrorAction SilentlyContinue }
        }
        Remove-Item -LiteralPath $Staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($Existing) {
        if ($Existing | Where-Object { (Split-Path $_ -Leaf) -ne $newLeaf }) {
            Write-DeployLog "The new version is $newLeaf but the old one was $(($Existing | ForEach-Object { Split-Path $_ -Leaf }) -join ', '). Point answer files at Images\$newLeaf." -Level WARN
        }
        if ($ContentRoot) {
            try {
                $pruned = @(Invoke-ImageVersionRetention -ContentRoot $ContentRoot -ImagePath (Join-Path $ImagesDir $newLeaf))
                if ($pruned) { Write-DeployLog "Deleted older versions beyond the keep limit: $(($pruned.Version) -join ', ')" }
            } catch { Write-DeployLog "Could not apply the keep limit: $($_.Exception.Message)" -Level WARN }
        }
    }
    $newLeaf
}

Export-ModuleMember -Function Enter-ImageWriteLease, Publish-ImageReplacement, Get-ExistingImageFiles, Get-ImageFileExtension, Get-CaptureImageArgs, Get-CaptureExclusionList, New-CaptureConfigFile, Convert-ImageToEsd, Publish-CapturedImage, Test-ImageVersionName, Get-ImageFileItem, Get-ImageVersions, Get-ImageVersionPath,
    Save-ImageVersion, Restore-ImageVersion, Remove-ImageVersion, Get-ImageVersionsToPrune,
    Get-ImageVersionUsage, Get-VersionsToKeep, Invoke-ImageVersionRetention,
    Test-ImageHardLinks
