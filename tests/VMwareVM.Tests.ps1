# Plain-PowerShell tests for the VMware disk file capture helpers: reading a .vmx for its disks, finding the current
# disk of a snapshot chain, and Workstation's VM list. VMware, the VM and qemu-img are not needed. Run: pwsh -File tests/VMwareVM.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/VMwareVM.psm1') -Force
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("vmware-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $vmx = Join-Path $root 'Staff.vmx'

    # .vmx disks: a snapshot points the .vmx at the newest delta file.
    Set-Content -LiteralPath $vmx -Encoding ASCII -Value @(
        '.encoding = "UTF-8"',
        'displayName = "Staff"',
        'sata0:1.present = "TRUE"',
        'sata0:1.deviceType = "cdrom-image"',
        'sata0:1.fileName = "C:\ISO\Win11.iso"',
        'scsi0:0.present = "FALSE"',
        'scsi0:0.fileName = "Old.vmdk"',
        'sata0:0.present = "TRUE"',
        'sata0:0.fileName = "D:\Data\Data.vmdk"',
        'nvme0:0.present = "TRUE"',
        'nvme0:0.fileName = "Staff-000001.vmdk"')
    $disks = @(Get-VmxDiskPaths -VmxPath $vmx)
    Assert-Equal $disks.Count 2 'removed disks and CD drives are skipped'
    Assert-Equal $disks[0] (Join-Path $root 'Staff-000001.vmdk') 'the NVMe boot disk comes first, relative to the .vmx folder'
    Assert-Equal $disks[1] 'D:\Data\Data.vmdk' 'an absolute disk path is kept'

    $encrypted = Join-Path $root 'Encrypted.vmx'
    Set-Content -LiteralPath $encrypted -Encoding ASCII -Value @('.encoding = "UTF-8"', 'encryption.keySafe = "vmware:key/list/(pair/(phrase/abc))"', 'encryption.data = "AAAA"')
    Assert-Equal ($null -eq (Get-VmxDiskPaths -VmxPath $encrypted)) $true 'an encrypted .vmx cannot be read for its disks'
    Assert-Equal (Test-VmxEncrypted -VmxPath $encrypted) $true 'an encrypted .vmx is recognized'
    Assert-Equal (Test-VmxEncrypted -VmxPath $vmx) $false 'a plain .vmx is not encrypted'

    # Snapshot chains: Staff.vmdk (split disk: text descriptor + extent) <- Staff-000001.vmdk (single file, descriptor
    # inside) <- Staff-000002.vmdk (text descriptor naming its parent by full path).
    $chain = Join-Path $root 'chain'
    New-Item -ItemType Directory -Path $chain | Out-Null
    Set-Content -LiteralPath (Join-Path $chain 'Staff.vmdk') -Encoding ASCII -Value @(
        '# Disk DescriptorFile', 'version=1', 'CID=11111111', 'parentCID=ffffffff', 'createType="twoGbMaxExtentSparse"',
        'RW 8323072 SPARSE "Staff-s001.vmdk"')
    [IO.File]::WriteAllBytes((Join-Path $chain 'Staff-s001.vmdk'), [byte[]](@(0x4B, 0x44, 0x4D, 0x56) + @(0) * 2048))
    $header = [byte[]](@(0x4B, 0x44, 0x4D, 0x56) + @(0) * 508)
    $embedded = [Text.Encoding]::ASCII.GetBytes("# Disk DescriptorFile`nversion=1`nCID=22222222`nparentCID=11111111`ncreateType=`"monolithicSparse`"`nparentFileNameHint=`"Staff.vmdk`"`n")
    [IO.File]::WriteAllBytes((Join-Path $chain 'Staff-000001.vmdk'), [byte[]]($header + $embedded + @(0) * 4096))
    Set-Content -LiteralPath (Join-Path $chain 'Staff-000002.vmdk') -Encoding ASCII -Value @(
        '# Disk DescriptorFile', 'version=1', 'CID=33333333', 'parentCID=22222222', 'createType="twoGbMaxExtentSparse"',
        'parentFileNameHint="D:\VMs\Staff\Staff-000001.vmdk"', 'RW 8323072 SPARSE "Staff-000002-s001.vmdk"')

    $desc = Get-VmdkDescriptor -Path (Join-Path $chain 'Staff-000001.vmdk')
    Assert-Equal ($desc -match 'parentFileNameHint="Staff.vmdk"') $true 'a descriptor inside a single-file disk is read'
    Assert-Equal ($desc.Contains([string][char]0)) $false 'the descriptor stops at the padding after it'
    Assert-Equal ($null -eq (Get-VmdkDescriptor -Path (Join-Path $chain 'Staff-s001.vmdk'))) $true 'an extent file has no descriptor'
    $leaves = @(Get-VmdkLeafPaths -Folder $chain)
    Assert-Equal $leaves.Count 1 'one disk with two snapshots has one current disk'
    Assert-Equal (Split-Path -Leaf $leaves[0]) 'Staff-000002.vmdk' 'the newest delta is the current disk'
    Assert-Equal @(Get-VmdkDescriptorPaths -Folder $chain).Count 3 'every disk with a descriptor is listed, extent files are not'

    # A delta left behind by an interrupted snapshot operation is a leaf too; the disk written last comes first.
    $orphan = Join-Path $chain 'Staff-000003.vmdk'
    Set-Content -LiteralPath $orphan -Encoding ASCII -Value @('# Disk DescriptorFile', 'version=1', 'parentCID=11111111', 'parentFileNameHint="Staff.vmdk"')
    (Get-Item -LiteralPath $orphan).LastWriteTime = (Get-Date).AddDays(-1)
    (Get-Item -LiteralPath (Join-Path $chain 'Staff-000002.vmdk')).LastWriteTime = Get-Date
    $leaves = @(Get-VmdkLeafPaths -Folder $chain)
    Assert-Equal $leaves.Count 2 'a leftover delta is also a leaf'
    Assert-Equal (Split-Path -Leaf $leaves[0]) 'Staff-000002.vmdk' 'the disk written last comes first, not the first by name'

    # Pick the configured branch even if a different branch was written more recently.
    $current = { param($n) Split-Path -Leaf (Resolve-VmdkCurrentDisk -Path (Join-Path $chain $n)) }
    Assert-Throws { & $current 'Staff.vmdk' } '*Multiple snapshot branches*' 'no timestamp guess for an ambiguous base'
    $config = Join-Path $chain 'Staff.vmx'
    Set-Content -LiteralPath $config -Encoding ASCII -Value 'scsi0:0.fileName = "Staff-000003.vmdk"'
    Assert-Equal (& $current 'Staff.vmdk') 'Staff-000003.vmdk' 'VMX selects the older branch'
    Set-Content -LiteralPath $config -Encoding ASCII -Value 'scsi0:0.fileName = "Staff-000002.vmdk"'
    Assert-Equal (& $current 'Staff.vmdk') 'Staff-000002.vmdk' 'the base disk resolves to the newest delta on top of it'
    Assert-Equal (& $current 'Staff-000001.vmdk') 'Staff-000002.vmdk' 'a middle delta resolves to the newest delta on top of it'
    Assert-Equal (& $current 'Staff-000002.vmdk') 'Staff-000002.vmdk' 'the current disk stays itself'
    Assert-Equal (& $current 'Staff-000003.vmdk') 'Staff-000003.vmdk' 'a leaf of another chain stays itself'
    Assert-Equal (Resolve-VmdkCurrentDisk -Path 'D:\VMs\a.vhdx') 'D:\VMs\a.vhdx' 'other formats are not resolved'

    $secondConfig = Join-Path $chain 'Second.vmx'
    Set-Content -LiteralPath $secondConfig -Encoding ASCII -Value 'scsi0:0.fileName = "Staff-000003.vmdk"'
    Assert-Throws { & $current 'Staff.vmdk' } '*Multiple snapshot branches*' 'two VMX files on different branches require a specific choice'
    Assert-Equal (& $current 'Staff-000003.vmdk') 'Staff-000003.vmdk' 'explicitly picking a leaf resolves the conflict'
    Set-Content -LiteralPath $secondConfig -Encoding ASCII -Value 'scsi0:0.fileName = "Other.vmdk"'
    Assert-Equal (& $current 'Staff.vmdk') 'Staff-000002.vmdk' 'a different VMX in the same folder does not affect selection'

    # The files of the disk a capture reads: the newest delta, its parents and every extent; not other VMs' disks.
    $extent = Join-Path $chain 'Staff-000002-s001.vmdk'
    Assert-Throws { Get-VmdkChainFiles -Path (Join-Path $chain 'Staff.vmdk') } '*Missing disk extent*' 'a missing extent blocks capture'
    [IO.File]::WriteAllBytes($extent, [byte[]](1..64))
    $names = @(Get-VmdkChainFiles -Path (Join-Path $chain 'Staff.vmdk') | ForEach-Object { Split-Path -Leaf $_ }) -join ','
    Assert-Equal $names 'Staff-000002.vmdk,Staff-000002-s001.vmdk,Staff-000001.vmdk,Staff.vmdk,Staff-s001.vmdk' 'the chain is the newest delta back to the base, with extents'
    Assert-Equal (@(Get-VmdkExtentPaths -Path (Join-Path $chain 'Staff-000001.vmdk')).Count) 1 'a single-file disk is its own extent'

    # In use only while a running VM holds this VM's current disk open, whatever lock folders VMware left.
    $staff = Join-Path $chain 'Staff.vmdk'
    Assert-Equal (Test-VMDiskInUse -DiskPath $staff) $false 'a disk nobody has open is not in use'
    New-Item -ItemType Directory -Path (Join-Path $chain 'Staff.vmx.lck') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $chain 'Staff-000002.vmdk.lck') | Out-Null
    Assert-Equal (Test-VMDiskInUse -DiskPath $staff) $false 'lock folders left by a crash or forced close do not block the capture'
    $held = [IO.File]::Open($extent, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
    try {
        Assert-Equal (Test-VMDiskInUse -DiskPath $staff) $true 'the current disk held open for writing means this VM runs'
        Assert-Equal (Split-Path -Leaf @(Get-VMDiskFilesInUse -DiskPath $staff)[0]) 'Staff-000002-s001.vmdk' 'the open file is named'
        Assert-Equal ((Get-VmdkDescriptor -Path (Join-Path $chain 'Staff-000002.vmdk')) -match 'CID=33333333') $true 'a running disk''s descriptor can still be read'
    } finally { $held.Dispose() }
    $parentHeld = [IO.File]::Open((Join-Path $chain 'Staff-s001.vmdk'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        Assert-Equal (Test-VMDiskInUse -DiskPath $staff) $false 'a linked clone reading the base disk does not block the capture'
    } finally { $parentHeld.Dispose() }
    $otherVm = Join-Path $chain 'Other.vmdk'
    [IO.File]::WriteAllBytes($otherVm, [byte[]](@(0x4B, 0x44, 0x4D, 0x56) + @(0) * 64))
    $otherHeld = [IO.File]::Open($otherVm, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
    try {
        Assert-Equal (Test-VMDiskInUse -DiskPath $staff) $false 'another VM running from the same folder does not block the capture'
    } finally { $otherHeld.Dispose() }
    Remove-Item -LiteralPath $otherVm, (Join-Path $chain 'Staff.vmx.lck'), (Join-Path $chain 'Staff-000002.vmdk.lck') -Recurse -Force

    $broken = Join-Path $chain 'Bad.vmdk'
    Set-Content -LiteralPath $broken -Encoding ASCII -Value @('# Disk DescriptorFile', 'parentCID=11111111', 'parentFileNameHint="Missing.vmdk"')
    Assert-Throws { Get-VmdkChainFiles -Path $broken } '*Missing snapshot disk*' 'a missing parent blocks capture'
    Set-Content -LiteralPath $broken -Encoding ASCII -Value @('# Disk DescriptorFile', 'parentCID=garbage', 'parentFileNameHint="Staff.vmdk"')
    Assert-Throws { Get-VmdkChainFiles -Path $broken } '*Invalid parentCID*' 'malformed parent ID cannot disable the chain check'
    [IO.File]::WriteAllText($broken, (@('# Disk DescriptorFile','encoding="UTF-8"','RW 1 FLAT "café-flat.vmdk" 0') -join [char]10))
    Assert-Equal ((Get-VmdkDescriptor -Path $broken) -match 'café-flat') $true 'honor the declared descriptor encoding'
    Set-Content -LiteralPath $broken -Encoding ASCII -Value @('# Disk DescriptorFile', 'parentCID=11223344', 'parentFileNameHint="Staff.vmdk"')
    Assert-Throws { Get-VmdkChainFiles -Path $broken } '*CID mismatch*' 'a mismatched parent blocks capture'
    Set-Content -LiteralPath (Join-Path $chain 'NoId.vmdk') -Encoding ASCII -Value '# Disk DescriptorFile'
    Set-Content -LiteralPath $broken -Encoding ASCII -Value @('# Disk DescriptorFile', 'parentCID=11223344', 'parentFileNameHint="NoId.vmdk"')
    Assert-Throws { Get-VmdkChainFiles -Path $broken } '*CID mismatch*' 'a missing required parent CID blocks capture'
    Set-Content -LiteralPath $broken -Encoding ASCII -Value @('# Disk DescriptorFile', 'parentFileNameHint="Bad.vmdk"')
    Assert-Throws { Resolve-VmdkCurrentDisk -Path $broken } '*Snapshot cycle*' 'a circular parent chain cannot be captured'
    Assert-Equal (& $current 'Staff.vmdk') 'Staff-000002.vmdk' 'an unrelated cycle is ignored'
    # Workstation's library and recent VMs.
    $appData = Join-Path $root 'AppData'
    New-Item -ItemType Directory -Path $appData | Out-Null
    $other = Join-Path $root 'Other.vmx'
    Set-Content -LiteralPath $other -Value 'displayName = "Other"'
    Set-Content -LiteralPath (Join-Path $appData 'inventory.vmls') -Encoding ASCII -Value @(
        '.encoding = "UTF-8"', "vmlist1.config = `"$vmx`"", 'vmlist1.DisplayName = "Staff"', 'vmlist2.config = "Z:\Gone\Gone.vmx"', 'vmlist3.config = "folder1"')
    Set-Content -LiteralPath (Join-Path $appData 'preferences.ini') -Encoding ASCII -Value @(
        "pref.mruVM0.filename = `"$($vmx.ToUpperInvariant())`"", "pref.mruVM1.filename = `"$other`"")
    $inventory = @(Get-VMwareInventory -AppData $appData)
    Assert-Equal $inventory.Count 2 'the library and recent VMs are listed once each, without missing files'
    Assert-Equal $inventory[0] $vmx 'the library comes first'
    Assert-Equal $inventory[1] $other 'a recent VM outside the library is listed'
    Assert-Equal @(Get-VMwareInventory -AppData (Join-Path $root 'none')).Count 0 'no Workstation settings, no VMs'

    # The console's command line for a VMware capture.
    $dc = Get-VMCaptureArguments -ScriptPath 'C:\Imaging Tool\src\Capture-VMImage.ps1' -ContentRoot 'D:\Deploy' -DiskPath 'C:\VMs\Staff\Staff-000002.vmdk' -Name 'Win11-Staff'
    $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($dc[-1]))
    Assert-Equal $decoded "& 'C:\Imaging Tool\src\Capture-VMImage.ps1' -DiskPath 'C:\VMs\Staff\Staff-000002.vmdk' -Name 'Win11-Staff' -ContentRoot 'D:\Deploy' -Compression max" 'disk file capture command passes the disk path'

    # Prepare-Reference.ps1 goes to the content root's Tools folder; the old capture agent no longer does.
    $content = Join-Path $root 'content'
    Update-ContentTools -ContentRoot $content
    Assert-Equal (Test-Path (Join-Path $content 'Tools/Prepare-Reference.ps1')) $true 'Prepare-Reference.ps1 is copied to Tools'
    Assert-Equal (Test-Path (Join-Path $content 'Tools/VMwareCaptureAgent.ps1')) $false 'the capture agent is not copied'
}
finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All VMware capture tests passed.'
