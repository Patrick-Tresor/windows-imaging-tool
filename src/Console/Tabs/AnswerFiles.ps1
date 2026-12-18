# Answer files tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Answers { Start-InventoryRefresh -Pages Answers }

function Show-AnswerRows([object[]]$Rows, [object[]]$Choices) {
    $keep = $ui.GridAnswers.SelectedItem.FullName
    $script:rowsAnswers = $rows
    $ui.GridAnswers.ItemsSource = $script:rowsAnswers
    $ui.TxtAnswerIssues.Text = ''; $ui.TxtAnswerIssues.Visibility = 'Collapsed'
    if ($keep) { $ui.GridAnswers.SelectedItem = $rows | Where-Object FullName -eq $keep | Select-Object -First 1 }
    Update-MediaAnswers -Choices $Choices
}

function Edit-AnswerFile([string]$Path, [string]$NewName) {
    $saved = if ($Path) { Show-AnswerEditor -Owner $window -ContentRoot $script:root -Path $Path }
             else { Show-AnswerEditor -Owner $window -ContentRoot $script:root -NewName $NewName }
    if ($saved) { Start-InventoryRefresh -Pages Answers,Images,Library }
}


$ui.GridAnswers.Add_SelectionChanged({
    $row = $ui.GridAnswers.SelectedItem
    $ui.TxtAnswerIssues.Text = if ($row -and $row.Issues) { ($row.Issues | ForEach-Object { "- $_" }) -join "`r`n" } else { '' }
    # The red box only shows while the selected answer file has a problem.
    $ui.TxtAnswerIssues.Visibility = if ($ui.TxtAnswerIssues.Text) { 'Visible' } else { 'Collapsed' }
})

$ui.GridAnswers.Add_MouseDoubleClick({ Invoke-Safely { $row = $ui.GridAnswers.SelectedItem; if ($row) { Edit-AnswerFile -Path $row.FullName } } })

$ui.BtnAnswerNew.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $existing = @(Get-AnswerFileNames -ContentRoot $script:root)
    $name = 'Win11-Standard'; $i = 2
    while ($existing -contains $name) { $name = "Win11-Standard-$i"; $i++ }
    Edit-AnswerFile -NewName $name
} })

function Remove-SelectedAnswerFile {
    $row = $ui.GridAnswers.SelectedItem
    if (-not $row) { return }
    $check = Get-AnswerFileDeleteCheck -ContentRoot $script:root -Name $row.Name
    if (-not (Confirm-Action $check.Text)) { return }
    [void](Remove-AnswerFile -ContentRoot $script:root -Name $row.Name)
    Start-InventoryRefresh -Pages Answers,Images,Library
}
# Right-click an answer file: Edit, Delete (also the Delete key). Double-click edits.
[void](Add-RowMenu -DataGrid $ui.GridAnswers -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-AnswerFile -Path $g.SelectedItem.FullName } }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { Remove-SelectedAnswerFile } }
))
Add-RowDeleteKey -DataGrid $ui.GridAnswers -Action { Remove-SelectedAnswerFile }
