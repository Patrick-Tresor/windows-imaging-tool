# Plain-PowerShell tests for work shown in its page's rows instead of the Progress window (src/Console/RowProgress.ps1):
# captures, image updates and rollbacks on the Images tab, Install agent and Reimage on the Computers tab.
# Run: pwsh -File tests/RowProgress.Tests.ps1. No WPF: the grids are stand-ins.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $repo 'src/Console/RowProgress.ps1')
function Remove-ProgressJob { param($Ctx) $script:removedJob = $Ctx }

$step = { param($name, $state, $pct, $status, $detail, [bool]$busy) [pscustomobject]@{ Name = $name; State = $state; Percent = $pct; Status = $status; Detail = $detail; Indeterminate = $busy } }
$running = [pscustomobject]@{ SummaryState = 'muted'; Finished = $false; Summary = '' }
$failedJob = [pscustomobject]@{ SummaryState = 'error'; Finished = $true; Summary = 'The capture stopped before the end. Click Open log to see why.' }

# The text a row shows.
$st = Get-JobRowStatus -Steps @((& $step 'Copying the VM''s disk' 'done' 100 'Complete' '' $false), (& $step 'Capturing the image' 'running' 35 '35%, about 20 min left' '' $false)) -Job $running -FailedWord 'Capture failed'
Assert-Equal "$($st.Text)|$($st.Percent)|$($st.Busy)|$($st.Indeterminate)" 'Capturing the image 35%, about 20 min left|35|True|False' 'status: the running step with percent and time left'
$st = Get-JobRowStatus -Steps @((& $step 'Adding the updates' 'running' -1 '' 'KB5043080' $true)) -Job $running
Assert-Equal "$($st.Text)|$($st.Indeterminate)" 'Adding the updates|True' 'status: a step without percent, busy bar'
$st = Get-JobRowStatus -Steps @() -Job $running
Assert-Equal "$($st.Text)|$($st.Busy)" 'Starting|True' 'status: before the first read'
Assert-Equal (Get-JobRowStatus -Steps @((& $step 'a' 'done' 100 'Complete' '' $false), (& $step 'b' 'skipped' 100 'Not needed' '' $false)) -Job $running) $null 'status: every step done, the row shows itself again'
$st = Get-JobRowStatus -Steps @((& $step 'Capturing the image' 'failed' 0 'Failed' 'DISM error 112: not enough space' $false)) -Job $failedJob -FailedWord 'Capture failed'
Assert-Equal "$($st.Text)|$($st.Failed)|$($st.Busy)" 'Capture failed: DISM error 112: not enough space|True|False' 'status: a failed step with its one-line reason'
$st = Get-JobRowStatus -Steps @((& $step 'Capturing the image' 'running' 35 '35%' '' $false)) -Job $failedJob -FailedWord 'Capture failed'
Assert-Equal $st.Text 'Capture failed: it stopped before the end' 'status: the worker died, no "Open log" button wording'
$st = Get-JobRowStatus -Steps @((& $step 'PC-01' 'running' -1 '' 'Copying WinPE to the PC' $true)) -Job $running -FailedWord '' -UseDetail
Assert-Equal $st.Text 'Copying WinPE to the PC' 'status: a PC row says what is done to it'
$st = Get-JobRowStatus -Steps @((& $step 'PC-01' 'failed' 0 'Failed' 'Not reached: no answer to ping' $false)) -Job $running -FailedWord '' -UseDetail
Assert-Equal "$($st.Text)|$($st.Failed)" 'Not reached: no answer to ping|True' 'status: a PC failure is its own message'

Assert-Equal (Get-RowJobKeyMatch -Key 'Win11.24H2.wim' -Keys @('Win11.24H2.esd') -Grid 'images') $true 'key: images match without the extension'
Assert-Equal (Get-RowJobKeyMatch -Key 'Win11.wim' -Keys @('Win10.wim') -Grid 'images') $false 'key: another image'

# Images tab: a capture shows on top at once, an update on its image's row; done, they let go.
$script:WindowlessJobs = New-Object Collections.ArrayList
$img = [pscustomobject]@{ Name = 'Win11.wim'; SizeGB = 5 }
$script:ui = @{ GridImages = [pscustomobject]@{ ItemsSource = @($img); Items = $null }; GridComputers = [pscustomobject]@{ ItemsSource = @(); Items = $null } }
$capRows = New-Object Collections.ArrayList
$cap = @{ RowTarget = @{ Grid = 'images'; Keys = @('Lab.wim'); FailedWord = 'Capture failed' }; Rows = $capRows; View = $running; Dismissed = @{} }
[void]$script:WindowlessJobs.Add($cap)
Assert-Equal (Test-ImageActionReady $null) $false 'image actions: no selection'
Assert-Equal (Test-ImageActionReady $img) $true 'image actions: another image stays available'
Assert-Equal (Test-ImageActionReady ([pscustomobject]@{ Name = 'Lab.esd' })) $false 'image actions: a matching job blocks every entry point even before progress arrives'
Update-RowJobs -Grid 'images'
$list = @($script:ui.GridImages.ItemsSource)
Assert-Equal "$($list.Count)|$($list[0].Name)|$($list[0].Status)|$($list[0].IsJobEntry)" '2|Lab.wim|Starting|True' 'images: a capture shows on top at once'
[void]$capRows.Add((& $step 'Capturing the image' 'running' 35 '35%, about 20 min left' '' $false))
Update-RowJobs -Grid 'images'
$list = @($script:ui.GridImages.ItemsSource)
Assert-Equal "$($list.Count)|$($list[0].Status)|$($list[0].Percent)" '2|Capturing the image 35%, about 20 min left|35' 'images: the capture row moves on, no second row'
$capRows[0] = (& $step 'Capturing the image' 'done' 100 'Complete' '' $false)
Assert-Equal (Test-ImageActionReady ([pscustomobject]@{ Name = 'Lab.wim' })) $false 'image actions: the last step can complete before the job finishes'
$cap.View = [pscustomobject]@{ SummaryState = 'success'; Finished = $true; Summary = 'Done' }
Update-RowJobs -Grid 'images'
Assert-Equal "$(@($script:ui.GridImages.ItemsSource).Count)|$(@($script:ui.GridImages.ItemsSource)[0].Name)" '1|Win11.wim' 'images: the capture row goes when it worked (the reload shows the image)'

$updRows = New-Object Collections.ArrayList
[void]$updRows.Add((& $step 'Adding the updates' 'failed' 0 'Failed' 'DISM error 0x800f081f' $false))
$upd = @{ RowTarget = @{ Grid = 'images'; Keys = @('Win11.wim'); FailedWord = 'Update failed' }; Rows = $updRows; View = $failedJob; Dismissed = @{} }
[void]$script:WindowlessJobs.Add($upd)
Assert-Equal (Test-ImageActionReady $img) $true 'image actions: a completed failure permits retry'
Assert-Equal (Test-ImageActionReady ([pscustomobject]@{ Name = 'Lab.wim'; IsJobEntry = $true })) $false 'image actions: a temporary capture row has no image to update'
Update-RowJobs -Grid 'images'
Assert-Equal "$($img.Status)|$($img.Failed)" 'Update failed: DISM error 0x800f081f|True' 'images: a failed update stays on the image'
Assert-Equal (Clear-RowJobMessage -Grid 'images' -Row $img) 1 'images: Clear the message'
Assert-Equal "$($img.Status)|$($img.Failed)|$($script:removedJob -eq $upd)" '|False|True' 'images: the image shows itself again, the job is let go'

# Computers tab: Install agent in the Agent column, then its old text back; a PC that failed keeps the reason.
$pc1 = [pscustomobject]@{ Name = 'PC-01'; Agent = 'No agent'; Reimage = '' }
$pc2 = [pscustomobject]@{ Name = 'PC-02'; Agent = 'No agent'; Reimage = '' }
$script:ui.GridComputers.ItemsSource = @($pc1, $pc2)
$agRows = New-Object Collections.ArrayList
[void]$agRows.Add((& $step 'PC-01' 'running' -1 '' 'Waiting for its first check-in' $true))
[void]$agRows.Add((& $step 'PC-02' 'failed' 0 'Failed' 'Not reached: no answer to ping' $false))
$ag = @{ RowTarget = @{ Grid = 'computers'; Keys = @('PC-01', 'PC-02'); Column = 'Agent' }; Rows = $agRows; View = $running; Dismissed = @{} }
[void]$script:WindowlessJobs.Add($ag)
Update-RowJobs -Grid 'computers'
Assert-Equal "$($pc1.Agent)|$($pc2.Agent)|$($pc1.Reimage)" 'Waiting for its first check-in|Not reached: no answer to ping|' 'computers: each PC''s Agent column shows its part'
$pc1.Agent = 'No agent'   # the tab refreshed the column meanwhile (every 30 s)
Update-RowJobs -Grid 'computers'
Assert-Equal $pc1.Agent 'Waiting for its first check-in' 'computers: a refresh does not hide the install'
$agRows[0] = (& $step 'PC-01' 'done' 100 'Complete' 'Checked in' $false)
$pc1.Agent = 'Agent 1.4 (just now)'   # the refresh after it checked in
Update-RowJobs -Grid 'computers'
Assert-Equal $pc1.Agent 'Agent 1.4 (just now)' 'computers: done, the fresh Agent value stays'
$pc3 = [pscustomobject]@{ Name = 'PC-03'; Agent = 'Agent 1.4'; Reimage = 'Done 2026-11-20' }
$script:ui.GridComputers.ItemsSource = @($pc1, $pc2, $pc3)
$reRows = New-Object Collections.ArrayList
[void]$reRows.Add((& $step 'Getting the Office files ready' 'running' 40 '40%' '' $false))
[void]$reRows.Add((& $step 'PC-03' 'pending' 0 '' '' $false))
$re = @{ RowTarget = @{ Grid = 'computers'; Keys = @('PC-03'); Column = 'Reimage' }; Rows = $reRows; View = $running; Dismissed = @{} }
[void]$script:WindowlessJobs.Add($re)
Update-RowJobs -Grid 'computers'
Assert-Equal "$($pc3.Reimage)|$($pc3.Agent)" 'Getting the Office files ready 40%|Agent 1.4' 'computers: Reimage column, the shared Office step while the PC waits'
$reRows[0] = (& $step 'Getting the Office files ready' 'done' 100 'Complete' '' $false)
$reRows[1] = (& $step 'PC-03' 'done' 100 'Complete' 'Job given to its agent' $false)
Update-RowJobs -Grid 'computers'
Assert-Equal $pc3.Reimage 'Done 2026-11-20' 'computers: done, the column has its own text back'
Assert-Equal (Clear-RowJobMessage -Grid 'computers' -Row $pc2) 1 'computers: Clear the message on the failed PC'
Assert-Equal $pc2.Agent 'No agent' 'computers: its Agent column is back'

# The pages use it, and only the two builds still open the Progress window (Patrick, 2026-11-27).
$console = (Get-ConsoleCode)
Assert-Equal ($console -match "Start-RowJob -Job \`$job [^\n]*-Grid 'computers' -Column 'Reimage'") $true 'reimage: in the Reimage column'
Assert-Equal ($console -match "Start-RowJob -Job \`$job [^\n]*-Grid 'computers' -Column 'Agent'") $true 'install agent: in the Agent column'
Assert-Equal (@([regex]::Matches($console, 'Show-BuildProgress ')).Count) 2 'console: only the USB stick and network boot builds use the Progress window'
foreach ($f in 'CaptureWizard.ps1', 'UpdateImage.ps1', 'ImageVersions.ps1') {
    $text = Get-Content -Raw (Join-Path $repo "src/Console/$f")
    Assert-Equal ($text -match "Start-RowJob [^\n]*-Grid 'images'" -and $text -notmatch 'Show-BuildProgress ') $true "${f}: in the image's row on the Images tab"
}
Assert-Equal ($console -match "Add-RowJobMenu -DataGrid \`$ui\.GridImages" -and $console -match "Add-RowJobMenu -DataGrid \`$ui\.GridComputers") $true 'right-click menus on both grids'
Assert-Equal ($console -match "Add-RowJobMenu -DataGrid \`$ui\.GridImages -Grid 'images' -FallbackLog" -and $console -match 'Get-ImageLogPath') $true 'images: right-click Open the log also opens the newest capture or update log'
Assert-Equal ($console -match "Header = 'Cancel reimage'; Click = \{ Stop-ComputerReimage \}") $true 'computers: Cancel reimage is in the right-click menu'
$xamlText = Get-Content -Raw (Join-Path $repo 'src/Console/MainWindow.xaml')
Assert-Equal ($xamlText -match 'BtnImageLog|BtnAdCancel') $false 'no Open log button on Images and no Cancel reimage button: the right-click menu has them'
Assert-Equal "$(Get-HiddenColumns -Key 'x' -Config ([pscustomobject]@{}) -Default 'A')|$(Get-HiddenColumns -Key 'x' -Config ([pscustomobject]@{ hiddenColumns = [pscustomobject]@{ x = @() } }) -Default 'A')" 'A|' 'default hidden columns until the columns were chosen once'
$rowSrc = Get-Content -Raw (Join-Path $repo 'src/Console/RowProgress.ps1')
Assert-Equal ($rowSrc -match '& \$t\.FallbackLog \$row') $true 'the menu asks for the row''s own log when no job is on it'

# The image card's progress panel: the whole job's percent (steps weighted), Step N of M, what it is on, time left.
Import-Module (Join-Path $repo 'src/BuildSteps.psm1') -Force
$t0 = [DateTime]::new(2026, 12, 12, 20, 0, 0, [DateTimeKind]::Utc)
$sv = { param($id, $name, $state, $pct, $detail, [bool]$busy) [pscustomobject]@{ Id = $id; Name = $name; State = $state; Percent = $pct; Detail = $detail; Indeterminate = $busy } }
$updJob = @{ Rows = @((& $sv 'download' 'Downloading the latest cumulative update' 'done' 100 '' $false), (& $sv 'copy' 'Copying the image to the work folder' 'done' 100 '' $false),
        (& $sv 'update' 'Adding the updates' 'running' 50 'Windows 11 Pro - adding KB5143899' $false), (& $sv 'export' 'Exporting the updated image' 'pending' 0 '' $false),
        (& $sv 'save' 'Saving it in Images' 'pending' 0 '' $false)); Started = $t0; RowTarget = @{ Weights = $script:ImageUpdateStepWeights } }
$cp = Get-CardProgressValues -State ([pscustomobject]@{ Job = $updJob; Status = [pscustomobject]@{ Text = 'x'; Failed = $false } }) -Now $t0.AddMinutes(10)
Assert-Equal "$($cp.Active)|$($cp.PercentText)|$($cp.StepText)|$($cp.Title)|$($cp.Detail)" 'True|47%|Step 3 of 5|Adding the updates|Windows 11 Pro - adding KB5143899' 'card: weighted percent of the whole update, its step and what DISM is on'
Assert-Equal $cp.TimeText 'about 12 min left' 'card: time left for the whole job'
$cp = Get-CardProgressValues -State ([pscustomobject]@{ Job = $updJob; Status = [pscustomobject]@{ Text = 'x'; Failed = $false } }) -Weights @{} -Now $t0.AddMinutes(10)
Assert-Equal $cp.PercentText '50%' 'card: without weights every step counts the same'
$cp = Get-CardProgressValues -State ([pscustomobject]@{ Job = @{ Rows = @(); Started = $t0 }; Status = [pscustomobject]@{ Text = 'Starting'; Failed = $false } }) -Now $t0.AddSeconds(5)
Assert-Equal "$($cp.Active)|$($cp.Indeterminate)|$($cp.Title)|$($cp.PercentText)|$($cp.TimeText)" 'True|True|Starting||00:05 so far' 'card: before the first step, a moving bar and the time so far'
$cp = Get-CardProgressValues -State ([pscustomobject]@{ Job = $updJob; Status = [pscustomobject]@{ Text = 'Update failed: DISM error 0x800f081f'; Failed = $true } })
Assert-Equal "$($cp.Active)|$($cp.Failed)|$($cp.Message)" 'False|True|Update failed: DISM error 0x800f081f' 'card: a failure shows its message, no bar'
$cp = Get-CardProgressValues -State $null
Assert-Equal "$($cp.Active)|$($cp.Failed)" 'False|False' 'card: nothing runs, nothing shown'
$cardRow = [pscustomobject]@{ Name = 'Win11.wim' }
Set-CardProgress -Row $cardRow -Values (Get-CardProgressValues -State ([pscustomobject]@{ Job = $updJob; Status = [pscustomobject]@{ Text = 'x'; Failed = $false } }) -Now $t0)
$first = $cardRow.Progress
$seen = New-Object Collections.ArrayList
$first.add_PropertyChanged({ param($s, $e) [void]$seen.Add($e.PropertyName) }.GetNewClosure())
Set-CardProgress -Row $cardRow -Values (Get-CardProgressValues -State $null)
Assert-Equal "$([object]::ReferenceEquals($first, $cardRow.Progress))|$($cardRow.Progress.Active)|$($seen -contains 'Active')" 'True|False|True' 'card: the same Progress object changes in place and tells the card'
Assert-Equal ($rowSrc -match 'Set-CardProgress -Row \$r') $true 'images: every row gets its card progress'
# What WPF reads through the row (a type descriptor, as a binding does) must be the CardProgress itself, not a PSObject
# around it: a PSObject has no change events, so the card never moved.
if (-not ('RowProgressProbe' -as [type])) {
    Add-Type -TypeDefinition 'public static class RowProgressProbe { public static string Kind(object row) { var d = System.ComponentModel.TypeDescriptor.GetProperties(row)["Progress"]; var v = d == null ? null : d.GetValue(row); return v == null ? "null" : v.GetType().FullName; } }'
}
$probeRow = [pscustomobject]@{ Name = 'Win11.wim' }
Set-CardProgress -Row $probeRow -Values $null
Assert-Equal ([RowProgressProbe]::Kind($probeRow)) 'ImagingTool.CardProgress' 'card: the binding reads the CardProgress itself, so it hears every change'
$xamlCard = Get-Content -Raw (Join-Path $repo 'src/Console/MainWindow.xaml')
Assert-Equal ($xamlCard -match 'Binding Progress\.Percent' -and $xamlCard -match 'CardProgressBar' -and $xamlCard -match 'Binding Progress\.Active') $true 'image cards: the progress panel follows Progress'
[xml]$windowXml = $xamlCard
$actions = @($windowXml.SelectNodes('//*[local-name()="Button" and @Tag="details" and @Content="View details"]'))
Assert-Equal ($actions.Count -eq 1 -and $console -match "(?s)'details' \{.*?Invoke-ProgressJobButton .*?-Action 'log'") $true 'failed card: direct access to the job report'
Assert-Equal ($console -match 'Test-ImageActionReady \$image' -and $console -match 'Test-ImageActionReady \$row') $true 'image actions: menu and command guard the live job'
Assert-Equal ($xamlCard -match 'Binding InstalledKBs' -and $xamlCard -match 'AutomationProperties.Name="More image actions"') $true 'image cards: installed KBs and named overflow action'
$updSrc = Get-Content -Raw (Join-Path $repo 'src/Console/UpdateImage.ps1')
Assert-Equal ($updSrc -match '-StepWeights \$script:ImageUpdateStepWeights') $true 'Update image: weighted steps for the card'
$offline = Get-Content -Raw (Join-Path $repo 'src/Update-OfflineImage.ps1')
Assert-Equal ($offline -match "'cleaning up replaced components'" -and $offline -match "'saving the edition'" -and $offline -match "Set-BuildStepProgress 'export'") $true 'Update-OfflineImage: the bar moves inside each edition and during the export'

# A real WPF menu: entries, a separator and a submenu go in (an empty menu's Items unrolled to $null in #206 and the
# console stopped at start).
if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
    Write-Host 'SKIP WPF right-click menu: the console runs on Windows' -ForegroundColor Yellow
} else {
    Add-Type -AssemblyName PresentationFramework
    $grid = New-Object Windows.Controls.DataGrid
    $menu = Add-RowMenu -DataGrid $grid -Items @(
        @{ Header = 'First'; Click = { } }
        @{ Separator = $true }
        @{ Header = 'Group'; Items = @(@{ Header = 'Inner 1'; Click = { } }, @{ Header = 'Inner 2'; Click = { } }) }
    )
    Assert-Equal "$($menu.Items.Count)|$($menu.Items[2].Items.Count)|$($menu.Tag.Entries.Count)" '3|2|4' 'right-click menu: entries, separator and submenu are added'
    $imagesGrid = New-Object Windows.Controls.DataGrid
    Add-RowJobMenu -DataGrid $imagesGrid -Grid 'images' -Items @(@{ Header = 'Versions...'; Click = { } })
    Assert-Equal $imagesGrid.ContextMenu.Items.Count 4 'Images tab menu as the console makes it: Versions, a line, Open the log, Clear the message'
    # The card's bar shown and animated, measured and indeterminate: its moving parts must start (a storyboard that
    # could not find its part stopped the console the first time a card showed progress).
    $styles = [Windows.Markup.XamlReader]::Parse((Get-Content -Raw (Join-Path $repo 'src/Console/Styles.xaml')))
    $barWin = New-Object Windows.Window -Property @{ Width = 340; Height = 80; WindowStartupLocation = 'Manual'; Left = -6000; Top = -6000; ShowInTaskbar = $false; ShowActivated = $false }
    $barWin.Resources.MergedDictionaries.Add($styles)
    $panel = New-Object Windows.Controls.StackPanel
    $measured = New-Object Windows.Controls.ProgressBar -Property @{ Value = 47 }
    $busyBar = New-Object Windows.Controls.ProgressBar -Property @{ IsIndeterminate = $true }
    foreach ($b in $measured, $busyBar) { $b.Style = $barWin.FindResource('CardProgressBar'); [void]$panel.Children.Add($b) }
    $barWin.Content = $panel
    $barError = $null
    try {
        $barWin.Show(); $barWin.UpdateLayout()
        $barWin.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        Start-Sleep -Milliseconds 300
        $barWin.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
    } catch { $barError = $_.Exception.Message } finally { $barWin.Close() }
    Assert-Equal $barError $null 'image card bar: shows and animates without an error'
    $ind = $measured.Template.FindName('PART_Indicator', $measured)
    Assert-Equal ([Math]::Round($ind.ActualWidth / $measured.ActualWidth, 2)) 0.47 'image card bar: the filled part follows the percent'
}

Complete-Tests 'All row progress tests passed'
