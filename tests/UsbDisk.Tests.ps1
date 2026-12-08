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
function global:Get-Disk { param([int]$Number) [pscustomobject]($global:FakeDisk.Clone()) }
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

function Reset-Fake([hashtable]$Changes) {
    $global:FakeDisk = @{ Number = 2; UniqueId = 'selected-stick'; FriendlyName = 'SanDisk Ultra'; BusType = 'USB'; Size = 32GB; PartitionStyle = 'MBR'; Partitions = 2
        IsBoot = $false; IsSystem = $false; IsOffline = $false; IsReadOnly = $false }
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
Reset-Fake @{ UniqueId = '' }
Assert-Throws { Reset-UsbDisk -DiskNumber 2 } '*no device ID*' 'a disk without a verifiable identity is refused'
Assert-Equal $global:FakeCalls.Count 0 'a disk without an ID gets no writes'

# Only USB sticks under 150 GB: a big external USB drive is never erased, even when its number is typed by hand.
Reset-Fake @{ Size = 150GB; FriendlyName = 'WD Elements' }
Assert-Equal (Get-Error { Reset-UsbDisk -DiskNumber 2 }) 'Disk 2 is 150 GB, too big for a USB stick (150 GB or more). Not erased.' 'a 150 GB USB drive is refused'
Assert-Equal $global:FakeCalls.Count 0 'nothing is erased on the big USB drive'
Reset-Fake @{ Size = 2000GB }
Assert-Equal ((Get-Error { Get-UsbStickVolumes -DiskNumber 2 }) -like '*too big*Not erased.') $true 'a big USB drive is not updated in place either'
Reset-Fake @{ Size = 0 }
Assert-Equal ((Get-Error { Get-UsbTargetDisk -DiskNumber 2 }) -like '*no media*') $true 'a card reader with no card is refused'
Reset-Fake @{ Size = 149GB }
Assert-Equal (Get-UsbTargetDisk -DiskNumber 2).Number 2 'a 149 GB USB stick is accepted'

$out = & { Reset-Fake @{ Size = 1000GB }; try { Get-UsbTargetDisk -DiskNumber 2 } catch { } } 6>&1 | Out-String
Assert-Equal ($out -match 'disk 2.*SanDisk Ultra.*USB,\s*1[\s,.]*000[.,]0 GB.*too big') $true 'the details of a refused disk go to the log'

# What the Media tab lists (Get-UsbDiskChoices keeps the disks with no problem).
$disks = @(
    [pscustomobject]@{ Number = 0; BusType = 'NVMe'; Size = 512GB; IsBoot = $true; IsSystem = $true }
    [pscustomobject]@{ Number = 1; BusType = 'SATA'; Size = 100GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 2; BusType = 'USB'; UniqueId = 'stick-2'; Size = 58GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 3; BusType = 'USB'; Size = 1863GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 4; BusType = 'USB'; UniqueId = 'stick-4'; Size = 119GB; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 5; BusType = 'USB'; Size = 0; IsBoot = $false; IsSystem = $false }
    [pscustomobject]@{ Number = 6; BusType = 'USB'; Size = 64GB; IsBoot = $true; IsSystem = $false }
)
$listed = @($disks | Where-Object { -not (Get-UsbDiskProblem -Disk $_) } | ForEach-Object Number)
Assert-Equal ($listed -join ',') '2,4' 'only USB sticks under 150 GB with media are listed'

$console = (Get-ConsoleCode)
Assert-Equal ($console -match 'Get-Disk -ErrorAction Stop \| Where-Object \{ -not \(Get-UsbDiskProblem -Disk \$_\) \}') $true 'the Media tab lists disks through Get-UsbDiskProblem'
Assert-Equal ($console -match 'Import-Module \(Join-Path \$srcDir ''UsbDisk\.psm1''\)') $true 'the console imports UsbDisk.psm1'

$script = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($script -match 'Initialize-Disk') $false 'New-DeploymentMedia leaves initializing to Reset-UsbDisk'
Assert-Equal ($script -match '(?s)if \(\$Target -eq ''Usb''\) \{.*?Get-UsbTargetDisk -DiskNumber \$UsbDiskNumber -ExpectedUniqueId \$UsbDiskUniqueId.*?Complete-BuildStep ''check''') $true 'the disk identity is checked at the start of the build'
Assert-Equal ($script -match 'Reset-UsbDisk -DiskNumber \$UsbDiskNumber -ExpectedUniqueId \$UsbDiskUniqueId') $true 'the build verifies the same identity when it reaches the erase'
Assert-Equal ($console -match 'UsbDiskUniqueId.+\$disk\.UniqueId') $true 'the console passes the device ID from the confirmed selection'

Complete-Tests 'All USB disk tests passed.'
