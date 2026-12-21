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
        '\Windows\MEMORY.DMP', '\Windows\Minidump', '\Windows\LiveKernelReports',
        # First boot's checkpoint folder on a reference PC that was deployed by this tool (each deploy makes its own)
        '\Temp\.firstboot-state'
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

function Get-VerifiedImageEditions {
    # A missing or unreadable index must stop publication, including after recovery compression.
    param([Parameter(Mandatory)][string]$ImagePath, [object[]]$Expected)
    $actual = @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)
    if (-not $actual.Count) { throw "No editions found in $ImagePath." }
    if ($null -ne $Expected -and $actual.Count -ne $Expected.Count) {
        throw "Expected $($Expected.Count) editions in $ImagePath but found $($actual.Count)."
    }
    for ($i = 0; $i -lt $actual.Count; $i++) {
        $edition = $actual[$i]
        if ($edition.ImageIndex -ne ($i + 1) -or [string]::IsNullOrWhiteSpace($edition.ImageName)) {
            throw "Missing edition metadata for index $($i + 1) in $ImagePath."
        }
        if ($Expected -and ($edition.ImageIndex -ne $Expected[$i].ImageIndex -or $edition.ImageName -ne $Expected[$i].ImageName)) {
            throw "The edition at index $($i + 1) in $ImagePath does not match the source image."
        }
    }
    $actual
}

function Convert-ImageToEsd {
    # Only discard the working WIM once every edition is present in the compressed image.
    # OnProgress receives overall percent, current index, number of editions and percent for this index.
    param([Parameter(Mandatory)][string]$WimPath, [scriptblock]$OnProgress, [object[]]$Expected)
    $editions = @(Get-VerifiedImageEditions -ImagePath $WimPath -Expected $Expected)
    $esd = [IO.Path]::ChangeExtension($WimPath, '.esd')
    if ([IO.File]::Exists($esd)) { throw "The output file already exists: $esd" }
    $report = $OnProgress
    foreach ($edition in $editions) {
        $index = $edition.ImageIndex
        $exportArgs = @('/Export-Image', "/SourceImageFile:$WimPath", "/SourceIndex:$index", "/DestinationImageFile:$esd", '/Compress:recovery', '/CheckIntegrity')
        if ($report) {
            $update = {
                param($pct)
                if ($null -ne $pct) {
                    $overall = (100.0 * ($index - 1) + $pct) / $editions.Count
                    & $report $overall $index $editions.Count $pct | Out-Null
                }
            }
            & $update 0
            Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $exportArgs -OnProgress $update
        } else {
            Invoke-Native -FilePath 'dism.exe' -ArgumentList $exportArgs
        }
    }
    $null = Get-VerifiedImageEditions -ImagePath $esd -Expected $editions
    [IO.File]::Delete($WimPath)
    $esd
}

function Get-ImageFileKey {
    # Include the WIM header (image GUID and resource locations) in the cheap list key.
    param([Parameter(Mandatory)][string]$ImagePath)
    $f = New-Object IO.FileInfo $ImagePath
    if (-not $f.Exists) { return '' }
    try { $stream = [IO.File]::Open($ImagePath, 'Open', 'Read', 'ReadWrite, Delete') }
    catch { return '' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $reader = [IO.BinaryReader]::new($stream)
        $header = [BitConverter]::ToString($sha.ComputeHash($reader.ReadBytes(4096)))
        "$($f.Length)|$($f.LastWriteTimeUtc.ToString('o'))|$header"
    } finally { $sha.Dispose(); $stream.Dispose() }
}

function Get-ImageJobLogFolder {
    # Where a capture, update or rollback of -ImagePath copies its log when it ends: the content root's Logs folder
    # when the image is in <root>\Images and that folder exists (the console lists it), else -Fallback.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Fallback)
    $imagesDir = Split-Path $ImagePath -Parent
    $logs = Join-Path (Split-Path $imagesDir -Parent) 'Logs'
    if ((Split-Path $imagesDir -Leaf) -eq 'Images' -and (Test-Path -LiteralPath $logs)) { $logs } else { $Fallback }
}

function Save-ImageJobLog {
    # The end of a capture, update or rollback: its log copied to -Folder as <Kind>-<name>_<yyyyMMdd-HHmm>_<status>.log
    # (CAPTURE-VM, SERVICE, VERSION), the names the console's log list reads. A copy that fails is not an error.
    param([Parameter(Mandatory)][string]$LogPath, [Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Status, [datetime]$Now = (Get-Date))
    try {
        New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop | Out-Null
        $stem = "{0}-{1}_{2:yyyyMMdd-HHmm}" -f $Kind, $Name, $Now
        $destination = Join-Path $Folder ("${stem}_$Status.log")
        try { [IO.File]::Copy($LogPath, $destination, $false) }
        catch [IO.IOException] {
            if ([IO.File]::Exists($destination)) {
                [IO.File]::Copy($LogPath, (Join-Path $Folder ("$stem-$([guid]::NewGuid().ToString('N'))_$Status.log")), $false)
            }
        }
    } catch { }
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
    $checkName = [IO.Path]::GetFileName((Get-ImageCheckPath $ImagePath))
    # -Force: the check record is hidden (Set-ImageHelperFileHidden).
    @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -in "$base.updates.json", $checkName })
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
        $archived = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($version.Substring(0, 13), $script:StampFormat, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$archived)) {
            Write-Warning "Ignoring an invalid archive date in $($d.Name)."
            continue
        }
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
    @($versions | Sort-Object Archived, @{ Expression = {
        if ($_.Version.Length -gt 13) { [double]$_.Version.Substring(14) } else { 0 }
    }} -Descending)
}

function Get-ImageVersionUsage {
    # Version -> names of the answer files deploying it, for one image. '' is the current image.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -RequireComplete -Keys {
        param($a) if ((Split-Path ($a.ImageFile -replace '\\', '/') -Leaf) -eq $ImageName) { "$($a.ImageVersion)" }
    }.GetNewClosure()
}

function Invoke-ImageVersionRetention {
    # Deletes the oldest unpinned versions beyond the newest 2 (a fixed number, one setting fewer; the
    # old versionsToKeep in deploy-settings.json is no longer read). Versions an answer file is pinned to, and -Protect
    # (e.g. the version just rolled back to), are never deleted. Returns the versions deleted.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImagePath, [int]$Keep = 2, [string[]]$Protect = @())
    if ($Keep -le 0) { return @() }
    try { $pinned = @((Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName (Split-Path $ImagePath -Leaf)).Keys) + $Protect }
    catch { Write-Warning "Skipping version cleanup. $($_.Exception.Message)"; return }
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
    if ($ReplacementPath) { $ReplacementPath = (Get-Item -LiteralPath $ReplacementPath -Force -ErrorAction Stop).FullName }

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
        Save-JsonFile -Path (Join-Path $folder 'version.json') -Depth 6 -InputObject ([pscustomobject]@{ image = (Split-Path $ImagePath -Leaf)
            archived = $Date.ToString('yyyy-MM-dd HH:mm'); reason = $Reason; note = "$Note" })
        foreach ($f in Get-ImageSidecarFiles -ImagePath $ImagePath) {
            Copy-Item -LiteralPath $f.FullName -Destination $folder -Force -ErrorAction Stop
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

function Restore-ImageVersion {
    <#
    .SYNOPSIS
        Rolls an image back: the current image becomes a new version, then the chosen version becomes current again (linked, not copied).
        The chosen version stays archived, so answer files pinned to it keep working. Returns the version that now
        holds the image that was current.
    #>
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Version, [datetime]$Date = (Get-Date))
    $source = Get-ImageVersionPath -ImagePath $ImagePath -Version $Version
    $dir = Split-Path $ImagePath -Parent
    $sourceFile = Get-ImageFileItem -ImagePath $source
    if (-not $sourceFile) { throw "Version $Version of $(Split-Path $ImagePath -Leaf) is not a file." }
    Assert-ImageCheckPassed -ImagePath $source
    $sourceSidecars = @(Get-ImageSidecarFiles -ImagePath $source)
    $currentSidecars = @(Get-ImageSidecarFiles -ImagePath $ImagePath)

    $archived = $null
    if (Get-ImageFileItem -ImagePath $ImagePath) {
        $archived = Save-ImageVersion -ImagePath $ImagePath -Move -Date $Date -Reason "Replaced by a rollback to $Version"
    }
    try {
        # The image is linked. Metadata is copied or cleared, so the rolled-back image has exactly its own metadata.
        Set-ImageFileLink -Source $sourceFile.FullName -Destination $ImagePath
        foreach ($f in $sourceSidecars) { Copy-Item -LiteralPath $f.FullName -Destination $dir -Force -ErrorAction Stop }
        $currentSidecars | Where-Object Name -notin $sourceSidecars.Name | Remove-Item -Force -ErrorAction Stop
    } catch {
        # Undo: drop the partial copy and put the image that was current back.
        foreach ($f in @($sourceFile) + $sourceSidecars) { Remove-Item -LiteralPath (Join-Path $dir $f.Name) -Force -ErrorAction SilentlyContinue }
        if ($archived) {
            $archivedImage = Join-Path $archived.Folder (Split-Path $ImagePath -Leaf)
            Move-Item -LiteralPath $archivedImage -Destination $ImagePath -Force -ErrorAction Stop
            foreach ($f in Get-ImageSidecarFiles -ImagePath $archivedImage) { Copy-Item -LiteralPath $f.FullName -Destination $dir -Force -ErrorAction Stop }
            Remove-Item -LiteralPath $archived.Folder -Recurse -Force
        }
        throw
    }
    $archived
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
    $Staging = (Get-Item -LiteralPath $Staging -Force -ErrorAction Stop).FullName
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
                if ((Get-FileHash -LiteralPath $incoming -Algorithm SHA256 -ErrorAction Stop).Hash -ne
                    (Get-FileHash -LiteralPath $destinationStage -Algorithm SHA256 -ErrorAction Stop).Hash) {
                    throw 'Capture copy failed verification. The previous image was left unchanged.'
                }
                $incoming = $destinationStage
            }
            if ([IO.File]::Exists($destination)) {
                $v = Save-ImageVersion -ImagePath $destination -ReplacementPath $incoming -Reason 'Replaced by a new capture'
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
        } finally {
            if ($destinationStage) { Remove-Item -LiteralPath $destinationStage -Force -ErrorAction SilentlyContinue }
        }
        Remove-Item -LiteralPath $Staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    # The old image's update history went into its version folder with it. A new capture starts with
    # none: left here, the next Update image would think the new capture already has the old image's updates.
    foreach ($f in Get-ImageSidecarFiles -ImagePath $destination) {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
        Write-DeployLog "Cleared $($f.Name): it described the image this capture replaced."
    }
    if ($Existing) {
        if ($Existing | Where-Object { (Split-Path $_ -Leaf) -ne $newLeaf }) {
            Write-DeployLog "The new version is $newLeaf but the old one was $(($Existing | ForEach-Object { Split-Path $_ -Leaf }) -join ', '). Point templates at Images\$newLeaf." -Level WARN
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

#region Image lock

# One console at a time may change an image: Update image, a capture saved under its name,
# a rollback and deleting versions each hold Images\<name>.lock while they run. Two consoles on the same share would
# otherwise update, replace or roll back the same image at once. The lock names the PC, the user, what runs and
# since when. A lock is stale, and taken over, when its job is gone: on the same PC its process no longer runs; from
# another PC (whose processes can't be seen) it is older than -StaleHours (24: no job here takes that long).

function Set-ImageHelperFileHidden {
    # The helper files next to an image (<name>.lock, <name>.lock.guard, <name>.wim.check.json) are hidden in
    # Explorer, so the Images folder shows only images (Patrick, 2026-12-21). Writes still work: the lock is created
    # new, the guard opened with OpenOrCreate, the check record swapped in with File.Replace or deleted and moved;
    # none of them opens a hidden file with FileMode.Create, which Windows refuses. A file that is gone is skipped.
    param([Parameter(Mandatory)][string]$Path)
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        if (-not ($attributes -band [IO.FileAttributes]::Hidden)) { [IO.File]::SetAttributes($Path, $attributes -bor [IO.FileAttributes]::Hidden) }
    } catch { }
}

function Get-ImageLockPath {
    # Images\<name>.lock, for <name>.wim and <name>.esd alike (a capture can change the extension).
    param([Parameter(Mandatory)][string]$ImagePath)
    [IO.Path]::Combine([IO.Path]::GetDirectoryName($ImagePath), [IO.Path]::GetFileNameWithoutExtension($ImagePath) + '.lock')
}

function Get-ImageLock {
    <#
    .SYNOPSIS
        The lock on an image, or $null: Path, Computer, User, Operation, Started, Pid, Token, Stale (and StaleWhy), Text
        (one line for the operator). -ProcessAlive is for tests: { param($Pid, $StartTicks) } -> $true when that
        process still runs on this PC.
    #>
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [datetime]$Now = (Get-Date),
        [int]$StaleHours = 24,
        [scriptblock]$ProcessAlive = {
            param($ProcessId, $StartTicks)
            $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
            if (-not $p) { return $false }
            $started = try { $p.StartTime.ToUniversalTime().Ticks } catch { $null }
            # No start time readable (another user's process): trust the PID.
            -not $started -or -not $StartTicks -or [Math]::Abs($started - [int64]$StartTicks) -lt [TimeSpan]::TicksPerSecond
        }
    )
    $path = Get-ImageLockPath -ImagePath $ImagePath
    # A guard left visible by an older console is hidden when the Images tab looks at the image.
    if ([IO.File]::Exists("$path.guard")) { Set-ImageHelperFileHidden "$path.guard" }
    if (-not [IO.File]::Exists($path)) { return $null }
    $data = try { [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { $null }
    $written = try { [IO.File]::GetLastWriteTime($path) } catch { $Now }
    if (-not $data) {
        # Being written right now, or damaged: damaged once it is a few minutes old.
        $stale = ($Now - $written).TotalMinutes -ge 2
        return [pscustomobject]@{ Path = $path; Computer = ''; User = ''; Operation = ''; Started = $written; Pid = 0; Token = ''
            Stale = $stale; StaleWhy = 'the lock file is unreadable'; Text = "$([IO.Path]::GetFileName($path)) can't be read" }
    }
    $started = ConvertFrom-IsoTime $data.started -Local
    if (-not $started) { $started = $written }
    $here = "$($data.computer)" -ieq "$env:COMPUTERNAME"
    $stale = $false; $why = ''
    if ($here) {
        if (-not (& $ProcessAlive ([int]$data.pid) $data.processStart)) { $stale = $true; $why = "its process ($($data.pid)) no longer runs on this PC" }
    } elseif (($Now - $started).TotalHours -ge $StaleHours) {
        $stale = $true; $why = "it is more than $StaleHours hours old"
    }
    [pscustomobject]@{
        Path = $path; Computer = "$($data.computer)"; User = "$($data.user)"; Operation = "$($data.operation)"; Started = $started
        Pid = [int]$data.pid; Token = "$($data.token)"; Stale = $stale; StaleWhy = $why
        Text = '{0} on {1} ({2}) since {3:yyyy-MM-dd HH:mm}' -f $(if ($data.operation) { $data.operation } else { 'A job' }), $data.computer, $data.user, $started
    }
}

function Lock-Image {
    <#
    .SYNOPSIS
        Takes the image's lock for -Operation, or throws a short line naming who holds it. A stale lock is taken over
        (-OnNote says so). Returns the lock to pass to Unlock-Image in a finally block.
    #>
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][string]$Operation,
        [int]$StaleHours = 24,
        [datetime]$Now = (Get-Date),
        [scriptblock]$ProcessAlive,
        [scriptblock]$OnNote = { param($m) }
    )
    $path = Get-ImageLockPath -ImagePath $ImagePath
    $name = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
    $me = Get-Process -Id $PID
    $record = [ordered]@{
        computer = "$env:COMPUTERNAME"; user = "$(if ($env:USERDOMAIN) { "$env:USERDOMAIN\" })$env:USERNAME"; operation = $Operation
        started = $Now.ToUniversalTime().ToString('o'); pid = $PID
        processStart = $(try { $me.StartTime.ToUniversalTime().Ticks } catch { 0 }); token = [guid]::NewGuid().ToString('N')
    }
    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes((ConvertTo-Json -InputObject ([pscustomobject]$record)))
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    # The server releases this exclusive handle if the process dies. Keep the guard
    # file in place so a waiter never opens a different inode during replacement.
    try { $guard = [IO.File]::Open("$path.guard", 'OpenOrCreate', 'ReadWrite', 'None') }
    catch {
        $busy = Get-ImageLock -ImagePath $ImagePath
        throw "$name is being changed: $($busy.Text). Wait for it to finish, then try again. If that job no longer runs, right-click the image and choose Remove lock."
    }
    Set-ImageHelperFileHidden "$path.guard"
    $acquired = $false
    try {
        for ($try = 0; $try -lt 2; $try++) {
            try {
                # CreateNew is atomic, on a share too: of two consoles only one creates the file.
                $fs = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
                Set-ImageHelperFileHidden $path
                $acquired = $true
                return [pscustomobject]@{ Path = $path; Token = $record.token; Operation = $Operation; Guard = $guard }
            } catch [IO.IOException] {
                $lockArgs = @{ ImagePath = $ImagePath; Now = $Now; StaleHours = $StaleHours }
                if ($ProcessAlive) { $lockArgs.ProcessAlive = $ProcessAlive }
                $held = Get-ImageLock @lockArgs
                if (-not $held) { continue }   # released in between: try again
                if (-not $held.Stale -or $try -gt 0) {
                    throw "$name is being changed: $($held.Text). Wait for it to finish, then try again. If that job no longer runs, right-click the image and choose Remove lock."
                }
                & $OnNote "Took over a stale lock on $name ($($held.Text)): $($held.StaleWhy)."
                $latest = Get-ImageLock @lockArgs
                if (-not $latest -or -not $latest.Stale -or $latest.Token -ne $held.Token) { continue }
                try { [IO.File]::Delete($path) } catch { throw "$name has a stale lock ($($held.Text)) that can't be removed: delete $path." }
            }
        }
        throw "Could not lock $name. Try again."
    } finally { if (-not $acquired) { $guard.Dispose() } }
}

function Remove-ImageLock {
    <#
    .SYNOPSIS
        Removes a lock the operator says is left over (Images tab, right-click > Remove lock): a console on another PC
        that crashed or was closed mid-job leaves its lock for 24 hours otherwise. -Token is the lock the operator saw
        (Get-ImageLock); a lock taken since by another job (other token) is left alone. Returns $true when removed.
    #>
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][AllowEmptyString()][string]$Token)
    $path = Get-ImageLockPath -ImagePath $ImagePath
    if (-not [IO.File]::Exists($path)) { return $false }
    try { $guard = [IO.File]::Open("$path.guard", 'OpenOrCreate', 'ReadWrite', 'None') } catch { return $false }
    try {
        $data = try { [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { $null }
        # An unreadable lock has no token: the operator saw it as unreadable (empty token) and may remove it.
        if ("$(if ($data) { $data.token })" -ne $Token) { return $false }
        [IO.File]::Delete($path)
        $true
    } finally { $guard.Dispose() }
}

function Assert-ImageLock {
    param([Parameter(Mandatory)]$Lock)
    $Lock.Guard.Flush($true)
    $data = [IO.File]::ReadAllText($Lock.Path) | ConvertFrom-Json -ErrorAction Stop
    if ($data.token -ne $Lock.Token) { throw 'Image lock ownership changed. Operation stopped.' }
}

function Unlock-Image {
    # Releases a lock Lock-Image returned. Only this job's own lock (same token) is deleted.
    param($Lock)
    if (-not $Lock -or -not $Lock.Guard -or -not $Lock.Guard.CanWrite) { return }
    try {
        Assert-ImageLock $Lock
        [IO.File]::Delete($Lock.Path)
    } catch { Write-Warning "Image lock was not released. $($_.Exception.Message)" }
    finally { $Lock.Guard.Dispose() }
}

#endregion

#region Image check (the full check, on the console PC)

function Get-ImageCheckPath {
    # Images\<filename>.check.json, next to the image: the result of its last full check.
    param([Parameter(Mandatory)][string]$ImagePath)
    "$ImagePath.check.json"
}

function Get-ImageCheckRecord([string]$ImagePath) {
    $path = Get-ImageCheckPath $ImagePath
    if (-not [IO.File]::Exists($path)) {
        # Older consoles used a shared stem for WIM and ESD. Only honor the matching file.
        $path = [IO.Path]::ChangeExtension($ImagePath, 'check.json')
        if (-not [IO.File]::Exists($path)) { return }
    }
    # A record written by an older console is hidden when the Images card reads it.
    Set-ImageHelperFileHidden $path
    $record = Read-JsonFile -Path $path
    if (-not $record -or $record.ok -isnot [bool] -or -not $record.image -or -not $record.key) {
        throw "Invalid image check record at $path. Run Check image again."
    }
    if ($record.image -eq [IO.Path]::GetFileName($ImagePath)) { $record }
}

function Assert-ImageCheckPassed {
    param([string]$ImagePath, [string]$Key)
    $record = Get-ImageCheckRecord $ImagePath
    if (-not $record -or $record.ok) { return }
    if (-not $Key) { $Key = Get-ImageFileKey $ImagePath }
    if (-not $Key -or $record.key -eq $Key) {
        throw "Image $ImagePath failed its last full check. Repair it and run Check image again."
    }
}

function Test-ImageIntegrity {
    <#
    .SYNOPSIS
        The full check of an image file: every chunk against the checksums DISM stored at capture (/CheckIntegrity),
        then every edition opens. Throws a short line when it is damaged; returns what was checked.
        Run after a capture and an update, before the file is published, and by the console's Check image. The deploy
        does not repeat it (Patrick, 2026-12-17: just apply the image), so a published image has always been checked.
    #>
    param([Parameter(Mandatory)][string]$ImagePath, [scriptblock]$OnProgress)
    $check = Test-ImageFile -Path $ImagePath -Full -OnProgress $OnProgress
    if (-not $check.Ok) { throw "The image is damaged: $($check.Problem)." }
    $editions = @(Get-VerifiedImageEditions -ImagePath $ImagePath)
    $what = "$($check.Checked); $($editions.Count) edition(s) open"
    if ($check.MissingIntegrity) { $what += ' (no checksums in this image: it was only read through)' }
    [pscustomobject]@{ Checked = $what; NoChecksums = [bool]$check.MissingIntegrity }
}

function Save-ImageCheckRecord {
    # Writes Images\<filename>.check.json for the image as it is now (Get-ImageFileKey), so the Images card can say when
    # it was last checked. A file changed since (update, rollback, copy) no longer matches the record.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][bool]$Ok, [string]$Detail, [datetime]$Now = (Get-Date))
    $path = Get-ImageCheckPath $ImagePath
    $leaf = [IO.Path]::GetFileName($ImagePath)
    Save-JsonFile -Path $path -Depth 6 -InputObject ([pscustomobject]@{
        image = $leaf; checked = $Now.ToString('o'); ok = $Ok; detail = "$Detail"
        key = (Get-ImageFileKey -ImagePath $ImagePath) })
    Set-ImageHelperFileHidden $path
    # The older name (<name>.check.json) for this same image is replaced by this one. A record there for the other
    # file of that name (<name>.esd next to <name>.wim) is still that file's record and stays.
    $old = [IO.Path]::ChangeExtension($ImagePath, 'check.json')
    if ($old -ne $path -and [IO.File]::Exists($old)) {
        $oldRecord = Read-JsonFile -Path $old
        if ($oldRecord -and "$($oldRecord.image)" -eq $leaf) { try { [IO.File]::Delete($old) } catch { } }
    }
}

function Get-ImageCheckText {
    # One line for the Images card: 'Checked 2026-12-17, no damage', 'Check failed 2026-12-17: ...', or
    # 'Not checked since it changed' / 'Not checked yet' (right-click > Check image).
    param([Parameter(Mandatory)][string]$ImagePath, [string]$Key)   # Key: Get-ImageFileKey's answer, when the caller has it
    $record = try { Get-ImageCheckRecord $ImagePath } catch { return 'Check record unreadable' }
    if (-not $record -or -not $record.checked) { return 'Not checked yet' }
    # PowerShell 7's ConvertFrom-Json already turns the ISO time into a DateTime; 5.1 leaves the text.
    $when = try {
        if ($record.checked -is [datetime]) { $record.checked.ToString('yyyy-MM-dd') }
        else { ([datetimeoffset]::Parse("$($record.checked)", [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime.ToString('yyyy-MM-dd') }
    } catch { '' }
    if (-not $Key) { $Key = Get-ImageFileKey -ImagePath $ImagePath }
    if ("$($record.key)" -ne $Key) { return 'Not checked since it changed' }
    if ($record.ok -and $record.detail -match 'no checksums') { return "Checked $when, readable only (no checksums)" }
    if ($record.ok -eq $true) { "Checked $when, no damage" } else { "Check failed $($when): $($record.detail)" }
}

#endregion

Export-ModuleMember -Function Assert-ImageCheckPassed, Get-ImageCheckPath, Test-ImageIntegrity, Save-ImageCheckRecord, Get-ImageCheckText, Get-ImageJobLogFolder, Save-ImageJobLog, Get-ImageLockPath, Get-ImageLock, Lock-Image, Assert-ImageLock, Unlock-Image, Remove-ImageLock, Get-ExistingImageFiles, Get-ImageFileExtension, Get-CaptureImageArgs, Get-CaptureExclusionList, New-CaptureConfigFile, Get-VerifiedImageEditions, Convert-ImageToEsd, Publish-CapturedImage, Test-ImageVersionName, Get-ImageFileKey, Get-ImageFileItem, Get-ImageVersions, Get-ImageVersionPath,
    Save-ImageVersion, Restore-ImageVersion, Remove-ImageVersion, Get-ImageVersionsToPrune,
    Get-ImageVersionUsage, Invoke-ImageVersionRetention,
    Test-ImageHardLinks
