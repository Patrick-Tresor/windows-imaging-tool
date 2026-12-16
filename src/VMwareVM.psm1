# Helpers for capturing a VMware Workstation disk file (Capture-VMImage.ps1 -DiskPath) and for the console's
# capture wizard: the VMs Workstation knows, reading a .vmx for its disks, and finding the current disk of each
# snapshot chain when the .vmx cannot be read.

function Find-QemuImg {
    # qemu-img reads VMware disks, including the snapshot chain, and writes a VHD Windows can mount.
    $cmd = Get-Command qemu-img.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        $path = Join-Path $base 'qemu\qemu-img.exe'
        if (Test-Path -LiteralPath $path) { return $path }
    }
}

function Read-VmxSettings {
    # The key = "value" lines of a .vmx (or of Workstation's inventory.vmls and preferences.ini), keys lowercased.
    param([Parameter(Mandatory)][string]$Path)
    $settings = [ordered]@{}
    foreach ($line in Get-Content -LiteralPath $Path -ErrorAction Stop) {
        if ($line -match '^\s*([^#=\s][^=]*?)\s*=\s*"(.*)"\s*$') { $settings[$Matches[1].ToLowerInvariant()] = $Matches[2] }
    }
    $settings
}

function Test-VmxEncrypted {
    # True when the .vmx is encrypted (every VM with a virtual TPM), so its settings cannot be read.
    param([Parameter(Mandatory)][string]$VmxPath)
    $settings = Read-VmxSettings -Path $VmxPath
    $settings.Contains('encryption.keysafe') -or $settings.Contains('encryption.data')
}

function Get-VmxDiskPaths {
    # The virtual hard disks a .vmx uses, in controller order, as full paths. A snapshot moves a disk to its newest
    # delta file (Name-000001.vmdk), and the .vmx names that one. Returns $null when the .vmx is encrypted, as it is
    # for a VM with a virtual TPM; Get-VmdkLeafPaths finds the disks then.
    param([Parameter(Mandatory)][string]$VmxPath)
    if (Test-VmxEncrypted -VmxPath $VmxPath) { return $null }
    $settings = Read-VmxSettings -Path $VmxPath
    $folder = Split-Path -Parent ([IO.Path]::GetFullPath($VmxPath))
    $order = @{ nvme = 0; scsi = 1; sata = 2; ide = 3 }
    $disks = foreach ($key in $settings.Keys) {
        if ($key -notmatch '^((nvme|scsi|sata|ide)(\d+):(\d+))\.filename$') { continue }
        $dev = $Matches[1]; $bus = $order[$Matches[2]]; $controller = [int]$Matches[3]; $unit = [int]$Matches[4]
        $file = $settings[$key]
        if ($file -notmatch '\.vmdk$') { continue }
        if ($settings["$dev.present"] -ieq 'FALSE') { continue }
        if ($settings["$dev.devicetype"] -match 'cdrom') { continue }
        $path = if ([IO.Path]::IsPathRooted($file) -or $file -match '^(?:[a-z]:[\\/]|\\\\)') { $file } else { Join-Path $folder $file }
        [pscustomobject]@{ Path = $path; Bus = $bus; Controller = $controller; Unit = $unit }
    }
    @($disks | Sort-Object Bus, Controller, Unit | ForEach-Object { $_.Path })
}

function Get-VmdkDescriptor {
    # The descriptor text of a .vmdk, or $null for an extent file (-s001.vmdk, -flat.vmdk) that has none. A
    # "single file" disk keeps its descriptor inside the binary file near the start; a split disk has a small
    # text file. Either way it sits in the first 64 KB.
    param([Parameter(Mandatory)][string]$Path)
    # Shared read/write: another VM may be running from this folder, and its disks are open for writing.
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $buffer = New-Object byte[] 65536
        $read = $stream.Read($buffer, 0, $buffer.Length)
    }
    finally { $stream.Dispose() }
    $text = [Text.Encoding]::GetEncoding(28591).GetString($buffer, 0, $read)
    $start = $text.IndexOf('# Disk DescriptorFile')
    if ($start -lt 0) { return $null }
    $end = $text.IndexOf([char]0, $start)
    if ($end -lt 0) { $end = $text.Length }
    $descriptor = $text.Substring($start, $end - $start)
    if ($descriptor -match '(?im)^encoding\s*=\s*"([^"]+)"') {
        $encoding = [Text.Encoding]::GetEncoding($Matches[1], [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
        return $encoding.GetString($buffer, $start, $end - $start)
    }
    $descriptor
}

function Get-VmdkDescriptorPaths {
    # Every .vmdk in a VM folder that is a disk (has a descriptor), not an extent file.
    param([Parameter(Mandatory)][string]$Folder)
    @(Get-ChildItem -LiteralPath $Folder -Filter *.vmdk -File -ErrorAction Stop | Where-Object { Get-VmdkDescriptor -Path $_.FullName } | ForEach-Object { $_.FullName })
}

function Get-VmdkParentPath {
    # A linked clone can point outside its own folder. Only fall back to a sibling of the
    # same name for a stale absolute path in a VM that has been moved.
    param([string]$Path, [string]$Descriptor)
    if ($Descriptor -notmatch '(?m)^parentFileNameHint\s*=\s*"([^"]+)"') { return }
    $hint = $Matches[1]
    if ([IO.Path]::IsPathRooted($hint) -or $hint -match '^[a-z]:[\\/]') {
        if ([IO.File]::Exists($hint)) { return [IO.Path]::GetFullPath($hint) }
        $hint = Split-Path -Leaf $hint
    }
    [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $Path) $hint))
}

function Get-VmdkLeafPaths {
    # For the wizard's folder inventory only. Timestamps order the list for display.
    param([Parameter(Mandatory)][string]$Folder)
    $descriptors = @(Get-VmdkDescriptorPaths -Folder $Folder | ForEach-Object { Get-Item -LiteralPath $_ })
    $parents = @(foreach ($d in $descriptors) {
        Get-VmdkParentPath -Path $d.FullName -Descriptor (Get-VmdkDescriptor -Path $d.FullName)
    })
    @($descriptors | Where-Object { $parents -notcontains $_.FullName } | Sort-Object LastWriteTimeUtc, Name -Descending | ForEach-Object { $_.FullName })
}

function Resolve-VmdkCurrentDisk {
    # Prefer the configured disk. Modification times cannot identify the active branch.
    param([Parameter(Mandatory)][string]$Path)
    if ([IO.Path]::GetExtension($Path) -ine '.vmdk') { return $Path }
    $picked = [IO.Path]::GetFullPath($Path)
    $folder = Split-Path -Parent $picked
    $parentOf = @{}
    foreach ($d in Get-VmdkDescriptorPaths -Folder $folder) {
        $parentOf[$d] = Get-VmdkParentPath -Path $d -Descriptor (Get-VmdkDescriptor -Path $d)
    }
    if (-not $parentOf.ContainsKey($picked)) {
        throw "No disk descriptor in $picked. Select the disk's .vmdk descriptor, not a split extent."
    }
    # Walk downward from the picked disk to avoid unrelated disks or same-named
    # parents in other folders. An explicitly picked branch stays on that branch.
    $descendants = @{}
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($picked)
    while ($pending.Count) {
        $node = $pending.Pop()
        if ($descendants.ContainsKey($node)) { throw "Snapshot cycle at $node." }
        $children = @($parentOf.Keys | Where-Object { $parentOf[$_] -eq $node })
        $descendants[$node] = $children.Count
        foreach ($child in $children) { $pending.Push($child) }
    }
    $configured = @(foreach ($vmx in Get-ChildItem -LiteralPath $folder -Filter '*.vmx' -File -ErrorAction Stop) {
        foreach ($disk in Get-VmxDiskPaths -VmxPath $vmx.FullName) {
            if (-not $disk) { continue }
            $abs = [IO.Path]::GetFullPath($disk)
            if ($descendants.ContainsKey($abs)) { $abs }
        }
    })
    $choices = @($configured | Sort-Object -Unique)
    if (-not $choices) {
        $choices = @($descendants.Keys | Where-Object { $descendants[$_] -eq 0 })
    }
    if ($choices.Count -ne 1) {
        throw "Multiple snapshot branches for $picked. Select the active .vmdk explicitly in the capture wizard."
    }
    $choices[0]
}

function Get-VmdkExtentPaths {
    # The files that hold a disk's data: the extents its descriptor lists (-s001.vmdk, -flat.vmdk), or the file
    # itself for a single-file disk.
    param([Parameter(Mandatory)][string]$Path)
    $folder = Split-Path -Parent ([IO.Path]::GetFullPath($Path))
    $descriptor = Get-VmdkDescriptor -Path $Path
    $extents = @(if ($descriptor) {
        foreach ($m in [regex]::Matches($descriptor, '(?m)^\s*(RW|RDONLY)\s+\d+\s+\w+\s+"([^"]+)"')) {
            $file = $m.Groups[2].Value
            if ([IO.Path]::IsPathRooted($file)) { $file } else { [IO.Path]::Combine($folder, $file) }
        }
    })
    @(@($Path) + $extents | Select-Object -Unique)
}

function Get-VmdkChainFiles {
    # Validate the selected disk and each parent before conversion. The caller can pin
    # the path already resolved for lock checking to avoid resolving a different branch.
    param([Parameter(Mandatory)][string]$Path, [switch]$Resolved)
    $files = [Collections.Generic.List[string]]::new()
    $visited = @{}
    $disk = if ($Resolved) { $Path } else { Resolve-VmdkCurrentDisk -Path $Path }
    $expected = $null
    while ($disk) {
        if ($visited.ContainsKey($disk)) { throw "Snapshot cycle at $disk." }
        $visited[$disk] = $true
        if (-not [IO.File]::Exists($disk)) { throw "Missing snapshot disk: $disk." }
        $descriptor = Get-VmdkDescriptor -Path $disk
        if (-not $descriptor) { throw "Missing disk descriptor in $disk." }
        if ($expected -and ($descriptor -notmatch '(?im)^CID\s*=\s*([0-9a-f]{8})\s*$' -or $Matches[1] -ne $expected)) {
            throw "Snapshot parent CID mismatch in $disk. Check the parent disk before capturing."
        }
        foreach ($f in Get-VmdkExtentPaths -Path $disk) {
            if (-not [IO.File]::Exists($f)) { throw "Missing disk extent: $f." }
            if (-not $files.Contains($f)) { $files.Add($f) }
        }
        $parent = Get-VmdkParentPath -Path $disk -Descriptor $descriptor
        $ids = [regex]::Matches($descriptor, '(?im)^\s*parentCID\s*=\s*([^\r\n]*)')
        $expected = $null
        if ($ids.Count) {
            $id = $ids[0].Groups[1].Value.Trim()
            if ($ids.Count -ne 1 -or $id -notmatch '^[0-9a-f]{8}$') { throw "Invalid parentCID in $disk." }
            if ($id -ne 'ffffffff') { $expected = $id }
        }
        if ($expected -and -not $parent) { throw "Missing parentFileNameHint in $disk." }
        if ($parent -and -not $expected) { throw "Missing or inconsistent parentCID in $disk." }
        $disk = $parent
    }
    @($files)
}

function Get-VMDiskFilesInUse {
    # Check only the exact disk being captured and its extents. A linked clone can
    # legitimately hold a parent open for reading. VMware also leaves .lck folders behind.
    param([Parameter(Mandatory)][string]$DiskPath, [switch]$Resolved)
    if (-not [IO.File]::Exists($DiskPath)) { return @() }
    $full = [IO.Path]::GetFullPath($DiskPath)
    $files = @($full)
    if ([IO.Path]::GetExtension($full) -ieq '.vmdk') {
        if (-not $Resolved) { $full = Resolve-VmdkCurrentDisk -Path $full }
        $files = Get-VmdkExtentPaths -Path $full
    }
    @(foreach ($f in $files) {
        if ([IO.File]::Exists($f) -and (Test-FileHeldOpen -Path $f)) { $f }
    })
}

function Test-VMDiskInUse {
    # True when a running VM still has the disk the capture reads open: reading it then gives a half-written copy.
    param([Parameter(Mandatory)][string]$DiskPath)
    @(Get-VMDiskFilesInUse -DiskPath $DiskPath).Count -gt 0
}

function Test-FileHeldOpen {
    # True when another process has the file open, so it cannot be opened here with no sharing.
    param([Parameter(Mandatory)][string]$Path)
    try {
        $s = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $s.Dispose()
        $false
    } catch [IO.FileNotFoundException] {
        $false
    } catch [IO.DirectoryNotFoundException] {
        $false
    } catch [UnauthorizedAccessException] {
        # No right to read it is not a lock; the capture reports its own error.
        $false
    } catch {
        $true
    }
}

function Get-VMwareInventory {
    # The .vmx files VMware Workstation lists in its library (inventory.vmls) and recent VMs (preferences.ini),
    # that still exist. $AppData is %APPDATA%\VMware.
    param([string]$AppData = (Join-Path $env:APPDATA 'VMware'))
    $paths = foreach ($file in 'inventory.vmls', 'preferences.ini') {
        $path = Join-Path $AppData $file
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $settings = Read-VmxSettings -Path $path
        foreach ($key in $settings.Keys) {
            if ($key -match '^(vmlist\d+\.config|pref\.mruvm\d+\.filename)$' -and $settings[$key] -match '\.vmx$') { $settings[$key] }
        }
    }
    $unique = [Collections.Generic.List[string]]::new()
    foreach ($p in $paths) {
        if ((Test-Path -LiteralPath $p) -and -not @($unique | Where-Object { $_ -ieq $p }).Count) { $unique.Add($p) }
    }
    @($unique)
}

Export-ModuleMember -Function Find-QemuImg, Test-VmxEncrypted, Read-VmxSettings, Get-VmxDiskPaths, Get-VmdkDescriptor, Get-VmdkDescriptorPaths,
    Get-VmdkLeafPaths, Resolve-VmdkCurrentDisk, Get-VmdkExtentPaths, Get-VmdkChainFiles, Get-VMDiskFilesInUse, Test-VMDiskInUse, Get-VMwareInventory
