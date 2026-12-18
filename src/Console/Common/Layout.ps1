# Admin console layout (dot-sourced into ImagingConsole.ps1 after the tabs, so it shares their scope): the details
# panel right of a list that shows the selected row. The pages are in a top menu (no side bar).

#region Motion: a page or a details panel glides into place

function Start-SlideIn($Element, [double]$FromX = 0, [double]$FromY = 0, [double]$Seconds = 0.2) {
    # Fades the element in from a few pixels away. Its own values stay as they are: the animations stop at the end
    # (FillBehavior Stop) and leave no transform behind. Off when Windows' "Animation effects" setting is off.
    if (-not $Element -or -not [Windows.SystemParameters]::ClientAreaAnimation) { return }
    $span = [Windows.Duration]::new([TimeSpan]::FromSeconds($Seconds))
    $ease = New-Object Windows.Media.Animation.QuadraticEase -Property @{ EasingMode = 'EaseOut' }
    $fade = New-Object Windows.Media.Animation.DoubleAnimation -Property @{ From = 0; To = 1; Duration = $span; FillBehavior = 'Stop' }
    $Element.BeginAnimation([Windows.UIElement]::OpacityProperty, $fade)
    if ($FromX -or $FromY) {
        $move = New-Object Windows.Media.TranslateTransform
        $Element.RenderTransform = $move
        foreach ($p in @(@([Windows.Media.TranslateTransform]::XProperty, $FromX), @([Windows.Media.TranslateTransform]::YProperty, $FromY))) {
            if (-not $p[1]) { continue }
            $a = New-Object Windows.Media.Animation.DoubleAnimation -Property @{ From = $p[1]; To = 0; Duration = $span; EasingFunction = $ease; FillBehavior = 'Stop' }
            $move.BeginAnimation($p[0], $a)
        }
    }
}

#endregion

#region Top menu: on a narrow window only the logo stays left of the pages, so every page name still fits

$window.Add_SizeChanged({ $ui.PnlBrandText.Visibility = if ($window.ActualWidth -lt 1120) { 'Collapsed' } else { 'Visible' } })

#endregion

#region Details panel: the selected row of a list, its fields and its actions

$script:RowDetails = @{}

function Add-RowDetails {
    <#
    .SYNOPSIS
        Shows the selected row of -DataGrid in -Panel (a Border with the DetailsPanel style): its name, its columns as
        label/value lines, and the grid's right-click menu entries as buttons (the first one filled), so a row's
        actions are one click away. -Extra: a script block given the row that returns more sections,
        @{ Title; Lines = @('...') }. -Keep: the column headers the list keeps while the panel is open (the panel
        shows the others), so its rows stay on one line. -Skip: column headers left out of the panel's lines because
        -Title already says them. The panel hides while no row is selected; its close button clears the selection.
    #>
    param([Parameter(Mandatory)]$DataGrid, [Parameter(Mandatory)]$Panel, [scriptblock]$Extra, [int]$Buttons = 2, [string[]]$Keep = @(),
        [scriptblock]$Title, [string[]]$Skip = @())
    # -Title: a script block given the row that returns the panel's heading (default: the first column).
    $script:RowDetails[$DataGrid.Name] = @{ Panel = $Panel; Extra = $Extra; Buttons = $Buttons; Keep = $Keep; Hidden = $null; Title = $Title; Skip = $Skip }
    $DataGrid.Add_SelectionChanged({
        param($eventSource, $e)
        if ($e.OriginalSource -ne $eventSource) { return }   # a combo box in a cell
        Invoke-Safely { Show-RowDetails $eventSource }
    })
}

function Get-RowDetailValue($Row, $Column) {
    # The text a grid column shows for a row: its binding's property (template columns: their sort property).
    $path = ''
    if ($Column -is [Windows.Controls.DataGridBoundColumn] -and $Column.Binding -and $Column.Binding.Path) { $path = "$($Column.Binding.Path.Path)" }
    if (-not $path) { $path = "$($Column.SortMemberPath)" }
    if (-not $path -or $path.Contains('.')) { return '' }
    $v = $Row.$path
    if ($null -eq $v) { return '' }
    if ($v -is [datetime]) { return $v.ToString('yyyy-MM-dd HH:mm') }
    "$(@($v) -join ', ')".Trim()
}

function New-DetailsText([string]$Text, [string]$Brush = 'TextBrush', [double]$Size = 13, [string]$Weight = 'Normal') {
    $t = New-Object Windows.Controls.TextBlock -Property @{ Text = $Text; TextWrapping = 'Wrap'; FontSize = $Size; FontWeight = $Weight }
    $t.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $Brush)
    $t
}

function New-DetailsSection([string]$Title) {
    $b = New-Object Windows.Controls.Border -Property @{ BorderThickness = [Windows.Thickness]::new(0, 1, 0, 0); Padding = [Windows.Thickness]::new(18, 12, 18, 12) }
    $b.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, 'LineBrush')
    $s = New-Object Windows.Controls.StackPanel
    if ($Title) {
        $h = New-DetailsText $Title 'MutedBrush' 12 'SemiBold'
        $h.Margin = [Windows.Thickness]::new(0, 0, 0, 8)
        [void]$s.Children.Add($h)
    }
    $b.Child = $s
    $b
}

function Get-RowMenuButtons($Grid, $Row) {
    # The top-level entries of the grid's right-click menu that act on the row, as the menu would show them now.
    $menu = $Grid.ContextMenu
    if (-not $menu -or -not ($menu.Tag -is [hashtable]) -or -not $menu.Tag.Entries) { return @() }
    foreach ($e in $menu.Tag.Entries) {
        $m = $e.MenuItem
        if ($m.Parent -ne $menu -or -not ($m.Tag -is [hashtable]) -or -not $m.Tag.Click) { continue }
        if ($e.VisibleWhen -and -not [bool]$(try { & $e.VisibleWhen $Grid $Row $e.Data } catch { $false })) { continue }
        $enabled = if ($e.When) { [bool]$(try { & $e.When $Row $e.Data } catch { $false }) } else { [bool]$Row }
        if (-not $enabled) { continue }
        $text = if ($e.Text) { "$(try { & $e.Text $Row $e.Data } catch { $e.Header })" } else { "$($e.Header)" }
        [pscustomobject]@{ Text = $text; Tag = $m.Tag }
    }
}

function Set-RowDetailsColumns($Grid, [bool]$Open) {
    # While the panel is open only the -Keep columns stay in the list; closing it gives back the columns as they were
    # (the ones hidden with the column chooser stay hidden).
    $t = $script:RowDetails[$Grid.Name]
    if (-not $t.Keep) { return }
    if ($Open -and -not $t.Hidden) {
        $t.Hidden = @(foreach ($c in @($Grid.Columns | Select-Object -Skip 1)) {
            if ("$($c.Header)" -notin $t.Keep -and $c.Visibility -eq 'Visible') { $c.Visibility = 'Collapsed'; $c }
        })
    } elseif (-not $Open -and $t.Hidden) {
        foreach ($c in $t.Hidden) { $c.Visibility = 'Visible' }
        $t.Hidden = $null
        # A column given back that has nothing in it hides again.
        try { Update-EmptyColumns $Grid } catch { Write-ConsoleNote $_ }
    } else { return }
    try { Update-DataGridFit $Grid } catch { Write-ConsoleNote $_ }
}

function Show-RowDetails($Grid) {
    $t = $script:RowDetails[$Grid.Name]
    if (-not $t) { return }
    $panel = $t.Panel
    $row = $Grid.SelectedItem
    if (-not $row -or $row.GetType().Name -eq 'NamedObject' -or @($Grid.SelectedItems).Count -gt 1) {
        $panel.Visibility = 'Collapsed'; $panel.Child = $null
        Set-RowDetailsColumns $Grid $false
        return
    }
    $cols = @($Grid.Columns)
    $stack = New-Object Windows.Controls.StackPanel

    # Name (the first column), the close button and the actions.
    $head = New-Object Windows.Controls.StackPanel -Property @{ Margin = [Windows.Thickness]::new(18, 14, 14, 14) }
    $top = New-Object Windows.Controls.DockPanel
    $close = New-Object Windows.Controls.Button -Property @{ Content = [string][char]0xE711; FontFamily = 'Segoe MDL2 Assets'; FontSize = 10; MinWidth = 0; MinHeight = 0
        Padding = [Windows.Thickness]::new(7); Margin = [Windows.Thickness]::new(8, 0, 0, 0); BorderThickness = [Windows.Thickness]::new(0); Background = [Windows.Media.Brushes]::Transparent
        VerticalAlignment = 'Top'; ToolTip = 'Close the details' }
    [Windows.Controls.DockPanel]::SetDock($close, 'Right')
    $close.Tag = $Grid
    $close.Add_Click({ param($eventSource) $eventSource.Tag.UnselectAll() })
    [void]$top.Children.Add($close)
    $name = if ($t.Title) { "$(try { & $t.Title $row } catch { '' })" } else { '' }
    if (-not $name) { $name = if ($cols) { Get-RowDetailValue $row $cols[0] } else { "$row" } }
    [void]$top.Children.Add((New-DetailsText $name 'TextBrush' 16 'SemiBold'))
    [void]$head.Children.Add($top)
    $buttons = @(Get-RowMenuButtons $Grid $row)
    if ($buttons) {
        $wrap = New-Object Windows.Controls.WrapPanel -Property @{ Margin = [Windows.Thickness]::new(0, 12, 0, 0) }
        $i = 0
        foreach ($b in $buttons) {
            if ($i -ge $t.Buttons) { break }
            $btn = New-Object Windows.Controls.Button -Property @{ Content = $b.Text; MinWidth = 0; Padding = [Windows.Thickness]::new(10, 5, 10, 5); Margin = [Windows.Thickness]::new(0, 0, 8, 6) }
            if ($i -eq 0) { $btn.Style = $window.FindResource('Primary') }
            $btn.Tag = @{ Entry = $b.Tag; Grid = $Grid }
            $btn.Add_Click({ param($eventSource) $x = $eventSource.Tag; Invoke-Safely { & $x.Entry.Click $x.Entry.DataGrid $x.Entry.Data }; Invoke-Safely { Show-RowDetails $x.Grid } })
            [void]$wrap.Children.Add($btn)
            $i++
        }
        # Everything else in the right-click menu, under one small button (the same ... as the image cards), so the
        # actions stay on one line.
        if ($Grid.ContextMenu) {
            $more = New-Object Windows.Controls.Button -Property @{ Content = [string][char]0x22EF; FontSize = 16; MinWidth = 36; Padding = [Windows.Thickness]::new(8, 0, 8, 2)
                Margin = [Windows.Thickness]::new(0, 0, 8, 6); ToolTip = 'More actions' }
            [Windows.Automation.AutomationProperties]::SetName($more, 'More actions')
            $more.Tag = $Grid
            $more.Add_Click({
                param($eventSource)
                $m = $eventSource.Tag.ContextMenu
                $m.PlacementTarget = $eventSource; $m.Placement = 'Bottom'; $m.IsOpen = $true
            })
            [void]$wrap.Children.Add($more)
        }
        [void]$head.Children.Add($wrap)
    }
    [void]$stack.Children.Add($head)

    # Every other column, also the ones hidden in the grid, as label and value.
    $lines = New-Object Windows.Controls.Grid
    [void]$lines.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = [Windows.GridLength]::new(110) }))
    [void]$lines.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition))
    $n = 0
    foreach ($c in @($cols | Select-Object -Skip 1)) {
        if ("$($c.Header)" -in $t.Skip) { continue }
        $v = Get-RowDetailValue $row $c
        if (-not $v) { continue }
        [void]$lines.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto }))
        $l = New-DetailsText "$($c.Header)" 'MutedBrush'
        $l.Margin = [Windows.Thickness]::new(0, 0, 10, 6)
        $val = New-DetailsText $v
        $val.Margin = [Windows.Thickness]::new(0, 0, 0, 6)
        [Windows.Controls.Grid]::SetRow($l, $n); [Windows.Controls.Grid]::SetRow($val, $n); [Windows.Controls.Grid]::SetColumn($val, 1)
        [void]$lines.Children.Add($l); [void]$lines.Children.Add($val)
        $n++
    }
    if ($n) {
        $sec = New-DetailsSection 'Details'
        [void]$sec.Child.Children.Add($lines)
        [void]$stack.Children.Add($sec)
    }

    # The page's own sections (Images: its versions).
    if ($t.Extra) {
        foreach ($x in @(try { & $t.Extra $row } catch { Write-ConsoleNote $_ })) {
            if (-not $x -or -not $x.Lines) { continue }
            $sec = New-DetailsSection "$($x.Title)"
            foreach ($line in @($x.Lines)) {
                $tb = New-DetailsText "$line" 'BodyBrush'
                $tb.Margin = [Windows.Thickness]::new(0, 0, 0, 5)
                [void]$sec.Child.Children.Add($tb)
            }
            [void]$stack.Children.Add($sec)
        }
    }

    $scroll = New-Object Windows.Controls.ScrollViewer -Property @{ VerticalScrollBarVisibility = 'Auto'; HorizontalScrollBarVisibility = 'Disabled'; Content = $stack }
    $wasHidden = $panel.Visibility -ne 'Visible'
    $panel.Child = $scroll
    $panel.Visibility = 'Visible'
    # The panel slides in from the right when it opens; another row only fades its details in.
    try { if ($wasHidden) { Start-SlideIn $panel 24 0 } else { Start-SlideIn $scroll 0 0 0.12 } } catch { }
    Set-RowDetailsColumns $Grid $true
}

#endregion

# The lists with a details panel. Their right-click menus were made by their tabs, loaded before this file.
# Images show as cards with their own buttons (Tabs\Images.ps1), no details panel.
Add-RowDetails -DataGrid $ui.GridDrivers -Panel $ui.PnlDriverDetails -Keep 'Maker', 'Model', 'Status' -Title { param($r) "$($r.Maker) $($r.Model)".Trim() } -Skip 'Model'   # the title says the model
Add-RowDetails -DataGrid $ui.GridLibrary -Panel $ui.PnlLibraryDetails -Keep 'Kind', 'Status'
Add-RowDetails -DataGrid $ui.GridAnswers -Panel $ui.PnlAnswerDetails -Keep 'Image', 'Status' -Extra {
    param($row)
    if ($row.PSObject.Properties['Issues'] -and @($row.Issues).Count) { @{ Title = 'Problems'; Lines = @($row.Issues) } }
}
Add-RowDetails -DataGrid $ui.GridComputers -Panel $ui.PnlComputerDetails -Keep 'IP address', 'Last seen', 'Agent'

# Columns that only take room while every row leaves them empty: the driver Status (download progress, missing
# folder) and the Computers Reimage column.
$script:EmptyColumnRules['GridDrivers'] = @('Status')
$script:EmptyColumnRules['GridComputers'] = @('Reimage')
Update-EmptyColumns $ui.GridDrivers
Update-EmptyColumns $ui.GridComputers


#region Pages: the page that opens fades in and rises a few pixels

$ui.Tabs.Add_SelectionChanged({
    param($eventSource, $e)
    if ($e.OriginalSource -ne $ui.Tabs) { return }
    $page = $ui.Tabs.SelectedContent
    # Motion is a nicety: a failure never stops the page from opening.
    if ($page -is [Windows.UIElement]) { try { Start-SlideIn $page 0 4 0.10 } catch { } }
})

#endregion
