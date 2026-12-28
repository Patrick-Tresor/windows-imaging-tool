# Deploy-Image.ps1, part: what writes to the disks (dot-sourced into Deploy-Image.ps1, so it shares its scope):
# Erase this PC, partition and apply the image, drivers, language packs and the boot files. Every check is done
# before these run (Deploy-Image.Plan.ps1).

function Invoke-PcErase([object[]]$Disks, $Hardware, [string]$Root, [string]$ToolVersionText) {
    # Erase this PC (a PC given away or recycled): every internal disk overwritten, no Windows installed, and
    # an erase report kept in Logs\Erase on the stick or share as proof.
    $eraseDisks = @($Disks)
    Write-DeployLog "Erase this PC, asked by the operator: $($eraseDisks.Count) disk(s)" -Level WARN
    # The same final disk check as a deploy, right before diskpart (Deploy-Image.Plan.ps1).
    Assert-EraseTargets -Disks $eraseDisks -Root $Root
    Set-DeployStatus -Step 'Erasing this PC' -Percent 2 -Fields @{ answerFile = '(erase this PC)'; toolVersion = $ToolVersionText }
    $eraseResults = @(Invoke-DiskErase -Disks $eraseDisks -BeforeErase {
        param($target)
        # Disk numbers can be reused during a long clean of a different drive.
        Assert-EraseTargets -Disks @($target) -Root $Root -Recheck
    } -OnProgress {
        param($Index, $Disk, $Elapsed)
        Set-DeployStatus -Step ('Erasing disk {0} of {1} ({2:N0} GB): {3} min so far' -f ($Index + 1), $eraseDisks.Count, ($Disk.Size / 1GB), [int]$Elapsed.TotalMinutes) `
            -Percent ([int](2 + 96 * $Index / [Math]::Max(1, $eraseDisks.Count)))
    })
    $eraseReport = New-EraseReport -Hardware $Hardware -Results $eraseResults -ToolVersion $ToolVersionText
    Add-Content -Path 'X:\Windows\Temp\Deploy.log' -Value $eraseReport.Text -ErrorAction SilentlyContinue
    try {
        $eraseDir = [IO.Path]::Combine($root, 'Logs', 'Erase')
        [void][IO.Directory]::CreateDirectory($eraseDir)
        $eraseFile = [IO.Path]::Combine($eraseDir, ('Erase_{0}_{1:yyyyMMdd-HHmm}.txt' -f $Hardware.Serial, (Get-Date)))
        [IO.File]::WriteAllText($eraseFile, $eraseReport.Text)
        Write-DeployLog "Erase report saved: $eraseFile"
    } catch { Write-DeployLog "Could not save the erase report: $($_.Exception.Message). It is in Deploy.log." -Level WARN }
    if (-not $eraseReport.Ok) { throw "Erase not complete: $(@($eraseResults | Where-Object Result -ne 'Erased' | ForEach-Object { "disk $($_.Number): $($_.Result)" }) -join '; ')" }
    Write-DeployLog 'Every disk is erased. No Windows was installed: turn the PC off.'
}

function Get-DriveVolumePath([string]$Letter) {
    # The \\?\Volume{GUID}\ path behind a drive letter, from mountvol (part of WinPE). Empty when the letter is not in use.
    $out = @(& mountvol.exe "$($Letter):\" /L 2>$null)
    @($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ -like '\\?\Volume{*}\' })[0]
}

function Get-DeployLetterFileSystem([string]$Letter) {
    # Get-Volume does not always see the EFI partition's letter in WinPE; the drive itself still reports FAT32.
    $fs = try { "$((Get-Volume -DriveLetter $Letter -ErrorAction Stop).FileSystem)" } catch { '' }
    if (-not $fs) { $fs = try { ([IO.DriveInfo]::new("$($Letter):\")).DriveFormat } catch { '' } }
    $fs
}

function Test-DeployPartitionLayout($Partition, [string]$Letter, [string]$Kind) {
    # -Kind Recovery: the Recovery partition (4, NTFS) under a free letter; else S: = EFI (1, FAT32), W: = Windows (3, NTFS).
    $expected = if ($Kind -eq 'Recovery') { 4 } elseif ($Letter -eq 'S') { 1 } else { 3 }
    $fs = if ($Kind -ne 'Recovery' -and $Letter -eq 'S') { 'FAT32' } else { 'NTFS' }
    $type = if ($Kind -eq 'Recovery') { 'de94bba4-06d1-4d40-a16a-bfd50179d6ac' } elseif ($Letter -eq 'S') { 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b' } else { 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' }
    $Partition.PartitionNumber -eq $expected -and "$($Partition.GptType)".Trim('{}') -eq $type -and
        (Get-DeployLetterFileSystem $Letter) -eq $fs
}

function Get-DeployLetterPartition([string]$Letter, [int]$DiskNumber, [switch]$AfterPartition, [int]$Tries = 5, [string]$Kind) {
    # Right after DiskPart, the Storage cache in WinPE can still hold the old layout, so Get-Partition does not see the
    # new S: and W: yet (HP 5CD5486G4X, 2026-12-17: "Cannot verify S: on disk 0" on a correctly partitioned disk).
    # After partitioning, refresh the cache and ask again a few times before giving up.
    if (-not $AfterPartition) { $Tries = 1 }
    for ($try = 1; $try -le $Tries; $try++) {
        if ($AfterPartition -and (Get-Command Update-HostStorageCache -ErrorAction SilentlyContinue)) {
            try { Update-HostStorageCache -ErrorAction Stop } catch { Write-Verbose "Storage cache refresh unavailable. $($_.Exception.Message)" }
        }
        $parts = @(try { Get-Partition -DriveLetter $Letter -ErrorAction Stop } catch { Write-Verbose "Drive letter lookup unavailable. $($_.Exception.Message)" })
        if ($AfterPartition -and $parts.Count -ne 1) {
            # The same partition, asked for by disk instead of by letter.
            $parts = @(try { Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Where-Object { "$($_.DriveLetter)" -eq $Letter } } catch { Write-Verbose "Partition lookup by disk unavailable. $($_.Exception.Message)" })
        }
        if ($AfterPartition -and $parts.Count -ne 1) {
            # In WinPE the EFI partition can be listed with no letter although DiskPart gave it S: (HP 5CD5486G4X,
            # 2026-12-17: partition 1 letter ' ', W: listed). Match the volume behind the letter instead.
            $volume = try { Get-DriveVolumePath $Letter } catch { '' }
            if ($volume) {
                $parts = @(try { Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Where-Object { @($_.AccessPaths) -contains $volume } } catch { Write-Verbose "Volume path lookup unavailable. $($_.Exception.Message)" })
            }
        }
        if ($parts.Count -eq 1 -and $null -ne $parts[0].DiskNumber -and $parts[0].DiskNumber -eq $DiskNumber) {
            if (-not $AfterPartition -or (Test-DeployPartitionLayout $parts[0] $Letter $Kind)) { return $parts }
        }
        if ($try -lt $Tries) { Start-Sleep -Seconds 2 }
    }
    if ($AfterPartition) {
        $found = @(try { Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | ForEach-Object { "partition $($_.PartitionNumber) letter '$($_.DriveLetter)' type $($_.GptType) paths $(@($_.AccessPaths) -join ' ')" } } catch { "none: $($_.Exception.Message)" })
        $byLetter = @(try { Get-Partition -DriveLetter $Letter -ErrorAction Stop | ForEach-Object { "disk $($_.DiskNumber) partition $($_.PartitionNumber)" } } catch { "none: $($_.Exception.Message)" })
        $volume = try { Get-DriveVolumePath $Letter } catch { '' }
        try { Write-DeployLog "Drive $($Letter): after DiskPart. Volume: '$volume'. By letter: $($byLetter -join '; '). On disk $($DiskNumber): $($found -join '; ')." -Level WARN } catch { }
    }
    return $parts
}

function Assert-DeployLetters([int]$DiskNumber, [switch]$AfterPartition, [string[]]$Drives = [IO.Directory]::GetLogicalDrives()) {
    # A letter on the disk being cleaned will be released by DiskPart. Other volumes must stay untouched.
    if (-not $AfterPartition -and -not (Get-Command Get-Partition -ErrorAction SilentlyContinue)) {
        throw 'Cannot verify drive letters without Get-Partition. Nothing was erased.'
    }
    $seen = @()
    foreach ($letter in 'S','W') {
        if (-not $AfterPartition -and "$($letter):\" -notin $drives) { continue }
        $parts = @(Get-DeployLetterPartition -Letter $letter -DiskNumber $DiskNumber -AfterPartition:$AfterPartition)
        if ($parts.Count -ne 1 -or $null -eq $parts[0].DiskNumber -or $parts[0].DiskNumber -ne $DiskNumber) {
            if ($AfterPartition) { throw "Cannot verify $($letter): on disk $DiskNumber. Image application stopped." }
            throw "Drive $($letter): is in use outside the target disk or its owner is unknown. Nothing was erased."
        }
        if ($AfterPartition) {
            if (-not $parts[0].PartitionNumber -or $parts[0].PartitionNumber -in $seen) {
                throw 'Cannot verify separate EFI and Windows partitions. Image application stopped.'
            }
            if (-not (Test-DeployPartitionLayout $parts[0] $letter)) {
                throw "Unexpected partition or filesystem on drive $letter. Image application stopped."
            }
            $seen += $parts[0].PartitionNumber
        }
    }
}

function Assert-AppliedWindows([string]$Root) {
    foreach ($relative in 'System32\config\SYSTEM','System32\config\SOFTWARE','System32\ntoskrnl.exe','System32\winload.efi') {
        $file = [IO.FileInfo]::new([IO.Path]::Combine($Root, $relative.Replace('\', [IO.Path]::DirectorySeparatorChar)))
        if (-not $file.Exists -or $file.Length -le 0) {
            throw "The applied Windows installation is incomplete. Missing or empty file: $($file.FullName)."
        }
    }
}

function Test-NetworkLossCode($Code) {
    # DISM exit codes that mean the share went away under it: 53 network path not found, 59 unexpected network error,
    # 64 network name no longer available, 67, 121 timeout, 1231 network unreachable, 1236 connection aborted, 2250 not
    # connected. Also as HRESULTs (0x80070035).
    if ($null -eq $Code) { return $false }
    $c = [int64]$Code
    if ($c -lt 0) { $c += 4294967296 }
    # 0x8007xxxx (Win32 error xxxx); plain numbers, since 0x80070000 is a negative Int32 in PowerShell.
    if ([math]::Floor($c / 65536) -eq 32775) { $c = $c % 65536 }
    $c -in 53, 59, 64, 67, 121, 1231, 1236, 2250
}

function Test-NetworkPath([string]$Path) {
    if ($Path -like '\\*') { return $true }
    try { "$([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path)).DriveType)" -eq 'Network' } catch { $false }
}

function Install-DeployImage($Answer, $DeployPlan, [string]$Root, [int]$Tries = 3,
    [scriptblock]$Reconnect = { Restore-ContentShare }) {
    $imagePath = $DeployPlan.ImagePath
    $microsoft = $DeployPlan.MicrosoftImage
    $index = $answer.ImageIndex
    $dp = Join-Path $env:TEMP 'diskpart.txt'
    New-DiskpartScript -DiskNumber $answer.DiskNumber | Set-Content -LiteralPath $dp -Encoding ascii
    for ($try = 1; ; $try++) {
        $code = $null
        # Share read access with DISM and other PCs, but prohibit writers, replacement and rollback until apply ends.
        Set-DeployStatus -Step 'Checking the disk' -Percent 7
        try { $source = if ($microsoft) { $null } else { [IO.File]::Open($imagePath, 'Open', 'Read', 'Read') } }
        catch {
            if ($try -eq 1) { throw "Cannot hold the selected image open. Nothing was erased. $($_.Exception.Message)" }
            throw "The share came back, but the image could not be opened again. $($_.Exception.Message)"
        }
        try {
            # Every try checks the disk and the image again, then partitions afresh: a cut-off apply leaves W: half full.
            try {
                Assert-DeployTarget -Answer $Answer -DeployPlan $DeployPlan -Root $Root
                Assert-DeployLetters -DiskNumber $answer.DiskNumber
            } catch {
                if ($try -eq 1) { throw }
                # The first try already partitioned the disk: the check's "Nothing was erased" is no longer true.
                throw ("$($_.Exception.Message)" -replace '\s*Nothing was erased[.:]?', '') + " The disk was already erased by the first try: deploy this PC again."
            }
            Set-DeployStatus -LocalOnly -Step 'Partitioning the disk' -Percent 8
            Invoke-Native -FilePath 'diskpart.exe' -ArgumentList @('/s', $dp)
            Assert-DeployLetters -DiskNumber $answer.DiskNumber -AfterPartition
            Start-DriverPackPrefetch -DeployPlan $DeployPlan
            # Windows from Microsoft: downloaded onto the new Windows partition, applied from there, then deleted.
            $applyFrom = 10
            if ($microsoft) {
                $imagePath = Save-MicrosoftImage -Image $microsoft
                $index = Find-WindowsEditionIndex -ImagePath $imagePath -Edition $microsoft.Edition
                Write-DeployLog "Applying $([IO.Path]::GetFileName($imagePath)) index $index ($($microsoft.Edition))"
                $applyFrom = 40
            }

            # 2. Apply the image.
            # No /CheckIntegrity: DISM would read the whole image before copying anything (25 min for 15 GB on a 100 Mbit
            # link). Patrick (2026-12-17): just apply the image. No /Verify either: its extra error and duplicate checks
            # slow every file; the image is fully checked when it is captured or updated (Patrick 2026-12-18: 15-20 min).
            $applyArgs = @('/Apply-Image', "/ImageFile:$imagePath", "/Index:$index", '/ApplyDir:W:\')
            # The longest step: DISM's percentage maps to 10-70 % overall. The window on this PC follows every few seconds;
            # the dashboard gets a write at most every 15 s (Update-NativeStepStatus).
            Set-DeployStatus -Step 'Applying the image' -Percent $applyFrom
            $code = Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $applyArgs -NoThrow -OnProgress {
                param($pct)
                if ($null -ne $pct) { Update-NativeStepStatus -Step "Applying the image: $pct %" -Percent ($applyFrom + [int]($pct * (70 - $applyFrom) / 100)) }
                else { Update-NativeStepStatus }
            }
        } finally {
            if ($source) { $source.Dispose() }
            # A failed or cut-off apply: the driver copy started this try must not go on writing to a disk that the
            # next try partitions again (or that a failed deploy leaves behind).
            if ($code -ne 0) { Stop-DriverPackPrefetch }
        }
        if ($code -eq 0) { break }
        # X1 Yoga on a USB network adapter, 2026-12-21: the share went away at 91 % after half an hour (DISM 53). The
        # adapter came back by itself; one drop no longer throws the whole deploy away.
        if (-not (Test-NetworkLossCode $code) -or -not (Test-NetworkPath $imagePath)) { throw "dism.exe exited with code $code" }
        if ($try -ge $Tries) { throw "dism.exe exited with code $code. The network to the share dropped while applying the image, $Tries times." }
        Write-DeployLog "The network to the share dropped while applying the image (DISM code $code). Reconnecting, then applying the image again (try $($try + 1) of $Tries)." -Level WARN
        Set-DeployStatus -LocalOnly -Step "Network lost: reconnecting (try $($try + 1) of $Tries)" -Percent 10
        if (-not (& $Reconnect)) { throw "dism.exe exited with code $code. The network to the share dropped while applying the image and did not come back." }
    }
    if ($microsoft) { Remove-MicrosoftImageDownload }
    try { Assert-AppliedWindows -Root 'W:\Windows' }
    catch { Stop-DriverPackPrefetch; throw }
}

$script:MicrosoftDownloadFolder = 'W:\_ImagingDownload'

function Save-MicrosoftImage($Image) {
    # 10-40 % overall. A dropped connection picks up where it stopped (Save-WindowsFile); the file is used only once
    # its SHA-256 matches Microsoft's catalog.
    $file = $Image.File
    $label = Get-MicrosoftEditionLabel $Image.Edition
    Set-DeployStatus -Step "Downloading $label from Microsoft" -Percent 10
    $started = Get-Date
    $path = Save-WindowsFile -File $file -Folder $script:MicrosoftDownloadFolder -OnProgress {
        param($pct)
        Update-NativeStepStatus -Step "Downloading $label from Microsoft: $pct %" -Percent (10 + [int]($pct * 0.3))
    }
    $seconds = [math]::Max(((Get-Date) - $started).TotalSeconds, 1)
    Write-DeployLog ("Downloaded {0} ({1:N1} GB) in {2:N0} min, {3:N0} MB/s, hash checked" -f $file.FileName, ($file.Size / 1GB), ($seconds / 60), ($file.Size / 1MB / $seconds))
    $path
}

function Remove-MicrosoftImageDownload {
    # The download is not left in the new Windows.
    try { if ([IO.Directory]::Exists($script:MicrosoftDownloadFolder)) { [IO.Directory]::Delete($script:MicrosoftDownloadFolder, $true) } }
    catch { Write-DeployLog "Could not delete $($script:MicrosoftDownloadFolder): $($_.Exception.Message)" -Level WARN }
}

function Test-DriverCacheSpace([string]$Source, [long]$FreeBytes) {
    # Reserve room for a second copy in the driver store and for Windows Setup.
    $budget = ($FreeBytes - 10GB) / 2
    $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $pending.Push([IO.DirectoryInfo]::new($Source))
    while ($pending.Count) {
        $dir = $pending.Pop()
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        foreach ($item in $dir.EnumerateFileSystemInfos()) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            if ($item -is [IO.DirectoryInfo]) { $pending.Push($item) }
            else { $budget -= $item.Length + 4096 }
            if ($budget -lt 0) { return $false }
        }
    }
    return $budget -gt 0
}

$script:DriverCacheRoomyBytes = 60GB

function Test-NetworkDriverCache([string]$Source, [long]$ReservedBytes = 0) {
    if (-not [IO.File]::Exists("$env:SystemRoot\System32\robocopy.exe")) { return $false }
    if (-not (Test-NetworkPath $Source)) { return $false }
    $free = [IO.DriveInfo]::new('W:\').AvailableFreeSpace - $ReservedBytes
    # With room for far more than any driver pack, the pack is not listed a first time just to add up its size (a
    # few thousand files over the network): robocopy lists it anyway, and /XJ leaves out links. Only a small disk
    # has each file counted first.
    if ($free -ge $script:DriverCacheRoomyBytes) { return $true }
    return Test-DriverCacheSpace -Source $Source -FreeBytes $free
}

# Keep foreground and background copies on the same retry, junction and concurrency settings.
$script:DriverCopyOptions = '/E', '/MT:8', '/XJ', '/R:1', '/W:1', '/NFL', '/NDL', '/NP'

function Get-DriverPrefetchArgs([string]$Source, [string]$Destination) {
    # One command line for Start-Process: both paths quoted (a model folder has spaces), no trailing backslash.
    '"{0}" "{1}" {2} /LOG:"{3}"' -f $Source.TrimEnd('\'), $Destination.TrimEnd('\'),
        ($script:DriverCopyOptions -join ' '), [IO.Path]::Combine($env:TEMP, 'driver-copy.log')
}

function Stop-DriverPackPrefetch {
    # Ends a driver copy Start-DriverPackPrefetch started and deletes what it copied. Nothing when there is none.
    $pf = $script:DriverPrefetch
    $script:DriverPrefetch = $null
    if (-not $pf) { return }
    # Never repartition the target while a previous copy could still write to it.
    try {
        if (-not $pf.Process.HasExited) {
            try { $pf.Process.Kill() } catch { if (-not $pf.Process.HasExited) { throw } }
            if (-not $pf.Process.WaitForExit(10000)) { throw 'Driver copy did not stop. Cannot safely retry the deployment.' }
        }
    } finally { if ($pf.Process -is [IDisposable]) { $pf.Process.Dispose() } }
    Remove-DriverCopy $pf.Destination
}

function Remove-DriverCopy([string]$Path) {
    # rd, not Remove-Item: W: was made by diskpart after PowerShell started, so it has no PowerShell drive.
    if (-not $Path -or -not [IO.Directory]::Exists($Path)) { return }
    try { & cmd.exe /c "rd /s /q `"$Path`"" 2>&1 | Out-Null } catch { }
    # Left behind, the copy stays on the new PC's disk (several GB): say so in the log.
    if ([IO.Directory]::Exists($Path)) { Write-DeployLog "Could not remove the driver copy $Path; delete that folder on the PC" -Level WARN }
}

function Start-DriverPackPrefetch($DeployPlan) {
    # A model pack on the share is copied onto the new disk while DISM applies the image (Patrick 2026-12-22: "super
    # faster"): the apply leaves most of the network link free, so the copy no longer adds a minute after it.
    # Add-DeployDrivers waits for it. Any doubt (stick .wim, WinPE fallback drivers, no room): copied after, as before.
    Stop-DriverPackPrefetch
    $pack = "$($DeployPlan.DriverPack)"
    if (-not $pack -or $pack -like '*.wim') { return }
    $match = $DeployPlan.DriverMatch
    if ($match -and $match.PSObject.Properties['WinPEFallback'] -and $match.WinPEFallback) { return }
    $dest = $null
    try {
        $reserved = if ($DeployPlan.PSObject.Properties['ImageBytes']) { [long]$DeployPlan.ImageBytes } else { 0 }
        if ($reserved -le 0 -or -not (Test-NetworkDriverCache -Source $pack -ReservedBytes $reserved)) { return }
        $dest = New-DriverStagingFolder
        $proc = Start-Process -FilePath "$env:SystemRoot\System32\robocopy.exe" -ArgumentList (Get-DriverPrefetchArgs -Source $pack -Destination $dest) -WindowStyle Hidden -PassThru -ErrorAction Stop
        $script:DriverPrefetch = @{ Source = $pack; Destination = $dest; Process = $proc }
        $null = $proc.Handle  # Keep ExitCode available in Windows PowerShell 5.1.
        Write-DeployLog 'Copying the driver pack onto the disk while the image is applied'
    } catch {
        if ($script:DriverPrefetch) { Stop-DriverPackPrefetch } elseif ($dest) { Remove-DriverCopy $dest }
        Write-DeployLog "Driver pack not copied during the apply ($($_.Exception.Message)); it is copied after" -Level WARN
    }
}

function Complete-DriverPackPrefetch([string]$Source) {
    # The local copy Start-DriverPackPrefetch made of $Source, once robocopy is done; $null when there is none or it
    # failed (the partial copy is deleted, and the caller copies or reads the pack itself).
    $pf = $script:DriverPrefetch
    if (-not $pf) { return $null }
    if ($pf.Source -ne $Source) { Stop-DriverPackPrefetch; return $null }
    try {
        if (-not $pf.Process.HasExited) {
            Set-DeployStatus -Step 'Copying network drivers' -Percent 72
            while (-not $pf.Process.WaitForExit(2000)) { Update-NativeStepStatus }
        }
        $code = $pf.Process.ExitCode
        if ("$code" -ne '1') {
            Write-DeployLog "Driver pack copy during the apply ended with robocopy exit code $code; copying it again" -Level WARN
            return $null
        }
        if ($pf.Process -is [IDisposable]) { $pf.Process.Dispose() }
        $script:DriverPrefetch = $null
        return $pf.Destination
    } catch {
        Write-DeployLog "Driver copy could not finish ($($_.Exception.Message)); copying it again" -Level WARN
        return $null
    } finally { if ($script:DriverPrefetch) { Stop-DriverPackPrefetch } }
}

function Copy-NetworkDriverPack([string]$Source, [string]$Destination) {
    Set-DeployStatus -Step 'Copying network drivers' -Percent 72
    $code = Invoke-NativeWithProgress -FilePath "$env:SystemRoot\System32\robocopy.exe" -ArgumentList @(
        $Source, $Destination
        $script:DriverCopyOptions
    ) -NoThrow -OnProgress { Update-NativeStepStatus }
    # A fresh, empty destination should only report files copied. Reject mismatches and partial copies.
    if ("$code" -ne '1') { throw "Unexpected robocopy exit code $code" }
}

function New-DriverStagingFolder {
    # A new folder on the new Windows partition for this run's copy of the drivers (deleted after DISM adds them).
    $path = 'W:\_ImagingDrivers_' + [guid]::NewGuid().ToString('N')
    [void][IO.Directory]::CreateDirectory($path)
    $path
}

function Add-DeployDrivers([string]$DriverPack, $DriverMatch, [string]$DriverPackName, $Hardware) {
    # 3. The OEM driver pack, injected offline. Sets $script:DriversInjected for the end-of-deploy summary.
    if (-not $DriverPack) { return }
    # 72-79 % overall, by the count of drivers DISM has installed.
    Set-DeployStatus -Step 'Injecting drivers' -Percent 72
    $injectDrivers = {
        $driverSource = $driverPack
        $unpacked = $null
        try {
            if ($matchingOnly) {
                # Any other maker with no pack: only the WinPE drivers for a device this PC has (its disk controller).
                $unpacked = New-DriverStagingFolder
                $matchedInfs = try { Copy-MatchingDrivers -Source $driverPack -Destination $unpacked -DeviceIds (Get-PCDeviceIds) }
                        catch { Write-DeployLog "Could not pick the WinPE drivers for this PC ($($_.Exception.Message))" -Level WARN; 0 }
                if (-not $matchedInfs) {
                    Write-DeployLog 'None of the WinPE drivers is for this PC: Windows uses its own drivers, Windows Update adds the rest at first boot'
                    return
                }
                Write-DeployLog "$matchedInfs WinPE driver(s) match this PC's hardware"
                $driverSource = $unpacked
            } elseif ($driverPack -like '*.wim') {
                # The stick carries the pack as one file (fast to copy): unpack it onto the new Windows
                # partition, add the drivers from there, then delete the copy.
                $unpacked = New-DriverStagingFolder
                Set-DeployStatus -Step 'Unpacking drivers' -Percent 72
                Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList @('/Apply-Image', "/ImageFile:$driverPack", '/Index:1', "/ApplyDir:$unpacked") -OnProgress {
                    param($pct)
                    if ($null -ne $pct) { Update-NativeStepStatus -Step "Unpacking drivers: $pct %" -Percent 72 }
                    else { Update-NativeStepStatus }
                }
                $driverSource = $unpacked
                Set-DeployStatus -Step 'Injecting drivers' -Percent 72
            } else {
                # DISM reopens many small files. Copy once over SMB and let it work locally (usually already done
                # during the apply, see Start-DriverPackPrefetch).
                $unpacked = Complete-DriverPackPrefetch -Source $driverPack
                if ($unpacked) { $driverSource = $unpacked }
                else {
                    try {
                        if (Test-NetworkDriverCache -Source $driverPack) {
                            $unpacked = New-DriverStagingFolder
                            Copy-NetworkDriverPack -Source $driverPack -Destination $unpacked
                            $driverSource = $unpacked
                        }
                    } catch {
                        Write-DeployLog "Driver staging unavailable ($($_.Exception.Message)). Using the original pack." -Level WARN
                    }
                }
                if ($unpacked) { Set-DeployStatus -Step 'Injecting drivers' -Percent 72 }
            }
            # Not after a failed copy: the drivers then come from the pack itself, and the half copy is only deleted.
            if ($unpacked -and $driverSource -eq $unpacked -and -not $fallback -and -not $matchingOnly) {
                # Only this PC's drivers (Patrick 2026-12-18): the whole 5521 pack took 5.7 min to add.
                try {
                    $trim = Remove-OtherHardwareInfs -Root $unpacked -DeviceIds (Get-PCDeviceIds)
                    if ($trim.Removed) { Write-DeployLog "Drivers for this PC: $($trim.Total - $trim.Removed) of $($trim.Total) .inf files kept, $($trim.Removed) for hardware this PC doesn't have skipped" }
                    else { Write-DeployLog "Drivers for this PC: all $($trim.Total) .inf files kept" }
                } catch {
                    Write-DeployLog "Could not pick this PC's drivers ($($_.Exception.Message)); adding the whole pack" -Level WARN
                }
            }
            Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList (Get-AddDriverArgs -ImageRoot 'W:\' -DriverPath $driverSource) -OnProgress {
                param($pct, $info)
                if ($info -and $info.Total) {
                    $script:DriversInjected = [int]$info.Total
                    Update-NativeStepStatus -Step "Injecting drivers: $($info.Done) of $($info.Total) ($pct %)" -Percent (72 + [int]($pct * 0.07))
                } else { Update-NativeStepStatus }
            }
        } finally { Remove-DriverCopy $unpacked }
    }
    $fallback = [bool]($driverMatch -and $driverMatch.PSObject.Properties['WinPEFallback'] -and $driverMatch.WinPEFallback)
    $matchingOnly = [bool]($fallback -and $driverMatch.PSObject.Properties['MatchingOnly'] -and $driverMatch.MatchingOnly)
    if ($fallback) {
        # A model with no driver pack gets the WinPE packs' storage and network drivers. They are a bonus, made
        # for WinPE: a DISM error on them must not stop a deploy whose disk is already erased.
        try { & $injectDrivers }
        catch {
            Write-DeployLog "Not every WinPE driver could be added to Windows ($($_.Exception.Message)); Windows uses its own drivers for the rest. DISM's log: X:\Windows\Logs\DISM\dism.log" -Level WARN
            Set-DeployStatus -Warning "Some WinPE drivers not added for $($Hardware.Maker) $($Hardware.Model)"
        }
    } else { & $injectDrivers }
    # For the end-of-deploy summary (dashboard and C:\Windows\Temp\DeployResult.txt).
    if ($null -ne $script:DriversInjected) {
        Write-DeployLog "$($script:DriversInjected) driver(s) added from $driverPackName"
        Set-DeployStatus -Fields @{ driversAdded = $script:DriversInjected }
    }
}

function Add-DeployLanguagePacks($Answer, [string]$Root) {
    # 3b. Language packs the answer file asks for (Regional page), from LanguagePacks\<tag> next to the images.
    $langs = @($(if ($answer.PSObject.Properties['LanguagePacks']) { $answer.LanguagePacks }) | Where-Object { $_ })
    if ($langs) {
        Set-DeployStatus -Step "Adding languages: $($langs -join ', ')" -Percent 79
        $lpPlan = Get-LanguagePackPlan -ContentRoot $root -Languages $langs
        foreach ($m in $lpPlan.Missing) {
            Write-DeployLog "No language pack for $m in $root\LanguagePacks\$m (.cab files): Windows stays without it" -Level WARN
            Set-DeployStatus -Warning "Language $m not added: no files in LanguagePacks\$m"
        }
        foreach ($lpPack in $lpPlan.Packs) {
            $added = 0
            foreach ($lpCab in $lpPack.Cabs) {
                $cab = $lpCab
                Write-DeployLog "Adding $($lpPack.Language): $([IO.Path]::GetFileName($cab))"
                & dism.exe /Image:W:\ /Add-Package "/PackagePath:$cab" /English /Quiet /NoRestart | Out-Null
                # 3010: added, needs a restart (Windows setup does it).
                if ($LASTEXITCODE -in 0, 3010) { $added++ }
                else { Write-DeployLog "DISM exit code $LASTEXITCODE adding $([IO.Path]::GetFileName($cab)) (is it for this Windows build?). DISM's log: X:\Windows\Logs\DISM\dism.log" -Level WARN }
            }
            if ($added -lt $lpPack.Cabs.Count) { Set-DeployStatus -Warning "Language $($lpPack.Language): $($lpPack.Cabs.Count - $added) of $($lpPack.Cabs.Count) file(s) not added" }
            Write-DeployLog "Language $($lpPack.Language): $added of $($lpPack.Cabs.Count) file(s) added"
        }
    }
}

function Set-DeployRecovery([int]$DiskNumber) {
    # Windows Recovery (WinRE) on the Recovery partition, as Microsoft's own apply steps do: copy winre.wim there and
    # register it with reagentc. A failure only warns: Windows starts without it, and Reset this PC / startup repair
    # are what is missing.
    Set-DeployStatus -Step 'Setting up Windows Recovery' -Percent 87
    $winre = 'W:\Windows\System32\Recovery\Winre.wim'
    if (-not [IO.File]::Exists($winre)) {
        Write-DeployLog "No Windows Recovery in the image ($winre is missing): on the reference PC run 'reagentc /disable' before sysprep, then capture again" -Level WARN
        Set-DeployStatus -Warning 'No Windows Recovery in the image'
        return
    }
    $letter = Get-FreeDriveLetter
    if (-not $letter) { Write-DeployLog 'Windows Recovery not set up: no free drive letter for the Recovery partition' -Level WARN; Set-DeployStatus -Warning 'Windows Recovery not set up'; return }
    $dp = [IO.Path]::Combine($env:TEMP, 'recovery-letter.txt')
    $assigned = $false
    try {
        New-RecoveryLetterScript -DiskNumber $DiskNumber -Letter $letter | Set-Content -LiteralPath $dp -Encoding ascii
        Invoke-Native -FilePath 'diskpart.exe' -ArgumentList @('/s', $dp)
        $assigned = $true
        # The same refresh-and-ask-again as for S: and W:: right after DiskPart, WinPE's Storage cache does not know
        # the new letter yet (GWHZLG3, 2026-12-22: "No MSFT_Partition objects found with property 'DriveLetter' equal
        # to 'T'", so every deploy warned "Windows Recovery not set up").
        $owner = @(Get-DeployLetterPartition -Letter $letter -DiskNumber $DiskNumber -AfterPartition -Kind Recovery)
        if ($owner.Count -ne 1 -or $owner[0].DiskNumber -ne $DiskNumber -or -not (Test-DeployPartitionLayout $owner[0] $letter 'Recovery')) {
            throw 'Cannot verify the recovery partition.'
        }
        $reDir = "${letter}:\Recovery\WindowsRE"
        [void][IO.Directory]::CreateDirectory($reDir)
        [IO.File]::Copy($winre, [IO.Path]::Combine($reDir, 'Winre.wim'), $true)
        Invoke-Native -FilePath 'W:\Windows\System32\Reagentc.exe' -ArgumentList @('/Setreimage', '/Path', $reDir, '/Target', 'W:\Windows')
        Write-DeployLog "Windows Recovery set up on the Recovery partition"
    }
    catch {
        Write-DeployLog "Windows Recovery not set up: $($_.Exception.Message)" -Level WARN
        Set-DeployStatus -Warning 'Windows Recovery not set up'
    }
    finally {
        if ($assigned) {
            New-RecoveryLetterScript -DiskNumber $DiskNumber -Letter $letter -Remove | Set-Content -LiteralPath $dp -Encoding ascii
            $null = Invoke-Native -FilePath 'diskpart.exe' -ArgumentList @('/s', $dp) -NoThrow
        }
    }
}

function Write-DeployBootFiles {
    # 6. Boot files and the next start.
    Set-DeployStatus -Step 'Writing boot files' -Percent 88
    $bcdArgs = @('W:\Windows', '/s', 'S:', '/f', 'UEFI')
    $bcdExit = Invoke-Native -FilePath 'W:\Windows\System32\bcdboot.exe' -ArgumentList $bcdArgs -NoThrow
    if ($bcdExit -ne 0) {
        # -1073741511 = 0xC0000139: the image's bcdboot needs a newer WinPE than this boot image (built with an old
        # ADK). WinPE's own bcdboot still copies the image's boot files.
        Write-DeployLog "The image's bcdboot failed (exit $bcdExit$(if ($bcdExit -eq -1073741511) { ': this WinPE is too old for it, rebuild the boot image with the current ADK' })); trying WinPE's own bcdboot" -Level WARN
        Invoke-Native -FilePath (Join-Path $env:SystemRoot 'System32\bcdboot.exe') -ArgumentList $bcdArgs
    }
    # bcdboot adds Windows Boot Manager, but many PCs keep the USB stick or the network first in their own boot order
    # and would start WinPE again. BootNext makes the restart start Windows; it never fails the deployment.
    $bootNext = Set-WindowsBootNext -SystemDrive 'S:'
    Write-DeployLog $bootNext.Message -Level $(if ($bootNext.Ok) { 'INFO' } else { 'WARN' })
}
