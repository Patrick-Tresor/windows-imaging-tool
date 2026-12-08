# New window (Apps and Tasks tab): find an app online in winget's catalog, go on to the application builder with
# installer files you have, or go on to the task editor. Dot-sourced by ImagingConsole.ps1.

function Show-NewLibraryItemDialog {
    # Returns @{ From = 'online'; Package = <Find-WingetPackage result> }, @{ From = 'files' }, @{ From = 'task' }, or
    # $null when cancelled.
    param([Parameter(Mandatory)]$Owner)
    $form = New-ConsoleWindow 'NewLibraryItemWindow.xaml' -Owner $Owner
    $dlg = $form.Window
    $a = $form.Controls
    $state = @{ Found = @(); Value = $null; Search = $null }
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
        Stop-ConsoleCall $state.Search
        $a.TxtNewAppProblem.Text = 'Searching the online catalog...'
        $context = @{ Controls = $a; State = $state; Query = $query }
        $state.Search = Start-ConsoleCall -Arguments @((Join-Path $srcDir 'AppPack.psm1'), $query) -Context $context -Work {
            param($module, $query)
            Import-Module $module -DisableNameChecking -ErrorAction Stop
            Find-WingetPackage -Query $query
        } -Done {
            param($result, $context)
            $controls = $context.Controls
            $context.State.Search = $null
            $context.State.Found = @($result.Output)
            if (-not $controls.RdoAppOnline.IsChecked) { return }
            if ($result.Error) { $controls.TxtNewAppProblem.Text = $result.Error; return }
            foreach ($p in $context.State.Found) { [void]$controls.CmbAppFound.Items.Add("$($p.Name)  ($($p.Id) $($p.Version))") }
            if (-not $context.State.Found.Count) {
                $controls.TxtNewAppProblem.Text = "Nothing found online for $($context.Query)."
                return
            }
            $controls.CmbAppFound.IsEnabled = $true
            $controls.CmbAppFound.SelectedIndex = 0
            $controls.CmbAppFound.IsDropDownOpen = $context.State.Found.Count -gt 1
        }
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
    $a.ExpOnlineCatalog.Add_Collapsed({ if ($a.RdoAppOnline.IsChecked) { $a.RdoAppHave.IsChecked = $true } })
    $dlg.Add_Closed({ Stop-ConsoleCall $state.Search })
    & $update
    [void]$dlg.ShowDialog()
    $state.Value
}
