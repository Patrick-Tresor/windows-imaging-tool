<#
.SYNOPSIS
    Captures a shut-down reference VM's disk file to a WIM on the admin PC (VMware VMDK, or VHD and VHDX).
.DESCRIPTION
    Runs on the admin PC (elevated, with DISM). The VM must already be shut down and its Windows already
    sysprepped: boot it, run Prepare-Reference.ps1 in it, and let sysprep shut it down. The file can be a VHD or
    VHDX, which is mounted directly, or a VMDK, which is converted to a temporary VHD first with qemu-img. A VMware disk uses the configured snapshot
    or a unique branch. Choose a specific delta when the snapshot chain branches. The script does not change the VM, its disk file, or its snapshots.

    -CheckOnly only reads the disk and reports, in the JSON file -ResultPath, which Windows is on it and whether
    sysprep has run (the capture wizard's Check the disk page). A VMDK is copied to a temporary VHD for that; the
    copy is kept, and the capture reuses it with -ReuseConvertedDisk while the VM's disk files are unchanged.
    -ProgressFile writes each step for the console's progress window (src\BuildSteps.psm1).

    -SysprepAtDeploy captures a VM that was only shut down (shutdown /s /t 0), not sysprepped: each PC it is
    deployed to then runs sysprep at its first start (src\SysprepAtDeploy.psm1). A VM that was hibernated by
    Fast Startup is refused, since its disk is not a clean copy.

    The image goes to the Images folder of the content root (or -ImagesDir). An existing image of the same name is
    replaced only once the capture has succeeded, and the old one is kept as a version in Images\Previous\ (see
    ImageVersions.psm1).
.EXAMPLE
    .\src\Capture-VMImage.ps1 -DiskPath 'D:\VMware\Win11-Ref\Win11-Ref.vmdk' -Name Win11-24H2 -ContentRoot D:\DeployShare
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DiskPath,
    [string]$Name,
    [string]$ContentRoot,
    [string]$Description,
    [ValidateSet('max', 'recovery')][string]$Compression = 'max',   # recovery = Smallest: an .esd about a quarter smaller than max
    [switch]$CheckOnly,          # only read the disk and write what was found to -ResultPath
    [string]$ResultPath,
    [string]$ReuseConvertedDisk, # a temporary VHD the check made; used when the disk has not changed since
    [string]$ProgressFile,       # step-by-step progress for the console's window
    [switch]$SysprepAtDeploy,    # capture a VM that was not sysprepped; each PC runs sysprep at its first start
    [string]$LogPath,
    [string]$ImagesDir           # where the image is saved (a local folder or \\server\share\...); empty = <ContentRoot>\Images
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'VMwareVM.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CaptureCheck.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Format.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SysprepAtDeploy.psm1') -Force

$logPath = if ($LogPath) { $LogPath } elseif ($CheckOnly) { Join-Path $env:TEMP 'Capture-VMImage-check.log' } else { Join-Path $env:TEMP 'Capture-VMImage.log' }
$logParent = Split-Path -Parent $logPath
if ($logParent -and -not (Test-Path -LiteralPath $logParent)) { New-Item -ItemType Directory -Path $logParent -Force | Out-Null }
Set-DeployLogPath -Path $logPath -New

function Get-CaptureMountFolder {
    # The one folder the VM's Windows partition is opened at, instead of a drive letter. Adding this folder to
    # Microsoft Defender's exclusions stops Defender checking each of the files DISM reads while it scans.
    $base = if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }
    [IO.Path]::Combine($base, 'ImagingConsole', 'CaptureMount')
}

function Get-FolderVolumeSpace {
    # Size and free space of the volume at Path, also when it is opened at a folder (DriveInfo only reads the drive
    # letter's volume, here C:). GetDiskFreeSpaceEx follows the mount folder.
    param([Parameter(Mandatory)][string]$Path)
    if (-not ('ImagingTool.VolumeSpace' -as [type])) {
        Add-Type -Namespace ImagingTool -Name VolumeSpace -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool GetDiskFreeSpaceEx(string dir, out ulong freeToCaller, out ulong total, out ulong free);
'@
    }
    $freeToCaller = [uint64]0; $total = [uint64]0; $free = [uint64]0
    if (-not [ImagingTool.VolumeSpace]::GetDiskFreeSpaceEx($Path.TrimEnd('\') + '\', [ref]$freeToCaller, [ref]$total, [ref]$free)) {
        throw "Could not read the size of the volume at $Path."
    }
    [pscustomobject]@{ Total = $total; Free = $free }
}

function Clear-CaptureMountFolder {
    # An earlier run that stopped halfway can leave a partition opened at the folder: take it off (mountvol /D).
    param([Parameter(Mandatory)][string]$Folder)
    if (-not [IO.Directory]::Exists($Folder)) { [void][IO.Directory]::CreateDirectory($Folder); return }
    if (([IO.File]::GetAttributes($Folder) -band [IO.FileAttributes]::ReparsePoint) -or @([IO.Directory]::EnumerateFileSystemEntries($Folder)).Count) {
        Write-DeployLog "Taking an old partition off $Folder (left by an earlier capture)."
        # Continue: under Stop, Windows PowerShell 5.1 turns mountvol's error line into an exception; the check below says what is wrong.
        & { $ErrorActionPreference = 'Continue'; & mountvol.exe ($Folder.TrimEnd('\') + '\') /D 2>&1 | Out-Null }
        if (@([IO.Directory]::EnumerateFileSystemEntries($Folder)).Count) { throw "$Folder is still in use by an earlier capture. Restart the PC and try again." }
    }
}

function Mount-VMDisks {
    # Mounts the virtual disks and opens their partitions, one at a time, at the capture folder until the Windows one
    # is found. Returns the Windows root (the folder, or nothing) and what Dismount-VMDisks must undo.
    # -Writable mounts read-write: only for the tool's own temporary copy of the disk, never the VM's own disk file.
    param([Parameter(Mandatory)][string[]]$Paths, [switch]$Writable)
    $mount = [pscustomobject]@{ Root = $null; Mounted = @(); Assigned = @(); Lock = $null; Disks = @() }
    $folder = Get-CaptureMountFolder
    $access = $folder.TrimEnd('\') + '\'
    try {
        $mount.Lock = Lock-CaptureMount -Folder $folder
        Clear-CaptureMountFolder -Folder $folder
        foreach ($path in $Paths) {
            # Mount-DiskImage is in every Windows 10/11 and mounts a VHD or VHDX (read-only unless -Writable).
            $mode = if ($Writable) { 'ReadWrite' } else { 'ReadOnly' }
            $diskNumber = (Mount-DiskImage -ImagePath $path -Access $mode -NoDriveLetter -PassThru -ErrorAction Stop | Get-Disk).Number
            $mount.Mounted += $path
            $mount.Disks += $diskNumber
            # GPT data partitions are Basic; MBR ones (BIOS VMs) are IFS.
            foreach ($part in @(Get-Partition -DiskNumber $diskNumber | Where-Object { $_.Type -in 'Basic', 'IFS' })) {
                try { Add-PartitionAccessPath -DiskNumber $diskNumber -PartitionNumber $part.PartitionNumber -AccessPath $access -ErrorAction Stop }
                catch { Write-DeployLog "Partition $($part.PartitionNumber) could not be opened: $($_.Exception.Message)" -Level WARN; continue }
                $opened = [pscustomobject]@{ Disk = $diskNumber; Partition = $part.PartitionNumber; Path = $access }
                if (Test-Path -LiteralPath (Join-Path $access 'Windows\System32\config\SYSTEM')) { $mount.Assigned += $opened; $mount.Root = $access; break }
                Remove-PartitionAccessPath -DiskNumber $diskNumber -PartitionNumber $part.PartitionNumber -AccessPath $access -ErrorAction SilentlyContinue
            }
            if ($mount.Root) { break }
        }
    }
    catch {
        Dismount-VMDisks $mount
        throw
    }
    $mount
}

function Add-WinreFromRecoveryPartition {
    # Windows Recovery is turned on in the VM (reagentc /disable did not run before the capture), so Winre.wim is on
    # its Recovery partition, not in Windows. Open the disk's other partitions one at a time at a second folder and
    # copy Winre.wim from the first that has it into the mounted Windows (a writable copy of the disk). Returns where
    # it came from, or $null.
    param([Parameter(Mandatory)]$Mount)
    $folder = [IO.Path]::Combine([IO.Path]::GetDirectoryName((Get-CaptureMountFolder)), 'CaptureRecovery')
    Clear-CaptureMountFolder -Folder $folder
    $access = $folder.TrimEnd('\') + '\'
    $windows = @($Mount.Assigned | ForEach-Object { "$($_.Disk):$($_.Partition)" })
    foreach ($diskNumber in $Mount.Disks) {
        # The Recovery partition first; the others too, since an MBR (BIOS) VM's has no Recovery type.
        $parts = @(Get-Partition -DiskNumber $diskNumber | Where-Object { $_.Type -ne 'Reserved' -and "${diskNumber}:$($_.PartitionNumber)" -notin $windows } |
            Sort-Object { $_.Type -ne 'Recovery' })
        foreach ($part in $parts) {
            try { Add-PartitionAccessPath -DiskNumber $diskNumber -PartitionNumber $part.PartitionNumber -AccessPath $access -ErrorAction Stop }
            catch { continue }
            try {
                if (Copy-WinreIntoWindows -PartitionRoot $access -WindowsRoot $Mount.Root) { return "partition $($part.PartitionNumber) ($($part.Type))" }
            }
            finally { Remove-PartitionAccessPath -DiskNumber $diskNumber -PartitionNumber $part.PartitionNumber -AccessPath $access -ErrorAction SilentlyContinue }
        }
    }
    $null
}

function New-OverlayDisk {
    # A temporary differencing disk on top of the VM's own VHD/VHDX (Get-OverlayDiskPlan), so the capture can write
    # to what it reads while the VM's file stays unchanged. Returns the child's path; the caller deletes it.
    param([Parameter(Mandatory)][string]$ParentPath)
    $plan = Get-OverlayDiskPlan -ParentPath $ParentPath
    $script = "$($plan.Path).txt"
    try {
        [IO.File]::WriteAllText($script, $plan.Script)
        Write-DeployLog "> diskpart: $($plan.Script)"
        # Continue: under Stop, Windows PowerShell 5.1 turns a native tool's error line into an exception.
        $out = & { $ErrorActionPreference = 'Continue'; & diskpart.exe /s $script 2>&1 }
        $code = $LASTEXITCODE
        if ($code -ne 0 -or -not [IO.File]::Exists($plan.Path)) {
            Remove-Item -LiteralPath $plan.Path -Force -ErrorAction SilentlyContinue
            throw "diskpart exited with code $code. $((@($out | Where-Object { "$_".Trim() }) | Select-Object -Last 1))"
        }
        try { Clear-MountBlockingAttributes -Path $plan.Path }
        catch { Remove-Item -LiteralPath $plan.Path -Force -ErrorAction SilentlyContinue; throw }
    } finally { Remove-Item -LiteralPath $script -Force -ErrorAction SilentlyContinue }
    $plan.Path
}

function Dismount-VMDisks {
    # Takes the partition off the capture folder first, since a disk with a partition in use cannot be dismounted.
    param([Parameter(Mandatory)]$Mount)
    try {
        foreach ($a in $Mount.Assigned) { Remove-PartitionAccessPath -DiskNumber $a.Disk -PartitionNumber $a.Partition -AccessPath $a.Path -ErrorAction SilentlyContinue }
        foreach ($m in $Mount.Mounted) { Dismount-DiskImage -ImagePath $m -ErrorAction SilentlyContinue | Out-Null }
    } finally { if ($Mount.Lock) { $Mount.Lock.Dispose() } }
}

function Resolve-CaptureDisk {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Disk file not found: $Path" }
    $original = (Resolve-Path -LiteralPath $Path).ProviderPath
    $current = Resolve-VmdkCurrentDisk -Path $original
    if ($inUse = @(Get-VMDiskFilesInUse -DiskPath $current -Resolved)) {
        throw "VMware still has this VM running ($(Split-Path -Leaf $inUse[0]) is open). Shut this VM down, then try again. Other VMs may keep running."
    }
    if ([IO.Path]::GetExtension($current) -ieq '.vmdk') { $null = Get-VmdkChainFiles -Path $current -Resolved }
    if ($current -ne $original) {
        Write-DeployLog "$(Split-Path -Leaf $original) has snapshots on top of it, so reading $(Split-Path -Leaf $current), the VM's current disk." -Level WARN
    }
    $current
}

function Test-NeedsConversion([string]$Path) { [IO.Path]::GetExtension($Path) -notin '.vhd', '.vhdx' }

function Get-DiskForCapture {
    # The VHD to mount for a disk file. Other formats are converted to $TempPath, which the caller deletes.
    # OnProgress gets the conversion's percent (or $null) every few seconds.
    param([Parameter(Mandatory)][string]$Path, [string]$TempPath, [scriptblock]$OnProgress = { })
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Disk file not found: $Path" }
    if (-not (Test-NeedsConversion $Path)) { return [pscustomobject]@{ Path = $Path; Temp = $null } }
    if (-not $TempPath) { throw 'A temporary VHD path is required to convert the source disk.' }
    $conversion = Get-DiskConversionCommand -SourcePath $Path -DestinationPath $TempPath -QemuImg (Find-QemuImg)
    if (-not $conversion) { return [pscustomobject]@{ Path = $Path; Temp = $null } }
    Write-DeployLog "Converting $(Split-Path $Path -Leaf) to a temporary VHD. This copies the whole disk, so it needs free space."
    Invoke-NativeWithProgress -FilePath $conversion.FilePath -ArgumentList $conversion.ArgumentList -OnProgress $OnProgress
    Clear-MountBlockingAttributes -Path $TempPath
    [pscustomobject]@{ Path = $TempPath; Temp = $TempPath }
}

function Get-OfflineWindowsInfo {
    # Name, version and size of the Windows at $Root (a mounted disk), read from a copy of its SOFTWARE hive so the
    # disk itself stays untouched. The build also comes from ntoskrnl.exe, for when the hive cannot be loaded.
    param([Parameter(Mandatory)][string]$Root)
    $build = 0
    $kernel = Join-Path $Root 'Windows\System32\ntoskrnl.exe'
    if (Test-Path -LiteralPath $kernel) { $build = [Diagnostics.FileVersionInfo]::GetVersionInfo($kernel).FileBuildPart }
    $values = @{}
    $copy = Join-Path $env:TEMP ("capture-hive-{0}" -f [guid]::NewGuid().ToString('N'))
    $key = 'HKLM\ImagingToolCapture'
    try {
        New-Item -ItemType Directory -Path $copy -Force | Out-Null
        # The .LOG1/.LOG2 files carry the last changes when Windows was shut down without flushing the hive.
        Get-ChildItem -LiteralPath (Join-Path $Root 'Windows\System32\config') -Filter 'SOFTWARE*' -File -Force |
            Where-Object { $_.Name -match '^SOFTWARE(\.LOG\d?)?$' } | Copy-Item -Destination $copy
        & reg.exe load $key (Join-Path $copy 'SOFTWARE') 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            try { $values = ConvertFrom-RegQuery -Lines @(& reg.exe query "$key\Microsoft\Windows NT\CurrentVersion" 2>$null) }
            finally {
                # Continue: under Stop, reg.exe's "access is denied" line threw at the first try and the hive stayed loaded.
                for ($i = 0; $i -lt 5; $i++) {
                    & { $ErrorActionPreference = 'Continue'; & reg.exe unload $key 2>&1 | Out-Null }
                    if ($LASTEXITCODE -eq 0) { break }
                    Start-Sleep -Milliseconds 500
                }
            }
        } else { Write-DeployLog 'Could not load the disk''s registry to read the Windows edition; showing the build only.' -Level WARN }
    } catch {
        Write-DeployLog "Could not read the Windows edition: $($_.Exception.Message)" -Level WARN
    } finally {
        Remove-Item -LiteralPath $copy -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($values.CurrentBuild -match '^\d+$') { $build = [int]$values.CurrentBuild }
    $space = Get-FolderVolumeSpace -Path $Root
    [pscustomobject]@{
        Name       = Get-WindowsDisplayName -ProductName $values.ProductName -DisplayVersion $values.DisplayVersion -Build $build
        Build      = $build
        TotalBytes = [double]$space.Total
        UsedBytes  = [double]($space.Total - $space.Free)
    }
}

function Clear-MountBlockingAttributes {
    # Windows mounts a VHD only when the file itself is not sparse, compressed or encrypted (0xC03A001A). qemu-img
    # writes a sparse file, and a TEMP folder can be compressed, so undo both. The VHD keeps its own format.
    param([Parameter(Mandatory)][string]$Path)
    $attributes = (Get-Item -LiteralPath $Path).Attributes
    if ($attributes -band [IO.FileAttributes]::SparseFile) { Invoke-Native -FilePath 'fsutil.exe' -ArgumentList @('sparse', 'setflag', $Path, '0') }
    if ($attributes -band [IO.FileAttributes]::Compressed) { Invoke-Native -FilePath 'compact.exe' -ArgumentList @('/u', '/q', $Path) }
    $attributes = (Get-Item -LiteralPath $Path).Attributes
    foreach ($flag in 'SparseFile', 'Compressed', 'Encrypted') {
        if ($attributes -band [IO.FileAttributes]$flag) {
            throw "Windows cannot mount $Path because the file is marked $flag. Set TEMP to a folder on a plain NTFS drive and run this again."
        }
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this from an elevated PowerShell (mounting disks and DISM need administrator rights).' }

if ($CheckOnly) {
    # Read the disk and report; the wizard reads -ResultPath twice a second. The VM and its disk are not changed.
    if (-not $ResultPath) { throw '-CheckOnly needs -ResultPath.' }
    $check = [ordered]@{
        state = 'running'; step = 'start'; percent = -1; detail = 'Starting the check...'; error = ''
        readPath = ''; convertedPath = ''; windowsName = ''; build = 0; usedBytes = 0; totalBytes = 0
        imageState = ''; generalized = $false; hibernated = $false; lastError = ''; log = $logPath
    }
    Write-CaptureCheckResult -Path $ResultPath -Result $check
    $mount = $null
    try {
        $read = Resolve-CaptureDisk -Path $DiskPath
        $check.readPath = $read
        Write-DeployLog "Checking $read"
        if (Test-NeedsConversion $read) {
            $check.step = 'convert'
            $check.convertedPath = New-ConversionPath -SourcePath $read -ResultPath $ResultPath
            $check.detail = 'Copying the VM''s disk to read it (the capture reuses this copy)'
            Write-CaptureCheckResult -Path $ResultPath -Result $check
        }
        $disk = Get-DiskForCapture -Path $read -TempPath $check.convertedPath -OnProgress {
            param($pct)
            $check.percent = if ($null -ne $pct) { [int]$pct } else { -1 }
            Write-CaptureCheckResult -Path $ResultPath -Result $check
        }
        $check.step = 'read'; $check.percent = -1; $check.detail = 'Reading Windows on the disk'
        Write-CaptureCheckResult -Path $ResultPath -Result $check
        $mount = Mount-VMDisks -Paths @($disk.Path)
        if (-not $mount.Root) { throw 'No Windows found on the disk. If BitLocker is on in the VM, turn it off there (manage-bde -off C:), wait until it is decrypted, and check again.' }
        $info = Get-OfflineWindowsInfo -Root $mount.Root
        $offline = Get-OfflineImageState -Root $mount.Root
        $check.windowsName = $info.Name; $check.build = $info.Build
        $check.usedBytes = $info.UsedBytes; $check.totalBytes = $info.TotalBytes
        $check.imageState = "$($offline.ImageState)"; $check.lastError = "$($offline.LastError)"
        $check.generalized = $offline.ImageState -eq 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE'
        $check.hibernated = Test-HibernatedWindows -Root $mount.Root
        Write-DeployLog "Found $($info.Name), $(Format-ByteSize $info.UsedBytes) used; generalized: $($check.generalized) ($($check.imageState)); hibernated: $($check.hibernated)"
        $check.state = 'done'; $check.detail = ''
    }
    catch {
        Write-DeployLog $_.Exception.Message -Level ERROR
        $check.state = 'failed'
        $check.error = (@("$($_.Exception.Message)" -split "`r?`n" | Where-Object { $_.Trim() })[0])
    }
    finally {
        if ($mount) { Dismount-VMDisks $mount }
        # The copy is kept for the capture when the disk could be read and the wizard was not closed meanwhile. A disk
        # that is not sysprepped can still be captured with sysprep on each PC; the wizard deletes an unused copy.
        $keep = $check.convertedPath -and $check.state -eq 'done' -and -not (Test-Path -LiteralPath "$ResultPath.cancel")
        if ($check.convertedPath) {
            if ($keep) { Save-ConvertedDiskSource -ConvertedPath $check.convertedPath -SourcePath $check.readPath }
            else { Remove-ConvertedDisk $check.convertedPath -Unfinished -ResultPath $ResultPath; $check.convertedPath = '' }
        }
        Remove-Item -LiteralPath "$ResultPath.cancel" -Force -ErrorAction SilentlyContinue
        Write-CaptureCheckResult -Path $ResultPath -Result $check
    }
    if ($check.state -ne 'done') { exit 1 }
    exit 0
}

function Get-ImageTargetInfo {
    # The kind of drive a folder is on: DriveType (Fixed, Removable, Network...) and, for a local disk, its bus
    # (SATA, NVMe, USB...), so a USB disk that Windows calls Fixed is still seen as USB.
    param([Parameter(Mandatory)][string]$Folder)
    $info = [pscustomobject]@{ DriveType = ''; BusType = ''; Text = '' }
    try {
        if ($Folder -match '^\\\\') { $info.DriveType = 'Network' }
        else {
            $root = [IO.Path]::GetPathRoot($Folder)
            $info.DriveType = "$((New-Object IO.DriveInfo($root)).DriveType)"
            if ($info.DriveType -eq 'Fixed' -or $info.DriveType -eq 'Removable') {
                $disk = Get-Partition -DriveLetter $root[0] -ErrorAction Stop | Get-Disk -ErrorAction Stop
                $info.BusType = "$($disk.BusType)"
            }
        }
    } catch { }
    $info.Text = (@($info.DriveType, $info.BusType) | Where-Object { $_ }) -join ', '
    $info
}

if (-not $Name) { throw '-Name is required.' }
if (-not $ContentRoot) { throw '-ContentRoot is required.' }
if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Image name '$Name' may only contain letters, digits, dot, dash and underscore." }

$imagesDir = if ("$ImagesDir".Trim()) { "$ImagesDir".Trim().TrimEnd('\') } else { Join-Path $ContentRoot 'Images' }
$logDir = Join-Path $ContentRoot 'Logs'
$status = 'FAILED'
$staging = $null
$swap = @{ Swapping = $false }
$reuseSource = $null
$tempDisk = $null     # a converted VHD made by this run; deleted in finally
$captureConfig = $null # the capture's exclusion list; deleted in finally
$mount = $null        # the mounted virtual disks; dismounted in finally
$overlay = $null      # a temporary differencing disk on top of a VHD/VHDX; deleted in finally

$captureSteps = @(
    , @('convert', 'Copying the VM''s disk')
    , @('read', 'Reading Windows on the disk')
    , @('capture', 'Capturing the image')
)
if ($Compression -eq 'recovery') { $captureSteps += , @('compress', 'Compressing to the smallest size (.esd)') }
$captureSteps += , @('verify', 'Checking the image')
$captureSteps += , @('save', 'Saving to the Images folder')
Start-BuildProgress -Path $ProgressFile -Title "Capturing $Name" -LogPath $logPath -Steps $captureSteps

$imageLock = $null
try {
    # One console at a time changes an image: the name is locked for the whole capture, so nobody updates, rolls
    # back or captures over it meanwhile (ImageVersions.psm1, Lock-Image).
    $imageLock = Lock-Image -ImagePath ([IO.Path]::Combine($imagesDir, "$Name.wim")) -Operation 'Capture' -OnNote { param($m) Write-DeployLog $m -Level WARN }
    # An image of the same name is kept as a version once the capture has succeeded (Publish-CapturedImage).
    $existing = @(Get-ExistingImageFiles -ImagesDir $imagesDir -Name $Name)

    $DiskPath = Resolve-CaptureDisk -Path $DiskPath
    # The wizard already showed this branch in its confirmation. Never silently
    # capture a different branch if the VM configuration changed in the meantime.
    if ($ReuseConvertedDisk -and [IO.File]::Exists("$ReuseConvertedDisk.source") -and
        [IO.File]::ReadAllLines("$ReuseConvertedDisk.source")[0] -ine $DiskPath) {
        throw 'The active snapshot changed after the disk check. Check the disk again before capture.'
    }
    if ($ReuseConvertedDisk) {
        if (-not (Test-NeedsConversion $DiskPath) -or [IO.Path]::GetFullPath($ReuseConvertedDisk) -in (Get-DiskSourceFiles $DiskPath)) {
            throw 'The source disk and its snapshot chain cannot be temporary conversion files.'
        }
        $reuseSource = $DiskPath
    }
    if ($ReuseConvertedDisk -and (Test-ConvertedDiskReusable -ConvertedPath $ReuseConvertedDisk -SourcePath $DiskPath)) {
        Write-DeployLog "Reusing $ReuseConvertedDisk, the copy the disk check made (the disk has not changed since)."
        $disk = [pscustomobject]@{ Path = $ReuseConvertedDisk; Temp = $null }
        Complete-BuildStep 'convert' -State reused -Detail 'Copied during the disk check'
    } else {
        if ($ReuseConvertedDisk) {
            Write-DeployLog 'The source or temporary conversion changed after the check, so it is copied again.' -Level WARN
        }
        if (Test-NeedsConversion $DiskPath) {
            Start-BuildStep 'convert' -Detail (Split-Path -Leaf $DiskPath)
            $tempPath = New-ConversionPath -SourcePath $DiskPath
            $tempDisk = $tempPath   # deleted in finally, even when the conversion fails halfway
            $disk = Get-DiskForCapture -Path $DiskPath -TempPath $tempPath -OnProgress {
                param($pct) Set-BuildStepProgress 'convert' -Percent $(if ($null -ne $pct) { $pct } else { -1 })
            }
            Complete-BuildStep 'convert'
        } else {
            $disk = Get-DiskForCapture -Path $DiskPath
            Complete-BuildStep 'convert' -State skipped -Detail 'VHD and VHDX disks are read in place'
        }
    }
    $tempDisk = $disk.Temp
    $paths = @($disk.Path)

    # The capture reads the disk with the VM off.
    Start-BuildStep 'read'
    # The capture reads a disk it may write to, so Windows Recovery can be put back into Windows (below). A VMDK is
    # read from the tool's own temporary VHD, deleted after the capture. The VM's own VHD or VHDX is never written
    # to: a temporary differencing disk on top of it takes the writes, and is deleted after the capture.
    $ownCopy = $disk.Path -ne $DiskPath
    if (-not $ownCopy) {
        try {
            $overlay = New-OverlayDisk -ParentPath $disk.Path
            $paths = @($overlay)
            $ownCopy = $true
            Write-DeployLog "Reading the disk through $overlay, a temporary layer on top of it (the VM's disk is not changed)."
        }
        catch { Write-DeployLog "Could not put a temporary layer on the disk, so it is only read: $($_.Exception.Message)" -Level WARN }
    }
    try { $mount = Mount-VMDisks -Paths $paths -Writable:$ownCopy }
    catch {
        if (-not $overlay) { throw }
        Write-DeployLog "Could not open the disk through the temporary layer, so it is only read: $($_.Exception.Message)" -Level WARN
        Remove-Item -LiteralPath $overlay -Force -ErrorAction SilentlyContinue
        $overlay = $null; $ownCopy = $false; $paths = @($disk.Path)
        $mount = Mount-VMDisks -Paths $paths
    }
    if (-not $mount.Root) { throw 'No Windows install found on the disk. If BitLocker is on in the VM, turn it off there (manage-bde -off C:), wait until it is decrypted, and capture again.' }
    $windowsRoot = $mount.Root
    $state = Get-OfflineImageState -Root $windowsRoot
    if ($state.ImageState -ne 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE') {
        if (-not $SysprepAtDeploy) {
            $why = if ($state.LastError) { " Last sysprep error on this disk: $($state.LastError)" } else { '' }
            throw "Windows on this disk was not generalized (ImageState $($state.ImageState)). Boot the VM, run Prepare-Reference.ps1 in it as administrator, let sysprep shut the VM down, and run this again (or capture with -SysprepAtDeploy).$why"
        }
        if (Test-HibernatedWindows -Root $windowsRoot) {
            throw 'Windows on this disk was hibernated by Fast Startup, not shut down. Start the VM, run shutdown /s /t 0 in it, and capture again.'
        }
        Write-DeployLog "Windows on this disk was not sysprepped ($($state.ImageState)): each PC deployed from this image runs sysprep at its first start." -Level WARN
    }
    if (-not [IO.File]::Exists([IO.Path]::Combine($windowsRoot, 'Windows\System32\Recovery\Winre.wim'))) {
        # Windows Recovery is still turned on in the VM: its Winre.wim is on the Recovery partition, which the capture
        # leaves out. Put it where 'reagentc /disable' would, so the image carries it and each deploy sets it up.
        $from = $null
        if ($ownCopy) {
            try { $from = Add-WinreFromRecoveryPartition -Mount $mount }
            catch { Write-DeployLog "Could not copy Windows Recovery from the disk's Recovery partition: $($_.Exception.Message)" -Level WARN }
        }
        if ($from) { Write-DeployLog "Windows Recovery (Winre.wim) copied into the image from the disk's $from." }
        elseif ($ownCopy) { Write-DeployLog 'No Windows Recovery (Winre.wim) in Windows or on the Recovery partition: the deployed PCs will have none. Copy Winre.wim from a Windows ISO into the VM''s C:\Windows\System32\Recovery and capture again.' -Level WARN }
        else { Write-DeployLog 'No Windows Recovery (Winre.wim) in Windows, and the disk could only be read, so it is not taken from the Recovery partition. Run reagentc /disable in the VM before sysprep, then capture again.' -Level WARN }
    }
    $windowsInfo = try { Get-OfflineWindowsInfo -Root $windowsRoot } catch { $null }
    Complete-BuildStep 'read' -Detail $(if ($windowsInfo) { $windowsInfo.Name } else { '' })

    New-Item -ItemType Directory -Path $imagesDir -Force | Out-Null
    # The capture goes to a staging folder first, so a failed capture leaves the current image alone. On a USB
    # drive or a network share that folder is on the PC's own disk instead (when it has room): DISM writes the
    # image in many small pieces, which those drives take very slowly, and one copy at the end is much quicker.
    $target = Get-ImageTargetInfo -Folder $imagesDir
    $stagingName = ".capture-$Name-$([IO.Path]::GetRandomFileName().Replace('.', ''))"
    $staging = Join-Path $imagesDir $stagingName
    if (Test-SlowImageTarget -DriveType $target.DriveType -BusType $target.BusType) {
        $local = Join-Path $env:TEMP $stagingName
        $free = try { [double](New-Object IO.DriveInfo([IO.Path]::GetPathRoot($local))).AvailableFreeSpace } catch { 0 }
        # A max-compressed image is usually under 60% of the space Windows uses on the disk.
        $need = if ($windowsInfo) { $windowsInfo.UsedBytes * 0.6 } else { 0 }
        if ($need -gt 0 -and $free -gt $need) {
            Write-DeployLog "The Images folder is on a slow drive ($($target.Text)), so the image is written to $local first and copied over when done."
            $staging = $local
        } else {
            Write-DeployLog "The Images folder is on a slow drive ($($target.Text)) and $env:TEMP has too little free space to capture there first, so the capture will be slow." -Level WARN
        }
    }
    New-Item -ItemType Directory -Path $staging | Out-Null
    $wim = Join-Path $staging "$Name.wim"

    Write-DeployLog "Capturing the disk ($windowsRoot) to $imagesDir$(if ($target.Text) { " ($($target.Text))" })."
    # No /Verify: its extra error and duplicate checks slow down a capture that is already long. /CheckIntegrity
    # still stores checksums, so a damaged .wim is refused when it is applied.
    # Leave out junk Windows makes again by itself (update downloads, recycle bin, old Windows, crash dumps), so the
    # image is smaller. The list is in ImageVersions.psm1 (Get-CaptureExclusionList).
    $captureConfig = New-CaptureConfigFile -Path ([IO.Path]::Combine([IO.Path]::GetTempPath(), "$stagingName-exclusions.ini"))
    Write-DeployLog "Leaving out of the image: $((Get-CaptureExclusionList) -join ', ')"
    $captureArgs = Get-CaptureImageArgs -WimPath $wim -CaptureDir $windowsRoot -Name $Name -Compression $Compression -Description $Description -ConfigFile $captureConfig
    # DISM first scans every file on the disk with no percent (half an hour on a big disk), so say so under the bar.
    $scanText = 'Scanning the files on the disk (no percent from DISM yet)'
    Start-BuildStep 'capture' -Detail $scanText
    $captureClock = [Diagnostics.Stopwatch]::StartNew()
    Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $captureArgs -OnProgress {
        param($pct)
        $scanning = $null -eq $pct -or $pct -le 0
        Set-BuildStepProgress 'capture' -Percent $(if ($null -ne $pct) { $pct } else { -1 }) -Detail $(if ($scanning) { $scanText } else { 'Writing the image' })
    }
    $wimSize = (Get-Item -LiteralPath $wim).Length
    $read = if ($windowsInfo) { " from $(Format-ByteSize $windowsInfo.UsedBytes) on the disk, $([int]($windowsInfo.UsedBytes / 1MB / [Math]::Max(1, $captureClock.Elapsed.TotalSeconds))) MB/s" } else { '' }
    # The compression is in the line so captures with Fast and Maximum can be compared from the logs.
    Write-DeployLog ("Captured {0} in {1:hh\:mm\:ss}{2}, {3} compression." -f (Format-ByteSize $wimSize), $captureClock.Elapsed, $read, $Compression)
    Complete-BuildStep 'capture' -Detail ("{0} in {1:hh\:mm}, {2} compression" -f (Format-ByteSize $wimSize), $captureClock.Elapsed, $Compression)

    if ($Compression -eq 'recovery') {
        Start-BuildStep 'compress'
        $compressClock = [Diagnostics.Stopwatch]::StartNew()
        $esd = Convert-ImageToEsd -WimPath $wim -OnProgress { param($pct) Set-BuildStepProgress 'compress' -Percent $(if ($null -ne $pct) { $pct } else { -1 }) }
        $esdSize = (Get-Item -LiteralPath $esd).Length
        Write-DeployLog ("Compressed to {0} (.esd, {1}% of the .wim) in {2:hh\:mm\:ss}." -f (Format-ByteSize $esdSize), [int](100 * $esdSize / [Math]::Max(1, $wimSize)), $compressClock.Elapsed)
        Complete-BuildStep 'compress' -Detail ("{0}, {1}% of Maximum" -f (Format-ByteSize $esdSize), [int](100 * $esdSize / [Math]::Max(1, $wimSize)))
    }
    # The full check, here and not at deploy: every chunk against the checksums DISM just stored, every edition opens.
    # A damaged capture is never published, so the deploy can just apply the image (Patrick, 2026-12-17).
    $captured = if ($Compression -eq 'recovery') { $esd } else { $wim }
    Start-BuildStep 'verify'
    $verifyClock = [Diagnostics.Stopwatch]::StartNew()
    $integrity = Test-ImageIntegrity -ImagePath $captured -OnProgress { param($pct) Set-BuildStepProgress 'verify' -Percent $pct }
    Write-DeployLog ("Image check passed in {0:hh\:mm\:ss}: {1}" -f $verifyClock.Elapsed, $integrity.Checked)
    Complete-BuildStep 'verify' -Detail $(if ($integrity.NoChecksums) { 'Readable only (no checksums)' } else { 'No damage found' })
    Start-BuildStep 'save' -Detail $(if ($staging -notlike "$imagesDir*") { 'Copying the image from the PC''s disk' } else { '' })

    Assert-ImageLock $imageLock
    $newLeaf = Publish-CapturedImage -Staging $staging -ImagesDir $imagesDir -Name $Name -Compression $Compression -Existing $existing -ContentRoot $ContentRoot -State $swap

    Write-DeployLog "Captured the disk to $imagesDir\$newLeaf"
    # The published copy matches the checked one (Publish-CapturedImage compares SHA-256 after a copy).
    try { Save-ImageCheckRecord -ImagePath ([IO.Path]::Combine($imagesDir, $newLeaf)) -Ok $true -Detail $integrity.Checked }
    catch { Write-DeployLog "Could not record the image check: $($_.Exception.Message)" -Level WARN }
    Complete-BuildStep 'save' -Detail "Images\$newLeaf"
    $status = 'OK'
    Stop-BuildProgress
}
catch {
    Write-DeployLog $_.Exception.Message -Level ERROR
    Stop-BuildProgress -Message $_.Exception.Message
    if ($swap.Swapping) { Write-DeployLog "Image publication failed. Check $imagesDir and $imagesDir\Previous for the current and archived images. Any remaining staged files are in $staging." -Level WARN }
}
finally {
    Unlock-Image $imageLock
    # Release the disk before the temporary copy's deletion, which needs it free.
    if ($mount) { Dismount-VMDisks $mount }
    if ($overlay) { Remove-Item -LiteralPath $overlay -Force -ErrorAction SilentlyContinue }
    if ($tempDisk) { Remove-ConvertedDisk $tempDisk -Unfinished -SourcePath $DiskPath }
    if ($captureConfig) { Remove-Item -LiteralPath $captureConfig -Force -ErrorAction SilentlyContinue }
    if ($reuseSource) { Remove-ConvertedDisk $ReuseConvertedDisk -SourcePath $reuseSource }
    # Once the swap has started the staging folder may hold the only copy of the new capture, so keep it then.
    if ($staging -and -not $swap.Swapping) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    Save-ImageJobLog -LogPath $logPath -Folder $logDir -Kind 'CAPTURE-VM' -Name $Name -Status $status
}

if ($status -eq 'FAILED') { exit 1 }
