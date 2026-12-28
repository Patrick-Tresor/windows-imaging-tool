# Add a driver pack (Driver Library tab, Add a pack...): from Dell, HP or Lenovo (searched online, then downloaded) or
# one you already have (a folder, .cab or .zip, imported). The window asks and checks; the console does the work.

function Show-DriverImportDialog {
    # Returns { Kind = 'Online'; Pack } (a pack found in the vendor catalogs) or { Kind = 'Import'; Maker; Model (without
    # the maker); Source }, or $null when cancelled.
    param([Parameter(Mandatory)]$Owner, [string]$ContentRoot)
    $form = New-ConsoleWindow 'DriverImport.xaml' -Owner $Owner
    $dlg = $form.Window
    $d = $form.Controls
    $state = @{ Result = $null; Found = @() }
    Register-SourceBrowse -Controls $d -Owner $dlg -Filter 'Driver packs (*.cab;*.zip)|*.cab;*.zip' -FolderText 'Choose an extracted driver pack folder'
    $online = { [bool]$d.RdoOnline.IsChecked }
    $setKind = {
        $on = & $online
        foreach ($c in $d.LblFound, $d.CmbFound, $d.BtnFind) { $c.Visibility = if ($on) { 'Visible' } else { 'Collapsed' } }
        foreach ($c in $d.LblSource, $d.PnlSource, $d.LblMaker, $d.TxtMaker) { $c.Visibility = if ($on) { 'Collapsed' } else { 'Visible' } }
        $d.BtnImport.Content = if ($on) { 'Download' } else { 'Import' }
        $d.TxtProblem.Text = ''
    }
    $d.RdoOnline.Add_Checked($setKind); $d.RdoHave.Add_Checked($setKind)
    $find = {
        $query = $d.TxtModel.Text.Trim()
        $d.CmbFound.Items.Clear(); $d.CmbFound.IsEnabled = $false; $state.Found = @()
        if (-not $query) { $d.TxtProblem.Text = 'Type the PC model to find, for example Latitude 5521.'; return }
        $d.TxtProblem.Text = "Searching the Dell, HP and Lenovo catalogs for $query..."
        $dlg.Cursor = [Windows.Input.Cursors]::Wait
        $dlg.Dispatcher.Invoke([action]{}, 'Background')   # let the line paint before the catalogs download
        try { $r = Find-VendorDriverPackOnline -Query $query -ContentRoot $ContentRoot }
        catch { $d.TxtProblem.Text = $_.Exception.Message; return }
        finally { $dlg.Cursor = $null }
        $state.Found = @($r.Packs | Select-Object -First 50)
        foreach ($p in $state.Found) { [void]$d.CmbFound.Items.Add((Format-VendorDriverPack $p)) }
        $err = if ($r.Errors) { " $(@($r.Errors)[0])" } else { '' }
        if (-not $state.Found.Count) { $d.TxtProblem.Text = "No driver pack found for $query. Try fewer words or the SKU.$err"; return }
        $d.CmbFound.SelectedIndex = 0; $d.CmbFound.IsEnabled = $true
        $d.CmbFound.IsDropDownOpen = $state.Found.Count -gt 1
        $d.TxtProblem.Text = $(if (@($r.Packs).Count -gt 50) { 'First 50 shown: type more of the name.' } else { '' }) + $err
    }
    $d.BtnFind.Add_Click({ try { & $find } catch { $d.TxtProblem.Text = $_.Exception.Message } })
    $d.TxtModel.Add_KeyDown({ param($s, $e)
        if ($e.Key -eq [Windows.Input.Key]::Return -and (& $online)) { $e.Handled = $true; try { & $find } catch { $d.TxtProblem.Text = $_.Exception.Message } } })
    $d.BtnImport.Add_Click({
        if (& $online) {
            $i = $d.CmbFound.SelectedIndex
            if ($i -lt 0 -or $i -ge $state.Found.Count) { $d.TxtProblem.Text = 'Type the model and click Search, then pick a pack.'; return }
            $state.Result = [pscustomobject]@{ Kind = 'Online'; Pack = $state.Found[$i] }
            $dlg.DialogResult = $true
            return
        }
        $model = $d.TxtModel.Text.Trim()
        $source = $d.TxtSource.Text.Trim()
        $manufacturer = $d.TxtMaker.Text.Trim()
        $problem = Get-DriverImportProblem -Model $model -Source $source -Manufacturer $manufacturer
        if ($problem) { $d.TxtProblem.Text = $problem; return }
        $maker = Get-DriverPackMaker -Model $model -Source $source -Manufacturer $manufacturer
        # Preserve the exact firmware model when the manufacturer was entered separately.
        if (-not $manufacturer) { $model = ($model -replace '^(dell|hp|hewlett[- ]packard|lenovo)\s+', '').Trim() }
        $state.Result = [pscustomobject]@{ Kind = 'Import'; Maker = $maker; Model = $model; Source = $source }
        $dlg.DialogResult = $true
    })
    $dlg.Add_ContentRendered({ [void]$d.TxtModel.Focus() })
    [void]$dlg.ShowDialog()
    $state.Result
}

function Get-DriverImportProblem {
    # One short line on what is missing before a driver pack can be imported, or '' when it can be.
    param([string]$Model, [string]$Source, [string]$Manufacturer)
    if (-not $Model) { return 'Type the model, for example Dell Latitude 5521.' }
    if (-not $Source) { return 'Pick the pack: an extracted folder, a .cab or a .zip.' }
    if (-not (Test-Path -LiteralPath $Source)) { return "$Source does not exist." }
    $maker = Get-DriverPackMaker -Model $Model -Source $Source -Manufacturer $Manufacturer
    if (-not $maker) { return 'Could not tell the maker. Enter the manufacturer shown by Windows.' }
    if (-not $Manufacturer -and -not ($Model -replace "^(?i)(dell|hp|hewlett[- ]packard|lenovo)\s+", '').Trim()) { return 'Type the model after the maker, for example Dell Latitude 5521.' }
    ''
}
