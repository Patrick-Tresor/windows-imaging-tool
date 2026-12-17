# Home tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the other
# tabs, so it uses $ui, $window, $script:root and their functions. It reads only the rows the other pages already
# loaded (images, answer files, library, driver library, dashboard, plugged-in sticks): nothing here touches the disk
# or the network by itself, so the page opens at once.

function New-HomeCheck([string]$Item, [string]$Detail, [string]$Tone, [string]$Action, [string]$Go) {
    [pscustomobject]@{ Item = $Item; Detail = $Detail; Tone = $Tone; Action = $Action; Go = $Go }
}

function New-HomeCount([string]$Label, $Count, [string]$Tone = '') {
    [pscustomobject]@{ Label = $Label; Count = "$Count"; Tone = $Tone }
}

function Get-HomeStaleStick {
    # The first plugged-in stick built by this tool that is out of date: @{ Disk; Message }, or $null.
    foreach ($disk in @($ui.CmbUsb.ItemsSource | Where-Object { $_ -and $_.PSObject.Properties['Ours'] -and $_.Ours })) {
        $stick = "$($disk.DeployRoot)"
        if (-not $stick) { continue }
        $msg = "$(try { Get-StaleStickMessage -Console $script:toolVersion -StickRoots @($stick) -SettingsChanged (Get-SettingsChangedAt) -Short } catch { '' })"
        if ($msg) { return [pscustomobject]@{ Disk = $disk; Message = $msg } }
    }
    $null
}

function Get-HomeState {
    # What Home shows: the checks, the counts and the one next step. A plain object, so tests can check it.
    $images = @(foreach ($image in $script:rowsImages) { if ($image -and -not $image.IsJobEntry) { $image } })
    $answers = @(foreach ($answer in $script:rowsAnswers) { if ($answer) { $answer } })
    $appCount = 0; $taskCount = 0
    foreach ($item in $script:rowsLibrary) {
        if ($item.Kind -eq 'Application') { $appCount++ }
        elseif ($item.Kind -eq 'Task') { $taskCount++ }
    }
    $packCount = 0; $unknownCount = 0; $brokenCount = 0; $checkingPacks = $false
    foreach ($driver in $script:drivers) {
        if (-not $driver) { continue }
        if ($driver.UnknownModel) { $unknownCount++; continue }
        if ($driver.IsDownloadEntry) { continue }
        $packCount++
        if ($driver.Status -eq 'Checking...') { $checkingPacks = $true }
        elseif ($driver.Status -in 'Missing folder', 'No .inf files', 'Check failed') { $brokenCount++ }
    }
    $live = $script:dashboardLive
    $sum = Get-DeploymentSummary -Rows $live
    $stale = Get-HomeStaleStick
    $ready = $script:dashLocation -and $script:dashLocation.Root -eq $script:root
    $share = if ($ready) { $script:dashLocation.Share } else { try { Get-ConfiguredShare } catch { '' } }
    if (-not $ready) { $ready = Test-ContentRoot $script:root }

    $checks = New-Object Collections.ArrayList
    $oldImages = @($images | Where-Object { $_.UpdatedWarn })
    if (-not $images) { [void]$checks.Add((New-HomeCheck 'Images' 'No image yet: capture one from a reference PC or VM.' 'Error' 'Capture an image...' 'capture')) }
    elseif ($oldImages) { [void]$checks.Add((New-HomeCheck 'Images' "Check Windows updates for $(($oldImages | ForEach-Object Name) -join ', ')." 'Warning' 'Images' 'images')) }
    else {
        $usedImages = @{}
        foreach ($answer in $answers) {
            if ($answer.Image) { $usedImages[($answer.Image -replace ' \(version .*$', '')] = $true }
        }
        $names = @(foreach ($image in $images) { if ($usedImages.ContainsKey($image.Name)) { $image.Name } })
        if (-not $names) { $names = @($images | ForEach-Object Name) }
        [void]$checks.Add((New-HomeCheck 'Images' "$(@($names | Select-Object -First 2) -join ', ')$(if ($names.Count -gt 2) { ' and more' }), recently updated across all editions." 'Success' 'Images' 'images'))
    }
    $badAnswers = @(foreach ($answer in $answers) { if ($answer.Status -ne 'Ready') { $answer } })
    if (-not $answers) { [void]$checks.Add((New-HomeCheck 'Templates' 'None yet: a template picks the image, apps and settings of a PC.' 'Error' 'New template...' 'answer-new')) }
    elseif ($badAnswers) { [void]$checks.Add((New-HomeCheck 'Templates' "$(($badAnswers | ForEach-Object Name) -join ', '): $(if ($badAnswers.Count -eq 1) { "$($badAnswers[0].Status)" } else { 'problems to fix' })." 'Error' 'Templates' 'answers')) }
    else { [void]$checks.Add((New-HomeCheck 'Templates' "$($answers.Count) template$(if ($answers.Count -ne 1) { 's' }), all ready." 'Success' 'Templates' 'answers')) }
    if ($unknownCount -or $brokenCount) {
        $bits = @()
        if ($unknownCount) { $bits += "$unknownCount model$(if ($unknownCount -ne 1) { 's' }) seen on the network $(if ($unknownCount -ne 1) { 'have' } else { 'has' }) no pack" }
        if ($brokenCount) { $bits += "$brokenCount pack$(if ($brokenCount -ne 1) { 's' }) to review" }
        [void]$checks.Add((New-HomeCheck 'Driver Library' (($bits -join ', ') + '.') 'Warning' 'Driver Library' 'drivers'))
    } elseif ($checkingPacks) {
        [void]$checks.Add((New-HomeCheck 'Driver Library' 'Checking driver folders...' 'Pending' 'Driver Library' 'drivers'))
    } else { [void]$checks.Add((New-HomeCheck 'Driver Library' "$packCount model$(if ($packCount -ne 1) { 's' }) in the library, none missing." 'Success' 'Driver Library' 'drivers')) }
    [void]$checks.Add($(if ($share) { New-HomeCheck 'Network share' "$share. Deployed PCs report to its Status folder." 'Success' 'Deploy Settings' 'settings' }
        else { New-HomeCheck 'Network share' 'Not set: PCs deploy from USB sticks only, and report back through the stick.' 'Success' 'Deploy Settings' 'settings' }))

    # The one next step: the first thing that stops a deployment, else the most useful thing to do.
    $next = if (-not $ready) {
        @{ Icon = [char]0xE8B7; Title = 'Choose a content root'; Detail = 'The folder (or share) that holds the images, drivers, apps and templates.'; Button = 'Choose...'; Go = 'root' }
    } elseif (-not $images) {
        @{ Icon = [char]0xEDA2; Title = 'Next step: capture a golden image'; Detail = 'Prepare a reference PC or VM, then capture it. The wizard walks you through it.'; Button = 'Capture an image...'; Go = 'capture' }
    } elseif (-not $answers) {
        @{ Icon = [char]0xE8A5; Title = 'Next step: make a template'; Detail = 'It picks the image, apps, regional settings, name and domain of a PC.'; Button = 'New template...'; Go = 'answer-new' }
    } elseif ($badAnswers) {
        @{ Icon = [char]0xE8A5; Title = "Fix $($badAnswers[0].Name)"; Detail = "$($badAnswers[0].Status). Open the template to see what is wrong."; Button = 'Templates'; Go = 'answers' }
    } elseif ($sum.Failed) {
        @{ Icon = [char]0xE9D2; Title = "$($sum.Failed) deployment$(if ($sum.Failed -ne 1) { 's' }) need$(if ($sum.Failed -eq 1) { 's' }) attention"; Detail = 'Open the Dashboard to see what failed and its log.'; Button = 'Open dashboard'; Go = 'dashboard-attention' }
    } elseif ($stale) {
        @{ Icon = [char]0xE88E; Title = 'Next step: update the USB stick'; Detail = $stale.Message; Button = 'Update the stick'; Go = 'stick-update'; Button2 = 'Media'; Go2 = 'media' }
    } elseif ($unknownCount) {
        @{ Icon = [char]0xE950; Title = 'Driver packs are missing'; Detail = "$unknownCount model$(if ($unknownCount -ne 1) { 's' }) deployed without its pack. The console looks for them by itself."; Button = 'Driver Library'; Go = 'drivers' }
    } elseif ($brokenCount) {
        @{ Icon = [char]0xE950; Title = 'Review driver packs'; Detail = 'Some driver folders are missing, empty or could not be checked.'; Button = 'Driver Library'; Go = 'drivers' }
    } elseif ($oldImages) {
        @{ Icon = [char]0xEDA2; Title = "Check $($oldImages[0].Name)"; Detail = 'A recent Windows cumulative update could not be confirmed for every edition.'; Button = 'Images'; Go = 'images' }
    } elseif ($sum.Running) {
        @{ Icon = [char]0xE9D2; Title = "$($sum.Running) PC$(if ($sum.Running -ne 1) { 's are' } else { ' is' }) deploying"; Detail = 'Follow each step on the Dashboard.'; Button = 'Open dashboard'; Go = 'dashboard' }
    } elseif ($checkingPacks) {
        @{ Icon = [char]0xE895; Title = 'Checking driver packs'; Detail = 'The library is checking the contents of each driver folder.'; Button = 'Driver Library'; Go = 'drivers' }
    } else {
        @{ Icon = [char]0xE73E; Title = 'Everything is ready to deploy'; Detail = 'Build a USB stick, or reimage a PC over the network from Computers.'; Button = 'Build a USB stick'; Go = 'media'; Button2 = 'Computers'; Go2 = 'computers' }
    }

    if ($stale -and $next.Go -ne 'stick-update') {
        [void]$checks.Add((New-HomeCheck 'USB stick' $stale.Message 'Warning' 'Update' 'stick-update'))
    }
    $problems = @($checks | Where-Object Tone -in 'Warning', 'Error').Count
    if ($stale -and $next.Go -eq 'stick-update') { $problems++ }
    [pscustomobject]@{
        Summary = $(if (-not $ready) { 'No content root yet.' }
                    elseif ($problems) { "$((Get-Date).ToString('dddd, MMMM d')) - $problems thing$(if ($problems -ne 1) { 's' }) to look at before the next deployment." }
                    elseif ($checkingPacks) { 'Checking driver packs...' }
                    elseif ($sum.Failed) { 'Review the deployments that need attention.' }
                    else { "$((Get-Date).ToString('dddd, MMMM d')) - ready for the next deployment." })
        Checks  = @($checks)
        Next    = [pscustomobject]$next
        Counts  = @(
            New-HomeCount 'Images' $images.Count
            New-HomeCount 'Drivers' $packCount
            New-HomeCount 'Apps' $appCount
            New-HomeCount 'Tasks' $taskCount
            New-HomeCount 'Templates' $answers.Count
        )
        DeployCounts = @(
            New-HomeCount 'Deploying' $sum.Running $(if ($sum.Running) { 'Accent' })
            New-HomeCount 'Succeeded' $sum.Succeeded $(if ($sum.Succeeded) { 'Success' })
            New-HomeCount 'Attention' $sum.Failed $(if ($sum.Failed) { 'Error' })
        )
        Deploys = @(Get-HomeDeployRows $live)
    }
}

function Get-HomeDeployRows([object[]]$Live) {
    # The 7 latest deployments, newest first, one line each.
    $rows = @($Live | Where-Object { $_ } | Sort-Object { if ($_.Updated) { $_.Updated } elseif ($_.Started) { $_.Started } else { [datetime]::MinValue } } -Descending | Select-Object -First 7)
    foreach ($r in $rows) {
        $state = "$($r.State)"
        $step = "$(if ($r.PSObject.Properties['Step']) { $r.Step })"
        # The tag at the right already says the state, so the line leaves out the words that repeat it
        # (Not ready: Chrome failed -> Chrome failed) and shows the time it took when the verdict is only the state.
        $result = "$($r.Result)" -replace '^(Not ready|Deployment failed):\s*', ''
        if ($result -in 'Ready', 'Deployment failed', 'Deployment cancelled') { $result = '' }
        $what = if ($state -eq 'Running') { $step } elseif ($result) { $result } else { "$($r.Duration)" }
        [pscustomobject]@{
            Name      = "$($r.ComputerName)"
            Detail    = (@("$($r.Model)", $what) | Where-Object { $_ }) -join ' - '
            StateText = $(if ($state -eq 'Running') { "$($r.Percent)%" } elseif ($state -eq 'Succeeded') { 'Ready' } else { $state })
            Tone      = $r.Tone
            Running   = ($state -eq 'Running')
            Percent   = [double]$(if ("$($r.Percent)" -match '^\d+(\.\d+)?$') { $r.Percent } else { 0 })
        }
    }
}

function Update-Home {
    if ($script:inventoryLoading) {
        $ui.TxtHomeSummary.Text = 'Reading images, templates and apps...'
        $ui.TxtHomeNextTitle.Text = 'Checking the content folder'
        $ui.TxtHomeNextDetail.Text = $script:root
        $ui.BtnHomeNext.IsEnabled = $false
        $ui.BtnHomeNext2.Visibility = 'Collapsed'
        $ui.LstHomeChecks.ItemsSource = $null
        $ui.LstHomeCounts.ItemsSource = $null
        $ui.LstHomeDeployCounts.ItemsSource = $null
        $ui.LstHomeDeploys.ItemsSource = $null
        return
    }
    $ui.BtnHomeNext.IsEnabled = $true
    $s = Get-HomeState
    $ui.TxtHomeSummary.Text = $s.Summary
    $ui.LstHomeChecks.ItemsSource = $s.Checks
    $ui.LstHomeCounts.ItemsSource = $s.Counts
    $ui.LstHomeDeployCounts.ItemsSource = $s.DeployCounts
    $ui.LstHomeDeploys.ItemsSource = $s.Deploys
    $ui.TxtHomeNoDeploys.Visibility = if ($s.Deploys) { 'Collapsed' } else { 'Visible' }
    $n = $s.Next
    $ui.TxtHomeNextIcon.Text = "$($n.Icon)"
    $ui.TxtHomeNextTitle.Text = $n.Title
    $ui.TxtHomeNextDetail.Text = $n.Detail
    $ui.BtnHomeNext.Content = $n.Button
    $ui.BtnHomeNext.Tag = $n.Go
    $two = $n.PSObject.Properties['Button2'] -and $n.Button2
    $ui.BtnHomeNext2.Visibility = if ($two) { 'Visible' } else { 'Collapsed' }
    if ($two) { $ui.BtnHomeNext2.Content = $n.Button2; $ui.BtnHomeNext2.Tag = $n.Go2 }
}

function Invoke-ConsoleButton($Button) {
    # Runs a button of another page as if it was clicked (its own checks and messages included).
    $Button.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
}

function Invoke-HomeGo([string]$Go) {
    # Home's links and buttons: open a page, or run that page's own button.
    switch ($Go) {
        'root'      { $ui.Tabs.SelectedItem = $ui.TabSettings; Invoke-ConsoleButton $ui.BtnBrowseRoot }
        'capture'   { $ui.Tabs.SelectedItem = $ui.TabImages; Invoke-ConsoleButton $ui.BtnCapture }
        'images'    { $ui.Tabs.SelectedItem = $ui.TabImages }
        'answers'   { $ui.Tabs.SelectedItem = $ui.TabAnswers }
        'answer-new' { $ui.Tabs.SelectedItem = $ui.TabAnswers; Invoke-ConsoleButton $ui.BtnAnswerNew }
        'drivers'   { $ui.Tabs.SelectedItem = $ui.TabDrivers }
        'media'     { $ui.Tabs.SelectedItem = $ui.TabMedia }
        'computers' { $ui.Tabs.SelectedItem = $ui.TabComputers }
        'settings'  { $ui.Tabs.SelectedItem = $ui.TabSettings }
        'dashboard' { $ui.Tabs.SelectedItem = $ui.TabDashboard }
        'dashboard-attention' {
            $ui.Tabs.SelectedItem = $ui.TabDashboard
            $ui.LstDashStatus.SelectedItem = @($ui.LstDashStatus.Items | Where-Object { "$($_.Tag)" -eq 'Attention' })[0]
        }
        'stick-update' {
            $stale = Get-HomeStaleStick
            $ui.Tabs.SelectedItem = $ui.TabMedia
            if ($stale -and (Test-RootReady)) {
                $ui.CmbUsb.SelectedItem = $stale.Disk
                # Updated with the templates and driver packs already on it.
                $stick = Get-SelectedDeployStickRoot $stale.Disk
                if ($stick) { Start-UsbMediaBuild -Disk $stale.Disk -ExistingStickRoot $stick }
            }
        }
    }
}

$ui.BtnHomeNext.Add_Click({ Invoke-Safely { Invoke-HomeGo "$($ui.BtnHomeNext.Tag)" } })
$ui.BtnHomeNext2.Add_Click({ Invoke-Safely { Invoke-HomeGo "$($ui.BtnHomeNext2.Tag)" } })
$ui.BtnHomeDashboard.Add_Click({ Invoke-Safely { Invoke-HomeGo 'dashboard' } })
$ui.BtnHomeCapture.Add_Click({ Invoke-Safely { Invoke-HomeGo 'capture' } })
$ui.BtnHomeDrivers.Add_Click({ Invoke-Safely { $ui.Tabs.SelectedItem = $ui.TabDrivers; Invoke-ConsoleButton $ui.BtnDriverImport } })
$ui.BtnHomeApp.Add_Click({ Invoke-Safely { $ui.Tabs.SelectedItem = $ui.TabLibrary; Invoke-ConsoleButton $ui.BtnAppNew } })
# The checklist's links (one button per line, made by the list's template).
$ui.LstHomeChecks.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($eventSource, $e)
    $go = "$($e.OriginalSource.Tag)"
    if ($go) { Invoke-Safely { Invoke-HomeGo $go } }
})
# Home is the first page: it refreshes each time it is opened (the other pages keep their rows up to date).
$ui.Tabs.Add_SelectionChanged({
    param($eventSource, $e)
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabHome) { Invoke-Safely { Update-Home } }
})
