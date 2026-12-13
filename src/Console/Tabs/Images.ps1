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
function Get-SelectedImage {
    # The image picked in the list, or $null with the reason in the status bar (still capturing, none selected).
    $image = $ui.GridImages.SelectedItem
    if (-not $image) { Set-Status 'Select an image first.'; return }
    if (-not (Test-ImageActionReady $image)) { Show-Error "Wait for the job on $($image.Name) to finish before starting another."; return }
    # Another console (or a job of this one) is changing it now: Images\<name>.lock (ImageVersions.psm1, Lock-Image).
    $lock = try { Get-ImageLock -ImagePath (Join-Path $script:root "Images\$($image.Name)") } catch { $null }
    if ($lock -and -not $lock.Stale) { Show-Error "$($image.Name) is being changed: $($lock.Text). Wait for it to finish."; return }
    $image
}
function Show-ImageVersions {
    if (-not (Test-RootReady)) { return }
    $image = Get-SelectedImage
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
)
# Right-click a column header to show or hide columns; Editions starts hidden (Last updated stays: it turns
# orange when the image is over 45 days behind).
Add-ColumnChooser -DataGrid $ui.GridImages -Key 'images' -DefaultHidden 'Editions (index: name)'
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
