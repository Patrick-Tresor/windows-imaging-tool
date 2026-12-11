# Saves a picture of every page of the admin console, filled with made-up rows, so a layout change can be looked at
# before it is merged. CI runs it and keeps the pictures as the run's "console-screenshots" artifact.
# Not a test (Run-All.ps1 runs only *.Tests.ps1). Run on Windows: powershell -STA -File tests/Save-ConsoleScreenshots.ps1 -OutDir shots

param([string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) 'console-screenshots'), [int]$Width = 1240, [int]$Height = 760)

$ErrorActionPreference = 'Stop'
$console = Join-Path (Split-Path $PSScriptRoot -Parent) 'src/Console'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Import-Module (Join-Path $console 'XamlWindow.psm1') -Force
[void][IO.Directory]::CreateDirectory($OutDir)

$ui = New-ConsoleWindow 'MainWindow.xaml'
$win = $ui.Window; $c = $ui.Controls
$win.WindowStartupLocation = 'Manual'; $win.Left = -6000; $win.Top = -6000; $win.ShowInTaskbar = $false; $win.ShowActivated = $false
$win.Width = $Width; $win.Height = $Height

$c['TxtToolVersion'].Text = 'v1.71 (2026-12-04)'
$c['TxtRoot'].Text = '\\SERVER01\Deploy'
$c['TxtStatus'].Text = 'Loaded \\SERVER01\Deploy'
$c['GridImages'].ItemsSource = @(
    [pscustomobject]@{ Name = 'Win11-24H2-Base.wim'; UsedBy = 'Windows 11 Finance, Windows 11 Lab'; SizeGB = 21.5; Versions = 2; Updated = 'November 2026 update'; UpdatedWarn = $false; Indexes = '1: Windows 11 Enterprise'; Status = '' }
    [pscustomobject]@{ Name = 'Win10-22H2.wim'; UsedBy = 'Windows 10 Shop floor'; SizeGB = 17.2; Versions = 0; Updated = '2 months old'; UpdatedWarn = $true; Indexes = '1: Windows 10 Pro'; Status = '' })
$c['GridDrivers'].ItemsSource = @(
    [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Sku = '0A62'; MachineType = ''; ModelPattern = ''; Path = 'Dell\Latitude 5521'; Status = '' }
    [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14 Gen 6'; Sku = ''; MachineType = '21QC'; ModelPattern = ''; Path = 'Lenovo\ThinkPad T14 Gen 6'; Status = '' }
    [pscustomobject]@{ Maker = 'HP'; Model = 'EliteBook 840 G9'; Sku = '896D'; MachineType = ''; ModelPattern = 'HP EliteBook 840 G9*'; Path = 'HP\EliteBook 840 G9'; Status = '' })
$c['GridLibrary'].ItemsSource = @(
    [pscustomobject]@{ Name = '7-Zip'; Kind = 'Application'; Runs = 'First boot'; Detail = 'Downloads from 7-zip.org'; For = 'All PCs'; UsedBy = 'Windows 11 Finance'; Status = 'Ready' }
    [pscustomobject]@{ Name = 'Set power plan'; Kind = 'Task'; Runs = 'FIRSTBOOT'; Detail = 'set_power_config.ps1'; For = 'Laptops'; UsedBy = 'Windows 11 Lab'; Status = 'Ready (no detection)' })
$c['GridAnswers'].ItemsSource = @(
    [pscustomobject]@{ Name = 'Windows 11 Finance'; Mode = 'Domain'; Image = 'Win11-24H2-Base.wim'; Apps = 4; Joins = 'corp.local/Finance'; Status = 'Ready' }
    [pscustomobject]@{ Name = 'Windows 11 Lab'; Mode = 'Workgroup'; Image = 'Win11-24H2-Base.wim'; Apps = 2; Joins = 'LAB'; Status = 'Ready' })
$c['GridComputers'].ItemsSource = @(
    [pscustomobject]@{ Name = 'GWHZLG3'; IpAddress = '10.10.64.51'; OUPath = 'corp.local/Workstations/Finance'; OperatingSystem = 'Windows 11 Enterprise'; LastSeenText = '2 min ago'
        Agent = 'v1.71, seen 2 min ago'; AgentDetail = ''; Health = 'OK, battery 92%'; HealthWarn = $false; Reimage = ''; Model = 'Dell Inc. Latitude 5521' }
    [pscustomobject]@{ Name = 'DPF5VT945'; IpAddress = '10.10.64.77'; OUPath = 'corp.local/Workstations/Lab'; OperatingSystem = 'Windows 10 Pro'; LastSeenText = 'Yesterday 16:40'
        Agent = 'v1.71, off (seen yesterday 16:40)'; AgentDetail = ''; Health = 'C: 6 GB free, updates behind'; HealthWarn = $true; Reimage = ''; Model = 'HP EliteBook 840 G8' })
$c['GridDash'].ItemsSource = @(
    [pscustomobject]@{ ComputerName = 'GWHZLG3'; Model = 'Latitude 5521'; IpAddress = '10.10.64.51'; LastSeenText = '1 min ago'; State = 'Running'; Percent = 40; ProgressValue = [double]40; StatusText = 'Applying the image'; StatusTip = ''; Result = ''; ResultText = ''; ResultState = ''; Started = [datetime]'2026-12-04 10:00'; Duration = '12 min' }
    [pscustomobject]@{ ComputerName = 'ELB-017'; Model = 'EliteBook 840 G9'; IpAddress = '10.10.64.78'; LastSeenText = '3 min ago'; State = 'Not ready'; Percent = 100; StatusText = 'Not ready'; Result = 'Not ready: VPN client failed'; ResultState = 'NotReady'; Started = [datetime]'2026-12-04 09:10'; Duration = '36 min' }
    [pscustomobject]@{ ComputerName = 'T14-0042'; Model = 'ThinkPad T14 Gen 6'; IpAddress = '10.10.64.90'; LastSeenText = '20 min ago'; State = 'Succeeded'; Percent = 100; StatusText = 'Succeeded'; StatusTip = ''; Result = 'Ready'; ResultText = ''; ResultState = 'Ready'; Started = [datetime]'2026-12-04 08:40'; Duration = '41 min' })
$counts = @{ All = 3; Running = 1; Succeeded = 1; Warning = 0; Attention = 1; History = 24 }
foreach ($tile in $c['LstDashStatus'].Items) { [Windows.Automation.AutomationProperties]::SetItemStatus($tile, [string]$counts[[string]$tile.Tag]) }
$c['TxtDashRefresh'].Text = 'Updated 10:12:34'
$c['GridDash'].SelectedIndex = 1
$c['TxtDashVerdict'].Text = 'ELB-017 (EliteBook 840 G9) - Not ready: VPN client failed'
$c['TxtDashInfo'].Text = 'Answer file Windows 11 Finance    Checked 2026-12-04 09:46'
$c['PnlDashDetails'].Visibility = 'Visible'
$c['DashDetailsSplitter'].Visibility = 'Visible'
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
$c['TxtAdk'].Text = 'Windows ADK and the WinPE add-on are installed.'
$c['BrdAdk'].Background = $win.FindResource('SuccessSoftBrush'); $c['BrdAdk'].BorderBrush = $win.FindResource('SuccessLineBrush')
$c['BtnAdkDownload'].Visibility = 'Collapsed'
$c['TxtUsbMode'].Text = 'Disk 2: Kingston DataTraveler 3.0 (57.7 GB) will be erased before building.'
$c['TxtUsbMode'].Foreground = $win.FindResource('WarningBrush')
$c['BtnBuild'].Content = 'Erase and build...'
$c['BtnBuild'].IsEnabled = $true

$win.Show()
try {
    $i = 0
    foreach ($tab in @($c['Tabs'].Items)) {
        $i++
        $c['Tabs'].SelectedItem = $tab
        $win.UpdateLayout()
        # Let bindings, templates and the grids' column fitting run before the picture is taken.
        $win.Dispatcher.Invoke([action]{ }, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        $win.UpdateLayout()
        $w = [int]($win.Content.ActualWidth); $h = [int]($win.Content.ActualHeight)
        $bmp = [Windows.Media.Imaging.RenderTargetBitmap]::new($w * 2, $h * 2, 192, 192, [Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($win)
        $png = [Windows.Media.Imaging.PngBitmapEncoder]::new()
        $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $file = [IO.Path]::Combine($OutDir, ('{0}-{1}.png' -f $i, ($tab.Header -replace '\W+', '-')))
        $fs = [IO.File]::Create($file)
        try { $png.Save($fs) } finally { $fs.Dispose() }
        Write-Host "Saved $file"
    }
} finally { $win.Close() }
