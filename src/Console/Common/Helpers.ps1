# Admin console, shared helpers (dot-sourced into ImagingConsole.ps1, so they share its scope):
# messages, folder picker, the guard every button runs through, list filters, and the refresh of every page.

function Show-RefreshProblem([string]$Text) {
    if ($script:selfTest) { Write-SelfTestLine "REFRESH: $Text" }
    $ui.TxtDashRefresh.Text = 'Refresh failed'
    $ui.TxtDashRefresh.ToolTip = $Text
}

function Show-Error([string]$Text) {
    if ($script:selfTest) { Write-SelfTestLine "ERROR: $Text"; return }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'OK', 'Error') | Out-Null
}

function Confirm-Action([string]$Text) {
    if ($script:selfTest) { Write-SelfTestLine "ASKED: $Text"; return $false }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'YesNo', 'Warning') -eq 'Yes'
}

function Select-Folder([string]$Description) {
    $dlg = [Windows.Forms.FolderBrowserDialog]::new()
    $dlg.Description = $Description
    if ($dlg.ShowDialog() -eq 'OK') { $dlg.SelectedPath }
}

function ConvertTo-Arg([string]$Value) {
    # Quotes a path for a command line; a trailing backslash (E:\) must be doubled or it escapes the quote.
    '"' + ($Value -replace '\\$', '\\') + '"'
}

function Invoke-Safely([scriptblock]$Action) {
    # Every button runs through here so one failure shows a message instead of closing the console.
    try { & $Action } catch { Show-Error $_.Exception.Message }
}

function Test-RootReady {
    if (Test-ContentRoot $script:root) { return $true }
    Show-Error 'Choose a content root first (Browse...).'
    $false
}



function Add-FilterBoxEscape {
    # Esc in a search box empties it (its TextChanged shows every row again) and keeps the focus there.
    param([Parameter(Mandatory)][Windows.Controls.TextBox]$Box)
    $Box.Add_PreviewKeyDown({
        param($eventSource, $e)
        if ($e.Key -eq 'Escape' -and $eventSource.Text) { $eventSource.Clear(); $e.Handled = $true }
    })
}

$script:filterTimers = @{}
function Request-ListFilter($Box, [int]$Count, [scriptblock]$Apply) {
    # Only large grids need to combine bursts of typing. Clear immediately,
    # including when a Dashboard action clears the box to reveal a PC.
    $timer = $script:filterTimers[$Box.Name]
    if ($timer) { $timer.Stop() }
    if ($Count -lt 100 -or -not $Box.Text.Trim()) { Invoke-Safely $Apply; return }
    if (-not $timer) {
        $timer = [Windows.Threading.DispatcherTimer]::new()
        $timer.Interval = [timespan]::FromMilliseconds(100)
        $timer.Add_Tick({
            param($clock, $eventArgs)
            $clock.Stop()
            Invoke-Safely $clock.Tag
        })
        $script:filterTimers[$Box.Name] = $timer
    }
    # The callback reads the latest rows and query after any intervening refresh.
    $timer.Tag = $Apply
    $timer.Start()
}

function Set-ListFilter {
    # Shows the rows of one grid that contain its filter box's text; the full list stays in the $script:rows* variable.
    param([Parameter(Mandatory)]$Grid, [Parameter(Mandatory)][AllowEmptyCollection()]$Rows, $Box)
    $text = if ($Box) { "$($Box.Text)" } else { '' }
    $source = Get-ListFilterSource -Rows $Rows -Text $text
    if (-not [object]::ReferenceEquals($Grid.ItemsSource, $source)) {
        # WPF clears the sort and header arrows when a refresh replaces ItemsSource.
        $sorts = @($Grid.Items.SortDescriptions)
        $Grid.ItemsSource = $source
        if ($sorts.Count -and $Grid.Items.CanSort) {
            $defer = $Grid.Items.DeferRefresh()
            try {
                $Grid.Items.SortDescriptions.Clear()
                foreach ($sort in $sorts) {
                    $Grid.Items.SortDescriptions.Add($sort)
                    foreach ($column in $Grid.Columns) {
                        if ((Get-ColumnValuePath $column) -eq $sort.PropertyName) { $column.SortDirection = $sort.Direction }
                    }
                }
            } finally { $defer.Dispose() }
        }
    }
    Update-EmptyColumns $Grid
}

# Columns that hide while no row has anything in them (an empty Status or Reimage column only
# took room). Grid name -> column headers; the columns hidden this way now, so only those come back.
$script:EmptyColumnRules = @{}
$script:EmptyHidden = @{}

function Get-ColumnValuePath($Column) {
    # The row property a grid column shows: its binding's path (template columns: their sort property).
    if ($Column -is [Windows.Controls.DataGridBoundColumn] -and $Column.Binding -and $Column.Binding.Path) { return "$($Column.Binding.Path.Path)" }
    "$($Column.SortMemberPath)"
}

function Update-EmptyColumns($Grid) {
    # Hides the grid's rule columns that are empty in every row, and shows them again once a row has a value.
    if (-not $Grid -or -not $script:EmptyColumnRules.ContainsKey("$($Grid.Name)")) { return }
    $heads = @($script:EmptyColumnRules[$Grid.Name])
    if (-not $script:EmptyHidden.ContainsKey($Grid.Name)) { $script:EmptyHidden[$Grid.Name] = New-Object Collections.ArrayList }
    $hidden = $script:EmptyHidden[$Grid.Name]
    $changed = $false
    foreach ($c in @($Grid.Columns | Where-Object { "$($_.Header)" -in $heads })) {
        $path = Get-ColumnValuePath $c
        $any = $false
        if ($path) {
            foreach ($row in $Grid.ItemsSource) {
                if ($row -and "$($row.$path)".Trim()) { $any = $true; break }
            }
        }
        if (-not $any -and "$($c.Visibility)" -eq 'Visible') { $c.Visibility = 'Collapsed'; [void]$hidden.Add($c); $changed = $true }
        elseif ($any -and $hidden.Contains($c)) { [void]$hidden.Remove($c); $c.Visibility = 'Visible'; $changed = $true }
    }
    if ($changed) { try { Update-DataGridFit $Grid } catch { Write-ConsoleNote $_ } }
}
function Get-ConfiguredShare {
    # The share in this content root's Deploy Settings, which a WinPE-only stick loads everything from, or ''.
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = Get-DeploySettings -ContentRoot $script:root
    "$($s.share.path)".Trim()
}

function Update-All {
    $ui.TxtRoot.Text = $script:root
    Reset-ConsoleInventory
    Update-Drivers; Update-Settings; Update-Computers; Update-Dashboard
    Update-Home
}
