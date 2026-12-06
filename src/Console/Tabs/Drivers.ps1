# Driver library tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

# Find a model online: type the PC model, pick the pack, download it (the progress shows in the pack's library row).
$script:driverFound = @()
function Find-DriverPackOnline {
    $query = $ui.TxtDriverFind.Text.Trim()
    if (-not $query) { Set-Status 'Type the PC model to find, for example Latitude 5521.'; return }
    $ui.CmbDriverFound.Items.Clear(); $ui.CmbDriverFound.IsEnabled = $false; $ui.BtnDriverFoundDownload.IsEnabled = $false
    Set-Status "Searching the Dell, HP and Lenovo catalogs for $query..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    $window.Dispatcher.Invoke([action]{}, 'Background')   # let the status paint before the catalogs download
    try { $r = Find-VendorDriverPackOnline -Query $query -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root }) }
    finally { $window.Cursor = $null }
    $script:driverFound = @($r.Packs | Select-Object -First 50)
    foreach ($p in $script:driverFound) { [void]$ui.CmbDriverFound.Items.Add((Format-VendorDriverPack $p)) }
    $err = if ($r.Errors) { " $(@($r.Errors)[0])" } else { '' }
    if (-not $script:driverFound.Count) { Set-Status "No driver pack found for $query. Try fewer words or the SKU.$err"; return }
    $ui.CmbDriverFound.SelectedIndex = 0; $ui.CmbDriverFound.IsEnabled = $true; $ui.BtnDriverFoundDownload.IsEnabled = $true
    $ui.CmbDriverFound.IsDropDownOpen = $script:driverFound.Count -gt 1
    $more = if (@($r.Packs).Count -gt 50) { ' (first 50 shown, type more of the name)' } else { '' }
    Set-Status "$($script:driverFound.Count) found for $query$more. Pick one and click Download.$err"
}
$ui.BtnDriverFind.Add_Click({ Invoke-Safely { Find-DriverPackOnline } })
$ui.TxtDriverFind.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq [Windows.Input.Key]::Return) { $e.Handled = $true; Invoke-Safely { Find-DriverPackOnline } } })
$ui.BtnDriverFoundDownload.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $i = $ui.CmbDriverFound.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:driverFound.Count) { return }
    $p = $script:driverFound[$i]
    if ($p.Installed -like 'Yes*' -and -not (Confirm-Action "$($p.Maker) $($p.Model) $($p.Version) is already in the library. Download it again?")) { return }
    Start-DriverPackDownload -Packs @($p) -ContentRoot $script:root -SrcDir $srcDir -Owner $window
    Set-Status "Downloading the $(Format-DriverPackName $p) driver pack ($($p.SizeMB) MB). Its row in the library shows the progress."
} })

function Show-DriverPacksFound([object[]]$Packs) {
    # Puts packs in the Find a model online box, the first one picked, ready for Download.
    $ui.CmbDriverFound.Items.Clear()
    $script:driverFound = @($Packs)
    foreach ($p in $script:driverFound) { [void]$ui.CmbDriverFound.Items.Add((Format-VendorDriverPack $p)) }
    $ui.CmbDriverFound.SelectedIndex = 0; $ui.CmbDriverFound.IsEnabled = $true; $ui.BtnDriverFoundDownload.IsEnabled = $true
}
function Remove-DriverRow {
    $row = $ui.GridDrivers.SelectedItem
    if ($row -isnot [ImagingTool.DriverRow]) { return }
    # A download's row: the failed download's message goes (a running one stays); the catalog entry is not touched.
    if ($row.DownloadJob) {
        if ($row.Busy) { Set-Status "$($row.Maker) $($row.Model) is still downloading. It can be removed once it ends." }
        elseif (Clear-RowJobMessage -Grid 'drivers' -Row $row) { Set-Status "Removed the failed download of $($row.Maker) $($row.Model)." }
        return
    }
    if (Confirm-Action "Remove the catalog entry for $($row.Maker) $(@($row.Model, $row.Sku, $row.MachineType, $row.ModelPattern) -ne '' | Select-Object -First 1)? The driver files stay on disk.") {
        [void]$script:drivers.Remove($row)
        Save-DriverLibrary
    }
}

function Save-DriverLibrary {
    # The library saves itself after each row edit and each removal: there is no Save button to forget.
    if (-not (Test-ContentRoot $script:root)) { return }
    # Rows that only show a download are not in the catalog yet: the download adds them when it is done.
    Save-DriverCatalog -ContentRoot $script:root -Rows @($script:drivers | Where-Object { -not $_.IsDownloadEntry -and ($_.Maker -or $_.Model -or $_.Sku -or $_.MachineType -or $_.ModelPattern -or $_.Path) })
    $script:driversEdited = $false
    Set-Status "Driver library saved ($(@($script:drivers | Where-Object { -not $_.IsDownloadEntry }).Count) entries)"
}

# Typed in the grid: opening the tab again does not reload (and lose) a row still being edited.
$ui.GridDrivers.Add_CellEditEnding({ $script:driversEdited = $true })
# A finished row edit (Enter, or another row clicked) is saved at once, after the grid has put it in the row.
$ui.GridDrivers.Add_RowEditEnding({
    param($sender, $e)
    if ($e.EditAction -ne 'Commit') { return }
    [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{ Invoke-Safely { Save-DriverLibrary } })
})
# A row still being typed in when the console closes is kept too.
$window.Add_Closing({
    if (-not $script:driversEdited) { return }
    try { [void]$ui.GridDrivers.CommitEdit('Row', $true); Save-DriverLibrary } catch { }
})
# Newer driver packs: each time the Driver Library opens, the Dell, HP and Lenovo catalogs (read from the cache,
# downloaded at most once a day) are checked in the background for packs newer than the downloaded ones in the
# library. Their rows say "Newer pack: A12, 2026-11-02"; right-click > Download the newer pack (Patrick, 2026-11-30).
# The same check finds the pack of every row whose folder is missing or empty and downloads it by itself, each pack
# at most once a day (Patrick, 2026-12-05: when the files are missing, look online and download them).
$script:driverUpdates = @{}
$script:driverUpdateCheck = $null
$script:driverUpdateTimer = [Windows.Threading.DispatcherTimer]::new()
$script:driverUpdateTimer.Interval = [timespan]::FromMilliseconds(500)
$script:driverUpdateTimer.Add_Tick({ try { Complete-DriverUpdateCheck } catch { $script:driverUpdateTimer.Stop(); $script:driverUpdateCheck = $null } })

function Start-DriverUpdateCheck {
    if ($script:driverUpdateCheck -or -not (Test-ContentRoot $script:root)) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Report, $Root)
        Import-Module $Module -Force
        Import-Module $Report -Force
        $u = Get-DriverPackUpdates -ContentRoot $Root
        $unknown = @(try { Get-UnknownModels -ContentRoot $Root } catch { })
        $missing = try { Get-MissingDriverPacks -ContentRoot $Root -UnknownModels $unknown } catch { [pscustomobject]@{ Packs = @(); NotFound = @(); Errors = @("$($_.Exception.Message)") } }
        [pscustomobject]@{ Updates = @($u.Updates); Errors = @($u.Errors); Missing = $missing }
    }).AddArgument((Join-Path $script:consoleDir 'DriverPacks.psm1')).AddArgument((Join-Path $script:consoleDir 'DriverReport.psm1')).AddArgument($script:root)
    $script:driverUpdateCheck = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Root = $script:root }
    $script:driverUpdateTimer.Start()
}

function Complete-DriverUpdateCheck {
    $c = $script:driverUpdateCheck
    if (-not $c) { $script:driverUpdateTimer.Stop(); return }
    if (-not $c.Handle.IsCompleted) { return }
    $script:driverUpdateTimer.Stop()
    $script:driverUpdateCheck = $null
    try {
        $r = @($c.PS.EndInvoke($c.Handle))[0]
        if (-not $r -or $c.Root -ne $script:root) { return }
        $found = @{}
        foreach ($u in @($r.Updates)) { $found["$($u.Path)"] = $u }
        $script:driverUpdates = $found
    } catch { return } finally { try { $c.PS.Dispose() } catch { } }
    Show-DriverPackUpdates
    if (Start-MissingDriverDownloads -Missing $r.Missing) { return }
    if ($script:driverUpdates.Count -and $ui.Tabs.SelectedItem -eq $ui.TabDrivers) {
        Set-Status "$($script:driverUpdates.Count) driver pack(s) have a newer version from their maker. Click Update above the library."
    }
}

function Start-MissingDriverDownloads {
    # Downloads the packs of the library rows whose folder is missing or empty (Get-MissingDriverPacks): their rows
    # show the download like any other. Skips a pack already downloading, and one started in the last day
    # (Select-AutoDownloadPacks), so a failed one is not retried on every refresh. True when downloads started.
    param($Missing)
    if (-not $Missing -or -not (Test-ContentRoot $script:root)) { return $false }
    foreach ($m in @($Missing.NotFound)) {
        $row = @($script:drivers | Where-Object { -not $_.DownloadJob -and $(if ($m.Path) { $_.Path -eq $m.Path } else { $_.UnknownModel -and $_.Maker -eq $m.Maker -and $_.Model -eq $m.Model }) })[0]
        if ($row) { $row.StatusTip = "$($row.Status): $($m.PackText). Import the pack by hand (Import...)." }
    }
    $busy = @($script:WindowlessJobs | Where-Object { $_.Packs -and -not ($_.View -and $_.View.Finished) } | ForEach-Object { @($_.Packs) } | ForEach-Object { "$($_.Url)" })
    $packs = @(Select-AutoDownloadPacks -Packs @(@($Missing.Packs | ForEach-Object { $_ }) | Where-Object { "$($_.Url)" -notin $busy }))
    if (-not $packs) { return $false }
    Start-DriverPackDownload -Packs $packs -ContentRoot $script:root -SrcDir $srcDir -Owner $window | Out-Null
    $names = (@($packs | ForEach-Object { Format-DriverPackName $_ }) -join ', ')
    Set-Status "Driver files missing: downloading $(if ($packs.Count -eq 1) { 'the pack' } else { "$($packs.Count) packs" }) from the maker by itself ($names). The rows show the progress."
    $true
}

function Get-PendingDriverUpdates {
    # The newer packs not already downloading, one per library folder.
    @(foreach ($k in @($script:driverUpdates.Keys)) {
        $u = $script:driverUpdates[$k]
        $row = @($script:drivers | Where-Object { "$($_.Path)" -eq $k })[0]
        if ($u -and -not ($row -and $row.DownloadJob)) { $u }
    })
}

function Show-DriverUpdateBanner {
    # Above the library: which packs have a newer version, and an Update button for them all (Patrick, 2026-12-05).
    $pending = @(Get-PendingDriverUpdates)
    if (-not $pending) { $ui.BdrDriverUpdates.Visibility = 'Collapsed'; return }
    $names = @($pending | ForEach-Object { "$(Format-DriverPackName $_.Pack) ($(@($_.Pack.Version, $_.Pack.Released | Where-Object { $_ }) -join ', '))" })
    $ui.TxtDriverUpdates.Text = $(if ($pending.Count -eq 1) { "A newer driver pack is available: $($names[0])." } else { "$($pending.Count) newer driver packs are available: $($names -join '; ')." }) + ' Click Update to download.'
    $ui.BtnDriverUpdateAll.Content = if ($pending.Count -eq 1) { 'Update' } else { "Update all ($($pending.Count))" }
    $ui.BdrDriverUpdates.Visibility = 'Visible'
}

function Start-AllDriverPackUpdates {
    $pending = @(Get-PendingDriverUpdates)
    if (-not $pending -or -not (Test-RootReady)) { return }
    Start-DriverPackDownload -Packs @($pending | ForEach-Object { $_.Pack }) -ContentRoot $script:root -SrcDir $srcDir -Owner $window | Out-Null
    foreach ($u in $pending) { $script:driverUpdates.Remove("$($u.Path)") }
    Show-DriverUpdateBanner
    Set-Status "Downloading $($pending.Count) newer driver pack(s). Their rows show the progress; the old drivers stay until the new ones are extracted."
}
$ui.BtnDriverUpdateAll.Add_Click({ Invoke-Safely { Start-AllDriverPackUpdates } })

function Show-DriverPackUpdates {
    # The rows whose pack has a newer version say so in Status (the drivers count goes to the tooltip), and the
    # banner above the library lists them with an Update button.
    Show-DriverUpdateBanner
    foreach ($row in @($script:drivers)) {
        if ($row.DownloadJob -or -not $row.Path) { continue }
        $u = $script:driverUpdates["$($row.Path)"]
        if (-not $u) { continue }
        if ("$($row.Status)" -like 'Newer pack*') { continue }
        $row.StatusTip = "$($row.Status) in the library ($($u.Have.version), $($u.Have.released)). $($u.Pack.Maker) has a newer pack: $($u.Pack.Version), $($u.Pack.Released), $($u.Pack.SizeMB) MB.`nRight-click the row: Download the newer pack."
        $row.Status = Format-DriverPackUpdate $u
    }
}

function Start-DriverPackUpdate {
    $u = $script:driverUpdates["$($ui.GridDrivers.SelectedItem.Path)"]
    if (-not $u -or -not (Test-RootReady)) { return }
    $p = $u.Pack
    Start-DriverPackDownload -Packs @($p) -ContentRoot $script:root -SrcDir $srcDir -Owner $window
    $script:driverUpdates.Remove("$($u.Path)")
    Show-DriverUpdateBanner
    Set-Status "Downloading the newer $(Format-DriverPackName $p) driver pack ($($p.SizeMB) MB). Its row shows the progress; the old drivers stay until the new ones are extracted."
}

# Right-click a row: Download the newer pack (when there is one), Remove row (also the Delete key), and for a
# download Open the log, Clear the message (as on the Images and Computers tabs).
Add-RowJobMenu -DataGrid $ui.GridDrivers -Grid 'drivers' -Items @(
    @{ Header = 'Download the newer pack'; Click = { Start-DriverPackUpdate }
       When = { param($row) [bool]($row -and $row.Path -and $script:driverUpdates.ContainsKey("$($row.Path)") -and -not $row.DownloadJob) } }
    @{ Header = 'No pack needed'; Click = { Set-UnknownRowsInbox }; When = { param($row) [bool]($row -and $row.UnknownModel -and -not $row.DownloadJob) }
       ToolTip = 'For a model that deploys fine with Windows inbox drivers (a VM, say): a catalog entry with no folder, so it is not looked for any more and deploys without a warning.' }
    @{ Header = 'Remove row'; Click = { Remove-DriverRow } })
Add-RowDeleteKey -DataGrid $ui.GridDrivers -Action { Remove-DriverRow }

$ui.BtnDriverImport.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $pick = Show-DriverImportDialog -Owner $window
    if (-not $pick) { return }
    $maker = $pick.Maker; $model = $pick.Model
    $window.Cursor = 'Wait'
    Set-Status "Importing $maker $model..."
    try {
        # The SKUs / machine types come from the maker's catalog; without them the pack matches by model name.
        $ids = Find-DriverPackIds -Maker $maker -Model $model
        $result = Import-DriverPack -ContentRoot $script:root -Source $pick.Source -Maker $maker -Model $model `
            -Sku "$($ids.Sku)" -MachineType "$($ids.MachineType)"
    } finally { $window.Cursor = $null }
    Update-Drivers
    $idText = (@($ids.Sku, $ids.MachineType) | Where-Object { $_ }) -join ', '
    Set-Status ("Imported $($result.InfCount) drivers to Drivers\$($result.Path)" +
        $(if ($idText) { " (matches $idText)" } else { ' (not in the maker''s catalog: matches by model name)' }))
    if ($result.InfCount -eq 0) { Show-Error 'No .inf files were found after import. The pack may need extracting first.' }
} })
