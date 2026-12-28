# Part of DeployWizard.psm1 (dot-sourced into it): the WinPE windows' colours, sidebar and layout helpers.

# Colours of the WinPE windows: the same palette as the admin console (src\Console\Styles.xaml).
$script:ThemeColors = @{
    Accent = '#006D67'; AccentHover = '#005C58'; AccentPressed = '#004844'; AccentOff = '#9CC9BE'; AccentSoft = '#DEF4F1'
    Text = '#15253A'; Muted = '#50647B'; Line = '#D9E1EB'; ControlBorder = '#B9C7D7'
    Hover = '#EAF0F7'; Pressed = '#DFE8F2'; Subtle = '#F7F9FC'; Track = '#D9E1EB'
    Sidebar = '#112239'; SidebarSelected = '#20465A'; SidebarText = '#FFFFFF'; SidebarDone = '#B4C6D9'; SidebarTodo = '#A5B8CF'
    Good = '#196C38'; Warning = '#914D09'; Bad = '#B42318'
    Window = '#F2F5F9'; SidebarAccent = '#57DFCB'
}

function Get-ThemeColor {
    # A palette colour by name, as a System.Drawing colour.
    param([Parameter(Mandatory)][string]$Name)
    [Drawing.ColorTranslator]::FromHtml($script:ThemeColors[$Name])
}

function Get-LogoImage {
    # The tool's logo as a WinForms image, or $null when Assets\logo.png is missing or unreadable.
    $png = [IO.Path]::Combine($PSScriptRoot, 'Assets', 'logo.png')
    try { if ([IO.File]::Exists($png)) { return [Drawing.Image]::FromFile($png) } } catch { }
    $null
}

function New-WinPEWallpaper {
    <#
    .SYNOPSIS
        Draws WinPE's desktop background (Windows\System32\winpe.jpg in boot.wim): the logo and "Deploy Windows"
        in the middle of the dark graphite of the deploy windows, seen while WinPE starts and before the full-screen
        wizard opens. The stick build puts it in place of WinPE's plain blue.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$LogoPath = [IO.Path]::Combine($PSScriptRoot, 'Assets', 'logo.png'),
        [int]$Width = 1920, [int]$Height = 1080,   # most laptop screens; WinPE stretches it to the screen
        [string]$Caption = 'Deploy Windows'
    )
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object Drawing.Bitmap($Width, $Height)
    $g = [Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.TextRenderingHint = 'AntiAliasGridFit'
        $rect = New-Object Drawing.Rectangle(0, 0, $Width, $Height)
        $back = New-Object Drawing.Drawing2D.LinearGradientBrush($rect, (Get-ThemeColor 'Sidebar'), (Get-ThemeColor 'SidebarSelected'), [single]90)
        $g.FillRectangle($back, $rect); $back.Dispose()

        $size = [int]($Height * 0.22)
        $top = [int]($Height / 2 - $size * 0.8)
        if ($LogoPath -and [IO.File]::Exists($LogoPath)) {
            $logo = [Drawing.Image]::FromFile($LogoPath)
            try { $g.DrawImage($logo, [int](($Width - $size) / 2), $top, $size, $size) } finally { $logo.Dispose() }
        }
        $font = New-Object Drawing.Font('Segoe UI Semibold', [single]($Height / 30), [Drawing.FontStyle]::Regular, [Drawing.GraphicsUnit]::Pixel)
        $format = New-Object Drawing.StringFormat -Property @{ Alignment = 'Center' }
        $white = New-Object Drawing.SolidBrush([Drawing.Color]::White)
        $g.DrawString($Caption, $font, $white, (New-Object Drawing.RectangleF(0, ($top + $size + $Height * 0.03), $Width, ($Height * 0.1))), $format)
        $white.Dispose(); $font.Dispose(); $format.Dispose()

        $codec = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
        $params = New-Object Drawing.Imaging.EncoderParameters(1)
        $params.Param[0] = New-Object Drawing.Imaging.EncoderParameter([Drawing.Imaging.Encoder]::Quality, [long]92)
        $bmp.Save($Path, $codec, $params)
        $params.Dispose()
    }
    finally { $g.Dispose(); $bmp.Dispose() }
    $Path
}

function Set-ThemeButton {
    # Flat button with a thin border and a hover colour. Primary: filled with the accent colour (lighter while disabled).
    param([Parameter(Mandatory)]$Button, [switch]$Primary)
    $Button.FlatStyle = 'Flat'
    $Button.UseVisualStyleBackColor = $false
    $Button.Cursor = [Windows.Forms.Cursors]::Hand
    $Button.FlatAppearance.BorderSize = 1
    if ($Primary) {
        $Button.Tag = 'Primary'
        $back = if ($Button.Enabled) { 'Accent' } else { 'AccentOff' }
        $Button.BackColor = Get-ThemeColor $back
        $Button.ForeColor = [Drawing.Color]::White
        $Button.FlatAppearance.BorderColor = Get-ThemeColor $back
        $Button.FlatAppearance.MouseOverBackColor = Get-ThemeColor 'AccentHover'
        $Button.FlatAppearance.MouseDownBackColor = Get-ThemeColor 'AccentPressed'
    } else {
        $Button.BackColor = [Drawing.Color]::White
        $Button.ForeColor = Get-ThemeColor 'Text'
        $Button.FlatAppearance.BorderColor = Get-ThemeColor 'ControlBorder'
        $Button.FlatAppearance.MouseOverBackColor = Get-ThemeColor 'Hover'
        $Button.FlatAppearance.MouseDownBackColor = Get-ThemeColor 'Pressed'
    }
}

function Set-ThemeListBox {
    # Draws the list's rows itself: taller rows, the selected one on the soft accent colour with an accent bar on its
    # left (like the console's lists), long names cut with "...".
    param([Parameter(Mandatory)][Windows.Forms.ListBox]$List)
    $List.DrawMode = 'OwnerDrawFixed'
    $List.ItemHeight = [Math]::Max(30, $List.Font.Height + 16)
    $List.add_DrawItem({
        param($eventSource, $e)
        if ($e.Index -lt 0 -or $e.Index -ge $eventSource.Items.Count) { return }
        $selected = ($e.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0
        $back = New-Object Drawing.SolidBrush $(if ($selected) { Get-ThemeColor 'AccentSoft' } else { $eventSource.BackColor })
        try { $e.Graphics.FillRectangle($back, $e.Bounds) } finally { $back.Dispose() }
        if ($selected) {
            $bar = New-Object Drawing.SolidBrush (Get-ThemeColor 'Accent')
            try { $e.Graphics.FillRectangle($bar, $e.Bounds.X, $e.Bounds.Y, 3, $e.Bounds.Height) } finally { $bar.Dispose() }
        }
        $fore = if ($selected) { Get-ThemeColor 'AccentPressed' } else { Get-ThemeColor 'Text' }
        $rect = New-Object Drawing.Rectangle(($e.Bounds.X + 10), $e.Bounds.Y, [Math]::Max(0, $e.Bounds.Width - 12), $e.Bounds.Height)
        $flags = [Windows.Forms.TextFormatFlags]'VerticalCenter, Left, EndEllipsis, NoPrefix, SingleLine'
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $eventSource.GetItemText($eventSource.Items[$e.Index]), $eventSource.Font, $rect, $fore, $flags)
    })
    # Owner-drawn rows are not redrawn by themselves when the choice moves.
    $List.add_SelectedIndexChanged({ $this.Invalidate() })
}

function Set-ModernLook {
    <#
    .SYNOPSIS
        Gives a WinPE window (WinForms) the console's look: flat buttons with a thin border (Primary ones filled
        with the accent colour), thin borders on text boxes and lists, an accent progress bar. Colours only:
        sizes and positions stay as the layout helpers set them. Run it on the form, or on a panel whose
        controls were added later.
    #>
    param([Parameter(Mandatory)]$Root, [object[]]$Primary = @())
    # Labels, check boxes and lists without a colour of their own take the form's text colour.
    if ($Root -is [Windows.Forms.Form]) {
        $Root.ForeColor = Get-ThemeColor 'Text'
        $ico = [IO.Path]::Combine($PSScriptRoot, 'Assets', 'logo.ico')
        try { if ([IO.File]::Exists($ico)) { $Root.Icon = New-Object Drawing.Icon($ico) } } catch { }
    }
    foreach ($c in @($Root.Controls)) {
        if ($c -is [Windows.Forms.Button]) {
            $isPrimary = [bool]@($Primary | Where-Object { [object]::ReferenceEquals($_, $c) }).Count
            $hooked = "$($c.Tag)" -eq 'Primary'
            Set-ThemeButton -Button $c -Primary:$isPrimary
            # The wizard disables Next until the erase box is ticked: keep it readable as disabled.
            if ($isPrimary -and -not $hooked) { $c.add_EnabledChanged({ Set-ThemeButton -Button $this -Primary }) }
        }
        elseif ($c -is [Windows.Forms.TextBoxBase] -or $c -is [Windows.Forms.ListBox]) {
            # A list in an edge panel (Tag 'Edge', the templates) gets its border from the panel, in the theme colour.
            $c.BorderStyle = $(if ($c.Parent -and "$($c.Parent.Tag)" -eq 'Edge') { 'None' } else { 'FixedSingle' })
            # A plain list (the answer files) shows its choice in the accent colours, not Windows' blue highlight.
            if ($c -is [Windows.Forms.ListBox] -and -not ($c -is [Windows.Forms.CheckedListBox]) -and "$($c.DrawMode)" -eq 'Normal') { Set-ThemeListBox -List $c }
        }
        elseif ($c -is [Windows.Forms.ProgressBar]) {
            # WinPE has no visual styles, so the bar is drawn in these colours there.
            $c.ForeColor = Get-ThemeColor 'Accent'; $c.BackColor = Get-ThemeColor 'Track'
        }
        elseif ($c -is [Windows.Forms.Panel] -and $c.Dock -ne 'Left') { Set-ModernLook -Root $c -Primary $Primary }
    }
}

function Get-WizardVersionText {
    # "Version 853ca2f (2026-11-20 17:12)" from ToolVersion.psm1 next to this module, or nothing.
    try {
        $mod = [IO.Path]::Combine($PSScriptRoot, 'ToolVersion.psm1')
        if (-not [IO.File]::Exists($mod)) { return $null }
        Import-Module $mod -Scope Local
        'Version ' + (Get-ToolVersion -SourceRoot $PSScriptRoot).Text
    } catch { $null }
}

function New-DeploySidebar {
    # The dark band down the left of a window: a heading and the steps. Returns the step labels.
    param([Parameter(Mandatory)]$Form, [string]$Heading = 'Deploy Windows')
    $panel = New-Object Windows.Forms.Panel -Property @{ Dock = 'Left'; Width = 200; BackColor = (Get-ThemeColor 'Sidebar') }
    # The logo above the heading when Assets\logo.png is there (X:\Deploy\Assets in WinPE). The heading is the
    # panel's first control.
    $logo = Get-LogoImage
    $headTop = if ($logo) { 72 } else { 20 }
    $panel.Controls.Add((New-Object Windows.Forms.Label -Property @{
        Location = (New-Object Drawing.Point(14, $headTop)); Size = (New-Object Drawing.Size(180, 34)); Text = $Heading
        Font = New-Object Drawing.Font('Segoe UI Semibold', 14); ForeColor = [Drawing.Color]::White
    }))
    Set-FittingFont -Label $panel.Controls[0]
    if ($logo) {
        $panel.Controls.Add((New-Object Windows.Forms.PictureBox -Property @{
            Location = (New-Object Drawing.Point(16, 18)); Size = (New-Object Drawing.Size(48, 48)); SizeMode = 'Zoom'; Image = $logo; BackColor = (Get-ThemeColor 'Sidebar')
        }))
    }
    # The tool version at the bottom, small: which build this stick is, without opening the log.
    $version = Get-WizardVersionText
    if ($version) {
        $panel.Controls.Add((New-Object Windows.Forms.Label -Property @{
            Dock = 'Bottom'; Height = 28; Text = $version; TextAlign = 'MiddleLeft'; Padding = (New-Object Windows.Forms.Padding(14, 0, 0, 0))
            Font = New-Object Drawing.Font('Segoe UI', 8); ForeColor = (Get-ThemeColor 'SidebarTodo'); BackColor = (Get-ThemeColor 'Sidebar')
        }))
    }
    $stepsTop = $headTop + 64
    # Each step: a round marker (its number, a tick once done) drawn by Show-SidebarStepMarker, then its name.
    $labels = for ($i = 0; $i -lt $script:DeploySteps.Count; $i++) {
        $l = New-Object Windows.Forms.Label -Property @{
            Location = (New-Object Drawing.Point(12, ($stepsTop + 40 * $i))); Size = (New-Object Drawing.Size(176, 34))
            Text = $script:DeploySteps[$i]; Padding = (New-Object Windows.Forms.Padding(40, 0, 0, 0)); TextAlign = 'MiddleLeft'
            Tag = @{ Number = $i + 1; State = 'Todo' }
        }
        $l.add_Paint({ param($s, $e) Show-SidebarStepMarker -Label $s -Graphics $e.Graphics })
        $panel.Controls.Add($l); $l
    }
    # The accent bar left of the current step (Set-DeploySidebarStep moves it), as in the console's side bar.
    $bar = New-Object Windows.Forms.Panel -Property @{ Name = 'StepBar'; Width = 3; Left = 12; Visible = $false; BackColor = (Get-ThemeColor 'SidebarAccent') }
    $panel.Controls.Add($bar); $bar.BringToFront()
    $Form.Controls.Add($panel)
    $labels
}

function Show-SidebarStepMarker {
    # The round marker left of a side bar step: an outlined number to do, a filled accent number for the current
    # step, a filled tick once done. Drawn, not typed: WinPE's fonts have no tick character.
    param([Parameter(Mandatory)]$Label, [Parameter(Mandatory)]$Graphics)
    $info = $Label.Tag
    if (-not ($info -is [hashtable])) { return }
    $g = $Graphics
    $g.SmoothingMode = 'AntiAlias'
    $d = [Math]::Min(24, $Label.Height - 8)
    $x = 10; $y = [int](($Label.Height - $d) / 2)
    $state = "$($info.State)"
    if ($state -eq 'Todo') {
        $pen = New-Object Drawing.Pen((Get-ThemeColor 'SidebarTodo'), [single]1.5)
        try { $g.DrawEllipse($pen, $x, $y, $d, $d) } finally { $pen.Dispose() }
    } else {
        $fill = New-Object Drawing.SolidBrush (Get-ThemeColor $(if ($state -eq 'Current') { 'SidebarAccent' } else { 'SidebarSelected' }))
        try { $g.FillEllipse($fill, $x, $y, $d, $d) } finally { $fill.Dispose() }
    }
    if ($state -eq 'Done') {
        $pen = New-Object Drawing.Pen((Get-ThemeColor 'SidebarAccent'), [single]2)
        try {
            $pen.StartCap = 'Round'; $pen.EndCap = 'Round'; $pen.LineJoin = 'Round'
            $pts = [Drawing.PointF[]]@(
                (New-Object Drawing.PointF(($x + $d * 0.28), ($y + $d * 0.52))),
                (New-Object Drawing.PointF(($x + $d * 0.44), ($y + $d * 0.68))),
                (New-Object Drawing.PointF(($x + $d * 0.73), ($y + $d * 0.36))))
            $g.DrawLines($pen, $pts)
        } finally { $pen.Dispose() }
        return
    }
    $font = New-Object Drawing.Font('Segoe UI Semibold', [single]($d * 0.42), [Drawing.FontStyle]::Regular, [Drawing.GraphicsUnit]::Pixel)
    try {
        $fore = Get-ThemeColor $(if ($state -eq 'Current') { 'Sidebar' } else { 'SidebarTodo' })
        $flags = [Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine, NoPadding'
        [Windows.Forms.TextRenderer]::DrawText($g, "$($info.Number)", $font, (New-Object Drawing.Rectangle($x, $y, $d, $d)), $fore, $flags)
    } finally { $font.Dispose() }
}

function Set-FullScreen {
    # Makes a WinPE window fill the screen with no title bar, as Windows Setup does. The layout functions size
    # everything from the window's ClientSize, so they run after this.
    param([Parameter(Mandatory)]$Form)
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $Form.FormBorderStyle = 'None'
    $Form.StartPosition = 'Manual'
    $Form.Bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
}

function Set-FittingFont {
    # Shrinks a label's font until its text fits on one line. WinPE has fewer fonts and some PCs scale the
    # screen, so text measured for Segoe UI at 96 dpi was cut off ("Deploy Win", "Computer nam").
    param([Parameter(Mandatory)]$Label)
    $font = $Label.Font
    $room = $Label.Width - $Label.Padding.Horizontal - 2
    while ($font.Size -gt 7 -and [Windows.Forms.TextRenderer]::MeasureText($Label.Text, $font).Width -gt $room) {
        $font = New-Object Drawing.Font($font.FontFamily, ($font.Size - 0.5), $font.Style)
    }
    $Label.Font = $font
}

function Get-TextHeight {
    # Pixels the text needs at this width with word wrap, in this font. WinPE has fewer fonts than Windows and
    # its fallback is taller than Segoe UI, so fixed heights clipped the bottom of every line.
    param([string]$Text, [Parameter(Mandatory)]$Font, [Parameter(Mandatory)][int]$Width, [int]$MinLines = 1)
    $flags = [Windows.Forms.TextFormatFlags]::WordBreak -bor [Windows.Forms.TextFormatFlags]::TextBoxControl
    $line = [Windows.Forms.TextRenderer]::MeasureText('Ag', $Font).Height
    $h = if ($Text) { [Windows.Forms.TextRenderer]::MeasureText($Text, $Font, (New-Object Drawing.Size([Math]::Max(1, $Width), [int]::MaxValue)), $flags).Height } else { 0 }
    [Math]::Max($h, $line * $MinLines)
}

function Set-FittedHeight {
    <#
    .SYNOPSIS
        Makes a label or check box tall enough for its text (wrapped to its width), between MinLines and MaxLines.
        Beyond MaxLines the text ends with "..." (AutoEllipsis): details belong in the log, not in a scroll bar.
    #>
    param([Parameter(Mandatory)]$Control, [int]$MinLines = 1, [int]$MaxLines = 0)
    $room = $Control.Width - $Control.Padding.Horizontal - $(if ($Control -is [Windows.Forms.CheckBox]) { 24 } else { 2 })
    $line = [Windows.Forms.TextRenderer]::MeasureText('Ag', $Control.Font).Height
    $h = Get-TextHeight -Text $Control.Text -Font $Control.Font -Width $room -MinLines $MinLines
    if ($MaxLines -gt 0 -and $h -gt $line * $MaxLines) {
        $h = $line * $MaxLines
        if ($Control -is [Windows.Forms.Label]) { $Control.AutoEllipsis = $true }
    }
    $Control.Height = $h + $Control.Padding.Vertical + 4
}

function Set-FittedButton {
    # Widens and heightens a button until its text fits ("Command pro" was cut off in WinPE). Never shrinks it.
    param([Parameter(Mandatory)]$Button)
    $size = [Windows.Forms.TextRenderer]::MeasureText($Button.Text, $Button.Font)
    $Button.Width = [Math]::Max(100, $size.Width + 24)
    $Button.Height = [Math]::Max(32, $size.Height + 12)
}

function Set-StackLayout {
    <#
    .SYNOPSIS
        Places controls one under the other from Top, each Gap pixels below the previous one, at their current
        heights (Set-FittedHeight them first). Returns the bottom of the last one. Pass only the controls that
        are shown: hidden ones leave no gap.
    #>
    param([Parameter(Mandatory)][object[]]$Controls, [int]$Top = 0, [int]$Gap = 4, [hashtable]$GapAfter = @{})
    $y = $Top
    foreach ($c in $Controls) {
        $c.Top = $y
        $y = $c.Bottom + $(if ($GapAfter.ContainsKey($c)) { $GapAfter[$c] } else { $Gap })
    }
    $y - $Gap
}

function Set-ButtonRow {
    # Fits each button to its text, then lines them up from the right edge leftwards, bottoms at Bottom.
    param([Parameter(Mandatory)][object[]]$Buttons, [Parameter(Mandatory)][int]$Right, [Parameter(Mandatory)][int]$Bottom, [int]$Gap = 6, [switch]$FromLeft)
    foreach ($b in $Buttons) { Set-FittedButton -Button $b }
    $h = ($Buttons | Measure-Object -Property Height -Maximum).Maximum
    if ($FromLeft) {
        $x = $Right
        foreach ($b in $Buttons) { $b.Height = $h; $b.Top = $Bottom - $h; $b.Left = $x; $x = $b.Right + $Gap }
    } else {
        $x = $Right
        foreach ($b in @($Buttons)[($Buttons.Count - 1)..0]) { $b.Height = $h; $b.Top = $Bottom - $h; $b.Left = $x - $b.Width; $x = $b.Left - $Gap }
    }
    $Bottom - $h
}

function Set-DeploySidebarStep {
    # Steps before Current are done, Current is bold and white on a highlight, the rest are dimmed.
    param(
        [Parameter(Mandatory)][object[]]$Labels,
        [Parameter(Mandatory)][int]$Current,
        [AllowEmptyCollection()][int[]]$VisibleIndexes
    )
    $filtered = $PSBoundParameters.ContainsKey('VisibleIndexes')
    $top = $Labels[0].Top
    $number = 0
    for ($i = 0; $i -lt $Labels.Count; $i++) {
        if ($filtered) {
            $Labels[$i].Visible = $i -in $VisibleIndexes
            if ($i -notin $VisibleIndexes) { continue }
            $Labels[$i].Top = $top + 40 * $number
            $number++
        } else { $number = $i + 1 }
        $state = if ($i -eq $Current) { 'Current' } elseif ($i -lt $Current) { 'Done' } else { 'Todo' }
        $Labels[$i].Tag = @{ Number = $number; State = $state }
        $Labels[$i].Invalidate()
        $Labels[$i].Font = New-Object Drawing.Font('Segoe UI', 10, $(if ($i -eq $Current) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }))
        $Labels[$i].ForeColor = Get-ThemeColor $(if ($i -eq $Current) { 'SidebarText' } elseif ($i -lt $Current) { 'SidebarDone' } else { 'SidebarTodo' })
        $Labels[$i].BackColor = Get-ThemeColor $(if ($i -eq $Current) { 'SidebarSelected' } else { 'Sidebar' })
        Set-FittingFont -Label $Labels[$i]
    }
    $bar = $Labels[0].Parent.Controls['StepBar']
    if ($bar -and $Current -ge 0 -and $Current -lt $Labels.Count -and $Labels[$Current].Visible) {
        $step = $Labels[$Current]
        $bar.SetBounds($step.Left, $step.Top + [int](($step.Height - 18) / 2), 3, 18)
        $bar.Visible = $true
    } elseif ($bar) { $bar.Visible = $false }
}
