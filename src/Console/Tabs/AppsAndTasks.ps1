# Applications and tasks tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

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

function Edit-App([string]$Name) {
    $saved = if ($Name) { Show-AppPackEditor -Owner $window -ContentRoot $script:root -Name $Name }
             else { Show-AppPackEditor -Owner $window -ContentRoot $script:root }
    if ($saved) { Update-Library; Update-Answers; Set-Status "Application $saved saved" }
}

function Edit-Task([string]$Name) {
    $saved = if ($Name) { Show-TaskEditor -Owner $window -ContentRoot $script:root -Name $Name }
             else { Show-TaskEditor -Owner $window -ContentRoot $script:root }
    if ($saved) { Update-Library; Update-Answers; Set-Status "Task $saved saved" }
}

function Edit-LibraryRow($Row) {
    if (-not $Row) { return }
    if ($Row.Kind -eq 'Task') { Edit-Task $Row.Name } else { Edit-App $Row.Name }
}

$ui.BtnAppNew.Add_Click({ Invoke-Safely { if (Test-RootReady) { Edit-App } } })
$ui.BtnTaskNew.Add_Click({ Invoke-Safely { if (Test-RootReady) { Edit-Task } } })
$ui.GridLibrary.Add_MouseDoubleClick({ Invoke-Safely { Edit-LibraryRow $ui.GridLibrary.SelectedItem } })
# Right-click an application or a task: Edit, Delete (also the Delete key).
[void](Add-RowMenu -DataGrid $ui.GridLibrary -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-LibraryRow $g.SelectedItem } }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { param($g) Remove-LibraryRow $g.SelectedItem } }
))
Add-RowDeleteKey -DataGrid $ui.GridLibrary -Action { param($g) Remove-LibraryRow $g.SelectedItem }

# Find an app online: winget's catalog gives the publisher's download address and the file's SHA256.
$script:appFound = @()
function Find-AppOnline {
    $query = $ui.TxtAppFind.Text.Trim()
    if (-not $query) { Set-Status 'Type the name of an application to find.'; return }
    $ui.CmbAppFound.Items.Clear(); $ui.CmbAppFound.IsEnabled = $false; $ui.BtnAppFoundAdd.IsEnabled = $false
    Set-Status "Searching the winget catalog for $query..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $script:appFound = @(Find-WingetPackage -Query $query) }
    finally { $window.Cursor = $null }
    foreach ($p in $script:appFound) { [void]$ui.CmbAppFound.Items.Add("$($p.Name)  ($($p.Id) $($p.Version))") }
    if (-not $script:appFound.Count) { Set-Status "Nothing found online for $query. Try another name."; return }
    $ui.CmbAppFound.SelectedIndex = 0; $ui.CmbAppFound.IsEnabled = $true; $ui.BtnAppFoundAdd.IsEnabled = $true
    $ui.CmbAppFound.IsDropDownOpen = $script:appFound.Count -gt 1
    Set-Status "$($script:appFound.Count) found for $query. Pick one and click Add."
}
$ui.BtnAppFind.Add_Click({ Invoke-Safely { Find-AppOnline } })
$ui.TxtAppFind.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq [Windows.Input.Key]::Return) { $e.Handled = $true; Invoke-Safely { Find-AppOnline } } })
$ui.BtnAppFoundAdd.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $i = $ui.CmbAppFound.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:appFound.Count) { return }
    $p = $script:appFound[$i]
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $d = New-AppFromWinget -AppRoot (Join-Path $script:root 'Applications') -Id $p.Id -Version $p.Version -DisplayName $p.Name }
    finally { $window.Cursor = $null }
    Update-Library; Update-Answers
    $ui.GridLibrary.SelectedItem = @($ui.GridLibrary.ItemsSource | Where-Object { $_.Kind -eq 'Application' -and $_.Name -eq $d.name })[0]
    Set-Status "Added $($d.name) $($p.Version): the PC downloads it from the publisher when it installs it"
} })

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
