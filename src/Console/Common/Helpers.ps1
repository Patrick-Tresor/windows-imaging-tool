# Admin console, shared helpers (dot-sourced into ImagingConsole.ps1, so they share its scope): the status line,
# messages, folder picker, the guard every button runs through, list filters, and the refresh of every page.

function Set-Status([string]$Text) { $ui.TxtStatus.Text = $Text }

function Show-Error([string]$Text) {
    Set-Status "Error: $Text"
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
        param($sender, $e)
        if ($e.Key -eq 'Escape' -and $sender.Text) { $sender.Clear(); $e.Handled = $true }
    })
}

function Set-ListFilter {
    # Shows the rows of one grid that contain its filter box's text; the full list stays in the $script:rows* variable.
    param([Parameter(Mandatory)]$Grid, [Parameter(Mandatory)][AllowEmptyCollection()]$Rows, $Box)
    $text = if ($Box) { "$($Box.Text)" } else { '' }
    $Grid.ItemsSource = Get-ListFilterSource -Rows $Rows -Text $text
    Update-EmptyColumns $Grid
}

# Columns that hide while no row has anything in them (2026-12-13 cleanup: an empty Status or Reimage column only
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
    $rows = @($Grid.ItemsSource | Where-Object { $_ })
    $changed = $false
    foreach ($c in @($Grid.Columns | Where-Object { "$($_.Header)" -in $heads })) {
        $path = Get-ColumnValuePath $c
        $any = [bool]$path -and @($rows | Where-Object { "$($_.$path)".Trim() } | Select-Object -First 1).Count -gt 0
        if (-not $any -and "$($c.Visibility)" -eq 'Visible') { $c.Visibility = 'Collapsed'; [void]$hidden.Add($c); $changed = $true }
        elseif ($any -and $hidden.Contains($c)) { [void]$hidden.Remove($c); $c.Visibility = 'Visible'; $changed = $true }
    }
    if ($changed) { try { Update-DataGridFit $Grid } catch { } }
}
function Get-ConfiguredShare {
    # The share in this content root's Deploy Settings, which a WinPE-only stick loads everything from, or ''.
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = Get-DeploySettings -ContentRoot $script:root
    "$($s.share.path)".Trim()
}

function Update-All {
    $ui.TxtRoot.Text = $script:root
    Update-Answers; Update-Images; Update-Library; Update-Drivers; Update-Settings; Update-Computers; Update-Dashboard
    Update-Home
    Set-Status $(if (Test-ContentRoot $script:root) { "Loaded $($script:root)" } else { 'Choose a content root to start' })
}
