# Saves a picture of every page of the admin console, filled with made-up rows, so a layout change can be looked at
# before it is merged. CI runs it and keeps the pictures as the run's "console-screenshots" artifact.
# Not a test (Run-All.ps1 runs only *.Tests.ps1). Run on Windows: powershell -STA -File tests/Save-ConsoleScreenshots.ps1 -OutDir shots

param([string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) 'console-screenshots'), [int]$Width = 1240, [int]$Height = 760)

$ErrorActionPreference = 'Stop'
$console = Join-Path (Split-Path $PSScriptRoot -Parent) 'src/Console'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Import-Module (Join-Path $console 'XamlWindow.psm1') -Force
[void][IO.Directory]::CreateDirectory($OutDir)
# Any error while a page draws fails the run (CI step "Console screenshots"): before, the step was allowed to fail,
# so a page that crashed on load (#278's progress bar) still passed CI.
$global:shotErrors = [Collections.Generic.List[string]]::new()
[Windows.Threading.Dispatcher]::CurrentDispatcher.add_UnhandledException({
    param($s, $e)
    $global:shotErrors.Add("$($e.Exception.GetType().Name): $($e.Exception.Message)")
    $e.Handled = $true
})

$ui = New-ConsoleWindow 'MainWindow.xaml'
$win = $ui.Window; $c = $ui.Controls
$win.WindowStartupLocation = 'Manual'; $win.Left = -6000; $win.Top = -6000; $win.ShowInTaskbar = $false; $win.ShowActivated = $false
$win.Width = $Width; $win.Height = $Height

$c['TxtToolVersion'].Text = 'v1.71 (2026-12-04)'
$c['TxtRoot'].Text = '\\SERVER01\Deploy'
$c['TxtSharePath'].Text = '\\SERVER01\Deploy'
$c['TxtShareUser'].Text = 'CORP\svc-deploy'
$c['TxtSharePwState'].Text = 'Password saved.'
$c['TxtShareTest'].Text = 'Connected as CORP\svc-deploy. Status is writable.'
$c['TxtShareWarning'].Text = 'Could not verify Change on the share for Domain Computers.'
$c['ChkNetworkSignIn'].IsChecked = $true
$c['GridImages'].ItemsSource = @(
    [pscustomobject]@{ Name = 'Win11-24H2-Base.wim'; UsedBy = 'Windows 11 Finance, Windows 11 Lab'; SizeGB = 21.5; Versions = 2; Updated = 'November 2026 update (KB5140001)'; UpdatedDateText = 'November 2026 update'; InstalledKBs = 'KB5140001'; UpdatedWarn = $false; Indexes = '1: Windows 11 Enterprise'; Status = '' }
    [pscustomobject]@{ Name = 'Win10-22H2.wim'; UsedBy = 'Windows 10 Shop floor'; SizeGB = 17.2; Versions = 0; Updated = '2 months old'; UpdatedDateText = '2 months old'; InstalledKBs = ''; UpdatedWarn = $true; Indexes = '1: Windows 10 Pro'; Status = '' })
$c['GridDrivers'].ItemsSource = @(
    [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Sku = '0A62'; MachineType = ''; ModelPattern = ''; Path = 'Dell\Latitude 5521'; Status = '' }
    [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14 Gen 6'; Sku = ''; MachineType = '21QC'; ModelPattern = ''; Path = 'Lenovo\ThinkPad T14 Gen 6'; Status = '' }
    [pscustomobject]@{ Maker = 'HP'; Model = 'EliteBook 840 G9'; Sku = '896D'; MachineType = ''; ModelPattern = 'HP EliteBook 840 G9*'; Path = 'HP\EliteBook 840 G9'; Status = '' })
$c['GridLibrary'].ItemsSource = @(
    [pscustomobject]@{ Name = '7-Zip'; Kind = 'Application'; Runs = 'First boot'; Detail = 'Downloads from 7-zip.org'; For = 'All PCs'; UsedBy = 'Windows 11 Finance'; Status = 'Ready' }
    [pscustomobject]@{ Name = 'Set power plan'; Kind = 'Task'; Runs = 'First boot'; Detail = 'set_power_config.ps1'; For = 'Laptops'; UsedBy = 'Windows 11 Lab'; Status = 'Ready (no detection)' })
$c['GridAnswers'].ItemsSource = @(
    [pscustomobject]@{ Name = 'Windows 11 Finance'; Mode = 'Unattended'; Image = 'Win11-24H2-Base.wim'; Apps = 4; Joins = 'corp.local'; Status = 'Ready' }
    [pscustomobject]@{ Name = 'Windows 11 Lab'; Mode = 'Interactive'; Image = 'Win11-24H2-Base.wim'; Apps = 2; Joins = 'Workgroup LAB'; Status = 'Ready' })
$c['GridComputers'].ItemsSource = @(
    [pscustomobject]@{ Name = 'GWHZLG3'; IpAddress = '10.10.64.51'; OUPath = 'Workstations/Finance'; OperatingSystem = 'Win 11 Enterprise'; OperatingSystemDetail = 'Microsoft Windows 11 Enterprise 10.0.26100'; LastSeenText = '2 min ago'
        Agent = 'v1.71'; AgentDetail = ''; Reimage = ''; Model = 'Dell Latitude 5521' }
    [pscustomobject]@{ Name = 'DPF5VT945'; IpAddress = '10.10.64.77'; OUPath = 'Workstations/Lab'; OperatingSystem = 'Win 10 Pro'; OperatingSystemDetail = 'Microsoft Windows 10 Pro 10.0.19045'; LastSeenText = 'Yesterday 16:40'
        Agent = 'v1.71, off'; AgentDetail = ''; Reimage = ''; Model = 'HP EliteBook 840 G8' })
Import-Module (Join-Path $console 'ConsoleData.psm1') -DisableNameChecking
$deployments = @(
    [pscustomobject]@{ ComputerName = 'GWHZLG3'; Model = 'Dell Latitude 5521'; IpAddress = '10.10.64.51'; State = 'Running'; Percent = 40; Step = 'Applying the image'; Result = ''; ResultText = ''; ResultState = ''; Started = [datetime]'2026-12-04 10:00'; Duration = '12 min' }
    [pscustomobject]@{ ComputerName = 'ELB-017'; Model = 'HP EliteBook 840 G9'; IpAddress = '10.10.64.78'; State = 'Not ready'; Percent = 100; Result = 'Not ready: VPN client failed'; ResultState = 'NotReady'; Started = [datetime]'2026-12-04 09:10'; Duration = '36 min' }
    [pscustomobject]@{ ComputerName = 'T14-0042'; Model = 'Lenovo ThinkPad T14 Gen 6'; IpAddress = '10.10.64.90'; State = 'Succeeded'; Percent = 100; Result = 'Ready'; ResultText = ''; ResultState = 'Ready'; Started = [datetime]'2026-12-04 08:40'; Duration = '41 min' })
Set-DashboardRowDisplay -Rows $deployments
$deployments[0].LastSeenText = '1 min ago'
$deployments[1].LastSeenText = '3 min ago'
$deployments[2].LastSeenText = '20 min ago'
$c['GridDash'].ItemsSource = $deployments
$counts = @{ All = 3; Running = 1; Succeeded = 1; Warning = 0; Attention = 1; History = 24 }
foreach ($tile in $c['LstDashStatus'].Items) { [Windows.Automation.AutomationProperties]::SetItemStatus($tile, [string]$counts[[string]$tile.Tag]) }
$c['TxtDashRefresh'].Text = 'Updated 10:12:34'
$c['GridDash'].SelectedIndex = 1
$c['TxtDashVerdict'].Text = 'ELB-017 (HP EliteBook 840 G9)'
$c['TxtDashInfo'].Text = 'Template Windows 11 Finance  |  Checked 2026-12-04 09:46'
$c['PnlDashDetails'].Visibility = 'Visible'
$c['DashDetailsSplitter'].Visibility = 'Visible'
$c['DashListRow'].Height = [Windows.GridLength]::Auto   # as Set-DashDetailsShown: details right under the list
$c['GridDash'].MaxHeight = 400
$c['DashDetailsRow'].Height = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
$c['DashDetailsRow'].MinHeight = 90
$c['BtnDashOpenLog'].IsEnabled = $true
$c['LstDashChecks'].ItemsSource = @(
    [pscustomobject]@{ Item = 'Applications'; Result = 'Failed'; Detail = 'VPN client returned exit code 1603.' }
    [pscustomobject]@{ Item = 'Domain join'; Result = 'OK'; Detail = 'Joined corp.local.' }
    [pscustomobject]@{ Item = 'Device drivers'; Result = 'OK'; Detail = 'No device errors.' }
)
$c['CmbUsb'].ItemsSource = @([pscustomobject]@{ Label = 'Disk 2: Kingston DataTraveler 3.0 (57.7 GB)' }); $c['CmbUsb'].SelectedIndex = 0
$c['LstMediaAnswers'].ItemsSource = @([pscustomobject]@{ Label = 'Windows 11 Finance (Win11-24H2-Base.wim)' }, [pscustomobject]@{ Label = 'Windows 11 Lab (Win11-24H2-Base.wim)' })
$c['LstMediaPacks'].ItemsSource = @([pscustomobject]@{ Label = 'Dell Latitude 5521' }, [pscustomobject]@{ Label = 'Lenovo ThinkPad T14 Gen 6' })
$c['TxtMediaPacks'].Text = '0 of 2 packs, 0.0 GB'   # as Update-MediaPackTotal writes it
# The ADK is installed: its bar stays hidden (it shows only when something is missing).
$c['TxtUsbMode'].Text = 'Disk 2 will be erased'
$c['TxtUsbMode'].Foreground = $win.FindResource('WarningBrush')
$c['BtnBuild'].Content = 'Erase and build...'
$c['BtnBuild'].IsEnabled = $true

# The 2026-12-12 layout: Home, and the details panel of the selected driver pack, built by the console's own functions.
function Import-ConsoleFunctions([string]$File, [string[]]$Names) {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $console $File), [ref]$null, [ref]$null)
    foreach ($n in $Names) {
        $f = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true)
        . ([scriptblock]::Create($f.Extent.Text.Replace("function $n", "function global:$n")))
    }
}
function global:Invoke-Safely([scriptblock]$Action) { & $Action }
$global:window = $win; $window = $win
$global:ui = $c; $ui = $c
Import-ConsoleFunctions 'RowProgress.ps1' 'Add-RowMenu', 'Add-RowMenuItem'
Import-ConsoleFunctions 'Common/Layout.ps1' 'Set-RowDetailsColumns', 'Add-RowDetails', 'Get-RowDetailValue', 'New-DetailsText', 'New-DetailsSection', 'Get-RowMenuButtons', 'Show-RowDetails', 'Start-SlideIn'
$global:RowDetails = @{}
Set-Variable -Name RowDetails -Scope Script -Value $global:RowDetails
[void](Add-RowMenu -DataGrid $c['GridDrivers'] -Items @(
    @{ Header = 'Open folder'; Click = { } }
    @{ Header = 'Update pack'; Click = { } }
    @{ Separator = $true }
    @{ Header = 'Remove row'; Click = { } }))
Add-RowDetails -DataGrid $c['GridDrivers'] -Panel $c['PnlDriverDetails'] -Keep 'Maker', 'Model', 'Status' -Title { param($r) "$($r.Maker) $($r.Model)".Trim() } -Skip 'Model'
# Columns empty in every row hide (driver Status, Computers Reimage), as in the console.
Import-ConsoleFunctions 'Common/Helpers.ps1' 'Get-ColumnValuePath', 'Update-EmptyColumns'
Set-Variable -Name EmptyColumnRules -Scope Script -Value @{ GridDrivers = @('Status'); GridComputers = @('Reimage') }
Set-Variable -Name EmptyHidden -Scope Script -Value @{}
Update-EmptyColumns $c['GridDrivers']; Update-EmptyColumns $c['GridComputers']
# The first image being updated (its card's progress panel), the second with a failed update.
. (Join-Path $console 'RowProgress.ps1')
$p1 = [ImagingTool.CardProgress]::new()
$p1.Active = $true; $p1.Percent = 47; $p1.PercentText = '47%'; $p1.StepText = 'Step 3 of 5'; $p1.Title = 'Adding the updates'
$p1.Detail = 'Windows 11 Enterprise - adding KB5143899'; $p1.TimeText = 'about 12 min left'
$c['GridImages'].ItemsSource[0].Status = 'Adding the updates 47%'
$c['GridImages'].ItemsSource[0] | Add-Member -NotePropertyName Progress -NotePropertyValue $p1
$p2 = [ImagingTool.CardProgress]::new()
$p2.Failed = $true; $p2.Message = 'Update failed: Adding KB5143899 to index 1 failed with DISM code 0x800F081F.'
$c['GridImages'].ItemsSource[1].Status = $p2.Message
$c['GridImages'].ItemsSource[1] | Add-Member -NotePropertyName Progress -NotePropertyValue $p2
$c['GridImages'].ItemsSource[0] | Add-Member -NotePropertyName Release -NotePropertyValue 'Windows 11 24H2, build 26100.7462'
$c['GridImages'].ItemsSource[1] | Add-Member -NotePropertyName Release -NotePropertyValue 'Windows 10 22H2, build 19045.6575'
$c['GridImages'].ItemsSource[0] | Add-Member -NotePropertyName UpdatedDetail -NotePropertyValue 'Last updated 2026-11-20, 22 days ago. File saved 2026-11-20 14:02.'
$c['LstHomeChecks'].ItemsSource = @(
    [pscustomobject]@{ Item = 'Images'; Detail = 'Win11-24H2-Base.wim, up to date.'; Tone = 'Success'; Action = 'Images'; Go = 'images' }
    [pscustomobject]@{ Item = 'Templates'; Detail = '2 templates, all ready.'; Tone = 'Success'; Action = 'Templates'; Go = 'answers' }
    [pscustomobject]@{ Item = 'Driver Library'; Detail = '2 models seen on the network have no pack.'; Tone = 'Warning'; Action = 'Driver Library'; Go = 'drivers' }
    [pscustomobject]@{ Item = 'Network share'; Detail = '\\SERVER01\Deploy. Deployed PCs report to its Status folder.'; Tone = 'Success'; Action = 'Deploy Settings'; Go = 'settings' }
)
$c['TxtHomeSummary'].Text = 'Saturday, December 12 - 2 things to look at before the next deployment.'
$c['TxtHomeNextTitle'].Text = 'Next step: update the USB stick'
$c['TxtHomeNextDetail'].Text = 'Built with 1.69 on 2026-11-28. This console is 1.71.'
$c['BtnHomeNext'].Content = 'Update the stick'
$c['BtnHomeNext2'].Content = 'Media'; $c['BtnHomeNext2'].Visibility = 'Visible'
$c['LstHomeCounts'].ItemsSource = @(foreach ($p in @(('Images', 2), ('Drivers', 3), ('Apps', 12), ('Tasks', 7), ('Templates', 2))) { [pscustomobject]@{ Label = $p[0]; Count = "$($p[1])"; Tone = '' } })
$c['LstHomeDeployCounts'].ItemsSource = @(
    [pscustomobject]@{ Label = 'Deploying'; Count = '1'; Tone = 'Accent' }
    [pscustomobject]@{ Label = 'Succeeded'; Count = '14'; Tone = 'Success' }
    [pscustomobject]@{ Label = 'Attention'; Count = '1'; Tone = 'Error' })
$c['LstHomeDeploys'].ItemsSource = @(
    [pscustomobject]@{ Name = 'GWHZLG3'; Detail = 'Dell Latitude 5521 - Applying the image'; StateText = '40%'; Tone = 'Accent'; Running = $true; Percent = [double]40 }
    [pscustomobject]@{ Name = 'ELB-017'; Detail = 'HP EliteBook 840 G9 - VPN client failed'; StateText = 'Not ready'; Tone = 'Error'; Running = $false; Percent = [double]0 }
    [pscustomobject]@{ Name = 'T14-0042'; Detail = 'Lenovo ThinkPad T14 Gen 6 - 41 min'; StateText = 'Ready'; Tone = 'Success'; Running = $false; Percent = [double]0 }
    [pscustomobject]@{ Name = 'OPT-7010'; Detail = 'Dell OptiPlex 7010 - 38 min'; StateText = 'Ready'; Tone = 'Success'; Running = $false; Percent = [double]0 })
$c['TxtHomeNoDeploys'].Visibility = 'Collapsed'

$win.Show()
# The runner's desktop can be narrower than the requested console. Fit the full page
# in the offscreen window, then compensate for that scale when rendering to PNG.
$win.UpdateLayout()
$scale = [Math]::Min(1.0, [Math]::Min($win.Content.ActualWidth / $Width, $win.Content.ActualHeight / $Height))
$win.Content.HorizontalAlignment = 'Left'; $win.Content.VerticalAlignment = 'Top'
$win.Content.Width = $Width; $win.Content.Height = $Height
$win.Content.LayoutTransform = [Windows.Media.ScaleTransform]::new($scale, $scale)
$renderDpi = 192 / $scale
try {
    $c['GridImages'].SelectedIndex = 0
    $c['GridDrivers'].SelectedIndex = 0
    $i = 0
    foreach ($tab in (@($c['Tabs'].Items) + @($c['TabImages']))) {
        $i++
        $compact = $i -gt $c['Tabs'].Items.Count
        $c['ChkCompactImages'].IsChecked = $compact
        $c['Tabs'].SelectedItem = $tab
        $win.UpdateLayout()
        # Let bindings, templates and the grids' column fitting run before the picture is taken, and let the
        # page's fade-in and the folds' slide (about 0.2 s) end.
        $win.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        Start-Sleep -Milliseconds 400
        $win.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        $win.UpdateLayout()
        $w = [int]($win.Content.ActualWidth); $h = [int]($win.Content.ActualHeight)
        $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new($w * 2, $h * 2, $renderDpi, $renderDpi, [Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($win)
        $png = [Windows.Media.Imaging.PngBitmapEncoder]::new()
        $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $file = [IO.Path]::Combine($OutDir, ('{0}-{1}.png' -f $i, ($tab.Header -replace '\W+', '-')))
        if ($compact) { $file = [IO.Path]::Combine($OutDir, '2b-Images-compact.png') }
        $fs = [IO.File]::Create($file)
        try { $png.Save($fs) } finally { $fs.Dispose() }
        Write-Host "Saved $file"
    }
    # Deploy Settings scrolled to the end: the wired sign-in.
    $c['Tabs'].SelectedItem = $c['TabSettings']
    $win.UpdateLayout(); $win.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
    $c['ChkNetworkSignIn'].BringIntoView()
    Start-Sleep -Milliseconds 400
    $win.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle); $win.UpdateLayout()
    $w = [int]($win.Content.ActualWidth); $h = [int]($win.Content.ActualHeight)
    $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new($w * 2, $h * 2, $renderDpi, $renderDpi, [Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($win)
    $png = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $file = [IO.Path]::Combine($OutDir, '9b-Deploy-Settings-end.png')
    $fs = [IO.File]::Create($file)
    try { $png.Save($fs) } finally { $fs.Dispose() }
    Write-Host "Saved $file"

} finally { $win.Close() }

# The New... window (Apps and Tasks), once as it opens and once with Find an app online chosen and a search done.
foreach ($shot in @(@{ File = '97-New-item.png'; Online = $false }, @{ File = '97-New-item-online.png'; Online = $true })) {
    $n = New-ConsoleWindow 'NewLibraryItemWindow.xaml'
    $nw = $n.Window; $nc = $n.Controls
    $nw.WindowStartupLocation = 'Manual'; $nw.Left = -6000; $nw.Top = -6000; $nw.ShowInTaskbar = $false; $nw.ShowActivated = $false
    if ($shot.Online) {
        $nc['RdoAppOnline'].IsChecked = $true
        $nc['TxtAppFind'].Text = '7-Zip'
        [void]$nc['CmbAppFound'].Items.Add('7-Zip  (7zip.7zip 24.09)'); $nc['CmbAppFound'].IsEnabled = $true; $nc['CmbAppFound'].SelectedIndex = 0
        $nc['BtnNewAppGo'].Content = 'Add'; $nc['BtnNewAppGo'].IsEnabled = $true
    } else {
        $nc['PnlAppOnline'].Visibility = 'Collapsed'; $nc['BtnNewAppGo'].Content = 'Next...'; $nc['BtnNewAppGo'].IsEnabled = $true
    }
    try {
        $nw.Show(); $nw.UpdateLayout(); $nw.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        Start-Sleep -Milliseconds 400
        $nw.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle); $nw.UpdateLayout()
        $w = [int]($nw.Content.ActualWidth); $h = [int]($nw.Content.ActualHeight)
        $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new($w * 2, $h * 2, 192, 192, [Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($nw.Content)
        $png = [Windows.Media.Imaging.PngBitmapEncoder]::new()
        $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $file = [IO.Path]::Combine($OutDir, $shot.File)
        $fs = [IO.File]::Create($file)
        try { $png.Save($fs) } finally { $fs.Dispose() }
        Write-Host "Saved $file"
    } catch { $global:shotErrors.Add("$($shot.File): $($_.Exception.Message)") } finally { $nw.Close() }
}

# The WinPE deploy wizard (WinForms) as it opens full screen: the template page, then Next to the name page and
# Next to the Confirm page, each drawn once it is idle, then closed.
try {
    Import-Module (Join-Path (Split-Path $console -Parent) 'AnswerFile.psm1') -Force
    Import-Module (Join-Path (Split-Path $console -Parent) 'DeployWizard.psm1') -Force
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $global:wizShotDir = $OutDir
    $timer = New-Object Windows.Forms.Timer -Property @{ Interval = 1500 }
    $timer.add_Tick({
        $this.Stop()
        $f = @([Windows.Forms.Application]::OpenForms)[0]
        $save = {
            param($Form, $Name)
            # A picture of the screen: DrawToBitmap paints sibling panels in the wrong order (the card's edge
            # came out on top of the page). DrawToBitmap stays as the fallback when the screen can't be read.
            [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 300; [Windows.Forms.Application]::DoEvents()
            $bmp = New-Object Drawing.Bitmap($Form.Width, $Form.Height)
            try {
                $Form.Activate(); $Form.Refresh()
                $g = [Drawing.Graphics]::FromImage($bmp)
                try { $g.CopyFromScreen($Form.Location, [Drawing.Point]::Empty, $Form.Size) } finally { $g.Dispose() }
            } catch { $Form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $Form.Width, $Form.Height))) }
            $file = [IO.Path]::Combine($global:wizShotDir, $Name)
            $bmp.Save($file, [Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
            Write-Host "Saved $file"
        }
        try {
            & $save $f '98-WinPE-wizard.png'
            $next = @($f.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq 'Next' })[0]
            $next.PerformClick(); & $save $f '98b-WinPE-wizard-name.png'
            $next.PerformClick(); & $save $f '98c-WinPE-wizard-confirm.png'
        } catch { $global:shotErrors.Add("98-WinPE-wizard pages: $($_.Exception.Message)") }
        $f.Close()
    })
    $timer.Start()
    $hw = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Serial = 'GWHZLG3'; Sku = '0A67' }
    $disk = [pscustomobject]@{ Number = 0; FriendlyName = 'NVMe PC SN730 512GB'; Size = 512GB; BusType = 'NVMe' }
    [void](Show-DeployWizard -Hardware $hw -AnswerFiles @('Windows 11 Finance', 'Windows 11 Lab') -Default 'Windows 11 Finance' -Disks @($disk) `
        -ReadAnswer { param($Name) [pscustomobject]@{ Name = $Name; ImageFile = 'Win11-24H2-Base.wim'; ImageIndex = 1; NamingMode = 'WMI'; Prefix = ''; Membership = 'Domain'; Domain = 'corp.local'
            Workgroup = ''; OrganizationalUnit = 'OU=Laptops,DC=corp,DC=local'; DiskNumber = 0
            Applications = @('7-Zip', 'Chrome', 'Teams', 'VPN client'); Tasks = @('Set power plan'); UILanguage = 'fr-CA'; TimeZone = 'Eastern Standard Time'; Shutdown = $false; Reboot = $true } } `
        -PreparePlan { param($Answer) [pscustomobject]@{ ImagePath = 'E:\Images\Win11-24H2-Base.wim'; DriverPack = 'Dell\Latitude 5521'; AvailableApps = @('7-Zip', 'Chrome', 'Teams', 'VPN client')
            DefaultName = 'GWHZLG3'; TargetDisks = @($disk); ExternalDisks = @(); TargetDisk = $null } })
    $timer.Dispose()
} catch { $global:shotErrors.Add("98-WinPE-wizard.png: $($_.Exception.Message)") }

# The WinPE progress window while the image is applied, at the wizard's picture size (1024 x 768).
try {
    Import-Module (Join-Path (Split-Path $console -Parent) 'DeployProgress.psm1') -Force
    $ui = New-DeployProgressForm
    $ui.Form.FormBorderStyle = 'None'; $ui.Form.StartPosition = 'Manual'; $ui.Form.Bounds = New-Object Drawing.Rectangle(0, 0, 1024, 768)
    Update-DeployProgressLayout -Ui $ui
    $record = [pscustomobject]@{
        state = 'Running'; step = 'Applying the image: 20 %'; percent = 22; maker = 'Lenovo'; model = 'ThinkPad X1 Yoga 1st'; serial = 'R90N2PJE'
        computerName = 'R90N2PJE'; answerFile = 'Default'; image = 'Images\Test.wim'; driverPack = 'Lenovo\ThinkPad X1 Yoga Type 20FQ'
        started = (Get-Date).AddMinutes(-12).AddSeconds(-11).ToString('o'); warnings = @()
    }
    $lines = '02:42:21 Warning: Join account Boreal\image not checked', '02:42:21 Driver catalog match: Lenovo\ThinkPad X1 Yoga Type 20FQ',
        '02:42:29 Template: Default, name R90N2PJE', '02:42:29 Applications: Mozilla-Firefox, VideoLAN-VLC, Zoom', '02:42:29 BitLocker: TPM, XtsAes256, at first boot',
        '02:42:29 ERASE disk: 0: TOSHIBA KSG60ZMV256G M.2 2280 256GB', '02:42:31 Partitioning disk 0', '02:42:40 Applying the image'
    $ui.Form.Show()
    Update-DeployProgressForm -Ui $ui -View (Get-ProgressView -Record $record) -LogLines $lines
    [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 500; $ui.Form.Activate(); $ui.Form.Refresh(); [Windows.Forms.Application]::DoEvents()
    $bmp = New-Object Drawing.Bitmap($ui.Form.Width, $ui.Form.Height)
    try {
        $g = [Drawing.Graphics]::FromImage($bmp)
        try { $g.CopyFromScreen($ui.Form.Location, [Drawing.Point]::Empty, $ui.Form.Size) } finally { $g.Dispose() }
    } catch { $ui.Form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $ui.Form.Width, $ui.Form.Height))) }
    $file = [IO.Path]::Combine($OutDir, '99-WinPE-progress.png')
    $bmp.Save($file, [Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    Write-Host "Saved $file"
    $ui.Form.Close(); $ui.Form.Dispose()
} catch { $global:shotErrors.Add("99-WinPE-progress.png: $($_.Exception.Message)") }

foreach ($m in $global:shotErrors) { Write-Host "ERROR $m" }
if ($global:shotErrors.Count) { Write-Host "$($global:shotErrors.Count) page error(s) while taking the pictures"; exit 1 }
