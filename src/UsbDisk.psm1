# Prepares the USB stick New-DeploymentMedia.ps1 -Target Usb writes to. PowerShell 5.1 compatible.

# A USB stick is told from an external hard drive or SSD by what the device itself reports, not by its size:
# a flash stick reports removable media (Win32_DiskDrive MediaType 'Removable Media'); a USB hard drive or SSD
# reports 'External hard disk media' (fixed). A fixed USB disk is only used when it is empty (no partitions, as
# after Clean in Disk Management) or already a stick this tool built (WINPE + DEPLOY), so a drive with files on it
# is never listed or erased. Some fast sticks report fixed too: they are used once emptied.

function Test-ToolStickLabels {
    param([AllowEmptyCollection()][AllowNull()][string[]]$Labels)
    @($Labels).Count -eq 2 -and $Labels -contains 'WINPE' -and $Labels -contains 'DEPLOY'
}

function Get-UsbDiskFacts {
    # What Get-UsbDiskProblem needs beyond Get-Disk: removable or fixed, spinning or not, and the partitions on it.
    # Anything that can't be read counts as fixed, the safe answer.
    param([Parameter(Mandatory)]$Disk)
    $number = [int]$Disk.Number
    $mediaType = try { "$((Get-CimInstance -ClassName Win32_DiskDrive -Filter "Index=$number" -ErrorAction Stop | Select-Object -First 1).MediaType)" } catch { '' }
    $physical = try { "$((Get-PhysicalDisk -ErrorAction Stop | Where-Object { "$($_.DeviceId)" -eq "$number" } | Select-Object -First 1).MediaType)" } catch { '' }
    # The small reserved partition Windows puts on an empty GPT disk holds no files. Partitions that can't be read
    # count as one, so an unreadable drive is never taken for an empty one. On a disk with no partitions at all
    # (a new stick, or right after Clear-Disk) Get-Partition -DiskNumber fails with ObjectNotFound: that disk is empty
    # when Get-Disk also counts none.
    # Some USB sticks report no partition count at all: a removable stick with none listed is empty too (a stick is
    # erased anyway when picked). An external drive still needs Get-Disk to say 0.
    $parts = @()
    $noneCounted = "$($Disk.NumberOfPartitions)" -eq '0' -or ($null -eq $Disk.NumberOfPartitions -and $mediaType -match 'Removable')
    try {
        $all = @(try { Get-Partition -DiskNumber $number -ErrorAction Stop } catch {
            $none = "$($_.CategoryInfo.Category)" -eq 'ObjectNotFound' -and
                $_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound_DiskNumber*' -and $noneCounted
            if (-not $none) { throw }
        })
        $parts = @($all | Where-Object { $_.Type -ne 'Reserved' })
        $count = $parts.Count
        if (-not $all.Count -and -not $noneCounted) { $count = -1 }
        elseif ($null -ne $Disk.NumberOfPartitions -and $Disk.NumberOfPartitions -ne $all.Count) { $count = -1 }
    } catch { $count = -1 }
    $formatted = $true
    $labels = @(foreach ($p in $parts) {
        try {
            $v = $p | Get-Volume -ErrorAction Stop
            if (($v.FileSystemLabel -eq 'WINPE' -and $v.FileSystem -ne 'FAT32') -or
                ($v.FileSystemLabel -eq 'DEPLOY' -and $v.FileSystem -ne 'NTFS')) { $formatted = $false }
            $v.FileSystemLabel
        } catch { $formatted = $false }
    })
    [pscustomobject]@{
        Removable = $mediaType -match 'Removable'
        MediaType = $mediaType
        Physical = $physical
        Partitions = $count
        Labels = $labels
        IncorrectFormat = -not $formatted
    }
}

function Get-UsbDiskProblem {
    <#
    .SYNOPSIS
        Why a disk (Get-Disk output) can't be used as the stick, in a few words, or '' when it can: it must be on USB,
        have media and a device ID, not hold the running Windows, and be a USB stick (removable media), or else an
        empty USB disk or one this tool built. An external hard drive or SSD with files on it is refused, whatever its
        size. The Media tab lists only disks with no problem; Get-UsbTargetDisk refuses the others, also from the
        command line. -Facts (Get-UsbDiskFacts) is read from the disk when not given.
    #>
    param([Parameter(Mandatory)]$Disk, $Facts)
    $bus = "$($Disk.BusType)"
    $size = [double]$Disk.Size
    if ($bus -ne 'USB') { return "is $(if ($bus) { $bus } else { 'not on USB' }), not a USB stick" }
    if ($size -le 0) { return 'has no media in it' }
    if ($Disk.IsBoot -or $Disk.IsSystem) { return 'holds the running Windows or its boot partition' }
    if (-not "$($Disk.UniqueId)".Trim()) { return 'has no device ID to verify before writing' }
    if ("$($Disk.UniqueId)".Trim() -match '^(?:[0\s{}-]+|[f\s{}-]{4,}|unknown|default|none|n/?a|1234567890)$') {
        return 'reports a placeholder device ID'
    }
    if (-not $Facts) { $Facts = Get-UsbDiskFacts -Disk $Disk }
    if ($Facts.Partitions -eq 0) { return '' }
    if ($Facts.Partitions -lt 0) { return 'is an external USB drive whose partitions could not be read' }
    if ($Facts.Physical -eq 'HDD') { return 'is a USB hard drive with partitions on it, not a USB stick' }
    if ($Facts.Labels -contains 'WINPE' -and $Facts.Labels -contains 'DEPLOY') {
        if ($Facts.Partitions -eq 2 -and (Test-ToolStickLabels $Facts.Labels) -and -not $Facts.IncorrectFormat) { return '' }
        return 'has unexpected partitions or filesystems on the deployment disk'
    }
    if (-not $Facts.Removable) {
        return 'is an external USB drive with partitions on it, not a USB stick (if it really is a stick, delete its partitions in Disk Management first)'
    }
    ''
}

function Get-UsbDiskFingerprint {
    param([Parameter(Mandatory)]$Disk)
    $values = foreach ($field in 'UniqueId','SerialNumber','FriendlyName','Model','BusType','Size') {
        "$($Disk.$field)".Trim().ToUpperInvariant()
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($values -join '|')))) }
    finally { $sha.Dispose() }
}

function Assert-UsbInputPaths {
    # Check the actual backing volume (including mount points) before reset.
    param([int]$DiskNumber, [string[]]$Paths)
    foreach ($path in $Paths) {
        if (-not $path) { continue }
        $unc = $path
        if (-not $path.StartsWith('\\')) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            $unc = $item.FullName
            if ("$($item.PSDrive.DisplayRoot)".StartsWith('\\')) {
                $unc = $item.PSDrive.DisplayRoot.TrimEnd('\') + '\' + $item.FullName.Substring($item.PSDrive.Root.Length)
            }
        }
        if ($unc.StartsWith('\\') -and $unc -notmatch '^\\\\[^\\]+\\[^\\]+') { throw "Invalid share path $path." }
        if ($unc -match '^\\\\([^\\]+)\\([^\\]+)(\\.*)?$') {
            $server = $Matches[1]; $share = $Matches[2]; $suffix = $Matches[3]
            $local = @('localhost','127.0.0.1','::1',$env:COMPUTERNAME) + @([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) | ForEach-Object IPAddressToString)
            if ($server.Split('.')[0] -ne $env:COMPUTERNAME -and $server -notin $local) {
                $addresses = @([Net.Dns]::GetHostAddresses($server) | ForEach-Object IPAddressToString)
                if (-not ($addresses | Where-Object { $_ -in $local })) { continue }
            }
            $shares = @(Get-SmbShare -Name $share -ErrorAction Stop | Where-Object Name -eq $share)
            if ($shares.Count -ne 1 -or -not $shares[0].Path) { throw "Cannot verify the local share for $path." }
            $item = Get-Item -LiteralPath ($shares[0].Path + $suffix) -Force -ErrorAction Stop
        }
        $volumes = @(Get-Volume -FilePath $item.FullName -ErrorAction Stop)
        if ($volumes.Count -ne 1) { throw "Cannot verify the source volume for $path." }
        $parts = @(Get-Partition -Volume $volumes[0] -ErrorAction Stop)
        if (-not $parts -or $parts.DiskNumber -contains $DiskNumber -or @($parts | Where-Object { $null -eq $_.DiskNumber }).Count) {
            throw "Disk $DiskNumber may contain build inputs ($path). Nothing was erased."
        }
    }
}

# Returns the disk if it is safe to erase (Get-UsbDiskProblem): a USB stick, not an external drive with files or the disk Windows runs from.
# The refusal is one short line; the disk's details go to the build log.
function Get-UsbTargetDisk {
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId, [string]$ExpectedFingerprint)
    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($ExpectedUniqueId -and "$($disk.UniqueId)".Trim() -ne $ExpectedUniqueId) {
        throw "The USB device at disk $DiskNumber changed. Select the intended stick and start again."
    }
    if ($ExpectedFingerprint -and (Get-UsbDiskFingerprint $disk) -ne $ExpectedFingerprint) {
        throw "The USB device at disk $DiskNumber changed. Select the intended stick and start again."
    }
    $duplicates = @(Get-Disk -ErrorAction Stop | Where-Object {
        $_.Number -ne $DiskNumber -and "$($_.UniqueId)".Trim() -eq "$($disk.UniqueId)".Trim()
    })
    if ($duplicates) { throw "USB disk $DiskNumber has a duplicate device ID. Disconnect the other device." }
    $facts = if ("$($disk.BusType)" -eq 'USB' -and [double]$disk.Size -gt 0) { Get-UsbDiskFacts -Disk $disk }
    $problem = Get-UsbDiskProblem -Disk $disk -Facts $facts
    if ($problem) {
        Write-Host ('USB disk check: disk {0}, "{1}", bus {2}, {3:N1} GB, boot {4}, system {5}, media "{6}", physical "{7}", partitions {8}: {9}.' -f $DiskNumber, "$($disk.FriendlyName)".Trim(), $disk.BusType, ([double]$disk.Size / 1GB), [bool]$disk.IsBoot, [bool]$disk.IsSystem, $facts.MediaType, $facts.Physical, $facts.Partitions, $problem)
        throw "Disk $DiskNumber $problem. Not erased."
    }
    $disk
}

# Erases the disk and leaves it empty with an MBR partition table, whatever state it was in.
# Clear-Disk keeps the partition style on most sticks, so Initialize-Disk only runs on a RAW disk;
# a stick that was GPT is switched to MBR with Set-Disk instead.
function Reset-UsbDisk {
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId, [string]$ExpectedFingerprint)
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $ExpectedUniqueId -ExpectedFingerprint $ExpectedFingerprint
    $uniqueId = "$($disk.UniqueId)".Trim()
    # The storage object binds the operation to this device rather than looking up the disk number again.
    if ($disk.IsOffline) { Set-Disk -InputObject $disk -IsOffline $false -ErrorAction Stop }
    if ($disk.IsReadOnly) { Set-Disk -InputObject $disk -IsReadOnly $false -ErrorAction Stop }
    if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -InputObject $disk -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop }
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $uniqueId -ExpectedFingerprint $ExpectedFingerprint
    if ($disk.PartitionStyle -eq 'RAW') { Initialize-Disk -InputObject $disk -PartitionStyle MBR -ErrorAction Stop }
    elseif ($disk.PartitionStyle -ne 'MBR') { Set-Disk -InputObject $disk -PartitionStyle MBR -ErrorAction Stop }
}

function Get-UsbStickVolumes {
    <#
    .SYNOPSIS
        The WINPE (FAT32) and DEPLOY (NTFS) partitions of a stick this tool built, with drive letters (one is
        assigned when Windows gave none), for updating it in place. Throws when the stick is not one of ours.
    #>
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId, [string]$ExpectedFingerprint)
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $ExpectedUniqueId -ExpectedFingerprint $ExpectedFingerprint
    $found = @{}
    foreach ($p in @(Get-Partition -Disk $disk -ErrorAction SilentlyContinue)) {
        $v = $p | Get-Volume -ErrorAction SilentlyContinue
        if (-not $v -or $v.FileSystemLabel -notin 'WINPE', 'DEPLOY') { continue }
        if (-not $p.DriveLetter -or $p.DriveLetter -eq [char]0) {
            $p | Add-PartitionAccessPath -AssignDriveLetter -ErrorAction Stop
            $p = Get-Partition -Disk $disk | Where-Object PartitionNumber -eq $p.PartitionNumber
        }
        $found[$v.FileSystemLabel] = [pscustomobject]@{ Letter = "$($p.DriveLetter)"; Partition = $p; FreeBytes = [int64]$v.SizeRemaining; SizeBytes = [int64]$v.Size }
    }
    if (-not $found.WINPE -or -not $found.DEPLOY) {
        throw "USB disk $DiskNumber has no WINPE and DEPLOY partitions, so it was not built by this tool. Build it without Update (that erases it)."
    }
    [pscustomobject]@{ Boot = $found.WINPE; Data = $found.DEPLOY }
}

function Assert-UsbStickVolumes {
    # A device ID alone cannot tell us where a cached drive letter points now.
    # This check never assigns letters or makes changes to either volume.
    param([Parameter(Mandatory)][int]$DiskNumber, [Parameter(Mandatory)][string]$ExpectedUniqueId,
          [Parameter(Mandatory)]$Volumes, [string]$ExpectedFingerprint)
    $null = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $ExpectedUniqueId -ExpectedFingerprint $ExpectedFingerprint
    foreach ($role in 'Boot', 'Data') {
        $expected = $Volumes.$role
        $letter = $expected.Letter
        $label = if ($role -eq 'Boot') { 'WINPE' } else { 'DEPLOY' }
        $format = if ($role -eq 'Boot') { 'FAT32' } else { 'NTFS' }
        if ($letter -notmatch '^[A-Z]$') { throw "Missing drive letter for $label." }
        $parts = @(Get-Partition -DriveLetter $letter -ErrorAction Stop)
        if ($parts.Count -ne 1 -or $parts[0].DiskNumber -ne $DiskNumber -or
            $parts[0].PartitionNumber -ne $expected.Partition.PartitionNumber -or
            $parts[0].Offset -ne $expected.Partition.Offset -or $parts[0].Size -ne $expected.Partition.Size) {
            throw "Drive $letter no longer points to the expected $label partition on USB disk $DiskNumber. Build stopped."
        }
        $vol = @($parts[0] | Get-Volume -ErrorAction Stop)
        if ($vol.Count -ne 1 -or $vol[0].FileSystemLabel -ne $label -or $vol[0].FileSystem -ne $format) {
            throw "The $label volume on drive $letter changed. Build stopped."
        }
    }
}

function Get-UsbCopySpace {
    # Plan in copy order. A staged file temporarily needs its whole length, but
    # after it replaces an old file only the difference carries into the next pack.
    # Do not rely on pruning: that happens after the main copy and can be skipped.
    param([int64]$BootBytes, [int64]$BootCapacity, [int64]$DataCapacity, [object[]]$Plans, [switch]$UpdateOnly)
    if ($BootBytes + 32MB -gt $BootCapacity) {
        throw "The finished boot files ($BootBytes bytes) do not fit on WINPE with 32 MB reserved for filesystem overhead."
    }
    $growth = [int64]0
    $stage = [int64]0
    $inPlace = [int64]0
    foreach ($plan in $Plans) {
        if (-not $plan) { continue }
        if ($UpdateOnly) {
            $stage = [Math]::Max($stage, $growth + $plan.StagingBytes)
            $inPlace = [Math]::Max($inPlace, $growth + $plan.InPlaceBytes)
            $growth += $plan.Copy.TotalBytes - $plan.ReplacedBytes
        } else {
            $growth += $plan.TotalBytes
            $inPlace = $growth
        }
    }
    $usable = if ($UpdateOnly) { $DataCapacity - 64MB } else { $DataCapacity }
    if ($inPlace -gt $usable) {
        throw "The content and WinPE packs need $inPlace bytes on DEPLOY but only $usable bytes are available after overhead. Use a bigger stick or select fewer templates and drivers."
    }
    [pscustomobject]@{ StageFiles = $UpdateOnly -and $stage -le $usable; StagingBytes = $stage; InPlaceBytes = $inPlace }
}

Export-ModuleMember -Function Get-UsbDiskFingerprint, Assert-UsbInputPaths, Test-ToolStickLabels, Get-UsbDiskFacts, Get-UsbDiskProblem, Get-UsbTargetDisk, Reset-UsbDisk, Get-UsbStickVolumes, Assert-UsbStickVolumes, Get-UsbCopySpace
