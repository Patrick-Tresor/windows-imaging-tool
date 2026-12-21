# The window WinPE shows while Deploy-Image.ps1 works: hardware, what is being deployed, the current step and a
# progress bar, the end of the log, then the result with Restart, Shut down, What happened and Command prompt
# buttons (and Start over after a problem). A failed deploy shows what went wrong in plain words (src\LogProblems.psm1) in place of the log's end.
# It runs in its own process (DeployProgressWindow.ps1) so it stays responsive while DISM runs, and reads the
# progress file that DeployStatus.psm1 writes (Start-LocalProgress). WinForms, because WinPE-NetFX has no WPF.
# Get-ProgressView and Get-LogTail have no UI code, so they are tested anywhere.

$script:ModuleDir = $PSScriptRoot   # X:\Deploy in WinPE, next to Deploy-Image.ps1 (Start over)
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
            $detail = 'Nothing was erased. Click Start over to begin again.'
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
        # Patrick (2026-12-21, X1 Yoga stopped at 91 %): after a problem, the wizard again in this WinPE, no restart.
        # Never after a success: that would offer to erase a PC that was just deployed.
        ShowStartOver = $state -in 'Failed', 'Stopped', 'Cancelled'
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
    # The same frame as the wizard: side bar, title and hardware on the window, then two white cards (what is
    # deployed and how far it got; the activity log), the buttons on a footer band.
    # FontScale makes every font bigger, so tests can check the layout with a font as tall as WinPE's.
    param([single]$FontScale = 1)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $font = New-Object Drawing.Font('Segoe UI', (10 * $FontScale))
    $white = [Drawing.Color]::White
    $ui = @{}
    $ui.Form = New-Object Windows.Forms.Form -Property @{
        Text = 'Deploy Windows'; ClientSize = New-Object Drawing.Size(920, 540); Font = $font
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $true
        BackColor = (Get-ThemeColor 'Window')
    }
    $ui.Title = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 16)); Size = (New-Object Drawing.Size(672, 34)); Font = New-Object Drawing.Font('Segoe UI Semibold', (16 * $FontScale)) }
    $ui.Hardware = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 52)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted') }
    # What is deployed: up to four tiles (Computer name, Template, Image, Drivers), a small grey name over the value.
    $ui.Facts = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(224, 84)); Size = (New-Object Drawing.Size(672, 48)); BackColor = $white }
    $ui.FactTiles = @(for ($i = 0; $i -lt 4; $i++) {
        $key = New-Object Windows.Forms.Label -Property @{ ForeColor = (Get-ThemeColor 'Muted'); Font = New-Object Drawing.Font('Segoe UI', (9 * $FontScale)); AutoEllipsis = $true; BackColor = $white }
        $value = New-Object Windows.Forms.Label -Property @{ Font = New-Object Drawing.Font('Segoe UI Semibold', (11 * $FontScale)); AutoEllipsis = $true; BackColor = $white }
        $ui.Facts.Controls.AddRange(@($key, $value))
        [pscustomobject]@{ Key = $key; Value = $value }
    })
    $ui.Detail = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 174)); Size = (New-Object Drawing.Size(672, 44)); Font = New-Object Drawing.Font('Segoe UI Semibold', (12 * $FontScale)); BackColor = $white }
    # The bar is drawn here (Show-ProgressBar), in the theme colours: WinPE's own progress bar is always green.
    $ui.Bar = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(224, 222)); Size = (New-Object Drawing.Size(672, 10)); BackColor = $white; Tag = @{ Value = 0; Color = 'Accent' } }
    $ui.Bar.add_Paint({ param($s, $e) Show-ProgressBar -Bar $s -Graphics $e.Graphics })
    $ui.Percent = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 252)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted'); BackColor = $white }
    $ui.Message = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 276)); Size = (New-Object Drawing.Size(672, 44)); BackColor = $white }
    $ui.LogTitle = New-Object Windows.Forms.Label -Property @{ Text = 'Activity'; Font = New-Object Drawing.Font('Segoe UI Semibold', (10 * $FontScale)); BackColor = $white }
    $ui.Log = New-Object Windows.Forms.TextBox -Property @{
        Location = (New-Object Drawing.Point(224, 324)); Size = (New-Object Drawing.Size(672, 160)); Multiline = $true; ReadOnly = $true
        ScrollBars = 'Vertical'; WordWrap = $true; BackColor = $white; ForeColor = (Get-ThemeColor 'Muted')
        Font = New-Object Drawing.Font('Segoe UI', (9.5 * $FontScale))
    }
    $ui.ViewLog  = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(224, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'What happened' }
    $ui.Cmd      = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(330, 496)); Size = (New-Object Drawing.Size(150, 32)); Text = 'Command prompt' }
    $ui.CopyLogs = New-Object Windows.Forms.Button -Property @{ Text = 'Copy logs' }
    $ui.Change   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(646, 496)); Size = (New-Object Drawing.Size(250, 32)); Text = 'Change settings' }
    $ui.StartOver = New-Object Windows.Forms.Button -Property @{ Size = (New-Object Drawing.Size(100, 32)); Text = 'Start over' }
    $ui.Shutdown = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(690, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Shut down' }
    $ui.Restart  = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(796, 496)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Restart' }
    # Cards and footer: plain panels behind the controls (a 1-pixel edge panel under a white one), as in the wizard.
    foreach ($n in 'StatusEdge', 'LogEdge', 'FooterLine') { $ui[$n] = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Line') } }
    foreach ($n in 'StatusCard', 'LogCard') { $ui[$n] = New-Object Windows.Forms.Panel -Property @{ BackColor = $white } }
    $ui.Footer = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Subtle') }
    $ui.Form.Controls.AddRange(@($ui.Title, $ui.Hardware, $ui.Facts, $ui.Detail, $ui.Bar, $ui.Percent, $ui.Message, $ui.LogTitle, $ui.Log,
        $ui.ViewLog, $ui.Cmd, $ui.CopyLogs, $ui.Change, $ui.StartOver, $ui.Shutdown, $ui.Restart,
        $ui.FooterLine, $ui.Footer, $ui.StatusCard, $ui.StatusEdge, $ui.LogCard, $ui.LogEdge))
    foreach ($c in $ui.FooterLine, $ui.Footer, $ui.StatusCard, $ui.StatusEdge, $ui.LogCard, $ui.LogEdge) { $c.SendToBack() }
    $ui.Sidebar = New-DeploySidebar -Form $ui.Form
    Set-ModernLook -Root $ui.Form -Primary $ui.Restart
    # The log sits straight on its card, with no box of its own.
    $ui.Log.BorderStyle = 'None'
    Update-DeployProgressLayout -Ui $ui
    $ui
}

function Show-ProgressBar {
    # Paints the progress bar: a light track and the done part in the state's colour (Tag.Value, Tag.Color).
    param([Parameter(Mandatory)]$Bar, [Parameter(Mandatory)]$Graphics)
    $info = $Bar.Tag
    $value = if ($info -is [hashtable]) { [Math]::Max(0, [Math]::Min(100, [int]$info.Value)) } else { 0 }
    $color = if ($info -is [hashtable] -and $info.Color) { "$($info.Color)" } else { 'Accent' }
    $g = $Graphics
    $g.SmoothingMode = 'AntiAlias'
    $h = $Bar.ClientSize.Height; $w = $Bar.ClientSize.Width
    foreach ($part in @(@{ Width = $w; Color = 'Track' }, @{ Width = [int]($w * $value / 100); Color = $color })) {
        if ($part.Width -lt 1) { continue }
        $brush = New-Object Drawing.SolidBrush (Get-ThemeColor $part.Color)
        $path = New-Object Drawing.Drawing2D.GraphicsPath
        try {
            # Rounded ends: a half circle at each end of the bar (a plain rectangle when narrower than its height).
            if ($part.Width -ge $h) {
                $path.AddArc(0, 0, $h, $h, 90, 180)
                $path.AddArc(($part.Width - $h - 1), 0, $h, $h, 270, 180)
                $path.CloseFigure()
                $g.FillPath($brush, $path)
            } else { $g.FillRectangle($brush, 0, 0, $part.Width, $h) }
        } finally { $path.Dispose(); $brush.Dispose() }
    }
}

function Update-DeployProgressLayout {
    # Sizes each text to the font WinPE really has and stacks them, so no line is clipped; the activity card takes
    # what is left above the footer. Run again when a text changes.
    param([Parameter(Mandatory)][hashtable]$Ui)
    $client = $Ui.Form.ClientSize
    $left = 224; $width = $client.Width - $left - 24
    foreach ($c in $Ui.Title, $Ui.Hardware) { $c.Left = $left; $c.Width = $width }
    Set-FittedHeight -Control $Ui.Title -MaxLines 1
    Set-FittedHeight -Control $Ui.Hardware -MaxLines 1
    $headerBottom = Set-StackLayout -Controls @($Ui.Title, $Ui.Hardware) -Top 12 -Gap 2

    # Footer band and its buttons.
    $bottom = $client.Height - 12
    $buttonsTop = Set-ButtonRow -Buttons @($Ui.ViewLog, $Ui.Cmd, $Ui.CopyLogs) -Right $left -Bottom $bottom -FromLeft
    [void](Set-ButtonRow -Buttons @($Ui.StartOver, $Ui.Shutdown, $Ui.Restart) -Right ($client.Width - 24) -Bottom $bottom)
    [void](Set-ButtonRow -Buttons @($Ui.Change) -Right ($client.Width - 24) -Bottom $bottom)
    $sideWidth = [Math]::Max(0, $left - 24)
    $footTop = $buttonsTop - 12
    $Ui.Footer.SetBounds($sideWidth, $footTop, $client.Width - $sideWidth, $client.Height - $footTop)
    $Ui.FooterLine.SetBounds($sideWidth, $footTop - 1, $client.Width - $sideWidth, 1)

    # Status card: the fact tiles, then the step, the bar, the overall percent and any warning.
    $pad = 22
    $in = $left + $pad; $inWidth = $width - 2 * $pad
    foreach ($c in $Ui.Facts, $Ui.Detail, $Ui.Bar, $Ui.Percent, $Ui.Message) { $c.Left = $in; $c.Width = $inWidth }
    $tiles = @($Ui.FactTiles | Where-Object { $_.Key.Text })
    $tileGap = 16
    $tileWidth = if ($tiles.Count) { [int](($inWidth - $tileGap * ($tiles.Count - 1)) / $tiles.Count) } else { $inWidth }
    $factsHeight = 0
    for ($i = 0; $i -lt $Ui.FactTiles.Count; $i++) {
        $t = $Ui.FactTiles[$i]
        $shown = $i -lt $tiles.Count
        $t.Key.Visible = $shown; $t.Value.Visible = $shown
        if (-not $shown) { continue }
        $t = $tiles[$i]
        $x = $i * ($tileWidth + $tileGap)
        $t.Key.SetBounds($x, 0, $tileWidth, 10); Set-FittedHeight -Control $t.Key -MaxLines 1
        $t.Value.SetBounds($x, $t.Key.Bottom, $tileWidth, 10); Set-FittedHeight -Control $t.Value -MaxLines 1
        $factsHeight = [Math]::Max($factsHeight, $t.Value.Bottom)
    }
    $Ui.Facts.Height = $factsHeight
    Set-FittedHeight -Control $Ui.Detail -MaxLines 2
    $Ui.Bar.Height = [Math]::Max(8, [int]($Ui.Percent.Font.Height * 0.5))
    Set-FittedHeight -Control $Ui.Percent -MaxLines 1
    Set-FittedHeight -Control $Ui.Message -MinLines $(if ($Ui.Message.Text) { 1 } else { 0 }) -MaxLines 2
    if (-not $Ui.Message.Text) { $Ui.Message.Height = 0 }
    $cardTop = $headerBottom + 12
    $gaps = @{ $Ui.Facts = $(if ($factsHeight) { 18 } else { 0 }); $Ui.Detail = 8; $Ui.Bar = 6; $Ui.Percent = 6 }
    $statusBottom = Set-StackLayout -Controls @($Ui.Facts, $Ui.Detail, $Ui.Bar, $Ui.Percent, $Ui.Message) -Top ($cardTop + 18) -Gap 2 -GapAfter $gaps
    if (-not $Ui.Message.Text) { $statusBottom = $Ui.Percent.Bottom }
    $Ui.StatusEdge.SetBounds($left, $cardTop, $width, $statusBottom + 18 - $cardTop)
    $Ui.StatusCard.SetBounds($left + 1, $cardTop + 1, $width - 2, $Ui.StatusEdge.Height - 2)

    # Activity card: a heading and the end of the log, down to the footer.
    $logCardTop = $Ui.StatusEdge.Bottom + 12
    $logCardHeight = [Math]::Max(90, $footTop - 12 - $logCardTop)
    $Ui.LogEdge.SetBounds($left, $logCardTop, $width, $logCardHeight)
    $Ui.LogCard.SetBounds($left + 1, $logCardTop + 1, $width - 2, $logCardHeight - 2)
    $Ui.LogTitle.SetBounds($in, $logCardTop + 14, $inWidth, 10); Set-FittedHeight -Control $Ui.LogTitle -MaxLines 1
    $Ui.Log.SetBounds($in, $Ui.LogTitle.Bottom + 6, $inWidth, [Math]::Max(40, $Ui.LogEdge.Bottom - 14 - $Ui.LogTitle.Bottom - 6))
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
    # Each fact "Name:   value" goes in its tile: the name small and grey, the value under it.
    $facts = @($View.Facts | Where-Object { $_ })
    for ($i = 0; $i -lt $Ui.FactTiles.Count; $i++) {
        $line = if ($i -lt $facts.Count) { "$($facts[$i])" } else { '' }
        $cut = $line.IndexOf(':')
        & $set $Ui.FactTiles[$i].Key $(if ($cut -gt 0) { $line.Substring(0, $cut).Trim() } else { '' })
        & $set $Ui.FactTiles[$i].Value $(if ($cut -gt 0) { $line.Substring($cut + 1).Trim() } else { $line.Trim() })
    }
    & $set $Ui.Detail $View.Detail
    & $set $Ui.Percent $View.PercentText
    & $set $Ui.Message $View.Message
    $layoutKey = "$($View.Title)|$($View.Detail)|$($View.Message)|$($facts.Count)"
    if ($Ui.LayoutKey -cne $layoutKey) { $Ui.LayoutKey = $layoutKey; Update-DeployProgressLayout -Ui $Ui }
    $Ui.Message.ForeColor = if ($View.Color -eq 'Bad') { $colors.Bad } else { $colors.Warning }
    $barColor = @{ Normal = 'Accent'; Good = 'Good'; Warning = 'Warning'; Bad = 'Bad' }[$View.Color]
    if ($Ui.Bar.Tag.Value -ne $View.Percent -or $Ui.Bar.Tag.Color -ne $barColor) {
        $Ui.Bar.Tag = @{ Value = $View.Percent; Color = $barColor }
        $Ui.Bar.Invalidate()
    }
    $log = $LogLines -join "`r`n"
    if ($Ui.Log.Text -cne $log) {
        $Ui.Log.Text = $log
        $Ui.Log.SelectionStart = $Ui.Log.TextLength
        $Ui.Log.ScrollToCaret()
    }
    $Ui.Change.Visible = $View.ShowChange
    $Ui.Shutdown.Visible = $View.ShowPower
    $Ui.Restart.Visible = $View.ShowPower
    $Ui.StartOver.Visible = [bool]$View.ShowStartOver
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
        [int]$DeployProcessId,
        # What Start over runs: the deploy script next to this module (X:\Deploy).
        [string]$DeployScript
    )
    if (-not $DeployScript) { $DeployScript = [IO.Path]::Combine($script:ModuleDir, 'Deploy-Image.ps1') }
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    $ui = New-DeployProgressForm
    # The whole screen, like the wizard: the console behind is hidden, so this is all the operator sees.
    Set-FullScreen -Form $ui.Form
    Update-DeployProgressLayout -Ui $ui
    # Event handlers run outside this function's scope, so everything they share lives here.
    $script:progress = @{ Ui = $ui; Path = $ProgressPath; Log = $LogPath; Pid = $DeployProcessId; View = $null; ProblemLines = $null
        DeployScript = $DeployScript }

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
    $ui.StartOver.add_Click({
        # A new Deploy-Image.ps1 opens the wizard again (template, name, disk); it erases nothing before its own Confirm.
        # It starts its own progress window, so this one closes.
        $p = $script:progress
        $p.Ui.StartOver.Enabled = $false
        try {
            Add-Content -LiteralPath $p.Log -Value ('{0:yyyy-MM-dd HH:mm:ss} [INFO] ---- Start over: the deployment starts again ----' -f (Get-Date)) -ErrorAction SilentlyContinue
            Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($p.DeployScript)`"") -ErrorAction Stop
            $p.Ui.Form.Close()
        } catch {
            $p.Ui.StartOver.Enabled = $true
            [void][Windows.Forms.MessageBox]::Show("Could not start the deployment again: $($_.Exception.Message) Restart the PC instead.", 'Start over')
        }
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

Export-ModuleMember -Function Read-ProgressFile, Format-LogTailLine, Get-LogTail, Update-DeployProgressLayout, Get-ProgressView, Test-ProgressRaise, New-DeployProgressForm, Show-ProgressBar, Update-DeployProgressForm,
    Show-DeployProgressWindow, Get-DeployProblemReport, Show-DeployProblemsForm, New-DeployProblemsForm
