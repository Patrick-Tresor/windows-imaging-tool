# One window for what a lookup found (Computers tab: BitLocker key, LAPS password, Deploy history;
# Answer Files: Preview a deploy; Media: Check the stick; Images > Versions: Compare with current). The text can be selected and copied, and a long list scrolls instead of being cut
# off as in a message box.

function Show-DetailsWindow {
    param([Parameter(Mandatory)]$Owner, [Parameter(Mandatory)][string]$Title, [string]$Heading, [string[]]$Lines = @(),
        [string]$Note, [string]$ClipboardText)
    $form = New-ConsoleWindow 'DetailsWindow.xaml' -Owner $Owner
    $dlg = $form.Window
    $d = $form.Controls
    $dlg.Title = $Title
    $d.TxtHeading.Text = $Heading
    $d.TxtHeading.Visibility = if ($Heading) { 'Visible' } else { 'Collapsed' }
    $d.TxtDetails.Text = (@($Lines) -join [Environment]::NewLine)
    $d.TxtNote.Text = $Note
    if ($ClipboardText) { $d.BtnCopy.Content = 'Copy password' }
    $d.BtnCopy.Add_Click({
        try {
            $text = if ($ClipboardText) { $ClipboardText } else { $d.TxtDetails.Text }
            [Windows.Clipboard]::SetText($text)
            $d.TxtNote.Text = 'Copied to the clipboard.'
        } catch { $d.TxtNote.Text = 'Could not copy: the clipboard is busy. Try again.' }
    })
    $d.BtnClose.Add_Click({ $dlg.Close() })
    [void]$dlg.ShowDialog()
}
