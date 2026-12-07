# Reimage window (Computers tab, right-click > Reimage...): the selected PCs, the answer file, when, and what happens
# to them, with one Erase and reimage button. Dot-sourced by ImagingConsole.ps1.

function Show-ReimageDialog {
    # Returns @{ Answer; StartAt } (StartAt $null = now), or $null when cancelled. -Notes: what the operator must know
    # (restart warning, agent installs, boot image build, files only on the PCs), shown under the choices.
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string[]]$Names,
        [string[]]$Answers = @(),
        [string]$Answer,
        [string]$When = 'Now',
        [string[]]$Notes = @()
    )
    $form = New-ConsoleWindow 'ReimageWindow.xaml' -Owner $Owner
    $dlg = $form.Window
    $r = $form.Controls
    $r.TxtReimageHeading.Text = "Erase and reinstall Windows on $($Names.Count) PC(s)"
    $r.TxtReimagePcs.Text = (@($Names | Select-Object -First 20) -join ', ') + $(if ($Names.Count -gt 20) { ", and $($Names.Count - 20) more" })
    $r.CmbReimageAnswer.ItemsSource = @($Answers)
    $r.CmbReimageAnswer.SelectedItem = if ($Answer -and $Answers -contains $Answer) { $Answer } elseif ($Answers.Count -eq 1) { $Answers[0] } else { $null }
    # Now, or the evening and night hours (any other time can be typed).
    foreach ($t in @('Now', '18:00', '19:00', '20:00', '21:00', '22:00', '23:00', '00:00', '02:00', '05:00', '06:00')) { [void]$r.CmbReimageWhen.Items.Add($t) }
    $r.CmbReimageWhen.Text = if ($When) { $When } else { 'Now' }
    $r.TxtReimageNotes.Text = (@($Notes | Where-Object { $_ }) -join ([Environment]::NewLine + [Environment]::NewLine))
    $result = @{ Value = $null }
    $check = {
        $problem = ''
        $startAt = $null
        if (-not $r.CmbReimageAnswer.SelectedItem) { $problem = $(if ($Answers.Count) { 'Choose the answer file to deploy.' } else { 'There is no answer file: make one on the Answer Files tab.' }) }
        else { try { $startAt = Get-ReimageStartTime -At $r.CmbReimageWhen.Text } catch { $problem = $_.Exception.Message } }
        $r.TxtReimageProblem.Text = $problem
        $r.BtnReimageGo.IsEnabled = -not $problem
        @{ Problem = $problem; StartAt = $startAt }
    }
    $r.CmbReimageAnswer.Add_SelectionChanged({ [void](& $check) })
    $r.CmbReimageWhen.Add_SelectionChanged({ [void]$dlg.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{ [void](& $check) }) })
    $r.CmbReimageWhen.AddHandler([Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent, [Windows.Controls.TextChangedEventHandler]{ [void](& $check) })
    [void](& $check)
    $r.BtnReimageGo.Add_Click({
        $c = & $check
        if ($c.Problem) { return }
        $result.Value = @{ Answer = "$($r.CmbReimageAnswer.SelectedItem)"; StartAt = $c.StartAt; When = $r.CmbReimageWhen.Text }
        $dlg.DialogResult = $true
    })
    [void]$dlg.ShowDialog()
    $result.Value
}
