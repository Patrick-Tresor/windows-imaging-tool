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

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $script:selfTest -and (-not $isAdmin -or [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA')) {
    # The elevated copy runs hidden too: started from a PowerShell prompt, it still opens its own console window.
    Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden',
        '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-HideConsole')
    return
}

if ($HideConsole) {
    # -WindowStyle Hidden can leave the window up for a moment, or for good when it was opened another way (the .cmd
    # run as administrator from an older copy, a shortcut); hiding it here catches those. Tools the console runs
    # inline (cmd /c, winget, dism) share this hidden window, so they don't flash one either.
    try {
        Add-Type -Namespace ImagingTool -Name ConsoleWindow -MemberDefinition @'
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
    Add-Type -Namespace ImagingTool -Name AppId -MemberDefinition @'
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
Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'WheelScroll.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'XamlWindow.psm1') -Force
Import-Module (Join-Path $srcDir 'AnswerFile.psm1') -Force
Import-Module (Join-Path $srcDir 'JsonFile.psm1') -Force
Import-Module (Join-Path $srcDir 'ImageVersions.psm1') -Force
Import-Module (Join-Path $srcDir 'AdkCheck.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DriverPacks.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DriverReport.psm1') -Force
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
Import-Module (Join-Path $srcDir 'ActiveDirectory.psm1') -Force
Import-Module (Join-Path $srcDir 'RemoteReimage.psm1') -Force
Import-Module (Join-Path $srcDir 'ImagingAgent.psm1') -Force
Import-Module (Join-Path $srcDir 'PcHealth.psm1') -Force
Import-Module (Join-Path $srcDir 'ToolVersion.psm1') -Force
Import-Module (Join-Path $srcDir 'NetworkSignIn.psm1') -Force   # Test-WiredSignInEnabled (Deploy Settings)
. (Join-Path $PSScriptRoot 'CaptureWizard.ps1')
. (Join-Path $PSScriptRoot 'AnswerEditor.ps1')
. (Join-Path $PSScriptRoot 'ImageVersions.ps1')
. (Join-Path $PSScriptRoot 'InstalledApps.ps1')
. (Join-Path $PSScriptRoot 'UpdateImage.ps1')
. (Join-Path $PSScriptRoot 'DriverDownloader.ps1')
. (Join-Path $PSScriptRoot 'DriverImport.ps1')
. (Join-Path $PSScriptRoot 'DetailsWindow.ps1')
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

# This copy's version in the header; a stick built with an older one turns the Media tab's stick button into Update (Update-StickButton).
$script:toolVersion = Get-ToolVersion -SourceRoot $srcDir
$ui.TxtToolVersion.Text = if ($script:toolVersion.Release) { $script:toolVersion.Release } else { "version $($script:toolVersion.Text)" }
$script:stickOld = ''   # why the selected stick needs updating

$config = Get-ConsoleConfig
$script:root = $config.contentRoot
# Driver library rows (ImagingTool.DriverRow, DriverDownloader.ps1): a real .NET type so the editable grid can add rows,
# bind two-way and redraw a row's download progress.
$script:drivers = New-Object 'Collections.ObjectModel.ObservableCollection[ImagingTool.DriverRow]'
# The full, unfiltered rows of each list grid; the "Filter rows" boxes only narrow what the grid shows.
$script:rowsImages = @(); $script:rowsAnswers = @(); $script:rowsLibrary = @()
$script:rowsDrivers = $null; $script:rowsAd = @(); $script:rowsDash = @()

#region Helpers

function Set-Status([string]$Text) { $ui.TxtStatus.Text = $Text }

function Show-Error([string]$Text) {
    Set-Status "Error: $Text"
    if ($script:selfTest) { Write-SelfTestLine "ERROR: $Text"; return }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'OK', 'Error') | Out-Null
}

function Confirm-Action([string]$Text) {
    if ($script:selfTest) { Write-SelfTestLine "ASKED: $Text"; return $false }
    [Windows.MessageBox]::Show($window, $Text, 'Imaging Console', 'YesNo', 'Warning') -eq 'Yes'
}

function Select-Folder([string]$Description) {
    $dlg = [Windows.Forms.FolderBrowserDialog]::new()
    $dlg.Description = $Description
    if ($dlg.ShowDialog() -eq 'OK') { $dlg.SelectedPath }
}

function ConvertTo-Arg([string]$Value) {
    # Quotes a path for a command line; a trailing backslash (E:\) must be doubled or it escapes the quote.
    '"' + ($Value -replace '\\$', '\\') + '"'
}

function Invoke-Safely([scriptblock]$Action) {
    # Every button runs through here so one failure shows a message instead of closing the console.
    try { & $Action } catch { Show-Error $_.Exception.Message }
}

function Test-RootReady {
    if (Test-ContentRoot $script:root) { return $true }
    Show-Error 'Choose a content root first (Browse...).'
    $false
}

#endregion

#region Loaders

function Set-ListFilter {
    # Shows the rows of one grid that contain its filter box's text; the full list stays in the $script:rows* variable.
    param([Parameter(Mandatory)]$Grid, [Parameter(Mandatory)]$Rows, $Box)
    $text = if ($Box) { "$($Box.Text)" } else { '' }
    $Grid.ItemsSource = Get-ListFilterSource -Rows $Rows -Text $text
}

$script:imageCompares = @()

function Get-ConfiguredShare {
    # The share in this content root's Deploy Settings, which a WinPE-only stick loads everything from, or ''.
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = Get-DeploySettings -ContentRoot $script:root
    "$($s.share.path)".Trim()
}

$script:agentCache = $null
$script:agentFiles = $null
$script:pendingAgentRefresh = $null
$script:agentRetryAt = [datetime]::MinValue

function Save-ConsoleAgentSnapshot($Folder, $Files, $Rows) {
    $script:agentFiles = [pscustomobject]@{ Folder = $Folder; Cache = $Files }
    $script:agentCache = [pscustomobject]@{ Root = $script:root; Folder = $Folder; At = Get-Date; Rows = @($Rows); Index = Get-AgentCheckInIndex -CheckIns @($Rows) }
}

function Get-ConsoleAgentCheckIns {
    param([switch]$Cached)
    if ($Cached) {
        if ($script:agentCache.Root -eq $script:root) { return $script:agentCache.Rows }
        return
    }
    $folder = Get-DashboardFolder
    if (-not $folder) { return @() }
    $current = $script:agentCache
    if ($current -and $current.Folder -eq $folder -and
        ($script:pendingAgentRefresh -or (Get-Date) -lt $script:agentRetryAt -or ((Get-Date) - $current.At).TotalSeconds -lt 10)) {
        return $current.Rows
    }
    # An explicit action still works on the first visit, before the background snapshot exists.
    $files = if ($script:agentFiles.Folder -eq $folder) { $script:agentFiles.Cache.Clone() } else { @{} }
    $rows = try { @(Get-AgentCheckIns -StatusFolder $folder -Cache $files) } catch { @() }
    Save-ConsoleAgentSnapshot $folder $files $rows
    $rows
}

function Test-AgentFolderChanged($Before, $After) {
    if (@($Before).Count -ne @($After).Count) { return $true }
    $old = (Get-AgentCheckInIndex -CheckIns @($Before)).BySerial
    foreach ($row in $After) {
        $p = $old["$($row.serial)"]
        if (-not $p -or $p.ReceivedAt -ne $row.ReceivedAt -or $p.Online -ne $row.Online) { return $true }
    }
    $false
}

function Start-ConsoleAgentRefresh {
    $root = $script:root
    if (-not $root -or $script:pendingAgentRefresh -or (Get-Date) -lt $script:agentRetryAt) { return }
    $files = if ($script:agentFiles) { $script:agentFiles.Cache.Clone() } else { @{} }
    $script:pendingAgentRefresh = Start-ConsoleCall -Arguments @($srcDir, $root, $script:agentFiles.Folder, $files) -Context $root -Work {
        param($SourceDir, $Root, $PreviousFolder, $Files)
        Import-Module (Join-Path $SourceDir 'Console\ConsoleData.psm1') -DisableNameChecking -ErrorAction Stop
        Import-Module (Join-Path $SourceDir 'DeployStatus.psm1') -DisableNameChecking -ErrorAction Stop
        Import-Module (Join-Path $SourceDir 'ImagingAgent.psm1') -DisableNameChecking -ErrorAction Stop
        $folder = if (Test-ContentRoot $Root) { Get-StatusFolder -ContentRoot $Root -Settings (Get-DeploySettings -ContentRoot $Root) }
        if ($folder -ne $PreviousFolder) { $Files = @{} }
        [pscustomobject]@{ Folder = $folder; Files = $Files; Rows = @(if ($folder) { Get-AgentCheckIns -StatusFolder $folder -Cache $Files }) }
    } -Done {
        param($result, $root)
        $script:pendingAgentRefresh = $null
        if ($script:root -ne $root) { return }
        if ($result.Error) { $script:agentRetryAt = (Get-Date).AddSeconds(15); return }
        $snapshot = $result.Output | Select-Object -Last 1
        if (-not $snapshot) { return }
        $changed = Test-AgentFolderChanged $script:agentCache.Rows $snapshot.Rows
        Save-ConsoleAgentSnapshot $snapshot.Folder $snapshot.Files $snapshot.Rows
        if (-not $changed) { return }
        if ($ui.Tabs.SelectedItem -eq $ui.TabComputers) { Update-AdRowsLive -CachedAgents }
        elseif ($ui.Tabs.SelectedItem -eq $ui.TabDashboard) { Update-DashboardAgentRows @($snapshot.Rows) }
    }
}

# The agent the console has (Get-AgentCodeHash of src): an online agent with other code gets it as a signed update
# job, once per PC while the console runs (Send-AgentUpdates, from the Computers tab and the Dashboard).
$script:agentCode = try { Get-AgentCodeHash -Folder $srcDir } catch { '' }
$script:agentUpdatesSent = @{}
$script:agentUpdateRetryAt = @{}
$script:agentUpdateRoot = ''
function Get-ConsoleKeyId {
    # The id of this content root's agent key (Get-AgentKeyId), '' when it has none yet. Kept per content root.
    $c = $script:consoleKeyId
    if ($c -and $c.Root -eq $script:root -and ((Get-Date) - $c.At).TotalSeconds -lt 30) { return $c.Id }
    $id = try { $k = Get-AgentPublicKey -ContentRoot $script:root; if ($k) { Get-AgentKeyId $k } else { '' } } catch { '' }
    $script:consoleKeyId = [pscustomobject]@{ Root = $script:root; Id = $id; At = Get-Date }
    $id
}
function Send-AgentUpdates([object[]]$CheckIns) {
    # Never fails the page: an update that can't go now is tried at the next refresh (or the next console start).
    try {
        if (-not $script:agentCode -or -not (Test-ContentRoot $script:root)) { return }
        if ($script:agentUpdateRoot -ne $script:root) {
            $script:agentUpdateRoot = $script:root
            $script:agentUpdatesSent.Clear()
            $script:agentUpdateRetryAt.Clear()
        }
        # An agent that trusts another console key would refuse the update: Install agent fixes both.
        $keyId = Get-ConsoleKeyId
        $todo = @(Select-AgentsToUpdate -CheckIns @($CheckIns) -CurrentCode $script:agentCode -Sent $script:agentUpdatesSent | Where-Object { -not (Test-AgentKeyMismatch -Agent $_ -KeyId $keyId) })
        if (-not $todo) { return }
        $folder = Get-DashboardFolder
        $key = Get-AgentSigningKey -ContentRoot $script:root
        if (-not $folder -or -not $key) { return }
        foreach ($a in $todo) {
            # A job already waiting for this PC (a reimage, apps) is left alone: the update goes after it.
            if ([IO.File]::Exists([IO.Path]::Combine((Get-AgentJobFolder -StatusFolder $folder -Serial "$($a.serial)"), 'job.json'))) { continue }
            $serial = "$($a.serial)"
            if ($script:agentUpdateRetryAt[$serial] -gt (Get-Date)) { continue }
            try {
                $null = New-AgentJob -StatusFolder $folder -PrivateKey $key -CheckIn $a -Action update -SourceDir $srcDir -Message 'Agent update'
                $script:agentUpdatesSent[$serial] = $script:agentCode
                $script:agentUpdateRetryAt.Remove($serial)
                Set-Status "Sent $($a.computerName) the new agent ($script:agentCode)."
            } catch {
                $script:agentUpdateRetryAt[$serial] = (Get-Date).AddSeconds(30)
                Set-Status "Could not send $($a.computerName) the new agent: $($_.Exception.Message)"
            }
        }
    } catch { }
}

function Update-All {
    $ui.TxtRoot.Text = $script:root
    Update-Answers; Update-Images; Update-Library; Update-Drivers; Update-Settings; Update-Computers; Update-Dashboard
    Set-Status $(if (Test-ContentRoot $script:root) { "Loaded $($script:root)" } else { 'Choose a content root to start' })
}

#endregion

#region Content root

$ui.BtnShowProgress.Add_Click({ Invoke-Safely { Show-ProgressWindows } })

$ui.BtnOpenRoot.Add_Click({ Invoke-Safely { if (Test-RootReady) { Invoke-Item $script:root } } })

$ui.BtnBrowseRoot.Add_Click({ Invoke-Safely {
    $path = Select-Folder 'Choose the content root: a USB DEPLOY volume, a local folder, or the network share'
    if (-not $path) { return }
    # A new folder becomes a content root right away (nothing existing is overwritten).
    $created = -not (Test-ContentRoot $path)
    if ($created) { Initialize-ContentRoot -Path $path }
    # Keeps the rest of console.json (the Computers tab's Active Directory settings).
    $cfg = Get-ConsoleConfig
    $cfg | Add-Member -NotePropertyName contentRoot -NotePropertyValue $path -Force
    Save-ConsoleConfig $cfg
    if ($path -ne $script:root) {
        Stop-AdSearch
        Stop-AdOnlineCheck
        Stop-ConsoleCall $script:pendingAgentRefresh
        Stop-ConsoleCall $script:stickComparison
        $script:pendingAgentRefresh = $null
        $script:stickComparison = $null
        $script:agentRetryAt = [datetime]::MinValue
        $script:adRows = @()
        $script:adOnline = @{}
        $script:adAutoTried = $false
        $script:dashLastStates = $null
    }
    $script:root = $path
    Update-All
    Update-StickButton
    if ($created) { Set-Status "Created the content folders (Images, Drivers, AnswerFiles, Applications, Tasks, config, Logs) in $path" }
} })

#endregion

# One file per tab (src\Console\Tabs), in the order of the side bar.
. (Join-Path $PSScriptRoot 'Tabs\Images.ps1')
. (Join-Path $PSScriptRoot 'Tabs\AnswerFiles.ps1')
. (Join-Path $PSScriptRoot 'Tabs\AppsAndTasks.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Drivers.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Computers.ps1')
. (Join-Path $PSScriptRoot 'Tabs\ComputersActions.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Media.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Settings.ps1')
. (Join-Path $PSScriptRoot 'Tabs\Dashboard.ps1')


Update-All
Invoke-Safely { Initialize-WinPEPassword }
Invoke-Safely { Update-AdkStatus | Out-Null }
if ($script:selfTest) {
    # Off screen, every tab once (each tab's refresh and first-visit work runs), then closed after the timers ticked.
    $window.WindowStartupLocation = 'Manual'; $window.Left = -20000; $window.Top = -20000; $window.ShowActivated = $false
    $script:selfTestTabs = @($ui.Tabs.Items)
    $script:selfTestTimer = [Windows.Threading.DispatcherTimer]::new()
    $script:selfTestTimer.Interval = [timespan]::FromSeconds(1)
    $script:selfTestTimer.Add_Tick({
        if ($script:selfTestTabs.Count) {
            $tab = $script:selfTestTabs[0]; $script:selfTestTabs = @($script:selfTestTabs | Select-Object -Skip 1)
            Write-SelfTestLine "TAB: $($tab.Header)"
            $ui.Tabs.SelectedItem = $tab
        } else {
            $script:selfTestTimer.Stop()
            $window.Close()
        }
    })
    $window.Add_Loaded({ $script:selfTestTimer.Start() })
}
[void]$window.ShowDialog()
Write-SelfTestLine 'CLOSED'
