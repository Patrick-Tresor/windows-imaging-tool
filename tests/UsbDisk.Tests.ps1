# Plain-PowerShell tests for erasing the USB stick. Run: pwsh -File tests/UsbDisk.Tests.ps1
# The Storage cmdlets are replaced by fake functions over an in-memory disk, so it works on Windows and Linux.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/UsbDisk.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Fakes: functions win over cmdlets, also when the module calls them. Clear-Disk keeps the partition style,
# as it does on most sticks; Initialize-Disk fails on a disk that is not RAW, as the real one does.
$global:FakeDisk = $null
$global:FakeCalls = @()
function global:Get-Disk { param([int]$Number) $d = $global:FakeDisk.Clone()
    if (-not $d.ContainsKey('NumberOfPartitions')) { $d.NumberOfPartitions = [int]$d.Partitions }; [pscustomobject]$d }
function global:Clear-Disk { param($InputObject, [switch]$RemoveData, [switch]$RemoveOEM, [switch]$Confirm)
    if ($InputObject.UniqueId -ne $global:FakeDisk.UniqueId) { throw 'The input device was disconnected.' }
    $global:FakeCalls += 'Clear'; $global:FakeDisk.Partitions = 0 }
function global:Initialize-Disk { param($InputObject, [string]$PartitionStyle)
    if ($global:FakeDisk.PartitionStyle -ne 'RAW') { throw 'The disk has already been initialized.' }
    $global:FakeCalls += "Initialize $PartitionStyle"; $global:FakeDisk.PartitionStyle = $PartitionStyle }
function global:Set-Disk { param($InputObject, [string]$PartitionStyle, $IsOffline, $IsReadOnly)
    if ($PartitionStyle) {
        if ($global:FakeDisk.Partitions) { throw 'The disk has partitions.' }
        $global:FakeCalls += "SetStyle $PartitionStyle"; $global:FakeDisk.PartitionStyle = $PartitionStyle
    }
    if ($null -ne $IsOffline) { $global:FakeCalls += "Online"; $global:FakeDisk.IsOffline = $IsOffline }
    if ($null -ne $IsReadOnly) { $global:FakeCalls += "Writable"; $global:FakeDisk.IsReadOnly = $IsReadOnly }
}

# What the device reports (Get-UsbDiskFacts): Win32_DiskDrive MediaType, Get-PhysicalDisk MediaType, partitions and labels.
# $global:FakeOther holds the same for the disks of the Media tab list (by number); otherwise $global:FakeDisk answers.
$global:FakeOther = @{}
function Get-FakeFor($Number) { if ($global:FakeOther.ContainsKey([int]$Number)) { $global:FakeOther[[int]$Number] } else { $global:FakeDisk } }
function global:Get-CimInstance { param([string]$ClassName, [string]$Filter)
    $n = [int]($Filter -replace '\D', ''); $f = Get-FakeFor $n
    [pscustomobject]@{ Index = $n; MediaType = $(if ($f.Removable) { 'Removable Media' } else { 'External hard disk media' }) } }
function global:Get-PhysicalDisk {
    foreach ($n in @(@($global:FakeDisk.Number) + @($global:FakeOther.Keys))) { [pscustomobject]@{ DeviceId = "$n"; MediaType = (Get-FakeFor $n).Physical } } }
function global:Get-Partition { param([int]$DiskNumber, $Disk, [string]$DriveLetter)
    if ($Disk) { $DiskNumber = $Disk.Number }
    if ($DriveLetter) { $DiskNumber = $global:FakeDisk.Number }
    $f = Get-FakeFor $DiskNumber
    if ($f.PartitionError) { throw 'Access denied.' }
    # The real Get-Partition -DiskNumber fails on a disk with no partitions (a new stick, or after Clear-Disk).
    if (-not $Disk -and -not $DriveLetter -and [int]$f.Partitions -eq 0) {
        throw [Management.Automation.ErrorRecord]::new([Exception]::new("No MSFT_Partition objects found with property 'DiskNumber' equal to '$DiskNumber'."),
            'CmdletizationQuery_NotFound_DiskNumber,Get-Partition', 'ObjectNotFound', $DiskNumber)
    }
    $labels = @($f.Labels)
    for ($i = 0; $i -lt [int]$f.Partitions; $i++) {
        $letter = [string][char](70 + $i)
        if ($DriveLetter -and $letter -ne $DriveLetter) { continue }
        [pscustomobject]@{
            DiskNumber = $(if ($DriveLetter -and $f.Moved -eq $DriveLetter) { 9 } else { $DiskNumber })
            DriveLetter = $letter; PartitionNumber = $i + 1; Type = $(if ($f.Reserved) { 'Reserved' } else { 'Basic' })
            Label = $(if ($i -lt $labels.Count) { $labels[$i] } else { '' })
        }
    }
}
function global:Get-Volume { param([Parameter(ValueFromPipeline)]$Partition) process { [pscustomobject]@{ FileSystemLabel = $Partition.Label; FileSystem = $(if ($Partition.Label -eq "WINPE") { "FAT32" } else { "NTFS" }) } } }

function Reset-Fake([hashtable]$Changes) {
    $global:FakeDisk = @{ Number = 2; UniqueId = 'selected-stick'; FriendlyName = 'SanDisk Ultra'; BusType = 'USB'; Size = 32GB; PartitionStyle = 'MBR'; Partitions = 2
        IsBoot = $false; IsSystem = $false; IsOffline = $false; IsReadOnly = $false; Removable = $true; Physical = 'Unspecified'; Labels = @('DATA') }
    foreach ($k in $Changes.Keys) { $global:FakeDisk[$k] = $Changes[$k] }
    $global:FakeCalls = @()
}

function Get-Error([scriptblock]$Block) { try { & $Block; '' } catch { $_.Exception.Message } }

Reset-Fake @{}
Reset-UsbDisk -DiskNumber 2
Assert-Equal ($global:FakeCalls -join ', ') 'Clear' 'an MBR stick (the reported error) is cleared and not initialized again'
Assert-Equal $global:FakeDisk.PartitionStyle 'MBR' 'the MBR stick stays MBR'

Reset-Fake @{ PartitionStyle = 'GPT' }
Reset-UsbDisk -DiskNumber 2
Assert-Equal ($global:FakeCalls -join ', ') 'Clear, SetStyle MBR' 'a GPT stick is cleared and switched to MBR'

Reset-Fake @{ PartitionStyle = 'RAW'; Partitions = 0 }
Reset-UsbDisk -DiskNumber 2
Assert-Equal ($global:FakeCalls -join ', ') 'Initialize MBR' 'a new RAW stick is only initialized'

# After Clear-Disk the stick has no partitions; the second check must read that as empty, not unreadable
# (Patrick's Kingston, 2026-12-17: "partitions could not be read. Not erased.").
Reset-Fake @{}
Assert-Equal (Get-Error { Reset-UsbDisk -DiskNumber 2 }) '' 'a stick with partitions is cleared and passes the check again with none'
Assert-Equal (Get-UsbDiskFacts -Disk (Get-Disk -Number 2)).Partitions 0 'no partitions (ObjectNotFound) counts as an empty disk'
Reset-Fake @{ Partitions = 0 }
$noCount = Get-Disk -Number 2; $noCount.NumberOfPartitions = 3
Assert-Equal (Get-UsbDiskFacts -Disk $noCount).Partitions -1 'not found while Get-Disk counts partitions stays unreadable'

$noCount.NumberOfPartitions = $null
Assert-Equal (Get-UsbDiskFacts -Disk $noCount).Partitions 0 'a removable stick that reports no partition count and lists none is empty (it is erased when picked anyway)'
Reset-Fake @{ Partitions = 0; Removable = $false }
$noCount = Get-Disk -Number 2; $noCount.NumberOfPartitions = $null
Assert-Equal (Get-UsbDiskFacts -Disk $noCount).Partitions -1 'an external drive with an unknown partition count is never taken for an empty one'
Reset-Fake @{ IsOffline = $true; IsReadOnly = $true }
Reset-UsbDisk -DiskNumber 2
Assert-Equal ($global:FakeCalls -join ', ') 'Online, Writable, Clear' 'an offline read-only stick is brought online and made writable first'

Reset-Fake @{ BusType = 'NVMe' }
Assert-Equal (Get-Error { Reset-UsbDisk -DiskNumber 2 }) 'Disk 2 is NVMe, not a USB stick. Not erased.' 'an internal disk is refused in one short line'
Assert-Equal $global:FakeCalls.Count 0 'nothing is erased on the internal disk'

Reset-Fake @{ IsBoot = $true }
Assert-Equal ((Get-Error { Get-UsbTargetDisk -DiskNumber 2 }) -like '*running Windows*Not erased.') $true 'a USB disk Windows boots from is refused'

Reset-Fake @{ IsSystem = $true }
Assert-Equal ((Get-Error { Reset-UsbDisk -DiskNumber 2 }) -like '*boot partition*Not erased.') $true 'a USB disk with the system partition is refused'
Assert-Equal $global:FakeCalls.Count 0 'nothing is erased on the system disk'

Reset-Fake @{}
Assert-Equal (Get-UsbTargetDisk -DiskNumber 2).FriendlyName 'SanDisk Ultra' 'a plain USB stick is accepted'
$confirmedId = (Get-UsbTargetDisk -DiskNumber 2).UniqueId
Reset-Fake @{ UniqueId = 'other-stick' }
Assert-Throws { Reset-UsbDisk -DiskNumber 2 -ExpectedUniqueId $confirmedId } '*USB device at disk 2 changed*' 'a different stick with the same disk number is never erased'
Assert-Equal $global:FakeCalls.Count 0 'no storage writes are attempted on the replacement disk'
Assert-Throws { Get-UsbStickVolumes -DiskNumber 2 -ExpectedUniqueId $confirmedId } '*USB device at disk 2 changed*' 'an in-place update also refuses the replacement'
Reset-Fake @{ UniqueId = '0000' }
Assert-Throws { Get-UsbTargetDisk -DiskNumber 2 -ExpectedUniqueId '0000' } '*placeholder*' 'a placeholder cannot bind a replacement'
Reset-Fake @{}
$stamp = Get-UsbDiskFingerprint (Get-Disk -Number 2)
Reset-Fake @{ Size = 16GB }
Assert-Throws { Get-UsbTargetDisk -DiskNumber 2 -ExpectedFingerprint $stamp } '*changed*' 'same device ID and different size is refused'
Assert-Throws { Get-UsbCopySpace -BootCapacity 2GB -DataCapacity 0 -UpdateOnly } '*DEPLOY*' 'reserve final metadata even for a zero growth update'
Reset-Fake @{ UniqueId = '' }
Assert-Throws { Reset-UsbDisk -DiskNumber 2 } '*no device ID*' 'a disk without a verifiable identity is refused'
Assert-Equal $global:FakeCalls.Count 0 'a disk without an ID gets no writes'

# A stick is told from an external drive by what the device reports, not by its size: a drive with files on it is
# never erased, even when its number is typed by hand.
Reset-Fake @{ Size = 2000GB; FriendlyName = 'WD Elements'; Removable = $false; Physical = 'HDD'; Labels = @('Backup') }
Assert-Equal (Get-Error { Reset-UsbDisk -DiskNumber 2 }) 'Disk 2 is a USB hard drive with partitions on it, not a USB stick. Not erased.' 'an external hard drive with files is refused'
Assert-Equal $global:FakeCalls.Count 0 'nothing is erased on the external hard drive'
Assert-Equal ((Get-Error { Get-UsbStickVolumes -DiskNumber 2 }) -like '*hard drive*Not erased.') $true 'an external hard drive is not updated in place either'
Reset-Fake @{ Size = 64GB; FriendlyName = 'Samsung T7'; Removable = $false; Physical = 'SSD'; Labels = @('T7') }
Assert-Equal ((Get-Error { Reset-UsbDisk -DiskNumber 2 }) -like 'Disk 2 is an external USB drive with partitions on it*Disk Management first). Not erased.') $true 'a small external SSD with files is refused too'
Assert-Equal $global:FakeCalls.Count 0 'nothing is erased on the external SSD'
Reset-Fake @{ Size = 256GB; FriendlyName = 'SanDisk Extreme'; Removable = $true }
Assert-Equal (Get-UsbTargetDisk -DiskNumber 2).Number 2 'a big USB stick (removable media) is accepted whatever its size'
Reset-Fake @{ Removable = $false; Physical = 'SSD'; Partitions = 0; Labels = @(); PartitionStyle = 'RAW' }
Reset-UsbDisk -DiskNumber 2
Assert-Equal ($global:FakeCalls -join ', ') 'Initialize MBR' 'an empty fixed USB disk (a fast stick after Clean) is used'
Reset-Fake @{ Removable = $false; Physical = 'Unspecified'; Labels = @('WINPE', 'DEPLOY') }
Assert-Equal (Get-UsbTargetDisk -DiskNumber 2).Number 2 'a fixed USB disk this tool built stays usable (update and rebuild)'
$volumes = Get-UsbStickVolumes -DiskNumber 2 -ExpectedUniqueId $confirmedId
$binding = @{ DiskNumber = 2; ExpectedUniqueId = $confirmedId; Volumes = $volumes }
Assert-UsbStickVolumes @binding
foreach ($drive in 'F', 'G') {
    $global:FakeDisk.Moved = $drive
    Assert-Throws { Assert-UsbStickVolumes @binding } '*no longer points*' "unchanged USB id, reassigned drive $drive stops the build"
}
$global:FakeDisk.Moved = ''
$global:FakeDisk.Labels = @('DEPLOY', 'WINPE')
Assert-Throws { Assert-UsbStickVolumes @binding } '*volume*changed*' 'swapped labels cannot pass the letter check'

$space = @{ BootCapacity = 2GB; BootBytes = 1GB; DataCapacity = 1GB }
$main = [pscustomobject]@{ TotalBytes = 900MB }
$pack = [pscustomobject]@{ TotalBytes = 150MB }
Assert-Throws { Get-UsbCopySpace @space -Plans @($main, $pack) } '*DEPLOY*' 'vendor packs overflow a new stick even when the main content fits'
Assert-Throws { Get-UsbCopySpace -BootBytes 2100MB -BootCapacity 2GB -DataCapacity 5GB } '*WINPE*' 'oversized boot tree stops a network-only build'
$u = [pscustomobject]@{ Copy = $main; ReplacedBytes = 0; StagingBytes = 900MB; InPlaceBytes = 900MB }
$v = [pscustomobject]@{ Copy = $pack; ReplacedBytes = 0; StagingBytes = 150MB; InPlaceBytes = 150MB }
Assert-Throws { Get-UsbCopySpace @space -Plans @($u, $v) -UpdateOnly } '*DEPLOY*' 'update reserves room for the separate vendor copy'
$v.ReplacedBytes = 150MB; $v.InPlaceBytes = 0
Assert-Equal (Get-UsbCopySpace @space -Plans @($u, $v) -UpdateOnly).StageFiles $false 'extra pack only fits if overwritten in place'
$u.ReplacedBytes = 900MB; $u.InPlaceBytes = 0
Assert-Equal (Get-UsbCopySpace @space -Plans @($u, $v) -UpdateOnly).StageFiles $true 'staging space is reusable across packs'
Reset-Fake @{ Partitions = 3; Labels = @('WINPE','DEPLOY','BACKUP') }
Assert-Throws { Reset-UsbDisk -DiskNumber 2 } '*unexpected partitions*' 'an extra partition never changes an update to an erase'
foreach ($type in 'HDD','SSD','Unspecified') {
    Reset-Fake @{ Removable = $false; Physical = $type; Partitions = 3; Labels = @('WINPE','DEPLOY','ARCHIVE') }
    Assert-Throws { Reset-UsbDisk -DiskNumber 2 } '*Not erased*' "extra partition on fixed $type is protected"
    Assert-Equal $global:FakeCalls.Count 0 'no disk writes'
}
Reset-Fake @{ Removable = $false; Physical = 'HDD'; Partitions = 0; NumberOfPartitions = 1 }
Assert-Throws { Get-UsbTargetDisk -DiskNumber 2 } '*could not be read*' 'incomplete partition query cannot make a disk empty'
Reset-Fake @{ Removable = $false; Physical = 'SSD'; Partitions = 1; NumberOfPartitions = 1; Reserved = $true }
Assert-Equal (Get-UsbTargetDisk -DiskNumber 2).Number 2 'a positively identified reserved partition is safe'
Reset-Fake @{ Removable = $false; Physical = 'Unspecified'; PartitionError = $true }
Assert-Equal ((Get-Error { Get-UsbTargetDisk -DiskNumber 2 }) -like '*external USB drive*') $true 'a fixed disk whose partitions cannot be read is never taken for empty'
Reset-Fake @{ Size = 0 }
Assert-Equal ((Get-Error { Get-UsbTargetDisk -DiskNumber 2 }) -like '*no media*') $true 'a card reader with no card is refused'

$out = & { Reset-Fake @{ Size = 1000GB; Removable = $false; Physical = 'HDD' }; try { Get-UsbTargetDisk -DiskNumber 2 } catch { } } 6>&1 | ForEach-Object { "$_" }
# Joined, not Out-String: Out-String wraps a long line at the console width on Windows.
$out = $out -join ' '
Assert-Equal ($out -match 'disk 2.*SanDisk Ultra.*USB,\s*1[\s,.]*000[.,]0 GB.*External hard disk media.*HDD.*hard drive') $true 'the details of a refused disk go to the log'

# What the Media tab lists (its background USB look keeps the disks with no problem).
Reset-Fake @{ Number = 99 }
$global:FakeOther = @{
    2 = @{ Removable = $true; Physical = 'Unspecified'; Partitions = 1; Labels = @('KINGSTON') }
    3 = @{ Removable = $false; Physical = 'HDD'; Partitions = 1; Labels = @('Backup') }
    4 = @{ Removable = $false; Physical = 'Unspecified'; Partitions = 2; Labels = @('WINPE', 'DEPLOY') }
    7 = @{ Removable = $false; Physical = 'SSD'; Partitions = 1; Labels = @('Photos') }
}
$disks = @(
    [pscustomobject]@{ Number = 0; BusType = 'NVMe'; Size = 512GB; IsBoot = $true; IsSystem = $true }
    [pscustomobject]@{ Number = 1; BusType = 'SATA'; Size = 100GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 2; BusType = 'USB'; UniqueId = 'stick-2'; Size = 58GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 3; BusType = 'USB'; UniqueId = 'hdd-3'; Size = 1863GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 4; BusType = 'USB'; UniqueId = 'stick-4'; Size = 119GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 5; BusType = 'USB'; Size = 0; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 6; BusType = 'USB'; Size = 64GB; IsBoot = $true; IsSystem = $false }
    [pscustomobject]@{ Number = 7; BusType = 'USB'; UniqueId = 'ssd-7'; Size = 120GB; IsBoot = $false; IsSystem = $false }
)
$listed = @($disks | Where-Object { -not (Get-UsbDiskProblem -Disk $_) } | ForEach-Object Number)
Assert-Equal ($listed -join ',') '2,4' 'only USB sticks are listed, never an external drive with files'
$global:FakeOther = @{}

$console = (Get-ConsoleCode)
Assert-Equal ($console -match 'Get-Disk -ErrorAction Stop \| Where-Object \{ -not \(Get-UsbDiskProblem -Disk \$_\) \}') $true 'the Media tab lists disks through Get-UsbDiskProblem'
Assert-Equal ($console -match 'Import-Module \(Join-Path \$srcDir ''UsbDisk\.psm1''\)') $true 'the console imports UsbDisk.psm1'

$script = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($script -match 'Initialize-Disk') $false 'New-DeploymentMedia leaves initializing to Reset-UsbDisk'
Assert-Equal ($script -match '(?s)if \(\$Target -eq ''Usb''\) \{.*?Get-UsbTargetDisk -DiskNumber \$UsbDiskNumber -ExpectedUniqueId \$UsbDiskUniqueId.*?Complete-BuildStep ''check''') $true 'the disk identity is checked at the start of the build'
Assert-Equal ($script -match 'Reset-UsbDisk -DiskNumber \$UsbDiskNumber -ExpectedUniqueId \$UsbDiskUniqueId') $true 'the build verifies the same identity when it reaches the erase'
Assert-Equal ($console -match 'UsbDiskUniqueId.+\$disk\.UniqueId') $true 'the console passes the device ID from the confirmed selection'

# The local folder can sit on a mount point, so resolve the backing volume first.
function global:Get-Volume { param($FilePath) [pscustomobject]@{ Path = $FilePath } }
function global:Get-Partition { param($Volume) if ($Volume.Path) { [pscustomobject]@{ DiskNumber = 7 } } }
Assert-Throws { Assert-UsbInputPaths -DiskNumber 7 -Paths @($repo) } '*build inputs*Nothing was erased*' 'a stick cannot erase the source folder it is building from'
Assert-UsbInputPaths -DiskNumber 8 -Paths @($repo)

Complete-Tests 'All USB disk tests passed.'
