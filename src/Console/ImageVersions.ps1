# Image versions window: list, roll back, delete, and the one keep count for every image.
# Dot-sourced by ImagingConsole.ps1, which loads WPF, ConsoleData.psm1 and ImageVersions.psm1.

function Show-ImageVersionsDialog {
    # Returns $true when something changed, so the Images tab refreshes.
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$SrcDir,
        [Parameter(Mandatory)]$Image
    )
    $form = New-ConsoleWindow 'ImageVersions.xaml' -Owner $Owner
    $win = $form.Window
    $v = $form.Controls
    $v.TxtTitle.Text = "Versions of $($Image.Name)"
    $state = @{ Changed = $false }
    $imagePath = Join-Path (Join-Path $ContentRoot 'Images') $Image.Name

    $say = { param($Text, $Icon = 'Information') [Windows.MessageBox]::Show($win, $Text, 'Image versions', 'OK', $Icon) | Out-Null }
    $ask = { param($Text) [Windows.MessageBox]::Show($win, $Text, 'Image versions', 'YesNo', 'Question') -eq 'Yes' }
    $safely = { param([scriptblock]$Action) try { & $Action } catch { & $say $_.Exception.Message 'Error' } }
    $load = { $v.GridVersions.ItemsSource = @(Get-ImageVersionRows -ContentRoot $ContentRoot -ImageName $Image.Name) }
    $selected = { @($v.GridVersions.SelectedItems) }
    $run = {
        param($Version)
        $args2 = {
            param($ProgressFile, $LogPath)
            Get-ImageVersionArguments -ScriptPath (Join-Path $SrcDir 'Invoke-ImageVersion.ps1') -ContentRoot $ContentRoot `
                -ImageName $Image.Name -Version $Version -ProgressFile $ProgressFile -LogPath $LogPath
        }
        # Hidden, each step in the image's Status on the Images tab (RowProgress.ps1); the tab refreshes when it ends.
        # This window closes so the console can be used (a dialog blocks the others while it is open).
        $job = Start-ConsoleJob -Name 'image-version' -ArgumentList $args2
        $null = Start-RowJob -Job $job -Title "Rolling $($Image.Name) back to $Version" -Grid 'images' -Keys @($Image.Name) -FailedWord 'Rollback failed' `
            -Noun 'copy' -Owner $Owner -OnFinished { try { Update-Images; Update-Answers } catch { Write-ConsoleNote $_ } }
        $state.Changed = $true
        $win.Close()
    }

    $v.BtnRollback.Add_Click({ & $safely {
        $rows = @(& $selected)
        if ($rows.Count -ne 1 -or -not $rows[0].Version) { & $say 'Select one earlier version (not Current).' 'Warning'; return }
        $r = $rows[0]
        $text = "Roll $($Image.Name) back to version $($r.Version)?`n`nThe current image is kept as a new version, then version $($r.Version) becomes the current image again. " +
                "Every template without a version deploys it from then on. PCs being deployed right now should finish first."
        if (-not (Test-ImageHardLinks -Path (Split-Path $imagePath -Parent))) { $text += "`n`nThis folder can't make hard links, so the rollback copies $($r.SizeGB) GB." }
        if (-not (& $ask $text)) { return }
        & $run $r.Version
    } })

    $v.BtnDelete.Add_Click({ & $safely {
        $versions = @(& $selected | Where-Object Version | ForEach-Object Version)
        if (-not $versions) { & $say 'Select one or more earlier versions. The current image is deleted from the Images folder itself.' 'Warning'; return }
        if (-not (& $ask "Delete version(s) $($versions -join ', ')? This cannot be undone.")) { return }
        Remove-ImageVersions -ContentRoot $ContentRoot -ImageName $Image.Name -Version $versions
        $state.Changed = $true
        & $load
    } })

    $v.BtnClose.Add_Click({ $win.Close() })

    & $safely { & $load }
    [void]$win.ShowDialog()
    $state.Changed
}
