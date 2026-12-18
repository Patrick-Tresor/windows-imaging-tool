# Part of ConsoleData.psm1: image versions and image updates.
# Dot-sourced by ConsoleData.psm1 into its own scope, so its functions are exported with the rest and use its imports.

#region Image versions

function Get-ImageVersionRows {
    # The current image and its archived versions, for the console's Versions dialog and the answer file editor.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    $pinnedBy = { param($v) if ($usage.ContainsKey($v)) { $usage[$v] -join ', ' } else { '' } }
    $file = Get-ImageFileItem -ImagePath $path
    if ($file) {
        [pscustomobject]@{
            Version   = ''
            Label     = 'Current'
            Date      = $file.LastWriteTime
            Reason    = 'In use by templates without a version'
            Note      = ''
            SizeGB    = [Math]::Round($file.Length / 1GB, 2)
            UsedBy    = & $pinnedBy ''
            ImagePath = $path
        }
    }
    foreach ($v in Get-ImageVersions -ImagePath $path) {
        [pscustomobject]@{
            Version   = $v.Version
            Label     = $v.Version
            Date      = $v.Archived
            Reason    = $v.Reason
            Note      = $v.Note
            SizeGB    = $v.SizeGB
            UsedBy    = & $pinnedBy $v.Version
            ImagePath = $v.ImagePath
        }
    }
}

function Remove-ImageVersions {
    # Deletes archived versions, refusing any that an answer file is pinned to.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$ImageName,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Version
    )
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    $pinned = @($Version | Where-Object { $_ -and $usage.ContainsKey($_) })
    if ($pinned) {
        throw ("Templates still use {0}: {1}. Change them first." -f ($pinned -join ', '), (($pinned | ForEach-Object { $usage[$_] }) -join ', '))
    }
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    # Not while another console updates, captures or rolls back this image (Lock-Image).
    $lock = Lock-Image -ImagePath $path -Operation 'Delete versions'
    try { foreach ($v in $Version | Where-Object { $_ }) { Remove-ImageVersion -ImagePath $path -Version $v } }
    finally { Unlock-Image $lock }
}

function Get-ImageEditions {
    # "index: name" for each edition in an image file, e.g. for the editor's list when a version is pinned.
    param([Parameter(Mandatory)][string]$ImagePath)
    @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop | ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" })
}


#endregion

#region Image updates

function Get-UpdateKB {
    # KB number from a Microsoft Update Catalog file name, e.g. windows11.0-kb5044284-x64_<hash>.msu -> KB5044284.
    param([string]$FileName)
    if ($FileName -match '(?i)kb(\d{6,8})') { "KB$($Matches[1])" } else { '' }
}

function Get-UpdatePackageRows {
    # .msu and .cab files from the given files and folders, in the order they are applied: a standalone servicing
    # stack update first ("ssu" in its name), then Windows updates, then an enablement package (it needs the
    # cumulative update first), then .NET (catalog names contain "ndp"), then
    # anything else; oldest KB first in each. Windows 10 21H2 and later ship the SSU inside the cumulative update.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Path)
    $files = foreach ($p in $Path) {
        if (Test-Path -LiteralPath $p -PathType Container) { Get-ChildItem -LiteralPath $p -File | Where-Object Extension -in '.msu', '.cab' }
        elseif (Test-Path -LiteralPath $p) { Get-Item -LiteralPath $p }
    }
    $files | Sort-Object FullName -Unique | ForEach-Object {
        $info = Get-UpdatePackageInfo -Path $_.Name
        [pscustomobject]@{
            Name     = $_.Name
            KB       = $info.KB
            Kind     = $info.Kind
            SizeMB   = [Math]::Round($_.Length / 1MB)
            FullName = $_.FullName
            Order    = $info.Order
            KBNumber = $info.KBNumber
        }
    } | Sort-Object Order, KBNumber, Name | Select-Object Name, KB, Kind, SizeMB, FullName
}

function Get-ImageServicingHistoryPath {
    # Images\<name>.updates.json, next to the image (split images use the first part's name).
    param([Parameter(Mandatory)][string]$ImagePath)
    Join-Path (Split-Path $ImagePath -Parent) ([IO.Path]::GetFileNameWithoutExtension($ImagePath) + '.updates.json')
}

function Get-ImageServicingHistory {
    <#
    .SYNOPSIS
        The update history of this very image file. History written for another file (a new capture, or a .wim
        replaced by hand) is ignored, so a fresh image never looks like it already has the old one's updates.
        Older history files have no file key: they count unless the image file was written well after their last entry.
    #>
    param([Parameter(Mandatory)][string]$ImagePath, [switch]$VerifyContent)
    $path = Get-ImageServicingHistoryPath -ImagePath $ImagePath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try { $data = Get-Content -Raw -LiteralPath $path -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { Write-Warning "Cannot read servicing history $path. Updates are unverified."; return @() }
    $history = @($data.history | Where-Object { $_ })
    $file = New-Object IO.FileInfo $ImagePath
    if ($VerifyContent -and -not $file.Exists) { return @() }
    if (-not $file.Exists -or -not $history) { return $history }
    if ($VerifyContent -and (-not $data.sha256 -or $data.sha256 -ne (Get-FileSha256 -Path $ImagePath))) { return @() }
    if ("$($data.key)") {
        if ("$($data.key)" -ne (Get-ImageFileKey -ImagePath $ImagePath)) { return @() }
        return $history
    }
    $last = [datetime]::MinValue
    if ([datetime]::TryParse("$($history[-1].date)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$last) -and
        $file.LastWriteTime -gt $last.AddHours(2)) { return @() }
    $history
}

function Get-ImageInstalledKBs {
    <#
    .SYNOPSIS
        The KBs an earlier update job installed in every one of the given editions of this image (from its
        <image>.updates.json), so the next job does not download and add them again (it
        downloaded KB5143899 again for an image that already had it). Empty when the image has no history.
    #>
    param([Parameter(Mandatory)][string]$ImagePath, [int[]]$Index = @(), [AllowEmptyCollection()][object[]]$History)
    if (-not $PSBoundParameters.ContainsKey('History')) { $History = @(Get-ImageServicingHistory -ImagePath $ImagePath) }
    $installed = @($History | ForEach-Object { @($_.packages) } |
        Where-Object { $_ -and $_.result -eq 'Installed' })
    $kbs = @($installed | ForEach-Object { Get-UpdateKB "$($_.package)" } | Where-Object { $_ } | Select-Object -Unique)
    if (-not $Index) { return $kbs }
    @($kbs | Where-Object {
        $kb = $_
        $in = @($installed | Where-Object { (Get-UpdateKB "$($_.package)") -eq $kb } | ForEach-Object { [int]$_.index })
        -not @($Index | Where-Object { $_ -notin $in }).Count
    })
}

# Which cumulative update a Windows build holds ('26300.10253' -> KB5143899, 2026-12), looked up once in the Microsoft
# Update Catalog (Find-CumulativeUpdateForBuild) and kept in %LOCALAPPDATA%\ImagingConsole\UpdateBuilds.json: a build
# never changes its update. A build the catalog did not answer for is retried at the next console start.
$script:BuildUpdateCachePath = ''
$script:BuildUpdates = $null
$script:BuildUpdateMissing = @{}

function Get-BuildKey([string]$Version) {
    # '10.0.26300.10253' or '26300.10253' -> '26300.10253'; '' without a revision.
    if ($Version -match '^(?:\d+\.\d+\.)?(\d+\.\d+)$') { $Matches[1] } else { '' }
}

function Get-BuildUpdateCache {
    if ($null -ne $script:BuildUpdates) { return $script:BuildUpdates }
    if (-not $script:BuildUpdateCachePath) {
        $script:BuildUpdateCachePath = [IO.Path]::Combine("$env:LOCALAPPDATA", 'ImagingConsole', 'UpdateBuilds.json')
    }
    $script:BuildUpdates = @{}
    try {
        if ([IO.File]::Exists($script:BuildUpdateCachePath)) {
            $data = [IO.File]::ReadAllText($script:BuildUpdateCachePath) | ConvertFrom-Json
            foreach ($p in @($data.PSObject.Properties)) { if ($p.Value.kb) { $script:BuildUpdates[$p.Name] = $p.Value } }
        }
    } catch { Write-ConsoleNote $_ }
    $script:BuildUpdates
}

function Get-BuildUpdate {
    # The cumulative update of a build from the cache ({ kb, month, preview }), or $null.
    param([string]$Build)
    $key = Get-BuildKey $Build
    if (-not $key) { return $null }
    (Get-BuildUpdateCache)[$key]
}

function Set-BuildUpdateResult {
    # The Images tab's catalog lookup for one build: -Update from Find-CumulativeUpdateForBuild is saved; none (not in
    # the catalog, or -Problem: it could not be reached) is remembered until the console closes, so it is not asked again.
    param([Parameter(Mandatory)][string]$Build, $Update, [string]$Problem)
    $key = Get-BuildKey $Build
    if (-not $key) { return }
    if ($Update -and $Update.Kb) {
        $cache = Get-BuildUpdateCache
        $cache[$key] = [pscustomobject]@{ kb = "$($Update.Kb)"; month = "$($Update.Month)"; preview = [bool]$Update.Preview }
        try {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($script:BuildUpdateCachePath))
            $out = [ordered]@{}
            foreach ($k in @($cache.Keys | Sort-Object)) { $out[$k] = $cache[$k] }
            Save-JsonFile -Path $script:BuildUpdateCachePath -InputObject ([pscustomobject]$out) -Depth 3
        } catch { Write-ConsoleNote $_ }
        $script:BuildUpdateMissing.Remove($key)
    } else {
        $script:BuildUpdateMissing[$key] = if ($Problem) { 'the Microsoft Update Catalog could not be reached to tell which cumulative update it has' }
                                           else { 'no cumulative update with this build in the Microsoft Update Catalog' }
    }
}

function Format-BuildUpdate {
    # { kb, month, preview } -> 'December 2026 update (KB5143899)'.
    # -Cumulative: 'December 2026 cumulative update (KB5143899)', for a sentence.
    param([Parameter(Mandatory)]$Update, [switch]$Cumulative)
    $when = [datetime]::MinValue
    $month = if ([datetime]::TryParseExact("$($Update.month)", 'yyyy-MM', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$when)) {
        $when.ToString('MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture) + ' '
    } else { '' }
    "$month$(if ($Update.preview) { 'preview ' })$(if ($Cumulative) { 'cumulative ' })update ($($Update.kb))"
}

function Get-ImageUpdateSummary {
    # Use the oldest of the latest matching cumulative installs across all current editions.
    # Do not let a later .NET, SSU or single-edition job reset the age of the whole image.
    # -Builds: each edition's version. When no update job recorded a cumulative update (a fresh capture), the build
    # tells which one the image holds (Get-BuildUpdate); LookupBuild asks the Images tab to look it up first.
    param($File, [object[]]$Versions, [datetime]$Now, [int[]]$Indexes, [string[]]$Builds = @())
    $history = @(Get-ImageServicingHistory -ImagePath $File.FullName)
    $upgradeStatus = @($history | Where-Object { $_.upgradeStatus } | Select-Object -Last 1 -ExpandProperty upgradeStatus) -join ''
    $byIndex = @{}
    foreach ($job in $history) {
        foreach ($pkg in $job.packages) {
            if ($pkg.result -ne 'Installed' -or -not $pkg.package -or $pkg.index -notin $Indexes) { continue }
            $info = Get-UpdatePackageInfo -Path $pkg.package
            if ($info.Cumulative -and $info.KB -ne 'KB5043080') {
                $at = [datetime]::MinValue
                if (-not [datetime]::TryParseExact("$($job.date)", 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$at) -or $at -gt $Now) {
                    $byIndex.Remove([int]$pkg.index)
                    continue
                }
                $byIndex[[int]$pkg.index] = [pscustomobject]@{ KB = $info.KB; Date = $job.date }
            }
        }
    }
    $last = $null
    $kbs = @($byIndex.Values | ForEach-Object KB | Select-Object -Unique)
    if ($Indexes -and $Indexes -notcontains 0 -and $byIndex.Count -eq $Indexes.Count -and $kbs.Count -eq 1) {
        $last = $byIndex.Values | Sort-Object Date | Select-Object -First 1
    }
    $attempt = ''
    if ($history) {
        $recent = $history[-1]
        if (-not ($recent.packages | Where-Object result -eq 'Installed')) {
            $attempt = "$($recent.date) - no packages installed"
        } elseif ($recent.upgradeStatus) {
            $attempt = $null
        } elseif (-not $last) {
            $attempt = "$($recent.date) - Windows update coverage unverified"
        } elseif ($recent.date -notin $byIndex.Values.Date) {
            $attempt = "$($recent.date) - no Windows cumulative update installed"
        }
    }
    $build = ''; $cu = $null; $lookup = ''; $missing = ''
    $keys = @($Builds | ForEach-Object { Get-BuildKey $_ } | Select-Object -Unique)
    if ($keys.Count -eq 1 -and $keys[0] -and $Builds.Count -eq $Indexes.Count) { $build = $keys[0] }
    if (-not $last -and $build) {
        $cu = Get-BuildUpdate -Build $build
        if (-not $cu) {
            if ($script:BuildUpdateMissing.ContainsKey($build)) { $missing = $script:BuildUpdateMissing[$build] } else { $lookup = $build }
        }
    }
    $captured = $File.LastWriteTime
    if ($last) {
        $label = "$($last.date)"
    } else {
        $kbs = @()
        if ($history) {
            # Older jobs rewrote the WIM even when every package was inapplicable.
            # Recover the original timestamp only from the first attempt's archive.
            $captured = [datetime]::MinValue
            $first = $history[0]
            if ($first.captured) {
                [void][datetime]::TryParse("$($first.captured)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$captured)
            } else {
                $prior = @($Versions | Where-Object { $_.Reason -like '*offline update*' -and $_.Archived.ToString('yyyy-MM-dd HH:mm') -eq $first.date })
                if ($prior.Count -eq 1) {
                    $old = Get-Item -LiteralPath $prior[0].ImagePath -ErrorAction SilentlyContinue
                    if ($old) { $captured = $old.LastWriteTime }
                }
            }
        }
        $label = if ($captured -eq [datetime]::MinValue) { 'Capture date unknown' } else { "Captured $($captured.ToString('yyyy-MM-dd'))" }
        if ($cu) { $kbs = @("$($cu.kb)") }
    }
    $fresh = Get-ImageFreshness -LastUpdated "$($last.date)" -Captured $captured -Now $Now
    $detail = @(
        if ($fresh.Detail) { $fresh.Detail }
        "File saved $($File.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))."
        if ($last) { "Installed $($kbs -join ', ') on every edition." }
        elseif ($cu) { "Build $build has the $(Format-BuildUpdate $cu -Cumulative)." }
        elseif ($byIndex.Count) { 'The same Windows cumulative update is not recorded for every edition.' }
        elseif ($lookup) { "Build ${build}: looking up its cumulative update in the Microsoft Update Catalog." }
        elseif ($missing) { "Build ${build}: $missing." }
        else { 'Windows cumulative update coverage could not be verified.' }
        if ($upgradeStatus) { $upgradeStatus }
        if ($attempt) { "Last attempt $attempt." }
    )
    $withKBs = if ($kbs) { "$label ($($kbs -join ', '))" } else { $label }
    [pscustomobject]@{
        UpdatedDateText = (@($label, $fresh.Text) | Where-Object { $_ }) -join ', '
        InstalledKBs = $(if ($cu) { Format-BuildUpdate $cu } else { $kbs -join ', ' })
        Updated = (@($withKBs, $fresh.Text) | Where-Object { $_ }) -join ', '
        Detail = $detail -join ' '
        Warn = $fresh.Warn -or -not ($last -or $cu)
        AppliedUpgrades = @(if ($upgradeStatus) {
            Get-ImageInstalledKBs -ImagePath $File.FullName -Index $Indexes -History $history |
                Where-Object { Test-EnablementPackage $_ }
        })
        UpgradeStatus = $upgradeStatus
        LastAttempt = $attempt
        LookupBuild = $lookup
    }
}

function Add-ImageServicingRecord {
    # Keep each attempt, including cases where all packages were inapplicable.
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string[]]$Builds = @(),
        [string]$UpgradeStatus,
        [switch]$Cleanup,
        [switch]$ResetBase,
        [datetime]$Date = (Get-Date),
        [datetime]$Captured = [datetime]::MinValue,
        # The history read before the job replaced the image file (Update-OfflineImage.ps1): after the swap the
        # file is new, so reading it again here would find history for another file and drop it.
        [AllowEmptyCollection()][object[]]$History
    )
    $history = @(if ($PSBoundParameters.ContainsKey('History')) { $History | Where-Object { $_ } } else { Get-ImageServicingHistory -ImagePath $ImagePath })
    if (-not $history -and $Captured -eq [datetime]::MinValue -and -not ($Results | Where-Object result -eq 'Installed')) {
        $Captured = (Get-Item -LiteralPath $ImagePath -ErrorAction Stop).LastWriteTime
    }
    $captureDate = if ($history) { $history[0].captured }
                   elseif ($Captured -ne [datetime]::MinValue) { $Captured.ToString('yyyy-MM-dd HH:mm') }
    $history += [pscustomobject]@{
        date      = $Date.ToString('yyyy-MM-dd HH:mm')
        captured  = $captureDate
        builds    = @($Builds)
        upgradeStatus = $UpgradeStatus
        cleanup   = [bool]$Cleanup
        resetBase = [bool]$ResetBase
        packages  = @($Results | ForEach-Object { [pscustomobject]@{ index = $_.index; package = $_.package; result = $_.result } })
    }
    Save-JsonFile -Path (Get-ImageServicingHistoryPath -ImagePath $ImagePath) -InputObject ([pscustomobject]@{
        sha256 = Get-FileSha256 -Path $ImagePath; key = Get-ImageFileKey -ImagePath $ImagePath; history = @($history) }) -Depth 5
}

function ConvertTo-PsLiteral([string]$Value) {
    # A value as a single-quoted PowerShell string, for the command lines below.
    "'" + ($Value -replace "'", "''") + "'"
}

function ConvertTo-EncodedArguments([string]$Command) {
    # powershell.exe arguments that run -Command. -File cannot pass an array to a [string[]] parameter, and
    # command-line quoting strips the quotes in -Command, so the command goes in encoded.
    @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command)))
}

function Get-ImageVersionArguments {
    # Command line for Invoke-ImageVersion.ps1 (roll back), run by the console hidden, with its steps in the image's
    # row, because copying an image takes minutes.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$ImageName,
        [string]$Version,
        [string]$ProgressFile,
        [string]$LogPath
    )
    if (-not (Test-ImageVersionName $Version)) { throw 'Select an earlier version to roll back to.' }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -ImagePath $(ConvertTo-PsLiteral (Join-ContentPath $ContentRoot "Images\$ImageName")) -Version $(ConvertTo-PsLiteral $Version)"
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    ConvertTo-EncodedArguments $cmd
}

function Get-ImageCheckArguments {
    # Command line for Test-GoldenImage.ps1 (Images > right-click > Check image), run by the console hidden, with its
    # step on the image's card: reading a whole image takes minutes.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [string]$ProgressFile,
        [string]$LogPath
    )
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -ImagePath $(ConvertTo-PsLiteral $ImagePath)"
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    ConvertTo-EncodedArguments $cmd
}

function Get-ImageUpdateArguments {
    # Command line for Update-OfflineImage.ps1, run by the console hidden, with a card in the Progress window.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Packages,
        [string]$UpgradeTo,
        [switch]$LatestUpdate,
        [int[]]$Index,
        [switch]$Cleanup,
        [switch]$ResetBase,
        [switch]$Reinstall,
        [string]$ProgressFile,
        [string]$LogPath
    )
    if (-not $Packages -and -not $LatestUpdate -and -not $UpgradeTo) { throw 'Tick "Download the latest cumulative update" or add an update package (.msu or .cab).' }
    if ($ResetBase -and -not $Cleanup) { throw 'Reset base needs component cleanup turned on.' }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -ImagePath $(ConvertTo-PsLiteral $ImagePath)"
    if ($Packages) { $cmd += ' -PackagePath ' + (($Packages | ForEach-Object { ConvertTo-PsLiteral $_ }) -join ',') }
    if ($UpgradeTo) { $cmd += ' -UpgradeTo ' + (ConvertTo-PsLiteral $UpgradeTo) }
    if ($LatestUpdate) { $cmd += ' -LatestUpdate' }
    if ($Index) { $cmd += " -Index $($Index -join ',')" }
    if ($Cleanup) { $cmd += ' -Cleanup' }
    if ($ResetBase) { $cmd += ' -ResetBase' }
    if ($Reinstall) { $cmd += ' -Reinstall' }
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    ConvertTo-EncodedArguments $cmd
}

function Get-CaptureSaveFolderProblem {
    # Why the capture wizard's Save to folder can't be used, or nothing. A missing folder is fine when its parent
    # exists (the capture creates it); a share must be written \\server\share\...
    param([string]$Path)
    $p = "$Path".Trim().Trim('"')
    if (-not $p) { return 'Choose where to save the image.' }
    if ($p -match '^\\\\[^\\]+$' -or ($p -notmatch '^\\\\[^\\]+\\[^\\]+' -and $p -notmatch '^[A-Za-z]:\\')) {
        return 'Save to must be a full folder path, like D:\Images or \\server\share\Images.'
    }
    if ([IO.Directory]::Exists($p)) { return $null }
    $parent = [IO.Path]::GetDirectoryName($p.TrimEnd('\'))
    if ($parent -and [IO.Directory]::Exists($parent)) { return $null }
    "The folder $p can't be reached. Check the path, and for a server that this PC can open the share."
}

function Get-VMCaptureArguments {
    # Command line for Capture-VMImage.ps1, run by the console in its own window: a shut-down VM's disk file,
    # sysprepped, or not with -SysprepAtDeploy (each PC runs sysprep at its first start).
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$DiskPath,
        [Parameter(Mandatory)][string]$Name,
        [string]$Description,
        [ValidateSet('max', 'recovery')][string]$Compression = 'max',
        [switch]$SysprepAtDeploy,
        [string]$ReuseConvertedDisk,
        [string]$ProgressFile,
        [string]$LogPath,
        [string]$ImagesDir   # where the image is saved; empty = the content root's Images folder
    )
    if (-not (Test-ImageName $Name)) { throw "Image name '$Name' may only contain letters, digits, dot, dash and underscore." }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -DiskPath $(ConvertTo-PsLiteral $DiskPath) -Name $(ConvertTo-PsLiteral $Name) -ContentRoot $(ConvertTo-PsLiteral $ContentRoot) -Compression $Compression"
    if ($Description) { $cmd += " -Description $(ConvertTo-PsLiteral $Description)" }
    if ($ImagesDir) { $cmd += " -ImagesDir $(ConvertTo-PsLiteral $ImagesDir)" }
    if ($SysprepAtDeploy) { $cmd += ' -SysprepAtDeploy' }
    if ($ReuseConvertedDisk) { $cmd += " -ReuseConvertedDisk $(ConvertTo-PsLiteral $ReuseConvertedDisk)" }
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    ConvertTo-EncodedArguments $cmd
}

#endregion
