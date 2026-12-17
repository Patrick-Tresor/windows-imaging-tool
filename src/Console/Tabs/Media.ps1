# Media tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

$script:mediaPackCall = $null
function Update-MediaPacks {
    # The Media tab's driver pack list, read in the background: its sizes walk every driver file on the content root
    # (often a share), which froze the console for seconds each time the Driver Library opened.
    Stop-ConsoleCall $script:mediaPackCall
    $script:mediaPackCall = $null
    if (-not (Test-ContentRoot $script:root)) { Show-MediaPacks @() @(); return }
    if (-not @($ui.LstMediaPacks.Items).Count) { $ui.TxtMediaPacks.Text = 'Reading the driver packs...' }
    $script:mediaPackCall = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'mediaPacks') -Context $script:root -TimeoutSeconds 300 -Arguments @($srcDir, $script:consoleDir, $script:root) -Work {
        param($srcDir, $consoleDir, $root)
        if (-not (Get-Module MediaContent)) { Import-Module ([IO.Path]::Combine($srcDir, 'MediaContent.psm1')) -DisableNameChecking -ErrorAction Stop }
        if (-not (Get-Module DriverReport)) { Import-Module ([IO.Path]::Combine($consoleDir, 'DriverReport.psm1')) -DisableNameChecking -ErrorAction Stop }
        $packs = @(Get-MediaDriverPacks -ContentRoot $root)
        $status = if ($packs) { try { Get-DriverReportDir -ContentRoot $root } catch { $null } }
        $fleet = @(if ($packs) { try { Get-FleetDriverPackPaths -ContentRoot $root -StatusFolder $status } catch { } })
        [pscustomobject]@{ Packs = $packs; Fleet = $fleet }
    } -Done {
        param($result, $root)
        $script:mediaPackCall = $null
        if ($root -ne $script:root) { return }
        if ($result.Error) { $ui.TxtMediaPacks.Text = "The driver packs could not be read: $($result.Error)"; return }
        $data = $result.Output | Select-Object -Last 1
        Show-MediaPacks @($data.Packs) @($data.Fleet)
    }
}

function Show-MediaPacks([object[]]$Packs, [object[]]$Fleet) {
    # Keeps what was checked or unchecked by hand; a pack that is new since last time is checked when a PC you have
    # uses it (the Dashboard's deployments and the agents' check-ins, Get-FleetDriverPackPaths), or always when no PC
    # is known yet.
    $old = @{}
    foreach ($i in $ui.LstMediaPacks.Items) { $old[$i.Path] = $false }
    foreach ($i in $ui.LstMediaPacks.SelectedItems) { $old[$i.Path] = $true }
    $packs = @($Packs | Where-Object { $_ })
    $wanted = @{}
    foreach ($item in $Fleet) { if ($item) { $wanted[$item] = $true } }
    # SelectionChanged fires for each addition. Sum selected sizes just once.
    $script:loadingPacks = $true
    try {
        $ui.LstMediaPacks.ItemsSource = $packs
        foreach ($p in $packs) {
            $want = if ($old.ContainsKey($p.Path)) { $old[$p.Path] } else { -not $wanted.Count -or $wanted.ContainsKey($p.Path) }
            if ($want) { [void]$ui.LstMediaPacks.SelectedItems.Add($p) }
        }
    } finally { $script:loadingPacks = $false }
    Update-MediaPackTotal
}

function Update-MediaPackTotal {
    $all = @($ui.LstMediaPacks.Items)
    $picked = @($ui.LstMediaPacks.SelectedItems)
    $size = [int64](($picked | Measure-Object Size -Sum).Sum)
    $ui.TxtMediaPacks.Text = if (-not $all) { 'No driver packs in the catalog yet.' }
                             else { "$($picked.Count) of $($all.Count) packs, $(Format-ByteSize $size)" }
}

function Update-MediaAnswers([object[]]$Choices) {
    # The Media tab's answer file list: keeps what was unchecked, checks answer files that are new since last time.
    $old = @{}
    foreach ($i in $ui.LstMediaAnswers.Items) { $old[$i.Name] = $false }
    foreach ($i in $ui.LstMediaAnswers.SelectedItems) { $old[$i.Name] = $true }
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

function Get-SelectedDeployStickRoot($Disk) {
    if (-not $Disk -or -not $Disk.Ours -or -not $Disk.DeployRoot) { return '' }
    $target = Get-UsbTargetDisk -DiskNumber $Disk.Number -ExpectedUniqueId $Disk.UniqueId -ExpectedFingerprint $Disk.Fingerprint
    $deploy = @(Get-Partition -Disk $target -ErrorAction Stop | Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq 'DEPLOY' -and "$($_.DriveLetter):\" -eq $Disk.DeployRoot })
    if ($deploy.Count -eq 1 -and $Disk.DeployRoot -in @(Get-DeployStickRoots)) { $Disk.DeployRoot }
}

$script:pendingUsbRefresh = $null
function Start-UsbDiskRefresh {
    # The Media tab's look at the sticks, when the tab opens and every 5 s while it is open, in the background:
    # Get-Disk, Get-PhysicalDisk and the volumes take seconds, longer while a stick is busy, and froze the console.
    if ($script:selfTest -or $script:pendingUsbRefresh) { return }
    $script:pendingUsbRefresh = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'usb') -Arguments @($srcDir) -Work {
        param($srcDir)
        if (-not (Get-Module UsbDisk)) { Import-Module ([IO.Path]::Combine($srcDir, 'UsbDisk.psm1')) -DisableNameChecking -ErrorAction Stop }
        if (-not (Get-Module MediaContent)) { Import-Module ([IO.Path]::Combine($srcDir, 'MediaContent.psm1')) -DisableNameChecking -ErrorAction Stop }
        # Format-ByteSize for the disk labels: MediaContent imports it for itself only, not for this runspace.
        Import-Module ([IO.Path]::Combine($srcDir, 'Format.psm1')) -DisableNameChecking -ErrorAction Stop
        , @(
            # Only USB sticks (Get-UsbDiskProblem: never an external hard drive with files on it) are ever offered for writing.
            Get-Disk -ErrorAction Stop | Where-Object { -not (Get-UsbDiskProblem -Disk $_) } | ForEach-Object {
                $disk = $_
                $volumes = @(Get-Partition -Disk $disk -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue)
                $deploy = @($volumes | Where-Object { $_.FileSystemLabel -eq 'DEPLOY' -and $_.DriveLetter })[0]
                [pscustomobject]@{
                    Number = $disk.Number
                    UniqueId = "$($disk.UniqueId)".Trim()
                    Fingerprint = Get-UsbDiskFingerprint $disk
                    Ours = Test-ToolStickLabels @($volumes | ForEach-Object FileSystemLabel)
                    DeployRoot = if ($deploy) { "$($deploy.DriveLetter):\" } else { '' }
                    Label = "$($disk.Number): $($disk.FriendlyName) ($(Format-ByteSize $disk.Size))"
                }
            }
        )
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
    $signature = ($disks | Sort-Object UniqueId | ForEach-Object { "$($_.Fingerprint)|$($_.Number)|$($_.Ours)|$($_.DeployRoot)|$($_.Label)" }) -join ';'
    if ($signature -ne $script:usbSignature) {
        $script:usbSignature = $signature
        $ui.CmbUsb.ItemsSource = $disks
        $selected = @(if ($was) { $disks | Where-Object Fingerprint -eq $was.Fingerprint })[0]
        if ($selected) { $ui.CmbUsb.SelectedItem = $selected }
        elseif (-not $was -and $disks.Count -eq 1 -and -not $script:usbSelectionLost) { $ui.CmbUsb.SelectedIndex = 0 }
        if ($was -and -not $selected) { $script:usbSelectionLost = $true }
    }
    Update-UsbMode
    Update-StaleStickNote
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
    $ui.BtnBuild.IsEnabled = [bool]$d -and $script:usbBuildReady -eq $true -and -not $script:inventoryLoading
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

function Update-StaleStickNote {
    # A stick this tool built with an older version, or before a setting WinPE reads changed: the title band says
    # why, and Update USB updates it.
    $disk = $ui.CmbUsb.SelectedItem
    $root = if ($disk -and $disk.Ours) { $disk.DeployRoot } else { '' }
    $msg = if ($root) { "$(Get-StaleStickMessage -Console $script:toolVersion -StickRoots @($root) -SettingsChanged (Get-SettingsChangedAt))" } else { '' }
    if ($msg) { $ui.TxtUsbMode.Text = $msg }
}

function Update-AdkStatus {
    # Shown on the Media tab; media builds and captures need the ADK and the WinPE add-on.
    # A build always rechecks synchronously and supersedes any earlier probe.
    Stop-ConsoleCall $script:adkProbe
    $script:adkProbe = $null
    $s = Get-AdkStatus
    Show-AdkStatus $s
    $s
}

function Start-AdkProbe {
    if ($script:adkProbe -or $script:usbBuildReady -eq $true) { return }
    $script:adkProbe = Start-ConsoleCall -TimeoutSeconds 45 -Arguments @($srcDir) -Work {
        param($source)
        Import-Module (Join-Path $source 'AdkCheck.psm1') -ErrorAction Stop
        Get-AdkStatus
    } -Done {
        param($result)
        $script:adkProbe = $null
        $status = $result.Output | Select-Object -Last 1
        if ($status) { Show-AdkStatus $status }
        else {
            $script:usbBuildReady = $false
            Update-UsbMode
            $ui.TxtUsbMode.Text = "ADK check failed. $($result.Error)"
        }
    }
}

function Show-AdkStatus($s) {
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
    Update-StaleStickNote
}

$ui.LstMediaPacks.Add_SelectionChanged({ if (-not $script:loadingPacks) { Update-MediaPackTotal } })
# The stick type picked last time on this PC (console.json).
if ($config.PSObject.Properties['mediaFromShare'] -and $config.mediaFromShare) { $ui.RdoMediaShare.IsChecked = $true }
# The boot certificate picked last time on this PC (console.json).
if ($config.PSObject.Properties['mediaBoot2023'] -and $config.mediaBoot2023) { $ui.ChkBoot2023.IsChecked = $true }
$onBoot2023 = {
    Invoke-Safely {
        $c = Get-ConsoleConfig
        $c | Add-Member -NotePropertyName mediaBoot2023 -NotePropertyValue ($ui.ChkBoot2023.IsChecked -eq $true) -Force
        Save-ConsoleConfig $c
    }
}
$ui.ChkBoot2023.Add_Checked($onBoot2023)
$ui.ChkBoot2023.Add_Unchecked($onBoot2023)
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

$ui.CmbUsb.Add_SelectionChanged({ Invoke-Safely { Update-UsbMode; Update-StaleStickNote } })
$ui.PwdWinPE.Add_PasswordChanged({ Update-WinPEPasswordAgain })
$ui.BtnAdkDownload.Add_Click({ Invoke-Safely { Start-Process (Get-AdkDownloadUrl) } })

function Show-TemplatePasswordProblems {
    # Before anything is erased: a template password the stick can't decrypt makes WinPE ask for it at every deploy.
    # False (and the reason shown) when there is one.
    param([string]$Folder, [string[]]$Names)
    $problems = @(Get-TemplatePasswordProblems -ContentRoot $script:root -Folder $Folder -Names $Names)
    if (-not $problems) { return $true }
    Show-Error ("The stick would ask for passwords at every deploy:`n`n" + (@($problems | Select-Object -First 4) -join "`n`n") + "`n`nThen build the stick again.")
    $false
}

function Start-UsbMediaBuild {
    param($Disk, [string]$ExistingStickRoot)
    if (-not (Test-RootReady)) { return }
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build media on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return }
    $settingsPath = Join-Path $script:root 'config\deploy-settings.json'
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"), '-SettingsPath', (ConvertTo-Arg $settingsPath))

    if (-not $disk) { $ui.TxtUsbMode.Text = 'Select the USB stick to build.'; return }
    $null = Get-UsbTargetDisk -DiskNumber $disk.Number -ExpectedUniqueId $disk.UniqueId -ExpectedFingerprint $disk.Fingerprint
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
        # The share's templates must open with the key this build puts in boot.wim, or WinPE asks for their passwords.
        if (-not $unreachable -and -not (Show-TemplatePasswordProblems -Folder (Get-TemplateFolder -Root $share))) { return }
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
            # The pack list is still being read: an empty list would copy every pack.
            if ($script:mediaPackCall) { $ui.TxtUsbMode.Text = 'Still reading the driver packs. Try again in a moment.'; return }
            $names = @($ui.LstMediaAnswers.SelectedItems | ForEach-Object Name)
            $allPacks = @($ui.LstMediaPacks.Items)
            $packs = @($ui.LstMediaPacks.SelectedItems | ForEach-Object Path)
            if ($allPacks -and $packs.Count -lt $allPacks.Count) { $packArgs.DriverPacks = $packs }
        }
        if (-not $names) { $ui.TxtUsbMode.Text = 'Choose at least one template for the stick in Build media.'; return }
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names @packArgs
        if ($content.Problems) { Show-Error ("The USB stick would not deploy:`n`n" + ($content.Problems -join "`n`n")); return }
        if (-not (Show-TemplatePasswordProblems -Folder (Get-TemplateFolder -Root $script:root) -Names $names)) { return }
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
    $buildArgs += @('-Target', 'Usb', '-UsbDiskNumber', $disk.Number, '-UsbDiskUniqueId', (ConvertTo-Arg $disk.UniqueId), '-UsbDiskFingerprint', $disk.Fingerprint, '-Force')
    if ($disk.Ours) { $buildArgs += '-UpdateOnly' }
    if ($fromShare) { $buildArgs += '-ContentFromShare' }
    else { $buildArgs += @('-ContentSource', (ConvertTo-Arg $script:root), '-AnswerFiles', ($names -join ',')) }
    if ($ui.ChkBoot2023.IsChecked -eq $true) { $buildArgs += @('-BootCertificate', '2023') }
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
