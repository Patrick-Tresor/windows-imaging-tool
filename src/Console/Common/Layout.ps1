# Admin console, the 2026-12-12 layout (dot-sourced into ImagingConsole.ps1 after the tabs, so it shares their scope):
# the side bar's Collapse button, and the details panel right of a list that shows the selected row.

#region Motion: a page, a details panel or the side bar glides into place (2026-12-12, Patrick "more interactive")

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

function Start-WidthGlide($Element, [double]$From, [double]$To, [double]$Seconds = 0.18) {
    # Sets Width to its new value and glides there from the old one.
    $Element.Width = $To
    if (-not [Windows.SystemParameters]::ClientAreaAnimation -or [double]::IsNaN($From) -or $From -eq $To) { return }
    $ease = New-Object Windows.Media.Animation.QuadraticEase -Property @{ EasingMode = 'EaseOut' }
    $a = New-Object Windows.Media.Animation.DoubleAnimation -Property @{ From = $From; To = $To; Duration = [Windows.Duration]::new([TimeSpan]::FromSeconds($Seconds)); EasingFunction = $ease; FillBehavior = 'Stop' }
    $Element.BeginAnimation([Windows.FrameworkElement]::WidthProperty, $a)
}

#endregion

#region Side bar: Collapse leaves the page icons only (remembered in console.json as sideNarrow)

function Set-SideBarNarrow([bool]$Narrow) {
    Start-WidthGlide $ui.BrdSidebar $ui.BrdSidebar.Width $(if ($Narrow) { 64 } else { 206 })
    $ui.LstNav.Tag = if ($Narrow) { 'Narrow' } else { $null }
    $ui.LstNav.Padding = if ($Narrow) { [Windows.Thickness]::new(6, 0, 6, 0) } else { [Windows.Thickness]::new(10, 0, 10, 0) }
    $ui.PnlBrandText.Visibility = if ($Narrow) { 'Collapsed' } else { 'Visible' }
    $ui.PnlBrand.Margin = if ($Narrow) { [Windows.Thickness]::new(15, 18, 0, 8) } else { [Windows.Thickness]::new(16, 18, 12, 8) }
    $ui.TxtSideCollapse.Visibility = if ($Narrow) { 'Collapsed' } else { 'Visible' }
    $ui.TxtSideCollapseIcon.Text = if ($Narrow) { [string][char]0xE76C } else { [string][char]0xE76B }
    $ui.BtnSideCollapse.ToolTip = if ($Narrow) { 'Show the names of the pages' } else { 'Show only the icons of the pages, for more room' }
    $script:sideNarrow = $Narrow
}

$script:sideNarrow = [bool]($config.PSObject.Properties['sideNarrow'] -and $config.sideNarrow)
Set-SideBarNarrow $script:sideNarrow
$ui.BtnSideCollapse.Add_Click({ Invoke-Safely {
    Set-SideBarNarrow (-not $script:sideNarrow)
    $c = Get-ConsoleConfig
    $c | Add-Member -NotePropertyName sideNarrow -NotePropertyValue $script:sideNarrow -Force
    Save-ConsoleConfig $c
} })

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
        shows the others), so its rows stay on one line. The panel hides while no row is selected; its close
        button clears the selection.
    #>
    param([Parameter(Mandatory)]$DataGrid, [Parameter(Mandatory)]$Panel, [scriptblock]$Extra, [int]$Buttons = 2, [string[]]$Keep = @())
    $script:RowDetails[$DataGrid.Name] = @{ Panel = $Panel; Extra = $Extra; Buttons = $Buttons; Keep = $Keep; Hidden = $null }
    $DataGrid.Add_SelectionChanged({
        param($sender, $e)
        if ($e.OriginalSource -ne $sender) { return }   # a combo box in a cell
        Invoke-Safely { Show-RowDetails $sender }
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
    } else { return }
    try { Update-DataGridFit $Grid } catch { }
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
    $close.Add_Click({ param($sender) $sender.Tag.UnselectAll() })
    [void]$top.Children.Add($close)
    $name = if ($cols) { Get-RowDetailValue $row $cols[0] } else { "$row" }
    [void]$top.Children.Add((New-DetailsText $name 'TextBrush' 16 'SemiBold'))
    [void]$head.Children.Add($top)
    $buttons = @(Get-RowMenuButtons $Grid $row)
    if ($buttons) {
        $wrap = New-Object Windows.Controls.WrapPanel -Property @{ Margin = [Windows.Thickness]::new(0, 12, 0, 0) }
        $i = 0
        foreach ($b in $buttons) {
            if ($i -ge $t.Buttons) { break }
            $btn = New-Object Windows.Controls.Button -Property @{ Content = $b.Text; MinWidth = 0; Padding = [Windows.Thickness]::new(12, 5, 12, 5); Margin = [Windows.Thickness]::new(0, 0, 8, 6) }
            if ($i -eq 0) { $btn.Style = $window.FindResource('Primary') }
            $btn.Tag = @{ Entry = $b.Tag; Grid = $Grid }
            $btn.Add_Click({ param($sender) $x = $sender.Tag; Invoke-Safely { & $x.Entry.Click $x.Entry.DataGrid $x.Entry.Data }; Invoke-Safely { Show-RowDetails $x.Grid } })
            [void]$wrap.Children.Add($btn)
            $i++
        }
        # Everything else in the right-click menu, under one button.
        if ($Grid.ContextMenu) {
            $more = New-Object Windows.Controls.Button -Property @{ Content = 'More...'; MinWidth = 0; Padding = [Windows.Thickness]::new(12, 5, 12, 5); Margin = [Windows.Thickness]::new(0, 0, 8, 6) }
            $more.Tag = $Grid
            $more.Add_Click({
                param($sender)
                $m = $sender.Tag.ContextMenu
                $m.PlacementTarget = $sender; $m.Placement = 'Bottom'; $m.IsOpen = $true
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
        foreach ($x in @(try { & $t.Extra $row } catch { })) {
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
Add-RowDetails -DataGrid $ui.GridImages -Panel $ui.PnlImageDetails -Keep 'Size (GB)', 'Last updated', 'Status' -Extra {
    param($row)
    if (-not $row.PSObject.Properties['FullName'] -or -not $row.FullName) { return }
    $v = @(try { Get-ImageVersions -ImagePath $row.FullName } catch { })
    @{ Title = 'Updates'; Lines = @("$($row.UpdatedDetail)".Trim()) }
    @{ Title = "Earlier versions ($($v.Count))"; Lines = @(if ($v) { $v | Select-Object -First 5 | ForEach-Object { "$($_.Archived.ToString('yyyy-MM-dd')): $($_.Reason)$(if ($_.Note) { " - $($_.Note)" })" } } else { 'None kept yet. A capture or update keeps the image it replaces here.' }) }
}
Add-RowDetails -DataGrid $ui.GridDrivers -Panel $ui.PnlDriverDetails -Keep 'Maker', 'Status'
Add-RowDetails -DataGrid $ui.GridLibrary -Panel $ui.PnlLibraryDetails -Keep 'Kind', 'Status'
Add-RowDetails -DataGrid $ui.GridAnswers -Panel $ui.PnlAnswerDetails -Keep 'Image', 'Status' -Extra {
    param($row)
    if ($row.PSObject.Properties['Issues'] -and @($row.Issues).Count) { @{ Title = 'Problems'; Lines = @($row.Issues) } }
}
Add-RowDetails -DataGrid $ui.GridComputers -Panel $ui.PnlComputerDetails -Keep 'IP address', 'Last seen', 'Agent'

# Deploy Settings: the section list on the left scrolls the page to a section, unfolding More settings when needed.
$ui.LstSettingsNav.Add_SelectionChanged({ Invoke-Safely {
    $item = $ui.LstSettingsNav.SelectedItem
    if (-not $item) { return }
    $target = $window.FindName("$($item.Tag)")
    if (-not $target) { return }
    if ($target -is [Windows.Controls.Expander]) { $target.IsExpanded = $true } else { $ui.ExpSettingsMore.IsExpanded = $true }
    $window.UpdateLayout()
    $target.BringIntoView([Windows.Rect]::new(0, 0, 1, 400))
} })

#region Pages: the page that opens fades in and rises a few pixels

$ui.Tabs.Add_SelectionChanged({
    param($sender, $e)
    if ($e.OriginalSource -ne $ui.Tabs) { return }
    $page = $ui.Tabs.SelectedContent
    # Motion is a nicety: a failure never stops the page from opening.
    if ($page -is [Windows.UIElement]) { try { Start-SlideIn $page 0 10 0.22 } catch { } }
})

#endregion
