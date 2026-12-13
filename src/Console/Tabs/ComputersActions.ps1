# Computers tab, part 2: reimage, the agent and the actions on a PC (right-click). Dot-sourced by ImagingConsole.ps1 right
# after Tabs\Computers.ps1 (the list of PCs whose agent checks in), split from it 2026-12-06 (Patrick's list).

function Start-NetworkBootBuild {
    # Builds the network boot image, then starts the reimage waiting in $script:pendingReimage. Reimage calls it when
    # the image is missing, maps another share or is older than the tool (there is no button for it).
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build the network boot image on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return $false }
    $out = Join-Path $script:root 'Boot'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    # No WinPE password: nobody is at the PCs to type it. The share password goes in encrypted with the answer file key.
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"),
        '-SettingsPath', (ConvertTo-Arg (Join-Path $script:root 'config\deploy-settings.json')), '-Target', 'Wim', '-OutputPath', (ConvertTo-Arg $out))
    $job = Start-ConsoleJob -Name 'network-boot' -ArgumentList $buildArgs
    $script:bootBuilding = $true
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title 'Building the network boot image' -OnFinished {
        $script:bootBuilding = $false
        Invoke-Safely { Start-PendingReimage }
    }
    Set-Status 'Building the network boot image first; the reimage starts when it is done.'
    $true
}

function Start-PendingReimage {
    # The reimage prepared by Reimage..., once the network boot image is ready and the agent installed on the PCs
    # that had none: both run at the same time, and whichever finishes last starts the reimage.
    $p = $script:pendingReimage
    if (-not $p) { return }
    if ($script:bootBuilding -or $p.WaitingAgent) { return }
    $script:pendingReimage = $null
    $why = Get-NetworkBootRebuild
    if ($why) { Show-Error "The reimage did not start: the network boot image build did not finish ($why). Its log is in the Progress window."; return }
    # Only the PCs whose agent checks in now (the ones that just got it included).
    $script:agentCache = $null
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $rows = @($p.Rows | Where-Object { $a = Find-AgentCheckIn -CheckIns $checkIns -ComputerName $_.Name; $a -and $a.Online })
    $left = @($p.Rows | Where-Object { $rows -notcontains $_ } | ForEach-Object Name)
    if (-not $rows) { Show-Error "The reimage did not start: no agent checks in from $($left -join ', ') (see their Agent column)."; return }
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "reimage-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = $_.JoinOU } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Start-RemoteReimage.ps1"),
        '-ContentRoot', (ConvertTo-Arg $p.Share), '-BootWim', (ConvertTo-Arg (Get-NetworkBootImage -ContentRoot $script:root).Path),
        '-AnswerFile', (ConvertTo-Arg $p.Answer), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    # Each PC's agent takes the job: it checks in to the Dashboard's folder, and jobs are signed with this content
    # root's key.
    $statusFolder = Get-DashboardFolder
    if ($statusFolder) { $runArgs += @('-StatusFolder', (ConvertTo-Arg $statusFolder), '-KeyRoot', (ConvertTo-Arg $script:root)) }
    # Each PC is named by the answer file (e.g. its serial) and joins back into the OU it is in now (Patrick, 2026-11-30):
    # Start-RemoteReimage.ps1 always does both.
    # A time picked in When: the agents keep the job until then (a time that passed while the agents were installed runs now).
    if ($p.StartAt -and $p.StartAt -gt (Get-Date)) { $runArgs += @('-StartAt', (ConvertTo-Arg $p.StartAt.ToString('o'))) }
    $job = Start-ConsoleJob -Name 'reimage' -ArgumentList $runArgs
    # Each PC's Reimage column shows its part (RowProgress.ps1), not the Progress window (Patrick, 2026-11-27).
    $null = Start-RowJob -Job $job -Title "Reimaging $($rows.Count) PC(s) with $($p.Answer)$(if ($p.StartAt) { " at $(Format-ReimageStartTime $p.StartAt)" })" -Grid 'computers' -Column 'Reimage' -Keys @($rows | ForEach-Object Name) `
        -Noun 'reimage' -Owner $window -OnFinished { try { Show-ComputerRows } catch { } }
    Set-Status "Reimage of $($rows.Count) PC(s) started. Each deploy then shows on the Dashboard.$(if ($left) { " Not reimaged (no agent checking in): $($left -join ', ')." })"
}

function Start-AgentInstall {
    # Reinstall agent on -Rows (Install-RemoteAgent.ps1, hidden, shown in each PC's Agent column). It waits for each
    # PC's first check-in. -OnFinished runs when it is done. $false when it can't start (the reason was shown).
    param([object[]]$Rows, [scriptblock]$OnFinished = { try { Show-ComputerRows } catch { } })
    $statusFolder = Get-DashboardFolder
    if (-not (Get-ConfiguredShare) -or -not $statusFolder -or $statusFolder -notlike '\\*') {
        Show-Error 'Set Network share on the Deploy Settings tab first: the agents check in to its Status folder.'; return $false
    }
    # The key pair is made the first time: the PCs get the public key, the jobs are signed with the private one.
    $null = Get-AgentPublicKey -ContentRoot $script:root -Create
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "agent-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($Rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = '' } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Install-RemoteAgent.ps1"),
        '-ContentRoot', (ConvertTo-Arg $script:root), '-StatusFolder', (ConvertTo-Arg $statusFolder), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    $cred = Get-ShareCredential
    if ($cred) {
        $credFile = Join-Path $env:TEMP "agent-$stamp-$tag-cred.xml"
        $cred | Export-Clixml -Path $credFile
        $runArgs += @('-CredentialFile', (ConvertTo-Arg $credFile))
    }
    $job = Start-ConsoleJob -Name 'agent' -ArgumentList $runArgs
    $null = Start-RowJob -Job $job -Title "Installing the agent on $($Rows.Count) PC(s)" -Grid 'computers' -Column 'Agent' -Keys @($Rows | ForEach-Object Name) `
        -Noun 'install' -Owner $window -OnFinished $OnFinished
    $true
}

# Right-click a PC: Reimage, Cancel reimage, then two submenus (On the PC: jobs through its agent; Look up: history
# and installed apps), Reinstall agent, then What happened and Clear the message.
# Right-click a column header: tick the columns to show (kept in console.json).
# Key 'ad': the name console.json has kept the hidden columns under since the Active Directory list.
Add-ColumnChooser -DataGrid $ui.GridComputers -Key 'ad' -DefaultHidden @('OU', 'Last seen', 'Model')
$computerHasAgent = { param($r) [bool]($r -and $r.HasAgent) }
Add-RowJobMenu -DataGrid $ui.GridComputers -Grid 'computers' -Items @(
    @{ Header = 'Reimage...'; Click = { Start-ComputerReimage } }
    @{ Header = 'Cancel reimage'; Click = { Stop-ComputerReimage }; VisibleWhen = { param($grid) [bool](@($grid.SelectedItems | Where-Object ReimagePending).Count) } }
    @{ Separator = $true }
    @{ Header = 'On the PC'; When = $computerHasAgent; VisibleWhen = { param($grid, $r) [bool]($r -and $r.HasAgent) }; ToolTip = 'Jobs the PC''s agent runs without a reimage. Needs the agent checking in.'; Items = @(
        @{ Header = 'Install an app...'; Click = { Send-ComputerAgentJob -Action installapps }; When = $computerHasAgent
           ToolTip = 'Installs an application pack on this PC through its agent, without reimaging. Whoever is signed in can keep working.' }
        @{ Header = 'Run a task...'; Click = { Send-ComputerAgentJob -Action runtask }; When = $computerHasAgent
           ToolTip = 'Runs a script from the task library on this PC now, through its agent, as SYSTEM.' }
        @{ Header = 'Restart...'; Click = { Send-ComputerAgentJob -Action restart }; When = $computerHasAgent
           ToolTip = 'Restarts this PC through its agent, after a 2-minute notice to whoever is signed in.' }
        @{ Header = 'Rename...'; Click = { Send-ComputerAgentJob -Action rename }; When = $computerHasAgent
           ToolTip = 'Renames this PC through its agent, then restarts it. In a domain the PC renames its own computer account, which the domain may refuse: the Agent column then says why.' }
    ) }
    @{ Header = 'Look up'; Items = @(
        @{ Header = 'Deploy history'; Click = { Show-ComputerDeployHistory }; ToolTip = 'Every deployment of this PC: date, result, answer file, image and time.' }
        @{ Header = 'Installed apps'; Click = { Show-ComputerInstalledApps }; ToolTip = 'Every app installed on this PC, with a search box. Double-clicking the PC opens it too.' }
    ) }
    @{ Header = 'Reinstall agent'; Click = { Install-AgentOnSelected }
       ToolTip = 'Puts the agent on the selected PCs again over PowerShell remoting or file sharing (an agent that stopped checking in, or trusts another console key). A PC is listed here once its agent checks in: newly deployed PCs get it at deploy; for an older PC, run Install-Agent.cmd from the share''s Agent folder on it as administrator.' }
)
function Show-PickList {
    # A small list to pick one item from (Install an app...); $null when cancelled.
    param([string]$Title, [string]$Prompt, [string[]]$Items)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 420; $w.Height = 460; $w.WindowStartupLocation = 'CenterOwner'; $w.ResizeMode = 'CanResizeWithGrip'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $dock = New-Object Windows.Controls.DockPanel; $dock.Margin = '14'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,8'
    [Windows.Controls.DockPanel]::SetDock($label, 'Top'); [void]$dock.Children.Add($label)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'OK'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [Windows.Controls.DockPanel]::SetDock($buttons, 'Bottom'); [void]$dock.Children.Add($buttons)
    $list = New-Object Windows.Controls.ListBox; $list.ItemsSource = @($Items); [void]$dock.Children.Add($list)
    $w.Content = $dock
    $pick = @{ Value = $null }
    $ok.Add_Click({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    $list.Add_MouseDoubleClick({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    [void]$w.ShowDialog()
    $pick.Value
}

function Show-NamePrompt {
    # A small box to type a new computer name (Rename...), checked as it is typed with the answer file's rules
    # (Test-UnattendComputerName): OK only for a valid name that differs from the current one; $null when cancelled.
    param([string]$Title, [string]$Prompt, [string]$Current, [string]$Suggested)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 440; $w.SizeToContent = 'Height'; $w.ResizeMode = 'NoResize'; $w.WindowStartupLocation = 'CenterOwner'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $panel = New-Object Windows.Controls.StackPanel; $panel.Margin = '16'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,10'
    [void]$panel.Children.Add($label)
    $box = New-Object Windows.Controls.TextBox; $box.MaxLength = 15; $box.CharacterCasing = 'Upper'; $box.Text = "$Suggested".ToUpperInvariant()
    [void]$panel.Children.Add($box)
    $why = New-Object Windows.Controls.TextBlock; $why.TextWrapping = 'Wrap'; $why.Margin = '0,6,0,0'; $why.MinHeight = 18
    try { $why.Foreground = $window.FindResource('WarningBrush') } catch { }
    [void]$panel.Children.Add($why)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'Rename'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [void]$panel.Children.Add($buttons)
    $w.Content = $panel
    $check = {
        $name = $box.Text.Trim()
        $problem = if (-not $name) { '' } elseif ($name -eq "$Current".ToUpperInvariant()) { 'That is its name now.' } else { "$(Test-UnattendComputerName $name)" }
        $why.Text = $problem
        $ok.IsEnabled = [bool]($name -and -not $problem)
    }
    $box.Add_TextChanged($check)
    & $check
    $pick = @{ Value = $null }
    $ok.Add_Click({ $pick.Value = $box.Text.Trim(); $w.DialogResult = $true })
    $w.Add_ContentRendered({ $box.Focus(); $box.SelectAll() })
    [void]$w.ShowDialog()
    $pick.Value
}

function Send-ComputerAgentJob {
    # Computers tab right-click: Install an app..., Run a task..., Restart..., Rename... through the PC's agent (Patrick, 2026-12-01).
    param([ValidateSet('installapps', 'runtask', 'restart', 'rename')][string]$Action)
    if (-not (Test-RootReady)) { return }
    $row = $ui.GridComputers.SelectedItem
    if (-not $row) { return }
    $agent = Find-AgentCheckIn -CheckIns (Get-ConsoleAgentCheckIns) -ComputerName $row.Name
    if (-not $agent -or -not $agent.Online) { Show-Error "$($row.Name) has no agent checking in now: turn it on (and connect it to the network), or Reinstall agent."; return }
    if ($Action -ne 'installapps' -and -not (Test-AgentFeature -Agent $agent -Feature $Action)) { Show-Error "$($row.Name)'s agent is too old for this. It updates itself while this tab is open; try again in a few minutes."; return }
    $statusFolder = Get-DashboardFolder
    $key = Get-AgentSigningKey -ContentRoot $script:root
    if (-not $key) { Show-Error 'This content root has no agent key (config\secrets\agent-key.xml): the PCs would not trust the job.'; return }
    $who = if ($agent.userSignedIn) { " $($agent.userSignedIn) is signed in." } else { ' Nobody is signed in.' }
    switch ($Action) {
        'installapps' {
            $appRoot = Join-Path $script:root 'Applications'
            $apps = @(Get-AppPackNames -AppRoot $appRoot)
            if (-not $apps) { Show-Error "There is no application pack in $appRoot."; return }
            $app = Show-PickList -Title "Install an app on $($row.Name)" -Prompt 'Pick the application to install. The agent installs it in the background, as first boot does.' -Items $apps
            if (-not $app) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action installapps -Apps @($app) -AppRoot $appRoot -Message "IT is installing $app on this PC."
            Set-Status "Sent $($row.Name) a job to install $app (job $($job.id.Substring(0, 8))). Its Agent column shows how it goes."
        }
        'runtask' {
            $taskRoot = Join-Path $script:root 'Tasks'
            $tasks = @(Get-TaskPackNames -TaskRoot $taskRoot)
            if (-not $tasks) { Show-Error "There is no task in $taskRoot. Add one on the Applications and Tasks tab."; return }
            $task = Show-PickList -Title "Run a task on $($row.Name)" -Prompt 'Pick the task to run. The agent runs it now as SYSTEM, with its timeout and success codes, as first boot does (a FIRSTLOGON task too, so not as the user).' -Items $tasks
            if (-not $task) { return }
            $def = Read-TaskPack -TaskRoot $taskRoot -Name $task
            if ($def.phase -eq 'POSTIMAGE' -and -not (Confirm-Action "$task is a POSTIMAGE task: it was made to run in WinPE on the new Windows partition (W:). Run it on $($row.Name)'s Windows anyway?")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action runtask -Task $task -TaskRoot $taskRoot -Message "IT is running $task on this PC."
            Set-Status "Sent $($row.Name) a job to run $task (job $($job.id.Substring(0, 8))). Its Agent column shows the result."
        }
        'restart' {
            if (-not (Confirm-Action "Restart $($row.Name) in 2 minutes?$who They get a notice to save their work.")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action restart -DelaySeconds 120 -Message 'IT is restarting this PC in 2 minutes. Save your work.'
            Set-Status "Sent $($row.Name) a restart (job $($job.id.Substring(0, 8)))."
        }
        'rename' {
            $new = Show-NamePrompt -Title "Rename $($row.Name)" -Current $row.Name -Suggested $(if ($agent.serial) { "$($agent.serial)" } else { $row.Name }) `
                -Prompt "New name for $($row.Name): letters, digits and dashes, 15 at most. The PC restarts 2 minutes later to take it.$who"
            if (-not $new) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action rename -NewName $new -DelaySeconds 120 -Message "IT is renaming this PC $new. It restarts in 2 minutes: save your work."
            Set-Status "Sent $($row.Name) a rename to $new (job $($job.id.Substring(0, 8))). The new name shows after its restart."
        }
    }
    $script:agentCache = $null
}



function Show-ComputerInstalledApps {
    # Every app installed on the selected PC (InstalledApps.ps1), from the list its agent sends every 6 hours.
    $row = $ui.GridComputers.SelectedItem
    if (-not $row -or -not $row.Name) { Set-Status 'Select a PC first.'; return }
    $folder = $(if (Test-ContentRoot $script:root) { Get-DashboardFolder })
    $next = Show-InstalledAppsDialog -Owner $window -ComputerName "$($row.Name)" -Serial "$($row.Serial)" -StatusFolder "$folder" `
        -HasAgent:([bool]$row.HasAgent)
    if ($next -eq 'installapps') { Send-ComputerAgentJob -Action installapps }
}
# Double-click a PC (or right-click > Look up > Installed apps): its installed apps (Patrick, 2026-12-01).
$ui.GridComputers.Add_MouseDoubleClick({
    param($s, $e)
    Invoke-Safely {
        $hit = $e.OriginalSource -as [Windows.DependencyObject]
        while ($hit -and -not ($hit -is [Windows.Controls.DataGridRow])) { $hit = [Windows.Media.VisualTreeHelper]::GetParent($hit) }
        if ($hit) { Show-ComputerInstalledApps }
    }
})

function Show-PcDeployHistory {
    param([string]$Serial, [string]$Name)
    # One deploy history window for a PC (Patrick, 2026-12-06): every deployment on the Dashboard and in History,
    # opened from the Computers tab (Look up > Deploy history) and from the Dashboard (right-click > Deploy history).
    if (-not (Test-ContentRoot $script:root)) { return }
    $deployments = Get-ConsoleDeploymentRows
    $lines = @(Get-PcDeployHistory -Rows (@($deployments.Live) + @($deployments.History)) -Serial $Serial -ComputerName $Name)
    $who = if ($Name) { $Name } else { $Serial }
    if (-not $lines) { Set-Status "No deployment of $who on the Dashboard or in History.$(if (-not $Serial) { ' Its serial is not known (no agent), so only its name was looked for.' })"; return }
    Show-DetailsWindow -Owner $window -Title 'Deploy history' -Heading "${who}: $($lines.Count) deployment(s)" -Lines $lines
}

function Show-ComputerDeployHistory {
    $row = $ui.GridComputers.SelectedItem
    if ($row) { Show-PcDeployHistory -Serial "$($row.Serial)" -Name "$($row.Name)" }
}

function Show-DashDeployHistory {
    $r = $ui.GridDash.SelectedItem
    if ($r) { Show-PcDeployHistory -Serial "$($r.Serial)" -Name "$($r.ComputerName)" }
}
function Start-ComputerReimage {
    # Right-click > Reimage...: one window with the selected PCs, the answer file, when, and what will happen to them
    # (Show-ReimageDialog). The answer file and time picked last are offered again.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridComputers.SelectedItems)
    if (-not $rows) { Set-Status 'Select one or more PCs first (Ctrl+click or Shift+click for several).'; return }
    $self = @($rows | Where-Object { $_.Name -eq "$env:COMPUTERNAME".ToUpperInvariant() })
    if ($self) { Show-Error "$($self[0].Name) is this PC, the one running the console: reimage it from the USB stick."; return }
    $problems = @(Get-RemoteReimageProblems -Settings (Get-DeploySettings -ContentRoot $script:root))
    if ($problems) { Show-Error $problems[0]; return }
    if ($script:bootBuilding -or $script:pendingReimage) { Show-Error 'A reimage is already waiting (network boot image build or agent install). Try again when it has started.'; return }
    $rebuild = Get-NetworkBootRebuild
    $share = Get-ConfiguredShare
    # Reimage goes through each PC's agent only.
    # A PC whose agent trusts another console key (TES: "Refused, it is not signed by the console") gets the agent
    # again first: Reinstall agent gives it this console's key.
    # A PC whose agent is not checking in now (turned off) is left out: nothing would take its job.
    $off = @($rows | Where-Object { -not $_.HasAgent } | ForEach-Object Name)
    $rows = @($rows | Where-Object { $_.HasAgent })
    if (-not $rows) { Show-Error "The agent of $($off -join ', ') is not checking in now: turn the PC on (and connect it to the network), then Reimage."; return }
    $otherKey = @($rows | Where-Object { $_.PSObject.Properties['AgentOtherKey'] -and $_.AgentOtherKey })
    $noAgent = $otherKey
    $notes = @('Each PC restarts after a 60 second warning (now, or at the time chosen), and anyone logged on loses unsaved work. With a time, each PC must stay on until then.')
    if ($noAgent) {
        $names = (@($noAgent | Select-Object -First 5 | ForEach-Object Name) -join ', ') + $(if ($noAgent.Count -gt 5) { ', ...' })
        $notes += "The agent on ${names} trusts another console's key: it is installed again first (PowerShell remoting or file sharing, your Deploy Settings account), and each one is reimaged once it checks in. One that can't take the agent is left as it is."
    }
    if ($off) { $notes += "Not reimaged, its agent is not checking in now (turn it on first): $(@($off | Select-Object -First 5) -join ', ')$(if ($off.Count -gt 5) { ', ...' })." }
    if ($rebuild) { $notes += "The network boot image is built first ($rebuild), which takes a few minutes." }
    # Files people keep only on these PCs (their agents count them about once an hour): nothing copies them.
    $userFiles = @(try { Get-UserFilesWarning -Rows $rows -CheckIns @(Get-ConsoleAgentCheckIns) } catch { })
    if ($userFiles) {
        $notes += "FILES ONLY ON THESE PCS (Desktop, Documents, Downloads, not in OneDrive). They are erased; copy them first if they are needed:`n" +
            ((@($userFiles | Select-Object -First 8) + $(if ($userFiles.Count -gt 8) { "... and $($userFiles.Count - 8) more PC(s)" })) -join "`n")
    }
    $answers = @(Get-ChildItem (Join-Path $script:root 'AnswerFiles') -Filter *.xml -File -ErrorAction SilentlyContinue | ForEach-Object BaseName)
    $pick = Show-ReimageDialog -Owner $window -Names @($rows | ForEach-Object { "$($_.Name)" }) -Answers $answers -Answer "$script:reimageLastAnswer" `
        -When $(if ($script:reimageLastWhen) { $script:reimageLastWhen } else { 'Now' }) -Notes $notes
    if (-not $pick) { return }
    $script:reimageLastAnswer = $pick.Answer; $script:reimageLastWhen = $pick.When
    $answer = $pick.Answer; $startAt = $pick.StartAt
    if (-not (Test-Path -LiteralPath (Join-Path $share "AnswerFiles\$answer.xml"))) {
        Show-Error "Answer file $answer is not on $share, where the PCs read it. Use the share as the content root, or copy the answer file and its image there."; return
    }

    $script:pendingReimage = [pscustomobject]@{ Rows = $rows; Answer = "$answer"; Share = $share; WaitingAgent = [bool]$noAgent; StartAt = $startAt }
    if ($rebuild -and -not (Start-NetworkBootBuild)) { $script:pendingReimage = $null; return }
    if ($noAgent) {
        $started = Start-AgentInstall -Rows $noAgent -OnFinished {
            try { Show-ComputerRows } catch { }
            if ($script:pendingReimage) { $script:pendingReimage.WaitingAgent = $false }
            Invoke-Safely { Start-PendingReimage }
        }
        if (-not $started) { $script:pendingReimage = $null; return }
    }
    if ($noAgent -or $rebuild) {
        $what = if ($noAgent -and $rebuild) { "Installing the agent on $($noAgent.Count) PC(s) and building the network boot image" }
            elseif ($noAgent) { "Installing the agent on $($noAgent.Count) PC(s)" } else { 'Building the network boot image' }
        Set-Status "$what; the reimage starts when it is done."
        return
    }
    Start-PendingReimage
}
$script:reimageLastAnswer = ''
$script:reimageLastWhen = 'Now'

function Stop-ComputerReimage {
    # Cancel reimage (the Computers tab's right-click menu): removes the waiting job of the selected PCs.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridComputers.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs whose reimage to cancel.'; return }
    $share = Get-ConfiguredShare
    if (-not $share) { return }
    $n = 0
    $index = Get-ReimageJobIndex -ContentRoot $share -Cache $script:reimageFileCache
    foreach ($r in $rows) {
        $job = Find-ReimageJobByName -ContentRoot $share -ComputerName $r.Name -Index $index
        if ($job) {
            Remove-ReimageJob -ContentRoot $share -Serial $job.serial; $n++
            $statusFolder = Get-DashboardFolder
            if ($statusFolder) { try { Remove-AgentJob -StatusFolder $statusFolder -Serial $job.serial } catch { } }
        }
    }
    Show-ComputerRows
    Set-Status "Cancelled $n waiting reimage(s). A PC already restarting into WinPE then waits for someone at its screen."
}

function Install-AgentOnSelected {
    # Reinstall agent (the Computers tab's right-click menu).
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridComputers.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs to put the agent on (Ctrl+click or Shift+click for several).'; return }
    if (Start-AgentInstall -Rows $rows) { Set-Status "Installing the agent on $($rows.Count) PC(s). Each one checks in within a few minutes." }
}
