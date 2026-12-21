# The checks the capture wizard runs on a VM's disk file before capturing it (Check the disk page), and the
# helpers Capture-VMImage.ps1 -CheckOnly uses to report what it found: which Windows is on the disk, how big it is,
# and whether sysprep has run. The check copies a VMDK disk to a temporary VHD to read it; that copy
# is kept and reused by the capture, as long as the VM's disk files have not changed since.
# PowerShell 5.1 compatible.

Import-Module (Join-Path $PSScriptRoot 'VMwareVM.psm1')
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'Format.psm1')

function Get-DiskSourceFiles {
    # The files that make up a disk: for a VMDK its snapshot chain and their -s001 extents (they change when the VM
    # runs; another VM running from the same folder does not count), for other formats the file itself.
    param([Parameter(Mandatory)][string]$Path)
    $ext = [IO.Path]::GetExtension($Path)
    if ($ext -ieq '.vmdk') {
        return @(Get-VmdkChainFiles -Path ([IO.Path]::GetFullPath($Path)) -Resolved | Sort-Object)
    }
    @([IO.Path]::GetFullPath($Path))
}

function Get-DiskSourceSignature {
    # Name, size and last write time of each file of the disk: when any of them changes, the VM has run since.
    param([Parameter(Mandatory)][string]$Path)
    $lines = foreach ($f in Get-DiskSourceFiles -Path $Path) {
        $info = New-Object IO.FileInfo($f)
        '{0}|{1}|{2}' -f $info.FullName.ToLowerInvariant(), $info.Length, $info.LastWriteTimeUtc.Ticks
    }
    "$([IO.Path]::GetFullPath($Path))`n$(@($lines) -join "`n")"
}

function Lock-CaptureMount {
    # All check and capture processes share this mount point, even for different image names.
    param([Parameter(Mandatory)][string]$Folder)
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Folder))
    try { [IO.File]::Open("$Folder.lock", 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "Cannot reserve the VM mount folder. Wait for other disk checks and captures to finish. $($_.Exception.Message)" }
}

function Get-ConversionStamp([string]$Path) {
    $file = [IO.FileInfo]::new($Path)
    if (-not $file.Exists -or $file.Length -le 0 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    'copy|{0}|{1}|{2}' -f $file.FullName.ToLowerInvariant(), $file.Length, $file.LastWriteTimeUtc.Ticks
}

function New-ConversionPath {
    # Mark the unique destination before starting qemu. The wizard can then
    # validate ownership even if cancellation stops the worker mid-conversion.
    param([Parameter(Mandatory)][string]$SourcePath, [string]$ResultPath)
    $prefix = if ($ResultPath) { 'capture-check' } else { 'capture' }
    $path = Join-Path $env:TEMP ("{0}-{1}.vhd" -f $prefix, [guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $path) { throw 'Temporary conversion path already exists.' }
    $owner = [IO.Path]::GetFullPath($SourcePath) + [char]10 + "pending|$path|$ResultPath"
    [IO.File]::WriteAllText("$path.source", $owner, (New-Object Text.UTF8Encoding($false)))
    $path
}

function Get-ConversionDigest {
    param([string]$SourcePath, [string]$ConvertedPath)
    $files = @(Get-DiskSourceFiles -Path $SourcePath) + @($ConvertedPath)
    $hashes = foreach ($file in $files) {
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash
        if (-not $hash) { throw "Cannot verify $file." }
        $hash
    }
    'sha256|' + ($hashes -join '|')
}

function Save-ConvertedDiskSource {
    param([Parameter(Mandatory)][string]$ConvertedPath, [Parameter(Mandatory)][string]$SourcePath)
    $stamp = Get-ConversionStamp $ConvertedPath
    if (-not $stamp) { throw 'The converted disk is missing, empty or invalid.' }
    $note = (Get-DiskSourceSignature -Path $SourcePath) + [char]10 + (Get-ConversionDigest $SourcePath $ConvertedPath) + [char]10 + $stamp
    [IO.File]::WriteAllText("$ConvertedPath.source", $note, (New-Object Text.UTF8Encoding($false)))
}

function Test-ConversionPath([string]$Path) {
    if (-not $Path -or -not $env:TEMP) { return $false }
    $file = [IO.FileInfo]::new($Path)
    $file.DirectoryName -eq [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\','/') -and
        $file.Name -match '^capture-(check-)?[0-9a-f]{32}\.vhd$'
}

function Test-ConvertedDiskReusable {
    param([Parameter(Mandatory)][string]$ConvertedPath, [Parameter(Mandatory)][string]$SourcePath, [switch]$MetadataOnly)
    try {
        if (-not (Test-ConversionPath $ConvertedPath) -or -not [IO.File]::Exists("$ConvertedPath.source")) { return $false }
        $stamp = Get-ConversionStamp $ConvertedPath
        if (-not $stamp -or [IO.Path]::GetFullPath($ConvertedPath) -in (Get-DiskSourceFiles $SourcePath)) { return $false }
        $note = [IO.File]::ReadAllLines("$ConvertedPath.source")
        if ($note.Count -lt 4 -or $note[-1] -cne $stamp -or $note[-2] -notlike 'sha256|*') { return $false }
        if (($note[0..($note.Count - 3)] -join [char]10) -cne (Get-DiskSourceSignature $SourcePath)) { return $false }
        # The UI only invalidates stale previews. The capture worker verifies all bytes before reuse.
        $MetadataOnly -or $note[-2] -ceq (Get-ConversionDigest $SourcePath $ConvertedPath)
    } catch { $false }
}

function Remove-ConvertedDisk {
    # A generated-looking name alone never authorizes cleanup.
    param([string]$ConvertedPath, [string]$SourcePath, [switch]$Unfinished, [string]$ResultPath)
    try {
        if (-not (Test-ConversionPath $ConvertedPath)) { return }
        $note = [IO.File]::ReadAllLines("$ConvertedPath.source")
        if ($note.Count -lt 2 -or -not $note[0]) { return }
        if ($SourcePath -and $note[0] -ne [IO.Path]::GetFullPath($SourcePath)) { return }
        if ([IO.Path]::GetFullPath($ConvertedPath) -in (Get-DiskSourceFiles $note[0])) { return }
        if ($Unfinished) {
            if ($note[1] -cne "pending|$ConvertedPath|$ResultPath") { return }
        } else {
            $stamp = Get-ConversionStamp $ConvertedPath
            if (-not $stamp -or $note.Count -lt 3 -or $note[-1] -cne $stamp) { return }
        }
        [IO.File]::Delete($ConvertedPath)
        [IO.File]::Delete("$ConvertedPath.source")
    } catch { return }
}

function New-CheckRow([string]$Id, [string]$Name, $Ok, [string]$Detail) {
    [pscustomobject]@{ Id = $Id; Name = $Name; Ok = $Ok; Detail = $Detail }
}

function Get-CaptureDiskChecklist {
    <#
    .SYNOPSIS
        The quick checks on a VM's disk file, before anything is read from it: one row per check with Ok $true or
        $false and a short detail. ReadPath is the disk file that will be read (the configured or uniquely identified snapshot).
        Passed is true when every row is Ok.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$DiskPath,
        [string]$TempDir = [IO.Path]::GetTempPath(),
        [string]$QemuImg
    )
    $rows = New-Object Collections.ArrayList
    $result = { param($read) [pscustomobject]@{ ReadPath = $read; Rows = @($rows); Passed = -not @($rows | Where-Object { $_.Ok -ne $true }).Count } }

    if (-not $DiskPath -or -not [IO.File]::Exists($DiskPath)) {
        [void]$rows.Add((New-CheckRow 'file' 'Disk file' $false 'Not found. Go back to the first page and choose the VM''s disk file again.'))
        return (& $result $null)
    }
    $full = [IO.Path]::GetFullPath($DiskPath)
    $ext = [IO.Path]::GetExtension($full).ToLowerInvariant()
    [void]$rows.Add((New-CheckRow 'file' 'Disk file' $true ([IO.Path]::GetFileName($full))))

    $network = $full.StartsWith('\\')
    $driveText = ''
    if (-not $network) {
        try {
            $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($full))
            $network = $drive.DriveType -eq [IO.DriveType]::Network
            $driveText = "Drive $($drive.Name.TrimEnd('\'))"
        } catch { }
    }
    [void]$rows.Add($(if ($network) {
        New-CheckRow 'local' 'On a drive in this PC' $false 'The disk is on a network drive. Copy the VM''s folder to a drive in this PC first: reading it over the network is slow and can break.'
    } else {
        New-CheckRow 'local' 'On a drive in this PC' $true $(if ($driveText) { $driveText } else { 'Local drive' })
    }))

    try {
        $read = Resolve-VmdkCurrentDisk -Path $full
        $inUse = @(Get-VMDiskFilesInUse -DiskPath $read -Resolved)
        [void]$rows.Add($(if ($inUse) {
            New-CheckRow 'off' 'VM shut down' $false "This VM is still running ($([IO.Path]::GetFileName($inUse[0])) is open). Let sysprep shut it down, or shut it down in VMware. Other VMs may keep running."
        } else {
            New-CheckRow 'off' 'VM shut down' $true 'This VM''s disk is not open in VMware.'
        }))
        if ($ext -eq '.vmdk') {
            $sourceFiles = @(Get-DiskSourceFiles -Path $read)
            [void]$rows.Add($(if ($read -ne $full) {
                New-CheckRow 'snapshots' 'Snapshots' $true "Selected snapshot: $([IO.Path]::GetFileName($read))."
            } else {
                New-CheckRow 'snapshots' 'Snapshots' $true 'Reading the selected disk directly.'
            }))
        }
    } catch {
        [void]$rows.Add((New-CheckRow 'snapshots' 'Snapshots' $false "Could not read the snapshot chain: $($_.Exception.Message)"))
        return (& $result $null)
    }

    if ($ext -in '.vhd', '.vhdx') {
        [void]$rows.Add((New-CheckRow 'reader' 'Disk reader' $true 'VHD and VHDX disks are read in place, without a copy.'))
        return (& $result $read)
    }
    if ($ext -ne '.vmdk') {
        [void]$rows.Add((New-CheckRow 'reader' 'Disk reader' $false 'Only VMware disks (.vmdk), VHD and VHDX are captured.'))
        return (& $result $read)
    }
    [void]$rows.Add($(if ($QemuImg) {
        New-CheckRow 'reader' 'Disk reader' $true "qemu-img ($QemuImg) copies the disk to a temporary VHD that Windows can read."
    } else {
        New-CheckRow 'reader' 'Disk reader' $false 'qemu-img.exe is missing: install QEMU for Windows and add its folder to PATH.'
    }))

    # The temporary VHD holds what the disk files hold, so their total size is a safe guess.
    $need = [double]0
    foreach ($f in $sourceFiles) { $need += (New-Object IO.FileInfo($f)).Length }
    try {
        $tempDrive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($TempDir)))
        $free = [double]$tempDrive.AvailableFreeSpace
        $where = $tempDrive.Name.TrimEnd('\')
        [void]$rows.Add($(if ($free -ge $need + 2GB) {
            New-CheckRow 'space' 'Space for the temporary copy' $true "Needs about $(Format-ByteSize $need); $(Format-ByteSize $free) free on $where."
        } else {
            New-CheckRow 'space' 'Space for the temporary copy' $false "Needs about $(Format-ByteSize ($need + 2GB)) but only $(Format-ByteSize $free) is free on $where. Free some space, or set TEMP to a bigger drive."
        }))
    } catch {
        [void]$rows.Add((New-CheckRow 'space' 'Space for the temporary copy' $true "Needs about $(Format-ByteSize $need); could not read the free space."))
    }
    & $result $read
}

function ConvertFrom-RegQuery {
    # The values of a reg.exe query listing ("    ProductName    REG_SZ    Windows 10 Pro"), by name.
    param([AllowEmptyString()][string[]]$Lines)
    $values = @{}
    foreach ($line in $Lines) {
        if ($line -match '^\s+(\S+)\s+REG_\w+\s+(.*?)\s*$') { $values[$Matches[1]] = $Matches[2] }
    }
    $values
}

function Get-WindowsDisplayName {
    # 'Windows 11 Pro 24H2 (build 26100)'. Windows 11 still says "Windows 10" in ProductName, so the build decides.
    param([string]$ProductName, [string]$DisplayVersion, [int]$Build)
    $name = if ($ProductName) { $ProductName.Trim() } else { 'Windows' }
    if ($Build -ge 22000) { $name = $name -replace '^Windows 10\b', 'Windows 11' }
    if ($DisplayVersion) { $name += " $($DisplayVersion.Trim())" }
    if ($Build -gt 0) { $name += " (build $Build)" }
    $name
}

function Write-CaptureCheckResult {
    # Saves what Capture-VMImage.ps1 -CheckOnly found so far; a temporary file swapped in, so the wizard never
    # reads half of it.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Result)
    try { Save-JsonFile -Path $Path -InputObject $Result -Depth 3 } catch { }
}

function Read-CaptureCheckResult {
    # The check's result file, or $null while it is missing or being swapped.
    param([string]$Path)
    Read-JsonFile $Path
}

function Get-CaptureCheckView {
    <#
    .SYNOPSIS
        What the Check the disk page shows: the checklist rows, then Windows on the disk and Sysprep, each with a
        tick, a cross or a circle (waiting). Passed is true when the capture may start. Busy and Percent drive the
        progress bar while the disk is read. $Result is Read-CaptureCheckResult's, or $null before the check ran.
        With -SysprepAtDeploy (each PC runs sysprep at its first start) a disk that is not sysprepped passes too,
        unless Fast Startup hibernated it instead of shutting it down.
    #>
    param([Parameter(Mandatory)]$Checklist, $Result, [switch]$SysprepAtDeploy)
    $tick = [string][char]0x2713; $cross = [string][char]0x2717; $wait = [string][char]0x25CB
    $view = { param($ok, $id, $name, $detail)
        [pscustomobject]@{
            Id = $id; Name = $name; Detail = $detail
            Mark  = $(if ($ok -eq $true) { $tick } elseif ($ok -eq $false) { $cross } else { $wait })
            Color = $(if ($ok -eq $true) { '#1E7A3C' } elseif ($ok -eq $false) { '#B42318' } else { '#9B9C9E' })
        }
    }
    $rows = New-Object Collections.ArrayList
    foreach ($r in @($Checklist.Rows)) { [void]$rows.Add((& $view $r.Ok $r.Id $r.Name $r.Detail)) }
    $busy = $false; $percent = -1; $passed = $false

    if (-not $Checklist.Passed) {
        [void]$rows.Add((& $view $null 'windows' 'Windows on the disk' 'Read once every line above has a tick.'))
    } elseif (-not $Result -or "$($Result.state)" -eq 'running') {
        $busy = $true
        $percent = if ($Result -and [int]$Result.percent -ge 0) { [int]$Result.percent } else { -1 }
        $detail = if ($Result -and $Result.detail) { "$($Result.detail)" } else { 'Starting the check...' }
        if ($percent -ge 0) { $detail += " ($percent%)" }
        [void]$rows.Add((& $view $null 'windows' 'Windows on the disk' $detail))
    } elseif ("$($Result.state)" -ne 'done') {
        [void]$rows.Add((& $view $false 'windows' 'Windows on the disk' $(if ($Result.error) { "$($Result.error)" } else { 'The check stopped.' })))
    } else {
        $size = if ([double]$Result.totalBytes -gt 0) { ", $(Format-ByteSize ([double]$Result.usedBytes)) used of $(Format-ByteSize ([double]$Result.totalBytes))" } else { '' }
        [void]$rows.Add((& $view $true 'windows' 'Windows on the disk' "$($Result.windowsName)$size"))
        if ($Result.generalized -eq $true) {
            [void]$rows.Add((& $view $true 'sysprep' 'Sysprep has run (generalized)' 'Ready to capture.'))
            $passed = $true
        } elseif ($SysprepAtDeploy -and $Result.hibernated -eq $true) {
            [void]$rows.Add((& $view $false 'sysprep' 'VM fully shut down' 'Fast Startup hibernated Windows instead of shutting it down. Start the VM, run shutdown /s /t 0 in it, then click Check again.'))
        } elseif ($SysprepAtDeploy) {
            [void]$rows.Add((& $view $true 'sysprep' 'Not sysprepped: each PC runs sysprep' 'Ready to capture. Every PC deployed from this image runs sysprep at its first start (5-10 minutes and one restart more).'))
            $passed = $true
        } else {
            $why = "Not generalized ($(if ($Result.imageState) { $Result.imageState } else { 'no sysprep state' })). Boot the VM, run the prepare command, let sysprep shut it down, then click Check again."
            if ($Result.lastError) { $why += " Last sysprep error: $($Result.lastError)" }
            [void]$rows.Add((& $view $false 'sysprep' 'Sysprep has run (generalized)' $why))
        }
    }
    [pscustomobject]@{ Rows = @($rows); Passed = $passed; Busy = $busy; Percent = $percent }
}

function Test-SlowImageTarget {
    # True when the Images folder is on a drive a capture should not write to directly: a USB stick or disk, an
    # SD card or a network share. DISM writes the image in many small pieces, which such drives take very slowly,
    # so the capture goes to the PC's own disk first and the finished file is copied over.
    param([string]$DriveType, [string]$BusType)
    ($DriveType -in 'Removable', 'Network') -or ($BusType -in 'USB', 'SD', 'MMC', 'iSCSI')
}

function Copy-WinreIntoWindows {
    # Windows Recovery (Winre.wim) sits on the Recovery partition while it is turned on, so a capture of the Windows
    # partition leaves it out. This copies it from a Recovery partition opened at $PartitionRoot into
    # Windows\System32\Recovery under $WindowsRoot, where 'reagentc /disable' would have put it, so the image carries
    # it and each deploy can set it up again. Returns the copied file's path, or $null when the partition has none.
    param([Parameter(Mandatory)][string]$PartitionRoot, [Parameter(Mandatory)][string]$WindowsRoot)
    $source = [IO.Path]::Combine($PartitionRoot, 'Recovery', 'WindowsRE', 'Winre.wim')
    if (-not [IO.File]::Exists($source)) { return $null }
    $folder = [IO.Path]::Combine($WindowsRoot, 'Windows', 'System32', 'Recovery')
    [void][IO.Directory]::CreateDirectory($folder)
    $target = [IO.Path]::Combine($folder, 'Winre.wim')
    [IO.File]::Copy($source, $target, $true)
    $target
}

function Get-OverlayDiskPlan {
    # A VM's own VHD or VHDX is never written to. To change what the capture reads (Windows Recovery, see
    # Copy-WinreIntoWindows) the capture mounts a temporary differencing disk on top of it instead: every write goes
    # to that small file, which is deleted afterwards. Returns the child's path (same format as the parent: .vhd for
    # a .vhd, .vhdx for a .vhdx or a Hyper-V checkpoint .avhdx) and the diskpart script that creates it.
    param([Parameter(Mandatory)][string]$ParentPath, [string]$Folder = [IO.Path]::GetTempPath())
    $ext = if ([IO.Path]::GetExtension($ParentPath) -ieq '.vhd') { '.vhd' } else { '.vhdx' }
    $child = [IO.Path]::Combine($Folder, "capture-overlay-$([guid]::NewGuid().ToString('N'))$ext")
    [pscustomobject]@{ Path = $child; Script = "create vdisk file=`"$child`" parent=`"$ParentPath`"" }
}

Export-ModuleMember -Function Lock-CaptureMount, New-ConversionPath, Test-SlowImageTarget, Copy-WinreIntoWindows, Get-OverlayDiskPlan, Get-DiskSourceFiles, Get-DiskSourceSignature, Save-ConvertedDiskSource,
    Test-ConvertedDiskReusable, Remove-ConvertedDisk, Get-CaptureDiskChecklist, ConvertFrom-RegQuery, Get-WindowsDisplayName,
    Write-CaptureCheckResult, Read-CaptureCheckResult, Get-CaptureCheckView
