# Deploy-Image.ps1, part: everything checked before the disk is wiped (dot-sourced into Deploy-Image.ps1, so it
# shares its scope): the answer file, the target disk, the hardware, the join account, the driver pack, the
# applications, the tasks and the unattend. A problem found here stops the deploy with nothing erased.

function Assert-WinPETools {
    # The Windows tools and PowerShell commands this deploy runs (src\Requirements.psm1), checked before anything is
    # erased: a boot image built without one would otherwise stop halfway, with the disk already wiped.
    $missing = @(Test-ToolRequirements -Where WinPE)
    if (-not $missing) { return }
    foreach ($m in $missing) { Write-DeployLog "This WinPE has no $($m.Name) ($($m.Source)), needed to $($m.Why)." -Level ERROR }
    throw "This WinPE is missing $(@($missing | ForEach-Object Name) -join ', '). Nothing was erased: rebuild the stick or boot image from the console."
}

function Resolve-ContentPath([string]$Root, [string]$Path) {
    # Answer file paths are relative to the content root unless they are absolute (Y:\..., \\server\...).
    if ([IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $Root $Path }
}

function Read-DeployAnswer([string]$Root, [string]$Name, [string]$JobOU) {
    # Reads a template; a reimage job's OU (the OU the PC was in) replaces the template's (domain joins only).
    $dir = Get-TemplateFolder -Root $Root
    $path = [IO.Path]::Combine($dir, "$Name.xml")
    if (-not [IO.File]::Exists($path)) { throw "Template $Name not found in $dir." }
    $a = Read-AnswerFile -Path $path
    Add-AnswerPasswords -Root $Root -Answer $a
    if ($JobOU) {
        if ($a.Membership -eq 'Domain') { $a.OrganizationalUnit = $JobOU }
        else { Write-DeployLog "Reimage OU $JobOU ignored: template $($a.Name) joins a workgroup" -Level WARN }
    }
    $a
}

$script:DiskNotes = @{}
$script:ImageChecks = @{}  # Test-ImageFile results by path, index, size and time (Assert-ImageFile)
$script:ImageSizes = @{}   # applied image sizes, read once (Get-ImageAppliedSize)
$script:RamBytes = $null
$script:PeDriversLoaded = $false
$script:NoDiskLogged = $false

function Get-ContentDiskNumber([string]$Root, [switch]$Verify) {
    # UNC paths and mapped shares have no local disk to exclude.
    if ($Root -notmatch '^([A-Za-z]):') { return }
    $letter = $Matches[1]
    try {
        $partitions = @(Get-Partition -DriveLetter $letter -ErrorAction Stop)
        if ($partitions.Count -eq 1 -and $null -ne $partitions[0].DiskNumber) { return $partitions[0].DiskNumber }
    } catch { Write-Verbose "No partition behind ${letter}: $($_.Exception.Message)" }
    if ($Verify) {
        # A failed storage query cannot establish that a local source is safe to erase.
        $type = try { [IO.DriveInfo]::new($letter + ':\').DriveType } catch { 'Unknown' }
        if ($type -notin 'Network', 'CDRom', 'Ram') {
            throw "Cannot identify the source disk for drive $letter. Nothing was erased."
        }
    }
}

function Assert-ImageFile([string]$Path, [int]$Index) {
    # The quick check (header, a few chunk checksums), once per file version: the final check before diskpart reuses
    # the wizard's result unless the file changed. No full read: the deploy goes straight to applying the image.
    $stamp = Get-ImageFileKey -ImagePath $Path
    if (-not $stamp) { throw 'Cannot identify the selected image. Nothing was erased.' }
    # Recheck the verdict even when the quick check was cached before confirmation.
    Assert-ImageCheckPassed -ImagePath $Path -Key $stamp
    $key = "$Path|$Index|$stamp"
    if (-not $script:ImageChecks.ContainsKey($key)) {
        # No progress step: this runs while the wizard waits, and a step there would replace "Waiting for the operator",
        # so the progress window would cover the wizard (2026-12-17, HP Pavilion).
        $check = Test-ImageFile -Path $Path -Index $Index
        if (-not $check.Ok) {
            Write-DeployLog "Image check, $Path index $($Index): $($check.Problem)" -Level ERROR
            throw "The image can't be used: $($check.Problem). Nothing was erased. Copy the image again."
        }
        Write-DeployLog "Image check, $([IO.Path]::GetFileName($Path)) index $($Index): $($check.Checked)"
        $script:ImageChecks[$key] = -not $check.MissingIntegrity
    }
    $key
}

function Assert-JoinAccount($Answer) {
    # Signs in to the domain with the join account now (Test-JoinAccount). A refused account stops the deploy before
    # the disk is wiped; a domain WinPE cannot reach is only logged, and the join is left to Windows as before.
    if ($Answer.Membership -ne 'Domain' -or -not $Answer.JoinPasswordFile) { return }
    $account = (Resolve-JoinAccount -Answer $Answer).Account
    $password = Get-DeploySecret -RelativePath $Answer.JoinPasswordFile -Answer $Answer -Label "password of the join account $account"
    $check = Test-JoinAccount -Domain $Answer.Domain -Account $account -Password $password
    if (-not $check.Cached) {
        switch ($check.Result) {
            'Passed'     { Write-DeployLog "Join account $account signed in to $($Answer.Domain)" }
            'NotChecked' { Write-DeployLog "Join account $account not checked: $($check.Reason)" -Level WARN }
            default      { Write-DeployLog "The domain $($Answer.Domain) refused the join account $($account): $($check.Reason) (error $($check.Code)). Fix the account or its password in the template, then copy it to the media." -Level ERROR }
        }
    }
    if ($check.Result -eq 'Refused') {
        # A typed password is asked again on the next try (the wizard's Next), not reused.
        Clear-TypedSecret $Answer.JoinPasswordFile
        throw "The domain refused the join account $account ($($check.Reason)). Fix it in the template." }
}

function Get-DeployImageName($Answer) {
    # What the dashboard and deployed.json call the image.
    if ($Answer.ImageSource -eq 'Microsoft') { "$(Get-MicrosoftEditionLabel $Answer.ImageEdition) (Microsoft)" } else { "$($Answer.ImageFile)" }
}

$script:MicrosoftImages = @{}   # Resolve-MicrosoftImage results by edition and language, once per WinPE start

function Resolve-MicrosoftImage([string]$Root, $Answer) {
    # Windows from Microsoft (MicrosoftImage.psm1): the newest Windows 11 install file for the template's edition and
    # system language, from the live catalog or the copy the console saved (content root, then this boot image).
    # Stops the deploy, with nothing erased, when there is no catalog or this PC can't reach Microsoft's download
    # server (no network, a proxy, a firewall).
    $language = Get-MicrosoftImageLanguage $Answer
    $key = "$($Answer.ImageEdition)|$language"
    if ($script:MicrosoftImages.ContainsKey($key)) { return $script:MicrosoftImages[$key] }
    $label = Get-MicrosoftEditionLabel $Answer.ImageEdition
    $catalog = try {
        Get-WindowsCatalog -CachePaths @([IO.Path]::Combine($Root, 'config', 'windows-catalog.xml'), [IO.Path]::Combine($PSScriptRoot, 'config', 'windows-catalog.xml')) `
            -Live { if (-not (Get-Command expand.exe -ErrorAction SilentlyContinue)) { throw 'this WinPE has no expand.exe' }; Get-LiveWindowsCatalog -WorkFolder $env:TEMP }
    } catch {
        Write-DeployLog $_.Exception.Message -Level ERROR
        throw "No list of Windows downloads from Microsoft. Nothing was erased: check this PC's network, or update the stick from the console."
    }
    foreach ($p in @($catalog.Problems)) { Write-DeployLog $p -Level WARN }
    $pick = Select-WindowsCatalogFile -Entries $catalog.Entries -Edition $Answer.ImageEdition -Language $language
    if (-not $pick) { throw "Microsoft's catalog has no $label download. Nothing was erased." }
    if ($pick.Fallback) { Write-DeployLog "Microsoft has no $label download in $language`: using $($pick.Language)" -Level WARN }
    $file = $pick.File
    $reach = Test-WindowsFileReachable -File $file
    if (-not $reach.Ok) {
        Write-DeployLog "Microsoft's download server ($(([uri]$file.Url).Host)) can't be reached from this PC: $($reach.Problem)" -Level ERROR
        throw "This PC can't download Windows from Microsoft. Nothing was erased: check its network (internet, proxy, firewall)."
    }
    $build = "$($file.Build.Build).$($file.Build.Revision)"
    Write-DeployLog ("Windows from Microsoft: {0} {1}, build {2}, {3} ({4:N1} GB), catalog from {5}" -f $label, $pick.Language, $build, $file.FileName, ($file.Size / 1GB), $catalog.Source)
    $result = [pscustomobject]@{
        File        = $file
        Edition     = $Answer.ImageEdition
        Language    = $pick.Language
        # The disk holds the download and Windows applied from it: about three times the download, plus the download.
        NeededBytes = [int64]($file.Size * 4)
        Text        = "{0} {1}, build {2}, downloaded from Microsoft ({3:N1} GB)" -f $label, $pick.Language, $build, ($file.Size / 1GB)
    }
    $script:MicrosoftImages[$key] = $result
    $result
}

function Get-DeployPlan($Root, $Answer, $Hardware, [switch]$ChoosingDisk) {
    # Everything that must be found before the disk is wiped. The wizard calls this each time an answer file is picked,
    # so a problem (missing image, no disk, a wrong join password) shows there.
    # No Windows 11 hardware check: Windows is installed on any PC.
    # Passwords not on the media were typed on the wizard's Passwords page; Get-DeploySecret says which one is missing.
    $microsoft = $null
    if ($Answer.ImageSource -eq 'Microsoft') {
        # No golden image: Windows is downloaded from Microsoft after the disk is partitioned. Which file, and that
        # this PC can reach it, is settled now, before anything is erased.
        $microsoft = Resolve-MicrosoftImage -Root $Root -Answer $Answer
        $imagePath = ''
        $sizeKey = "Microsoft|$($microsoft.File.FileName)"
    } else {
        $imagePath = Resolve-ContentPath $Root $Answer.ImageFile
        if ($Answer.ImageVersion) {
            # Pinned to an earlier version kept in Images\Previous.
            $imagePath = Get-ImageVersionPath -ImagePath $imagePath -Version $Answer.ImageVersion
            Write-DeployLog "Image version $($Answer.ImageVersion): $imagePath"
        }
        if (-not (Test-Path -LiteralPath $imagePath -PathType Leaf)) { throw "Image not found: $imagePath" }
        # At a site with its own copy (Deploy Settings > Site copies): that copy, when it is the same file.
        $imagePath = Get-NearestCopy $imagePath
        $sizeKey = Assert-ImageFile -Path $imagePath -Index $Answer.ImageIndex
    }

    # The disk Windows goes on: the first internal disk, never the USB stick or the disk holding the content.
    # The wizard preselects it; the operator can still pick another (kept here on the next pass).
    $exclude = @(Get-ContentDiskNumber $Root; if ($imagePath) { Get-ContentDiskNumber $imagePath })
    # Thunderbolt/USB4 drives report bus NVMe like the SSD inside: Windows' media type tells them apart.
    $external = @(Get-ExternalDiskNumbers)
    $target = Resolve-TargetDisk -Disks @(Get-Disk) -Requested $Answer.DiskNumber -Exclude $exclude -External $external
    if (-not $target.Disk -and -not $script:PeDriversLoaded) {
        # No internal disk: load the storage drivers on the stick or share (Drivers\_WinPE) and look again, once.
        $script:PeDriversLoaded = $true
        if (Import-WinPEDrivers -Folder (Join-Path $Root 'Drivers\_WinPE')) {
            $exclude = @(Get-ContentDiskNumber $Root; if ($imagePath) { Get-ContentDiskNumber $imagePath })
            $external = @(Get-ExternalDiskNumbers)
            $target = Resolve-TargetDisk -Disks @(Get-Disk) -Requested $Answer.DiskNumber -Exclude $exclude -External $external
        }
    }
    if (-not $target.Disk -and $Answer.DiskNumber -ge 0) {
        # The disk the operator picked is gone: say so, never put another disk in its place.
        Write-DeployLog $target.Reason -Level ERROR
        throw $target.Short
    }
    if (-not $target.Disk) {
        # Logged once, however often the wizard's Next is pressed; the wizard shows the short line.
        if (-not $script:NoDiskLogged) {
            $script:NoDiskLogged = $true
            Write-DeployLog $target.Reason -Level ERROR
            foreach ($d in @(Get-DevicesWithoutDriver)) { Write-DeployLog "No driver in WinPE for: $d" -Level WARN }
        }
        throw $target.Short
    }
    if ($script:DiskNotes[$Answer.Name] -ne $target.Reason) {
        Write-DeployLog "Target disk: $(Format-DiskChoice $target.Disk), $($target.Reason)" -Level $(if ($target.Disk.Number -in $external) { 'WARN' } else { 'INFO' })
    }
    $Answer.DiskNumber = $target.Disk.Number
    $script:DiskNotes[$Answer.Name] = $target.Reason
    # Two or more internal disks with no ID or serial and the same model, bus and size can't be told apart: never
    # guess, the operator picks in the wizard. Assert-DeployTarget refuses an unpicked one.
    $lookalikes = @(Get-DiskLookalikes -Disk $target.Disk -Disks @($target.Choices))
    $sameLooking = @(if ($lookalikes) { @($target.Disk) + $lookalikes | Sort-Object Number })
    if ($sameLooking -and $script:DiskNotes["$($Answer.Name)|same"] -ne "$($sameLooking.Number)") {
        $script:DiskNotes["$($Answer.Name)|same"] = "$($sameLooking.Number)"
        Write-DeployLog (Format-SameLookingDisks -Disks $sameLooking) -Level WARN
    }

    # Hardware check before anything is erased: the disk must hold the image; little memory or room only warns.
    # No TPM or other Windows 11 check.
    if ($null -eq $script:RamBytes) { $script:RamBytes = try { [int64](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory } catch { [int64]0 } }
    if (-not $script:ImageSizes.ContainsKey($sizeKey)) {
        $script:ImageSizes[$sizeKey] = if ($microsoft) { $microsoft.NeededBytes } else { Get-ImageAppliedSize -ImagePath $imagePath -Index $Answer.ImageIndex }
    }
    # In the wizard this is only a default. Let the operator select a larger disk before checking capacity.
    if (-not $ChoosingDisk) {
        $hwCheck = Get-DeployHardwareCheck -DiskBytes $target.Disk.Size -ImageBytes $script:ImageSizes[$sizeKey] -RamBytes $script:RamBytes
        if ($hwCheck.Stop) { Write-DeployLog $hwCheck.Stop -Level ERROR; throw $hwCheck.Stop }
    }

    # The domain join account is checked now, before the disk is wiped: a wrong password would otherwise only show
    # after the restart.
    Assert-JoinAccount -Answer $Answer

    $driverRoot = Resolve-ContentPath $Root $Answer.DriverRoot
    $driverMatch = Resolve-DriverPack -Identity $Hardware -CatalogPath (Join-Path $Root 'config\driver-catalog.json') -DriverRoot $driverRoot -WinPEDriverRoot (Join-Path $Root 'Drivers\_WinPE') -Detailed

    # The wizard offers every application in the library, not only the answer file's.
    $appRoot = Resolve-ContentPath $Root $Answer.AppLocation
    $available = @(Get-AppPackNames -AppRoot $appRoot)

    # The name's serial is found by itself: when the answer file's query gives nothing or a maker's filler text
    # ('Chassis Serial Number' on HP Pavilions), the first real serial from the BIOS, case, product or motherboard.
    $namingSerial = Get-PcSerial
    if (-not $namingSerial) { $namingSerial = $Hardware.Serial }
    $wmiValue = try { Get-WmiNamingValue -Query $Answer.WmiQuery } catch { Write-DeployLog "WMI naming query failed: $($_.Exception.Message)" -Level WARN; $namingSerial }
    if ($wmiValue -and -not (Test-UsableSerial $wmiValue)) { Write-DeployLog "WMI naming query gave '$wmiValue', filler text the maker left: naming from serial '$namingSerial' instead." }
    if (-not $wmiValue) { $wmiValue = $namingSerial }

    # Extra summary lines, shown before ERASE in the wizard and on the console.
    $bl = $Answer.BitLocker
    $reason = @(
        if ($target.Disk.Number -in $external) { 'Windows reports external or removable media. Select the disk explicitly.' }
    ) -join ' '
    $details = @(
        if (-not $microsoft -and -not $script:ImageChecks[$sizeKey]) { 'Warning: No integrity table. Only image readability can be checked.' }
        "BitLocker:    $(if ($bl.Enabled) { "TPM, XtsAes256, at first boot" } else { 'off' })"
    )

    [pscustomobject]@{
        ConfirmationReason = $reason
        ExternalDisks = $external
        StagingBytes = [int64]0
        TargetDisk    = $target.Disk
        TargetDisks   = $target.Choices
        SameLookingDisks = $sameLooking
        ImageKey      = $sizeKey
        ImageBytes    = $script:ImageSizes[$sizeKey]
        RamBytes      = $script:RamBytes
        ImagePath     = $imagePath
        MicrosoftImage = $microsoft
        DriverMatch   = $driverMatch
        DriverPack    = Get-NearestCopy "$($driverMatch.FullPath)"
        DriverRoot    = $driverRoot
        AppRoot       = $appRoot
        AvailableApps = $available
        WmiValue      = $wmiValue
        DefaultName   = Resolve-ComputerName -Answer $Answer -WmiValue $wmiValue -Serial $namingSerial
        NameSource    = "template, $($Answer.NamingMode)"
        Details       = $details
    }
}

function Get-DeployStagingBytes($Content, $AppRoot) {
    # Count selected packs after the wizard edits them, before opening DiskPart.
    $folders = @(
        foreach ($app in $Content.Apps) { Join-Path $AppRoot $app.name }
        foreach ($task in $Content.Tasks) { if ($task.Phase -in 'FIRSTBOOT','FIRSTLOGON') { $task.Folder } }
    )
    [int64]$bytes = 0
    foreach ($folder in $folders) {
        foreach ($file in Get-ChildItem -LiteralPath $folder -Recurse -File -Force -ErrorAction Stop) {
            $bytes += [int64]([Math]::Ceiling($file.Length / 4096.0) * 4096)
        }
    }
    $bytes
}

function Assert-DeployTarget($Answer, $DeployPlan, [string]$Root) {
    # Recheck the exact disk the operator confirmed. Resolve-TargetDisk can suggest a different disk
    # during planning, but a replacement at the same number must never inherit that confirmation.
    $expected = $DeployPlan.TargetDisk
    $number = $Answer.DiskNumber
    if (-not $expected -or $null -eq $number -or $expected.Number -ne $number) {
        throw 'The target disk does not match the deployment plan. Nothing was erased.'
    }
    $path = $DeployPlan.ImagePath
    if ($DeployPlan.MicrosoftImage) {
        # Downloaded after partitioning: the file and the room it needs were settled by Resolve-MicrosoftImage.
        $imageBytes = $DeployPlan.ImageBytes
    } else {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Image no longer available: $path. Nothing was erased." }
        $key = Assert-ImageFile -Path $path -Index $Answer.ImageIndex
        if ($key -ne $DeployPlan.ImageKey) { throw 'The selected image changed after confirmation. Nothing was erased.' }
        $imageBytes = Get-ImageAppliedSize -ImagePath $path -Index $Answer.ImageIndex -VerifyIndex
        if ($imageBytes -le 0) {
            throw 'The selected image size can no longer be verified. Nothing was erased.'
        }
    }
    $exclude = @(Get-ContentDiskNumber $Root -Verify; if ($path) { Get-ContentDiskNumber $path -Verify })
    $all = @(Get-Disk -ErrorAction Stop)
    $current = @(Select-TargetDisks -Disks @($all | Where-Object { $_ -and $_.Number -eq $number }) -Exclude $exclude)
    if ($current.Count -ne 1 -or $current[0].Number -ne $number -or $current[0].IsOffline -or $current[0].IsReadOnly) {
        throw "Disk $number is missing or no longer a writable internal target. Nothing was erased."
    }
    $disk = $current[0]
    if ($disk.Size -le 0) { throw "Cannot verify the capacity of disk $number. Nothing was erased." }
    # Some RAID/VMD volumes report neither an ID nor a serial number: the model name, bus and size then tell it from
    # another disk (Get-DiskChangeReason).
    if (Get-DiskChangeReason -Expected $expected -Current $disk) {
        throw "Disk $number changed or its identity could not be verified. Nothing was erased."
    }
    $lookalikes = @(Get-DiskLookalikes -Disk $expected -Disks $all)
    $picked = $Answer.PSObject.Properties['DiskPicked'] -and $Answer.DiskPicked
    $externalNow = @(Get-ExternalDiskNumbers)
    $wasExternal = $number -in @($DeployPlan.ExternalDisks)
    if (($wasExternal -and -not $picked) -or ($number -in $externalNow -and -not $wasExternal)) {
        throw "Disk $number reports external media. Review the disk in the wizard. Nothing was erased."
    }
    if ($lookalikes -and -not $picked) {
        Write-DeployLog (Format-SameLookingDisks -Disks (@($disk) + $lookalikes)) -Level ERROR
        throw "Disks $(@(@($disk) + $lookalikes | Sort-Object Number | ForEach-Object Number) -join ' and ') look the same. Nothing was erased: pick the disk in the wizard."
    }
    if (-not (Test-DiskHasId $expected)) {
        $how = if ($lookalikes) { "picked by the operator among disks that look the same ($(@($lookalikes.Number) -join ', '))" } else { 'checked by its model, bus and size instead' }
        Write-DeployLog "Disk $number reports no ID or serial number ($(Get-DiskModelKey $expected)): $how" -Level WARN
    }
    $check = Get-DeployHardwareCheck -DiskBytes $disk.Size -ImageBytes $imageBytes -RamBytes $DeployPlan.RamBytes -StagingBytes $DeployPlan.StagingBytes
    if ($check.Stop) { throw $check.Stop }
    if ($DeployPlan.ImageBytes -gt 0 -and $imageBytes -ne $DeployPlan.ImageBytes) {
        throw 'The selected image changed after confirmation. Nothing was erased.'
    }
}

function Assert-EraseTargets([object[]]$Disks, [string]$Root, [switch]$Recheck) {
    # Erase this PC: the same final check as a deploy (Assert-DeployTarget), right before diskpart clean all, on every
    # disk the operator confirmed. Each one must still be there at its number, internal, not
    # the disk holding the stick or share content, and the same disk (Get-DiskChangeReason: ID and serial, or model, with bus
    # and size). Anything else stops the erase with nothing erased.
    $confirmed = @($Disks | Where-Object { $_ })
    if (-not $confirmed) { throw 'No disk to erase. Nothing was erased.' }
    $exclude = @(Get-ContentDiskNumber $Root -Verify)
    $external = @(Get-ExternalDiskNumbers)
    $targets = @(Select-TargetDisks -Disks @(Get-Disk -ErrorAction Stop) -Exclude ($exclude + $external) |
        Where-Object { -not $_.IsReadOnly -and -not $_.IsOffline })
    foreach ($d in $confirmed) {
        $now = @($targets | Where-Object { $_.Number -eq $d.Number })
        if ($Recheck) {
            if ($now.Count -ne 1 -or (Get-DiskChangeReason -Expected $d -Current $now[0])) {
                throw "Disk $($d.Number) is missing, changed or no longer safe to erase."
            }
            continue
        }
        if ($now.Count -ne 1) { throw "Disk $($d.Number) is missing or no longer an internal disk that can be erased. Nothing was erased." }
        if (Get-DiskChangeReason -Expected $d -Current $now[0]) { throw "Disk $($d.Number) changed or its identity could not be verified. Nothing was erased." }
        if (-not (Test-DiskHasId $d)) { Write-DeployLog "Disk $($d.Number) reports no ID or serial number ($(Get-DiskModelKey $d)): checked by its model, bus and size instead" -Level WARN }
    }
    if ($Recheck) { return }
    # A disk that showed up after the confirmation is not erased: the operator did not see it.
    foreach ($extra in @($targets | Where-Object { $_.Number -notin @($confirmed | ForEach-Object Number) })) {
        Write-DeployLog "Disk $($extra.Number) ($(Format-DiskChoice $extra)) was not on the confirmed list: not erased" -Level WARN
    }
    Write-DeployLog "Erase this PC: disk(s) $(@($confirmed | ForEach-Object Number) -join ', ') checked again before the erase"
}

function Get-DeployContent($Root, $Answer, $DeployPlan, $Hardware, [string]$ComputerName) {
    # What goes on the disk, all checked before it is wiped: the driver pack (its name for the dashboard), the
    # applications and tasks for this PC, the passwords and the unattend Windows Setup will read.
    # The pack's name from its main share path: DeployPlan.DriverPack may be the site copy's.
    $driverMatch = $DeployPlan.DriverMatch; $driverPack = "$($driverMatch.FullPath)"; $driverRoot = $DeployPlan.DriverRoot
    $driverPackName = if (-not $driverPack) { 'inbox only' } elseif ($driverPack.StartsWith($driverRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { $driverPack.Substring($driverRoot.TrimEnd('\').Length).TrimStart('\') } else { $driverPack }
    Set-DeployStatus -Fields @{ driverPack = $driverPackName; driverStatus = "$($driverMatch.Status)" }   # driverStatus: the Unknown Models report
    if (-not $driverPack) { Set-DeployStatus -Warning "No driver pack for $($Hardware.Maker) $($Hardware.Model)" }

    # Applications are checked now, before the disk is wiped.
    # Apps limited to other makers or models (Dell Command Update on a Lenovo) are left out.
    $apps = @($answer.Applications | ForEach-Object { Get-AppDefinition -AppRoot $DeployPlan.AppRoot -Name $_ } | Where-Object {
        if (Test-PackRequirement -Definition $_ -Identity $Hardware) { return $true }
        Write-DeployLog "Skipping application $($_.name): it is for $((@($_.requirements.makers) + @($_.requirements.models)) -join ', ') only"
        $false
    })
    # So are the task library's scripts: a missing or broken one stops here, not halfway through.
    $taskRoot = Resolve-ContentPath $root $answer.TaskLocation
    $deployTasks = @(Resolve-DeployTasks -Answer $answer -TaskRoot $taskRoot -Identity $Hardware -OnSkip { param($m) Write-DeployLog $m })
    if ($deployTasks) { Write-DeployLog "Tasks: $(($deployTasks | ForEach-Object { "$($_.Name) ($($_.Phase))" }) -join ', ')" }

    $joinPassword  = if ($answer.Membership -eq 'Domain') { Get-DeploySecret -RelativePath $answer.JoinPasswordFile -Answer $answer -Label 'join account password' } else { $null }
    if ($answer.Membership -eq 'Domain') {
        # CORP\svc typed as the user name with another account's domain: the user name wins (Resolve-JoinAccount).
        $joinNote = (Resolve-JoinAccount -Answer $answer).Note
        if ($joinNote) { Write-DeployLog $joinNote -Level WARN }
    }
    $adminPassword = if ($answer.EnableAdministrator) { Get-DeploySecret -RelativePath $answer.AdminPasswordFile -Answer $answer -Label 'local Administrator password' } else { $null }

    # The unattend is built and checked now, before the disk is wiped: a setting Windows Setup rejects would only show
    # after the restart, as "could not parse or process the unattend answer file" at Getting ready.
    # FIRSTLOGON tasks run through Run-LogonTask.ps1 in C:\ProgramData\ImagingTool\Tasks, which
    # stays after first boot clears C:\Temp, so they get the same timeout, success codes and log as FIRSTBOOT tasks.
    $logonCount = @($deployTasks | Where-Object Phase -eq 'FIRSTLOGON').Count
    $logonCommands = @(for ($i = 0; $i -lt $logonCount; $i++) { Get-LogonTaskCommand -Index $i })
    $unattendXml = New-UnattendXml -Answer $answer -ComputerName $ComputerName -JoinPassword $joinPassword -AdminPassword $adminPassword -LogonCommands $logonCommands
    $unattendProblems = @(Test-UnattendXml -Xml $unattendXml)
    if ($unattendProblems) {
        foreach ($up in $unattendProblems) { Write-DeployLog "Windows settings (unattend.xml): $up" -Level ERROR }
        throw "Windows would reject these settings: $($unattendProblems[0]) Nothing was erased."
    }

    [pscustomobject]@{
        DriverPackName = $driverPackName
        Apps           = $apps
        Tasks          = $deployTasks
        UnattendXml    = $unattendXml
    }
}
