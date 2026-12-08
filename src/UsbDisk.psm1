# Prepares the USB stick New-DeploymentMedia.ps1 -Target Usb writes to. PowerShell 5.1 compatible.

# A disk of this size or more is never a stick: a big external drive or an internal disk, so it is never listed or erased.
$script:MaxUsbStickBytes = 150GB

function Get-UsbDiskProblem {
    <#
    .SYNOPSIS
        Why a disk (Get-Disk output) can't be used as the stick, in a few words, or '' when it can: it must be on USB,
        under 150 GB, have media and a device ID, and not hold the running Windows. The Media tab lists only disks with no
        problem; Get-UsbTargetDisk refuses the others, also from the command line.
    #>
    param([Parameter(Mandatory)]$Disk)
    $bus = "$($Disk.BusType)"
    $size = [double]$Disk.Size
    if ($bus -ne 'USB') { return "is $(if ($bus) { $bus } else { 'not on USB' }), not a USB stick" }
    if ($size -le 0) { return 'has no media in it' }
    if ($size -ge $script:MaxUsbStickBytes) { return ('is {0:N0} GB, too big for a USB stick (150 GB or more)' -f ($size / 1GB)) }
    if ($Disk.IsBoot -or $Disk.IsSystem) { return 'holds the running Windows or its boot partition' }
    if (-not "$($Disk.UniqueId)".Trim()) { return 'has no device ID to verify before writing' }
    ''
}

# Returns the disk if it is safe to erase (Get-UsbDiskProblem): a USB stick under 150 GB, not the disk Windows runs from.
# The refusal is one short line; the disk's details go to the build log.
function Get-UsbTargetDisk {
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId)
    $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($ExpectedUniqueId -and "$($disk.UniqueId)".Trim() -ne $ExpectedUniqueId) {
        throw "The USB device at disk $DiskNumber changed. Select the intended stick and start again."
    }
    $problem = Get-UsbDiskProblem -Disk $disk
    if ($problem) {
        Write-Host ('USB disk check: disk {0}, "{1}", bus {2}, {3:N1} GB, boot {4}, system {5}: {6}.' -f $DiskNumber, "$($disk.FriendlyName)".Trim(), $disk.BusType, ([double]$disk.Size / 1GB), [bool]$disk.IsBoot, [bool]$disk.IsSystem, $problem)
        throw "Disk $DiskNumber $problem. Not erased."
    }
    $disk
}

# Erases the disk and leaves it empty with an MBR partition table, whatever state it was in.
# Clear-Disk keeps the partition style on most sticks, so Initialize-Disk only runs on a RAW disk;
# a stick that was GPT is switched to MBR with Set-Disk instead.
function Reset-UsbDisk {
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId)
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $ExpectedUniqueId
    $uniqueId = "$($disk.UniqueId)".Trim()
    # The storage object binds the operation to this device rather than looking up the disk number again.
    if ($disk.IsOffline) { Set-Disk -InputObject $disk -IsOffline $false -ErrorAction Stop }
    if ($disk.IsReadOnly) { Set-Disk -InputObject $disk -IsReadOnly $false -ErrorAction Stop }
    if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -InputObject $disk -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop }
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $uniqueId
    if ($disk.PartitionStyle -eq 'RAW') { Initialize-Disk -InputObject $disk -PartitionStyle MBR -ErrorAction Stop }
    elseif ($disk.PartitionStyle -ne 'MBR') { Set-Disk -InputObject $disk -PartitionStyle MBR -ErrorAction Stop }
}

function Get-UsbStickVolumes {
    <#
    .SYNOPSIS
        The WINPE (FAT32) and DEPLOY (NTFS) partitions of a stick this tool built, with drive letters (one is
        assigned when Windows gave none), for updating it in place. Throws when the stick is not one of ours.
    #>
    param([Parameter(Mandatory)][int]$DiskNumber, [string]$ExpectedUniqueId)
    $disk = Get-UsbTargetDisk -DiskNumber $DiskNumber -ExpectedUniqueId $ExpectedUniqueId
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

Export-ModuleMember -Function Get-UsbDiskProblem, Get-UsbTargetDisk, Reset-UsbDisk, Get-UsbStickVolumes
