# Part of ConsoleData.psm1 (split 2026-12-06, Patrick's list): image versions and image updates.
# Dot-sourced by ConsoleData.psm1 into its own scope, so its functions are exported with the rest and use its imports.

#region Image versions

function Get-ImageVersionRows {
    # The current image and its archived versions, for the console's Versions dialog and the answer file editor.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    $pinnedBy = { param($v) if ($usage.ContainsKey($v)) { $usage[$v] -join ', ' } else { '' } }
    $parts = @(Get-ImageFileItem -ImagePath $path)
    if ($parts) {
        [pscustomobject]@{
            Version   = ''
            Label     = 'Current'
            Date      = $parts[0].LastWriteTime
            Reason    = 'In use by answer files without a version'
            Note      = ''
            SizeGB    = [Math]::Round((($parts | Measure-Object Length -Sum).Sum) / 1GB, 2)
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
        throw ("Answer files still use {0}: {1}. Change them first." -f ($pinned -join ', '), (($pinned | ForEach-Object { $usage[$_] }) -join ', '))
    }
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    foreach ($v in $Version | Where-Object { $_ }) { Remove-ImageVersion -ImagePath $path -Version $v }
}

function Get-ImageVersionsToDelete {
    # Versions older than the newest -Keep that no answer file uses, for "Delete older versions".
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName, [Parameter(Mandatory)][int]$Keep)
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    Get-ImageVersionsToPrune -ImagePath (Join-ContentPath $ContentRoot "Images\$ImageName") -Keep $Keep -Pinned @($usage.Keys)
}

function Get-ImageEditions {
    # "index: name" for each edition in an image file, e.g. for the editor's list when a version is pinned.
    param([Parameter(Mandatory)][string]$ImagePath)
    @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop | ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" })
}

function Get-ImageCompareArguments {
    # Command line for Compare-ImageVersions.ps1 (an earlier version against the current image), run hidden.
    # -ReportPath: where the changes are saved; the console then shows them itself (-NoOpen, no Notepad).
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName, [string]$Version,
        [string]$ReportPath)
    if (-not (Test-ImageVersionName $Version)) { throw 'Select one earlier version to compare with the current image.' }
    $q = { param($v) '"' + ($v -replace '"', "'") + '"' }
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $ScriptPath), '-ImagePath', (& $q (Join-ContentPath $ContentRoot "Images\$ImageName")), '-Version', $Version)
    if ($ReportPath) { $a += @('-NoOpen', '-ReportPath', (& $q $ReportPath)) }
    $a
}

function Get-ImageVersionArguments {
    # Command line for Invoke-ImageVersion.ps1 (roll back), run by the console hidden, with a card in
    # the Progress window (Start-ConsoleJob adds -ProgressFile and -LogPath), because copying an image takes minutes.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$ImageName,
        [string]$Version
    )
    if (-not (Test-ImageVersionName $Version)) { throw 'Select an earlier version to roll back to.' }
    $q = { param($v) '"' + ($v -replace '"', "'") + '"' }
    $cmd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $ScriptPath),
        '-ImagePath', (& $q (Join-ContentPath $ContentRoot "Images\$ImageName")), '-Version', $Version, '-NoPrompt')
    $cmd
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
    # stack update first ("ssu" in its name), then Windows updates, then .NET (catalog names contain "ndp"), then
    # anything else; oldest KB first in each. Windows 10 21H2 and later ship the SSU inside the cumulative update.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Path)
    $files = foreach ($p in $Path) {
        if (Test-Path -LiteralPath $p -PathType Container) { Get-ChildItem -LiteralPath $p -File | Where-Object Extension -in '.msu', '.cab' }
        elseif (Test-Path -LiteralPath $p) { Get-Item -LiteralPath $p }
    }
    $files | Sort-Object FullName -Unique | ForEach-Object {
        $kb = Get-UpdateKB $_.Name
        $kind = if ($_.Name -match '(?i)(^|[-_.])ssu([-_.]|$)') { 'SSU' } elseif ($_.Name -match '(?i)ndp\d|dotnet|\.net') { '.NET' } elseif ($_.Name -match '(?i)^windows\d') { 'Windows' } else { 'Other' }
        [pscustomobject]@{
            Name     = $_.Name
            KB       = $kb
            Kind     = $kind
            SizeMB   = [Math]::Round($_.Length / 1MB)
            FullName = $_.FullName
            Order    = @{ 'SSU' = 0; 'Windows' = 1; '.NET' = 2; 'Other' = 3 }[$kind]
            KBNumber = if ($kb) { [int]$kb.Substring(2) } else { [int]::MaxValue }
        }
    } | Sort-Object Order, KBNumber, Name | Select-Object Name, KB, Kind, SizeMB, FullName
}

function Get-ImageServicingHistoryPath {
    # Images\<name>.updates.json, next to the image (split images use the first part's name).
    param([Parameter(Mandatory)][string]$ImagePath)
    Join-Path (Split-Path $ImagePath -Parent) ([IO.Path]::GetFileNameWithoutExtension($ImagePath) + '.updates.json')
}

function Get-ImageServicingHistory {
    param([Parameter(Mandatory)][string]$ImagePath)
    $path = Get-ImageServicingHistoryPath -ImagePath $ImagePath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    @((Get-Content -Raw -LiteralPath $path | ConvertFrom-Json).history)
}

function Add-ImageServicingRecord {
    # Called by Update-OfflineImage.ps1 after a successful update, so the Images tab shows what each image contains.
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string[]]$Builds = @(),
        [switch]$Cleanup,
        [switch]$ResetBase,
        [datetime]$Date = (Get-Date)
    )
    $history = @(Get-ImageServicingHistory -ImagePath $ImagePath)
    $history += [pscustomobject]@{
        date      = $Date.ToString('yyyy-MM-dd HH:mm')
        builds    = @($Builds)
        cleanup   = [bool]$Cleanup
        resetBase = [bool]$ResetBase
        packages  = @($Results | ForEach-Object { [pscustomobject]@{ index = $_.index; package = $_.package; result = $_.result } })
    }
    Save-JsonFile -Path (Get-ImageServicingHistoryPath -ImagePath $ImagePath) -InputObject ([pscustomobject]@{ history = $history }) -Depth 5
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

function Get-ImageUpdateArguments {
    # Command line for Update-OfflineImage.ps1, run by the console hidden, with a card in the Progress window.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Packages,
        [switch]$LatestUpdate,
        [int[]]$Index,
        [switch]$Cleanup,
        [switch]$ResetBase,
        [string]$ProgressFile,
        [string]$LogPath
    )
    if (-not $Packages -and -not $LatestUpdate) { throw 'Tick "Download the latest cumulative update" or add an update package (.msu or .cab).' }
    if ($ResetBase -and -not $Cleanup) { throw 'Reset base needs component cleanup turned on.' }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -ImagePath $(ConvertTo-PsLiteral $ImagePath)"
    if ($Packages) { $cmd += ' -PackagePath ' + (($Packages | ForEach-Object { ConvertTo-PsLiteral $_ }) -join ',') }
    if ($LatestUpdate) { $cmd += ' -LatestUpdate' }
    if ($Index) { $cmd += " -Index $($Index -join ',')" }
    if ($Cleanup) { $cmd += ' -Cleanup' }
    if ($ResetBase) { $cmd += ' -ResetBase' }
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    $cmd += ' -NoPrompt'   # the console already asked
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
    $cmd += ' -NoPrompt'   # the console already asked
    ConvertTo-EncodedArguments $cmd
}

#endregion
