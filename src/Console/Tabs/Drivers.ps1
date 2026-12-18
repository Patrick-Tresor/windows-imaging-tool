# Driver library tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

function Update-Drivers {
    Stop-ConsoleCall $script:driverCounts
    $script:driverCounts = $null
    $script:driversEdited = $false
    $script:drivers.Clear()
    if (Test-ContentRoot $script:root) {
        $catalog = Get-DriverCatalog -ContentRoot $script:root
        try { [void](Repair-DriverCatalogModels -ContentRoot $script:root -Catalog $catalog) } catch { Write-ConsoleNote $_ }
        # A pack counted before shows its last count at once (not Checking... each time the tab opens); the count
        # running in the background puts the new one in place.
        if ($script:driverCountRoot -ne $script:root) { $script:driverCountKnown = @{}; $script:driverCountRoot = $script:root }
        $script:driverCountShown = @{}
        foreach ($r in Get-DriverCatalogRows -ContentRoot $script:root -DeferCount -Catalog $catalog) {
            $row = [ImagingTool.DriverRow]::new()
            foreach ($p in 'Maker', 'Model', 'Sku', 'MachineType', 'ModelPattern', 'Path', 'Status') { $row.$p = $r.$p }
            if ($row.Status -eq 'Checking...' -and $script:driverCountKnown.ContainsKey("$($row.Path)")) {
                $row.Status = $script:driverCountKnown["$($row.Path)"]
                $script:driverCountShown[$row] = $row.Status
            }
            $script:drivers.Add($row)
        }
        Start-DriverCounts
    }
    # Packs downloading now show in their rows again (a new row on top for a model not in the library yet).
    Update-DriverDownloadRows
    $script:rowsDrivers = $script:drivers
    Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers
    Show-DriverPackUpdates   # after the download rows: a pack downloading now is not offered again
    Update-MediaPacks
}

function Start-DriverCounts {
    # Keep the editable rows in place. A completed scan may only fill an unchanged placeholder.
    $script:driverCounts = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'driverCounts') -Context $script:root -TimeoutSeconds 120 -Arguments @($script:consoleDir, $script:root) -Work {
        param($dir, $root)
        if (-not (Get-Module ConsoleData)) { Import-Module (Join-Path $dir 'ConsoleData.psm1') -DisableNameChecking -ErrorAction Stop }
        if (-not (Get-Module DriverReport)) { Import-Module (Join-Path $dir 'DriverReport.psm1') -DisableNameChecking -ErrorAction Stop }
        $unknown = @(try { Get-UnknownModels -ContentRoot $root } catch { Write-ConsoleNote $_ })
        [pscustomobject]@{ Rows = @(Get-DriverCatalogRows -ContentRoot $root); Unknown = $unknown }
    } -Done {
        param($result, $root)
        $script:driverCounts = $null
        if ($root -ne $script:root) { return }
        $byPath = @{}
        $data = $result.Output | Select-Object -Last 1
        foreach ($r in $data.Rows) { if ($r.Path) { $byPath[$r.Path] = $r.Status } }
        if ($data -and -not $result.Error) { $script:driverCountKnown = $byPath }
        foreach ($row in $script:drivers) {
            # A row still waiting, or still showing the last count (or the newer pack note put over it).
            $shown = $script:driverCountShown -and $script:driverCountShown.ContainsKey($row) -and -not $row.DownloadJob -and
                ($row.Status -eq $script:driverCountShown[$row] -or "$($row.Status)" -like 'Newer pack*')
            if (($row.Status -ne 'Checking...' -and -not $shown) -or $row.Busy -or ($shown -and ($result.Error -or -not $data))) { continue }
            $row.Status = if ($row.Path -and $byPath[$row.Path]) { $byPath[$row.Path] } else { 'Check failed' }
            if ($result.Error) { $row.StatusTip = $result.Error }
        }
        if ($data.Unknown) {
            Add-UnknownModelRows $data.Unknown
            Update-DriverDownloadRows
            if ($ui.TxtFilterDrivers.Text) { Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers }
        }
        Show-DriverPackUpdates
        if ($data -and -not $result.Error) { Start-DriverUpdateCheck -Rows $data.Rows -Unknown $data.Unknown }
        if ($ui.Tabs.SelectedItem -eq $ui.TabHome) { Update-Home }
    }
}

function Add-UnknownModelRows([object[]]$Unknown) {
    # One row per model deployed (or checking in through the agent) without its driver pack: Status "Not in library".
    # Not saved in the catalog (IsDownloadEntry); the background check finds each one's pack and downloads it once a
    # day at most (Start-MissingDriverDownloads), then the library refresh shows the real row. Right-click:
    # No pack needed, for a model that deploys fine with Windows inbox drivers.
    $downloads = @($script:drivers | Where-Object { $_.DownloadJob })
    foreach ($m in @($unknown | Where-Object { "$($_.Drivers)" -ne 'Folder missing' })) {
        $row = New-Object ImagingTool.DriverRow
        $row.Maker = "$($m.Maker)"; $row.Model = "$($m.Model)"; $row.Sku = "$($m.Sku)"; $row.MachineType = "$($m.MachineType)"
        $row.Status = "Not in library ($($m.PCs) PC$(if ($m.PCs -ne 1) { 's' }))"
        $row.StatusTip = "Deployed without its driver pack ($($m.Drivers)): $($m.Computers). The console looks for its pack at the maker and downloads it by itself. Right-click: No pack needed, when Windows inbox drivers are enough."
        $row.IsDownloadEntry = $true
        $row.UnknownModel = $m
        # Jobs can acquire a progress row while the worker reads check-ins.
        # Keep the existing progress rather than duplicating a model.
        $active = $false
        foreach ($item in $downloads) {
            if (Test-DriverRowForPack -Row $row -Pack $item.DownloadJob.Packs[$item.DownloadIndex]) {
                $active = $true
                break
            }
        }
        if ($active) { continue }
        $script:drivers.Insert(0, $row)
    }
}

function Set-UnknownRowsInbox {
    # Right-click a "Not in library" row: No pack needed. The model deploys with Windows inbox drivers, without a warning.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridDrivers.SelectedItems | Where-Object { $_ -is [ImagingTool.DriverRow] -and $_.UnknownModel })
    if (-not $rows) { return }
    if (-not (Confirm-Action ("Deploy these with Windows inbox drivers only, without a warning?`n`n" + (($rows | ForEach-Object { "$($_.Maker) $($_.Model)" }) -join "`n")))) { return }
    foreach ($r in $rows) { Set-UnknownModelInbox -ContentRoot $script:root -Model $r.UnknownModel }
    Update-Drivers
}

function Remove-DriverRow {
    $row = $ui.GridDrivers.SelectedItem
    if ($row -isnot [ImagingTool.DriverRow]) { return }
    # A download's row: the failed download's message goes (a running one stays); the catalog entry is not touched.
    if ($row.DownloadJob) {
        if ($row.Busy) { Show-Error "$($row.Maker) $($row.Model) is still downloading. It can be removed once it ends." }
        else { [void](Clear-RowJobMessage -Grid 'drivers' -Row $row) }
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
}

# Right-click a column header to show or hide columns; Model pattern starts hidden.
Add-ColumnChooser -DataGrid $ui.GridDrivers -Key 'drivers' -DefaultHidden 'Model pattern'
# Typed in the grid: opening the tab again does not reload (and lose) a row still being edited.
$ui.GridDrivers.Add_CellEditEnding({ $script:driversEdited = $true })
# A finished row edit (Enter, or another row clicked) is saved at once, after the grid has put it in the row.
$ui.GridDrivers.Add_RowEditEnding({
    param($eventSource, $e)
    if ($e.EditAction -ne 'Commit') { return }
    [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{ Invoke-Safely { Save-DriverLibrary } })
})
# A row still being typed in when the console closes is kept too.
$window.Add_Closing({
    if (-not $script:driversEdited) { return }
    try { [void]$ui.GridDrivers.CommitEdit('Row', $true); Save-DriverLibrary } catch { Write-ConsoleNote $_ }
})
# Newer driver packs: each time the Driver Library opens, the Dell, HP and Lenovo catalogs (read from the cache,
# downloaded at most once a day) are checked in the background for packs newer than the downloaded ones in the
# library. Their rows say "Newer pack: A12, 2026-11-02"; the tinted bar's Update downloads them.
# The same check finds the pack of every row whose folder is missing or empty and downloads it by itself, each pack
# at most once a day (when the files are missing, look online and download them).
$script:driverUpdates = @{}
$script:driverUpdateCheck = $null
$script:driverUpdateRoot = ''

function Start-DriverUpdateCheck([object[]]$Rows, [object[]]$Unknown) {
    if ($script:driverUpdateRoot -ne $script:root) {
        Stop-ConsoleCall $script:driverUpdateCheck
        $script:driverUpdateCheck = $null
        $script:driverUpdateRoot = $script:root
        $script:driverUpdates = @{}
    }
    if ($script:driverUpdateCheck) { return }
    $argsForCheck = @((Join-Path $script:consoleDir 'DriverPacks.psm1'), (Join-Path $script:consoleDir 'DriverReport.psm1'), $script:root, $Rows, $Unknown)
    # A runspace kept between checks (Get-ConsoleRunspace): its modules are imported once.
    $script:driverUpdateCheck = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'driverUpdates') -Context $script:root -TimeoutSeconds 180 -Arguments $argsForCheck -Work {
        param($Module, $Report, $Root, $rows, $unknown)
        if (-not (Get-Module DriverPacks)) { Import-Module $Module -DisableNameChecking -ErrorAction Stop }
        if (-not (Get-Module DriverReport)) { Import-Module $Report -DisableNameChecking -ErrorAction Stop }
        $u = Get-DriverPackUpdates -ContentRoot $Root
        $missing = try { Get-MissingDriverPacks -ContentRoot $Root -Rows $rows -UnknownModels $unknown } catch { [pscustomobject]@{ Packs = @(); NotFound = @(); Errors = @("$($_.Exception.Message)") } }
        [pscustomobject]@{ Updates = @($u.Updates); Missing = $missing }
    } -Done { param($result, $root) Complete-DriverUpdateCheck $result $root }
}

function Complete-DriverUpdateCheck($Result, [string]$Root) {
    $script:driverUpdateCheck = $null
    if ($Root -ne $script:root) { return }
    $r = $Result.Output | Select-Object -Last 1
    if (-not $r -or $Result.Error) { return }
    $found = @{}
    foreach ($u in @($r.Updates)) { $found["$($u.Path)"] = $u }
    $script:driverUpdates = $found
    Show-DriverPackUpdates
    if (Start-MissingDriverDownloads -Missing $r.Missing) { return }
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
    # Above the library: which packs have a newer version, and an Update button for them all.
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
        $row.StatusTip = "$($row.Status) in the library ($($u.Have.version), $($u.Have.released)). $($u.Pack.Maker) has a newer pack: $($u.Pack.Version), $($u.Pack.Released), $($u.Pack.SizeMB) MB.`nClick Update in the bar above the library."
        $row.Status = Format-DriverPackUpdate $u
    }
}

# Right-click a row: No pack needed (a Not in library row), Remove row (also the Delete key), and for a
# download What happened, Clear the message (as on the Images and Computers tabs).
Add-RowJobMenu -DataGrid $ui.GridDrivers -Grid 'drivers' -Items @(
    @{ Header = 'No pack needed'; Click = { Set-UnknownRowsInbox }; When = { param($row) [bool]($row -and $row.UnknownModel -and -not $row.DownloadJob) }
       ToolTip = 'For a model that deploys fine with Windows inbox drivers (a VM, say): a catalog entry with no folder, so it is not looked for any more and deploys without a warning.' }
    @{ Header = 'Remove row'; Click = { Remove-DriverRow } })
Add-RowDeleteKey -DataGrid $ui.GridDrivers -Action { Remove-DriverRow }

$ui.BtnDriverImport.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    # Add a pack...: one from Dell, HP or Lenovo (downloaded, its row shows the progress) or one you have (imported).
    $pick = Show-DriverImportDialog -Owner $window -ContentRoot $script:root
    if (-not $pick) { return }
    if ($pick.Kind -eq 'Online') {
        $p = $pick.Pack
        if ($p.Installed -like 'Yes*' -and -not (Confirm-Action "$($p.Maker) $($p.Model) $($p.Version) is already in the library. Download it again?")) { return }
        Start-DriverPackDownload -Packs @($p) -ContentRoot $script:root -SrcDir $srcDir -Owner $window

        return
    }
    $maker = $pick.Maker; $model = $pick.Model
    $window.Cursor = 'Wait'

    try {
        # The SKUs / machine types come from the maker's catalog; without them the pack matches by model name.
        $ids = Find-DriverPackIds -Maker $maker -Model $model
        $result = Import-DriverPack -ContentRoot $script:root -Source $pick.Source -Maker $maker -Model $model `
            -Sku "$($ids.Sku)" -MachineType "$($ids.MachineType)"
    } finally { $window.Cursor = $null }
    Update-Drivers
    if ($result.InfCount -eq 0) { Show-Error 'No .inf files were found after import. The pack may need extracting first.' }
} })

# The search box: narrows the grid as you type (the full list stays in $script:rowsDrivers); Esc clears it, as on every tab.
$ui.TxtFilterDrivers.Add_TextChanged({
    Request-ListFilter $ui.TxtFilterDrivers $script:rowsDrivers.Count { Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers }
})
Add-FilterBoxEscape $ui.TxtFilterDrivers
