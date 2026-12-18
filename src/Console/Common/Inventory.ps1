# Keep share reads, DISM and pack validation off the WPF dispatcher. Use one
# reader so the image metadata caches survive, and merge overlapping requests.
$script:inventoryCall = $null
$script:inventoryQueue = @{}
$script:inventoryBuilds = @{}
$script:inventoryQuery = {
    param($src, $root, $pages, $builds)
    $ErrorActionPreference = 'Stop'
    if (-not (Get-Module ConsoleData)) { Import-Module (Join-Path $src 'Console/ConsoleData.psm1') -DisableNameChecking }
    if (-not (Get-Module MediaContent)) { Import-Module (Join-Path $src 'MediaContent.psm1') -DisableNameChecking }
    foreach ($key in $builds.Keys) {
        $entry = $builds[$key]
        Set-BuildUpdateResult -Build $key -Update $entry.Update -Problem $entry.Problem
    }
    # Keep parsed answers only until this batch finishes, including on errors.
    $cache = @{}
    try {
        $ready = Test-ContentRoot $root
        foreach ($page in $pages) {
            try {
                $choices = @()
                $rows = @(if ($ready) {
                    switch ($page) {
                        'Answers' {
                            Get-AnswerFileRows -ContentRoot $root -ReadCache $cache
                            $choices = @(Get-MediaAnswerChoices -ContentRoot $root -ReadCache $cache)
                        }
                        'Library' { Get-LibraryRows -ContentRoot $root -ReadCache $cache }
                        'Images' {
                            $usage = Get-ImageUsage -ContentRoot $root -ReadCache $cache
                            foreach ($image in Get-ImageList -ContentRoot $root) {
                                $usedBy = if ($usage.ContainsKey($image.Name)) { $usage[$image.Name] -join ', ' } else { '' }
                                $image | Add-Member -NotePropertyName UsedBy -NotePropertyValue $usedBy -PassThru
                            }
                        }
                    }
                })
                [pscustomobject]@{ Page = $page; Rows = $rows; Choices = $choices }
            } catch { [pscustomobject]@{ Page = $page; Error = $_.Exception.Message } }
        }
    } finally { $cache.Clear() }
}

function Start-InventoryRefresh {
    param([string[]]$Pages, [switch]$OnOpen)
    foreach ($page in $Pages) {
        # Opening a page already being read can reuse that read. An edit
        # always needs a fresh read and invalidates the older result.
        if ($OnOpen -and $page -in $script:inventoryCall.Context.Pages) { continue }
        if ($page -eq 'Answers') { $script:inventoryLoading = $true }
        $script:inventoryQueue[$page] = $true
    }
    if ($script:inventoryCall -or -not $script:inventoryQueue.Count) { return }
    $context = @{ Root = $script:root; Pages = @($script:inventoryQueue.Keys) }
    $script:inventoryQueue.Clear()
    $script:inventoryCall = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'inventory') -TimeoutSeconds 180 -Context $context -Work $script:inventoryQuery -Arguments @($srcDir, $script:root, $context.Pages, $script:inventoryBuilds.Clone()) -Done {
        param($result, $context)
        if ($script:root -ne $context.Root -or $context -ne $script:inventoryCall.Context) { return }
        $script:inventoryCall = $null
        try {
            if (-not $result.Output) { throw "Cannot read the content folder. $($result.Error)" }
            foreach ($data in $result.Output) {
                if ($script:inventoryQueue.ContainsKey($data.Page)) { continue }
                if ($data.Page -eq 'Answers') { $script:inventoryFailed = [bool]$data.Error }
                if ($data.Error) {
                    Clear-InventoryPage $data.Page
                    Show-Error "Could not refresh $($data.Page). $($data.Error)"
                    continue
                }
                switch ($data.Page) {
                    'Images'  { Show-ImageRows $data.Rows }
                    'Answers' { Show-AnswerRows $data.Rows $data.Choices }
                    'Library' { Show-LibraryRows $data.Rows }
                }
            }
            if ($script:selfTest) {
                Write-SelfTestLine "INVENTORY images=$($script:rowsImages.Count) templates=$($script:rowsAnswers.Count) library=$($script:rowsLibrary.Count) at=$($script:startClock.ElapsedMilliseconds)"
            }
        } catch {
            foreach ($page in $context.Pages) { Clear-InventoryPage $page }
            Show-Error "Inventory refresh failed. $($_.Exception.Message)"
        } finally {
            $script:inventoryLoading = $script:inventoryQueue.ContainsKey('Answers')
            Start-InventoryRefresh
            if ($ui.Tabs.SelectedItem -eq $ui.TabMedia) { Update-UsbMode; Update-StaleStickNote }
            if ($ui.Tabs.SelectedItem -eq $ui.TabHome) { Update-Home }
        }
    }
    $script:inventoryBuilds.Clear()
}

function Clear-InventoryPage([string]$Page) {
    switch ($Page) {
        'Images' { $script:rowsImages = @(); $ui.GridImages.ItemsSource = $null }
        'Answers' {
            $script:inventoryFailed = $true
            $script:rowsAnswers = @(); $ui.GridAnswers.ItemsSource = $null; $ui.LstMediaAnswers.ItemsSource = $null
        }
        'Library' { $script:rowsLibrary = @(); $ui.GridLibrary.ItemsSource = $null }
    }
}

function Reset-ConsoleInventory {
    Stop-ConsoleCall $script:inventoryCall
    $script:inventoryCall = $null
    $script:inventoryQueue.Clear()
    foreach ($page in 'Images','Answers','Library') { Clear-InventoryPage $page }
    $script:mediaPacksReady = $false
    if ($ui.LstMediaPacks) { $ui.LstMediaPacks.ItemsSource = $null }
    $script:inventoryLoading = [bool]$script:root
    if ($script:inventoryLoading) { Start-InventoryRefresh -Pages Answers,Images,Library }
}
