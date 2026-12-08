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
    if ($image.PSObject.Properties['IsJobEntry'] -and $image.IsJobEntry) { Set-Status "$($image.Name) is still being captured."; return }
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
# Right-click an image: Update image, Versions, then Open the log of what runs on it (else its newest capture or
# update log) and Clear the message. No buttons for them under the list. Double-click opens Versions.
$imageReady = { param($row) [bool]($row -and -not ($row.PSObject.Properties['IsJobEntry'] -and $row.IsJobEntry)) }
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
$ui.GridImages.Add_MouseDoubleClick({ Invoke-Safely { if ($ui.GridImages.SelectedItem) { Show-ImageVersions } } })
