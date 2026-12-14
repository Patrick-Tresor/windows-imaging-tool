# Media tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-MediaPacks {
    # The Media tab's driver pack list: keeps what was checked or unchecked by hand; a pack that is new since last
    # time is checked when a PC you have uses it (the Dashboard's deployments and the agents' check-ins,
    # Get-FleetDriverPackPaths), or always when no PC is known yet.
    $old = @{}
    foreach ($i in @($ui.LstMediaPacks.Items)) { $old[$i.Path] = $ui.LstMediaPacks.SelectedItems.Contains($i) }
    $packs = @(if (Test-ContentRoot $script:root) { Get-MediaDriverPacks -ContentRoot $script:root })
    $fleet = @(if ($packs) { try { Get-FleetDriverPackPaths -ContentRoot $script:root -StatusFolder (Get-DashboardFolder) } catch { } })
    $ui.LstMediaPacks.ItemsSource = $packs
    foreach ($p in $packs) {
        $want = if ($old.ContainsKey($p.Path)) { $old[$p.Path] } else { -not $fleet -or $p.Path -in $fleet }
        if ($want) { [void]$ui.LstMediaPacks.SelectedItems.Add($p) }
    }
    Update-MediaPackTotal
}

function Update-MediaPackTotal {
    $all = @($ui.LstMediaPacks.Items)
    $picked = @($ui.LstMediaPacks.SelectedItems)
    $size = [int64](($picked | Measure-Object Size -Sum).Sum)
    $ui.TxtMediaPacks.Text = if (-not $all) { 'No driver packs in the catalog yet.' }
                             else { '{0} of {1} packs, {2:N1} GB' -f $picked.Count, $all.Count, ($size / 1GB) }
}

function Update-MediaAnswers {
    # The Media tab's answer file list: keeps what was unchecked, checks answer files that are new since last time.
    $old = @{}
    foreach ($i in @($ui.LstMediaAnswers.Items)) { $old[$i.Name] = $ui.LstMediaAnswers.SelectedItems.Contains($i) }
    $choices = @(if (Test-ContentRoot $script:root) { Get-MediaAnswerChoices -ContentRoot $script:root })
    $ui.LstMediaAnswers.ItemsSource = $choices
    foreach ($c in $choices) {
        if (-not $old.ContainsKey($c.Name) -or $old[$c.Name]) { [void]$ui.LstMediaAnswers.SelectedItems.Add($c) }
    }
    Update-MediaKind
}

function Update-MediaKind {
    # Full stick: answer file and driver pack lists. WinPE only: no lists, the share it loads everything from instead.
    $fromShare = $ui.RdoMediaShare.IsChecked -eq $true
    $vis = if ($fromShare) { 'Collapsed' } else { 'Visible' }
    foreach ($n in 'LblMediaAnswers', 'PnlMediaAnswers', 'LblMediaPacks', 'PnlMediaPacks') { $ui[$n].Visibility = $vis }
    $share = if ($fromShare) { try { Get-ConfiguredShare } catch { '' } }
    $ui.TxtMediaShare.Visibility = if ($fromShare) { 'Visible' } else { 'Collapsed' }
    $ui.TxtMediaShare.Text = if (-not $share) { 'No network share yet: set it on the Deploy Settings tab first.' }
        else { "At deploy, WinPE maps $share and shows every template there, with the images, drivers and apps on that share. Build it on any PC; only the WinPE password and the Deploy Settings go on the stick." }
}

function Get-UsbDiskChoices {
    # Only USB sticks (Get-UsbDiskProblem: never an external hard drive with files on it) are ever offered for writing.
    Get-Disk -ErrorAction Stop | Where-Object { -not (Get-UsbDiskProblem -Disk $_) } | ForEach-Object {
        $disk = $_
        $volumes = @(Get-Partition -Disk $disk -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue)
        $deploy = @($volumes | Where-Object { $_.FileSystemLabel -eq 'DEPLOY' -and $_.DriveLetter })[0]
        [pscustomobject]@{
            Number = $disk.Number
            UniqueId = "$($disk.UniqueId)".Trim()
            Ours = Test-ToolStickLabels @($volumes | ForEach-Object FileSystemLabel)
            DeployRoot = if ($deploy) { "$($deploy.DriveLetter):\" } else { '' }
            Label = '{0}: {1} ({2:N1} GB)' -f $disk.Number, $disk.FriendlyName, ($disk.Size / 1GB)
        }
    }
}

function Get-SelectedDeployStickRoot($Disk) {
    if (-not $Disk -or -not $Disk.Ours -or -not $Disk.DeployRoot) { return '' }
    $target = Get-UsbTargetDisk -DiskNumber $Disk.Number -ExpectedUniqueId $Disk.UniqueId
    $deploy = @(Get-Partition -Disk $target -ErrorAction Stop | Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'DEPLOY' -and "$($_.DriveLetter):\" -eq $Disk.DeployRoot })
    if ($deploy.Count -eq 1 -and $Disk.DeployRoot -in @(Get-DeployStickRoots)) { $Disk.DeployRoot }
}

function Update-UsbDisks {
    if ($script:selfTest) { return }
    Show-UsbDisks @(Get-UsbDiskChoices)
}

$script:pendingUsbRefresh = $null
function Start-UsbDiskRefresh {
    # The Media tab's timed look at the sticks (every 5 s), in the background: Get-Disk and its volumes take a moment,
    # longer while a stick is busy, and froze the console each time. Opening the tab still looks at once.
    if ($script:selfTest -or $script:pendingUsbRefresh) { return }
    $script:pendingUsbRefresh = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'usb') -Arguments @($srcDir, ${function:Get-UsbDiskChoices}.ToString()) -Work {
        param($srcDir, $choices)
        if (-not (Get-Module UsbDisk)) { Import-Module ([IO.Path]::Combine($srcDir, 'UsbDisk.psm1')) -DisableNameChecking -ErrorAction Stop }
        if (-not (Get-Module MediaContent)) { Import-Module ([IO.Path]::Combine($srcDir, 'MediaContent.psm1')) -DisableNameChecking -ErrorAction Stop }
        # The same Get-UsbDiskChoices the tab uses when it opens.
        , @(& ([scriptblock]::Create($choices)))
    } -Done {
        param($result)
        $script:pendingUsbRefresh = $null
        if ($result.Error) {
            $script:nextConsoleRefresh.Usb = (Get-Date).AddSeconds(15)
            $ui.TxtUsbMode.Text = "USB device refresh failed. Retrying: $($result.Error)"
            return
        }
        if ($ui.Tabs.SelectedItem -ne $ui.TabMedia) { return }
        Show-UsbDisks @($result.Output | ForEach-Object { $_ })
    }
}

function Show-UsbDisks([object[]]$disks) {
    $was = $ui.CmbUsb.SelectedItem
    $disks = @($disks | Where-Object { $_ })
    $signature = ($disks | Sort-Object UniqueId | ForEach-Object { "$($_.UniqueId)|$($_.Number)|$($_.Ours)|$($_.DeployRoot)|$($_.Label)" }) -join ';'
    if ($signature -ne $script:usbSignature) {
        $script:usbSignature = $signature
        $ui.CmbUsb.ItemsSource = $disks
        $selected = @(if ($was) { $disks | Where-Object UniqueId -eq $was.UniqueId })[0]
        if ($selected) { $ui.CmbUsb.SelectedItem = $selected }
        elseif (-not $was -and $disks.Count -eq 1 -and -not $script:usbSelectionLost) { $ui.CmbUsb.SelectedIndex = 0 }
        if ($was -and -not $selected) { $script:usbSelectionLost = $true }
    }
    Update-UsbMode
    Update-StickButton
}

function Initialize-WinPEPassword {
    # The password of the last build, remembered for this Windows account: no typing it twice for every update.
    $script:winPeSaved = Read-WinPEPassword
    $ui.PwdWinPE.Password = $script:winPeSaved
    $ui.PwdWinPE2.Password = $script:winPeSaved
    Update-WinPEPasswordAgain
}

function Update-WinPEPasswordAgain {
    # "Again" only when the password is new or changed; the remembered one was already typed twice once.
    $same = $script:winPeSaved -and $ui.PwdWinPE.Password -eq $script:winPeSaved
    $ui.PnlWinPEAgain.Visibility = if ($same) { 'Collapsed' } else { 'Visible' }
    if ($same) { $ui.PwdWinPE2.Password = $script:winPeSaved }
    elseif ($ui.PwdWinPE2.Password -eq $script:winPeSaved) { $ui.PwdWinPE2.Password = '' }
}

function Update-UsbMode {
    # Says what Build media will do with the selected stick, in a few words: update one this tool built, or erase
    # any other. The tooltip names the stick.
    $d = $ui.CmbUsb.SelectedItem
    $ui.BtnBuild.IsEnabled = [bool]$d -and $script:usbBuildReady -ne $false
    $ui.BtnBuild.Content = if (-not $d) { 'Build USB' } elseif ($d.Ours) { 'Update USB' } else { 'Erase and build...' }
    $ui.TxtUsbMode.Text = if (-not $d -and $script:usbSelectionLost) { 'The selected USB stick was disconnected. Select the intended stick again.' }
        elseif (-not $d -and $ui.CmbUsb.Items.Count) { 'Select the intended USB stick.' }
        elseif (-not $d) { '' }
        elseif ($d.Ours) { "Disk $($d.Number) will be updated" }
        else { "Disk $($d.Number) will be erased" }
    $ui.TxtUsbMode.ToolTip = if ($d) { "$($d.Label)$(if ($d.Ours) { ': updated in place, nothing else on it changes.' } else { ': everything on it is erased before building.' })" } else { $null }
    $ui.TxtUsbMode.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $(if ($d -and -not $d.Ours) { 'WarningBrush' } else { 'MutedBrush' }))
}

function Get-SettingsChangedAt {
    # When Deploy Settings last changed something WinPE reads, or '' (Save-DeploySettingsPage).
    # Poll the share at most every 30 seconds. A save clears the cache to refresh the banner at once.
    $c = $script:settingsChangedCache
    if ($c -and $c.Root -eq $script:root -and ((Get-Date) - $c.At).TotalSeconds -lt 30) { return $c.Value }
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = try { Get-DeploySettings -ContentRoot $script:root } catch { $null }
    $v = if ($s -and $s.PSObject.Properties['winpeChangedAt']) { "$($s.winpeChangedAt)" } else { '' }
    $script:settingsChangedCache = [pscustomobject]@{ Root = $script:root; At = Get-Date; Value = $v }
    $v
}

function Update-StickButton {
    $disk = $ui.CmbUsb.SelectedItem
    $root = if ($disk -and $disk.Ours) { $disk.DeployRoot } else { '' }
    $msg = if ($root) { "$(Get-StaleStickMessage -Console $script:toolVersion -StickRoots @($root) -SettingsChanged (Get-SettingsChangedAt))" } else { '' }
    $ui.BtnStickCheck.IsEnabled = [bool]$root -and -not $script:stickComparison
    if ($msg) { $ui.TxtUsbMode.Text = $msg }
    $script:stickOld = $msg
    if ($msg) {
        $ui.BtnStickCheck.Style = $window.FindResource('Primary')
        $ui.BtnStickCheck.Content = 'Update selected stick'
        $ui.BtnStickCheck.ToolTip = $msg
    } else {
        $ui.BtnStickCheck.ClearValue([Windows.FrameworkElement]::StyleProperty)
        $ui.BtnStickCheck.Content = 'Check selected stick'
        $ui.BtnStickCheck.ToolTip = 'Compare the selected stick with the content root.'
    }
}

function Update-AdkStatus {
    # Shown on the Media tab; media builds and captures need the ADK and the WinPE add-on.
    $s = Get-AdkStatus
    $text = $s.Summary
    if ($s.Warnings) { $text += ' ' + ($s.Warnings -join ' ') }
    $ui.TxtAdk.Text = $text
    $ok = $s.Ready -and -not $s.Warnings
    $tone = if ($s.Ready) { if ($ok) { 'Success' } else { 'Warning' } } else { 'Error' }
    $ui.BrdAdk.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, "${tone}SoftBrush")
    $ui.BrdAdk.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, "${tone}LineBrush")
    $ui.BtnAdkDownload.Visibility = if ($s.Ready) { 'Collapsed' } else { 'Visible' }
    # The bar shows only when something is missing or worth a look; a ready ADK needs no green "all fine" line.
    $ui.BrdAdk.Visibility = if ($ok) { 'Collapsed' } else { 'Visible' }
    $script:usbBuildReady = [bool]$s.Ready
    Update-UsbMode
    $s
}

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

function Invoke-StickCheckOrUpdate {
    if (-not (Test-RootReady)) { return }
    $disk = $ui.CmbUsb.SelectedItem
    $stick = Get-SelectedDeployStickRoot $disk
    if (-not $stick) { $ui.TxtUsbMode.Text = 'Select a stick with a readable DEPLOY partition.'; return }
    if (Test-StickStale -Console $script:toolVersion -Stick (Get-StickToolVersion -StickRoot $stick) -SettingsChanged (Get-SettingsChangedAt)) {
        Start-UsbMediaBuild -Disk $disk -ExistingStickRoot $stick
        return
    }
    Show-StickCheck -Disk $disk -Stick $stick
}

function Show-StickCheck {
    param([Parameter(Mandatory)]$Disk, [Parameter(Mandatory)][string]$Stick)
    if (Test-NetworkStick -StickRoot $stick) {
        $ui.TxtUsbMode.Text = "$stick is a WinPE-only stick: it loads the templates, images, drivers and apps from the share at deploy, so there is nothing on it to compare."
        return
    }
    $on = Get-StickContentChoice -StickRoot $stick
    $templates = Get-TemplateFolder -Root $script:root
    $names = @($on.AnswerFiles | Where-Object { [IO.File]::Exists([IO.Path]::Combine($templates, "$_.xml")) })
    if (-not $names) { Show-Error "None of the templates on $stick ($(@($on.AnswerFiles) -join ', ')) is in $templates, so there is nothing to compare it with."; return }
    $ui.TxtUsbMode.Text = "Checking $stick against $script:root..."
    $ui.BtnStickCheck.IsEnabled = $false
    $context = @{ Root = $script:root; Stick = $Stick; Disk = $Disk; Gone = @($on.AnswerFiles | Where-Object { $names -notcontains $_ }) }
    $script:stickComparison = Start-ConsoleCall -Arguments @($srcDir, $context.Root, $Stick, $names, @($on.DriverPacks)) -Context $context -Work {
        param($src, $root, $stick, $names, $packs)
        $ErrorActionPreference = 'Stop'
        Import-Module (Join-Path $src 'MediaContent.psm1') -DisableNameChecking
        Import-Module (Join-Path $src 'MediaCopy.psm1') -DisableNameChecking
        Import-Module (Join-Path $src 'DriverPackFile.psm1') -DisableNameChecking
        $content = Get-MediaContent -ContentRoot $root -AnswerFiles $names -DriverPacks @($packs)
        if ($content.Problems) { throw ($content.Problems -join [Environment]::NewLine) }
        $plan = Get-MediaCopyPlan -ContentRoot $root -Folders $content.Folders -Files $content.Files -Exclude $content.Exclude
        # Only the folders a build packs into one .wim count as packed on the stick.
        $packFolders = @(Get-DriverPackFolders -Plan $plan -CatalogPath ([IO.Path]::Combine($root, 'config', 'driver-catalog.json')) -DriverRoots $content.DriverRoots)
        Compare-StickContent -Plan $plan -StickRoot $stick -PackFolders $packFolders
    } -Done {
        param($result, $context)
        $script:stickComparison = $null
        Update-StickButton
        if ($context.Root -ne $script:root -or $context.Disk.UniqueId -ne $ui.CmbUsb.SelectedItem.UniqueId) { return }
        if ($result.Error) { Show-Error $result.Error; return }
        $check = $result.Output | Select-Object -Last 1
        $stick = $context.Stick
        $text = Format-StickCheck -Check $check -StickRoot $stick -ContentRoot $context.Root
        if ($context.Gone) { $text += [Environment]::NewLine + "Templates on the stick missing from the content root: $($context.Gone -join ', ')" }
        $verdict = if ($check.UpToDate) { "$stick matches the content root." }
            else { "$stick needs updating: $(@($check.Missing).Count) missing, $(@($check.Changed).Count) changed." }
        $ui.TxtUsbMode.Text = $verdict
        Show-DetailsWindow -Owner $window -Title 'Check the stick' -Heading $verdict -Lines @($text)
        if (-not $check.UpToDate) { Start-UsbMediaBuild -Disk $context.Disk -ExistingStickRoot $stick }
    }
}
$ui.BtnStickCheck.Add_Click({ Invoke-Safely { Invoke-StickCheckOrUpdate } })
$ui.CmbUsb.Add_SelectionChanged({ Invoke-Safely { Update-UsbMode; Update-StickButton } })
$ui.PwdWinPE.Add_PasswordChanged({ Update-WinPEPasswordAgain })
$ui.BtnAdkDownload.Add_Click({ Invoke-Safely { Start-Process (Get-AdkDownloadUrl) } })

function Start-UsbMediaBuild {
    param($Disk, [string]$ExistingStickRoot)
    if (-not (Test-RootReady)) { return }
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build media on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return }
    $settingsPath = Join-Path $script:root 'config\deploy-settings.json'
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"), '-SettingsPath', (ConvertTo-Arg $settingsPath))

    if (-not $disk) { $ui.TxtUsbMode.Text = 'Select the USB stick to build.'; return }
    $null = Get-UsbTargetDisk -DiskNumber $disk.Number -ExpectedUniqueId $disk.UniqueId
    if ($ExistingStickRoot -and (Get-SelectedDeployStickRoot $disk) -ne $ExistingStickRoot) {
        Show-Error 'The selected stick changed. Select the intended stick and try again.'
        return
    }
    # A stick always has a WinPE password: the answer files' passwords and the key that decrypts them are on it.
    $pePw = $ui.PwdWinPE.Password
    if (-not $pePw) { Show-Error 'Type the WinPE password. Every stick needs one: it locks the passwords on the stick.'; [void]$ui.PwdWinPE.Focus(); return }
    if ($pePw -ne $ui.PwdWinPE2.Password) { Show-Error 'The two WinPE passwords are not the same.'; [void]$ui.PwdWinPE2.Focus(); return }
    if ($pePw.Length -lt 8) { Show-Error 'The WinPE password needs at least 8 characters.'; [void]$ui.PwdWinPE.Focus(); return }
    $fromShare = if ($ExistingStickRoot) { Test-NetworkStick -StickRoot $ExistingStickRoot } else { $ui.RdoMediaShare.IsChecked -eq $true }
    if ($fromShare) {
        # WinPE only: the share must be set, its account usable at deploy, and hold answer files. A share this PC
        # can't read is not a stop: the deploy uses the share account, which this Windows account may not have.
        $share = Get-ConfiguredShare
        $shareNames = @(); $unreachable = $false
        if ($share) {
            try {
                if ([IO.Directory]::Exists($share)) {
                    $af = Get-TemplateFolder -Root $share
                    if ([IO.Directory]::Exists($af)) { $shareNames = @([IO.Directory]::GetFiles($af, '*.xml') | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) }) }
                } else { $unreachable = $true }
            } catch { $unreachable = $true }
        }
        $problems = @(Get-NetworkStickProblems -Settings (Get-DeploySettings -ContentRoot $script:root) -ShareAnswerFiles $shareNames -ShareUnreachable:$unreachable)
        if ($problems) { Show-Error $problems[0]; return }
        $text = if ($disk.Ours) { "USB disk $($disk.Label) becomes a WinPE-only stick: WinPE is replaced and any images, drivers and apps on it are deleted (its Logs folder is kept)." }
            else { "Everything on USB disk $($disk.Label) will be erased." }
        $text += "`n`nAt deploy it loads everything from $share, so the PC needs a network cable."
        if ($unreachable) { $text += " This PC can't open $share right now, so its templates were not checked." }
        if (-not (Confirm-Action "$text`n`nContinue?")) { return }
    } else {
        # Check the answer files and their images before erasing the stick: without them it boots but can't deploy.
        $packArgs = @{}
        if ($ExistingStickRoot) {
            $existing = Get-StickContentChoice -StickRoot $ExistingStickRoot
            $names = @($existing.AnswerFiles)
            $packs = @($existing.DriverPacks)
            $packArgs.DriverPacks = $packs
        } else {
            $names = @($ui.LstMediaAnswers.SelectedItems | ForEach-Object Name)
            $allPacks = @($ui.LstMediaPacks.Items)
            $packs = @($ui.LstMediaPacks.SelectedItems | ForEach-Object Path)
            if ($allPacks -and $packs.Count -lt $allPacks.Count) { $packArgs.DriverPacks = $packs }
        }
        if (-not $names) { $ui.TxtUsbMode.Text = 'Choose at least one template for the stick in Build media.'; return }
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names @packArgs
        if ($content.Problems) { Show-Error ("The USB stick would not deploy:`n`n" + ($content.Problems -join "`n`n")); return }
        $text = if ($disk.Ours) { "Update USB disk $($disk.Label) in place? WinPE is replaced, changed files are copied, and files no longer needed are deleted. Logs are kept." }
            else { "Erase everything on USB disk $($disk.Label) and build media?" }
        if ($packArgs.ContainsKey('DriverPacks') -and -not $packs) { $text += " No driver packs will be copied, so the deployed PCs will use Windows inbox drivers." }
        if (-not (Confirm-Action $text)) { return }
    }
    # Deployments the stick holds go to the dashboard first: erasing it would lose them.
    $dashFolder = Get-DashboardFolder
    if ($dashFolder) {
        $errors = @(Import-StickDashboard $dashFolder)
        if ($errors) { throw ($errors -join [Environment]::NewLine) }
    }
    $buildArgs += @('-Target', 'Usb', '-UsbDiskNumber', $disk.Number, '-UsbDiskUniqueId', (ConvertTo-Arg $disk.UniqueId), '-Force')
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
    [IO.File]::WriteAllText($pwFile, $pePw, (New-Object Text.UTF8Encoding($false)))
    try { Save-WinPEPassword -Password $pePw; $script:winPeSaved = $pePw; Update-WinPEPasswordAgain } catch { }
    $buildArgs += @('-WinPEPasswordFile', (ConvertTo-Arg $pwFile))

    # Its own hidden process: the build takes minutes and must not freeze the console. The Progress window shows
    # each step; What happened reads the build's log for problems.
    try { $job = Start-ConsoleJob -Name 'media-build' -ArgumentList $buildArgs }
    catch { [IO.File]::Delete($pwFile); throw }
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title "Building USB stick $($disk.Label)"
}

$ui.BtnBuild.Add_Click({ Invoke-Safely { Start-UsbMediaBuild -Disk $ui.CmbUsb.SelectedItem } })
