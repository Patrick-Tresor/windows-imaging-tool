<#
.SYNOPSIS
    Admin console for the imaging tool: images, answer files, applications, driver library, media builder,
    deploy settings, dashboard and logs.
.DESCRIPTION
    Run on a Windows admin PC. Relaunches itself elevated and in STA mode, which WPF and DISM need.
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\src\Console\ImagingConsole.ps1
#>
[CmdletBinding()]
param(
    # Hide this PowerShell's black console window, so only the console's own window shows (ImagingConsole.cmd).
    [switch]$HideConsole
)

# Startup check (tests/ConsoleStartup.Tests.ps1): IMAGING_CONSOLE_SELFTEST names a result file. The console then opens
# as usual but off screen, visits every tab, and closes by itself; every error message goes to that file instead of a
# message box, so the Windows checks catch a console that stops at start.
$script:selfTest = "$env:IMAGING_CONSOLE_SELFTEST"
if ($script:selfTest) { $script:startClock = [Diagnostics.Stopwatch]::StartNew() }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $script:selfTest -and (-not $isAdmin -or [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA')) {
    # The elevated copy runs hidden too: started from a PowerShell prompt, it still opens its own console window.
    Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden',
        '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-HideConsole')
    return
}

# The console's C# types are compiled once and kept (Add-CompiledType), not at every start.
Import-Module (Join-Path $PSScriptRoot 'CompiledType.psm1')

if ($HideConsole) {
    # -WindowStyle Hidden can leave the window up for a moment, or for good when it was opened another way (the .cmd
    # run as administrator from an older copy, a shortcut); hiding it here catches those. Tools the console runs
    # inline (cmd /c, winget, dism) share this hidden window, so they don't flash one either.
    try {
        Add-CompiledType -Namespace ImagingTool -Name ConsoleWindow -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
        $h = [ImagingTool.ConsoleWindow]::GetConsoleWindow()
        if ($h -ne [IntPtr]::Zero) { [void][ImagingTool.ConsoleWindow]::ShowWindow($h, 0) }   # 0 = SW_HIDE
    } catch { }
}

# The console runs inside powershell.exe, so Windows grouped it under PowerShell on the taskbar and showed
# PowerShell's icon. Its own app ID, set before any window opens, gives it a taskbar button of its own that shows
# the window's icon (the logo, Set-ConsoleLogo in XamlWindow.psm1).
try {
    Add-CompiledType -Namespace ImagingTool -Name AppId -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
'@
    [void][ImagingTool.AppId]::SetCurrentProcessExplicitAppUserModelID('ImagingTool.ImagingConsole')
} catch { }

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

# With the console window hidden, an error that stops the console before (or after) its window opens would leave
# nothing on screen. Show it in a message box and keep it in %LOCALAPPDATA%\ImagingConsole\console-error.log, with
# every inner exception (type, message, .NET stack) and the PowerShell stack, so the real cause is in the log and
# not only the line that opened the window.
function Write-ConsoleErrorLog($ErrorRecord) {
    $log = [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'console-error.log')
    $nl = [Environment]::NewLine
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add(('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $ErrorRecord.Exception.Message))
    $where = "$($ErrorRecord.InvocationInfo.PositionMessage)"
    if ($where) { $lines.Add($where) }
    $ex = $ErrorRecord.Exception; $depth = 0
    while ($ex -and $depth -lt 10) {
        $lines.Add(('{0}{1}: {2}' -f ('  ' * $depth), $ex.GetType().FullName, $ex.Message))
        if ($ex.ErrorRecord -and $ex.ErrorRecord.InvocationInfo -and $ex.ErrorRecord -ne $ErrorRecord) {
            $lines.Add("$($ex.ErrorRecord.InvocationInfo.PositionMessage)")
        }
        if ($ex.StackTrace) { $lines.Add("$($ex.StackTrace)") }
        $ex = $ex.InnerException; $depth++
    }
    if ($ErrorRecord.ScriptStackTrace) { $lines.Add('PowerShell stack:'); $lines.Add("$($ErrorRecord.ScriptStackTrace)") }
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($log))
        [IO.File]::AppendAllText($log, (($lines -join $nl) + $nl + $nl))
    } catch { }
    $log
}
function Write-SelfTestLine([string]$Text) {
    if ($script:selfTest) { try { [IO.File]::AppendAllText($script:selfTest, $Text + [Environment]::NewLine) } catch { } }
}
trap {
    $msg = "$($_.Exception.Message)"
    $log = Write-ConsoleErrorLog $_
    if ($script:selfTest) { Write-SelfTestLine "STOPPED: $msg $($_.InvocationInfo.PositionMessage)"; exit 1 }
    try { [void][Windows.MessageBox]::Show("The imaging console stopped: $msg`n`nDetails: $log", 'Imaging Console', 'OK', 'Error') } catch { }
    break
}
$srcDir = Split-Path $PSScriptRoot -Parent
$script:consoleDir = $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'WheelScroll.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'XamlWindow.psm1') -Force
# XamlWindow's own GridFit, here too: the pages re-fit a grid after hiding its empty columns (Update-DataGridFit).
# Not -Force, so it is the same module (with the same pending fits), only made visible here.
Import-Module (Join-Path $PSScriptRoot 'GridFit.psm1')
Import-Module (Join-Path $srcDir 'AnswerFile.psm1') -Force
Import-Module (Join-Path $srcDir 'JsonFile.psm1') -Force
Import-Module (Join-Path $srcDir 'ImageVersions.psm1') -Force
Import-Module (Join-Path $srcDir 'AdkCheck.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DriverPacks.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'DriverReport.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $srcDir 'DeployCommon.psm1') -Function ConvertTo-MakerName   # Computers tab: Dell, not Dell Inc.
Import-Module (Join-Path $srcDir 'DeployStatus.psm1') -Force
Import-Module (Join-Path $srcDir 'AppPack.psm1') -Force
Import-Module (Join-Path $srcDir 'TaskPack.psm1') -Force
Import-Module (Join-Path $srcDir 'VMwareVM.psm1') -Force
Import-Module (Join-Path $srcDir 'CaptureCheck.psm1') -Force
Import-Module (Join-Path $srcDir 'Format.psm1') -Force
Import-Module (Join-Path $srcDir 'MediaContent.psm1') -Force
Import-Module (Join-Path $srcDir 'MediaCopy.psm1') -Force
Import-Module (Join-Path $srcDir 'UsbDisk.psm1') -Force
Import-Module (Join-Path $srcDir 'BuildSteps.psm1') -Force
Import-Module (Join-Path $srcDir 'RemoteReimage.psm1') -Force
Import-Module (Join-Path $srcDir 'ImagingAgent.psm1') -Force
Import-Module (Join-Path $srcDir 'ToolVersion.psm1') -Force
Import-Module (Join-Path $srcDir 'LogProblems.psm1') -Force      # What happened windows (ProblemWindow.ps1)
Import-Module (Join-Path $srcDir 'NetworkSignIn.psm1') -Force   # Deploy Settings wired sign-in
Import-Module (Join-Path $srcDir 'MicrosoftImage.psm1') -Force  # Templates: Windows from Microsoft
Import-Module (Join-Path $srcDir 'SiteCopy.psm1') -Force        # Deploy Settings: site copies
. (Join-Path $PSScriptRoot 'CaptureWizard.ps1')
. (Join-Path $PSScriptRoot 'AnswerEditor.ps1')
. (Join-Path $PSScriptRoot 'ImageVersions.ps1')
. (Join-Path $PSScriptRoot 'UpdateImage.ps1')
. (Join-Path $PSScriptRoot 'DriverDownloader.ps1')
. (Join-Path $PSScriptRoot 'DriverImport.ps1')
. (Join-Path $PSScriptRoot 'DetailsWindow.ps1')
. (Join-Path $PSScriptRoot 'ProblemWindow.ps1')
. (Join-Path $PSScriptRoot 'ReimageWindow.ps1')
. (Join-Path $PSScriptRoot 'NewLibraryItemWindow.ps1')
. (Join-Path $PSScriptRoot 'AppPackEditor.ps1')
. (Join-Path $PSScriptRoot 'TaskEditor.ps1')
. (Join-Path $PSScriptRoot 'BuildProgress.ps1')
. (Join-Path $PSScriptRoot 'RowProgress.ps1')
. (Join-Path $PSScriptRoot 'BackgroundWork.ps1')

$form = New-ConsoleWindow 'MainWindow.xaml'
$window = $form.Window
$ui = $form.Controls

# Windows 11 showed a plain window icon on the taskbar: with its own app ID and no Start menu shortcut, the taskbar
# takes the button's icon from the window's relaunch properties, not from Window.Icon. Give the window the ID, the
# logo as its relaunch icon and ImagingConsole.cmd as its relaunch command (Set-WindowAppIdentity).
$window.Add_SourceInitialized({
    try {
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper $window).Handle
        $repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        Set-WindowAppIdentity -Handle $hwnd -AppId 'ImagingTool.ImagingConsole' -DisplayName 'Imaging Console' `
            -IconPath ([IO.Path]::Combine((Split-Path $PSScriptRoot -Parent), 'Assets', 'logo.ico')) `
            -Command ('"' + [IO.Path]::Combine($repoRoot, 'ImagingConsole.cmd') + '"')
    } catch { }
})

# This copy's version in the header; the Media tab says when a stick was built with an older one (Update-StaleStickNote).
$script:toolVersion = Get-ToolVersion -SourceRoot $srcDir
$ui.TxtToolVersion.Text = if ($script:toolVersion.Release) { $script:toolVersion.Release } else { "version $($script:toolVersion.Text)" }

$config = Get-ConsoleConfig
$script:root = $config.contentRoot
# Driver library rows (ImagingTool.DriverRow, DriverDownloader.ps1): a real .NET type so the editable grid can add rows,
# bind two-way and redraw a row's download progress.
$script:drivers = New-Object 'Collections.ObjectModel.ObservableCollection[ImagingTool.DriverRow]'
# The full, unfiltered rows of each list grid; the "Filter rows" boxes only narrow what the grid shows.
$script:rowsImages = @(); $script:rowsAnswers = @(); $script:rowsLibrary = @()
$script:buildLookup = $null
$script:rowsDrivers = $null; $script:rowsComputers = @()
$script:dashboardLive = @(); $script:dashboardHistory = @()

# Shared helpers, the agents and the content root bar (src\Console\Common), then one file per tab.
. (Join-Path $PSScriptRoot 'Common\Helpers.ps1')
. (Join-Path $PSScriptRoot 'Common\AgentUpdates.ps1')
. (Join-Path $PSScriptRoot 'Common\Inventory.ps1')
. (Join-Path $PSScriptRoot 'Common\ContentRoot.ps1')

# One file per tab (src\Console\Tabs), in the order of the top menu.
. (Join-Path $PSScriptRoot 'Tabs\Images.ps1')
. (Join-Path $PSScriptRoot 'Tabs\AnswerFiles.ps1')
. (Join-Path $PSScriptRoot 'Tabs\AppsAndTasks.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Drivers.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Computers.ps1')
. (Join-Path $PSScriptRoot 'Tabs\ComputersActions.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Media.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Settings.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Dashboard.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Home.ps1')        # after the others: Home reads their rows
. (Join-Path $PSScriptRoot 'Common\Layout.ps1')    # details panels, motion

Update-All

if ($script:selfTest) {
    # Off screen, every tab once (each tab's refresh and first-visit work runs), then closed after the timers ticked.
    $window.WindowStartupLocation = 'Manual'; $window.Left = -20000; $window.Top = -20000; $window.ShowActivated = $false
    # Time WPF through the first layout after each switch. Keep background
    # data loading separate from the time the window takes to respond.
    $window.Add_ContentRendered({ Write-SelfTestLine "TIMING Startup $($script:startClock.ElapsedMilliseconds)" })
    $script:selfTestTabs = @($ui.Tabs.Items | Where-Object { $_ -ne $ui.TabHome }) + @($ui.TabHome)
    $script:selfTestTimings = New-Object 'Collections.Generic.Queue[object]'
    $script:selfTestTimer = [Windows.Threading.DispatcherTimer]::new()
    $script:selfTestTimer.Interval = [timespan]::FromSeconds(1)
    $script:selfTestTimer.Add_Tick({
        if ($script:selfTestTabs.Count) {
            $tab = $script:selfTestTabs[0]; $script:selfTestTabs = @($script:selfTestTabs | Select-Object -Skip 1)
            Write-SelfTestLine "TAB: $($tab.Header)"
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $ui.Tabs.SelectedItem = $tab
            # Queued per tab: a slow layout can let the next tick switch tabs before this callback runs, so it must
            # not read the selected tab or a shared clock then. Callbacks of one priority run in order.
            $script:selfTestTimings.Enqueue([pscustomobject]@{ Name = $tab.Name; Clock = $clock; Handler = $clock.ElapsedMilliseconds })
            [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::ContextIdle, [action]{
                $t = $script:selfTestTimings.Dequeue()
                Write-SelfTestLine "TIMING $($t.Name) $($t.Clock.ElapsedMilliseconds) handler=$($t.Handler)"
            })
        } else {
            $script:selfTestTimer.Stop()
            $window.Close()
        }
    })
    $window.Add_Loaded({ $script:selfTestTimer.Start() })
}
[void]$window.ShowDialog()
Write-SelfTestLine 'CLOSED'
