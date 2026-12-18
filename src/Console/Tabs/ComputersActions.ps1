# Computers tab, part 2: reimage, the agent and the actions on a PC (right-click). Dot-sourced by ImagingConsole.ps1 right
# after Tabs\Computers.ps1 (the list of PCs whose agent checks in), split from it.

function Start-NetworkBootBuild {
    # Builds the network boot image, then starts the reimage waiting in $script:pendingReimage. Reimage calls it when
    # the image is missing, maps another share or is older than the tool (there is no button for it).
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build the network boot image on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return $false }
    $out = Join-Path $script:root 'Boot'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    # Nobody is at the PCs to type anything. The share password goes in encrypted with the answer file key.
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"),
        '-SettingsPath', (ConvertTo-Arg (Join-Path $script:root 'config\deploy-settings.json')), '-Target', 'Wim', '-OutputPath', (ConvertTo-Arg $out))
    $job = Start-ConsoleJob -Name 'network-boot' -ArgumentList $buildArgs
    $script:bootBuilding = $true
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title 'Building the network boot image' -OnFinished {
        $script:bootBuilding = $false
        Invoke-Safely { Start-PendingReimage }
    }

    $true
}

function Start-PendingReimage {
    # The reimage prepared by Reimage..., once the network boot image is ready and the agent installed on the PCs
    # that had none: both run at the same time, and whichever finishes last starts the reimage.
    $p = $script:pendingReimage
    if (-not $p) { return }
    if ($script:bootBuilding -or $p.WaitingAgent) { return }
    $script:pendingReimage = $null
    if ($script:root -ne $p.Root -or (Get-ConfiguredShare) -ne $p.Share -or (Get-DashboardFolder) -ne $p.Status) {
        Show-Error 'Reimage cancelled. The content root, network share or status folder changed. Select the PCs again.'
        return
    }
    $why = Get-NetworkBootRebuild
    if ($why) { Show-Error "The reimage did not start: the network boot image build did not finish ($why). Its log is in the Progress window."; return }
    # Only the PCs whose agent checks in now (the ones that just got it included).
    $script:agentCache = $null
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $rows = @($p.Rows | Where-Object { $a = Find-AgentCheckIn -CheckIns $checkIns -ComputerName $_.Name; $a -and $a.Online })
    $left = @($p.Rows | Where-Object { $rows -notcontains $_ } | ForEach-Object Name)
    if (-not $rows) { Show-Error "The reimage did not start: no agent checks in from $($left -join ', ') (see their Agent column)."; return }
    foreach ($row in $rows) {
        $a = Find-AgentCheckIn -CheckIns $checkIns -ComputerName $row.Name
        if (-not $row.Serial -or $row.Serial -ne $a.serial -or $row.Uuid -ne "$($a.uuid)" -or $a.AmbiguousName) {
            Show-Error "Reimage cancelled. Verify the hardware identity of $($row.Name) and select the PCs again."
            return
        }
    }
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "reimage-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -Depth 6 -InputObject @($rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = $_.JoinOU; serial = $_.Serial; uuid = $_.Uuid } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Start-RemoteReimage.ps1"),
        '-ContentRoot', (ConvertTo-Arg $p.Share), '-BootWim', (ConvertTo-Arg (Get-NetworkBootImage -ContentRoot $script:root).Path),
        '-SourceStamp', (ConvertTo-Arg $p.SourceStamp), '-AnswerFile', (ConvertTo-Arg $p.Answer), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    # Each PC's agent takes the job: it checks in to the Dashboard's folder, and jobs are signed with this content
    # root's key.
    $statusFolder = $p.Status
    if ($statusFolder) { $runArgs += @('-StatusFolder', (ConvertTo-Arg $statusFolder), '-KeyRoot', (ConvertTo-Arg $script:root)) }
    # Each PC is named by the answer file (e.g. its serial) and joins back into the OU it is in now:
    # Start-RemoteReimage.ps1 always does both.
    # A time picked in When: the agents keep the job until then (a time that passed while the agents were installed runs now).
    if ($p.StartAt -and $p.StartAt -gt (Get-Date)) { $runArgs += @('-StartAt', (ConvertTo-Arg $p.StartAt.ToString('o'))) }
    $job = Start-ConsoleJob -Name 'reimage' -ArgumentList $runArgs
    # Each PC's Reimage column shows its part (RowProgress.ps1), not the Progress window.
    $null = Start-RowJob -Job $job -Title "Reimaging $($rows.Count) PC(s) with $($p.Answer)$(if ($p.StartAt) { " at $(Format-ReimageStartTime $p.StartAt)" })" -Grid 'computers' -Column 'Reimage' -Keys @($rows | ForEach-Object Name) `
        -Noun 'reimage' -Owner $window -OnFinished { try { Show-ComputerRows } catch { Write-ConsoleNote $_ } }
    if ($left) { Show-Error "No agent checked in for these PCs. Reimage skipped them. $($left -join ', ')" }
}

function Start-AgentInstall {
    # Reinstall agent on -Rows (Install-RemoteAgent.ps1, hidden, shown in each PC's Agent column). It waits for each
    # PC's first check-in. -OnFinished runs when it is done. $false when it can't start (the reason was shown).
    param([object[]]$Rows, [scriptblock]$OnFinished = { try { Show-ComputerRows } catch { Write-ConsoleNote $_ } })
    $statusFolder = Get-DashboardFolder
    if (-not (Get-ConfiguredShare) -or -not $statusFolder -or $statusFolder -notlike '\\*') {
        Show-Error 'Set Network share on the Deploy Settings tab first: the agents check in to its Status folder.'; return $false
    }
    # The key pair is made the first time: the PCs get the public key, the jobs are signed with the private one.
    $null = Get-AgentPublicKey -ContentRoot $script:root -Create
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "agent-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -Depth 6 -InputObject @($Rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = '' } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Install-RemoteAgent.ps1"),
        '-ContentRoot', (ConvertTo-Arg $script:root), '-StatusFolder', (ConvertTo-Arg $statusFolder), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    $cred = Get-ConsoleShareCredential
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

# Right-click a PC: Reimage, Cancel reimage, then Deploy history, Reinstall agent, then What
# happened and Clear the message.
# Right-click a column header: tick the columns to show (kept in console.json).
# Key 'ad': the name console.json has kept the hidden columns under since the Active Directory list.
Add-ColumnChooser -DataGrid $ui.GridComputers -Key 'ad' -DefaultHidden @('OU', 'Last seen', 'Model')
Add-RowJobMenu -DataGrid $ui.GridComputers -Grid 'computers' -Items @(
    @{ Header = 'Reimage...'; Click = { Start-ComputerReimage } }
    @{ Header = 'Cancel reimage'; Click = { Stop-ComputerReimage }; VisibleWhen = { param($grid) [bool](@($grid.SelectedItems | Where-Object ReimagePending).Count) } }
    @{ Separator = $true }
    @{ Header = 'Deploy history'; Click = { Show-ComputerDeployHistory }; ToolTip = 'Every deployment of this PC: date, result, template, image and time.' }
    @{ Header = 'Reinstall agent'; Click = { Install-AgentOnSelected }
       ToolTip = 'Puts the agent on the selected PCs again over PowerShell remoting or file sharing (an agent that stopped checking in, or trusts another console key). A PC is listed here once its agent checks in: newly deployed PCs get it at deploy; for an older PC, run Install-Agent.cmd from the share''s Agent folder on it as administrator.' }
)

function Show-PcDeployHistory {
    param([string]$Serial, [string]$Name)
    # One deploy history window for a PC: every deployment on the Dashboard and in History,
    # opened from the Computers tab (right-click > Deploy history) and from the Dashboard (right-click > Deploy history).
    if (-not (Test-ContentRoot $script:root)) { return }
    $deployments = Get-ConsoleDeploymentRows
    $lines = @(Get-PcDeployHistory -Rows (@($deployments.Live) + @($deployments.History)) -Serial $Serial -ComputerName $Name)
    $who = if ($Name) { $Name } else { $Serial }
    if (-not $lines) { Show-Error "No deployment of $who on the Dashboard or in History.$(if (-not $Serial) { ' Its serial is not known (no agent), so only its name was looked for.' })"; return }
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
    if (-not $rows) { return }
    $self = @($rows | Where-Object { $_.Name -eq "$env:COMPUTERNAME".ToUpperInvariant() })
    if ($self) { Show-Error "$($self[0].Name) is this PC, the one running the console: reimage it from the USB stick."; return }
    $settings = Get-DeploySettings -ContentRoot $script:root
    $problems = @(Get-RemoteReimageProblems -Settings $settings)
    if (-not $problems -and $settings.share.user -and -not (Get-SharePassword -ContentRoot $script:root -ExpectedShare $settings.share.path -ExpectedUser $settings.share.user)) {
        Show-Error 'Save the share password again in Deploy Settings before reimaging.'
        return
    }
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
    $confirmedRoot = $script:root
    $status = Get-DashboardFolder
    $targets = @($rows | Select-Object Name, Address, JoinOU, Serial, Uuid)
    $answers = @(Get-AnswerFileNames -ContentRoot $share)
    if (-not $answers) { Show-Error "Cannot find any templates on $share."; return }
    $pick = Show-ReimageDialog -Owner $window -Names @($rows | ForEach-Object { "$($_.Name)" }) -Answers $answers -Answer "$script:reimageLastAnswer" `
        -When $(if ($script:reimageLastWhen) { $script:reimageLastWhen } else { 'Now' }) -Notes $notes
    if (-not $pick) { return }
    $script:reimageLastAnswer = $pick.Answer; $script:reimageLastWhen = $pick.When
    $answer = $pick.Answer; $startAt = $pick.StartAt
    $sourceStamp = Get-ReimageSourceStamp -Share $share -Name $answer
    $issues = @(Get-TemplatePasswordProblems -ContentRoot $confirmedRoot -Folder (Get-TemplateFolder -Root $share) -Names @($answer) -SharePath $share)
    if ($issues) { Show-Error ($issues -join [Environment]::NewLine); return }
    $script:pendingReimage = [pscustomobject]@{ Rows = $targets; Answer = "$answer"; Share = $share; WaitingAgent = [bool]$noAgent
        StartAt = $startAt; Root = $confirmedRoot; Status = $status; SourceStamp = $sourceStamp }
    if ($rebuild -and -not (Start-NetworkBootBuild)) { $script:pendingReimage = $null; return }
    if ($noAgent) {
        $started = Start-AgentInstall -Rows $noAgent -OnFinished {
            try { Show-ComputerRows } catch { Write-ConsoleNote $_ }
            if ($script:pendingReimage) { $script:pendingReimage.WaitingAgent = $false }
            Invoke-Safely { Start-PendingReimage }
        }
        if (-not $started) { $script:pendingReimage = $null; return }
    }
    if ($noAgent -or $rebuild) { return }
    Start-PendingReimage
}
$script:reimageLastAnswer = ''
$script:reimageLastWhen = 'Now'

function Stop-ComputerReimage {
    # Cancel reimage (the Computers tab's right-click menu): removes the waiting job of the selected PCs.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridComputers.SelectedItems)
    if (-not $rows) { return }
    $share = Get-ConfiguredShare
    if (-not $share) { return }
    $problems = @()
    $index = Get-ReimageJobIndex -ContentRoot $share -Cache $script:reimageFileCache
    foreach ($r in $rows) {
        $job = Find-ReimageJobByName -ContentRoot $share -ComputerName $r.Name -Index $index
        if (-not $job) { continue }
        try {
            Remove-ReimageJob -ContentRoot $share -Serial $job.serial -RequestId $job.id -RequestedAt $job.requestedAt
            $statusFolder = Get-DashboardFolder
            if (-not $statusFolder) { throw 'The agent status folder is unavailable.' }
            Remove-AgentJob -StatusFolder $statusFolder -Serial $job.serial -RequestId $job.id
        } catch { $problems += "$($r.Name) may still restart. Check the PC. $($_.Exception.Message)" }
    }
    if ($problems) { Show-Error ($problems -join [Environment]::NewLine) }
    Show-ComputerRows
}

function Install-AgentOnSelected {
    # Reinstall agent (the Computers tab's right-click menu).
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridComputers.SelectedItems)
    if (-not $rows) { return }
    [void](Start-AgentInstall -Rows $rows)
}
