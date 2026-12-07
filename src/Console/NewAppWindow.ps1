# New window (Apps and Tasks tab): find an app online in winget's catalog, go on to the application builder with
# installer files you have, or go on to the task editor. Dot-sourced by ImagingConsole.ps1.

function Show-NewAppDialog {
    # Returns @{ From = 'online'; Package = <Find-WingetPackage result> }, @{ From = 'files' }, @{ From = 'task' }, or
    # $null when cancelled.
    param([Parameter(Mandatory)]$Owner)
    $form = New-ConsoleWindow 'NewAppWindow.xaml' -Owner $Owner
    $dlg = $form.Window
    $a = $form.Controls
    $state = @{ Found = @(); Value = $null }
    $update = {
        $online = [bool]$a.RdoAppOnline.IsChecked
        $a.PnlAppOnline.Visibility = if ($online) { 'Visible' } else { 'Collapsed' }
        $a.TxtAppHaveNote.Visibility = if ($a.RdoAppHave.IsChecked) { 'Visible' } else { 'Collapsed' }
        $a.TxtTaskNote.Visibility = if ($a.RdoTaskNew.IsChecked) { 'Visible' } else { 'Collapsed' }
        $a.BtnNewAppGo.Content = if ($online) { 'Add' } else { 'Next...' }
        $a.BtnNewAppGo.IsEnabled = (-not $online) -or ($a.CmbAppFound.SelectedIndex -ge 0)
        $a.TxtNewAppProblem.Text = ''
    }
    $find = {
        $query = $a.TxtAppFind.Text.Trim()
        if (-not $query) { $a.TxtNewAppProblem.Text = 'Type the name of an application to find.'; return }
        $a.CmbAppFound.Items.Clear(); $a.CmbAppFound.IsEnabled = $false
        $dlg.Cursor = [Windows.Input.Cursors]::Wait
        try { $state.Found = @(Find-WingetPackage -Query $query) }
        catch { $state.Found = @(); $a.TxtNewAppProblem.Text = $_.Exception.Message; return }
        finally { $dlg.Cursor = $null }
        foreach ($p in $state.Found) { [void]$a.CmbAppFound.Items.Add("$($p.Name)  ($($p.Id) $($p.Version))") }
        & $update
        if (-not $state.Found.Count) { $a.TxtNewAppProblem.Text = "Nothing found online for $query. Try another name, or Installer files I have."; return }
        $a.CmbAppFound.IsEnabled = $true; $a.CmbAppFound.SelectedIndex = 0
        $a.CmbAppFound.IsDropDownOpen = $state.Found.Count -gt 1
    }
    $a.RdoAppOnline.Add_Checked({ & $update })
    $a.RdoAppHave.Add_Checked({ & $update })
    $a.RdoTaskNew.Add_Checked({ & $update })
    $a.CmbAppFound.Add_SelectionChanged({ & $update })
    $a.BtnAppFind.Add_Click({ & $find })
    $a.TxtAppFind.Add_KeyDown({ param($s, $e) if ($e.Key -eq [Windows.Input.Key]::Return) { $e.Handled = $true; & $find } })
    $a.BtnNewAppGo.Add_Click({
        if ($a.RdoTaskNew.IsChecked) { $state.Value = @{ From = 'task' } }
        elseif ($a.RdoAppHave.IsChecked) { $state.Value = @{ From = 'files' } }
        else {
            $i = $a.CmbAppFound.SelectedIndex
            if ($i -lt 0 -or $i -ge $state.Found.Count) { return }
            $state.Value = @{ From = 'online'; Package = $state.Found[$i] }
        }
        $dlg.DialogResult = $true
    })
    $dlg.Add_ContentRendered({ $a.TxtAppFind.Focus() })
    & $update
    [void]$dlg.ShowDialog()
    $state.Value
}
