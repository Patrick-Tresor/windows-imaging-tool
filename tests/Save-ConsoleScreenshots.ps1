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
    [pscustomobject]@{ Name = 'Win11-24H2-Base.wim'; UsedBy = 'Windows 11 Finance, Windows 11 Lab'; SizeGB = 21.5; Versions = 2; Modified = [datetime]'2026-11-28 14:10'; Updated = 'November 2026 update'; UpdatedWarn = $false; Indexes = '1: Windows 11 Enterprise'; Status = '' }
    [pscustomobject]@{ Name = 'Win10-22H2.wim'; UsedBy = 'Windows 10 Shop floor'; SizeGB = 17.2; Versions = 0; Modified = [datetime]'2026-10-02 09:30'; Updated = '2 months old'; UpdatedWarn = $true; Indexes = '1: Windows 10 Pro'; Status = '' })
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
$c['GridAd'].ItemsSource = @(
    [pscustomobject]@{ Name = 'GWHZLG3'; IpAddress = '10.10.64.51'; OUPath = 'corp.local/Workstations/Finance'; OperatingSystem = 'Windows 11 Enterprise'; LastLogonText = '2026-12-03'
        Agent = 'v1.71, seen 2 min ago'; AgentDetail = ''; Health = 'OK'; HealthWarn = $false; Updates = 'Up to date'; UpdatesWarn = $false; Warranty = '2028-05-01'; WarrantyWarn = $false; Reimage = ''; Description = 'Finance laptop' }
    [pscustomobject]@{ Name = 'DPF5VT945'; IpAddress = '10.10.64.77'; OUPath = 'corp.local/Workstations/Lab'; OperatingSystem = 'Windows 10 Pro'; LastLogonText = '2026-11-30'
        Agent = 'No agent'; AgentDetail = ''; Health = 'Disk 91% full'; HealthWarn = $true; Updates = '3 missing'; UpdatesWarn = $true; Warranty = '2026-12-20'; WarrantyWarn = $true; Reimage = ''; Description = '' })
$c['GridDash'].ItemsSource = @(
    [pscustomobject]@{ ComputerName = 'GWHZLG3'; Model = 'Latitude 5521'; IpAddress = '10.10.64.51'; LastSeenText = '1 min ago'; State = 'Running'; Percent = 40; StatusText = 'Applying the image'; StatusTip = ''; Result = ''; ResultText = ''; ResultState = ''; Started = [datetime]'2026-12-04 10:00'; Duration = '12 min' }
    [pscustomobject]@{ ComputerName = 'T14-0042'; Model = 'ThinkPad T14 Gen 6'; IpAddress = '10.10.64.90'; LastSeenText = '20 min ago'; State = 'Succeeded'; Percent = 100; StatusText = 'Done'; StatusTip = ''; Result = 'Ready'; ResultText = ''; ResultState = 'Ready'; Started = [datetime]'2026-12-04 08:40'; Duration = '41 min' })
$c['TxtDashRunning'].Text = '1'; $c['TxtDashSucceeded'].Text = '1'; $c['TxtDashTotal'].Text = '2'
$c['TxtDashVerdict'].Text = 'Select a PC to see its details.'
$c['CmbUsb'].ItemsSource = @([pscustomobject]@{ Label = 'Disk 2: Kingston DataTraveler 3.0 (57.7 GB)' }); $c['CmbUsb'].SelectedIndex = 0
$c['LstMediaAnswers'].ItemsSource = @([pscustomobject]@{ Label = 'Windows 11 Finance (Win11-24H2-Base.wim)' }, [pscustomobject]@{ Label = 'Windows 11 Lab (Win11-24H2-Base.wim)' })
$c['LstMediaPacks'].ItemsSource = @([pscustomobject]@{ Label = 'Dell Latitude 5521' }, [pscustomobject]@{ Label = 'Lenovo ThinkPad T14 Gen 6' })
$c['TxtAdk'].Text = 'Windows ADK and the WinPE add-on are installed.'
$c['BrdAdk'].Background = $win.FindResource('SuccessSoftBrush'); $c['BrdAdk'].BorderBrush = $win.FindResource('SuccessLineBrush')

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
