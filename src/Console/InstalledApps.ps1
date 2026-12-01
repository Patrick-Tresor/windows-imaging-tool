# Installed apps window (Computers tab): every app installed on one PC, with a search box, Copy list and Install an app.
# Dot-sourced by ImagingConsole.ps1, which loads WPF and PcHealth.psm1. The list comes from the PC's agent (it sends
# one every 6 hours) or is read from the PC over the network, in its own runspace so the window stays free.

function Show-InstalledAppsDialog {
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string]$ComputerName,
        [string[]]$Address,
        [string]$Serial,
        [string]$StatusFolder,
        [pscredential]$Credential,
        [string]$CredentialProblem,
        [switch]$HasAgent,
        [Parameter(Mandatory)][string]$SrcDir
    )
    $form = New-ConsoleWindow 'InstalledApps.xaml' -Owner $Owner
    $win = $form.Window
    $v = $form.Controls
    $win.Title = "Installed apps - $ComputerName"
    $v.TxtTitle.Text = "Apps installed on $ComputerName"
    $state = @{ Programs = @(); Read = $null }
    $target = [string[]]@(@($ComputerName) + @($Address) | Where-Object { "$_".Trim() } | Select-Object -Unique)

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

    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(400)
    $startRead = {
        if ($state.Read) { return }
        if ($CredentialProblem) { & $say $CredentialProblem -Problem; return }
        $ps = [powershell]::Create()
        [void]$ps.AddScript({
            param($Src, $Name, $Cred)
            Import-Module ([IO.Path]::Combine($Src, 'RemoteReimage.psm1')) -Force
            Import-Module ([IO.Path]::Combine($Src, 'PcHealth.psm1')) -Force
            , @(Read-RemotePrograms -ComputerName $Name -Credential $Cred)
        }).AddArgument($SrcDir).AddArgument($target).AddArgument($Credential)
        $state.Read = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
        $v.BtnRefresh.IsEnabled = $false
        & $say "Reading the apps on $ComputerName..."
        $timer.Start()
    }
    $timer.Add_Tick({
        $r = $state.Read
        if (-not $r -or -not $r.Handle.IsCompleted) { return }
        $timer.Stop()
        $state.Read = $null
        $v.BtnRefresh.IsEnabled = $true
        try {
            $out = @($r.PS.EndInvoke($r.Handle))
            if ($r.PS.Streams.Error.Count -and -not $out) { throw $r.PS.Streams.Error[0].Exception }
            $state.Programs = @($out | ForEach-Object { $_ } | Where-Object { $_ -and $_.PSObject.Properties['n'] })
            $v.TxtSource.Text = "Read from the PC at $((Get-Date).ToString('yyyy-MM-dd HH:mm'))."
            & $show
            & $say ''
        } catch {
            $m = @("$($_.Exception.Message)" -split "`r?`n" | Where-Object { $_.Trim() })
            & $say $(if ($m) { $m[0] } else { 'Could not read the apps on the PC.' }) -Problem
        } finally { try { $r.PS.Dispose() } catch { } }
    })

    $v.TxtFilter.Add_TextChanged({ & $show })
    $v.BtnRefresh.Add_Click({ & $startRead })
    $v.BtnClose.Add_Click({ $win.Close() })
    # Install an app: this window closes and the console sends the agent job (Send-AdAgentJob), as the right-click does.
    $v.BtnInstallApp.IsEnabled = [bool]$HasAgent
    if (-not $HasAgent) { $v.BtnInstallApp.ToolTip = 'This PC has no agent checking in now: turn it on, or Install agent first (right-click the PC).' }
    [Windows.Controls.ToolTipService]::SetShowOnDisabled($v.BtnInstallApp, $true)
    $v.BtnInstallApp.Add_Click({ $state.Next = 'installapps'; $win.Close() })
    $v.BtnCopy.Add_Click({
        $rows = @($v.GridApps.ItemsSource)
        if (-not $rows) { & $say 'Nothing to copy.'; return }
        $text = (@("Name`tVersion`tPublisher") + @($rows | ForEach-Object { "$($_.Name)`t$($_.Version)`t$($_.Publisher)" })) -join "`r`n"
        try { [Windows.Clipboard]::SetText($text); & $say "$($rows.Count) app$(if ($rows.Count -ne 1) { 's' }) copied." }
        catch { & $say "Could not copy: $($_.Exception.Message)" -Problem }
    })
    $win.Add_Closed({
        $timer.Stop()
        if ($state.Read) { try { $state.Read.PS.Stop(); $state.Read.PS.Dispose() } catch { } }
    })

    # The agent's list when there is one (opens at once), else read from the PC now.
    $list = if ($StatusFolder) { try { Get-PcProgramList -StatusFolder $StatusFolder -Serial $Serial -ComputerName $ComputerName } catch { $null } }
    if ($list) {
        $state.Programs = @($list.Programs)
        $v.TxtSource.Text = "From the list its agent sent$(if ($list.CheckedAt) { " at $($list.CheckedAt.ToString('yyyy-MM-dd HH:mm'))" }) (every 6 hours). Read from the PC now for the latest."
        & $show
    } else {
        $v.TxtSource.Text = 'Its agent has not sent a list yet, so it is read from the PC.'
        & $show
        & $startRead
    }
    $win.Add_ContentRendered({ $v.TxtFilter.Focus() | Out-Null })
    [void]$win.ShowDialog()
    # What to do next: 'installapps', or nothing.
    "$($state.Next)"
}
