# Console pages fit their window: in a restored (not maximized) window every grid column stays on screen, at least as
# wide as its header, and every row stays on one line (long text ends with "..." and shows on hover); in a maximized window the
# columns keep the widths the XAML gives them. GridFit.psm1 does it for every window New-ConsoleWindow loads.
# Run: powershell -File tests/ConsoleFit.Tests.ps1 (the WPF part needs Windows).

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$console = Join-Path $repo 'src/Console'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$loader = Get-Content -Raw -LiteralPath (Join-Path $console 'XamlWindow.psm1')
Assert-Equal ($loader -match 'Enable-GridFit \$window') $true 'New-ConsoleWindow fits the grids of every window'
$fitCode = Get-Content -Raw -LiteralPath (Join-Path $console 'GridFit.psm1')
Assert-Equal ($fitCode -match 'GetNewClosure') $false 'GridFit handlers are module script blocks, not closures (a nested closure lost its variables)'
Assert-Equal ($fitCode -match '\.AddOrUpdate\(') $false 'GridFit runs on Windows PowerShell 5.1 (no ConditionalWeakTable.AddOrUpdate there)'
$styles = Get-Content -Raw -LiteralPath (Join-Path $console 'Styles.xaml')
Assert-Equal ($styles -match 'Property="RowHeight"') $false 'grid rows have no fixed height'
Assert-Equal ($styles -match 'Property="MinRowHeight" Value="32"') $true 'one-line rows stay 32 px'
[xml]$main = Get-Content -Raw -LiteralPath (Join-Path $console 'MainWindow.xaml')
foreach ($node in $main.SelectNodes('//*[local-name()="TabItem"]/*[local-name()="ScrollViewer"]/*[local-name()="DockPanel"]')) {
    $min = [int]$node.GetAttribute('MinHeight')
    Assert-Equal ($min -le 480) $true "a filling page asks for no more height than a restored window has ($min <= 480)"
}

# The width sharing itself.
Import-Module (Join-Path $console 'GridFit.psm1') -Force
$inf = [double]::PositiveInfinity
$w = Get-FitColumnWidths -Base 120, 100, 100 -Min 60, 50, 50 -Max 120, $inf, $inf -Available 1000
Assert-Equal $w[0] 120 'wide: a pixel column stays at its XAML width'
Assert-Equal (($w | Measure-Object -Sum).Sum) 1000 "wide: the * columns share the rest to the pixel ($($w -join ','))"
Assert-Equal ([Math]::Abs($w[1] - $w[2]) -le 2) $true 'wide: two * columns get the same share'
$w = Get-FitColumnWidths -Base 120, 100, 100 -Min 60, 50, 50 -Max 120, $inf, $inf -Available 256
Assert-Equal (($w | Measure-Object -Sum).Sum) 256 "narrow: the columns fill the room exactly ($($w -join ','))"
Assert-Equal ($w[0] -gt $w[1]) $true 'narrow: the 120 px column shrinks in proportion with the * columns'
$w = Get-FitColumnWidths -Base 120, 100, 100 -Min 60, 50, 50 -Max 120, $inf, $inf -Available 100
Assert-Equal ($w -join ',') '60,50,50' 'too narrow: every column at its minimum'
$w = Get-FitColumnWidths -Base 90, 60 -Min 50, 50 -Max 90, 60 -Available 1000
Assert-Equal ($w -join ',') '90,60' 'only pixel columns: none grows past its XAML width'

# Sized to their text (2026-12-14): a column gets what its longest text needs, even past its XAML width, when all fit.
$w = Get-FitColumnWidths -Base 200, 120 -Min 60, 50 -Max $inf, 120 -Available 1000 -Need 80, 200
Assert-Equal ($w -join ',') '800,200' 'text fits: the 120 px Status column gets the 200 its text needs, the * column the rest'
$w = Get-FitColumnWidths -Base 100, 100, 100 -Min 50, 50, 50 -Max $inf, $inf, $inf -Available 600 -Need 300, 60, 500
Assert-Equal ($w -join ',') '270,60,270' 'text does not fit: the short column keeps its 60, the long ones share the rest evenly'
$w = Get-FitColumnWidths -Base 100, 100 -Min 80, 80 -Max $inf, $inf -Available 120 -Need 300, 300
Assert-Equal ($w -join ',') '80,80' 'not even the minimums fit: every column at its minimum'
$w = Get-FitColumnWidths -Base 120, 100 -Min 60, 50 -Max 120, $inf -Available 1000 -Need 0, 0
Assert-Equal ($w[0]) 120 'no text measured yet: sized as before'

$sta = [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'
if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
    Write-Host 'SKIP layout checks: WPF needs Windows' -ForegroundColor Yellow
} elseif (-not $sta) {
    Write-Host 'SKIP layout checks: WPF needs an STA thread' -ForegroundColor Yellow
} else {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Import-Module (Join-Path $console 'XamlWindow.psm1') -Force

    function Find-Visual($Root, [type]$Type) {
        for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Root); $i++) {
            $child = [Windows.Media.VisualTreeHelper]::GetChild($Root, $i)
            if ($child -is $Type) { return $child }
            $found = Find-Visual $child $Type
            if ($found) { return $found }
        }
    }

    $ui = New-ConsoleWindow 'MainWindow.xaml'
    $win = $ui.Window
    $win.WindowStartupLocation = 'Manual'
    $win.Left = -4000; $win.Top = -4000; $win.ShowInTaskbar = $false; $win.ShowActivated = $false
    $win.Width = 1100; $win.Height = 720
    $ui.Controls['GridComputers'].ItemsSource = @([pscustomobject]@{
        Name = 'GWHZLG3'; IpAddress = '10.10.64.51'; OUPath = 'corp.local/Workstations/Montreal/Finance'
        OperatingSystem = 'Windows 11 Enterprise'; LastSeenText = '4 min ago'
        Agent = 'v1.35 updating'; AgentDetail = ''; Reimage = 'Waiting for the PC to restart into WinPE'; Model = 'Dell Latitude 5521'
    })
    $ui.Controls['GridDash'].ItemsSource = @([pscustomobject]@{
        ComputerLabel = 'GWHZLG3'; Tone = 'Accent'; Model = 'Latitude 5521'; Serial = 'GWHZLG3'; IpAddress = '10.10.64.51'; LastSeenText = '1 min ago'
        AnswerFile = 'Windows 11 Finance'; State = 'Running'; ShowProgress = $true; Percent = 40; ProgressValue = [double]40; Step = 'Applying the image'; StatusText = 'Applying the image'; StatusTip = 'Running: Applying the image (40 %)'; Result = ''; ResultText = ''
        ResultState = ''; Started = [datetime]'2026-11-25 10:00'; Duration = '12 min'
    })
    $win.Show()
    try {
        $navigation = Find-Visual $win ([Windows.Controls.ListBox])
        $settings = $ui.Controls.Tabs.Items | Where-Object Header -eq 'Deploy Settings'
        $navigation.SelectedItem = $settings
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        Assert-Equal $ui.Controls.Tabs.SelectedItem $settings 'top menu selection opens the corresponding page'
        $ui.Controls.Tabs.SelectedItem = $ui.Controls.TabImages
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        Assert-Equal $navigation.SelectedItem $ui.Controls.TabImages 'page selection updates the top menu'
        # Change the menu orientation without swapping controls or losing the current page.
        foreach ($shape in @(@(1240,760,'Left'), @(1240,580,'Top'), @(1240,760,'Left'), @(1100,720,'Top'))) {
            # The runner can cap native windows at its screen width. Size the WPF surface directly.
            $win.Content.Width = $shape[0]; $win.Content.Height = $shape[1]
            $win.UpdateLayout()
            $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
            Assert-Equal ([Windows.Controls.DockPanel]::GetDock($ui.Controls.MenuHost).ToString()) $shape[2] 'menu adapts to width and height'
            Assert-Equal $navigation.SelectedItem $ui.Controls.TabImages 'resizing keeps the selected page'
            Assert-Equal $navigation.Items.Count 9 'all console pages stay available'
        }
        $win.Content.Width = [double]::NaN; $win.Content.Height = [double]::NaN
        # The compact list and cards show the same selected image.
        $ui.Controls.GridImages.ItemsSource = @([pscustomobject]@{ Name = 'Staff.wim' })
        $ui.Controls.GridImages.SelectedIndex = 0
        $ui.Controls.ChkCompactImages.IsChecked = $true
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        Assert-Equal "$($ui.Controls.GridImages.IsVisible)|$($ui.Controls.LstImageCards.IsVisible)" 'True|False' 'compact list replaces cards'
        $ui.Controls.ChkCompactImages.IsChecked = $false
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        Assert-Equal "$($ui.Controls.GridImages.IsVisible)|$($ui.Controls.LstImageCards.IsVisible)|$($ui.Controls.LstImageCards.SelectedItem.Name)" 'False|True|Staff.wim' 'cards retain the selected image'
        $ui.Controls.ChkCompactImages.IsChecked = $true
        foreach ($size in @(@{ W = 1100; H = 720; Name = 'restored' }, @{ W = 1920; H = 1040; Name = 'maximized' })) {
            $win.Width = $size.W; $win.Height = $size.H
            foreach ($tab in 'Computers', 'Dashboard', 'Images', 'Driver Library', 'Templates', 'Apps and Tasks') {
                $item = @($ui.Controls['Tabs'].Items | Where-Object { $_.Header -eq $tab })[0]
                $ui.Controls['Tabs'].SelectedItem = $item
                $win.UpdateLayout()
                # Let Loaded and the other queued layout events run, as they do in the console between clicks.
                $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
                $win.UpdateLayout()
                $grids = New-Object Collections.ArrayList
                $stack = New-Object Collections.Stack; $stack.Push($item.Content)
                while ($stack.Count) {
                    $v = $stack.Pop()
                    if ($v -is [Windows.Controls.DataGrid]) { [void]$grids.Add($v); continue }
                    if ($v -is [Windows.Media.Visual]) {
                        for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($v); $i++) { $stack.Push([Windows.Media.VisualTreeHelper]::GetChild($v, $i)) }
                    }
                }
                foreach ($grid in $grids) {
                    if (-not $grid.IsVisible) { continue }
                    $scroll = Find-Visual $grid ([Windows.Controls.ScrollViewer])
                    $used = 0.0; foreach ($col in $grid.Columns) { $used += $col.ActualWidth }
                    $mins = 0.0; foreach ($col in $grid.Columns) { $mins += $col.MinWidth }
                    $info = "window $([int]$win.ActualWidth), room $([int]$scroll.ViewportWidth), columns $([int]$used), minimums $([int]$mins)"
                    if ($mins -le $scroll.ViewportWidth) {
                        Assert-Equal ([int]$scroll.ScrollableWidth) 0 "$($size.Name) ${tab}: $($grid.Name) columns fit without scrolling sideways ($info)"
                        Assert-Equal ($used -ge $scroll.ViewportWidth - 3) $true "$($size.Name) ${tab}: $($grid.Name) columns fill the grid ($info)"
                    } else {
                        Write-Host "SKIP $($size.Name) ${tab}: $($grid.Name) is narrower than its header words on this screen ($info)" -ForegroundColor Yellow
                    }
                    foreach ($col in $grid.Columns) {
                        Assert-Equal ($col.ActualWidth -ge $col.MinWidth - 0.5) $true "$($size.Name) ${tab}: $($grid.Name) '$($col.Header)' at least its header's width ($([int]$col.ActualWidth) >= $([int]$col.MinWidth))"
                    }
                }
                if ($tab -eq 'Computers' -and $size.Name -eq 'restored') {
                    $page = $item.Content
                    Assert-Equal ([int]$page.ScrollableHeight) 0 "restored Computers page needs no scrolling ($([int]$page.ScrollableHeight) px over)"
                    $cell = Find-Visual $ui.Controls['GridComputers'] ([Windows.Controls.DataGridRow])
                    Assert-Equal ($cell.ActualHeight -lt 44) $true "restored: a long cell stays on one line ($([int]$cell.ActualHeight) px row)"
                    $ou = @($ui.Controls['GridComputers'].Columns | Where-Object Header -eq 'OU')[0]
                    $text = $ou.GetCellContent($cell)
                    Assert-Equal "$($text.TextTrimming)|$($text.ToolTip)" 'CharacterEllipsis|corp.local/Workstations/Montreal/Finance' 'restored: a cut cell shows its whole text on hover'
                }
            }
        }

        $win.Width = 960; $win.Height = 560
        $ui.Controls.Tabs.SelectedItem = $ui.Controls.TabDashboard
        $win.UpdateLayout()
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        $win.UpdateLayout()
        $tiles = $ui.Controls.LstDashStatus
        $last = $tiles.Items[$tiles.Items.Count - 1]
        $right = $last.TranslatePoint([Windows.Point]::new($last.ActualWidth,0), $tiles).X
        Assert-Equal ($last.IsVisible -and $right -le $tiles.ActualWidth + 1) $true 'the History tile fits at the minimum window width'
        $bar = Find-Visual $ui.Controls.GridDash ([Windows.Controls.ProgressBar])
        Assert-Equal $bar.Value 40 'the active deployment progress bar binds to its numeric value'

        $controls = $ui.Controls
        $controls.DashListRow.Height = [Windows.GridLength]::Auto
        $controls.DashDetailsRow.Height = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        $controls.PnlDashDetails.Visibility = 'Visible'
        $controls.TxtDashVerdict.Text = 'GWHZLG3'
        $controls.TxtDashInfo.Text = 'Agent job with a long diagnostic. ' * 90
        $controls.LstDashChecks.ItemsSource = @([pscustomobject]@{ Item='Drivers'; Detail='Loaded'; Result='OK' })
        $win.UpdateLayout()
        $details = $controls.DashDetailsScroll
        Assert-Equal ($details.ScrollableHeight -gt 0) $true 'long metadata scrolls with the checklist at minimum size'
        $details.ScrollToEnd()
        $win.UpdateLayout()
        $bottom = $controls.LstDashChecks.TranslatePoint([Windows.Point]::new(0,$controls.LstDashChecks.ActualHeight), $details).Y
        Assert-Equal ($bottom -gt 0 -and $bottom -le $details.ActualHeight + 1) $true 'the last check is reachable below a long diagnostic'
        $controls.PnlDashDetails.Visibility = 'Collapsed'
        $controls.DashListRow.Height = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        $controls.DashDetailsRow.Height = [Windows.GridLength]::new(0)

        # Scale the content in WPF on the Windows runner to exercise the dashboard at
        # high display scaling without changing the desktop's DPI.
        foreach ($scale in 1.25,1.5) {
            $win.Width = 1600; $win.Height = 960
            $win.Content.LayoutTransform = [Windows.Media.ScaleTransform]::new($scale,$scale)
            $win.UpdateLayout()
            $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
            $win.UpdateLayout()
            $right = $last.TranslatePoint([Windows.Point]::new($last.ActualWidth,0), $tiles).X
            Assert-Equal ($last.IsVisible -and $right -le $tiles.ActualWidth + 1) $true "scale $scale - History fits"
        }
        $win.Content.LayoutTransform = [Windows.Media.Transform]::Identity
        $win.Width = 960; $win.Height = 560
        $ui.Controls.Tabs.SelectedItem = $ui.Controls.TabMedia
        $win.UpdateLayout()
        $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $console 'Tabs/Media.ps1'), [ref]$null, [ref]$null)
        $usbMode = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Update-UsbMode' }, $true)
        . ([scriptblock]::Create($usbMode.Extent.Text))
        $preview = $ui
        try {
            $ui = $preview.Controls
            Update-UsbMode
            Assert-Equal $ui.BtnBuild.IsEnabled $false 'the USB action requires a selected disk'
            $ui.CmbUsb.ItemsSource = @([pscustomobject]@{ Label = 'USB fixture'; Number = 2; Ours = $false }, [pscustomobject]@{ Label = 'Existing fixture'; Number = 3; Ours = $true })
            $ui.CmbUsb.SelectedIndex = 0
            Update-UsbMode
            Assert-Equal "$($ui.BtnBuild.Content)|$($ui.TxtUsbMode.Text)" 'Erase and build...|Disk 2 will be erased' 'the title band names an erased USB before the operator acts'
            Assert-Equal ("$($ui.TxtUsbMode.ToolTip)" -like 'USB fixture: everything on it is erased*') $true 'and the tooltip names the stick'
            $ui.CmbUsb.SelectedIndex = 1
            Update-UsbMode
            Assert-Equal "$($ui.BtnBuild.Content)|$($ui.TxtUsbMode.Text)" 'Update USB|Disk 3 will be updated' 'the title band identifies updates in place'
        } finally { $ui = $preview }

        # Rows arriving after the grid is on screen bring its vertical scroll bar, which narrows the room and runs
        # the ScrollChanged handler. That handler once lost its variables and showed an error box in the console.
        $item = @($ui.Controls['Tabs'].Items | Where-Object { $_.Header -eq 'Computers' })[0]
        $ui.Controls['Tabs'].SelectedItem = $item
        $win.Width = 1100; $win.Height = 720
        $win.UpdateLayout(); $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        $grid = $ui.Controls['GridComputers']
        $sv = Find-Visual $grid ([Windows.Controls.ScrollViewer])
        $before = $sv.ViewportWidth
        $handlerError = $null
        $Error.Clear()
        try {
            $grid.ItemsSource = @(1..80 | ForEach-Object { [pscustomobject]@{ Name = "PC$_"; IpAddress = "10.0.0.$_"; OUPath = 'Computers'; OperatingSystem = 'Windows 11 Pro' } })
            $win.UpdateLayout(); $win.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle); $win.UpdateLayout()
        } catch { $handlerError = $_.Exception.Message }
        Assert-Equal ($sv.ViewportWidth -lt $before) $true "many rows: the grid's scroll bar narrows the room ($([int]$before) -> $([int]$sv.ViewportWidth))"
        Assert-Equal "$handlerError" '' 'many rows: the resize handlers run without an error'
        Assert-Equal (@($Error | Where-Object { "$_" -match 'GridFit|pipeline element|apply' }).Count) 0 "many rows: no GridFit error recorded ($(@($Error)[0]))"
        Assert-Equal ([int]$sv.ScrollableWidth) 0 'many rows: the columns shrink to the narrower room, no sideways scrolling'

        Import-Module (Join-Path $console 'ConsoleData.psm1') -DisableNameChecking
        . (Join-Path $console 'Common/Helpers.ps1')
        $grid = $ui.Controls.GridComputers
        $grid.Items.SortDescriptions.Add([ComponentModel.SortDescription]::new('Name', 'Descending'))
        $pcs = @([pscustomobject]@{Name = 'PC1'}, [pscustomobject]@{Name = 'PC2'})
        Set-ListFilter -Grid $grid -Rows $pcs -Box @{ Text = 'no matches' }
        Set-ListFilter -Grid $grid -Rows $pcs -Box @{ Text = '' }
        Assert-Equal $grid.Items[0].Name 'PC2' 'clearing an empty search preserves the chosen order'
        $nameColumn = $grid.Columns | Where-Object { (Get-ColumnValuePath $_) -eq 'Name' } | Select-Object -First 1
        Assert-Equal "$($nameColumn.SortDirection)" 'Descending' 'the header still shows the sort direction'
    } finally {
        $win.Close()
    }

    foreach ($editor in @(
        @{ File = 'AnswerEditor.xaml'; First = 'TxtName'; Second = 'TxtDomain'; Section = 'NavDomain' }
        @{ File = 'AppPackEditor.xaml'; First = 'CmbInstaller'; Second = 'TxtCommand'; Section = 'NavInstallCommand' }
    )) {
        $form = New-ConsoleWindow $editor.File
        $form.Window.WindowStartupLocation = 'Manual'
        $form.Window.Left = -4000; $form.Window.Top = -4000; $form.Window.ShowInTaskbar = $false; $form.Window.ShowActivated = $false
        $form.Window.Show()
        try {
            $form.Window.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
            Assert-Equal $form.Controls[$editor.First].IsVisible $true "$($editor.File) opens its first section"
            $form.Controls[$editor.Section].IsSelected = $true
            $form.Window.Dispatcher.Invoke([Action]{ }, [Windows.Threading.DispatcherPriority]::ContextIdle)
            Assert-Equal $form.Controls[$editor.First].IsVisible $false "$($editor.File) hides the previous section"
            Assert-Equal $form.Controls[$editor.Second].IsVisible $true "$($editor.File) displays the selected section"
        } finally { $form.Window.Close() }
    }
}

Complete-Tests 'All window fit tests passed.'
