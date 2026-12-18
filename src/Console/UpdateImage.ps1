# Update image dialog: the latest cumulative update (downloaded by the job) and/or .msu/.cab packages for an image,
# applied by Update-OfflineImage.ps1.
# Dot-sourced by ImagingConsole.ps1, which provides the ConsoleData module.

function Show-UpdateImageDialog {
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$SrcDir,
        [Parameter(Mandatory)]$Image      # a row from Get-ImageList
    )

    $form = New-ConsoleWindow 'UpdateImage.xaml' -Owner $Owner
    $dlg = $form.Window
    $d = $form.Controls

    $d.TxtTitle.Text = "Update $($Image.Name)"
    $d.TxtCurrent.Text = @(
        if ($Image.Release) { $Image.Release } else { 'Windows build unavailable' }
        if ($Image.Indexes) { "Editions  $($Image.Indexes)" }
        if ($Image.UpgradeStatus) { $Image.UpgradeStatus }
        if ($Image.LastAttempt) { "Last attempt  $($Image.LastAttempt)" }
    ) -join "`r`n"

    $installed = if ($Image.InstalledKBs) { "$($Image.InstalledKBs)" } else { 'Installed KB unknown' }
    $d.TxtCumulative.Text = "$installed. Catalog status unavailable."
    $builds = @($Image.EditionBuilds | Where-Object { $_ } | Select-Object -Unique)
    if ($builds -and -not $Image.SupportsCatalog) {
        $d.ChkLatestUpdate.IsChecked = $false
        $d.ChkLatestUpdate.IsEnabled = $false
        $d.TxtCumulative.Text = "$installed. Automatic catalog lookup needs x64. Use local packages for this image."
    } elseif ($builds.Count -eq 1) {
        # Metadata only. Never download packages or block the dialog during a lookup.
        $ctx = @{ Label = $d.TxtCumulative; Installed = $installed; Build = $builds[0] }
        $d.TxtCumulative.Text = "$installed. Checking the x64 catalog..."
        $lookup = Start-ConsoleCall -Context $ctx -TimeoutSeconds 45 -Arguments @((Join-Path $SrcDir 'UpdateCatalog.psm1'), $builds[0]) -Work {
            param($module, $version)
            Import-Module $module -DisableNameChecking -ErrorAction Stop
            Find-LatestCumulativeUpdate -Build $version -MetadataOnly
        } -Done {
            param($result, $context)
            $row = @($result.Output)[0]
            $status = if (-not $row.Kb) { 'Catalog status unavailable.' }
                      elseif ($context.Installed -match "\b$($row.Kb)\b" -or
                          $row.Title -match ('\(' + [regex]::Escape(($context.Build -replace '^10\.0\.', '')) + '\)$')) { 'Matches the latest x64 cumulative update.' }
                      else { "Latest x64 cumulative update is $($row.Kb)." }
            $context.Label.Text = "$($context.Installed). $status"
        }
        $dlg.Add_Closed({ Stop-ConsoleCall $lookup })
    }

    $updatesDir = Join-Path $ContentRoot 'Updates'
    New-Item -ItemType Directory -Path $updatesDir -Force | Out-Null
    $options = @($Image.UpgradeOptions | Where-Object { $_ })
    if ($options) {
        $d.CmbUpgrade.ItemsSource = $options
        $d.CmbUpgrade.SelectedIndex = 0
    } else {
        $d.UpgradeChoice.Visibility = 'Collapsed'
        $d.TxtUpgrade.Text = 'No supported feature upgrade for these editions. Cumulative updates keep the current release.'
    }
    $packages = [Collections.ObjectModel.ObservableCollection[object]]::new()
    $d.GridPackages.ItemsSource = $packages
    $refresh = {
        $selection = $d.CmbUpgrade.SelectedItem
        $requested = $d.ChkUpgrade.IsChecked -eq $true
        $packages.Clear()
        foreach ($row in Get-UpdatePackageRows -Path @($updatesDir)) {
            if ($row.Kind -eq 'Enablement' -and (-not $requested -or $row.KB -ne $selection.KB)) { continue }
            $packages.Add($row)
        }
        $d.TxtEmpty.Visibility = if ($packages.Count) { 'Collapsed' } else { 'Visible' }
        if ($selection) {
            $d.TxtUpgrade.Text = @(
                if ($selection.Ready) { 'Build prerequisite met.' }
                else { "Requires $($selection.Prerequisite) or a later cumulative update first." }
                if (-not $requested) { 'Leave unchecked to keep this Windows release.' }
                elseif ($selection.KB -in $packages.KB) { "Using local $($selection.KB). A restart may be required after deployment." }
                else { "The job will look for $($selection.KB) via Windows Update or WSUS. You can also place the official package in Updates." }
            ) -join ' '
        }
    }
    & $refresh
    $dlg.Add_Activated({ try { & $refresh } catch { Show-WindowMessage $dlg 'Update Image' $_.Exception.Message } })
    $d.ChkUpgrade.Add_Click({ & $refresh })
    $d.CmbUpgrade.Add_SelectionChanged({ & $refresh })
    $d.BtnOpenUpdates.Add_Click({ Invoke-Item $updatesDir })

    $d.BtnStart.Add_Click({
        try {
            $latest = $d.ChkLatestUpdate.IsChecked -eq $true
            $cleanup = $d.ChkCleanup.IsChecked -eq $true
            $target = if ($d.ChkUpgrade.IsChecked) { $d.CmbUpgrade.SelectedItem.Target }
            if ($d.ChkUpgrade.IsChecked -and -not $target) { throw 'Choose a supported Windows release.' }
            if (@($packages | Where-Object Kind -eq 'Enablement').Count -gt 1) { throw 'Keep one copy of the enablement package in Updates.' }
            $reinstall = $d.ChkReinstall.IsChecked -eq $true
            # Checked now, so a mistake shows here; the job builds the same command with its progress file and log.
            $getArgs = {
                param($ProgressFile, $LogPath)
                Get-ImageUpdateArguments -ScriptPath (Join-Path $SrcDir 'Update-OfflineImage.ps1') -ImagePath $Image.FullName `
                    -Packages @($packages | ForEach-Object FullName) -LatestUpdate:$latest -Reinstall:$reinstall -Cleanup:$cleanup -UpgradeTo $target `
                    -ProgressFile $ProgressFile -LogPath $LogPath
            }
            [void](& $getArgs '' '')
            $lines = @(if ($target) { "- Upgrade all editions to $target ($($d.CmbUpgrade.SelectedItem.KB)). Verify the release after the first restart." }
                       else { '- Keep the current Windows release' }) + @(if ($latest) { '- The latest cumulative update (downloaded first)' }) + @($packages | ForEach-Object { "- $($_.Name)" }) +
                @(if ($reinstall) { '- Added again even if the image already has them' })
            $text = "Update $($Image.Name) with:`n`n" + ($lines -join "`n") +
                "`n`nDo not deploy this image until its Status on the Images tab says it is done."
            if ([Windows.MessageBox]::Show($dlg, $text, 'Update Image', 'YesNo', 'Question') -ne 'Yes') { return }
            # Hidden, in its own process: servicing takes 20 minutes or more per edition and must not freeze the
            # console. Each step shows in the image's Status on the Images tab (RowProgress.ps1).
            $job = Start-ConsoleJob -Name 'image-update' -ArgumentList $getArgs
            $null = Start-RowJob -Job $job -Title "Updating $($Image.Name)" -Grid 'images' -Keys @($Image.Name) -FailedWord 'Update failed' `
                -Noun 'update' -StepWeights $script:ImageUpdateStepWeights -Owner $Owner -OnFinished { try { Update-Images } catch { Write-ConsoleNote $_ } }
            $dlg.DialogResult = $true
            $dlg.Close()
        } catch { Show-WindowMessage $dlg 'Update Image' $_.Exception.Message }
    })
    $d.BtnCancel.Add_Click({ $dlg.Close() })

    [bool]$dlg.ShowDialog()
}
