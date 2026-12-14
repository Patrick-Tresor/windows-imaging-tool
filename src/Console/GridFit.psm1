# Grids that fit their window. WPF keeps a column with a pixel width at that width, so in a smaller window the grid's
# other columns are squeezed to nothing and the last ones run off the right edge. Enable-GridFit sizes the columns
# itself whenever the grid's room changes: a pixel width in the XAML is the most that column gets, and it shrinks
# with the others when room is short (WPF's own * columns don't grow back after a column has a MaxWidth, so they
# are not used). Each column keeps at least its whole header, and every row stays on one line: text too long for its
# column ends with "..." and shows in full when pointed at (2026-12-13 cleanup: wrapped cells looked untidy).
# Text columns are sized to their rows (second cleanup, 2026-12-14): a column of short words ("7-Zip", "Task") takes
# only what its text needs, so the room goes to the columns that would otherwise be cut ("Windows 11...").

# Each fitted grid's columns and the room they were last sized for; an entry goes when its grid does.
$script:FitPlans = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
# A grid's Items -> the grid, so a change in its rows (a refresh, a filter) can size it again.
$script:FitOwners = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
# The most a column's text may ask for: one very long cell must not push every other column to its minimum.
$script:FitNeedCap = 560
# Rows measured per column: enough for any page, bounded so a long history stays quick.
$script:FitRowsMeasured = 300

# The smallest width a column can have: its whole header (headers never wrap) plus the header's padding.
function Get-GridHeaderMinWidth {
    param([string]$Header, [Windows.Media.FontFamily]$FontFamily = [Windows.Media.FontFamily]::new('Segoe UI'), [double]$FontSize = 13)
    $face = [Windows.Media.Typeface]::new($FontFamily, [Windows.FontStyles]::Normal, [Windows.FontWeights]::SemiBold, [Windows.FontStretches]::Normal)
    $widest = 0.0
    foreach ($word in @("$Header".Trim() | Where-Object { $_ })) {
        $text = [Windows.Media.FormattedText]::new($word, [Globalization.CultureInfo]::CurrentUICulture,
            [Windows.FlowDirection]::LeftToRight, $face, $FontSize, [Windows.Media.Brushes]::Black)
        $widest = [Math]::Max($widest, $text.WidthIncludingTrailingWhitespace)
    }
    [Math]::Max(40, [Math]::Ceiling($widest) + 20)
}

# Column widths for $Available pixels: each column gets $Base times one shared factor, kept between its $Min and $Max.
# The factor is the largest one that still fits, so the columns fill the grid; when even the minimums don't fit,
# every column is at its minimum and the grid scrolls sideways.
# -Need (what each column's text takes; 0 = not known, the column is sized as before): when every column's need
# fits, no column is cut: each gets at least its need, and the room left grows them as above. When they don't all
# fit, the columns that need little get what they need, and the others share the rest evenly (none below $Min).
function Get-FitColumnWidths {
    param([double[]]$Base, [double[]]$Min, [double[]]$Max, [double]$Available, [double[]]$Need)
    $n = $Base.Count
    if ($Need -and $Need.Count -eq $n -and @($Need | Where-Object { $_ -gt 0 }).Count) {
        $want = @(for ($i = 0; $i -lt $n; $i++) {
            if ($Need[$i] -gt 0) { [Math]::Max($Min[$i], $Need[$i]) }
            else { [Math]::Max($Min[$i], [Math]::Min($Max[$i], $Base[$i])) }   # not measured: its XAML width
        })
        if (($want | Measure-Object -Sum).Sum -le $Available) {
            $newMax = @(for ($i = 0; $i -lt $n; $i++) { [Math]::Max($Max[$i], $want[$i]) })
            return ,(Get-FitColumnWidths -Base $Base -Min $want -Max $newMax -Available $Available)
        }
        # Not enough room for every text: one level L, each column gets min(its need, L), at least its minimum.
        $sumAt = {
            param([double]$level)
            $t = 0.0
            for ($i = 0; $i -lt $n; $i++) { $t += [Math]::Max($Min[$i], [Math]::Min($want[$i], $level)) }
            $t
        }
        $lo = 0.0; $hi = ($want | Measure-Object -Maximum).Maximum
        for ($k = 0; $k -lt 50; $k++) { $mid = ($lo + $hi) / 2; if ((& $sumAt $mid) -le $Available) { $lo = $mid } else { $hi = $mid } }
        $w = @(for ($i = 0; $i -lt $n; $i++) { [Math]::Floor([Math]::Max($Min[$i], [Math]::Min($want[$i], $lo))) })
        $left = [Math]::Floor($Available - ($w | Measure-Object -Sum).Sum)
        for ($i = $n - 1; $i -ge 0 -and $left -gt 0; $i--) {
            $add = [Math]::Min($left, $want[$i] - $w[$i])
            if ($add -gt 0) { $w[$i] += $add; $left -= $add }
        }
        return ,$w
    }
    $at = {
        param([double]$f)
        $total = 0.0
        for ($i = 0; $i -lt $n; $i++) { $total += [Math]::Min($Max[$i], [Math]::Max($Min[$i], $Base[$i] * $f)) }
        $total
    }
    $lo = 0.0; $hi = 1000.0
    if ((& $at $hi) -le $Available) { $lo = $hi }
    else { for ($k = 0; $k -lt 50; $k++) { $mid = ($lo + $hi) / 2; if ((& $at $mid) -le $Available) { $lo = $mid } else { $hi = $mid } } }
    $w = @(for ($i = 0; $i -lt $n; $i++) { [Math]::Floor([Math]::Min($Max[$i], [Math]::Max($Min[$i], $Base[$i] * $lo))) })
    # Whole pixels: what rounding left over goes to the last column that may still grow.
    $left = [Math]::Floor($Available - ($w | Measure-Object -Sum).Sum)
    for ($i = $n - 1; $i -ge 0 -and $left -gt 0; $i--) {
        $add = [Math]::Min($left, $Max[$i] - $w[$i])
        if ($add -gt 0) { $w[$i] += $add; $left -= $add }
    }
    ,$w
}

# One grid: its columns are sized here, not by the DataGrid, every time the room for them changes. A column with a
# pixel width in the XAML never grows past it and shrinks with the others; a * column (100 px a star) takes the
# rest. Every column keeps at least its whole header; text cells stay on one line, cut with "..." and a tooltip.
function Set-DataGridFit {
    param([Parameter(Mandatory)][Windows.Controls.DataGrid]$Grid)
    $plan = @()
    foreach ($col in @($Grid.Columns)) {
        $min = Get-GridHeaderMinWidth -Header $col.Header -FontFamily $Grid.FontFamily -FontSize $Grid.FontSize
        $min = [Math]::Max($min, $col.MinWidth)
        $width = $col.Width
        $entry = $null
        if ($width.IsAbsolute) { $entry = [pscustomobject]@{ Column = $col; Base = $width.Value; Min = $min; Max = [Math]::Max($width.Value, $min) } }
        elseif ($width.IsStar) { $entry = [pscustomobject]@{ Column = $col; Base = $width.Value * 100; Min = $min; Max = [double]::PositiveInfinity } }
        if ($entry) {
            # How to measure its text (Get-DataGridColumnNeeds): the bound property, its format, and the cell's font and room.
            $entry | Add-Member -NotePropertyMembers @{ Path = ''; Format = ''; Weight = [Windows.FontWeights]::Normal; Size = $Grid.FontSize; Extra = 22.0; Need = 0.0 }
            $b = if ($col -is [Windows.Controls.DataGridTextColumn]) { $col.Binding } else { $null }
            if ($b -is [Windows.Data.Binding] -and $b.Path -and $b.Path.Path -and -not $b.Converter) {
                $entry.Path = $b.Path.Path; $entry.Format = "$($b.StringFormat)"
                $st = $col.ElementStyle
                $v = Get-StyleSetterValue $st ([Windows.Controls.TextBlock]::FontWeightProperty); if ($v -is [Windows.FontWeight]) { $entry.Weight = $v }
                $v = Get-StyleSetterValue $st ([Windows.Controls.TextBlock]::FontSizeProperty); if ($v -is [double]) { $entry.Size = $v }
                foreach ($prop in [Windows.Controls.TextBlock]::PaddingProperty, [Windows.FrameworkElement]::MarginProperty) {
                    $v = Get-StyleSetterValue $st $prop
                    if ($v -is [Windows.Thickness]) { $entry.Extra += $v.Left + $v.Right }
                }
            }
            $plan += $entry
        }

        if ($col -is [Windows.Controls.DataGridTextColumn]) {
            $base = $col.ElementStyle
            if (-not $base) { $base = [Windows.Controls.DataGridTextColumn]::DefaultElementStyle }
            $style = [Windows.Style]::new([Windows.Controls.TextBlock], $base)
            $style.Setters.Add([Windows.Setter]::new([Windows.Controls.TextBlock]::TextWrappingProperty, [Windows.TextWrapping]::NoWrap))
            $style.Setters.Add([Windows.Setter]::new([Windows.Controls.TextBlock]::TextTrimmingProperty, [Windows.TextTrimming]::CharacterEllipsis))
            $style.Setters.Add([Windows.Setter]::new([Windows.FrameworkElement]::VerticalAlignmentProperty, [Windows.VerticalAlignment]::Center))
            # The whole text on hover, unless the column already shows its own tooltip (Agent, Health, Last updated).
            if (-not (Test-StyleSetsProperty $base ([Windows.FrameworkElement]::ToolTipProperty))) {
                $tip = [Windows.Data.Binding]::new('Text')
                $tip.RelativeSource = [Windows.Data.RelativeSource]::new([Windows.Data.RelativeSourceMode]::Self)
                $style.Setters.Add([Windows.Setter]::new([Windows.FrameworkElement]::ToolTipProperty, $tip))
            }
            $col.ElementStyle = $style
        }
    }
    if (-not $plan) { return }
    foreach ($p in $plan) { $p.Column.MinWidth = $p.Min; $p.Column.Width = [Windows.Controls.DataGridLength]::new($p.Base) }

    # Remove + Add, not AddOrUpdate: Windows PowerShell 5.1's .NET Framework doesn't have it.
    [void]$script:FitPlans.Remove($Grid)
    $script:FitPlans.Add($Grid, [pscustomobject]@{ Plan = $plan; Last = ''; Dirty = $true; Pending = $false })
    # New rows (a refresh, a filter) are measured again, once the burst of changes is over.
    $owner = $null
    if (-not $script:FitOwners.TryGetValue($Grid.Items, [ref]$owner)) {
        $script:FitOwners.Add($Grid.Items, $Grid)
        [Collections.Specialized.INotifyCollectionChanged].GetEvent('CollectionChanged').AddEventHandler($Grid.Items,
            [Collections.Specialized.NotifyCollectionChangedEventHandler]{ param($s, $e) Request-DataGridFit $s })
    }
    # The handlers are plain script blocks of this module, so they reach Update-DataGridFit when WPF calls them later.
    # (A closure made inside another closure's event handler loses the outer variables: that broke the console.)
    $Grid.Add_SizeChanged({ param($s, $e) Update-DataGridFit $s })
    $Grid.Add_Loaded({
        param($s, $e)
        $sv = $s.Template.FindName('DG_ScrollViewer', $s)
        # The room also changes when the grid's own vertical scroll bar comes or goes.
        if ($sv -and -not $sv.Tag) {
            $sv.Tag = 'GridFit'
            $sv.Add_ScrollChanged({
                param($x, $e)
                if ($e.ViewportWidthChange -ne 0) { Update-DataGridFit $x.TemplatedParent }
            })
        }
        Update-DataGridFit $s
    })
}

# True when the style (or a style it is based on) sets the property.
function Test-StyleSetsProperty($Style, [Windows.DependencyProperty]$Property) {
    for ($st = $Style; $st; $st = $st.BasedOn) {
        foreach ($setter in $st.Setters) { if ($setter -is [Windows.Setter] -and $setter.Property -eq $Property) { return $true } }
    }
    $false
}

# The value the style (or a style it is based on) sets for the property, or $null.
function Get-StyleSetterValue($Style, [Windows.DependencyProperty]$Property) {
    for ($st = $Style; $st; $st = $st.BasedOn) {
        foreach ($setter in $st.Setters) { if ($setter -is [Windows.Setter] -and $setter.Property -eq $Property) { return $setter.Value } }
    }
    $null
}

# The rows changed: size the grid again when WPF is idle (a refresh can add rows one by one).
function Request-DataGridFit($Items) {
    try {
        $grid = $null; $fit = $null
        if (-not $script:FitOwners.TryGetValue($Items, [ref]$grid) -or -not $script:FitPlans.TryGetValue($grid, [ref]$fit)) { return }
        $fit.Dirty = $true
        if ($fit.Pending) { return }
        $fit.Pending = $true
        [void]$grid.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action[object]]{ param($g) Update-DataGridFit $g }, $grid)
    } catch { }
}

# What each measured column's text takes (Need): its longest value among the first rows shown, as the cell draws it
# (font, weight, padding), at most $script:FitNeedCap. 0 when the column has no text yet.
function Get-DataGridColumnNeeds($Grid, $Plan) {
    $rows = @($Grid.Items | Select-Object -First $script:FitRowsMeasured)
    $culture = [Globalization.CultureInfo]::CurrentCulture
    foreach ($p in @($Plan)) {
        $p.Need = 0.0
        if (-not $p.Path -or -not $rows) { continue }
        $face = [Windows.Media.Typeface]::new($Grid.FontFamily, [Windows.FontStyles]::Normal, $p.Weight, [Windows.FontStretches]::Normal)
        $format = if (-not $p.Format) { '' } elseif ($p.Format -match '\{0') { $p.Format } else { "{0:$($p.Format)}" }
        $done = @{}
        $widest = 0.0
        foreach ($row in $rows) {
            $v = $row
            foreach ($part in $p.Path.Split('.')) { if ($null -eq $v) { break }; $v = $v.$part }
            if ($null -eq $v) { continue }
            $text = "$v"
            if ($format) { try { $text = [string]::Format($culture, $format, $v) } catch { } }
            if (-not $text -or $done.ContainsKey($text)) { continue }
            $done[$text] = $true
            $ft = [Windows.Media.FormattedText]::new($text, $culture, [Windows.FlowDirection]::LeftToRight, $face, $p.Size, [Windows.Media.Brushes]::Black)
            $widest = [Math]::Max($widest, $ft.WidthIncludingTrailingWhitespace)
        }
        if ($widest -gt 0) { $p.Need = [Math]::Min($script:FitNeedCap, [Math]::Ceiling($widest) + $p.Extra) }
    }
}

# Sizes the columns of a grid that Set-DataGridFit prepared to the room it has now. Never throws: a layout problem
# must not stop the console.
function Update-DataGridFit($Grid) {
    try {
        $fit = $null
        if (-not ($Grid -is [Windows.Controls.DataGrid]) -or -not $script:FitPlans.TryGetValue($Grid, [ref]$fit)) { return }
        $fit.Pending = $false
        $plan = $fit.Plan
        $sv = $Grid.Template.FindName('DG_ScrollViewer', $Grid)
        $room = if ($sv -and $sv.ViewportWidth -gt 0) { $sv.ViewportWidth } else { $Grid.ActualWidth - $Grid.BorderThickness.Left - $Grid.BorderThickness.Right }
        $shown = @($plan | Where-Object { $_.Column.Visibility -eq 'Visible' })
        # Columns sized another way (Auto) keep their room.
        foreach ($col in $Grid.Columns) { if ($col.Visibility -eq 'Visible' -and -not ($plan.Column -contains $col)) { $room -= $col.ActualWidth } }
        $room = [Math]::Floor($room) - 1
        if ($room -le 0 -or -not $shown) { return }
        if ($fit.Dirty) { Get-DataGridColumnNeeds $Grid $plan; $fit.Dirty = $false; $fit.Last = '' }
        # Sized again when the room or the shown columns change (a column hidden because it is empty).
        $key = "$room|$(@($shown | ForEach-Object { $_.Column.DisplayIndex }) -join ',')"
        if ($key -eq $fit.Last) { return }
        $fit.Last = $key
        $widths = Get-FitColumnWidths -Base @($shown.Base) -Min @($shown.Min) -Max @($shown.Max) -Available $room -Need @($shown.Need)
        for ($i = 0; $i -lt $shown.Count; $i++) { $shown[$i].Column.Width = [Windows.Controls.DataGridLength]::new($widths[$i]) }
    } catch { }
}

# Every DataGrid in the window's XAML, on every tab.
function Get-LogicalDataGrids($Node) {
    if ($Node -is [Windows.Controls.DataGrid]) { $Node }
    if ($Node -is [Windows.DependencyObject]) {
        foreach ($child in [Windows.LogicalTreeHelper]::GetChildren($Node)) { Get-LogicalDataGrids $child }
    }
}

function Enable-GridFit {
    param([Parameter(Mandatory)]$Window)
    foreach ($grid in @(Get-LogicalDataGrids $Window)) { Set-DataGridFit -Grid $grid }
}

Export-ModuleMember -Function Get-GridHeaderMinWidth, Get-FitColumnWidths, Set-DataGridFit, Update-DataGridFit, Enable-GridFit
