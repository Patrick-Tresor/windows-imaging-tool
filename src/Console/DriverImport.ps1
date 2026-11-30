# Import a driver pack (Driver Library tab, Import...): asks for the model and the pack's folder or file, and checks
# them. The console does the import itself and shows it in the status bar.

function Show-DriverImportDialog {
    # Returns Maker, Model (without the maker) and Source, or $null when cancelled.
    param([Parameter(Mandatory)]$Owner)
    $form = New-ConsoleWindow 'DriverImport.xaml' -Owner $Owner
    $dlg = $form.Window
    $d = $form.Controls
    $state = @{ Result = $null }
    Register-SourceBrowse -Controls $d -Owner $dlg -Filter 'Driver packs (*.cab;*.zip)|*.cab;*.zip' -FolderText 'Choose an extracted driver pack folder'
    $d.BtnImport.Add_Click({
        $model = $d.TxtModel.Text.Trim()
        $source = $d.TxtSource.Text.Trim()
        $problem = Get-DriverImportProblem -Model $model -Source $source
        if ($problem) { $d.TxtProblem.Text = $problem; return }
        $maker = Get-DriverPackMaker -Model $model -Source $source
        # 'Dell Latitude 5521' is stored as maker Dell, model Latitude 5521.
        $state.Result = [pscustomobject]@{ Maker = $maker; Model = ($model -replace "^(?i)(dell|hp|hewlett[- ]packard|lenovo)\s+", '').Trim(); Source = $source }
        $dlg.DialogResult = $true
    })
    $dlg.Add_ContentRendered({ [void]$d.TxtModel.Focus() })
    [void]$dlg.ShowDialog()
    $state.Result
}

function Get-DriverImportProblem {
    # One short line on what is missing before a driver pack can be imported, or '' when it can be.
    param([string]$Model, [string]$Source)
    if (-not $Model) { return 'Type the model, for example Dell Latitude 5521.' }
    if (-not $Source) { return 'Pick the pack: an extracted folder, a .cab or a .zip.' }
    if (-not (Test-Path -LiteralPath $Source)) { return "$Source does not exist." }
    $maker = Get-DriverPackMaker -Model $Model -Source $Source
    if (-not $maker) { return 'Could not tell the maker. Start the model with Dell, HP or Lenovo, for example Dell Latitude 5521.' }
    if (-not ($Model -replace "^(?i)(dell|hp|hewlett[- ]packard|lenovo)\s+", '').Trim()) { return 'Type the model after the maker, for example Dell Latitude 5521.' }
    ''
}
