# Graphical deploy wizard shown in WinPE before a deployment: answer file, the passwords that are not on the
# media (all at once, never later), computer name, OU, target disk, applications, then a summary to confirm. WinForms, because WinPE-NetFX has no WPF.
# Deploy-Image.ps1 passes in the hardware and two script blocks that read an answer file and prepare its
# plan (map shares, find the image, driver pack and applications), so all deploy logic stays there.

# Steps listed down the left of the wizard and of the progress window (DeployProgress.psm1).
$script:DeploySteps = 'Template', 'Passwords', 'Name and disk', 'Applications', 'Confirm', 'Install Windows', 'Finish'

function Get-DeploySteps { $script:DeploySteps }

function Get-DeployWizardStepIndexes {
    # The fixed indexes also name the panels; optional steps are removed from the display and navigation.
    # TemplateOnly: the template is the only question, the rest comes from it.
    param([switch]$NeedsPasswords, [switch]$CustomizeApps, [switch]$TemplateOnly)
    0
    if ($TemplateOnly) { 5; 6; return }
    if ($NeedsPasswords) { 1 }
    2
    if ($CustomizeApps) { 3 }
    4; 5; 6
}

# Colours of the WinPE windows: the same palette as the admin console (src\Console\Styles.xaml).
$script:ThemeColors = @{
    Accent = '#0E6B5C'; AccentHover = '#0B5A4D'; AccentPressed = '#084638'; AccentOff = '#9CC9BE'; AccentSoft = '#E1EFEA'
    Text = '#19252D'; Muted = '#586773'; Line = '#DAE2E6'; ControlBorder = '#BECBD1'
    Hover = '#ECF1F3'; Pressed = '#E1E9ED'; Subtle = '#F7F9FA'; Track = '#DAE2E6'
    Sidebar = '#191B1D'; SidebarSelected = '#2D3136'; SidebarText = '#FFFFFF'; SidebarDone = '#A3A5A9'; SidebarTodo = '#8A8D92'
    Good = '#196C38'; Warning = '#914D09'; Bad = '#B42318'
    Window = '#F3F6F7'; SidebarAccent = '#4CC2A8'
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
    $bar = New-Object Windows.Forms.Panel -Property @{ Name = 'StepBar'; Width = 3; Left = 8; Visible = $false; BackColor = (Get-ThemeColor 'SidebarAccent') }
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
        $bar.SetBounds($Labels[$Current].Left - 4, $Labels[$Current].Top + 6, 3, $Labels[$Current].Height - 12)
        $bar.Visible = $true
    } elseif ($bar) { $bar.Visible = $false }
}

function Format-DiskChoice {
    # One line per disk in the wizard's disk list.
    param([Parameter(Mandatory)]$Disk)
    '{0}: {1} ({2:N0} GB, {3})' -f $Disk.Number, "$($Disk.FriendlyName)".Trim(), ($Disk.Size / 1GB), $Disk.BusType
}

# Only local storage buses. Never assume that an unknown device or a SAN volume is local.
$script:TargetBus = 'NVMe', 'SATA', 'ATA', 'RAID', 'SAS', 'SCSI', 'Virtual', 'SCM'

function Select-TargetDisks {
    # Disks Windows can go on, from Get-Disk output: internal, not empty, and not the disk holding the content (Exclude).
    param([object[]]$Disks = @(), [int[]]$Exclude = @())
    @($Disks | Where-Object { $_ -and "$($_.BusType)" -in $script:TargetBus -and $_.Size -gt 0 -and $_.Number -notin $Exclude } | Sort-Object Number)
}

function Get-TargetDisks {
    param([int[]]$Exclude = @())
    Select-TargetDisks -Disks @(Get-Disk) -Exclude $Exclude
}

function Get-ExternalDiskNumbers {
    # Disk numbers Windows reports as external or removable media (Win32_DiskDrive MediaType): a Thunderbolt or USB4
    # drive has bus type NVMe like the SSD inside the PC. Nothing when WMI can't say (Resolve-TargetDisk -External).
    param([scriptblock]$Drives = { Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop })
    @(try { & $Drives | Where-Object { "$($_.MediaType)" -match 'External|Removable' } | ForEach-Object { [int]$_.Index } } catch { })
}

function Get-DiskModelKey {
    # The disk's model name (FriendlyName and Model), what tells a disk with no ID or serial number from another.
    param([Parameter(Mandatory)]$Disk)
    "$($Disk.FriendlyName)|$($Disk.Model)".Trim('|', ' ')
}

function Get-DiskIdentifier([string]$Value) {
    $id = $Value.Trim()
    if ($id -match '^(?:[0\s{}:-]+|[f\s{}:-]{8,}|unknown|none|n/a|not specified|default string|to be filled by o\.e\.m\.)$') { return '' }
    $id
}

function Test-DiskHasId {
    param([Parameter(Mandatory)]$Disk)
    [bool]((Get-DiskIdentifier $Disk.UniqueId) -or (Get-DiskIdentifier $Disk.SerialNumber))
}

function Get-DiskLookalikes {
    # A shared identifier is not evidence of uniqueness. Compare all available identifiers.
    param([Parameter(Mandatory)]$Disk, [object[]]$Disks = @())
    $model = Get-DiskModelKey $Disk
    $id = Get-DiskIdentifier $Disk.UniqueId
    $serial = Get-DiskIdentifier $Disk.SerialNumber
    @(foreach ($other in Select-TargetDisks -Disks $Disks) {
        if ($other.Number -eq $Disk.Number) { continue }
        if ($id -or $serial) {
            if ($id -and $id -ne (Get-DiskIdentifier $other.UniqueId)) { continue }
            if ($serial -and $serial -ne (Get-DiskIdentifier $other.SerialNumber)) { continue }
        } elseif ((Get-DiskModelKey $other) -ne $model -or $other.BusType -ne $Disk.BusType -or $other.Size -ne $Disk.Size) {
            continue
        }
        $other
    })
}

function Get-DiskChangeReason {
    # Return a reason for refusing a disk, or null when every available detail still matches.
    param($Expected, $Current)
    if (-not $Expected -or -not $Current) { return 'missing' }
    $model = Get-DiskModelKey $Expected
    if (-not $model -and -not (Test-DiskHasId $Expected)) { return 'identity' }
    if ($model -ne (Get-DiskModelKey $Current)) { return 'identity' }
    foreach ($field in 'UniqueId', 'SerialNumber') {
        if ((Get-DiskIdentifier $Expected.$field) -ne (Get-DiskIdentifier $Current.$field)) { return 'identity' }
    }
    if ("$($Current.BusType)" -ne "$($Expected.BusType)" -or $Current.Size -ne $Expected.Size) { return 'identity' }
    $null
}

function Format-SameLookingDisks {
    # One line for the wizard and the log: which disks look the same and why the operator must pick.
    param([Parameter(Mandatory)][object[]]$Disks)
    $numbers = @($Disks | Sort-Object Number | ForEach-Object Number)
    $first = $Disks[0]
    'Disks {0} look the same ({1}, {2:N0} GB, {3}) and lack a unique identifier: pick the disk to erase.' -f (($numbers -join ' and ')), (Get-DiskModelKey $first), ($first.Size / 1GB), $first.BusType
}

function Get-SameLookingDisksWaitStep {
    # The deploy status step while a reimage job waits in the wizard for someone at the PC to pick one of the disks that
    # look the same. The Dashboard and Computers tab show it; the WinPE progress window
    # treats every 'Waiting for the operator*' step alike (DeployProgress.psm1).
    param([Parameter(Mandatory)][object[]]$Disks)
    'Waiting for the operator: disks {0} look the same, pick the disk at this PC' -f ((@($Disks | Sort-Object Number | ForEach-Object Number)) -join ' and ')
}

function Resolve-TargetDisk {
    <#
    .SYNOPSIS
        The disk Windows goes on: the first internal disk (NVMe, then SATA, then the rest), never a USB stick (they
        often take disk 0 in WinPE). -Requested (a disk the operator picked in the wizard) is kept when it is an
        internal disk; when it is gone or no longer a target, no other disk takes its place (Disk is $null and Short
        says why), so a disk nobody picked is never erased. -External: disk numbers Windows reports as external or
        removable media (a Thunderbolt or USB4 NVMe drive says NVMe like the SSD inside): picked first only when
        there is no other internal disk. Disk is $null when there is no internal disk; Reason says why in plain words.
    #>
    param([object[]]$Disks = @(), [int]$Requested = -1, [int[]]$Exclude = @(), [int[]]$External = @())
    $targets = @(Select-TargetDisks -Disks $Disks -Exclude $Exclude)
    $rank = @{ NVMe = 0; SATA = 1; ATA = 1; RAID = 2; SAS = 3; SCSI = 4 }
    $first = $targets | Sort-Object @{ Expression = { if ($_.Number -in $External) { 1 } else { 0 } } },
        @{ Expression = { $b = "$($_.BusType)"; if ($rank.ContainsKey($b)) { $rank[$b] } else { 9 } } }, Number |
        Select-Object -First 1
    if ($Requested -lt 0 -and $first) {
        $why = if ($first.Number -in $External) { 'external or removable media, explicit selection required' } else { 'the first internal disk' }
        return [pscustomobject]@{ Disk = $first; Choices = $targets; Reason = $why; RequiresChoice = $first.Number -in $External }
    }
    $hit = $targets | Where-Object Number -eq $Requested | Select-Object -First 1
    if ($hit) { return [pscustomobject]@{ Disk = $hit; Choices = $targets; Reason = "disk $Requested, as picked" } }

    $asked = $Disks | Where-Object { $_ -and $_.Number -eq $Requested } | Select-Object -First 1
    $why = if (-not $asked) { "there is no disk $Requested" }
           elseif ($asked.Number -in $Exclude) { "disk $Requested holds the deployment content ($(Format-DiskChoice $asked))" }
           elseif ("$($asked.BusType)" -notin $script:TargetBus) { "disk $Requested is a $($asked.BusType) disk ($(Format-DiskChoice $asked))" }
           else { "disk $Requested is empty or unreadable" }

    if ($Requested -ge 0) {
        # Never another disk in its place: nobody confirmed erasing that one.
        $msg = "Disk $Requested was picked, but $why. Nothing was erased: pick the disk again."
        return [pscustomobject]@{ Disk = $null; Choices = $targets; Short = $msg; Reason = $msg }
    }

    $seen = @($Disks | Where-Object { $_ } | Sort-Object Number | ForEach-Object { Format-DiskChoice $_ })
    [pscustomobject]@{
        Disk    = $null
        Choices = $targets
        # Short enough for the wizard's two lines; Reason, for the log, says what WinPE sees and how to fix it.
        Short  = 'No internal disk found, so nothing was erased. WinPE is missing the storage driver.'
        Reason = ('This PC has no internal disk that WinPE can see, so Windows has nowhere to go. Nothing was erased. ' +
            "WinPE sees: $(if ($seen) { $seen -join '; ' } else { 'no disks at all' }). " +
            'The SSD is usually hidden by Intel RST/VMD (Dell 11th gen and later ship with it on): set SATA/NVMe Operation to AHCI/NVMe in the BIOS, ' +
            'or check the "WinPE drivers in this boot image" line above: it must say Intel RST/VMD storage driver: yes.')
    }
}

function Set-WizardDiskChoices {
    # The initial inventory can be empty until the answer file loads a storage driver.
    # Keep the labels, dropdown and maintenance list in sync with the actual disk objects.
    # -NoDefault: no disk is preselected, so the operator must pick one (disks that look the same, Get-DiskLookalikes).
    param($Wiz, [object[]]$Disks, [int]$Requested = -1, [switch]$NoDefault, [int[]]$External = @())
    $Wiz.Disks = $Disks
    $Wiz.DiskBox.Items.Clear()
    $names = @(foreach ($disk in $Disks) {
        $label = Format-DiskChoice $disk
        if ($disk.Number -in $External) { "External or removable - $label" } else { $label }
    })
    foreach ($name in $names) { [void]$Wiz.DiskBox.Items.Add($name) }
    if ($names.Count -and $NoDefault) {
        $Wiz.DiskBox.SelectedIndex = -1
    } elseif ($names.Count) {
        $Wiz.DiskBox.SelectedIndex = 0
        for ($i = 0; $i -lt $Disks.Count; $i++) {
            if ($Disks[$i].Number -eq $Requested) { $Wiz.DiskBox.SelectedIndex = $i; break }
        }
    }
    $Wiz.OneDisk = $names.Count -eq 1 -and -not $NoDefault
    $Wiz.DiskText.Text = if ($Wiz.OneDisk) { $names[0] } else { '' }
    $Wiz.DiskLabel.Text = if ($Wiz.OneDisk) { 'Windows is installed on this disk, which is erased' }
                          elseif ($NoDefault -and $External.Count) { 'Check external media carefully. Pick the disk to erase.' }
                          elseif ($NoDefault) { 'These disks look the same: pick the one to erase and install Windows on' }
                          else { 'Disk to erase and install Windows on' }
    $Wiz.DiskBox.Visible = -not $Wiz.OneDisk
    $Wiz.DiskText.Visible = $Wiz.OneDisk
    $Wiz.EraseTargets = @($Disks | Where-Object { $_.Number -notin $External -and -not $_.IsOffline -and -not $_.IsReadOnly })
    $Wiz.EraseDisks.Text = @($Wiz.EraseTargets | ForEach-Object { Format-DiskChoice $_ }) -join [Environment]::NewLine
    if ($Wiz.EraseConfirm) {
        $Wiz.EraseConfirm.Checked = $false
        $Wiz.EraseConfirm.Enabled = $Wiz.EraseTargets.Count -gt 0
    }
}

function Get-AppChoices {
    # The answer file's applications first, in its order and ticked, then the rest of the library unticked.
    param([string[]]$Selected = @(), [string[]]$Available = @())
    foreach ($name in $Selected) { [pscustomobject]@{ Name = $name; Checked = $true } }
    foreach ($name in $Available | Sort-Object) {
        if ($name -notin $Selected) { [pscustomobject]@{ Name = $name; Checked = $false } }
    }
}

function Get-DeploySummary {
    # The lines shown before the disk is wiped, in the wizard and on the console.
    param(
        [Parameter(Mandatory)]$Answer,
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)]$Disk,
        [string[]]$Applications = @()
    )
    $join = if ($Answer.Membership -eq 'Domain') {
        # The account Windows will sign in as (AnswerFile.psm1), so a wrong one shows before the disk is wiped and in Deploy.log.
        $as = if (Get-Command Resolve-JoinAccount -ErrorAction SilentlyContinue) { (Resolve-JoinAccount -Answer $Answer).Account }
        "domain $($Answer.Domain)$(if ($Answer.OrganizationalUnit) { " ($($Answer.OrganizationalUnit))" })$(if ($as) { " as $as" })"
    } else { "workgroup $($Answer.Workgroup)" }
    "Template:     $($Answer.Name)"
    "Image:        $($Plan.ImagePath) (index $($Answer.ImageIndex))"
    "Drivers:      $(if ($Plan.DriverPack) { $Plan.DriverPack } else { 'inbox only' })"
    "Applications: $(if ($Applications) { $Applications -join ', ' } else { 'none' })"
    # Tasks from the Tasks tab by name and when they run.
    $named = @($Answer.Tasks | Where-Object { $_ -and $_.PSObject.Properties['Script'] -and $_.Script } | ForEach-Object { "$($_.Script) ($($_.Phase))" })
    if ($named) { "Tasks:        $($named -join ', ')" }
    "Name:         $ComputerName"
    "Joins:        $join"
    # Deploy-Image adds its own lines (BitLocker) to the plan.
    if ($Plan.PSObject.Properties['Details']) { @($Plan.Details) }
    # Recalculate for the selected disk every time the operator returns to Confirm.
    if ($Plan.PSObject.Properties['ImageBytes']) {
        $check = Get-DeployHardwareCheck -DiskBytes $Disk.Size -ImageBytes $Plan.ImageBytes -RamBytes $Plan.RamBytes
        if ($check.Stop) { throw $check.Stop }
        "Hardware:     $($check.Summary)"
        foreach ($warning in $check.Warnings) { "Warning:      $warning" }
    }
    "ERASE disk:   $(Format-DiskChoice $Disk)"
}

function Show-DeployWizard {
    <#
    .SYNOPSIS
        Shows the wizard and returns the operator's choices, or $null when they cancel.
    .OUTPUTS
        Answer (with DiskNumber, OrganizationalUnit and Applications set to the choices), Plan, ComputerName.
        Or, from Troubleshooting > Maintenance: Erase = $true and Disks (every internal disk, to wipe instead of deploying).
        With -TemplateOnly: TemplateName, as soon as a template is picked (the deploy takes everything else from it).
    #>
    param(
        [Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][string[]]$AnswerFiles,
        [string]$Default,
        [string]$ComputerName,                              # from the command line; replaces the suggested name
        [Parameter(Mandatory)][scriptblock]$ReadAnswer,     # { param($Name) } -> answer object, throws when invalid
        [Parameter(Mandatory)][scriptblock]$PreparePlan,    # { param($Answer) } -> ImagePath, DriverPack, AvailableApps, DefaultName
        [scriptblock]$MissingSecrets = { @() },             # { param($Answer) } -> Key, Label of each password to type now
        [scriptblock]$SaveSecrets = { },                    # { param($Values, $Secrets) } keeps the typed passwords (Key -> text)
        [object[]]$Disks = (Get-TargetDisks),
        [string]$Notice,                                    # one line shown on the first page, such as why there was no countdown
        [switch]$TemplateOnly                               # only the template page, its Next button starts the deploy
    )
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()

    # Event handlers run outside this function's scope, so everything they share lives here.
    $script:wiz = @{
        Page = 0; Answer = $null; Plan = $null; Disks = $Disks; Result = $null; TemplateOnly = [bool]$TemplateOnly
        ReadAnswer = $ReadAnswer; PreparePlan = $PreparePlan; ComputerName = $ComputerName
        MissingSecrets = $MissingSecrets; SaveSecrets = $SaveSecrets; Secrets = @(); SecretRows = @()
    }
    $w = $script:wiz
    $font = New-Object Drawing.Font('Segoe UI', 10)

    $form = New-Object Windows.Forms.Form -Property @{
        Text = 'Deploy Windows'; ClientSize = New-Object Drawing.Size(920, 540); Font = $font
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false
        BackColor = (Get-ThemeColor 'Window')
    }
    # The whole screen, so WinPE shows the wizard and nothing else (the console behind is hidden, see
    # Set-DeployConsoleWindow). Not TopMost: Command prompt and the log open over it.
    Set-FullScreen -Form $form
    $title = New-Object Windows.Forms.Label -Property @{
        Location = (New-Object Drawing.Point(224, 16)); Size = (New-Object Drawing.Size(672, 32)); Font = New-Object Drawing.Font('Segoe UI Semibold', 15)
    }
    $hwText = "$($Hardware.Maker) $($Hardware.Model)   Serial $($Hardware.Serial)$(if ($Hardware.Sku) { "   SKU $($Hardware.Sku)" })"
    $hwLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 50)); Size = (New-Object Drawing.Size(672, 22)); Text = $hwText; ForeColor = (Get-ThemeColor 'Muted') }
    # One or two short lines; the details of a problem go to the deploy log. AutoEllipsis ends anything longer
    # with "..." instead of cutting a line in half or needing a scroll bar.
    $err = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 410)); Size = (New-Object Drawing.Size(672, 42)); ForeColor = (Get-ThemeColor 'Bad'); AutoEllipsis = $true }
    $back   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(584, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Back' }
    $next   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(690, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Next' }
    $cancel = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(796, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Cancel'; DialogResult = 'Cancel' }
    $tools = New-Object Windows.Forms.Button -Property @{ Text = 'Troubleshooting' }
    $toolsMenu = New-Object Windows.Forms.ContextMenuStrip
    $cmdItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Command prompt' }
    $logsItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Copy logs' }
    $maintenance = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Maintenance' }
    $eraseItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Erase this PC...'; ForeColor = (Get-ThemeColor 'Bad') }
    [void]$maintenance.DropDownItems.Add($eraseItem)
    $toolsMenu.Items.AddRange(@($cmdItem, $logsItem, $maintenance))
    $eraseItem.add_Click({
        $w = $script:wiz
        if (-not $w.Disks) { $w.Error.Text = 'This PC has no internal disk to erase.'; return }
        $w.EraseConfirm.Checked = $false
        $w.Page = 5; & $w.Show
    })
    $cmdItem.add_Click({ Start-Process -FilePath 'cmd.exe' })
    $logsItem.add_Click({
        $r = try { Copy-DeployLogs -Serial $script:wiz.Serial } catch { $null }
        $script:wiz.Error.Text = if ($r) { "Logs copied to $($r.Path) ($($r.Count) file(s))." } else { 'No USB stick or share to copy the logs to.' }
    })
    $tools.add_Click({ $w = $script:wiz; $w.ToolsMenu.Show($w.Tools, 0, $w.Tools.Height) })
    $form.CancelButton = $cancel
    # Layout: the page sits on a white card on the warm window, the buttons on a footer band, and the
    # header says which step of how many this is. Update-DeployWizardLayout places them.
    $stepText = New-Object Windows.Forms.Label -Property @{ TextAlign = 'MiddleRight'; ForeColor = (Get-ThemeColor 'Muted') }
    $cardEdge = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Line') }
    $card = New-Object Windows.Forms.Panel -Property @{ BackColor = [Drawing.Color]::White }
    $footer = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Subtle') }
    $footerLine = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Line'); Height = 1 }
    $form.Controls.AddRange(@($title, $stepText, $hwLabel, $err, $back, $next, $cancel, $tools, $footerLine, $footer, $card, $cardEdge))
    foreach ($c in $footerLine, $footer, $card, $cardEdge) { $c.SendToBack() }
    $w.Sidebar = New-DeploySidebar -Form $form

    $pages = foreach ($i in 0..5) {
        $p = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(224, 84)); Size = (New-Object Drawing.Size(672, 320)); Visible = $false; BackColor = [Drawing.Color]::White }
        $form.Controls.Add($p); $p.BringToFront(); $p
    }

    # Page 0: the templates (the title says "Choose a template", so the list has no label of its own). The list sits
    # flush on the card with a 1-pixel divider on its right (no box inside the card; its own border was Windows blue).
    $w.ListEdge = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(300, 314))
        Padding = (New-Object Windows.Forms.Padding(0, 0, 1, 0)); BackColor = (Get-ThemeColor 'Line'); Tag = 'Edge' }
    $w.List = New-Object Windows.Forms.ListBox -Property @{ Dock = 'Fill'; BorderStyle = 'None'; IntegralHeight = $false }
    $w.List.Items.AddRange([object[]]$AnswerFiles)
    $w.ListEdge.Controls.Add($w.List)
    # What the picked template does: its name, then one name / value row per setting (Set-KeyValueRows).
    $w.About = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(316, 0)); Size = (New-Object Drawing.Size(356, 314)); BackColor = [Drawing.Color]::White }
    $pages[0].Controls.AddRange(@($w.ListEdge, $w.About))

    # Page 1: the passwords that are not on the media, one box each (filled in by Set-SecretRows). Skipped when
    # none is missing, such as with a WinPE password or from the network share.
    $w.SecretIntro = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 44))
        Text = 'These passwords are not on this USB stick. Type them once here: they are kept in memory for this deployment only, and nothing else is asked once Windows starts installing.' }
    $pages[1].AutoScroll = $true
    $pages[1].Controls.Add($w.SecretIntro)

    # Page 2: computer name, OU, disk.
    $w.NameBox = New-Object Windows.Forms.TextBox -Property @{ Location = (New-Object Drawing.Point(0, 24)); Size = (New-Object Drawing.Size(300, 26)); MaxLength = 15; CharacterCasing = 'Upper' }
    # The hint goes under the box: beside it, a second line had no room and was cut off.
    $w.NameHint = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 54)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted') }
    $w.JoinLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 70)); Size = (New-Object Drawing.Size(672, 22)) }
    $w.OuLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 100)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Organizational unit (empty for the default Computers container)' }
    $w.OuBox = New-Object Windows.Forms.TextBox -Property @{ Location = (New-Object Drawing.Point(0, 124)); Size = (New-Object Drawing.Size(672, 26)) }
    $w.DiskBox = New-Object Windows.Forms.ComboBox -Property @{ Location = (New-Object Drawing.Point(0, 194)); Size = (New-Object Drawing.Size(672, 26)); DropDownStyle = 'DropDownList' }
    $w.NameLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Computer name' }
    $w.DiskLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 170)); Size = (New-Object Drawing.Size(672, 22)) }
    # One internal disk: shown as text, there is nothing to pick.
    $w.DiskText = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 194)); Size = (New-Object Drawing.Size(672, 22)); Font = New-Object Drawing.Font('Segoe UI Semibold', 10) }
    $w.CustomizeApps = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Customize applications for this PC'; Visible = $false }
    $pages[2].Controls.AddRange(@($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.OuBox, $w.DiskLabel, $w.DiskBox, $w.DiskText, $w.CustomizeApps))

    # Page 3: applications.
    $w.Apps = New-Object Windows.Forms.CheckedListBox -Property @{ Location = (New-Object Drawing.Point(0, 24)); Size = (New-Object Drawing.Size(672, 290)); CheckOnClick = $true; IntegralHeight = $false }
    $w.AppsLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Applications installed at first boot (ticked ones, top to bottom)' }
    $pages[3].Controls.AddRange(@($w.AppsLabel, $w.Apps))

    # Page 4: summary and confirmation. The summary is one label pair per line (Set-SummaryRows), sized to fit: no
    # scroll bar.
    $w.Summary = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 260)); BackColor = [Drawing.Color]::White }
    $w.Confirm = New-Object Windows.Forms.CheckBox -Property @{ Location = (New-Object Drawing.Point(0, 276)); Size = (New-Object Drawing.Size(672, 26)); ForeColor = (Get-ThemeColor 'Bad') }
    $pages[4].Controls.AddRange(@($w.Summary, $w.Confirm))

    # Page 5: Erase this PC, instead of deploying. Every internal disk (not the USB stick) is overwritten.
    $w.EraseIntro = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 66))
        Text = 'For a PC that leaves the company (given away, sold or recycled): every sector of these disks is overwritten with zeros, so nothing on them can be recovered. No Windows is installed. An erase report is saved in Logs\Erase on the USB stick or share. An SSD takes minutes, a hard disk can take hours.' }
    $w.EraseDisks = New-Object Windows.Forms.TextBox -Property @{ ReadOnly = $true; Multiline = $true; ScrollBars = "Vertical"; Location = (New-Object Drawing.Point(0, 76)); Size = (New-Object Drawing.Size(672, 80)); Font = New-Object Drawing.Font('Segoe UI Semibold', 10) }
    $w.EraseConfirm = New-Object Windows.Forms.CheckBox -Property @{ Location = (New-Object Drawing.Point(0, 170)); Size = (New-Object Drawing.Size(672, 26)); ForeColor = (Get-ThemeColor 'Bad')
        Text = 'Erase every disk listed above. Nothing on them can be recovered.' }
    Set-WizardDiskChoices -Wiz $w -Disks $Disks -External @(Get-ExternalDiskNumbers)
    $pages[5].Controls.AddRange(@($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm))
    $w.EraseConfirm.add_CheckedChanged({ if ($script:wiz.Page -eq 5) { $script:wiz.Next.Enabled = $script:wiz.EraseConfirm.Checked } })

    $w.Pages = $pages; $w.Title = $title; $w.Error = $err; $w.Back = $back; $w.Next = $next; $w.Cancel = $cancel; $w.Form = $form
    $w.StepText = $stepText; $w.Card = $card; $w.CardEdge = $cardEdge; $w.Footer = $footer; $w.FooterLine = $footerLine
    $w.HwLabel = $hwLabel; $w.IsDomain = $true; $w.Tools = $tools; $w.ToolsMenu = $toolsMenu; $w.Maintenance = $maintenance; $w.Serial = $Hardware.Serial
    $w.Layout = { Update-DeployWizardLayout -Wiz $script:wiz }
    Set-ModernLook -Root $form -Primary $next
    $w.UpdateSteps = {
        $w = $script:wiz
        $visible = @(if ($w.Page -ne 5) { Get-DeployWizardStepIndexes -NeedsPasswords:([bool]$w.SecretRows.Count) -CustomizeApps:$w.CustomizeApps.Checked -TemplateOnly:$w.TemplateOnly })
        Set-DeploySidebarStep -Labels $w.Sidebar -Current $w.Page -VisibleIndexes $visible
        # "Step 2 of 5" in the header: the same steps the side list shows (Install Windows and Finish included), so
        # the two never disagree.
        $w.StepText.Text = if ($w.Page -in $visible) { 'Step {0} of {1}' -f ([array]::IndexOf([int[]]$visible, [int]$w.Page) + 1), $visible.Count } else { '' }
    }
    $w.CustomizeApps.add_CheckedChanged({ & $script:wiz.UpdateSteps })

    $w.Show = {
        $w = $script:wiz
        for ($i = 0; $i -lt $w.Pages.Count; $i++) { $w.Pages[$i].Visible = $i -eq $w.Page }
        $w.Title.Text = @('Choose a template', 'Type the passwords', $(if ($w.OneDisk) { 'Name this computer' } else { 'Name this computer and pick the disk' }), 'Choose applications', 'Ready to deploy', 'Erase this PC')[$w.Page]
        & $w.UpdateSteps
        $w.Back.Enabled = $w.Page -gt 0
        $w.Next.Text = if ($w.Page -eq 4 -or ($w.Page -eq 0 -and $w.TemplateOnly)) { 'Deploy' } elseif ($w.Page -eq 5) { 'Erase' } else { 'Next' }
        $w.Next.Enabled = if ($w.Page -eq 4) { $w.Confirm.Checked } elseif ($w.Page -eq 5) { $w.EraseConfirm.Checked } else { $true }
        $w.Maintenance.Visible = $w.Page -eq 0
        $w.Error.Text = ''
        & $w.Layout
        if ($w.Page -eq 1) {
            $first = @($w.SecretRows | Where-Object { -not $_.Box.Text } | Select-Object -First 1)
            if ($first) { [void]$first[0].Box.Focus() }
        }
    }

    # After the answer file (and its passwords): map its shares, check the image, fill in the next pages.
    $w.Prepare = {
        $w = $script:wiz
        $w.Plan = & $w.PreparePlan $w.Answer -ChoosingDisk
        $a = $w.Answer
        $w.NameBox.Text = if ($w.ComputerName) { $w.ComputerName } else { $w.Plan.DefaultName }
        $w.NameHint.Text = switch ($a.NamingMode) {
            'WMI'    { 'Suggested from the hardware. You can change it.' }
            'Custom' { "Suggested from the scheme $($a.CustomScheme). You can change it." }
            'Prompt' { 'Type the name for this PC.' }
        }
        $isDomain = $a.Membership -eq 'Domain'
        $w.JoinLabel.Text = if ($isDomain) { "Joins the domain $($a.Domain)" } else { "Joins the workgroup $($a.Workgroup)" }
        $w.OuLabel.Visible = $isDomain; $w.OuBox.Visible = $isDomain; $w.IsDomain = $isDomain
        $w.OuBox.Text = "$($a.OrganizationalUnit)"
        if ($w.Plan.PSObject.Properties['TargetDisks']) { $w.Disks = $w.Plan.TargetDisks }
        # Disks that can't be told apart: none preselected, the operator picks.
        $sameLooking = $w.Plan.PSObject.Properties['SameLookingDisks'] -and @($w.Plan.SameLookingDisks).Count
        $external = @($w.Plan.ExternalDisks | Where-Object { $null -ne $_ })
        $sameLooking = $sameLooking -or $a.DiskNumber -in $external
        Set-WizardDiskChoices -Wiz $w -Disks $w.Disks -Requested $a.DiskNumber -NoDefault:$sameLooking -External $external
        if (-not $w.Disks) { throw 'This PC has no internal disk that Windows can be installed on.' }
        $w.Apps.Items.Clear()
        foreach ($c in Get-AppChoices -Selected $a.Applications -Available $w.Plan.AvailableApps) {
            [void]$w.Apps.Items.Add($c.Name, $c.Checked)
        }
        $w.HasApps = $w.Apps.Items.Count -gt 0
        $w.CustomizeApps.Checked = $false
        $w.CustomizeApps.Visible = $w.HasApps
    }

    $w.PrepareSummary = {
        $w = $script:wiz
        $w.Disk = $w.Disks[$w.DiskBox.SelectedIndex]
        $a = $w.Answer.PSObject.Copy()
        $a.DiskNumber = $w.Disk.Number
        # Picked here by the operator: Assert-DeployTarget then accepts a disk that looks like another one.
        $a | Add-Member -NotePropertyName DiskPicked -NotePropertyValue $true -Force
        $a.OrganizationalUnit = $w.OuBox.Text.Trim()
        if ($w.CustomizeApps.Checked) { $a.Applications = @($w.Apps.CheckedItems | ForEach-Object { "$_" }) }
        $lines = @(Get-DeploySummary -Answer $a -Plan $w.Plan -ComputerName $w.NameBox.Text.Trim() -Disk $w.Disk -Applications $a.Applications)
        $w.Plan.TargetDisk = $w.Disk
        $w.Chosen = $a
        Set-SummaryRows -Wiz $w -Lines $lines
        $w.Confirm.Checked = $false
        $w.Confirm.Text = "Erase disk $($w.Disk.Number) and everything on it, then deploy"
    }

    $w.List.add_SelectedIndexChanged({
        $w = $script:wiz
        $w.Answer = $null; $w.Plan = $null
        $w.Secrets = @()
        Set-SecretRows -Wiz $w
        $w.CustomizeApps.Checked = $false
        & $w.UpdateSteps
        try {
            $a = & $w.ReadAnswer $w.List.SelectedItem
            $w.Answer = $a
            Set-KeyValueRows -Panel $w.About -Heading "$($w.List.SelectedItem)" -Lines @(
                "Image: $($a.ImageFile) (index $($a.ImageIndex))",
                "Naming: $($a.NamingMode)$(if ($a.Prefix) { ", prefix $($a.Prefix)" })",
                $(if ($a.Membership -eq 'Domain') { "Joins: domain $($a.Domain)" } else { "Joins: workgroup $($a.Workgroup)" }),
                "Applications: $(if ($a.Applications) { $a.Applications.Count } else { 'none' })",
                "Tasks: $(if (@($a.Tasks).Count) { @($a.Tasks).Count } else { 'none' })",
                "Regional: $($a.UILanguage), $($a.TimeZone)",
                "When done: $(if ($a.Shutdown) { 'shut down' } elseif ($a.Reboot) { 'restart' } else { 'stay in WinPE' })"
            )
        }
        catch {
            # A template with a problem: its name, then the problem in red.
            Set-KeyValueRows -Panel $w.About -Heading "$($w.List.SelectedItem)" -Lines @($_.Exception.Message) -Bad
        }
    })

    $w.Confirm.add_CheckedChanged({ $script:wiz.Next.Enabled = $script:wiz.Confirm.Checked })

    $back.add_Click({
        $w = $script:wiz
        # Back from Erase this PC: the first page.
        if ($w.Page -eq 5) { $w.Page = 0; & $w.Show; return }
        $w.Page--
        # The Passwords page only when the answer file needed some.
        if ($w.Page -eq 1 -and -not $w.SecretRows) { $w.Page = 0 }
        if ($w.Page -eq 3 -and -not $w.CustomizeApps.Checked) { $w.Page = 2 }
        & $w.Show
    })

    $next.add_Click({
        $w = $script:wiz
        $w.Error.Text = ''
        $w.Form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        try {
            switch ($w.Page) {
                0 {
                    if (-not $w.Answer) { throw 'Pick a template that has no problems.' }
                    if ($w.TemplateOnly) {
                        $w.Result = [pscustomobject]@{ TemplateName = "$($w.List.SelectedItem)" }
                        $w.Form.DialogResult = 'OK'
                        return
                    }
                    # Passwords that are not on the media: asked for on the next page, all at once.
                    $w.Secrets = @(& $w.MissingSecrets $w.Answer)
                    Set-SecretRows -Wiz $w -Secrets $w.Secrets
                    if ($w.Secrets) { $w.Page = 1; & $w.Show; return }
                    # Maps the answer file's shares and checks the image before going further.
                    & $w.Prepare
                    $w.Page = 1
                }
                1 {
                    $values = @{}
                    foreach ($r in $w.SecretRows) {
                        if (-not $r.Box.Text) { [void]$r.Box.Focus(); throw "Type every password. Still empty: $($r.Label.Text)." }
                        $values[$r.Key] = $r.Box.Text
                    }
                    & $w.SaveSecrets $values $w.Secrets
                    # Signs in with the join account and maps the shares: a refused password shows here, on this page.
                    & $w.Prepare
                }
                2 {
                    $problem = Test-UnattendComputerName $w.NameBox.Text.Trim()   # AnswerFile.psm1: the same rules as the unattend
                    if ($problem) { [void]$w.NameBox.Focus(); throw $problem }
                    if ($w.DiskBox.SelectedIndex -lt 0) { throw 'Pick the disk to install Windows on.' }
                    if (-not $w.CustomizeApps.Checked) { & $w.PrepareSummary; $w.Page = 3 }
                }
                3 {
                    & $w.PrepareSummary
                }
                4 {
                    $w.Result = [pscustomobject]@{ Answer = $w.Chosen; Plan = $w.Plan; ComputerName = $w.NameBox.Text.Trim() }
                    $w.Form.DialogResult = 'OK'
                    return
                }
                5 {
                    if (-not $w.EraseConfirm.Checked) { return }
                    $w.Result = [pscustomobject]@{ Erase = $true; Disks = @($w.EraseTargets) }
                    $w.Form.DialogResult = 'OK'
                    return
                }
            }
            $w.Page++
            & $w.Show
        }
        catch {
            $w.Error.Text = Get-WizardErrorText -Exception $_.Exception
            & $w.Layout
        }
        finally { $w.Form.Cursor = [Windows.Forms.Cursors]::Default }
    })

    $start = [Array]::IndexOf($AnswerFiles, $Default)
    $w.List.SelectedIndex = if ($start -ge 0) { $start } else { 0 }
    & $w.Show
    if ($Notice) { $w.Error.Text = $Notice; Set-FittedHeight -Control $w.Error -MinLines 2 -MaxLines 2 }
    # TopMost for a moment brings it to the front; leaving it on would hide Command prompt and Notepad.
    $form.Add_Shown({ $f = $script:wiz.Form; $f.TopMost = $true; $f.Activate(); $f.TopMost = $false })
    $null = $form.ShowDialog()
    $result = $w.Result
    $toolsMenu.Dispose()
    $form.Dispose()
    $script:wiz = $null
    $result
}

function Set-SecretRows {
    <#
    .SYNOPSIS
        Puts one label and one password box per missing password on the wizard's Passwords page (Wiz.Pages[1]),
        replacing the previous answer file's. Wiz.SecretRows holds Key, Label and Box of each.
    #>
    param([Parameter(Mandatory)][hashtable]$Wiz, [object[]]$Secrets = @())
    $page = $Wiz.Pages[1]
    foreach ($r in @($Wiz.SecretRows)) { $page.Controls.Remove($r.Label); $page.Controls.Remove($r.Box); $r.Label.Dispose(); $r.Box.Dispose() }
    $Wiz.SecretRows = @(foreach ($s in @($Secrets | Where-Object { $_ })) {
        $label = New-Object Windows.Forms.Label -Property @{ Text = $s.Label; Size = (New-Object Drawing.Size(400, 22)) }
        $box = New-Object Windows.Forms.TextBox -Property @{ UseSystemPasswordChar = $true; Size = (New-Object Drawing.Size(400, 26)) }
        $page.Controls.AddRange(@($label, $box))
        $box.BorderStyle = 'FixedSingle'
        [pscustomobject]@{ Key = $s.Key; Label = $label; Box = $box }
    })
}

function Get-WizardErrorText {
    <#
    .SYNOPSIS
        The short line the wizard shows for an error.
    #>
    param([Parameter(Mandatory)][Exception]$Exception)
    $Exception.Message
}

function Update-DeployWizardLayout {
    <#
    .SYNOPSIS
        Sizes every label, check box and button of the wizard to its text in the font WinPE really has, and
        stacks them so nothing overlaps or is clipped. Run again whenever texts change (each page).
    #>
    param([Parameter(Mandatory)][hashtable]$Wiz)
    $w = $Wiz
    $client = $w.Form.ClientSize
    $left = $w.Title.Left; $width = $client.Width - $left - 24
    foreach ($c in $w.Title, $w.HwLabel, $w.Error) { $c.Left = $left; $c.Width = $width }
    if ($w.StepText) { $w.Title.Width = $width - 150 }
    Set-FittedHeight -Control $w.Title -MaxLines 1
    Set-FittedHeight -Control $w.HwLabel -MaxLines 1
    $headerBottom = Set-StackLayout -Controls @($w.Title, $w.HwLabel) -Top 12 -Gap 2
    if ($w.StepText) { $w.StepText.SetBounds($left + $width - 140, $w.Title.Top, 140, $w.Title.Height) }

    $buttonsTop = Set-ButtonRow -Buttons @($w.Back, $w.Next, $w.Cancel) -Right ($client.Width - 24) -Bottom ($client.Height - 12)
    if ($w.Tools) { [void](Set-ButtonRow -Buttons @($w.Tools) -Right $left -Bottom ($client.Height - 12) -FromLeft) }
    Set-FittedHeight -Control $w.Error -MinLines 2 -MaxLines 2
    $w.Error.Top = $buttonsTop - 6 - $w.Error.Height
    $pagesBottom = $w.Error.Top

    $pageTop = $headerBottom + 10
    $pageHeight = [Math]::Max(120, $pagesBottom - 6 - $pageTop)
    # The footer band behind the buttons, from the side bar to the right edge.
    if ($w.Footer) {
        $sideWidth = [Math]::Max(0, $left - 24)
        $footTop = $buttonsTop - 12
        $w.Footer.SetBounds($sideWidth, $footTop, $client.Width - $sideWidth, $client.Height - $footTop)
        $w.FooterLine.SetBounds($sideWidth, $footTop - 1, $client.Width - $sideWidth, 1)
        $w.Error.Top = [Math]::Min($w.Error.Top, $footTop - 4 - $w.Error.Height)
        $pageHeight = [Math]::Max(120, $w.Error.Top - 6 - $pageTop)
    }
    # The white card the page sits on: the page goes inside it with room around (the step's controls use $width).
    if ($w.Card) {
        $w.CardEdge.SetBounds($left, $pageTop, $width, $pageHeight)
        $w.Card.SetBounds($left + 1, $pageTop + 1, $width - 2, $pageHeight - 2)
        $left += 22; $width -= 44; $pageTop += 18; $pageHeight -= 36
    }
    foreach ($p in $w.Pages) { $p.SetBounds($left, $pageTop, $width, $pageHeight) }

    # Page 0: the list and what the template does side by side.
    $w.ListEdge.SetBounds(0, 0, [int]($width * 0.45), $pageHeight)
    $w.About.SetBounds($w.ListEdge.Right + 24, 0, $width - $w.ListEdge.Right - 24, $pageHeight)
    if ($w.About -is [Windows.Forms.Panel]) { Update-KeyValueRows -Panel $w.About }

    # Page 1 (Passwords): the note, then a label and a box per password.
    if ($w.SecretIntro) {
        $w.SecretIntro.Width = $width - 20; Set-FittedHeight -Control $w.SecretIntro -MaxLines 3
        $rows = @($w.SecretIntro)
        $gaps = @{ $w.SecretIntro = 12 }
        foreach ($r in @($w.SecretRows)) {
            $r.Label.Width = $width - 20; Set-FittedHeight -Control $r.Label -MaxLines 2
            $r.Box.Width = [Math]::Min(420, $width - 20)
            $rows += $r.Label, $r.Box
            $gaps[$r.Box] = 10
        }
        [void](Set-StackLayout -Controls $rows -Top 0 -Gap 2 -GapAfter $gaps)
    }

    # Page 2: one field under the other; the OU only for a domain join.
    foreach ($c in $w.NameLabel, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.DiskLabel) { $c.Width = $width; Set-FittedHeight -Control $c -MaxLines 2 }
    $w.OuBox.Width = $width; $w.DiskBox.Width = $width
    $rows = @($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel)
    if ($w.IsDomain) { $rows += $w.OuLabel, $w.OuBox }
    if ($w.OneDisk -and $w.DiskText) {
        $w.DiskText.Width = $width; Set-FittedHeight -Control $w.DiskText -MaxLines 1
        $rows += $w.DiskLabel, $w.DiskText
    } else { $rows += $w.DiskLabel, $w.DiskBox }
    if ($w.HasApps) {
        $w.CustomizeApps.Width = $width
        Set-FittedHeight -Control $w.CustomizeApps -MaxLines 2
        $rows += $w.CustomizeApps
    }
    $gaps = @{}; foreach ($c in $w.NameHint, $w.JoinLabel, $w.OuBox) { $gaps[$c] = 12 }
    [void](Set-StackLayout -Controls $rows -Top 0 -Gap 2 -GapAfter $gaps)

    # Page 3: label, then the list.
    $w.AppsLabel.Width = $width; Set-FittedHeight -Control $w.AppsLabel -MaxLines 2
    $w.Apps.SetBounds(0, $w.AppsLabel.Bottom + 2, $width, $pageHeight - $w.AppsLabel.Bottom - 2)

    # Page 4: summary above the confirmation box.
    $w.Confirm.Width = $width; Set-FittedHeight -Control $w.Confirm -MaxLines 2
    $w.Confirm.Top = $pageHeight - $w.Confirm.Height
    $w.Summary.SetBounds(0, 0, $width, $w.Confirm.Top - 8)
    Update-SummaryLayout -Wiz $w

    # Page 5 (Erase this PC): the note, the disks, the confirmation.
    if ($w.EraseIntro) {
        foreach ($c in $w.EraseIntro, $w.EraseDisks, $w.EraseConfirm) { $c.Width = $width }
        Set-FittedHeight -Control $w.EraseIntro -MaxLines 5
        Set-FittedHeight -Control $w.EraseConfirm -MaxLines 2
        $w.EraseDisks.Height = [Math]::Max(40, $pageHeight - $w.EraseIntro.Height - $w.EraseConfirm.Height - 30)
        [void](Set-StackLayout -Controls @($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm) -Top 0 -Gap 12)
    }
}

function Set-KeyValueRows {
    <#
    .SYNOPSIS
        Fills a panel with one row per "Name: value" line: the name small and grey in a column, the value beside it,
        a thin line between rows, an optional heading on top. ERASE rows (and every row with -Bad) are red. Replaces
        the previous rows and returns them (Key, Value). The rows live in the panel's Tag for Update-KeyValueRows.
    #>
    param([Parameter(Mandatory)][Windows.Forms.Panel]$Panel, [string[]]$Lines = @(), [string]$Heading, [switch]$Bad)
    foreach ($c in @($Panel.Controls)) { $c.Dispose() }
    $Panel.Controls.Clear()
    $font = $Panel.Font
    $hooked = $Panel.Tag -is [hashtable] -and $Panel.Tag.Hooked
    $head = $null
    if ($Heading) {
        $head = New-Object Windows.Forms.Label -Property @{ Text = $Heading; AutoEllipsis = $true; Font = New-Object Drawing.Font('Segoe UI Semibold', ($font.Size * 1.25)) }
        $Panel.Controls.Add($head)
    }
    $rows = @(foreach ($line in @($Lines | Where-Object { $_ })) {
        $i = $line.IndexOf(':')
        $k = if ($i -gt 0) { $line.Substring(0, $i).Trim() } else { '' }
        $v = if ($i -gt 0) { $line.Substring($i + 1).Trim() } else { $line.Trim() }
        $red = $Bad -or $k -like 'ERASE*'
        $key = New-Object Windows.Forms.Label -Property @{ Text = $k; AutoEllipsis = $true; ForeColor = (Get-ThemeColor 'Muted') }
        $value = New-Object Windows.Forms.Label -Property @{ Text = $v; AutoEllipsis = $true; ForeColor = (Get-ThemeColor 'Text') }
        if ($red) { foreach ($c in $key, $value) { $c.ForeColor = Get-ThemeColor 'Bad' }; $value.Font = New-Object Drawing.Font('Segoe UI Semibold', $font.Size) }
        $Panel.Controls.AddRange(@($key, $value))
        [pscustomobject]@{ Key = $key; Value = $value }
    })
    $Panel.Tag = @{ Heading = $head; Rows = $rows; Lines = @(); Hooked = $true }
    if (-not $hooked) {
        # The lines between rows, drawn on the panel (a 1-pixel panel per row would be one more control to place).
        $Panel.add_Paint({
            param($s, $e)
            $t = $s.Tag
            if (-not ($t -is [hashtable]) -or -not $t.Lines) { return }
            $pen = New-Object Drawing.Pen (Get-ThemeColor 'Line')
            try { foreach ($y in $t.Lines) { $e.Graphics.DrawLine($pen, 0, $y, $s.ClientSize.Width, $y) } } finally { $pen.Dispose() }
        })
    }
    Update-KeyValueRows -Panel $Panel
    $rows
}

function Update-KeyValueRows {
    # Lays out Set-KeyValueRows' rows: names in one column as wide as the widest (a third of the panel at most), each
    # value beside its name, two lines at most then "..." (the full plan is in Deploy.log). Never scrolls.
    param([Parameter(Mandatory)][Windows.Forms.Panel]$Panel)
    $t = $Panel.Tag
    if (-not ($t -is [hashtable])) { return }
    $width = $Panel.ClientSize.Width
    $y = 0
    if ($t.Heading) {
        $t.Heading.SetBounds(0, 0, $width, 10); Set-FittedHeight -Control $t.Heading -MaxLines 1
        $y = $t.Heading.Bottom + 6
    }
    $rows = @($t.Rows | Where-Object { $_ })
    $keyW = 0
    foreach ($r in $rows) { $keyW = [Math]::Max($keyW, [Windows.Forms.TextRenderer]::MeasureText($r.Key.Text, $r.Key.Font).Width + 6) }
    $keyW = [Math]::Min($keyW, [int]($width * 0.35))
    # Room above and below each row: 7 px when everything fits, less (down to 1) on a small screen or a big font.
    $need = $y
    foreach ($r in $rows) {
        $r.Value.Width = [Math]::Max(40, $width - $keyW - 16); Set-FittedHeight -Control $r.Value -MaxLines 2
        $need += $r.Value.Height
    }
    $padY = if ($rows.Count) { [Math]::Max(1, [Math]::Min(7, [int][Math]::Floor(($Panel.ClientSize.Height - $need) / (2 * $rows.Count)))) } else { 7 }
    $lines = New-Object Collections.Generic.List[int]
    foreach ($r in $rows) {
        # A line above every row but the first one (the first one too under a heading).
        if (-not [object]::ReferenceEquals($r, $rows[0]) -or $t.Heading) { $lines.Add($y) }
        $top = $y + $padY
        $r.Key.SetBounds(0, $top, $keyW, 10); Set-FittedHeight -Control $r.Key -MaxLines 1
        $r.Value.SetBounds($keyW + 16, $top, [Math]::Max(40, $width - $keyW - 16), 10)
        Set-FittedHeight -Control $r.Value -MaxLines 2
        $y = [Math]::Max($r.Key.Bottom, $r.Value.Bottom) + $padY
    }
    $t.Lines = $lines.ToArray()
    $Panel.Invalidate()
}

function Set-SummaryRows {
    # Fills the Confirm page's summary (Wiz.Summary) from Get-DeploySummary's lines, the ERASE line in red.
    param([Parameter(Mandatory)][hashtable]$Wiz, [string[]]$Lines = @())
    $Wiz.SummaryRows = @(Set-KeyValueRows -Panel $Wiz.Summary -Lines $Lines)
}

function Update-SummaryLayout {
    # Lays out the Confirm page's summary rows again (the page was resized).
    param([Parameter(Mandatory)][hashtable]$Wiz)
    if ($Wiz.Summary -is [Windows.Forms.Panel]) { Update-KeyValueRows -Panel $Wiz.Summary }
}

function Show-PasswordPrompt {
    <#
    .SYNOPSIS
        Asks the operator for a password in a small window (WinForms).
        Returns the text typed, or $null when they cancel. Message says what the password is for; Problem (red)
        why the last one was refused.
    #>
    param([string]$Title = 'Deploy Windows', [Parameter(Mandatory)][string]$Message, [string]$Problem, [string]$CancelText = 'Cancel')
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $font = New-Object Drawing.Font('Segoe UI', 10)
    $form = New-Object Windows.Forms.Form -Property @{
        Text = $Title; ClientSize = New-Object Drawing.Size(520, 220); Font = $font; StartPosition = 'CenterScreen'
        FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false; TopMost = $true; BackColor = [Drawing.Color]::White
    }
    $width = 520 - 40
    $msg = New-Object Windows.Forms.Label -Property @{ Text = $Message; Left = 20; Width = $width; Font = $font }
    $err = New-Object Windows.Forms.Label -Property @{ Text = $Problem; Left = 20; Width = $width; Font = $font; ForeColor = (Get-ThemeColor 'Bad'); Visible = [bool]$Problem }
    $box = New-Object Windows.Forms.TextBox -Property @{ Left = 20; Width = $width; UseSystemPasswordChar = $true; Font = $font }
    $ok = New-Object Windows.Forms.Button -Property @{ Text = 'OK'; DialogResult = 'OK' }
    $cancel = New-Object Windows.Forms.Button -Property @{ Text = $CancelText; DialogResult = 'Cancel' }
    $form.Controls.AddRange(@($msg, $err, $box, $ok, $cancel))
    $form.AcceptButton = $ok; $form.CancelButton = $cancel
    Set-ModernLook -Root $form -Primary $ok
    # Heights from the text, never fixed: WinPE's fallback font is taller than Segoe UI.
    Set-FittedHeight -Control $msg -MaxLines 4
    $shown = @($msg) + @(if ($Problem) { Set-FittedHeight -Control $err -MaxLines 2; $err }) + @($box)
    $bottom = Set-StackLayout -Controls $shown -Top 16 -Gap 10
    [void](Set-ButtonRow -Buttons @($ok, $cancel) -Right ($width + 20) -Bottom ($bottom + 60))
    $form.ClientSize = New-Object Drawing.Size(520, ($bottom + 76))
    $form.Add_Shown({ $form.Activate(); $box.Focus() })
    $result = $form.ShowDialog()
    $text = $box.Text
    $form.Dispose()
    if ($result -eq 'OK' -and $text) { $text } else { $null }
}

# What Copy logs saves: WinPE's own logs and, once Windows is on the disk (W:), its setup and join logs.
$script:DeployLogSources = @(
    'X:\Windows\Temp\*.log', 'X:\Windows\Temp\*.json', 'X:\Windows\Logs\DISM\dism.log',
    'W:\Windows\Panther\setupact.log', 'W:\Windows\Panther\setuperr.log', 'W:\Windows\Panther\UnattendGC\*.log',
    'W:\Windows\Debug\NetSetup.LOG', 'W:\Windows\Temp\*.log'
)

function Get-LogCopyTarget {
    # Where Copy logs writes: the USB stick's DEPLOY volume, else the mapped content share (Z:), else any other
    # removable volume with a drive letter. $null when there is none.
    param([object[]]$Volumes)
    if ($null -eq $Volumes) { $Volumes = @(try { Get-Volume } catch { }) }
    $deploy = $Volumes | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -eq 'DEPLOY' } | Select-Object -First 1
    if ($deploy) { return "$($deploy.DriveLetter):\Logs" }
    if ([IO.Directory]::Exists('Z:\')) { return 'Z:\Logs' }
    $usb = $Volumes | Where-Object { $_.DriveLetter -and "$($_.DriveLetter)" -notin 'X', 'W' -and $_.DriveType -eq 'Removable' } | Select-Object -First 1
    if ($usb) { return "$($usb.DriveLetter):\Logs" }
    $null
}

function Copy-DeployLogs {
    <#
    .SYNOPSIS
        Copies the deploy logs to <target>\<serial>-<date-time> (Get-LogCopyTarget) and returns Path and Count.
        The WinPE wizard's and progress window's Copy logs button; Sources and Destination are for tests.
    #>
    param([string]$Serial, [string]$Destination, [string[]]$Sources = $script:DeployLogSources)
    if (-not $Destination) { $Destination = Get-LogCopyTarget }
    if (-not $Destination) { throw 'No USB stick or share to copy the logs to.' }
    if (-not $Serial) { $Serial = try { "$((Get-CimInstance Win32_BIOS).SerialNumber)".Trim() } catch { '' } }
    $name = "$(if ($Serial) { $Serial -replace '[^A-Za-z0-9._-]', '_' } else { 'PC' })-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
    # .NET calls only: a stick plugged in after WinPE started may have no PowerShell drive, and Join-Path,
    # Test-Path or Copy-Item then fail with "A drive with the name 'E' does not exist".
    $folder = [IO.Path]::Combine($Destination, $name)
    [void][IO.Directory]::CreateDirectory($folder)
    $count = 0
    foreach ($src in $Sources) {
        $dir = [IO.Path]::GetDirectoryName($src); $pattern = [IO.Path]::GetFileName($src)
        $files = @(try { if ([IO.Directory]::Exists($dir)) { [IO.Directory]::GetFiles($dir, $pattern) | Sort-Object } } catch { })
        foreach ($f in $files) {
            # Same names from two places (X: and W: both have Windows\Temp\Deploy.log): keep both.
            $leaf = [IO.Path]::GetFileName($f)
            $target = [IO.Path]::Combine($folder, $leaf)
            if ([IO.File]::Exists($target)) { $target = [IO.Path]::Combine($folder, ("{0}-{1}" -f $f.Substring(0, 1), $leaf)) }
            try { [IO.File]::Copy($f, $target, $true); $count++ } catch { }
        }
    }
    [pscustomobject]@{ Path = $folder; Count = $count }
}

Export-ModuleMember -Function Get-DeploySteps, Show-SidebarStepMarker, Set-KeyValueRows, Update-KeyValueRows, Get-DeployWizardStepIndexes, New-DeploySidebar, Set-SummaryRows, Update-SummaryLayout, Set-FullScreen, Set-FittingFont, Get-TextHeight, Set-FittedHeight, Set-FittedButton, Set-StackLayout, Set-ButtonRow, Update-DeployWizardLayout, Get-WizardErrorText, Set-DeploySidebarStep, Format-DiskChoice, Select-TargetDisks, Get-TargetDisks, Get-ExternalDiskNumbers, Get-DiskModelKey, Test-DiskHasId, Get-DiskLookalikes, Get-DiskChangeReason, Format-SameLookingDisks, Get-SameLookingDisksWaitStep, Resolve-TargetDisk, Get-AppChoices, Get-DeploySummary,
    Show-DeployWizard, Show-PasswordPrompt, Get-ThemeColor, Get-LogoImage, New-WinPEWallpaper, Set-ThemeButton, Set-ModernLook, Set-SecretRows, Get-LogCopyTarget, Copy-DeployLogs
