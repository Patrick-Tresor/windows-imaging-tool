# Applications and tasks tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Library {
    # Applications and tasks in one list (Apps and Tasks tab); the selection stays when the row is still there.
    $keep = $ui.GridLibrary.SelectedItem
    $rows = @(if (Test-ContentRoot $script:root) { Get-LibraryRows -ContentRoot $script:root })
    $script:rowsLibrary = $rows
    Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary
    $shown = @($ui.GridLibrary.ItemsSource | Where-Object { $_ })
    if ($keep) { $ui.GridLibrary.SelectedItem = @($shown | Where-Object { $_.Kind -eq $keep.Kind -and $_.Name -eq $keep.Name })[0] }
    if (-not $ui.GridLibrary.SelectedItem) { $ui.TxtLibIssues.Text = ''; $ui.TxtLibIssues.Visibility = 'Collapsed' }
}

# Delete an application or a task the same way.
$script:libraryKinds = @{
    Application = @{ Folder = 'Applications'; Files = 'its installer files' }
    Task        = @{ Folder = 'Tasks'; Files = 'its script files' }
}

function Remove-LibraryRow($Row) {
    if (-not $Row) { return }
    $t = $script:libraryKinds[$Row.Kind]
    if (-not (Confirm-Action "Delete $($t.Folder)\$($Row.Name) and $($t.Files)?")) { return }
    Remove-LibraryItem -Kind $Row.Kind -ContentRoot $script:root -Name $Row.Name
    Update-Library
    Set-Status "Deleted $($Row.Name)"
}

function Edit-LibraryItem([string]$Kind, [string]$Name) {
    $argsForEditor = @{ Owner = $window; ContentRoot = $script:root }
    if ($Name) { $argsForEditor.Name = $Name }
    $saved = if ($Kind -eq 'Task') { Show-TaskEditor @argsForEditor } else { Show-AppPackEditor @argsForEditor }
    if ($saved) { Update-Library; Update-Answers; Set-Status "$Kind $saved saved" }
}

function Edit-LibraryRow($Row) {
    if (-not $Row) { return }
    Edit-LibraryItem -Kind $Row.Kind -Name $Row.Name
}

function New-LibraryItem {
    # New...: an application found online (winget's catalog gives the publisher's download address and the file's
    # SHA256) or from installer files you have (the application builder), or a task (the task editor).
    if (-not (Test-RootReady)) { return }
    $pick = Show-NewLibraryItemDialog -Owner $window
    if (-not $pick) { return }
    if ($pick.From -eq 'files') { Edit-LibraryItem -Kind Application; return }
    if ($pick.From -eq 'task') { Edit-LibraryItem -Kind Task; return }
    $p = $pick.Package
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $d = New-AppFromWinget -AppRoot (Join-Path $script:root 'Applications') -Id $p.Id -Version $p.Version -DisplayName $p.Name }
    finally { $window.Cursor = $null }
    Update-Library; Update-Answers
    $ui.GridLibrary.SelectedItem = @($ui.GridLibrary.ItemsSource | Where-Object { $_.Kind -eq 'Application' -and $_.Name -eq $d.name })[0]
    Set-Status "Added $($d.name) $($p.Version): the PC downloads it from the publisher when it installs it"
}
$ui.BtnAppNew.Add_Click({ Invoke-Safely { New-LibraryItem } })
$ui.GridLibrary.Add_MouseDoubleClick({ Invoke-Safely { Edit-LibraryRow $ui.GridLibrary.SelectedItem } })
# Right-click an application or a task: Edit, Delete (also the Delete key).
[void](Add-RowMenu -DataGrid $ui.GridLibrary -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-LibraryRow $g.SelectedItem } }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { param($g) Remove-LibraryRow $g.SelectedItem } }
))
Add-RowDeleteKey -DataGrid $ui.GridLibrary -Action { param($g) Remove-LibraryRow $g.SelectedItem }

$ui.GridLibrary.Add_SelectionChanged({
    $row = $ui.GridLibrary.SelectedItem
    $ui.TxtLibIssues.Text = if (-not $row) { '' } elseif ($row.Kind -eq 'Application') {
        $lines = @("Install: $($row.Command)")
        if ($row.Download) { $lines += "Downloaded at install from: $($row.Download)" }
        if ($row.Detection) { $lines += "Detection: $($row.Detection)" }
        if ($row.Definition -and $row.Definition.notes) { $lines += "Notes: $($row.Definition.notes)" }
        $lines += @($row.Issues | ForEach-Object { "- $_" })
        $lines -join "`r`n"
    } else {
        $lines = @()
        if ($row.CommandLine) { $lines += "Runs: $($row.CommandLine)" }
        if ($row.Definition) { $lines += "Timeout $($row.Definition.timeoutMinutes) min, success codes $($row.Definition.successCodes -join ', ')$(if ($row.Definition.stopOnFailure) { ', stops the deployment when it fails' })" }
        $lines += @($row.Issues | ForEach-Object { "- $_" })
        $lines -join "`r`n"
    }
    # The details box only shows while a row is selected; a problem shows in red.
    $ui.TxtLibIssues.Visibility = if ($ui.TxtLibIssues.Text) { 'Visible' } else { 'Collapsed' }
    if ($row -and $row.Issues) { $ui.TxtLibIssues.SetResourceReference([Windows.Controls.Control]::ForegroundProperty, 'ErrorBrush') }
    else { $ui.TxtLibIssues.ClearValue([Windows.Controls.Control]::ForegroundProperty) }
})

# The search box: narrows the grid as you type (the full list stays in $script:rowsLibrary); Esc clears it, as on every tab.
$ui.TxtFilterLibrary.Add_TextChanged({ Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary })
Add-FilterBoxEscape $ui.TxtFilterLibrary
