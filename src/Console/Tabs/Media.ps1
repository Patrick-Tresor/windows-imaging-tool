# Media tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

$ui.LstMediaPacks.Add_SelectionChanged({ Update-MediaPackTotal })
# The stick type picked last time on this PC (console.json).
if ($config.PSObject.Properties['mediaFromShare'] -and $config.mediaFromShare) { $ui.RdoMediaShare.IsChecked = $true }
$onMediaKind = {
    Invoke-Safely {
        Update-MediaKind
        $c = Get-ConsoleConfig
        $c | Add-Member -NotePropertyName mediaFromShare -NotePropertyValue ($ui.RdoMediaShare.IsChecked -eq $true) -Force
        Save-ConsoleConfig $c
    }
}
$ui.RdoMediaFull.Add_Checked($onMediaKind)
$ui.RdoMediaShare.Add_Checked($onMediaKind)
$ui.BtnUsbRefresh.Add_Click({ Invoke-Safely { Update-UsbDisks } })

function Show-StickCheck {
    # Check the stick: a plugged-in stick this tool built against the content root, for the answer files and driver
    # packs it holds. The list opens in the Details window.
    if (-not (Test-RootReady)) { return }
    $roots = @(Get-DeployStickRoots)
    if (-not $roots) { Show-Error 'No stick built by this tool is plugged in. Its DEPLOY partition needs a drive letter: click Refresh after plugging it in.'; return }
    $stick = $roots[0]
    $d = $ui.CmbUsb.SelectedItem
    if ($d -and $roots.Count -gt 1) {
        foreach ($r in $roots) {
            $n = try { (Get-Partition -DriveLetter $r.Substring(0, 1) -ErrorAction Stop).DiskNumber } catch { $null }
            if ($null -ne $n -and $n -eq $d.Number) { $stick = $r }
        }
    }
    if (Test-NetworkStick -StickRoot $stick) {
        Set-Status "$stick is a WinPE-only stick: it loads the answer files, images, drivers and apps from the share at deploy, so there is nothing on it to compare."
        return
    }
    $on = Get-StickContentChoice -StickRoot $stick
    $names = @($on.AnswerFiles | Where-Object { [IO.File]::Exists([IO.Path]::Combine($script:root, 'AnswerFiles', "$_.xml")) })
    if (-not $names) { Show-Error "None of the answer files on $stick ($(@($on.AnswerFiles) -join ', ')) is in $script:root\AnswerFiles, so there is nothing to compare it with."; return }
    Set-Status "Checking $stick against $script:root..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names -DriverPacks @($on.DriverPacks)
        $plan = Get-MediaCopyPlan -ContentRoot $script:root -Folders $content.Folders -Files $content.Files -Exclude $content.Exclude
        $check = Compare-StickContent -Plan $plan -StickRoot $stick
    } finally { $window.Cursor = $null }
    $text = Format-StickCheck -Check $check -StickRoot $stick -ContentRoot $script:root
    $gone = @($on.AnswerFiles | Where-Object { $names -notcontains $_ })
    if ($gone) { $text += [Environment]::NewLine + [Environment]::NewLine + "Answer files on the stick that the content root no longer has: $($gone -join ', ')" }
    $verdict = if ($check.UpToDate) { "$stick matches the content root." } else { "$stick is not up to date: $(@($check.Missing).Count) missing, $(@($check.Changed).Count) changed. Build media updates it." }
    Set-Status $verdict
    Show-DetailsWindow -Owner $window -Title 'Check the stick' -Heading $verdict -Lines @($text)
    if (-not $check.UpToDate -and (Confirm-Action "$verdict`n`nUpdate it now? Build media updates the stick in place (only what changed).")) { Select-StickForUpdate -StickRoot $stick }
}
$ui.BtnStickCheck.Add_Click({ Invoke-Safely { Invoke-StickCheckOrUpdate } })
$ui.CmbUsb.Add_SelectionChanged({ Invoke-Safely { Update-UsbMode } })
$ui.PwdWinPE.Add_PasswordChanged({ Update-WinPEPasswordAgain })
$ui.BtnAdkCheck.Add_Click({ Invoke-Safely { $s = Update-AdkStatus; Set-Status $(if ($s.Ready) { 'Windows ADK and WinPE add-on found' } else { 'Windows ADK or WinPE add-on missing' }) } })
$ui.BtnAdkDownload.Add_Click({ Invoke-Safely { Start-Process (Get-AdkDownloadUrl) } })

$ui.BtnBuild.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build media on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return }
    $settingsPath = Join-Path $script:root 'config\deploy-settings.json'
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"), '-SettingsPath', (ConvertTo-Arg $settingsPath))

    $disk = $ui.CmbUsb.SelectedItem
    if (-not $disk) { Set-Status 'No USB stick selected. Plug one in (under 150 GB) and click Refresh.'; return }
    # A stick always has a WinPE password: the answer files' passwords and the key that decrypts them are on it.
    $pePw = $ui.PwdWinPE.Password
    if (-not $pePw) { Show-Error 'Type the WinPE password. Every stick needs one: it locks the passwords on the stick.'; [void]$ui.PwdWinPE.Focus(); return }
    if ($pePw -ne $ui.PwdWinPE2.Password) { Show-Error 'The two WinPE passwords are not the same.'; [void]$ui.PwdWinPE2.Focus(); return }
    if ($pePw.Length -lt 8) { Show-Error 'The WinPE password needs at least 8 characters.'; [void]$ui.PwdWinPE.Focus(); return }
    $fromShare = $ui.RdoMediaShare.IsChecked -eq $true
    if ($fromShare) {
        # WinPE only: the share must be set, its account usable at deploy, and hold answer files. A share this PC
        # can't read is not a stop: the deploy uses the share account, which this Windows account may not have.
        $share = Get-MediaShare
        $shareNames = @(); $unreachable = $false
        if ($share) {
            try {
                if ([IO.Directory]::Exists($share)) {
                    $af = [IO.Path]::Combine($share, 'AnswerFiles')
                    if ([IO.Directory]::Exists($af)) { $shareNames = @([IO.Directory]::GetFiles($af, '*.xml') | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) }) }
                } else { $unreachable = $true }
            } catch { $unreachable = $true }
        }
        $problems = @(Get-NetworkStickProblems -Settings (Get-DeploySettings -ContentRoot $script:root) -ShareAnswerFiles $shareNames -ShareUnreachable:$unreachable)
        if ($problems) { Show-Error $problems[0]; return }
        $text = if ($disk.Ours) { "USB disk $($disk.Label) becomes a WinPE-only stick: WinPE is replaced and any images, drivers and apps on it are deleted (its Logs folder is kept)." }
            else { "Everything on USB disk $($disk.Label) will be erased." }
        $text += "`n`nAt deploy it loads everything from $share, so the PC needs a network cable."
        if ($unreachable) { $text += " This PC can't open $share right now, so its answer files were not checked." }
        if (-not (Confirm-Action "$text`n`nContinue?")) { return }
    } else {
        # Check the answer files and their images before erasing the stick: without them it boots but can't deploy.
        $names = @($ui.LstMediaAnswers.SelectedItems | ForEach-Object Name)
        if (-not $names) { Show-Error 'Check at least one answer file to put on the USB stick. It says which image the stick deploys.'; return }
        # Every pack checked: the whole driver folder, as before. Otherwise only the checked packs.
        $packArgs = @{}
        $allPacks = @($ui.LstMediaPacks.Items)
        $packs = @($ui.LstMediaPacks.SelectedItems | ForEach-Object Path)
        if ($allPacks -and $packs.Count -lt $allPacks.Count) { $packArgs.DriverPacks = $packs }
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names @packArgs
        if ($content.Problems) { Show-Error ("The USB stick would not deploy:`n`n" + ($content.Problems -join "`n`n")); return }
        if ($allPacks -and -not $packs -and -not (Confirm-Action 'No driver packs are checked, so PCs deployed from this stick get Windows inbox drivers only. Continue?')) { return }
        if ($disk.Ours) {
            if (-not (Confirm-Action "USB disk $($disk.Label) is updated in place: WinPE is replaced, changed files are copied and files the new content no longer has are deleted (its Logs folder is kept). Continue?")) { return }
        } elseif (-not (Confirm-Action "Everything on USB disk $($disk.Label) will be erased. Continue?")) { return }
    }
    # Deployments the stick holds go to the dashboard first: erasing it would lose them.
    $dashFolder = Get-DashboardFolder
    if ($dashFolder) { Import-StickDashboard $dashFolder }
    $buildArgs += @('-Target', 'Usb', '-UsbDiskNumber', $disk.Number, '-Force')
    if ($disk.Ours) { $buildArgs += '-UpdateOnly' }
    if ($fromShare) { $buildArgs += '-ContentFromShare' }
    else { $buildArgs += @('-ContentSource', (ConvertTo-Arg $script:root), '-AnswerFiles', ($names -join ',')) }
    if (-not $fromShare -and $packArgs.ContainsKey('DriverPacks')) {
        if ($packs) { $buildArgs += @('-DriverPacks', (ConvertTo-Arg ($packs -join '|'))) } else { $buildArgs += '-NoDriverPacks' }
    }
    # WinPE password: checked here, handed to the build in a file in %TEMP% that the build deletes once read
    # (a command line argument would show in the process list).
    # Required (checked before anything is asked, see the top of this handler).
    $pwFile = Join-Path $env:TEMP ("winpe-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($pwFile, $ui.PwdWinPE.Password, (New-Object Text.UTF8Encoding($false)))
    try { Save-WinPEPassword -Password $pePw; $script:winPeSaved = $pePw; Update-WinPEPasswordAgain } catch { }
    $buildArgs += @('-WinPEPasswordFile', (ConvertTo-Arg $pwFile))

    # Its own hidden process: the build takes minutes and must not freeze the console. The Progress window shows
    # each step; the build's log (Open log) has every line.
    $job = Start-ConsoleJob -Name 'media-build' -ArgumentList $buildArgs -Hidden
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title "Building USB stick $($disk.Label)" -Hidden
    Set-Status 'Media build started. The Build progress window shows each step.'
} })
