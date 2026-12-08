# Answer files tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Answers {
    # @() outside the if: an if statement unrolls its output, so one answer file would come back as a lone object.
    $rows = @(if (Test-ContentRoot $script:root) { Get-AnswerFileRows -ContentRoot $script:root })
    $script:rowsAnswers = $rows
    $ui.GridAnswers.ItemsSource = $script:rowsAnswers
    $ui.TxtAnswerIssues.Text = ''; $ui.TxtAnswerIssues.Visibility = 'Collapsed'
    Update-MediaAnswers
}

function Edit-AnswerFile([string]$Path, [string]$NewName) {
    $saved = if ($Path) { Show-AnswerEditor -Owner $window -ContentRoot $script:root -Path $Path }
             else { Show-AnswerEditor -Owner $window -ContentRoot $script:root -NewName $NewName }
    if ($saved) { Update-Answers; Update-Images; Update-Library; Set-Status 'Answer file saved' }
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
    $existing = @(Get-ChildItem (Join-Path $script:root 'AnswerFiles') -Filter *.xml | ForEach-Object BaseName)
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
    Update-Answers; Update-Images; Update-Library
    Set-Status "Deleted $($row.Name)"
}
function Show-DeployPreview {
    # Preview a deploy: pick a model, see the driver pack, apps, tasks and name that answer file gives it.
    $row = $ui.GridAnswers.SelectedItem
    if (-not $row -or -not (Test-RootReady)) { return }
    $answer = Read-AnswerFile -Path $row.FullName -SkipValidation
    $catalog = Get-DriverCatalog -ContentRoot $script:root
    $models = @(Get-DeployPreviewModels -Catalog $catalog)
    $pick = Show-PickList -Title 'Preview a deploy' -Prompt "Which PC would $($row.Name) deploy? The models come from the driver catalog (Driver Library tab)." -Items @($models | ForEach-Object Label)
    if (-not $pick) { return }
    $model = @($models | Where-Object { $_.Label -eq $pick })[0]
    $lines = @(Get-DeployPreview -Answer $answer -Identity $model.Identity -Catalog $catalog -ContentRoot $script:root)
    Show-DetailsWindow -Owner $window -Title 'Preview a deploy' -Heading "$($row.Name) on $pick" -Lines $lines
}
# Right-click an answer file: Edit, Preview a deploy, Delete (also the Delete key). Double-click edits.
[void](Add-RowMenu -DataGrid $ui.GridAnswers -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-AnswerFile -Path $g.SelectedItem.FullName } }
    @{ Header = 'Preview a deploy...'; Click = { Show-DeployPreview }; ToolTip = 'Pick a model to see the driver pack, applications, tasks and computer name this answer file gives it.' }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { Remove-SelectedAnswerFile } }
))
Add-RowDeleteKey -DataGrid $ui.GridAnswers -Action { Remove-SelectedAnswerFile }
