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
. (Join-Path $PSScriptRoot 'NewAppWindow.ps1')
. (Join-Path $PSScriptRoot 'AppPackEditor.ps1')
. (Join-Path $PSScriptRoot 'TaskEditor.ps1')
. (Join-Path $PSScriptRoot 'BuildProgress.ps1')
. (Join-Path $PSScriptRoot 'RowProgress.ps1')

$form = New-ConsoleWindow 'MainWindow.xaml'
$window = $form.Window
$ui = $form.Controls

# This copy's version in the header; a stick built with an older one turns the Media tab's stick button into Update (Update-StickButton).
$script:toolVersion = Get-ToolVersion -SourceRoot $srcDir
$ui.TxtToolVersion.Text = if ($script:toolVersion.Release) { $script:toolVersion.Release } else { "version $($script:toolVersion.Text)" }
$script:stickOld = ''   # why the plugged-in stick needs updating, '' when none does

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

function Update-Images {
    if (-not (Test-ContentRoot $script:root)) { $script:rowsImages = @(); $ui.GridImages.ItemsSource = $null; return }
    $usage = Get-ImageUsage -ContentRoot $script:root
    $script:rowsImages = @(Get-ImageList -ContentRoot $script:root | ForEach-Object {
        $_ | Add-Member -NotePropertyName UsedBy -NotePropertyValue ($(if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' })) -PassThru
    })
    $ui.GridImages.ItemsSource = $script:rowsImages
    # A capture, update or rollback running now shows in its image's Status (a captured image not here yet: a row on top).
    Update-ImageRowJobs
}

function Update-Answers {
    # @() outside the if: an if statement unrolls its output, so one answer file would come back as a lone object.
    $rows = @(if (Test-ContentRoot $script:root) { Get-AnswerFileRows -ContentRoot $script:root })
    $script:rowsAnswers = $rows
    $ui.GridAnswers.ItemsSource = $script:rowsAnswers
    $ui.TxtAnswerIssues.Text = ''; $ui.TxtAnswerIssues.Visibility = 'Collapsed'
    Update-MediaAnswers
    Update-ScanTip
}

function Update-ScanTip {
    # Defender exclusions for the build folders: the console adds them itself (Add-ScanExclusions.ps1, hidden, once
    # per set of folders) and the Media tab's tip shows only when Windows refused, with the folders to add by hand.
    $root = if (Test-ContentRoot $script:root) { $script:root } else { '' }
    $todo = @(Get-ScanExclusionTodo -ContentRoot $root)
    $key = $todo -join '|'
    $show = $false
    if ($todo.Count -and -not $script:scanRun) {
        if ($script:scanTriedKey -ne $key) { $script:scanTriedKey = $key; Start-ScanExclusions $todo }
        else { $show = $true }
    }
    $tip = if ($show) { Get-ScanExclusionTip -ContentRoot $root -Reason $script:scanFailReason }
    $ui.BdrScanTip.Visibility = if ($tip) { 'Visible' } else { 'Collapsed' }
    $ui.TxtScanTip.Text = if ($tip) { $tip.Text } else { '' }
}

function Start-ScanExclusions([string[]]$Folders) {
    if ($script:selfTest) { return }   # never change Defender on a test machine
    $id = [guid]::NewGuid().ToString('N')
    $logDir = [IO.Path]::Combine($(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $env:TEMP }), 'ImagingConsole', 'Logs')
    $run = @{ Folders = $Folders; ResultPath = [IO.Path]::Combine($env:TEMP, "scan-exclusions-$id.json")
        LogPath = [IO.Path]::Combine($logDir, 'defender-exclusions.log'); Started = Get-Date; Proc = $null }
    try {
        $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg (Join-Path $srcDir 'Add-ScanExclusions.ps1')),
            '-Folder', (ConvertTo-Arg ($Folders -join '|')), '-ResultPath', (ConvertTo-Arg $run.ResultPath), '-LogPath', (ConvertTo-Arg $run.LogPath))
        $run.Proc = Start-Process powershell.exe -ArgumentList $runArgs -WindowStyle Hidden -PassThru
        $null = $run.Proc.Handle   # PowerShell 5.1 only keeps HasExited if the handle was read
        $script:scanRun = $run
        $script:scanTimer.Start()
    } catch { $script:scanFailReason = 'the helper script could not start (Defender may have blocked it)' }
}

function Complete-ScanExclusions {
    $run = $script:scanRun
    if (-not $run) { $script:scanTimer.Stop(); return }
    if (-not $run.Proc.HasExited) {
        if (((Get-Date) - $run.Started).TotalMinutes -lt 2) { return }
        try { $run.Proc.Kill() } catch { }
    }
    $script:scanTimer.Stop()
    $script:scanRun = $null
    $r = Read-ScanExclusionResult -Path $run.ResultPath
    try { [IO.File]::Delete($run.ResultPath) } catch { }
    if ($r.Ok) {
        $script:scanFailReason = $null
        Save-ConsoleConfig (Add-ScanExclusionsDone -Config (Get-ConsoleConfig) -Folders $run.Folders)
        if (@($r.Added).Count) { Set-Status 'Microsoft Defender now skips the build folders, so builds and captures are faster.' }
    }
    else { $script:scanFailReason = "$($r.Message)" }
    Update-ScanTip
}

$script:scanRun = $null
$script:scanTriedKey = ''
$script:imageCompares = @()   # Compare with current runs whose changes show when they end (ImageVersions.ps1)
$script:scanFailReason = $null
$script:scanTimer = [Windows.Threading.DispatcherTimer]::new()
$script:scanTimer.Interval = [timespan]::FromSeconds(1)
$script:scanTimer.Add_Tick({ try { Complete-ScanExclusions } catch { $script:scanTimer.Stop(); $script:scanRun = $null; Set-Status "Defender exclusions: $($_.Exception.Message)" } })

function Update-MediaPacks {
    # The Media tab's driver pack list: keeps what was checked or unchecked by hand; a pack that is new since last
    # time is checked when a PC you have uses it (the Dashboard's deployments and the agents' check-ins,
    # Get-FleetDriverPackPaths), or always when no PC is known yet.
    $old = @{}
    foreach ($i in @($ui.LstMediaPacks.Items)) { $old[$i.Path] = $ui.LstMediaPacks.SelectedItems.Contains($i) }
    $packs = @(if (Test-ContentRoot $script:root) { Get-MediaDriverPacks -ContentRoot $script:root })
    $fleet = @(if ($packs) { try { Get-FleetDriverPackPaths -ContentRoot $script:root -StatusFolder (Get-DashboardFolder) } catch { } })
    $ui.LstMediaPacks.ItemsSource = $packs
    foreach ($p in $packs) {
        $want = if ($old.ContainsKey($p.Path)) { $old[$p.Path] } else { -not $fleet -or $p.Path -in $fleet }
        if ($want) { [void]$ui.LstMediaPacks.SelectedItems.Add($p) }
    }
    Update-MediaPackTotal
}

function Update-MediaPackTotal {
    $all = @($ui.LstMediaPacks.Items)
    $picked = @($ui.LstMediaPacks.SelectedItems)
    $size = [int64](($picked | Measure-Object Size -Sum).Sum)
    $ui.TxtMediaPacks.Text = if (-not $all) { 'No driver packs in the catalog yet.' }
                             else { '{0} of {1} packs, {2:N1} GB' -f $picked.Count, $all.Count, ($size / 1GB) }
}

function Update-MediaAnswers {
    # The Media tab's answer file list: keeps what was unchecked, checks answer files that are new since last time.
    $old = @{}
    foreach ($i in @($ui.LstMediaAnswers.Items)) { $old[$i.Name] = $ui.LstMediaAnswers.SelectedItems.Contains($i) }
    $choices = @(if (Test-ContentRoot $script:root) { Get-MediaAnswerChoices -ContentRoot $script:root })
    $ui.LstMediaAnswers.ItemsSource = $choices
    foreach ($c in $choices) {
        if (-not $old.ContainsKey($c.Name) -or $old[$c.Name]) { [void]$ui.LstMediaAnswers.SelectedItems.Add($c) }
    }
    Update-MediaKind
}

function Get-MediaShare {
    # The share in this content root's Deploy Settings, which a WinPE-only stick loads everything from, or ''.
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $s = try { Get-DeploySettings -ContentRoot $script:root } catch { $null }
    if ($s) { "$($s.share.path)".Trim() } else { '' }
}

function Update-MediaKind {
    # Full stick: answer file and driver pack lists. WinPE only: no lists, the share it loads everything from instead.
    $fromShare = $ui.RdoMediaShare.IsChecked -eq $true
    $vis = if ($fromShare) { 'Collapsed' } else { 'Visible' }
    foreach ($n in 'LblMediaAnswers', 'PnlMediaAnswers', 'LblMediaPacks', 'PnlMediaPacks') { $ui[$n].Visibility = $vis }
    $share = Get-MediaShare
    $ui.TxtMediaShare.Visibility = if ($fromShare) { 'Visible' } else { 'Collapsed' }
    $ui.TxtMediaShare.Text = if (-not $share) { 'No network share yet: set it on the Deploy Settings tab first.' }
        else { "At deploy, WinPE maps $share and shows every answer file there, with the images, drivers and apps on that share. Build it on any PC; only the WinPE password and the Deploy Settings go on the stick." }
}

function Update-Drivers {
    $script:driversEdited = $false
    $script:drivers.Clear()
    if (Test-ContentRoot $script:root) {
        foreach ($r in Get-DriverCatalogRows -ContentRoot $script:root) {
            $row = New-Object ImagingTool.DriverRow
            foreach ($p in 'Maker', 'Model', 'Sku', 'MachineType', 'ModelPattern', 'Path', 'Status') { $row.$p = $r.$p }
            $script:drivers.Add($row)
        }
        # Models PCs were deployed with (or check in with) that have no pack: "Not in library" rows on top, before the
        # downloads, so a download for one of them shows on its row (Patrick, 2026-12-06: no Unknown models panel).
        Add-UnknownModelRows
        Show-DriverPackUpdates
        Start-DriverUpdateCheck
    }
    # Packs downloading now show in their rows again (a new row on top for a model not in the library yet).
    Update-DriverDownloadRows
    $script:rowsDrivers = $script:drivers
    Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers
    Show-DriverUpdateBanner   # after the download rows: a pack downloading now is not offered again
    Update-MediaPacks
}

function Add-UnknownModelRows {
    # One row per model deployed (or checking in through the agent) without its driver pack: Status "Not in library".
    # Not saved in the catalog (IsDownloadEntry); the background check finds each one's pack and downloads it once a
    # day at most (Start-MissingDriverDownloads), then the library refresh shows the real row. Right-click:
    # No pack needed, for a model that deploys fine with Windows inbox drivers.
    $unknown = @(try { Get-UnknownModels -ContentRoot $script:root } catch { })
    foreach ($m in @($unknown | Where-Object { "$($_.Drivers)" -ne 'Folder missing' })) {
        $row = New-Object ImagingTool.DriverRow
        $row.Maker = "$($m.Maker)"; $row.Model = "$($m.Model)"; $row.Sku = "$($m.Sku)"; $row.MachineType = "$($m.MachineType)"
        $row.Status = "Not in library ($($m.PCs) PC$(if ($m.PCs -ne 1) { 's' }))"
        $row.StatusTip = "Deployed without its driver pack ($($m.Drivers)): $($m.Computers). The console looks for its pack at the maker and downloads it by itself. Right-click: No pack needed, when Windows inbox drivers are enough."
        $row.IsDownloadEntry = $true
        $row.UnknownModel = $m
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
    Set-Status "$($rows.Count) model(s) set to Windows inbox drivers"
}

function Update-Settings {
    if (-not (Test-ContentRoot $script:root)) { return }
    $s = Get-DeploySettings -ContentRoot $script:root
    $v = Get-DeploySettingsView -ContentRoot $script:root
    $ui.TxtSharePath.Text = $v.SharePath
    $ui.TxtShareUser.Text = $v.ShareUser
    $ui.PwdShare.Password = ''
    $script:sharePwSaved = $v.PasswordSaved
    $script:sharePwOtherKey = $v.PasswordOtherKey
    $ui.TxtShareTest.Text = ''
    $ui.TxtSettingsProblem.Text = ''
    $c = if ($s.PSObject.Properties['checks'] -and $s.checks) { $s.checks } else { [pscustomobject]@{} }
    $get = { param($name, $default) if ($c.PSObject.Properties[$name] -and "$($c.$name)" -ne '') { $c.$name } else { $default } }
    $ui.TxtCheckIgnore.Text = @(& $get 'ignoreDevices' @()) -join '; '
    $ui.TxtAdServer.Text = "$((Get-AdSettings).server)"
    $max = if ($s.PSObject.Properties['share'] -and $s.share -and $s.share.PSObject.Properties['maxDeploysAtOnce']) { [int]"$($s.share.maxDeploysAtOnce)" } else { 0 }
    $ui.TxtMaxAtOnce.Text = if ($max -gt 0) { "$max" } else { '' }
    $ui.ChkNetworkSignIn.IsChecked = Test-WiredSignInEnabled $s
    $keep = Get-VersionsToKeep -ContentRoot $script:root
    $ui.TxtVersionsToKeep.Text = if ($keep -gt 0) { "$keep" } else { '' }
    # 5. Message when a deploy ends.
    $n = if ($s.PSObject.Properties['notify'] -and $s.notify) { $s.notify } else { [pscustomobject]@{} }
    $nget = { param($k) if ($n.PSObject.Properties[$k] -and $null -ne $n.$k) { "$($n.$k)" } else { '' } }
    $ui.CmbNotifyOnly.SelectedIndex = if ((& $nget 'only') -eq 'all') { 1 } else { 0 }
    $ui.TxtNotifyTeams.Text = & $nget 'teamsWebhook'
    $ui.TxtNotifyTo.Text = & $nget 'to'
    $port = & $nget 'smtpPort'
    $ui.TxtNotifySmtp.Text = (& $nget 'smtpServer') + $(if ((& $nget 'smtpServer') -and $port -and $port -ne '25') { ":$port" } else { '' })
    $ui.TxtNotifyFrom.Text = & $nget 'from'
    $ui.TxtNotifyTest.Text = ''
    # One setting for every deploy-ended message (Patrick, 2026-12-06): Teams/mail when deploy-settings has a
    # "notify"; otherwise this PC's notices, unless console.json says "off".
    $ui.CmbNotifyWhere.SelectedIndex = if ($s.PSObject.Properties['notify'] -and $s.notify) { 1 } elseif ($script:deployNoticesOff) { 2 } else { 0 }
    Update-NotifyWhere
    # More settings (PCs at once, 802.1X, driver check, messages) starts folded: most sites never change them.
    $ui.ExpSettingsMore.IsExpanded = $false
    Update-SettingsState
}

function Get-NotifyWhere { "$($ui.CmbNotifyWhere.SelectedItem.Tag)" }

function Update-NotifyWhere {
    # The Teams and mail boxes and the test button only show for "in Teams or by mail".
    $ui.GrdNotifyRemote.Visibility = if ((Get-NotifyWhere) -eq 'all') { 'Visible' } else { 'Collapsed' }
}

function Get-NotifyPage {
    # The page's message boxes as deploy-settings "notify" (ConvertTo-NotifySettings): Settings and Problems. Nothing
    # unless Tell me is "in Teams or by mail": Save then drops "notify".
    if ((Get-NotifyWhere) -ne 'all') { return [pscustomobject]@{ Settings = $null; Problems = @() } }
    ConvertTo-NotifySettings -Only "$($ui.CmbNotifyOnly.SelectedItem.Tag)" -TeamsUrl $ui.TxtNotifyTeams.Text -To $ui.TxtNotifyTo.Text `
        -SmtpServer $ui.TxtNotifySmtp.Text -From $ui.TxtNotifyFrom.Text
}

function Update-SettingsState {
    # Greys out the account without a share, and says whether the share password is saved.
    $share = [bool]$ui.TxtSharePath.Text.Trim()
    $ui.PnlShareAccount.IsEnabled = $share
    $ui.PnlShareAccount.Opacity = if ($share) { 1 } else { 0.5 }
    $ui.TxtSharePwState.Text = if ($ui.PwdShare.Password) { 'New password, saved when you click Save.' }
                               elseif ($script:sharePwSaved) { 'Password saved.' }
                               elseif ($script:sharePwOtherKey) { 'Saved with the old content root''s key: type it again and Save.' }
                               elseif ($ui.TxtShareUser.Text.Trim()) { 'No password saved yet.' }
                               else { '' }
}

function Get-DashboardFolder {
    if (-not (Test-ContentRoot $script:root)) { return $null }
    Get-StatusFolder -ContentRoot $script:root -Settings (Get-DeploySettings -ContentRoot $script:root)
}

function Import-StickDashboard([string]$Folder) {
    # PCs deployed from a USB stick with no network folder to report to left their status on the stick: move it into
    # the dashboard whenever a DEPLOY stick is plugged into this PC. Never fails the refresh.
    $n = 0
    foreach ($stick in Get-DeployStickRoots) {
        try { $n += Import-StickDeployStatus -StickRoot $stick -Folder $Folder -LogFolder (Join-Path $script:root 'Logs') }
        catch { Set-Status "Could not read the deployments on the USB stick $stick : $($_.Exception.Message)" }
    }
    if ($n) {
        Set-Status "Added $n deployment(s) from the USB stick to the dashboard"
    }
}

$script:agentCache = $null
$script:agentFiles = $null
$script:agentStamp = ''
$script:agentStampPause = [datetime]::MinValue
function Test-AgentFolderChanged {
    # True when an agent wrote its check-in since the last look: only the names and times of Status\Agents\*.json
    # are listed (no file is read), every 3 seconds. A share that is slow or can't be reached is left alone for a minute,
    # so the console never hangs on it.
    $folder = Get-DashboardFolder
    if (-not $folder -or (Get-Date) -lt $script:agentStampPause) { return $false }
    $started = Get-Date
    $stamp = $null
    try {
        $di = New-Object IO.DirectoryInfo (Get-AgentFolder $folder)
        if ($di.Exists) { $stamp = (@($di.GetFiles('*.json')) | ForEach-Object { "$($_.Name):$($_.LastWriteTimeUtc.Ticks)" }) -join '|' }
    } catch { }
    if ($null -eq $stamp -or ((Get-Date) - $started).TotalSeconds -gt 2) { $script:agentStampPause = (Get-Date).AddMinutes(1) }
    if ($null -eq $stamp -or $stamp -eq $script:agentStamp) { return $false }
    $first = -not $script:agentStamp
    $script:agentStamp = $stamp
    if ($first) { return $false }
    $script:agentCache = $null
    $true
}

function Get-ConsoleAgentCheckIns {
    # Every agent's last check-in (Status\Agents on the share); none when it can't be read. Read again at most every
    # 10 seconds (sooner when Test-AgentFolderChanged sees a new check-in): the agents check in every 30 seconds.
    $folder = Get-DashboardFolder
    if (-not $folder) { return @() }
    $c = $script:agentCache
    if ($c -and $c.Folder -eq $folder -and ((Get-Date) - $c.At).TotalSeconds -lt 10) { return $c.Rows }
    # Only the check-in files that changed since the last read are read again (Get-AgentCheckIns -Cache).
    if (-not $script:agentFiles -or $script:agentFiles.Folder -ne $folder) { $script:agentFiles = [pscustomobject]@{ Folder = $folder; Cache = @{} } }
    $rows = try { @(Get-AgentCheckIns -StatusFolder $folder -Cache $script:agentFiles.Cache) } catch { @() }
    $script:agentCache = [pscustomobject]@{ Folder = $folder; At = Get-Date; Rows = $rows }
    $rows
}

# The agent the console has (Get-AgentCodeHash of src): an online agent with other code gets it as a signed update
# job, once per PC while the console runs (Send-AgentUpdates, from the Computers tab and the Dashboard).
$script:agentCode = try { Get-AgentCodeHash -Folder $srcDir } catch { '' }
$script:agentUpdatesSent = @{}
function Get-ConsoleKeyId {
    # The id of this content root's agent key (Get-AgentKeyId), '' when it has none yet. Kept per content root.
    $c = $script:consoleKeyId
    if ($c -and $c.Root -eq $script:root) { return $c.Id }
    $id = try { $k = Get-AgentPublicKey -ContentRoot $script:root; if ($k) { Get-AgentKeyId $k } else { '' } } catch { '' }
    $script:consoleKeyId = [pscustomobject]@{ Root = $script:root; Id = $id }
    $id
}
function Send-AgentUpdates([object[]]$CheckIns) {
    # Never fails the page: an update that can't go now is tried at the next refresh (or the next console start).
    try {
        if (-not $script:agentCode -or -not (Test-ContentRoot $script:root)) { return }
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
            $script:agentUpdatesSent["$($a.serial)"] = $script:agentCode
            try {
                $null = New-AgentJob -StatusFolder $folder -PrivateKey $key -CheckIn $a -Action update -SourceDir $srcDir -Message 'Agent update'
                Set-Status "Sent $($a.computerName) the new agent ($script:agentCode)."
            } catch { Set-Status "Could not send $($a.computerName) the new agent: $($_.Exception.Message)" }
        }
    } catch { }
}

$script:dashFilter = 'All'   # All, Running, Succeeded, Warning, Attention or History (the count boxes)
function Update-Dashboard {
    $folder = Get-DashboardFolder
    if ($folder) { Import-StickDashboard $folder }
    $rows = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    # Finished more than 7 days ago: off the Dashboard by itself, the final log stays under History.
    $expired = @(Get-ExpiredDeployments -Rows $rows)
    if ($expired) {
        Remove-DeploymentStatus -Rows $expired
        $rows = @($rows | Where-Object { $expired -notcontains $_ })
    }
    $sum = Get-DeploymentSummary -Rows $rows
    $ui.TxtDashRunning.Text   = $sum.Running
    $ui.TxtDashSucceeded.Text = $sum.Succeeded
    $ui.TxtDashWarning.Text   = $sum.Warning
    $ui.TxtDashFailed.Text    = $sum.Failed
    $ui.TxtDashTotal.Text     = $sum.Total

    # Notices for PCs that finished or failed since the last read (also on other tabs: see the timer below).
    Show-DashboardNotices -Rows $rows

    # Deployments removed or cleared from the Dashboard, from their final log in Logs\: counted in the History box.
    $onDash = @($rows | ForEach-Object LogFile)
    $historyRows = @(if (Test-ContentRoot $script:root) { Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles $onDash })
    $ui.TxtDashHistory.Text = $historyRows.Count
    $filter = $script:dashFilter
    if ($filter -eq 'History') {
        $rows = $historyRows
    } else {
        $states = @(Get-DashboardFilterStates $filter)
        if ($states) { $rows = @($rows | Where-Object State -in $states) }
    }
    Update-DashboardCards
    $ui.TxtDashShowing.Text = switch ($filter) {
        'History'   { 'Showing: history (deployments removed or cleared from here)' }
        'Running'   { 'Showing: deploying now' }
        'Succeeded' { 'Showing: ready' }
        'Warning'   { 'Showing: ready, with warnings' }
        'Attention' { 'Showing: failed, stalled or not ready' }
        default     { '' }
    }

    # One Last seen: the agent's last check-in (by serial) when it is newer than the deployment's last report,
    # otherwise that report; and the address the agent has now.
    $checkIns = Get-ConsoleAgentCheckIns
    Send-AgentUpdates $checkIns
    # Agents gone quiet for over a day: a reimage or an app install would not reach those PCs.
    $silent = @(Get-SilentAgents -CheckIns @($checkIns))
    $ui.TxtDashAgents.Text = if ($silent) {
        $names = @($silent | Select-Object -First 6 | ForEach-Object { "$($_.computerName) ($("$($_.LastSeenText)".ToLowerInvariant()))" })
        "$($silent.Count) agent(s) have not checked in for over a day: $($names -join ', ')$(if ($silent.Count -gt 6) { ', ...' }). The PC is off or its agent stopped."
    } else { '' }
    $ui.TxtDashAgents.Visibility = if ($silent) { 'Visible' } else { 'Collapsed' }
    foreach ($r in $rows) {
        $a = if ($checkIns -and $r.Serial) { Find-AgentCheckIn -CheckIns $checkIns -Serial "$($r.Serial)" } else { $null }
        $seen = if ($a -and $a.LastSeen -and (-not $r.Updated -or $a.LastSeen -gt $r.Updated)) { $a.LastSeenText }
                elseif ($r.Updated) { Format-AgentLastSeen -LastSeen $r.Updated } else { '' }
        $r | Add-Member -NotePropertyName LastSeenText -NotePropertyValue $seen -Force
        if ($a -and $a.Online -and $a.ipAddress) { $r | Add-Member -NotePropertyName IpAddress -NotePropertyValue "$($a.ipAddress)" -Force }
        $r | Add-Member -NotePropertyName Agent -NotePropertyValue $a -Force
        # The Status column: the step while it deploys, the state once it ends; the tooltip has both and the percent.
        $step = "$(if ($r.PSObject.Properties['Step']) { $r.Step })"
        $text = switch ("$($r.State)") { 'Running' { $step } 'Stalled' { "Stalled: $step" } default { "$($r.State)" } }
        $r | Add-Member -NotePropertyName StatusText -NotePropertyValue $text -Force
        $r | Add-Member -NotePropertyName StatusTip -NotePropertyValue ("$($r.State): $step ($($r.Percent) %)".Replace(':  (', ': (')) -Force
    }

    # Keep the selected PC selected across refreshes.
    $selectedId = if ($ui.GridDash.SelectedItem) { $ui.GridDash.SelectedItem.Id } else { $null }
    $script:rowsDash = $rows
    Set-ListFilter -Grid $ui.GridDash -Rows $script:rowsDash -Box $ui.TxtFilterDash
    if ($selectedId) { $ui.GridDash.SelectedItem = @($ui.GridDash.ItemsSource | Where-Object Id -eq $selectedId | Select-Object -First 1) }
    Update-DashboardDetail
}

function Get-DashboardFilterStates([string]$Filter) {
    switch ($Filter) {
        'Running'   { 'Running' }
        'Succeeded' { 'Succeeded' }
        'Warning'   { 'Warning' }
        'Attention' { 'Failed', 'Stalled', 'Not ready' }
    }
}

function Update-DashboardCards {
    # The count box that filters the list now is outlined in the accent colour.
    foreach ($card in $ui.CardDashRunning, $ui.CardDashSucceeded, $ui.CardDashWarning, $ui.CardDashFailed, $ui.CardDashTotal, $ui.CardDashHistory) {
        $on = "$($card.Tag)" -eq $script:dashFilter
        if ($on) {
            $card.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, 'AccentBrush')
            $card.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, 'AccentSoftBrush')
        } else {
            $card.ClearValue([Windows.Controls.Border]::BorderBrushProperty)
            $card.ClearValue([Windows.Controls.Border]::BackgroundProperty)
        }
    }
}

function Update-DashboardDetail {
    $r = $ui.GridDash.SelectedItem
    $history = $r -and $r.PSObject.Properties['IsHistory']
    $live = $r -and -not $history
    if (-not $r) {
        $ui.TxtDashVerdict.Text = 'Select a PC to see its details.'; $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = $null; $ui.TxtDashLog.Text = ''; return
    }
    if ($history) {
        $ui.TxtDashVerdict.Text = "Final log of $($r.Serial), $($r.State), $($r.Started.ToString('yyyy-MM-dd HH:mm'))"
        $ui.TxtDashInfo.Text = ''
        $ui.LstDashChecks.ItemsSource = $null
        Set-DashboardLogVisible $true
    } else {
        $name = (@($r.ComputerName, $(if ($r.Model) { "($($r.Model))" })) | Where-Object { $_ }) -join ' '
        $ui.TxtDashVerdict.Text = (@($name, $(if ($r.Result) { $r.Result } else { $r.StatusText })) | Where-Object { $_ }) -join ' - '
        $info = @()
        if ($r.Serial)     { $info += "Serial $($r.Serial)" }
        if ($r.AnswerFile) { $info += "Answer file $($r.AnswerFile)" }
        if ($r.MacAddress) { $info += "MAC $($r.MacAddress)" }
        if ($r.Phase)      { $info += "Phase $($r.Phase)" }
        if ($r.Updated)    { $info += "Updated $($r.Updated.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Checked)    { $info += "Checked $($r.Checked.ToString('yyyy-MM-dd HH:mm'))" }
        if ($r.Agent -and $r.Agent.PSObject.Properties['job'] -and $r.Agent.job -and $r.Agent.job.state) {
            $info += "Agent job: $($r.Agent.job.action) $($r.Agent.job.state)$(if ($r.Agent.job.message) { " ($($r.Agent.job.message))" })"
        }
        $ui.TxtDashInfo.Text = $info -join '    '
        $lines = @(Get-DeployChecklist -Row $r)
        if ($r.Message)  { $lines = @([pscustomobject]@{ Item = 'Error'; Result = 'Failed'; Detail = "$($r.Message)" }) + $lines }
        if ($r.Warnings) { $lines += [pscustomobject]@{ Item = 'Warnings'; Result = 'Warning'; Detail = "$($r.Warnings)" } }
        if (-not $lines) { $lines = @([pscustomobject]@{ Item = 'Progress'; Result = 'Info'; Detail = "$($r.StatusText) ($($r.Percent) %)" }) }
        $ui.LstDashChecks.ItemsSource = $lines
        # The details only; the whole log opens with Open log (History shows the final log here).
        Set-DashboardLogVisible $false
    }
    if ($ui.TxtDashLog.Visibility -eq 'Visible') {
        $text = if ($r.LogPath) { try { [IO.File]::ReadAllText($r.LogPath) } catch { '' } } else { 'No log reported yet.' }
        if ($text -ne $ui.TxtDashLog.Text) { $ui.TxtDashLog.Text = $text; $ui.TxtDashLog.ScrollToEnd() }
    }
}

function Set-DashboardLogVisible([bool]$Show) {
    $ui.TxtDashLog.Visibility = if ($Show) { 'Visible' } else { 'Collapsed' }
    $ui.ScrDashChecks.Visibility = if ($Show) { 'Collapsed' } else { 'Visible' }
}

#region Dashboard notices

# A Windows notification (tray balloon: it needs no Start menu shortcut) and a flashing taskbar button when a PC
# finishes or fails, while the console is not in front on the Dashboard.
$script:dashLastStates = $null
$script:dashNotifyIcon = $null
# Deploy Settings > Tell me > Nowhere (console.json deployNotices = off): no notification, no flashing button.
$script:deployNoticesOff = $config.PSObject.Properties['deployNotices'] -and "$($config.deployNotices)" -eq 'off'
Add-Type -Namespace ImagingTool -Name TaskbarFlash -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
[DllImport("user32.dll")] public static extern bool FlashWindowEx(ref FLASHWINFO pwfi);
public static void Flash(IntPtr hwnd) {
    FLASHWINFO f = new FLASHWINFO(); f.cbSize = (uint)Marshal.SizeOf(f); f.hwnd = hwnd; f.dwFlags = 3 | 12; f.uCount = 0; f.dwTimeout = 0;
    FlashWindowEx(ref f);
}
'@ -ErrorAction SilentlyContinue

function Show-DashboardNotices([object[]]$Rows) {
    $notices = @(Get-DeployNotices -Rows $Rows -Previous $script:dashLastStates)
    $script:dashLastStates = @{}
    foreach ($r in $Rows) { $script:dashLastStates["$($r.Id)"] = "$($r.State)" }
    if (-not $notices -or $script:deployNoticesOff) { return }
    if ($window.IsActive -and $ui.Tabs.SelectedItem -eq $ui.TabDashboard) { return }
    try {
        if (-not $script:dashNotifyIcon) {
            $icon = New-Object Windows.Forms.NotifyIcon
            $ico = Join-Path $srcDir 'Assets\logo.ico'
            $icon.Icon = if (Test-Path $ico) { New-Object Drawing.Icon $ico } else { [Drawing.SystemIcons]::Information }
            $icon.Text = 'Imaging Console'
            $icon.Add_BalloonTipClicked({ Invoke-Safely { Open-DashboardFromNotice } })
            $icon.Add_MouseClick({ Invoke-Safely { Open-DashboardFromNotice } })
            $script:dashNotifyIcon = $icon
        }
        $script:dashNotifyIcon.Visible = $true
        $n = $notices[-1]
        $title = if ($notices.Count -gt 1) { "$($notices.Count) PCs finished or need attention" } else { $n.Title }
        $text = if ($notices.Count -gt 1) { ($notices | ForEach-Object Title) -join "`n" } else { $n.Text }
        $script:dashNoticeId = $n.Id
        $script:dashNotifyIcon.ShowBalloonTip(10000, $title, $(if ($text) { $text } else { ' ' }), $(if (@($notices | Where-Object Bad)) { 'Warning' } else { 'Info' }))
    } catch { }
    try {
        if (-not $window.IsActive) { [ImagingTool.TaskbarFlash]::Flash((New-Object Windows.Interop.WindowInteropHelper $window).Handle) }
    } catch { }
}

function Open-DashboardFromNotice {
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    [void]$window.Activate()
    $ui.Tabs.SelectedItem = $ui.TabDashboard
    if ($script:dashNoticeId) {
        $row = @($ui.GridDash.ItemsSource | Where-Object { "$($_.Id)" -eq $script:dashNoticeId })[0]
        if ($row) { $ui.GridDash.SelectedItem = $row; $ui.GridDash.ScrollIntoView($row) }
    }
}

#endregion

function Update-Library {
    # Applications and tasks in one list (Apps and Tasks tab); the selection stays when the row is still there.
    $keep = $ui.GridLibrary.SelectedItem
    $rows = @(if (Test-ContentRoot $script:root) { Get-LibraryRows -ContentRoot $script:root })
    $script:rowsLibrary = $rows
    Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary
    $shown = @($ui.GridLibrary.ItemsSource | Where-Object { $_ })
    if ($keep) { $ui.GridLibrary.SelectedItem = @($shown | Where-Object { $_.Kind -eq $keep.Kind -and $_.Name -eq $keep.Name })[0] }
    if (-not $ui.GridLibrary.SelectedItem) { $ui.TxtLibIssues.Text = ''; $ui.TxtLibIssues.Visibility = 'Collapsed' }
}

function Get-UsbDiskChoices {
    # Only USB sticks under 150 GB (Get-UsbDiskProblem): internal disks and big external drives are never listed, so
    # they can't be picked and erased. Ours: a stick this tool built (WINPE and DEPLOY partitions), updated in place.
    Get-Disk | Where-Object { -not (Get-UsbDiskProblem -Disk $_) } | ForEach-Object {
        $n = $_.Number
        $labels = @(try { Get-Partition -DiskNumber $n -ErrorAction Stop | Get-Volume -ErrorAction SilentlyContinue | ForEach-Object FileSystemLabel } catch { })
        [pscustomobject]@{
            Number = $n
            UniqueId = "$($_.UniqueId)".Trim()
            Ours   = Test-ToolStickLabels $labels
            Label  = '{0}: {1} ({2:N1} GB)' -f $n, $_.FriendlyName, ($_.Size / 1GB)
        }
    }
}

function Update-UsbDisks {
    # Called on start, when the Media tab opens and when a removable drive comes or goes (no Refresh button). The
    # stick picked before stays picked while it is still plugged in.
    $was = $ui.CmbUsb.SelectedItem
    $disks = @(Get-UsbDiskChoices)
    $ui.CmbUsb.ItemsSource = $disks
    $keep = @(if ($was) { $disks | Where-Object { $_.UniqueId -eq $was.UniqueId } })
    if ($keep) { $ui.CmbUsb.SelectedItem = $keep[0] } elseif ($ui.CmbUsb.Items.Count) { $ui.CmbUsb.SelectedIndex = 0 }
    Update-UsbMode
}

function Get-RemovableDriveKey {
    # The drive letters of removable drives right now (DriveInfo only, cheap enough for the 5 s timer): when it changes,
    # a stick was plugged in or pulled out and the USB list reloads.
    @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Removable' } | ForEach-Object { $_.Name }) -join ','
}

function Initialize-WinPEPassword {
    # The password of the last build, remembered for this Windows account: no typing it twice for every update.
    $script:winPeSaved = Read-WinPEPassword
    $ui.PwdWinPE.Password = $script:winPeSaved
    $ui.PwdWinPE2.Password = $script:winPeSaved
    Update-WinPEPasswordAgain
}

function Update-WinPEPasswordAgain {
    # "Again" only when the password is new or changed; the remembered one was already typed twice once.
    $same = $script:winPeSaved -and $ui.PwdWinPE.Password -eq $script:winPeSaved
    $ui.PnlWinPEAgain.Visibility = if ($same) { 'Collapsed' } else { 'Visible' }
    if ($same) { $ui.PwdWinPE2.Password = $script:winPeSaved }
    elseif ($ui.PwdWinPE2.Password -eq $script:winPeSaved) { $ui.PwdWinPE2.Password = '' }
}

function Update-UsbMode {
    # Says what Build media will do with the selected stick: update one this tool built, or erase any other.
    $d = $ui.CmbUsb.SelectedItem
    $ui.TxtUsbMode.Text = if (-not $d) { 'No USB stick found. Only USB sticks under 150 GB are listed, never an internal disk or a big external drive.' }
        elseif ($d.Ours) { 'Built by this tool before: it is updated in place. WinPE is replaced and only the files that changed are copied. To start it fresh, format it in File Explorer.' }
        else { 'Not built by this tool: everything on it is erased.' }
}

function Get-SettingsChangedAt {
    # When Deploy Settings last changed something WinPE reads ('yyyy-MM-dd HH:mm'), or '' (Save-DeploySettingsPage).
    # The stick banner asks every 5 seconds: read again at most every 30 seconds (the share can be slow), and at once
    # after a save (-Fresh).
    param([switch]$Fresh)
    if (-not (Test-ContentRoot $script:root)) { return '' }
    $c = $script:settingsChangedCache
    if (-not $Fresh -and $c -and $c.Root -eq $script:root -and ((Get-Date) - $c.At).TotalSeconds -lt 30) { return $c.Value }
    $s = try { Get-DeploySettings -ContentRoot $script:root } catch { $null }
    $v = if ($s -and $s.PSObject.Properties['winpeChangedAt']) { "$($s.winpeChangedAt)" } else { '' }
    $script:settingsChangedCache = [pscustomobject]@{ Root = $script:root; At = Get-Date; Value = $v }
    $v
}

function Update-StickButton {
    # One Check / Update the stick button on the Media tab (Patrick, 2026-12-06: the banner and the button fused). When a
    # plugged-in stick was built with an older version of the tool, or before the Deploy Settings last changed something
    # WinPE reads, the button turns blue (the fix or setting the operator expects is not on that stick yet) and the
    # status line says why, once. (An older network boot image needs nothing: Reimage rebuilds it first.)
    $msg = "$(Get-StaleStickMessage -Console $script:toolVersion -StickRoots (Get-DeployStickRoots) -SettingsChanged (Get-SettingsChangedAt))"
    if ($msg -eq $script:stickOld) { return }
    $script:stickOld = $msg
    if ($msg) {
        $ui.BtnStickCheck.Style = $window.FindResource('Primary')
        $ui.BtnStickCheck.ToolTip = "$msg Click to update it."
        Set-Status $msg
    } else {
        $ui.BtnStickCheck.ClearValue([Windows.FrameworkElement]::StyleProperty)
        $ui.BtnStickCheck.ToolTip = 'Compares a plugged-in stick built by this tool with the content root (files missing, older or no longer needed), and offers to update it.'
    }
}

function Invoke-StickCheckOrUpdate {
    # An old stick is updated at once; otherwise it is checked against the content root, with an offer to update it.
    if ($script:stickOld) { Select-StickForUpdate; return }
    Show-StickCheck
}

function Select-StickForUpdate {
    param([string]$StickRoot)   # this stick (Check the stick found it out of date), else the first old one plugged in
    # "Update the stick", one click: the Media tab with the old stick's disk (updated in place, it is ours), the answer
    # files and driver packs the stick already holds checked, and the build started (it still asks before it
    # writes, and for the WinPE password when that box is empty).
    $ui.Tabs.SelectedItem = $ui.TabMedia
    Update-UsbDisks
    $changed = Get-SettingsChangedAt
    $old = @(if ($StickRoot) { $StickRoot } else { Get-DeployStickRoots | Where-Object { Test-StickStale -Console $script:toolVersion -Stick (Get-StickToolVersion -StickRoot $_) -SettingsChanged $changed } })
    $item = $null
    if ($old) {
        $disk = try { (Get-Partition -DriveLetter $old[0].Substring(0, 1) -ErrorAction Stop).DiskNumber } catch { $null }
        $item = @($ui.CmbUsb.Items | Where-Object { $null -ne $disk -and $_.Number -eq $disk })[0]
        if ($item) { $ui.CmbUsb.SelectedItem = $item }
    }
    if (-not $item) { Set-Status 'Pick the stick, check the answer files and driver packs, then click Build media.'; return }
    if (Test-NetworkStick -StickRoot $old[0]) {
        $ui.RdoMediaShare.IsChecked = $true
        $ui.BtnBuild.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
        return
    }
    $ui.RdoMediaFull.IsChecked = $true
    $on = Get-StickContentChoice -StickRoot $old[0]
    $answers = @($ui.LstMediaAnswers.Items | Where-Object { $on.AnswerFiles -contains $_.Name })
    if ($answers) {
        $ui.LstMediaAnswers.SelectedItems.Clear()
        foreach ($a in $answers) { [void]$ui.LstMediaAnswers.SelectedItems.Add($a) }
    }
    if ($on.DriverPacks) {
        $ui.LstMediaPacks.SelectedItems.Clear()
        foreach ($p in @($ui.LstMediaPacks.Items | Where-Object { $on.DriverPacks -contains $_.Path })) { [void]$ui.LstMediaPacks.SelectedItems.Add($p) }
    }
    $ui.BtnBuild.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
}

function Update-AdkStatus {
    # Shown on the Media tab; media builds and captures need the ADK and the WinPE add-on.
    $s = Get-AdkStatus
    $text = $s.Summary
    if ($s.Warnings) { $text += ' ' + ($s.Warnings -join ' ') }
    $ui.TxtAdk.Text = $text
    $ok = $s.Ready -and -not $s.Warnings
    $tone = if ($s.Ready) { if ($ok) { 'Success' } else { 'Warning' } } else { 'Error' }
    $ui.BrdAdk.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, "${tone}SoftBrush")
    $ui.BrdAdk.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, "${tone}LineBrush")
    $ui.BtnAdkDownload.Visibility = if ($s.Ready) { 'Collapsed' } else { 'Visible' }
    $s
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
    $script:root = $path
    # Keeps the rest of console.json (the Computers tab's Active Directory settings).
    $cfg = Get-ConsoleConfig
    $cfg | Add-Member -NotePropertyName contentRoot -NotePropertyValue $path -Force
    Save-ConsoleConfig $cfg
    # A new folder becomes a content root right away (nothing existing is overwritten).
    $created = -not (Test-ContentRoot $path)
    if ($created) { Initialize-ContentRoot -Path $path }
    Update-All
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
Invoke-Safely { Update-UsbDisks }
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
