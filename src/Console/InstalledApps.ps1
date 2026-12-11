# Installed apps window (Computers tab): every app installed on one PC, with a search box, Copy list and Install an app.
# Dot-sourced by ImagingConsole.ps1, which loads WPF and PcHealth.psm1. The list comes from the PC's agent (it sends
# one every 6 hours).

function Show-InstalledAppsDialog {
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string]$ComputerName,
        [string]$Serial,
        [string]$StatusFolder,
        [switch]$HasAgent
    )
    $form = New-ConsoleWindow 'InstalledApps.xaml' -Owner $Owner
    $win = $form.Window
    $v = $form.Controls
    $win.Title = "Installed apps - $ComputerName"
    $v.TxtTitle.Text = "Apps installed on $ComputerName"
    $state = @{ Programs = @() }

    $say = { param($Text, [switch]$Problem)
        $v.TxtStatus.Text = $Text
        $v.TxtStatus.ToolTip = $Text
        $v.TxtStatus.Foreground = $win.FindResource($(if ($Problem) { 'ErrorBrush' } else { 'MutedBrush' }))
    }
    $show = {
        $rows = @(Select-Programs -Programs $state.Programs -Text $v.TxtFilter.Text)
        $v.GridApps.ItemsSource = $rows
        $all = @($state.Programs).Count
        $v.TxtCount.Text = $(if ($rows.Count -eq $all) { "$all app$(if ($all -ne 1) { 's' })" } else { "$($rows.Count) of $all" })
    }

    $v.TxtFilter.Add_TextChanged({ & $show })
    $v.BtnClose.Add_Click({ $win.Close() })
    # Install an app: this window closes and the console sends the agent job (Send-ComputerAgentJob), as the right-click does.
    $v.BtnInstallApp.IsEnabled = [bool]$HasAgent
    if (-not $HasAgent) { $v.BtnInstallApp.ToolTip = 'This PC has no agent checking in now: turn it on, or Reinstall agent first (right-click the PC).' }
    [Windows.Controls.ToolTipService]::SetShowOnDisabled($v.BtnInstallApp, $true)
    $v.BtnInstallApp.Add_Click({ $state.Next = 'installapps'; $win.Close() })
    $v.BtnCopy.Add_Click({
        $rows = @($v.GridApps.ItemsSource)
        if (-not $rows) { & $say 'Nothing to copy.'; return }
        $text = (@("Name`tVersion`tPublisher") + @($rows | ForEach-Object { "$($_.Name)`t$($_.Version)`t$($_.Publisher)" })) -join "`r`n"
        try { [Windows.Clipboard]::SetText($text); & $say "$($rows.Count) app$(if ($rows.Count -ne 1) { 's' }) copied." }
        catch { & $say "Could not copy: $($_.Exception.Message)" -Problem }
    })

    # The agent's list (it sends one every 6 hours).
    $list = if ($StatusFolder) { try { Get-PcProgramList -StatusFolder $StatusFolder -Serial $Serial -ComputerName $ComputerName } catch { $null } }
    if ($list) {
        $state.Programs = @($list.Programs)
        $v.TxtSource.Text = "From the list its agent sent$(if ($list.CheckedAt) { " at $($list.CheckedAt.ToString('yyyy-MM-dd HH:mm'))" }) (every 6 hours)."
    } else {
        $v.TxtSource.Text = $(if ($HasAgent) { 'Its agent has not sent a list yet (it sends one every 6 hours).' } else { 'This PC has no agent, so there is no list. Reinstall agent first (right-click the PC).' })
    }
    & $show
    $win.Add_ContentRendered({ $v.TxtFilter.Focus() | Out-Null })
    [void]$win.ShowDialog()
    # What to do next: 'installapps', or nothing.
    "$($state.Next)"
}
