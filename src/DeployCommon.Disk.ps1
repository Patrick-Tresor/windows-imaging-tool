# Part of DeployCommon.psm1: the image file and the disks: hardware check, image check, diskpart, VM disks and erasing
# a PC. Dot-sourced into the module, so it shares its scope; its functions are exported there. Runs in WinPE
# (PowerShell 5.1).

function Get-DeployHardwareCheck {
    <#
    .SYNOPSIS
        Before anything is erased: Stop when the target disk can't hold the image (its applied
        size, the boot and recovery partitions and room for Windows to start), Warnings when the disk leaves little
        room or the PC has less than 4 GB of memory. A size that is 0 or unknown is not checked. No TPM or other
        Windows 11 check: Windows goes on any PC.
    #>
    param([int64]$DiskBytes, [int64]$ImageBytes, [int64]$RamBytes)
    $gb = { param([int64]$b) '{0:N0} GB' -f [Math]::Ceiling($b / 1GB) }
    $partitions = [int64]1.5GB   # EFI 260 MB, MSR 16 MB, Recovery 1 GB, rounded up
    $stop = $null; $warnings = @(); $needed = 0
    if ($DiskBytes -gt 0 -and $ImageBytes -gt 0) {
        $needed = $ImageBytes + $partitions + [int64]4GB
        if ($DiskBytes -lt $needed) {
            $stop = "The disk is $(& $gb $DiskBytes) but this image needs at least $(& $gb $needed). Nothing was erased: use a bigger disk or a smaller image."
        } elseif ($DiskBytes -lt $ImageBytes + $partitions + [int64]20GB) {
            $warnings += "The disk ($(& $gb $DiskBytes)) leaves less than 20 GB free after the image ($(& $gb $ImageBytes)): updates and apps may fill it."
        }
    }
    if ($RamBytes -gt 0 -and $RamBytes -lt [int64]3.5GB) {
        # 3.5: a "4 GB" PC reports a little less (memory the firmware and graphics keep).
        $warnings += "This PC has $('{0:N1}' -f ($RamBytes / 1GB)) GB of memory: Windows is slow with less than 4 GB."
    }
    $space = if ($needed) { "disk $(& $gb $DiskBytes), image $(& $gb $ImageBytes), minimum $(& $gb $needed)" }
             else { 'image size unknown, capacity not checked' }
    $memory = if ($RamBytes -gt 0) { '{0:N1} GB' -f ($RamBytes / 1GB) } else { 'unknown' }
    [pscustomobject]@{ Stop = $stop; Warnings = @($warnings); Summary = "$space, RAM $memory" }
}

function Get-ImageAppliedSize {
    # A plan can show an unknown size. Before diskpart, require a verified edition.
    param([Parameter(Mandatory)][string]$ImagePath, [int]$Index = 1, [switch]$VerifyIndex)
    try {
        if (-not (Get-Command Get-WindowsImage -ErrorAction SilentlyContinue)) {
            throw 'Get-WindowsImage is unavailable. Rebuild the boot media with WinPE-DismCmdlets.'
        }
        $edition = Get-WindowsImage -ImagePath $ImagePath -Index $Index -ErrorAction Stop
        if (-not $edition -or $edition.ImageIndex -ne $Index) { throw "Index $Index was not found." }
        [int64]$edition.ImageSize
    } catch {
        if ($VerifyIndex) { throw "Cannot verify index $Index in $ImagePath. Nothing was erased. $($_.Exception.Message)" }
        [int64]0
    }
}

function Test-ImageFile {
    <#
    .SYNOPSIS
        Checks a .wim or .esd before a disk is erased for it, in a few seconds whatever its size:
        the WIM header (MSWIM, one part, enough editions for -Index), every resource it names (lookup table, XML,
        boot metadata, integrity table) inside the file, so a copy cut short is caught, and, when the image has an
        integrity table (captures and exports here use /CheckIntegrity), the SHA-1 of its first, middle and last chunk
        (-Samples). A full check would read the whole image, which takes minutes from a stick or share.
    .OUTPUTS
        Ok, Problem (one short line), Checked (what was checked, for the log).
    #>
    param([Parameter(Mandatory)][string]$Path, [int]$Index = 1, [int]$Samples = 3)
    $fail = { param($Why) [pscustomobject]@{ Ok = $false; Problem = $Why; Checked = '' } }
    if (-not [IO.File]::Exists($Path)) { return & $fail 'the image file is missing' }
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $length = $stream.Length
        if ($length -lt 208) { return & $fail 'the image file is too short to be a WIM (incomplete copy?)' }
        $reader = New-Object IO.BinaryReader($stream)
        $header = $reader.ReadBytes(208)
        if ([Text.Encoding]::ASCII.GetString($header, 0, 5) -ne 'MSWIM' -or $header[5] -ne 0) { return & $fail 'the image file is not a WIM or ESD (bad header)' }
        if ([BitConverter]::ToUInt32($header, 8) -ne 208) { return & $fail 'the image header has an unknown size' }
        $totalParts = [BitConverter]::ToUInt16($header, 42)
        if ($totalParts -ne 1) { return & $fail "the image is split into $totalParts parts" }
        $count = [BitConverter]::ToUInt32($header, 44)
        if ($Index -lt 1 -or $Index -gt $count) { return & $fail "the image has $count edition(s), not index $Index" }
        # Resource headers: 7-byte size, 1 flag byte, 8-byte offset, 8-byte original size.
        $resource = {
            param($At)
            $sizeBytes = New-Object byte[] 8
            [Array]::Copy($header, $At, $sizeBytes, 0, 7)   # the 8th byte is the flags
            [pscustomobject]@{ Size = [BitConverter]::ToInt64($sizeBytes, 0); Offset = [BitConverter]::ToInt64($header, $At + 8) }
        }
        $named = [ordered]@{ 'lookup table' = (& $resource 48); 'XML data' = (& $resource 72); 'boot metadata' = (& $resource 96); 'integrity table' = (& $resource 124) }
        foreach ($k in $named.Keys) {
            $r = $named[$k]
            if ($r.Size -le 0) { continue }
            if ($r.Offset -lt 208 -or $r.Offset + $r.Size -gt $length) { return & $fail "the image file is incomplete: its $k is past the end of the file (copy cut short?)" }
        }
        if ($named['lookup table'].Size -le 0 -or $named['XML data'].Size -le 0) { return & $fail 'the image file has no lookup table or XML data (incomplete capture?)' }
        $checked = "header, $count edition(s), $('{0:N1}' -f ($length / 1GB)) GB"
        $table = $named['integrity table']
        if ($table.Size -lt 12) { return [pscustomobject]@{ Ok = $true; Problem = ''; Checked = "$checked; no integrity table, chunk hashes not checked" } }
        [void]$stream.Seek($table.Offset, [IO.SeekOrigin]::Begin)
        $tableBytes = $reader.ReadBytes([int][Math]::Min($table.Size, 64MB))
        $entries = [BitConverter]::ToUInt32($tableBytes, 4)
        $chunk = [BitConverter]::ToUInt32($tableBytes, 8)
        # The integrity table covers the file from the end of the header to the end of the lookup table.
        $covered = $named['lookup table'].Offset + $named['lookup table'].Size - 208
        if ($chunk -le 0 -or $entries -le 0 -or 12 + 20 * [int64]$entries -gt $tableBytes.Length -or [Math]::Ceiling($covered / $chunk) -ne $entries) {
            return & $fail 'the image integrity table does not match the file (damaged or incomplete image)'
        }
        $picks = @(0, [int][Math]::Floor(($entries - 1) / 2), ($entries - 1)) | Select-Object -Unique | Select-Object -First ([Math]::Max(1, $Samples))
        $sha = [Security.Cryptography.SHA1]::Create()
        try {
            foreach ($i in $picks) {
                $start = 208 + [int64]$i * $chunk
                $size = [int][Math]::Min([int64]$chunk, $covered - [int64]$i * $chunk)
                [void]$stream.Seek($start, [IO.SeekOrigin]::Begin)
                $data = $reader.ReadBytes($size)
                if ($data.Length -ne $size) { return & $fail 'the image file is incomplete (copy cut short?)' }
                $actual = $sha.ComputeHash($data)
                $expected = New-Object byte[] 20
                [Array]::Copy($tableBytes, 12 + 20 * $i, $expected, 0, 20)
                if ([BitConverter]::ToString($actual) -ne [BitConverter]::ToString($expected)) {
                    return & $fail "the image file is damaged: chunk $($i + 1) of $entries does not match its checksum"
                }
            }
        } finally { $sha.Dispose() }
        [pscustomobject]@{ Ok = $true; Problem = ''; Checked = "$checked; checksums of $($picks.Count) of $entries chunks match" }
    } catch {
        & $fail "the image file can't be read: $($_.Exception.Message)"
    } finally { if ($stream) { $stream.Dispose() } }
}

function New-DiskpartScript {
    # Wipes the disk and creates Microsoft's recommended UEFI layout: GPT with EFI (S:), MSR, Windows (W:), Recovery.
    param([Parameter(Mandatory)][int]$DiskNumber)
    @"
select disk $DiskNumber
clean
convert gpt
create partition efi size=260
format quick fs=fat32 label="System"
assign letter=S
create partition msr size=16
create partition primary
shrink minimum=1024
format quick fs=ntfs label="Windows"
assign letter=W
create partition primary
format quick fs=ntfs label="Recovery"
set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"
gpt attributes=0x8000000000000001
exit
"@
}

function Get-DiskConversionCommand {
    # The command that converts a VMware disk (VMDK) to a VHD Windows can mount, with qemu-img, or $null when it is a
    # VHD or VHDX already. Other disk formats are refused.
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath,
        [string]$QemuImg
    )
    $ext = [IO.Path]::GetExtension($SourcePath).ToLowerInvariant()
    if ($ext -in '.vhd', '.vhdx') { return $null }
    if ($ext -ne '.vmdk') { throw "$(Split-Path $SourcePath -Leaf) is not a VMDK, VHD or VHDX disk: only those are captured." }
    if ($QemuImg) { return @{ FilePath = $QemuImg; ArgumentList = @('convert', '-p', '-O', 'vpc', $SourcePath, $DestinationPath) } }
    throw "Cannot convert $(Split-Path $SourcePath -Leaf) to VHD: install qemu-img (QEMU for Windows)."
}

function Get-OfflineImageState {
    # What sysprep left in an offline Windows at $Root: ImageState from Windows\Setup\State\State.ini ($null when the
    # file is missing), whether that means generalized, and the last SYSPRP error line in the sysprep Panther log.
    # IMAGE_STATE_COMPLETE means sysprep never ran or failed; IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE means it finished.
    # .NET calls, not Join-Path/Test-Path/Select-String: in WinPE a volume can have no PowerShell drive.
    param([Parameter(Mandatory)][string]$Root)
    $sep = [IO.Path]::DirectorySeparatorChar
    $state = $null
    $ini = [IO.Path]::Combine($Root, ('Windows\Setup\State\State.ini' -replace '\\', $sep))
    if ([IO.File]::Exists($ini)) {
        $m = @([IO.File]::ReadAllLines($ini) | Where-Object { $_ -match '^\s*ImageState\s*=\s*(\S+)' } | Select-Object -First 1)
        $state = if ($m -and $m[0] -match '^\s*ImageState\s*=\s*(\S+)') { $Matches[1] } else { '' }
    }
    $lastError = $null
    $errLog = [IO.Path]::Combine($Root, ('Windows\System32\Sysprep\Panther\setuperr.log' -replace '\\', $sep))
    if ([IO.File]::Exists($errLog)) {
        $lastError = [IO.File]::ReadAllLines($errLog) | Where-Object { $_ -match '\bSYSPRP\b' } | Select-Object -Last 1 | ForEach-Object { $_.Trim() }
    }
    [pscustomobject]@{
        Root        = $Root
        ImageState  = $state
        Generalized = ($null -eq $state) -or ($state -eq 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE')
        LastError   = $lastError
    }
}

#region Erase a retired PC

function Get-EraseScript {
    # diskpart: clean all writes zeros over every sector of the disk (partitions, data, old BitLocker volumes).
    param([Parameter(Mandatory)][int]$DiskNumber)
    "select disk $DiskNumber`r`nonline disk noerr`r`nattributes disk clear readonly noerr`r`nclean all`r`n"
}

function Invoke-DiskErase {
    <#
    .SYNOPSIS
        WinPE's Erase this PC (before a PC is given away or recycled): every internal disk in
        -Disks, one after the other, with diskpart clean all. -OnProgress { param($Index, $Disk, $Elapsed) } every
        few seconds; -Runner { param($ScriptPath) } runs diskpart and returns its exit code (tests pass a stand-in).
        Returns one row per disk: Number, Model, Serial, SizeGB, Bus, Started, Finished, Result ('Erased' or the error).
    #>
    param(
        [Parameter(Mandatory)][object[]]$Disks,
        [scriptblock]$OnProgress,
        [scriptblock]$Runner = {
            param($ScriptPath)
            $out = [IO.Path]::Combine($env:TEMP, 'erase-diskpart.txt')
            $proc = Start-Process -FilePath 'diskpart.exe' -ArgumentList @('/s', "`"$ScriptPath`"") -RedirectStandardOutput $out -PassThru -WindowStyle Hidden
            while (-not $proc.WaitForExit(5000)) { Send-EraseProgress }
            if ([IO.File]::Exists($out)) { foreach ($l in [IO.File]::ReadAllLines($out)) { if ($l.Trim()) { Write-DeployLog "  $($l.Trim())" } } }
            $proc.ExitCode
        }
    )
    $rows = @()
    $i = 0
    foreach ($d in $Disks) {
        $started = Get-Date
        $script:EraseState = @{ OnProgress = $OnProgress; Index = $i; Disk = $d; Started = $started }
        Send-EraseProgress
        $dpFile = [IO.Path]::Combine($env:TEMP, "erase-disk$($d.Number).txt")
        [IO.File]::WriteAllText($dpFile, (Get-EraseScript -DiskNumber $d.Number))
        Write-DeployLog ("Erasing disk {0}: {1}, serial {2}, {3:N0} GB ({4}) with diskpart clean all" -f $d.Number, "$($d.FriendlyName)".Trim(), "$($d.SerialNumber)".Trim(), ($d.Size / 1GB), $d.BusType)
        $result = 'Erased'
        try {
            $code = & $Runner $dpFile
            if ($code -ne 0) { $result = "diskpart exited with code $code" }
        } catch { $result = $_.Exception.Message }
        $finished = Get-Date
        Write-DeployLog "Disk $($d.Number): $result in $([int]($finished - $started).TotalMinutes) min" -Level $(if ($result -eq 'Erased') { 'INFO' } else { 'ERROR' })
        $rows += [pscustomobject]@{
            Number = $d.Number; Model = "$($d.FriendlyName)".Trim(); Serial = "$($d.SerialNumber)".Trim(); SizeGB = [Math]::Round($d.Size / 1GB)
            Bus = "$($d.BusType)"; Started = $started; Finished = $finished; Result = $result
        }
        $i++
    }
    $script:EraseState = $null
    $rows
}

function Send-EraseProgress {
    # Invoke-DiskErase's -OnProgress for the disk being erased now (called while diskpart runs).
    $st = $script:EraseState
    if ($st -and $st.OnProgress) { try { & $st.OnProgress $st.Index $st.Disk ((Get-Date) - $st.Started) } catch { } }
}

function New-EraseReport {
    # The erase report kept as proof (Logs\Erase on the share or stick): the PC, each disk, the method and the result.
    param([Parameter(Mandatory)]$Hardware, [Parameter(Mandatory)][object[]]$Results, [string]$ToolVersion)
    $ok = -not @($Results | Where-Object Result -ne 'Erased')
    $lines = @(
        'Erase report',
        '',
        "Result:     $(if ($ok) { 'ERASED: every disk below was overwritten with zeros' } else { 'NOT COMPLETE: see the disks below' })",
        "Computer:   $($Hardware.Maker) $($Hardware.Model)",
        "Serial:     $($Hardware.Serial)",
        "Method:     diskpart clean all (every sector of each internal disk written with zeros), from WinPE",
        "Tool:       imaging tool $ToolVersion",
        ''
    )
    foreach ($r in $Results) {
        $lines += "Disk $($r.Number): $($r.Model), serial $($r.Serial), $($r.SizeGB) GB, $($r.Bus)"
        $lines += "  Started $($r.Started.ToString('yyyy-MM-dd HH:mm:ss')), finished $($r.Finished.ToString('yyyy-MM-dd HH:mm:ss')): $($r.Result)"
    }
    [pscustomobject]@{ Ok = $ok; Text = ($lines -join "`r`n") }
}

#endregion
