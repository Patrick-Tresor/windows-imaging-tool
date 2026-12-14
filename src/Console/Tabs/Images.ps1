# Images tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Images {
    if (-not (Test-ContentRoot $script:root)) { $script:rowsImages = @(); $ui.GridImages.ItemsSource = $null; return }
    $usage = Get-ImageUsage -ContentRoot $script:root
    $script:rowsImages = @(Get-ImageList -ContentRoot $script:root | ForEach-Object {
        $_ | Add-Member -NotePropertyName UsedBy -NotePropertyValue ($(if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' })) -PassThru
    })
    $ui.GridImages.ItemsSource = $script:rowsImages
    # A capture, update or rollback running now shows in its image's Status (a captured image not here yet: a row on top).
    Update-ImageRowJobs
}

$ui.BtnCapture.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    if (Show-CaptureWizard -Owner $window -ContentRoot $script:root -SrcDir $srcDir) {
        Update-ImageRowJobs
        Set-Status 'Capture started. It shows on top of the Images list; the list refreshes when it finishes.'
    }
} })
function Get-SelectedImage([switch]$AllowLocked) {
    # The image picked in the list, or $null (none selected; a running job or lock is told in a message box).
    # -AllowLocked: Versions opens while another console changes the image (to look); a rollback or delete it starts
    # there takes the lock itself and is refused if it is still held.
    $image = $ui.GridImages.SelectedItem
    if (-not $image) { Set-Status 'Select an image first.'; return }
    if (-not (Test-ImageActionReady $image)) { Show-Error "Wait for the job on $($image.Name) to finish before starting another."; return }
    # Another console (or a job of this one) is changing it now: Images\<name>.lock (ImageVersions.psm1, Lock-Image).
    $lock = try { Get-ImageLock -ImagePath (Join-Path $script:root "Images\$($image.Name)") } catch { $null }
    if ($lock -and -not $lock.Stale -and -not $AllowLocked) { Show-Error "$($image.Name) is being changed: $($lock.Text). Wait for it to finish, or right-click it > Remove lock if that job no longer runs."; return }
    $image
}
function Show-ImageVersions {
    if (-not (Test-RootReady)) { return }
    $image = Get-SelectedImage -AllowLocked
    if (-not $image) { return }
    if (Show-ImageVersionsDialog -Owner $window -ContentRoot $script:root -SrcDir $srcDir -Image $image) {
        Update-Images; Update-Answers
        Set-Status "Versions of $($image.Name) changed. A rollback shows in the image's Status; the list refreshes when it ends."
    }
}
function Start-ImageUpdate {
    if (-not (Test-RootReady)) { return }
    $image = Get-SelectedImage
    if (-not $image) { return }
    if (Show-UpdateImageDialog -Owner $window -ContentRoot $script:root -SrcDir $srcDir -Image $image) {
        Set-Status "Updating $($image.Name). Its Status on the Images tab shows each step; right-click it for the log."
    }
}
function Remove-SelectedImageLock {
    # A lock left by a console that crashed or was closed mid-job (Images\<name>.lock): removed after the operator
    # confirms that job no longer runs. Otherwise it would block the image for 24 hours (Get-ImageLock).
    $image = $ui.GridImages.SelectedItem
    if (-not $image -or -not (Test-RootReady)) { return }
    $path = [IO.Path]::Combine($script:root, 'Images', "$($image.Name)")
    $lock = try { Get-ImageLock -ImagePath $path } catch { $null }
    if (-not $lock) { Set-Status "$($image.Name) is not locked."; Update-Images; return }
    $text = "Remove the lock on $($image.Name)?`n`n$($lock.Text)`n`nOnly do this if that job no longer runs (its console was closed or crashed). Two jobs changing the same image at once can damage it."
    if (-not (Confirm-Action $text)) { return }
    if (Remove-ImageLock -ImagePath $path -Token $lock.Token) { Set-Status "Lock on $($image.Name) removed." }
    else { Set-Status "The lock on $($image.Name) changed meanwhile (another job took it): not removed." }
    Update-Images
}
# Right-click an image: Update image, Versions, then What happened of what runs on it (else its newest capture or
# update log) and Clear the message. No buttons for them under the list. Double-click opens Versions.
$imageReady = { param($row) Test-ImageActionReady $row }
Add-RowJobMenu -DataGrid $ui.GridImages -Grid 'images' -FallbackLog {
    param($row)
    if (-not (Test-ContentRoot $script:root)) { return $null }
    Get-ImageLogPath -ContentRoot $script:root -ImageName ([IO.Path]::GetFileNameWithoutExtension("$($row.Name)"))
} -Items @(
    @{ Header = 'Update image...'; Click = { Start-ImageUpdate }; When = $imageReady }
    @{ Header = 'Versions...'; Click = { Show-ImageVersions }; When = $imageReady }
    # Only for a lock this console's own jobs don't hold (their row is busy then).
    @{ Header = 'Remove lock...'; Click = { Remove-SelectedImageLock }; When = { param($row) [bool]"$($row.LockText)" -and (Test-ImageActionReady $row) } }
)
# Right-click a column header to show or hide columns; Editions starts hidden (Updated stays: it turns orange when
# the image is over 45 days behind). The choice is kept by header, so the shorter headers (2026-12-14) start again
# from the default under a new key.
Add-ColumnChooser -DataGrid $ui.GridImages -Key 'imageList' -DefaultHidden 'Editions'
$ui.GridImages.Add_MouseDoubleClick({
    param($sender, $e)
    if ($e.OriginalSource -is [Windows.DependencyObject] -and [Windows.Controls.ItemsControl]::ContainerFromElement($sender, $e.OriginalSource) -is [Windows.Controls.DataGridRow]) {
        Invoke-Safely { Show-ImageVersions }
    }
})
# The table shares its menu with card buttons. Release their placement when returning to a table row.
$ui.GridImages.ContextMenu.Add_Closed({
    param($sender)
    $sender.ClearValue([Windows.Controls.ContextMenu]::PlacementTargetProperty)
    $sender.ClearValue([Windows.Controls.ContextMenu]::PlacementProperty)
})
$ui.GridImages.Add_IsVisibleChanged({
    param($sender)
    if ($sender.IsVisible) { $sender.Items.Refresh() }
})

# The image cards (round 4 "top menu" layout, 2026-12-12): each card's buttons act on its image, right-click opens the
# image's menu, double-click opens Versions. The cards show GridImages' rows and share its selection.
function Open-ImageMenu($Target) {
    $m = $ui.GridImages.ContextMenu
    if (-not $m) { return }
    $m.PlacementTarget = $Target; $m.Placement = 'Bottom'; $m.IsOpen = $true
}
$ui.LstImageCards.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($sender, $e)
    $btn = $e.OriginalSource
    if (-not ($btn -is [Windows.Controls.Button]) -or -not $btn.DataContext) { return }
    $e.Handled = $true
    Invoke-Safely {
        $ui.GridImages.SelectedItem = $btn.DataContext
        switch ("$($btn.Tag)") {
            'update' { Start-ImageUpdate }
            'versions' { Show-ImageVersions }
            'more' { Open-ImageMenu $btn }
            'details' {
                foreach ($state in Get-RowJobsOn -Grid images -Row $btn.DataContext) {
                    Invoke-ProgressJobButton -Ctx $state.Job -Action 'log'
                }
            }
        }
    }
})
$ui.LstImageCards.Add_PreviewMouseRightButtonUp({
    param($sender, $e)
    $item = [Windows.Controls.ItemsControl]::ContainerFromElement($ui.LstImageCards, $e.OriginalSource)
    if (-not $item) { return }
    $e.Handled = $true
    Invoke-Safely { $ui.GridImages.SelectedItem = $item.DataContext; Open-ImageMenu $item }
})
$ui.LstImageCards.Add_MouseDoubleClick({
    param($sender, $e)
    $node = $e.OriginalSource
    while ($node -is [Windows.Media.Visual] -and $node -isnot [Windows.Controls.ListBoxItem]) {
        if ($node -is [Windows.Controls.Button]) { return }
        $node = [Windows.Media.VisualTreeHelper]::GetParent($node)
    }
    if ($node -is [Windows.Controls.ListBoxItem]) {
        Invoke-Safely { $ui.GridImages.SelectedItem = $node.DataContext; Show-ImageVersions }
    }
})
# "No images yet" while the list is empty.
[ComponentModel.DependencyPropertyDescriptor]::FromProperty([Windows.Controls.ItemsControl]::ItemsSourceProperty, [Windows.Controls.ListBox]).AddValueChanged($ui.LstImageCards, {
    $src = $ui.LstImageCards.ItemsSource
    $ui.TxtImagesNone.Visibility = if ($src -and @($src).Count) { 'Collapsed' } else { 'Visible' }
})
