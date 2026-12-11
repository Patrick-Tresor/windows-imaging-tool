# Deploy-Image.ps1, part: what writes to the disks (dot-sourced into Deploy-Image.ps1, so it shares its scope):
# Erase this PC, partition and apply the image, drivers, language packs and the boot files. Every check is done
# before these run (Deploy-Image.Plan.ps1).

function Invoke-PcErase([object[]]$Disks, $Hardware, [string]$Root, [string]$ToolVersionText) {
    # Erase this PC (a PC given away or recycled): every internal disk overwritten, no Windows installed, and
    # an erase report kept in Logs\Erase on the stick or share as proof.
    $eraseDisks = @($Disks)
    Write-DeployLog "Erase this PC, asked by the operator: $($eraseDisks.Count) disk(s)" -Level WARN
    Set-DeployStatus -Step 'Erasing this PC' -Percent 2 -Fields @{ answerFile = '(erase this PC)'; toolVersion = $ToolVersionText }
    $eraseResults = @(Invoke-DiskErase -Disks $eraseDisks -OnProgress {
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

function Install-DeployImage([string]$Root, $Answer, [string]$ImagePath, $Settings, $StatusTarget, $Hardware) {
    # 1. Partition: EFI, MSR, Windows, Recovery.
    Set-DeployStatus -Step 'Partitioning the disk' -Percent 8
    $dp = Join-Path $env:TEMP 'diskpart.txt'
    New-DiskpartScript -DiskNumber $answer.DiskNumber | Set-Content -Path $dp -Encoding ascii
    Invoke-Native -FilePath 'diskpart.exe' -ArgumentList @('/s', $dp)

    # 2. Apply the image.
    $applyArgs = @('/Apply-Image', "/ImageFile:$imagePath", "/Index:$($answer.ImageIndex)", '/ApplyDir:W:\')
    # The longest step: DISM's percentage maps to 10-70 % overall. The window on this PC follows every few seconds;
    # the dashboard gets a write at most every 15 s (Update-NativeStepStatus).
    # From the share, at most share.maxDeploysAtOnce PCs copy the image at the same time (Deploy Settings): the
    # others wait their turn here, so a big batch does not overload the network. Never from a USB stick.
    $copySlot = $null
    $maxAtOnce = Get-MaxDeploysAtOnce $settings
    if ($maxAtOnce -and $statusTarget -and $statusTarget.Local -and $null -eq (Get-ContentDiskNumber $root)) {
        try {
            $copySlot = Enter-ImageCopySlot -Folder ([IO.Path]::Combine($statusTarget.Local, 'Slots')) -Max $maxAtOnce -Id "$($Hardware.Serial)" -OnWait {
                param($Busy)
                Set-DeployStatus -Step "Waiting for its turn: $Busy PCs are copying the image from the share" -Percent 9
            }
            Write-DeployLog "Copying the image now (at most $maxAtOnce PCs at once): $copySlot"
        } catch { Write-DeployLog "Could not wait for a turn to copy the image, copying now: $($_.Exception.Message)" -Level WARN }
    }
    Set-DeployStatus -Step 'Applying the image' -Percent 10
    try {
        Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList $applyArgs -OnProgress {
            param($pct)
            if ($null -ne $pct) { Update-NativeStepStatus -Step "Applying the image: $pct %" -Percent (10 + [int]($pct * 0.6)) }
            else { Update-NativeStepStatus }
        }
    } finally { Exit-ImageCopySlot $copySlot }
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
            if ($driverPack -like '*.wim') {
                # The stick carries the pack as one file (fast to copy): unpack it onto the new Windows
                # partition, add the drivers from there, then delete the copy.
                $unpacked = 'W:\_ImagingDrivers'
                [void][IO.Directory]::CreateDirectory($unpacked)
                Set-DeployStatus -Step 'Unpacking drivers' -Percent 72
                Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList @('/Apply-Image', "/ImageFile:$driverPack", '/Index:1', "/ApplyDir:$unpacked") -OnProgress {
                    param($pct)
                    if ($null -ne $pct) { Update-NativeStepStatus -Step "Unpacking drivers: $pct %" -Percent 72 }
                    else { Update-NativeStepStatus }
                }
                $driverSource = $unpacked
                Set-DeployStatus -Step 'Injecting drivers' -Percent 72
            }
            Invoke-NativeWithProgress -FilePath 'dism.exe' -ArgumentList (Get-AddDriverArgs -ImageRoot 'W:\' -DriverPath $driverSource) -OnProgress {
                param($pct, $info)
                if ($info -and $info.Total) {
                    $script:DriversInjected = [int]$info.Total
                    Update-NativeStepStatus -Step "Injecting drivers: $($info.Done) of $($info.Total) ($pct %)" -Percent (72 + [int]($pct * 0.07))
                } else { Update-NativeStepStatus }
            }
        } finally {
            # rd, not Remove-Item: W: was made by diskpart after PowerShell started, so it has no PowerShell drive.
            if ($unpacked) { try { & cmd.exe /c "rd /s /q `"$unpacked`"" 2>&1 | Out-Null } catch { } }
        }
    }
    if ($driverMatch -and $driverMatch.PSObject.Properties['WinPEFallback'] -and $driverMatch.WinPEFallback) {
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

function Write-DeployBootFiles($Hardware, $Answer, [string]$ComputerName) {
    # 6. Boot files and the next start, then the marker that tells a second WinPE start this Windows never started.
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
    Save-JsonFile -Path 'W:\Temp\deployed.json' -InputObject (New-DeployedMarker -Identity $Hardware -AnswerFile $answer.Name -ComputerName $ComputerName)
    Protect-StagedItem -Path 'W:\Temp\deployed.json'
}
