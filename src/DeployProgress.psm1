# The window WinPE shows while Deploy-Image.ps1 works: hardware, what is being deployed, the current step and a
# progress bar, the end of the log, then the result with Restart, Shut down, What happened and Command prompt
# buttons. A failed deploy shows what went wrong in plain words (src\LogProblems.psm1) in place of the log's end.
# It runs in its own process (DeployProgressWindow.ps1) so it stays responsive while DISM runs, and reads the
# progress file that DeployStatus.psm1 writes (Start-LocalProgress). WinForms, because WinPE-NetFX has no WPF.
# Get-ProgressView and Get-LogTail have no UI code, so they are tested anywhere.

Import-Module (Join-Path $PSScriptRoot 'DeployWizard.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeployStatus.psm1')
Import-Module (Join-Path $PSScriptRoot 'LogProblems.psm1')

function Read-ProgressFile {
    # The progress record, or $null while it does not exist yet or is being replaced.
    param([Parameter(Mandatory)][string]$Path)
    try { Get-Content -Raw -LiteralPath $Path -ErrorAction Stop | ConvertFrom-Json } catch { $null }
}

function Format-LogTailLine {
    # A deploy log line as the window shows it: "12:01:05 Partitioning disk 0", "12:01:09 Warning: ...".
    # Tool output (indented) and the commands themselves ("> dism.exe ...") return $null: they stay in View log.
    param([string]$Line)
    if (-not $Line.Trim() -or $Line -match '^\s') { return $null }
    if ($Line -match '^\d{4}-\d\d-\d\d (\d\d:\d\d:\d\d) \[(INFO|WARN|ERROR)\] (.*)$') {
        if ($Matches[3].StartsWith('> ')) { return $null }
        $prefix = @{ INFO = ''; WARN = 'Warning: '; ERROR = 'Error: ' }[$Matches[2]]
        return "$($Matches[1]) $prefix$($Matches[3])"
    }
    $Line
}

function Get-LogTail {
    # The last entries of the deploy log, short, for the window's details box.
    param([Parameter(Mandatory)][string]$Path, [int]$Lines = 14)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $text = try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        @($text -split "`r?`n" | ForEach-Object { Format-LogTailLine $_ } | Where-Object { $_ } | Select-Object -Last $Lines)
    } catch { @() }
}

function Get-ProgressView {
    <#
    .SYNOPSIS
        What the progress window shows for a progress record: title, step, percent, colours and which buttons.
    .PARAMETER DeployRunning
        Whether Deploy-Image.ps1 is still running. A record left Running by a script that ended means it crashed.
    #>
    param(
        $Record,
        [bool]$DeployRunning = $true,
        [datetime]$Now = (Get-Date)
    )
    $state = if ($Record) { "$($Record.state)" } else { 'Running' }
    if ($state -eq 'Running' -and -not $DeployRunning) { $state = 'Stopped' }
    $countdown = if ($Record -and $Record.PSObject.Properties['countdown']) { [int]$Record.countdown } else { 0 }
    $step = if ($Record) { "$($Record.step)" } else { 'Starting' }
    $percent = if ($Record) { [Math]::Max(0, [Math]::Min(100, [int]$Record.percent)) } else { 0 }
    $whenDone = if ($Record -and $Record.PSObject.Properties['whenDone']) { "$($Record.whenDone)" } else { '' }
    $removeIn = if ($Record -and $Record.PSObject.Properties['removeMedia']) { [int]$Record.removeMedia } else { 0 }
    $onStick = [bool]($Record -and $Record.PSObject.Properties['removableMedia'] -and $Record.removableMedia)
    $warnings = @(if ($Record) { @($Record.warnings) | Where-Object { $_ } })

    $title = $null; $detail = $step; $message = ''; $color = 'Normal'
    switch ($state) {
        'Running' {
            if ($countdown -gt 0) {
                $title = "Starting in $countdown s"
                $detail = 'The deployment starts on its own. Click Change settings to pick the template, name or disk yourself.'
            }
            elseif ($step -like 'Waiting for the operator*') { $title = 'Waiting for your choices' }
            elseif ($step -eq 'Starting' -or $percent -lt 5) { $title = 'Getting ready' }
            else { $title = 'Installing Windows' }
            if ($warnings) { $message = 'Warning: ' + ($warnings -join '; ') }
        }
        { $_ -in 'Succeeded', 'Warning' } {
            $title = 'Windows is installed'
            $percent = 100
            $color = if ($state -eq 'Warning') { 'Warning' } else { 'Good' }
            $detail = if ($removeIn -gt 0) {
                # Deploy-Image.ps1 waits for the stick to come out, so the PC cannot start WinPE again.
                $next = if ($whenDone -eq 'shutdown') { 'shuts down' } else { 'restarts into Windows' }
                "Remove the USB stick now. The PC $next in $removeIn s, or as soon as the stick is out."
            } else {
                switch ($whenDone) {
                    'restart'  { 'Restarting into Windows. Setup and the applications finish there.' }
                    'shutdown' { 'Shutting down. Windows finishes setting up the next time the PC starts.' }
                    default    {
                        if ($onStick) { 'Remove the USB stick, then restart the PC to finish setting up Windows and install the applications.' }
                        else { 'Restart the PC to finish setting up Windows and install the applications.' }
                    }
                }
            }
            if ($warnings) { $message = 'Finished with warnings: ' + ($warnings -join '; ') }
        }
        'Cancelled' {
            $title = 'Deployment cancelled'
            $detail = 'Nothing was erased. Restart to start again.'
        }
        'Failed' {
            $title = 'Deployment failed'; $color = 'Bad'
            $detail = "Failed while: $step"
            $message = "$($Record.message)"
        }
        'Stopped' {
            $title = 'Deployment stopped'; $color = 'Bad'
            $detail = "The deploy script ended during: $step"
            $message = 'What happened shows the last thing it did.'
        }
    }

    $finished = $state -ne 'Running'
    $elapsed = $null
    if ($Record -and $Record.started) {
        $end = if ($finished -and $Record.finished) { [datetime]$Record.finished } else { $Now }
        $elapsed = Format-Duration ($end - [datetime]$Record.started)
    }
    $facts = @(if ($Record) {
        if ($Record.computerName) { "Computer name:  $($Record.computerName)" }
        if ($Record.answerFile)   { "Template:       $($Record.answerFile)" }
        if ($Record.image)        { "Image:          $($Record.image)" }
        if ($Record.answerFile)   { "Drivers:        $(if ($Record.driverPack) { $Record.driverPack } else { 'checking' })" }
    })

    [pscustomobject]@{
        State        = $state
        Title        = $title
        Detail       = $detail
        Message      = $message
        Percent      = $percent
        PercentText  = "Overall $percent %$(if ($elapsed) { "    $(if ($finished) { 'Took' } else { 'Elapsed' }) $elapsed" })"
        Color        = $color
        Hardware     = if ($Record) { ("$($Record.maker) $($Record.model)".Trim() + $(if ($Record.serial) { "   Serial $($Record.serial)" })) } else { '' }
        Facts        = $facts
        Finished     = $finished
        # Sidebar step: Install Windows while it runs, Finish once it ended (well or not).
        SidebarStep  = if ($finished) { [Array]::IndexOf(@(Get-DeploySteps), 'Finish') } elseif ($step -like 'Waiting for the operator*' -or $countdown -gt 0) { 0 } else { [Array]::IndexOf(@(Get-DeploySteps), 'Install Windows') }
        ShowChange   = $state -eq 'Running' -and $countdown -gt 0
        ShowPower    = $finished -and $whenDone -notin 'restart', 'shutdown'
        Busy         = -not $finished -and $countdown -le 0 -and $step -notlike 'Waiting for the operator*'
        # While the wizard (or the console prompt) waits for the operator, this window hides: it has the same
        # title and sidebar, so two 'Deploy Windows' windows looked like the deployment had started twice.
        Hidden       = $state -eq 'Running' -and $countdown -le 0 -and $step -like 'Waiting for the operator*'
    }
}

function Test-ProgressRaise {
    # Whether the window should come to the front: when the deployment starts working (the wizard, which runs in
    # another process, has closed and left the console on top) and when it ends. Not on every tick, so the
    # operator can still look at the log or a command prompt.
    param($Previous, [Parameter(Mandatory)]$Current)
    if (-not $Previous) { return $true }
    ($Current.Busy -and -not $Previous.Busy) -or ($Current.Finished -and -not $Previous.Finished)
}

function New-DeployProgressForm {
    # Builds the window. Returns its controls by name; Update-DeployProgressForm fills them from a view.
    # FontScale makes every font bigger, so tests can check the layout with a font as tall as WinPE's.
    param([single]$FontScale = 1)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $font = New-Object Drawing.Font('Segoe UI', (10 * $FontScale))
    $ui = @{}
    $ui.Form = New-Object Windows.Forms.Form -Property @{
        Text = 'Deploy Windows'; ClientSize = New-Object Drawing.Size(920, 540); Font = $font
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $true
        BackColor = [Drawing.Color]::White
    }
    $ui.Title = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 16)); Size = (New-Object Drawing.Size(672, 34)); Font = New-Object Drawing.Font('Segoe UI Semibold', (16 * $FontScale)) }
    $ui.Hardware = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 52)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted') }
    $ui.Facts = New-Object Windows.Forms.Label -Property @{
        Location = (New-Object Drawing.Point(224, 84)); Size = (New-Object Drawing.Size(672, 84))
        Font = New-Object Drawing.Font([Drawing.FontFamily]::GenericMonospace, (10 * $FontScale))
    }
    $ui.Detail = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 174)); Size = (New-Object Drawing.Size(672, 44)); Font = New-Object Drawing.Font('Segoe UI', (11 * $FontScale)) }
    $ui.Bar = New-Object Windows.Forms.ProgressBar -Property @{ Location = (New-Object Drawing.Point(224, 222)); Size = (New-Object Drawing.Size(672, 26)); Minimum = 0; Maximum = 100; Style = 'Continuous' }
    $ui.Percent = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 252)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted') }
    $ui.Message = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 276)); Size = (New-Object Drawing.Size(672, 44)) }
    $ui.Log = New-Object Windows.Forms.TextBox -Property @{
        Location = (New-Object Drawing.Point(224, 324)); Size = (New-Object Drawing.Size(672, 160)); Multiline = $true; ReadOnly = $true
        ScrollBars = 'Vertical'; WordWrap = $true; BackColor = (Get-ThemeColor 'Subtle')
        Font = New-Object Drawing.Font([Drawing.FontFamily]::GenericMonospace, (9 * $FontScale))
    }
    $ui.ViewLog  = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(224, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'What happened' }
    $ui.Cmd      = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(330, 496)); Size = (New-Object Drawing.Size(150, 32)); Text = 'Command prompt' }
    $ui.CopyLogs = New-Object Windows.Forms.Button -Property @{ Text = 'Copy logs' }
    $ui.Change   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(646, 496)); Size = (New-Object Drawing.Size(250, 32)); Text = 'Change settings' }
    $ui.Shutdown = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(690, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Shut down' }
    $ui.Restart  = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(796, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Restart' }
    $ui.Form.Controls.AddRange(@($ui.Title, $ui.Hardware, $ui.Facts, $ui.Detail, $ui.Bar, $ui.Percent, $ui.Message, $ui.Log,
        $ui.ViewLog, $ui.Cmd, $ui.CopyLogs, $ui.Change, $ui.Shutdown, $ui.Restart))
    $ui.Sidebar = New-DeploySidebar -Form $ui.Form
    Set-ModernLook -Root $ui.Form -Primary $ui.Restart
    Update-DeployProgressLayout -Ui $ui
    $ui
}

function Update-DeployProgressLayout {
    # Sizes each text to the font WinPE really has and stacks them, so no line is clipped; the log box takes
    # what is left above the buttons. Run again when a text changes.
    param([Parameter(Mandatory)][hashtable]$Ui)
    $client = $Ui.Form.ClientSize
    $left = 224; $width = $client.Width - $left - 24
    foreach ($c in $Ui.Title, $Ui.Hardware, $Ui.Facts, $Ui.Detail, $Ui.Bar, $Ui.Percent, $Ui.Message, $Ui.Log) { $c.Left = $left; $c.Width = $width }
    Set-FittedHeight -Control $Ui.Title -MaxLines 1
    Set-FittedHeight -Control $Ui.Hardware -MaxLines 1
    Set-FittedHeight -Control $Ui.Facts -MinLines 4 -MaxLines 4
    Set-FittedHeight -Control $Ui.Detail -MaxLines 2
    $Ui.Bar.Height = [Math]::Max(22, [int]($Ui.Percent.Font.Height * 1.2))
    Set-FittedHeight -Control $Ui.Percent -MaxLines 1
    Set-FittedHeight -Control $Ui.Message -MinLines $(if ($Ui.Message.Text) { 1 } else { 0 }) -MaxLines 2
    if (-not $Ui.Message.Text) { $Ui.Message.Height = 0 }
    $gaps = @{ $Ui.Hardware = 10; $Ui.Facts = 10; $Ui.Percent = 8 }
    $top = Set-StackLayout -Controls @($Ui.Title, $Ui.Hardware, $Ui.Facts, $Ui.Detail, $Ui.Bar, $Ui.Percent, $Ui.Message) -Top 12 -Gap 2 -GapAfter $gaps

    $bottom = $client.Height - 12
    $buttonsTop = Set-ButtonRow -Buttons @($Ui.ViewLog, $Ui.Cmd, $Ui.CopyLogs) -Right $left -Bottom $bottom -FromLeft
    [void](Set-ButtonRow -Buttons @($Ui.Shutdown, $Ui.Restart) -Right ($client.Width - 24) -Bottom $bottom)
    [void](Set-ButtonRow -Buttons @($Ui.Change) -Right ($client.Width - 24) -Bottom $bottom)
    $logTop = $top + 10
    $Ui.Log.Top = $logTop
    $Ui.Log.Height = [Math]::Max(40, $buttonsTop - 10 - $logTop)
}

function Update-DeployProgressForm {
    # Shows a view (Get-ProgressView) and the log tail. Only changed text is set, so the window does not flicker.
    param([Parameter(Mandatory)][hashtable]$Ui, [Parameter(Mandatory)]$View, [string[]]$LogLines = @())
    $colors = @{
        Normal  = Get-ThemeColor 'Text'
        Good    = Get-ThemeColor 'Good'
        Warning = Get-ThemeColor 'Warning'
        Bad     = Get-ThemeColor 'Bad'
    }
    $set = { param($Control, $Text) if ($Control.Text -cne $Text) { $Control.Text = $Text } }
    & $set $Ui.Title $View.Title
    $Ui.Title.ForeColor = $colors[$View.Color]
    & $set $Ui.Hardware $View.Hardware
    & $set $Ui.Facts ($View.Facts -join "`r`n")
    & $set $Ui.Detail $View.Detail
    & $set $Ui.Percent $View.PercentText
    & $set $Ui.Message $View.Message
    $layoutKey = "$($View.Title)|$($View.Detail)|$($View.Message)"
    if ($Ui.LayoutKey -cne $layoutKey) { $Ui.LayoutKey = $layoutKey; Update-DeployProgressLayout -Ui $Ui }
    $Ui.Message.ForeColor = if ($View.Color -eq 'Bad') { $colors.Bad } else { $colors.Warning }
    $Ui.Bar.Value = $View.Percent
    $log = $LogLines -join "`r`n"
    if ($Ui.Log.Text -cne $log) {
        $Ui.Log.Text = $log
        $Ui.Log.SelectionStart = $Ui.Log.TextLength
        $Ui.Log.ScrollToCaret()
    }
    $Ui.Change.Visible = $View.ShowChange
    $Ui.Shutdown.Visible = $View.ShowPower
    $Ui.Restart.Visible = $View.ShowPower
    $Ui.Form.Cursor = if ($View.Busy) { [Windows.Forms.Cursors]::AppStarting } else { [Windows.Forms.Cursors]::Default }
    Set-DeploySidebarStep -Labels $Ui.Sidebar -Current $View.SidebarStep
}

function Get-DeployProblemReport {
    # What went wrong in this deploy (Get-LogProblems on Deploy.log), with the result's own message and step.
    param([string]$LogPath, $View)
    $failed = $View -and "$($View.State)" -in 'Failed', 'Stopped'
    $err = if ($View -and "$($View.State)" -eq 'Failed' -and "$($View.Message)") { "$($View.Message)" } else { '' }
    $step = if ($View -and "$($View.Detail)" -match '^(Failed while|The deploy script ended during):\s*(.+)$') { $Matches[2] } else { '' }
    Get-LogProblems -Path $LogPath -Noun 'deployment' -Failed:$failed -ErrorMessage $err -FailedStep $step
}

function Show-DeployProblemsForm {
    # The What happened button: the problems in plain words, with Open full log for the rare time every line is
    # needed. WinForms, like the rest of WinPE.
    param([string]$LogPath, $View, $Owner)
    $form = New-DeployProblemsForm -Report (Get-DeployProblemReport -LogPath $LogPath -View $View)
    if ($Owner) { [void]$form.ShowDialog($Owner) } else { [void]$form.ShowDialog() }
    $form.Dispose()
}

function New-DeployProblemsForm {
    # The What happened window filled from a Get-LogProblems report, not shown yet.
    param([Parameter(Mandatory)]$Report)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $report = $Report
    $LogPath = $Report.Path
    $font = New-Object Drawing.Font('Segoe UI', 10)
    $form = New-Object Windows.Forms.Form -Property @{
        Text = 'What happened'; ClientSize = New-Object Drawing.Size(760, 520); Font = $font; StartPosition = 'CenterParent'
        FormBorderStyle = 'Sizable'; MinimizeBox = $false; BackColor = [Drawing.Color]::White
    }
    $head = New-Object Windows.Forms.Label -Property @{
        Dock = 'Top'; Height = 64; Padding = (New-Object Windows.Forms.Padding(16, 14, 16, 0)); Text = $report.Headline
        Font = New-Object Drawing.Font('Segoe UI Semibold', 13)
        ForeColor = (Get-ThemeColor $(switch ($report.Verdict) { 'Failed' { 'Bad' } 'Warnings' { 'Warning' } 'Ok' { 'Good' } default { 'Text' } }))
    }
    $body = (Format-LogProblemsText -Report $report) -split "`r?`n" | Select-Object -Skip 1
    $box = New-Object Windows.Forms.TextBox -Property @{
        Dock = 'Fill'; Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; WordWrap = $true; BackColor = (Get-ThemeColor 'Subtle')
        Text = (@($body) -join "`r`n").Trim(); Font = New-Object Drawing.Font('Segoe UI', 10)
    }
    $bar = New-Object Windows.Forms.Panel -Property @{ Dock = 'Bottom'; Height = 56 }
    $open = New-Object Windows.Forms.Button -Property @{ Text = 'Open full log'; Size = (New-Object Drawing.Size(130, 32)) }
    $close = New-Object Windows.Forms.Button -Property @{ Text = 'Close'; Size = (New-Object Drawing.Size(100, 32)); DialogResult = 'OK' }
    $bar.Controls.AddRange(@($open, $close))
    $pad = New-Object Windows.Forms.Panel -Property @{ Dock = 'Fill'; Padding = (New-Object Windows.Forms.Padding(16, 8, 16, 0)) }
    $pad.Controls.Add($box)
    $form.Controls.AddRange(@($pad, $bar, $head))
    $form.AcceptButton = $close; $form.CancelButton = $close
    # The handlers run after this function returns: they find the buttons and the log path from the sender.
    [void](Set-ButtonRow -Buttons @($open, $close) -Right ($bar.ClientSize.Width - 16) -Bottom ($bar.ClientSize.Height - 12))
    $bar.add_Resize({ param($s) [void](Set-ButtonRow -Buttons @($s.Controls) -Right ($s.ClientSize.Width - 16) -Bottom ($s.ClientSize.Height - 12)) })
    $open.Tag = "$LogPath"
    $open.add_Click({ param($s) $p = "$($s.Tag)"; if ($p -and (Test-Path -LiteralPath $p)) { Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$p`"" } })
    $open.Enabled = [bool]($LogPath -and (Test-Path -LiteralPath $LogPath))
    Set-ModernLook -Root $form -Primary $close
    $box.SelectionStart = 0
    $form
}

function Show-DeployProgressWindow {
    <#
    .SYNOPSIS
        Shows the progress window until it is closed, refreshing every second.
    .PARAMETER DeployProcessId
        Deploy-Image.ps1's process. When it ends with the record still Running, the window says the deployment stopped.
    #>
    param(
        [Parameter(Mandatory)][string]$ProgressPath,
        [string]$LogPath = 'X:\Windows\Temp\Deploy.log',
        [int]$DeployProcessId
    )
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    $ui = New-DeployProgressForm
    # The whole screen, like the wizard: the console behind is hidden, so this is all the operator sees.
    Set-FullScreen -Form $ui.Form
    Update-DeployProgressLayout -Ui $ui
    # Event handlers run outside this function's scope, so everything they share lives here.
    $script:progress = @{ Ui = $ui; Path = $ProgressPath; Log = $LogPath; Pid = $DeployProcessId; View = $null; ProblemLines = $null }

    $refresh = {
        $p = $script:progress
        try {
            $running = if ($p.Pid) { [bool](Get-Process -Id $p.Pid -ErrorAction SilentlyContinue) } else { $true }
            $previous = $p.View
            $p.View = Get-ProgressView -Record (Read-ProgressFile -Path $p.Path) -DeployRunning $running
            # A failed or stopped deploy: the box says what went wrong and what to do, not the log's last lines.
            $lines = if ("$($p.View.State)" -in 'Failed', 'Stopped') {
                if (-not $p.ProblemLines) { $p.ProblemLines = @((Format-LogProblemsText -Report (Get-DeployProblemReport -LogPath $p.Log -View $p.View)) -split "`r?`n") }
                $p.ProblemLines
            } else { Get-LogTail -Path $p.Log }
            Update-DeployProgressForm -Ui $p.Ui -View $p.View -LogLines $lines
            if ($p.View.Hidden) {
                if ($p.Ui.Form.Visible) { $p.Ui.Form.Hide() }
                return
            }
            $wasHidden = -not $p.Ui.Form.Visible
            if ($wasHidden) { $p.Ui.Form.Show() }
            if ($wasHidden -or (Test-ProgressRaise -Previous $previous -Current $p.View)) {
                # TopMost for a moment brings it to the front; leaving it on would hide Notepad and cmd.
                $p.Ui.Form.WindowState = 'Normal'
                $p.Ui.Form.TopMost = $true; $p.Ui.Form.Activate(); $p.Ui.Form.TopMost = $false
            }
        } catch { }   # a half-written file or a closing window: the next tick tries again
    }
    $script:progress.Refresh = $refresh

    $ui.ViewLog.add_Click({ Show-DeployProblemsForm -LogPath $script:progress.Log -View $script:progress.View -Owner $script:progress.Ui.Form })
    $ui.Cmd.add_Click({ Start-Process -FilePath 'cmd.exe' })
    $ui.CopyLogs.add_Click({
        $r = try { Copy-DeployLogs } catch { $null }
        [void][Windows.Forms.MessageBox]::Show($(if ($r) { "Logs copied to $($r.Path) ($($r.Count) file(s))." } else { 'No USB stick or share to copy the logs to.' }), 'Copy logs')
    })
    $ui.Change.add_Click({
        # Deploy-Image.ps1 sees the file at the next tick of its countdown and opens the wizard instead.
        Set-Content -LiteralPath (Get-ProgressCancelPath $script:progress.Path) -Value 'change' -Encoding ascii
        $script:progress.Ui.Change.Enabled = $false
    })
    $ui.Restart.add_Click({ Start-Process -FilePath 'wpeutil.exe' -ArgumentList 'reboot' -WindowStyle Hidden })
    $ui.Shutdown.add_Click({ Start-Process -FilePath 'wpeutil.exe' -ArgumentList 'shutdown' -WindowStyle Hidden })
    $ui.Form.add_FormClosing({
        param($s, $e)
        # Closing the window does not stop the deployment, so ask before hiding a running one.
        $v = $script:progress.View
        if ($v -and -not $v.Finished -and $e.CloseReason -eq 'UserClosing') {
            $answer = [Windows.Forms.MessageBox]::Show('The deployment keeps running without this window. Close it anyway?',
                'Deploy Windows', 'YesNo', 'Question')
            if ($answer -ne 'Yes') { $e.Cancel = $true }
        }
    })

    $timer = New-Object Windows.Forms.Timer -Property @{ Interval = 1000 }
    $timer.add_Tick({ & $script:progress.Refresh })
    $ui.Form.add_Shown({ & $script:progress.Refresh; if ($script:progress.Ui.Form.Visible) { $script:progress.Ui.Form.Activate() } })
    $timer.Start()
    [Windows.Forms.Application]::Run($ui.Form)
    $timer.Dispose()
    $ui.Form.Dispose()
    $script:progress = $null
}

Export-ModuleMember -Function Read-ProgressFile, Format-LogTailLine, Get-LogTail, Update-DeployProgressLayout, Get-ProgressView, Test-ProgressRaise, New-DeployProgressForm, Update-DeployProgressForm,
    Show-DeployProgressWindow, Get-DeployProblemReport, Show-DeployProblemsForm, New-DeployProblemsForm
