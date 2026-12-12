# Admin console, shared helpers (dot-sourced into ImagingConsole.ps1, so they share its scope): the status line,
# messages, folder picker, the guard every button runs through, list filters, and the refresh of every page.

function Set-Status([string]$Text) { $ui.TxtStatus.Text = $Text }

function Show-Error([string]$Text) {
    Set-Status "Error: $Text"
    if ($script:selfTest) { Write-SelfTestLine "ERROR: $Text"; return }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'OK', 'Error') | Out-Null
}

function Confirm-Action([string]$Text) {
    if ($script:selfTest) { Write-SelfTestLine "ASKED: $Text"; return $false }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'YesNo', 'Warning') -eq 'Yes'
}

function Select-Folder([string]$Description) {
    $dlg = [Windows.Forms.FolderBrowserDialog]::new()
    $dlg.Description = $Description
    if ($dlg.ShowDialog() -eq 'OK') { $dlg.SelectedPath }
}

function ConvertTo-Arg([string]$Value) {
    # Quotes a path for a command line; a trailing backslash (E:\) must be doubled or it escapes the quote.
    '"' + ($Value -replace '\\$', '\\') + '"'
}

function Invoke-Safely([scriptblock]$Action) {
    # Every button runs through here so one failure shows a message instead of closing the console.
    try { & $Action } catch { Show-Error $_.Exception.Message }
}

function Test-RootReady {
    if (Test-ContentRoot $script:root) { return $true }
    Show-Error 'Choose a content root first (Browse...).'
    $false
}



function Add-FilterBoxEscape {
    # Esc in a search box empties it (its TextChanged shows every row again) and keeps the focus there.
    param([Parameter(Mandatory)][Windows.Controls.TextBox]$Box)
    $Box.Add_PreviewKeyDown({
        param($sender, $e)
        if ($e.Key -eq 'Escape' -and $sender.Text) { $sender.Clear(); $e.Handled = $true }
    })
}

function Set-ListFilter {
    # Shows the rows of one grid that contain its filter box's text; the full list stays in the $script:rows* variable.
    param([Parameter(Mandatory)]$Grid, [Parameter(Mandatory)][AllowEmptyCollection()]$Rows, $Box)
    $text = if ($Box) { "$($Box.Text)" } else { '' }
    $Grid.ItemsSource = Get-ListFilterSource -Rows $Rows -Text $text
}
function Get-ConfiguredShare {
    # The share in this content root's Deploy Settings, which a WinPE-only stick loads everything from, or ''.
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = Get-DeploySettings -ContentRoot $script:root
    "$($s.share.path)".Trim()
}

function Update-All {
    $ui.TxtRoot.Text = $script:root
    Update-Answers; Update-Images; Update-Library; Update-Drivers; Update-Settings; Update-Computers; Update-Dashboard
    Update-Home
    Set-Status $(if (Test-ContentRoot $script:root) { "Loaded $($script:root)" } else { 'Choose a content root to start' })
}
