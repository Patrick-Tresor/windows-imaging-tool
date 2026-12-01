# Image versions window: list, roll back, delete, and the one keep count for every image.
# Dot-sourced by ImagingConsole.ps1, which loads WPF, ConsoleData.psm1 and ImageVersions.psm1.

function Show-FinishedImageCompares {
    # A compare that ended: its changes in the Details window (selectable, Copy all). One that failed left no report;
    # its row says why, and it is dropped after a day.
    foreach ($c in @($script:imageCompares | Where-Object { $_ })) {
        if ([IO.File]::Exists($c.Path)) {
            $script:imageCompares = @($script:imageCompares | Where-Object { $_ -and $_.Path -ne $c.Path })
            Show-DetailsWindow -Owner $script:window -Title 'Compare image versions' -Heading "$($c.Image): version $($c.Version) against the current image" `
                -Lines @([IO.File]::ReadAllText($c.Path)) -Note "Saved in $($c.Path)"
        }
        elseif (((Get-Date) - $c.Started).TotalDays -gt 1) { $script:imageCompares = @($script:imageCompares | Where-Object { $_ -and $_.Path -ne $c.Path }) }
    }
}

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
    $v.TxtLimit.Text = "$(Get-VersionsToKeep -ContentRoot $ContentRoot)"

    $say = { param($Text, $Icon = 'Information') [Windows.MessageBox]::Show($win, $Text, 'Image versions', 'OK', $Icon) | Out-Null }
    $ask = { param($Text) [Windows.MessageBox]::Show($win, $Text, 'Image versions', 'YesNo', 'Question') -eq 'Yes' }
    $safely = { param([scriptblock]$Action) try { & $Action } catch { & $say $_.Exception.Message 'Error' } }
    $load = { $v.GridVersions.ItemsSource = @(Get-ImageVersionRows -ContentRoot $ContentRoot -ImageName $Image.Name) }
    $selected = { @($v.GridVersions.SelectedItems) }
    $run = {
        param($Version)
        $args2 = Get-ImageVersionArguments -ScriptPath (Join-Path $SrcDir 'Invoke-ImageVersion.ps1') -ContentRoot $ContentRoot `
            -ImageName $Image.Name -Version $Version
        # Hidden, each step in the image's Status on the Images tab (RowProgress.ps1); the tab refreshes when it ends.
        # This window closes so the console can be used (a dialog blocks the others while it is open).
        $job = Start-ConsoleJob -Name 'image-version' -ArgumentList $args2 -Hidden
        $null = Start-RowJob -Job $job -Title "Rolling $($Image.Name) back to $Version" -Grid 'images' -Keys @($Image.Name) -FailedWord 'Rollback failed' `
            -Noun 'copy' -Owner $Owner -OnFinished { try { Update-Images; Update-Answers } catch { } }
        $state.Changed = $true
        $win.Close()
    }

    $v.BtnRollback.Add_Click({ & $safely {
        $rows = @(& $selected)
        if ($rows.Count -ne 1 -or -not $rows[0].Version) { & $say 'Select one earlier version (not Current).' 'Warning'; return }
        $r = $rows[0]
        $text = "Roll $($Image.Name) back to version $($r.Version)?`n`nThe current image is kept as a new version, then version $($r.Version) becomes the current image again. " +
                "Every answer file without a version deploys it from then on. PCs being deployed right now should finish first."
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

    $v.BtnCompare.Add_Click({ & $safely {
        $rows = @(& $selected)
        if ($rows.Count -ne 1 -or -not $rows[0].Version) { & $say 'Select one earlier version (not Current) to compare with the current image.' 'Warning'; return }
        $report = Join-ContentPath $ContentRoot ("Logs\COMPARE-{0}_{1:yyyyMMdd-HHmmss}.txt" -f [IO.Path]::GetFileNameWithoutExtension($Image.Name), (Get-Date))
        $args2 = Get-ImageCompareArguments -ScriptPath (Join-Path $SrcDir 'Compare-ImageVersions.ps1') -ContentRoot $ContentRoot -ImageName $Image.Name -Version $rows[0].Version -ReportPath $report
        # Hidden, its steps in the image's Status on the Images tab; the changes open in the Details window when it ends.
        $job = Start-ConsoleJob -Name 'image-compare' -ArgumentList $args2 -Hidden
        $script:imageCompares = @(@($script:imageCompares | Where-Object { $_ }) + @{ Path = $report; Image = $Image.Name; Version = $rows[0].Version; Started = Get-Date })
        $null = Start-RowJob -Job $job -Title "Comparing $($Image.Name) with $($rows[0].Version)" -Grid 'images' -Keys @($Image.Name) -FailedWord 'Compare failed' `
            -Noun 'compare' -Owner $Owner -OnFinished { try { Show-FinishedImageCompares } catch { } }
        $win.Close()
    } })

    $v.BtnLimitSave.Add_Click({ & $safely {
        $keep = 0
        if (-not [int]::TryParse($v.TxtLimit.Text.Trim(), [ref]$keep) -or $keep -lt 0) { & $say 'Type how many earlier versions to keep (0 keeps them all).' 'Warning'; return }
        Set-VersionsToKeep -ContentRoot $ContentRoot -Keep $keep
        # This image now; the others when a capture, update or rollback next replaces them.
        $old = @(if ($keep -gt 0) { Get-ImageVersionsToDelete -ContentRoot $ContentRoot -ImageName $Image.Name -Keep $keep })
        if ($old) {
            $gb = ($old | Measure-Object SizeGB -Sum).Sum
            if (& $ask ("Every image now keeps its newest {0} earlier versions. Delete the {1} older version(s) of {2} now ({3}), freeing {4:N1} GB? Versions answer files use are kept." -f $keep, $old.Count, $Image.Name, ($old.Version -join ', '), $gb)) {
                Remove-ImageVersions -ContentRoot $ContentRoot -ImageName $Image.Name -Version @($old.Version)
                $state.Changed = $true
                & $load
            }
        } else {
            & $say $(if ($keep -eq 0) { 'Every image now keeps all its earlier versions.' } else { "Every image now keeps its newest $keep earlier versions." })
        }
    } })
    $v.BtnClose.Add_Click({ $win.Close() })

    & $safely { & $load }
    [void]$win.ShowDialog()
    $state.Changed
}
