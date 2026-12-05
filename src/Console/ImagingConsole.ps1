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
Import-Module (Join-Path $srcDir 'Warranty.psm1') -Force
Import-Module (Join-Path $srcDir 'ToolVersion.psm1') -Force
Import-Module (Join-Path $srcDir 'ContentService.psm1') -Force
Import-Module (Join-Path $srcDir 'NetworkSignIn.psm1') -Force   # Test-WiredSignInEnabled (Deploy Settings)
. (Join-Path $PSScriptRoot 'CaptureWizard.ps1')
. (Join-Path $PSScriptRoot 'AnswerEditor.ps1')
. (Join-Path $PSScriptRoot 'ImageVersions.ps1')
. (Join-Path $PSScriptRoot 'InstalledApps.ps1')
. (Join-Path $PSScriptRoot 'UpdateImage.ps1')
. (Join-Path $PSScriptRoot 'DriverDownloader.ps1')
. (Join-Path $PSScriptRoot 'DriverImport.ps1')
. (Join-Path $PSScriptRoot 'DetailsWindow.ps1')
. (Join-Path $PSScriptRoot 'AppPackEditor.ps1')
. (Join-Path $PSScriptRoot 'TaskEditor.ps1')
. (Join-Path $PSScriptRoot 'BuildProgress.ps1')
. (Join-Path $PSScriptRoot 'RowProgress.ps1')

$form = New-ConsoleWindow 'MainWindow.xaml'
$window = $form.Window
$ui = $form.Controls

# This copy's version in the header; a stick built with an older one gets a banner (Update-StickVersionBanner).
$script:toolVersion = Get-ToolVersion -SourceRoot $srcDir
$ui.TxtToolVersion.Text = if ($script:toolVersion.Release) { $script:toolVersion.Release } else { "version $($script:toolVersion.Text)" }
$script:stickOldHidden = ''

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
    $Grid.ItemsSource = @(Filter-ConsoleRows -Rows $Rows -Text $text)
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
    $service = ''
    if (Test-ContentRoot $script:root) {
        $ds = try { Get-DeploySettings -ContentRoot $script:root } catch { $null }
        if ($ds -and $ds.PSObject.Properties['contentService'] -and $ds.contentService) { $service = "$($ds.contentService.url)".Trim() }
    }
    $ui.TxtMediaShare.Text = if (-not $share -and -not $service) { 'No network share yet: set it on the Deploy Settings tab first.' }
        elseif ($service) { "At deploy, WinPE loads every answer file, with the images, drivers and apps, from the content service at $service$(if ($share) { " (or maps $share when it does not answer)" }). Build it on any PC; only the WinPE password and the Deploy Settings go on the stick." }
        else { "At deploy, WinPE maps $share and shows every answer file there, with the images, drivers and apps on that share. Build it on any PC; only the WinPE password and the Deploy Settings go on the stick." }
}

function Update-Drivers {
    $script:driversEdited = $false
    $script:drivers.Clear()
    if (Test-ContentRoot $script:root) {
        # The example rows new content roots used to get (Latitude 5440, EliteBook 840 G9...): gone unless they hold drivers.
        try { $gone = Remove-SampleDriverEntries -ContentRoot $script:root; if ($gone) { Set-Status "Removed $gone example rows from the driver library" } } catch { }
        # Lenovo rows keyed on the SystemSKU text (older Unknown models report): merged into the model's own row.
        try { $merged = Merge-LenovoSkuEntries -ContentRoot $script:root; if ($merged) { Set-Status "Merged $merged duplicate Lenovo row(s) in the driver library" } } catch { }
        foreach ($r in Get-DriverCatalogRows -ContentRoot $script:root) {
            $row = New-Object ImagingTool.DriverRow
            foreach ($p in 'Maker', 'Model', 'Sku', 'MachineType', 'ModelPattern', 'Path', 'Status') { $row.$p = $r.$p }
            $script:drivers.Add($row)
        }
        Show-DriverPackUpdates
        Start-DriverUpdateCheck
    }
    # Packs downloading now show in their rows again (a new row on top for a model not in the library yet).
    Update-DriverDownloadRows
    $script:rowsDrivers = $script:drivers
    Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers
    Show-DriverUpdateBanner   # after the download rows: a pack downloading now is not offered again
    Update-MediaPacks
    # Models deployed (or checking in through the agent) without their driver pack, above the library; hidden when
    # every PC has its pack.
    $unknown = @()
    if (Test-ContentRoot $script:root) { try { $unknown = @(Get-UnknownModels -ContentRoot $script:root) } catch { } }
    $ui.GridUnknown.ItemsSource = $unknown
    $pcs = ($unknown | Measure-Object PCs -Sum).Sum
    $ui.TxtUnknown.Text = "$($unknown.Count) model(s) on $pcs PC(s) without their driver pack (deployed, or checking in through the agent). Select one and click Find its pack, then Download."
    $ui.BdrUnknown.Visibility = if ($unknown) { 'Visible' } else { 'Collapsed' }
}

function Update-Settings {
    if (-not (Test-ContentRoot $script:root)) { return }
    $s = Get-DeploySettings -ContentRoot $script:root
    $v = Get-DeploySettingsView -ContentRoot $script:root
    $ui.TxtSharePath.Text = $v.SharePath
    $ui.TxtShareUser.Text = $v.ShareUser
    $ui.PwdShare.Password = ''
    $script:sharePwSaved = $v.PasswordSaved
    $ui.TxtShareTest.Text = ''
    $ui.TxtSettingsProblem.Text = ''
    $c = if ($s.PSObject.Properties['checks'] -and $s.checks) { $s.checks } else { [pscustomobject]@{} }
    $get = { param($name, $default) if ($c.PSObject.Properties[$name] -and "$($c.$name)" -ne '') { $c.$name } else { $default } }
    $ui.TxtCheckIgnore.Text = @(& $get 'ignoreDevices' @()) -join '; '
    $ui.TxtAdServer.Text = "$((Get-AdSettings).server)"
    $max = if ($s.PSObject.Properties['share'] -and $s.share -and $s.share.PSObject.Properties['maxDeploysAtOnce']) { [int]"$($s.share.maxDeploysAtOnce)" } else { 0 }
    $ui.TxtMaxAtOnce.Text = if ($max -gt 0) { "$max" } else { '' }
    $ui.TxtContentUrl.Text = if ($s.PSObject.Properties['contentService'] -and $s.contentService -and $s.contentService.PSObject.Properties['url']) { "$($s.contentService.url)" } else { '' }
    Update-ContentServiceHint
    $ui.ChkNetworkSignIn.IsChecked = Test-WiredSignInEnabled $s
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
    $ui.ChkNotifyWeekly.IsChecked = Test-WeeklySummaryTask
    # 6. Warranty: the keys of this PC's Windows account (Warranty.psm1); secrets are never shown again.
    $k = $script:warrantyKeys
    $ui.TxtWarrantyDellId.Text = "$($k.dellId)"; $ui.TxtWarrantyHpKey.Text = "$($k.hpKey)"; $ui.TxtWarrantyLenovoId.Text = "$($k.lenovoId)"
    $ui.PwdWarrantyDellSecret.Password = ''; $ui.PwdWarrantyHpSecret.Password = ''
    $ui.TxtWarrantyState.Text = if ($script:warrantyReady) { "Looked up for: $($script:warrantyReady -join ', ')." } else { 'No warranty key saved: the Warranty column stays empty.' }
    # Sections 5 and 6 start folded while they are empty, so the page shows what is in use; a click on the title opens them.
    $ui.ExpSettingsNotify.IsExpanded = [bool]($ui.TxtNotifyTeams.Text -or $ui.TxtNotifyTo.Text -or $ui.TxtNotifySmtp.Text -or $ui.TxtNotifyFrom.Text -or $ui.ChkNotifyWeekly.IsChecked)
    $ui.ExpSettingsWarranty.IsExpanded = [bool]($ui.TxtWarrantyDellId.Text -or $ui.TxtWarrantyHpKey.Text -or $ui.TxtWarrantyLenovoId.Text)
    Update-SettingsState
}

function Save-WarrantyPage {
    # The Warranty section's boxes, saved for this Windows account; an empty secret box keeps the saved secret, an empty
    # id or key drops that maker. The Computers tab asks the makers again. Nothing while the feature is off.
    if (-not $script:warrantyFeature) { return }
    $old = $script:warrantyKeys
    $dellId = $ui.TxtWarrantyDellId.Text.Trim(); $hpKey = $ui.TxtWarrantyHpKey.Text.Trim()
    $keys = [pscustomobject][ordered]@{
        dellId     = $dellId
        dellSecret = $(if (-not $dellId) { '' } elseif ($ui.PwdWarrantyDellSecret.Password) { $ui.PwdWarrantyDellSecret.Password } else { "$($old.dellSecret)" })
        lenovoId   = $ui.TxtWarrantyLenovoId.Text.Trim()
        hpKey      = $hpKey
        hpSecret   = $(if (-not $hpKey) { '' } elseif ($ui.PwdWarrantyHpSecret.Password) { $ui.PwdWarrantyHpSecret.Password } else { "$($old.hpSecret)" })
    }
    if (($keys | ConvertTo-Json -Compress) -eq ($old | ConvertTo-Json -Compress)) { return }
    Save-WarrantyKeys -Keys $keys
    $script:warrantyKeys = Read-WarrantyKeys
    $script:warrantyReady = @(Get-WarrantyMakersReady $script:warrantyKeys)
    $script:warrantyCheckedAt = [datetime]::MinValue
}

function Get-NotifyPage {
    # The page's message boxes as deploy-settings "notify" (ConvertTo-NotifySettings): Settings and Problems.
    ConvertTo-NotifySettings -Only "$($ui.CmbNotifyOnly.SelectedItem.Tag)" -TeamsUrl $ui.TxtNotifyTeams.Text -To $ui.TxtNotifyTo.Text `
        -SmtpServer $ui.TxtNotifySmtp.Text -From $ui.TxtNotifyFrom.Text
}

function Update-ContentServiceHint {
    # Where the installer is, once a content service is saved.
    $url = $ui.TxtContentUrl.Text.Trim()
    $folder = if ($url -and (Test-ContentRoot $script:root)) { Join-Path $script:root 'ContentService' } else { $null }
    $ui.TxtContentHint.Text = 'Optional, for networks that let PCs reach the server but drop file sharing (WinPE says System error 53 while ping works). ' +
        'WinPE-only sticks and network boot then load the answer files, images, drivers and apps over HTTP from this address first, and from the share when it does not answer. ' +
        $(if ($folder -and (Test-Path -LiteralPath (Join-Path $folder 'Install-ContentService.cmd'))) { "Set it up once on the server: right-click $folder\Install-ContentService.cmd there and pick Run as administrator, then rebuild the WinPE-only stick." }
          else { 'Set it up once on the server: after Save, run Install-ContentService.cmd from the ContentService folder of this content root as administrator.' })
}

function Update-SettingsState {
    # Greys out the account without a share, and says whether the share password is saved.
    $share = [bool]$ui.TxtSharePath.Text.Trim()
    $ui.PnlShareAccount.IsEnabled = $share
    $ui.PnlShareAccount.Opacity = if ($share) { 1 } else { 0.5 }
    $ui.TxtSharePwState.Text = if ($ui.PwdShare.Password) { 'New password, saved when you click Save.' }
                               elseif ($script:sharePwSaved) { 'Password saved.' }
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

    $filter = $script:dashFilter
    if ($filter -eq 'History') {
        # Deployments removed or cleared from the Dashboard, from their final log in Logs\.
        $onDash = @($rows | ForEach-Object LogFile)
        $rows = @(if (Test-ContentRoot $script:root) { Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles $onDash })
    } else {
        $states = @(Get-DashboardFilterStates $filter)
        if ($states) { $rows = @($rows | Where-Object State -in $states) }
    }
    Update-DashboardCards
    $ui.TxtDashShowing.Text = switch ($filter) {
        'History'   { 'Showing: history (deployments removed or cleared from here). Click a box to go back.' }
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
    # Agents gone quiet for over a day: a reimage or Retry failed apps would not reach those PCs.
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
    foreach ($card in $ui.CardDashRunning, $ui.CardDashSucceeded, $ui.CardDashWarning, $ui.CardDashFailed, $ui.CardDashTotal) {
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
    if (-not $notices) { return }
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
            Ours   = Test-ToolStickLabels $labels
            Label  = '{0}: {1} ({2:N1} GB)' -f $n, $_.FriendlyName, ($_.Size / 1GB)
        }
    }
}

function Update-UsbDisks {
    $ui.CmbUsb.ItemsSource = @(Get-UsbDiskChoices)
    if ($ui.CmbUsb.Items.Count) { $ui.CmbUsb.SelectedIndex = 0 }
    Update-UsbMode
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
        elseif ($d.Ours) { 'Built by this tool before: it is updated in place. WinPE is replaced and only the files that changed are copied. To start it fresh, format it in File Explorer and click Refresh.' }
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

function Update-StickVersionBanner {
    # A banner at the top when a plugged-in stick was built with an older version of the tool, or before the Deploy
    # Settings last changed something WinPE reads: the fix or setting the operator expects is then not on the stick. "Not now" hides it until another stick (or another version) is plugged in.
    # (An older network boot image needs no banner: Reimage rebuilds it first.)
    $msg = Get-StaleStickMessage -Console $script:toolVersion -StickRoots (Get-DeployStickRoots) -SettingsChanged (Get-SettingsChangedAt)
    if ($msg -and $msg -ne $script:stickOldHidden) {
        $ui.TxtStickOld.Text = $msg
        $ui.BdrStickOld.Visibility = 'Visible'
    } else {
        $ui.BdrStickOld.Visibility = 'Collapsed'
    }
}

function Select-StickForUpdate {
    # "Update the stick", one click: the Media tab with the old stick's disk (updated in place, it is ours), the answer
    # files and driver packs the stick already holds checked, and the build started (it still asks before it
    # writes, and for the WinPE password when that box is empty).
    $ui.Tabs.SelectedItem = $ui.TabMedia
    Update-UsbDisks
    $changed = Get-SettingsChangedAt
    $old = @(Get-DeployStickRoots | Where-Object { Test-StickStale -Console $script:toolVersion -Stick (Get-StickToolVersion -StickRoot $_) -SettingsChanged $changed })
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

#region Images

$ui.BtnCapture.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    if (Show-CaptureWizard -Owner $window -ContentRoot $script:root -SrcDir $srcDir) {
        Update-ImageRowJobs
        Set-Status 'Capture started. It shows on top of the Images list; the list refreshes when it finishes.'
    }
} })
function Get-SelectedImage {
    # The image picked in the list, or $null with the reason in the status bar (still capturing, none selected).
    $image = $ui.GridImages.SelectedItem
    if (-not $image) { Set-Status 'Select an image first.'; return }
    if ($image.PSObject.Properties['IsJobEntry'] -and $image.IsJobEntry) { Set-Status "$($image.Name) is still being captured."; return }
    $image
}
function Show-ImageVersions {
    if (-not (Test-RootReady)) { return }
    $image = Get-SelectedImage
    if (-not $image) { return }
    if (Show-ImageVersionsDialog -Owner $window -ContentRoot $script:root -SrcDir $srcDir -Image $image) {
        Update-Images; Update-Answers
        Set-Status "Versions of $($image.Name) changed. A rollback shows in the image's Status; the list refreshes when it ends."
    }
}
function Start-ImageUpdate {
    if (-not (Test-RootReady)) { return }
    $image = Get-SelectedImage
    if (-not $image) { return }
    if (Show-UpdateImageDialog -Owner $window -ContentRoot $script:root -SrcDir $srcDir -Image $image) {
        Set-Status "Updating $($image.Name). Its Status on the Images tab shows each step; right-click it for the log."
    }
}
# Right-click an image: Update image, Versions, then Open the log of what runs on it (else its newest capture or
# update log) and Clear the message. No buttons for them under the list. Double-click opens Versions.
$imageReady = { param($row) [bool]($row -and -not ($row.PSObject.Properties['IsJobEntry'] -and $row.IsJobEntry)) }
Add-RowJobMenu -DataGrid $ui.GridImages -Grid 'images' -FallbackLog {
    param($row)
    if (-not (Test-ContentRoot $script:root)) { return $null }
    Get-ImageLogPath -ContentRoot $script:root -ImageName ([IO.Path]::GetFileNameWithoutExtension("$($row.Name)"))
} -Items @(
    @{ Header = 'Update image...'; Click = { Start-ImageUpdate }; When = $imageReady }
    @{ Header = 'Versions...'; Click = { Show-ImageVersions }; When = $imageReady }
)
$ui.GridImages.Add_MouseDoubleClick({ Invoke-Safely { if ($ui.GridImages.SelectedItem) { Show-ImageVersions } } })

#endregion

#region Answer files

function Edit-AnswerFile([string]$Path, [string]$NewName) {
    $saved = if ($Path) { Show-AnswerEditor -Owner $window -ContentRoot $script:root -Path $Path }
             else { Show-AnswerEditor -Owner $window -ContentRoot $script:root -NewName $NewName }
    if ($saved) { Update-Answers; Update-Images; Update-Library; Set-Status 'Answer file saved' }
}


$ui.GridAnswers.Add_SelectionChanged({
    $row = $ui.GridAnswers.SelectedItem
    $ui.TxtAnswerIssues.Text = if ($row -and $row.Issues) { ($row.Issues | ForEach-Object { "- $_" }) -join "`r`n" } else { '' }
    # The red box only shows while the selected answer file has a problem.
    $ui.TxtAnswerIssues.Visibility = if ($ui.TxtAnswerIssues.Text) { 'Visible' } else { 'Collapsed' }
})

$ui.GridAnswers.Add_MouseDoubleClick({ Invoke-Safely { $row = $ui.GridAnswers.SelectedItem; if ($row) { Edit-AnswerFile -Path $row.FullName } } })

$ui.BtnAnswerNew.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $existing = @(Get-ChildItem (Join-Path $script:root 'AnswerFiles') -Filter *.xml | ForEach-Object BaseName)
    $name = 'Win11-Standard'; $i = 2
    while ($existing -contains $name) { $name = "Win11-Standard-$i"; $i++ }
    Edit-AnswerFile -NewName $name
} })

function Remove-SelectedAnswerFile {
    $row = $ui.GridAnswers.SelectedItem
    if (-not $row) { return }
    $check = Get-AnswerFileDeleteCheck -ContentRoot $script:root -Name $row.Name
    if (-not (Confirm-Action $check.Text)) { return }
    [void](Remove-AnswerFile -ContentRoot $script:root -Name $row.Name)
    Update-Answers; Update-Images; Update-Library
    Set-Status "Deleted $($row.Name)"
}
function Show-DeployPreview {
    # Preview a deploy: pick a model, see the driver pack, apps, tasks and name that answer file gives it.
    $row = $ui.GridAnswers.SelectedItem
    if (-not $row -or -not (Test-RootReady)) { return }
    $answer = Read-AnswerFile -Path $row.FullName -SkipValidation
    $catalog = Get-DriverCatalog -ContentRoot $script:root
    $models = @(Get-DeployPreviewModels -Catalog $catalog)
    $pick = Show-PickList -Title 'Preview a deploy' -Prompt "Which PC would $($row.Name) deploy? The models come from the driver catalog (Driver Library tab)." -Items @($models | ForEach-Object Label)
    if (-not $pick) { return }
    $model = @($models | Where-Object { $_.Label -eq $pick })[0]
    $lines = @(Get-DeployPreview -Answer $answer -Identity $model.Identity -Catalog $catalog -ContentRoot $script:root)
    Show-DetailsWindow -Owner $window -Title 'Preview a deploy' -Heading "$($row.Name) on $pick" -Lines $lines
}
# Right-click an answer file: Edit, Preview a deploy, Delete (also the Delete key). Double-click edits.
[void](Add-RowMenu -DataGrid $ui.GridAnswers -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-AnswerFile -Path $g.SelectedItem.FullName } }
    @{ Header = 'Preview a deploy...'; Click = { Show-DeployPreview }; ToolTip = 'Pick a model to see the driver pack, applications, tasks and computer name this answer file gives it.' }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { Remove-SelectedAnswerFile } }
))
Add-RowDeleteKey -DataGrid $ui.GridAnswers -Action { Remove-SelectedAnswerFile }

#endregion

#region Applications and tasks

# Delete an application or a task the same way.
$script:libraryKinds = @{
    Application = @{ Folder = 'Applications'; Files = 'its installer files' }
    Task        = @{ Folder = 'Tasks'; Files = 'its script files' }
}

function Remove-LibraryRow($Row) {
    if (-not $Row) { return }
    $t = $script:libraryKinds[$Row.Kind]
    if (-not (Confirm-Action "Delete $($t.Folder)\$($Row.Name) and $($t.Files)?")) { return }
    Remove-LibraryItem -Kind $Row.Kind -ContentRoot $script:root -Name $Row.Name
    Update-Library
    Set-Status "Deleted $($Row.Name)"
}

function Edit-App([string]$Name) {
    $saved = if ($Name) { Show-AppPackEditor -Owner $window -ContentRoot $script:root -Name $Name }
             else { Show-AppPackEditor -Owner $window -ContentRoot $script:root }
    if ($saved) { Update-Library; Update-Answers; Set-Status "Application $saved saved" }
}

function Edit-Task([string]$Name) {
    $saved = if ($Name) { Show-TaskEditor -Owner $window -ContentRoot $script:root -Name $Name }
             else { Show-TaskEditor -Owner $window -ContentRoot $script:root }
    if ($saved) { Update-Library; Update-Answers; Set-Status "Task $saved saved" }
}

function Edit-LibraryRow($Row) {
    if (-not $Row) { return }
    if ($Row.Kind -eq 'Task') { Edit-Task $Row.Name } else { Edit-App $Row.Name }
}

$ui.BtnAppNew.Add_Click({ Invoke-Safely { if (Test-RootReady) { Edit-App } } })
$ui.BtnTaskNew.Add_Click({ Invoke-Safely { if (Test-RootReady) { Edit-Task } } })
$ui.GridLibrary.Add_MouseDoubleClick({ Invoke-Safely { Edit-LibraryRow $ui.GridLibrary.SelectedItem } })
# Right-click an application or a task: Edit, Delete (also the Delete key).
[void](Add-RowMenu -DataGrid $ui.GridLibrary -Items @(
    @{ Header = 'Edit...'; Click = { param($g) Edit-LibraryRow $g.SelectedItem } }
    @{ Separator = $true }
    @{ Header = 'Delete'; Click = { param($g) Remove-LibraryRow $g.SelectedItem } }
))
Add-RowDeleteKey -DataGrid $ui.GridLibrary -Action { param($g) Remove-LibraryRow $g.SelectedItem }

# Find an app online: winget's catalog gives the publisher's download address and the file's SHA256.
$script:appFound = @()
function Find-AppOnline {
    $query = $ui.TxtAppFind.Text.Trim()
    if (-not $query) { Set-Status 'Type the name of an application to find.'; return }
    $ui.CmbAppFound.Items.Clear(); $ui.CmbAppFound.IsEnabled = $false; $ui.BtnAppFoundAdd.IsEnabled = $false
    Set-Status "Searching the winget catalog for $query..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $script:appFound = @(Find-WingetPackage -Query $query) }
    finally { $window.Cursor = $null }
    foreach ($p in $script:appFound) { [void]$ui.CmbAppFound.Items.Add("$($p.Name)  ($($p.Id) $($p.Version))") }
    if (-not $script:appFound.Count) { Set-Status "Nothing found online for $query. Try another name."; return }
    $ui.CmbAppFound.SelectedIndex = 0; $ui.CmbAppFound.IsEnabled = $true; $ui.BtnAppFoundAdd.IsEnabled = $true
    $ui.CmbAppFound.IsDropDownOpen = $script:appFound.Count -gt 1
    Set-Status "$($script:appFound.Count) found for $query. Pick one and click Add."
}
$ui.BtnAppFind.Add_Click({ Invoke-Safely { Find-AppOnline } })
$ui.TxtAppFind.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq [Windows.Input.Key]::Return) { $e.Handled = $true; Invoke-Safely { Find-AppOnline } } })
$ui.BtnAppFoundAdd.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $i = $ui.CmbAppFound.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:appFound.Count) { return }
    $p = $script:appFound[$i]
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $d = New-AppFromWinget -AppRoot (Join-Path $script:root 'Applications') -Id $p.Id -Version $p.Version -DisplayName $p.Name }
    finally { $window.Cursor = $null }
    Update-Library; Update-Answers
    $ui.GridLibrary.SelectedItem = @($ui.GridLibrary.ItemsSource | Where-Object { $_.Kind -eq 'Application' -and $_.Name -eq $d.name })[0]
    Set-Status "Added $($d.name) $($p.Version): the PC downloads it from the publisher when it installs it"
} })

$ui.GridLibrary.Add_SelectionChanged({
    $row = $ui.GridLibrary.SelectedItem
    $ui.TxtLibIssues.Text = if (-not $row) { '' } elseif ($row.Kind -eq 'Application') {
        $lines = @("Install: $($row.Command)")
        if ($row.Download) { $lines += "Downloaded at install from: $($row.Download)" }
        if ($row.Detection) { $lines += "Detection: $($row.Detection)" }
        if ($row.Definition -and $row.Definition.notes) { $lines += "Notes: $($row.Definition.notes)" }
        $lines += @($row.Issues | ForEach-Object { "- $_" })
        $lines -join "`r`n"
    } else {
        $lines = @()
        if ($row.CommandLine) { $lines += "Runs: $($row.CommandLine)" }
        if ($row.Definition) { $lines += "Timeout $($row.Definition.timeoutMinutes) min, success codes $($row.Definition.successCodes -join ', ')$(if ($row.Definition.stopOnFailure) { ', stops the deployment when it fails' })" }
        $lines += @($row.Issues | ForEach-Object { "- $_" })
        $lines -join "`r`n"
    }
    # The details box only shows while a row is selected; a problem shows in red.
    $ui.TxtLibIssues.Visibility = if ($ui.TxtLibIssues.Text) { 'Visible' } else { 'Collapsed' }
    if ($row -and $row.Issues) { $ui.TxtLibIssues.SetResourceReference([Windows.Controls.Control]::ForegroundProperty, 'ErrorBrush') }
    else { $ui.TxtLibIssues.ClearValue([Windows.Controls.Control]::ForegroundProperty) }
})

#endregion

#region Driver library

# Find a model online: type the PC model, pick the pack, download it (the progress shows in the pack's library row).
$script:driverFound = @()
function Find-DriverPackOnline {
    $query = $ui.TxtDriverFind.Text.Trim()
    if (-not $query) { Set-Status 'Type the PC model to find, for example Latitude 5521.'; return }
    $ui.CmbDriverFound.Items.Clear(); $ui.CmbDriverFound.IsEnabled = $false; $ui.BtnDriverFoundDownload.IsEnabled = $false
    Set-Status "Searching the Dell, HP and Lenovo catalogs for $query..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    $window.Dispatcher.Invoke([action]{}, 'Background')   # let the status paint before the catalogs download
    try { $r = Find-VendorDriverPackOnline -Query $query -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root }) }
    finally { $window.Cursor = $null }
    $script:driverFound = @($r.Packs | Select-Object -First 50)
    foreach ($p in $script:driverFound) { [void]$ui.CmbDriverFound.Items.Add((Format-VendorDriverPack $p)) }
    $err = if ($r.Errors) { " $(@($r.Errors)[0])" } else { '' }
    if (-not $script:driverFound.Count) { Set-Status "No driver pack found for $query. Try fewer words or the SKU.$err"; return }
    $ui.CmbDriverFound.SelectedIndex = 0; $ui.CmbDriverFound.IsEnabled = $true; $ui.BtnDriverFoundDownload.IsEnabled = $true
    $ui.CmbDriverFound.IsDropDownOpen = $script:driverFound.Count -gt 1
    $more = if (@($r.Packs).Count -gt 50) { ' (first 50 shown, type more of the name)' } else { '' }
    Set-Status "$($script:driverFound.Count) found for $query$more. Pick one and click Download.$err"
}
$ui.BtnDriverFind.Add_Click({ Invoke-Safely { Find-DriverPackOnline } })
$ui.TxtDriverFind.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq [Windows.Input.Key]::Return) { $e.Handled = $true; Invoke-Safely { Find-DriverPackOnline } } })
$ui.BtnDriverFoundDownload.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $i = $ui.CmbDriverFound.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:driverFound.Count) { return }
    $p = $script:driverFound[$i]
    if ($p.Installed -like 'Yes*' -and -not (Confirm-Action "$($p.Maker) $($p.Model) $($p.Version) is already in the library. Download it again?")) { return }
    Start-DriverPackDownload -Packs @($p) -ContentRoot $script:root -SrcDir $srcDir -Owner $window
    Set-Status "Downloading the $(Format-DriverPackName $p) driver pack ($($p.SizeMB) MB). Its row in the library shows the progress."
} })

function Show-DriverPacksFound([object[]]$Packs) {
    # Puts packs in the Find a model online box, the first one picked, ready for Download.
    $ui.CmbDriverFound.Items.Clear()
    $script:driverFound = @($Packs)
    foreach ($p in $script:driverFound) { [void]$ui.CmbDriverFound.Items.Add((Format-VendorDriverPack $p)) }
    $ui.CmbDriverFound.SelectedIndex = 0; $ui.CmbDriverFound.IsEnabled = $true; $ui.BtnDriverFoundDownload.IsEnabled = $true
}
$ui.BtnUnknownFind.Add_Click({ Invoke-Safely {
    $m = $ui.GridUnknown.SelectedItem
    if (-not $m) { Set-Status 'Select a model in the list first.'; return }
    # Its maker's catalog by SKU or machine type first (exact), then a search by name.
    Set-Status "Looking up the $($m.Maker) $($m.Model) pack..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    $window.Dispatcher.Invoke([action]{}, 'Background')
    try { $hit = @(Add-UnknownModelPacks -Models @($m.PSObject.Copy()) 3>$null)[0] } finally { $window.Cursor = $null }
    $ui.TxtDriverFind.Text = if ($m.Sku) { $m.Sku } elseif ($m.MachineType) { $m.MachineType } else { $m.Model }
    if ($hit.Pack) {
        Show-DriverPacksFound @($hit.Pack)
        Set-Status "Found $($hit.PackText). Click Download."
    } else {
        $ui.TxtDriverFind.Text = $m.Model
        Find-DriverPackOnline
    }
} })
$ui.BtnUnknownInbox.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridUnknown.SelectedItems)
    if (-not $rows) { Set-Status 'Select the models that need no driver pack first.'; return }
    if (-not (Confirm-Action ("Deploy these with Windows inbox drivers only, without a warning?`n`n" + (($rows | ForEach-Object { "$($_.Maker) $($_.Model)" }) -join "`n")))) { return }
    foreach ($r in $rows) { Set-UnknownModelInbox -ContentRoot $script:root -Model $r }
    Update-Drivers
    Set-Status "$($rows.Count) model(s) set to Windows inbox drivers"
} })

function Remove-DriverRow {
    $row = $ui.GridDrivers.SelectedItem
    if ($row -isnot [ImagingTool.DriverRow]) { return }
    # A download's row: the failed download's message goes (a running one stays); the catalog entry is not touched.
    if ($row.DownloadJob) {
        if ($row.Busy) { Set-Status "$($row.Maker) $($row.Model) is still downloading. It can be removed once it ends." }
        elseif (Clear-RowJobMessage -Grid 'drivers' -Row $row) { Set-Status "Removed the failed download of $($row.Maker) $($row.Model)." }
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
    Set-Status "Driver library saved ($(@($script:drivers | Where-Object { -not $_.IsDownloadEntry }).Count) entries)"
}

# Typed in the grid: opening the tab again does not reload (and lose) a row still being edited.
$ui.GridDrivers.Add_CellEditEnding({ $script:driversEdited = $true })
# A finished row edit (Enter, or another row clicked) is saved at once, after the grid has put it in the row.
$ui.GridDrivers.Add_RowEditEnding({
    param($sender, $e)
    if ($e.EditAction -ne 'Commit') { return }
    [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{ Invoke-Safely { Save-DriverLibrary } })
})
# A row still being typed in when the console closes is kept too.
$window.Add_Closing({
    if (-not $script:driversEdited) { return }
    try { [void]$ui.GridDrivers.CommitEdit('Row', $true); Save-DriverLibrary } catch { }
})
# Newer driver packs: each time the Driver Library opens, the Dell, HP and Lenovo catalogs (read from the cache,
# downloaded at most once a day) are checked in the background for packs newer than the downloaded ones in the
# library. Their rows say "Newer pack: A12, 2026-11-02"; right-click > Download the newer pack (Patrick, 2026-11-30).
# The same check finds the pack of every row whose folder is missing or empty and downloads it by itself, each pack
# at most once a day (Patrick, 2026-12-05: when the files are missing, look online and download them).
$script:driverUpdates = @{}
$script:driverUpdateCheck = $null
$script:driverUpdateTimer = [Windows.Threading.DispatcherTimer]::new()
$script:driverUpdateTimer.Interval = [timespan]::FromMilliseconds(500)
$script:driverUpdateTimer.Add_Tick({ try { Complete-DriverUpdateCheck } catch { $script:driverUpdateTimer.Stop(); $script:driverUpdateCheck = $null } })

function Start-DriverUpdateCheck {
    if ($script:driverUpdateCheck -or -not (Test-ContentRoot $script:root)) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Report, $Root)
        Import-Module $Module -Force
        Import-Module $Report -Force
        $u = Get-DriverPackUpdates -ContentRoot $Root
        $missing = try { Get-MissingDriverPacks -ContentRoot $Root } catch { [pscustomobject]@{ Packs = @(); NotFound = @(); Errors = @("$($_.Exception.Message)") } }
        [pscustomobject]@{ Updates = @($u.Updates); Errors = @($u.Errors); Missing = $missing }
    }).AddArgument((Join-Path $PSScriptRoot 'DriverPacks.psm1')).AddArgument((Join-Path $PSScriptRoot 'DriverReport.psm1')).AddArgument($script:root)
    $script:driverUpdateCheck = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Root = $script:root }
    $script:driverUpdateTimer.Start()
}

function Complete-DriverUpdateCheck {
    $c = $script:driverUpdateCheck
    if (-not $c) { $script:driverUpdateTimer.Stop(); return }
    if (-not $c.Handle.IsCompleted) { return }
    $script:driverUpdateTimer.Stop()
    $script:driverUpdateCheck = $null
    try {
        $r = @($c.PS.EndInvoke($c.Handle))[0]
        if (-not $r -or $c.Root -ne $script:root) { return }
        $found = @{}
        foreach ($u in @($r.Updates)) { $found["$($u.Path)"] = $u }
        $script:driverUpdates = $found
    } catch { return } finally { try { $c.PS.Dispose() } catch { } }
    Show-DriverPackUpdates
    if (Start-MissingDriverDownloads -Missing $r.Missing) { return }
    if ($script:driverUpdates.Count -and $ui.Tabs.SelectedItem -eq $ui.TabDrivers) {
        Set-Status "$($script:driverUpdates.Count) driver pack(s) have a newer version from their maker. Click Update above the library."
    }
}

function Start-MissingDriverDownloads {
    # Downloads the packs of the library rows whose folder is missing or empty (Get-MissingDriverPacks): their rows
    # show the download like any other. Skips a pack already downloading, and one started in the last day
    # (Select-AutoDownloadPacks), so a failed one is not retried on every refresh. True when downloads started.
    param($Missing)
    if (-not $Missing -or -not (Test-ContentRoot $script:root)) { return $false }
    foreach ($m in @($Missing.NotFound)) {
        $row = @($script:drivers | Where-Object { $_.Path -eq $m.Path -and -not $_.DownloadJob })[0]
        if ($row) { $row.StatusTip = "$($row.Status): $($m.PackText). Import the pack by hand (Import...)." }
    }
    $busy = @($script:WindowlessJobs | Where-Object { $_.Packs -and -not ($_.View -and $_.View.Finished) } | ForEach-Object { @($_.Packs) } | ForEach-Object { "$($_.Url)" })
    $packs = @(Select-AutoDownloadPacks -Packs @(@($Missing.Packs | ForEach-Object { $_ }) | Where-Object { "$($_.Url)" -notin $busy }))
    if (-not $packs) { return $false }
    Start-DriverPackDownload -Packs $packs -ContentRoot $script:root -SrcDir $srcDir -Owner $window | Out-Null
    $names = (@($packs | ForEach-Object { Format-DriverPackName $_ }) -join ', ')
    Set-Status "Driver files missing: downloading $(if ($packs.Count -eq 1) { 'the pack' } else { "$($packs.Count) packs" }) from the maker by itself ($names). The rows show the progress."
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
    # Above the library: which packs have a newer version, and an Update button for them all (Patrick, 2026-12-05).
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
    Set-Status "Downloading $($pending.Count) newer driver pack(s). Their rows show the progress; the old drivers stay until the new ones are extracted."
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
        $row.StatusTip = "$($row.Status) in the library ($($u.Have.version), $($u.Have.released)). $($u.Pack.Maker) has a newer pack: $($u.Pack.Version), $($u.Pack.Released), $($u.Pack.SizeMB) MB.`nRight-click the row: Download the newer pack."
        $row.Status = Format-DriverPackUpdate $u
    }
}

function Start-DriverPackUpdate {
    $u = $script:driverUpdates["$($ui.GridDrivers.SelectedItem.Path)"]
    if (-not $u -or -not (Test-RootReady)) { return }
    $p = $u.Pack
    Start-DriverPackDownload -Packs @($p) -ContentRoot $script:root -SrcDir $srcDir -Owner $window
    $script:driverUpdates.Remove("$($u.Path)")
    Show-DriverUpdateBanner
    Set-Status "Downloading the newer $(Format-DriverPackName $p) driver pack ($($p.SizeMB) MB). Its row shows the progress; the old drivers stay until the new ones are extracted."
}

# Right-click a row: Download the newer pack (when there is one), Remove row (also the Delete key), and for a
# download Open the log, Clear the message (as on the Images and Computers tabs).
Add-RowJobMenu -DataGrid $ui.GridDrivers -Grid 'drivers' -Items @(
    @{ Header = 'Download the newer pack'; Click = { Start-DriverPackUpdate }
       When = { param($row) [bool]($row -and $row.Path -and $script:driverUpdates.ContainsKey("$($row.Path)") -and -not $row.DownloadJob) } }
    @{ Header = 'Remove row'; Click = { Remove-DriverRow } })
Add-RowDeleteKey -DataGrid $ui.GridDrivers -Action { Remove-DriverRow }

$ui.BtnDriverImport.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $pick = Show-DriverImportDialog -Owner $window
    if (-not $pick) { return }
    $maker = $pick.Maker; $model = $pick.Model
    $window.Cursor = 'Wait'
    Set-Status "Importing $maker $model..."
    try {
        # The SKUs / machine types come from the maker's catalog; without them the pack matches by model name.
        $ids = Find-DriverPackIds -Maker $maker -Model $model
        $result = Import-DriverPack -ContentRoot $script:root -Source $pick.Source -Maker $maker -Model $model `
            -Sku "$($ids.Sku)" -MachineType "$($ids.MachineType)"
    } finally { $window.Cursor = $null }
    Update-Drivers
    $idText = (@($ids.Sku, $ids.MachineType) | Where-Object { $_ }) -join ', '
    Set-Status ("Imported $($result.InfCount) drivers to Drivers\$($result.Path)" +
        $(if ($idText) { " (matches $idText)" } else { ' (not in the maker''s catalog: matches by model name)' }))
    if ($result.InfCount -eq 0) { Show-Error 'No .inf files were found after import. The pack may need extracting first.' }
} })

#endregion

#region Computers (Active Directory)

$script:adRows = @()
$script:adOnline = @{}

function Get-AdSettings {
    # The Computers tab's domain controller (set on Deploy Settings), kept in console.json (never a password).
    # domain is only what an older console saved.
    $c = Get-ConsoleConfig
    if ($c.PSObject.Properties['activeDirectory'] -and $c.activeDirectory) { return $c.activeDirectory }
    [pscustomobject]@{ domain = ''; server = '' }
}

function Save-AdSettings {
    param([string]$Server)
    $c = Get-ConsoleConfig
    $old = Get-AdSettings
    $ad = [pscustomobject]@{
        domain     = "$($old.domain)"
        server     = $(if ($PSBoundParameters.ContainsKey('Server')) { $Server.Trim() } else { "$($old.server)" })
    }
    $c | Add-Member -NotePropertyName activeDirectory -NotePropertyValue $ad -Force
    Save-ConsoleConfig $c
}

function Get-ShareAccount {
    # The account on the Deploy Settings tab, or $null when none is set there.
    if (-not (Test-ContentRoot $script:root)) { return $null }
    $v = Get-DeploySettingsView -ContentRoot $script:root
    if (-not $v.ShareUser) { return $null }
    $v
}

function Get-AdConnection {
    # Where the Computers tab reads Active Directory: the domain controller from Deploy Settings and its domain.
    $ad = Get-AdSettings
    $share = Get-ShareAccount
    $server = "$($ad.server)".Trim()
    [pscustomobject]@{
        Server = $server
        Domain = Resolve-AdDomain -Server $server -Account $(if ($share) { $share.ShareUser }) -Saved "$($ad.domain)" -Default (Get-AdDefaultDomain)
    }
}

function Get-AdCredential {
    # The Deploy Settings account with the password saved there, never asked; $null (the account the console runs
    # as) when Deploy Settings has no account.
    $share = Get-ShareAccount
    if (-not $share) { return $null }
    $pw = Get-SharePassword -ContentRoot $script:root
    if (-not $pw) { throw "No password saved for $($share.ShareUser) on the Deploy Settings tab. Save it there first." }
    [pscredential]::new($share.ShareUser, (ConvertTo-SecureString $pw -AsPlainText -Force))
}

function Get-ReimageShare {
    # Reimage jobs go on the deployment share, where WinPE looks for them. None before a content root is chosen (first
    # start on a new PC), which stopped the console at start (found by tests/ConsoleStartup.Tests.ps1).
    if (-not (Test-ContentRoot $script:root)) { return '' }
    "$((Get-DeploySettings -ContentRoot $script:root).share.path)".Trim()
}

function Get-NetworkBootRebuild {
    # Why Reimage must build the network boot image first, or $null when it is ready (Get-NetworkBootRebuildReason).
    $stale = try { Get-StaleBootImageMessage -Console $script:toolVersion -ContentRoot $script:root } catch { $null }
    $boot = Get-NetworkBootImage -ContentRoot $script:root
    $settingsFile = Join-Path $script:root 'config\deploy-settings.json'
    $newer = $boot.Exists -and (Test-Path -LiteralPath $settingsFile) -and
        (Get-Item -LiteralPath $settingsFile).LastWriteTime -gt (Get-Item -LiteralPath $boot.Path).LastWriteTime
    Get-NetworkBootRebuildReason -Settings (Get-DeploySettings -ContentRoot $script:root) -Boot $boot -Stale "$stale" -SettingsNewer:$newer
}

#region Warranty column (Warranty.psm1; Patrick, 2026-12-01)

# Off for now (Patrick, 2026-12-04): no Warranty column on the Computers tab, no Deploy Settings section 6 and no
# lookups with the makers. The code stays: $true shows the section and the column again and turns the lookup back on.
$script:warrantyFeature = $false
if ($script:warrantyFeature) {
    $ui.ExpSettingsWarranty.Visibility = 'Visible'
    foreach ($c in @($ui.GridAd.Columns | Where-Object { "$($_.Header)" -eq 'Warranty' })) { $c.Visibility = 'Visible' }
} else {
    # Taken out of the grid, so the column chooser (right-click a header) does not offer it either.
    foreach ($c in @($ui.GridAd.Columns | Where-Object { "$($_.Header)" -eq 'Warranty' })) { [void]$ui.GridAd.Columns.Remove($c) }
}
$script:warrantyKeys = Read-WarrantyKeys
$script:warrantyReady = @(Get-WarrantyMakersReady $script:warrantyKeys)
$script:warrantyCache = Read-WarrantyCache
$script:warrantyCheck = $null
$script:warrantyCheckedAt = [datetime]::MinValue
$script:warrantyTimer = [Windows.Threading.DispatcherTimer]::new()
$script:warrantyTimer.Interval = [timespan]::FromMilliseconds(700)
$script:warrantyTimer.Add_Tick({ try { Complete-WarrantyCheck } catch { $script:warrantyTimer.Stop(); $script:warrantyCheck = $null } })

function Start-WarrantyCheck {
    # In the background, at most every 6 hours: asks the makers about the PCs whose agent checks in and whose cached
    # warranty is missing or a week old.
    param([object[]]$CheckIns, [switch]$Now)
    if (-not $script:warrantyFeature -or $script:warrantyCheck -or -not $script:warrantyReady) { return }
    if (-not $Now -and ((Get-Date) - $script:warrantyCheckedAt).TotalHours -lt 6) { return }
    $pcs = @($CheckIns | Where-Object { $_.serial } | ForEach-Object { [pscustomobject]@{ serial = "$($_.serial)"; maker = "$($_.maker)" } })
    if (-not $pcs) { return }
    $script:warrantyCheckedAt = Get-Date
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Pcs, $Keys)
        Import-Module $Module -Force
        Update-WarrantyCache -Pcs $Pcs -Keys $Keys
    }).AddArgument((Join-Path $srcDir 'Warranty.psm1')).AddArgument($pcs).AddArgument($script:warrantyKeys)
    $script:warrantyCheck = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    $script:warrantyTimer.Start()
}

function Complete-WarrantyCheck {
    $c = $script:warrantyCheck
    if (-not $c) { $script:warrantyTimer.Stop(); return }
    if (-not $c.Handle.IsCompleted) { return }
    $script:warrantyTimer.Stop()
    $script:warrantyCheck = $null
    $r = try { @($c.PS.EndInvoke($c.Handle))[0] } catch { $null } finally { try { $c.PS.Dispose() } catch { } }
    $script:warrantyCache = Read-WarrantyCache
    if ($r -and @($r.Errors)) { Set-Status "Warranty lookup: $(@($r.Errors)[0])" }
    if ($r -and $r.Checked) { Update-AdRowsLive }
}

#endregion

function Show-AdRows {
    $states = @{}
    if ($script:adRows -and (Test-ContentRoot $script:root)) {
        $share = Get-ReimageShare
        if ($share) { try { $states = Get-ReimageStates -ContentRoot $share } catch { } }
    }
    $checkIns = @(if ($script:adRows) { Get-ConsoleAgentCheckIns })
    Send-AgentUpdates $checkIns
    Start-WarrantyCheck -CheckIns $checkIns
    # Keep the selected PCs selected when the Agent column fills in.
    $picked = @($ui.GridAd.SelectedItems | ForEach-Object Name)
    $script:rowsAd = @(Set-AdRowValues -States $states -CheckIns $checkIns)
    Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd
    if ($picked) { foreach ($row in @($ui.GridAd.ItemsSource | Where-Object { $picked -contains $_.Name })) { [void]$ui.GridAd.SelectedItems.Add($row) } }
    # Install agent and Reimage running now: in each PC's Agent and Reimage columns.
    Update-AdRowJobs
}

function Update-AdRowsLive {
    # While the Computers tab is open, each time an agent checks in (and every 30 s, for PCs that went offline): the
    # Agent, IP and Reimage columns from the latest check-ins, on the
    # same rows (no new list: the scroll position, sort and selection stay). The network check is not run again.
    if (-not $script:adRows -or $script:adCheck -or -not $ui.GridAd.ItemsSource) { return }
    $states = @{}
    $share = Get-ReimageShare
    if ($share) { try { $states = Get-ReimageStates -ContentRoot $share } catch { } }
    $checkIns = @(Get-ConsoleAgentCheckIns)
    Send-AgentUpdates $checkIns
    $null = Set-AdRowValues -States $states -CheckIns $checkIns
    Update-AdRowJobs
    try { $ui.GridAd.Items.Refresh() } catch { }
}

# The columns Set-AdRowValues writes on each Computers row. They are added once per row, then only set: Add-Member
# for each value of each row made the tab slow with hundreds of PCs (Patrick, 2026-12-01).
$script:adRowColumns = @('IpAddress', 'Agent', 'AgentDetail', 'HasAgent', 'Health', 'HealthDetail', 'HealthWarn', 'Updates', 'UpdatesDetail',
    'UpdatesWarn', 'Warranty', 'WarrantyDetail', 'WarrantyWarn', 'Serial', 'AgentOtherKey', 'RenamedTo', 'Reimage')

function Set-AdRowValues($States, $CheckIns) {
    $checkIns = @($CheckIns)
    $states = if ($States) { $States } else { @{} }
    $keyId = Get-ConsoleKeyId
    # PCs a reimage renamed (the answer file names them): their old computer account is still in Active Directory.
    $share = Get-ReimageShare
    $renames = @{}
    if ($share) { try { $renames = Get-ReimageRenames -ContentRoot $share -CheckIns $checkIns } catch { } }
    # Each PC's check-in by name from one table (the first one for a name, in any case), not a search through every
    # check-in for every PC.
    $byName = @{}
    foreach ($c in $checkIns) { $n = "$($c.computerName)"; if ($n -and -not $byName.ContainsKey($n)) { $byName[$n] = $c } }
    $makersReady = @($script:warrantyReady)
    $checking = [bool]$script:adCheck
    @(foreach ($row in @($script:adRows)) {
        $props = $row.PSObject.Properties
        if (-not $props['Reimage']) { foreach ($col in $script:adRowColumns) { if (-not $props[$col]) { $props.Add([Management.Automation.PSNoteProperty]::new($col, $null)) } } }
        $check = if ($script:adOnline.ContainsKey($row.Address)) { $script:adOnline[$row.Address] }
        $agent = if ($row.Name -and $byName.ContainsKey("$($row.Name)")) { $byName["$($row.Name)"] } else { $null }
        $view = Get-AgentRowView -Check $check -Agent $agent -Name $row.Name -CurrentCode $script:agentCode -KeyId $keyId -Checking:$checking
        # The address the online check reached; when the network check got no way in, the one the PC's agent reported
        # lately (the PC's own word, DNS can be old); a PC found by IP shows that IP.
        $agentIp = if ($agent -and $agent.Online -and $agent.ipAddress) { "$($agent.ipAddress)" } else { '' }
        $ip = if ($check -and $check.Ip -and ($check.Online -or -not $agentIp)) { $check.Ip } elseif ($agentIp) { $agentIp } elseif ($check -and $check.Ip) { $check.Ip } elseif ($row.Address -match '^\d+(\.\d+){3}$') { $row.Address } else { '' }
        $row.IpAddress = $ip
        $row.Agent = $view.Agent
        $row.AgentDetail = $view.AgentDetail
        $row.HasAgent = [bool]($agent -and $agent.Online)
        # Health, Updates and Warranty columns: from the agent's check-in and the warranty cache (Patrick, 2026-12-01).
        $h = Format-PcHealth $(if ($agent -and $agent.PSObject.Properties['health']) { $agent.health }) -FreeC $(if ($agent -and $agent.PSObject.Properties['freeC']) { $agent.freeC })
        $u = Format-PatchLevel $(if ($agent -and $agent.PSObject.Properties['patch']) { $agent.patch })
        $w = Format-Warranty -Entry $(if ($agent) { Get-CachedWarranty -Cache $script:warrantyCache -Serial "$($agent.serial)" }) -Maker $(if ($agent) { "$($agent.maker)" }) -Configured:($makersReady -contains (Get-WarrantyMaker $(if ($agent) { "$($agent.maker)" })))
        $row.Health = $h.Text; $row.HealthDetail = $h.Detail; $row.HealthWarn = $h.Warn
        $row.Updates = $u.Text; $row.UpdatesDetail = $u.Detail; $row.UpdatesWarn = $u.Warn
        $row.Warranty = $w.Text; $row.WarrantyDetail = $w.Detail; $row.WarrantyWarn = $w.Warn
        $row.Serial = $(if ($agent) { "$($agent.serial)" } else { '' })
        # An agent that trusts another console key refuses this console's jobs: Reimage installs it again first.
        $row.AgentOtherKey = [bool]($agent -and $agent.Online -and (Test-AgentKeyMismatch -Agent $agent -KeyId $keyId))
        $renamedTo = if ($renames.ContainsKey($row.Name) -and -not $agent) { $renames[$row.Name] } else { '' }
        $row.RenamedTo = $renamedTo
        $row.Reimage = $(if ($states.ContainsKey($row.Name)) { $states[$row.Name] } elseif ($renamedTo) { "Renamed to ${renamedTo}: old account" } else { '' })
        $row
    })
}

function Update-Computers {
    $answers = @(if (Test-ContentRoot $script:root) { Get-ChildItem (Join-Path $script:root 'AnswerFiles') -Filter *.xml -File -ErrorAction SilentlyContinue | ForEach-Object BaseName })
    $picked = $ui.CmbAdAnswer.SelectedItem
    $ui.CmbAdAnswer.ItemsSource = $answers
    # No default answer file: keep the one picked, or the only one there is.
    $ui.CmbAdAnswer.SelectedItem = if ($picked -and $answers -contains $picked) { $picked } elseif ($answers.Count -eq 1) { $answers[0] } else { $null }
    Update-AgentInstaller
    Show-AdRows
}

function Update-AgentInstaller {
    # <share>\Agent\Install-Agent.cmd: for a PC the console cannot reach, run on it as administrator. Never fails the tab.
    try {
        $share = Get-ReimageShare
        $statusFolder = Get-DashboardFolder
        if (-not $share -or $share -notlike '\\*' -or -not $statusFolder -or $statusFolder -notlike '\\*') { return }
        $settings = Get-DeploySettings -ContentRoot $script:root
        $cfg = if ($settings -and $settings.PSObject.Properties['agent']) { $settings.agent } else { $null }
        if ($cfg -and $cfg.PSObject.Properties['enabled'] -and -not $cfg.enabled) { return }
        $key = Get-AgentPublicKey -ContentRoot $script:root -Create
        $config = New-AgentConfig -StatusFolder $statusFolder -PublicKeys @($key) -CheckInSeconds (Get-AgentCheckInSeconds $settings) `
            -Deploy ([pscustomobject]@{ answerFile = ''; image = ''; toolVersion = ''; deployedAt = '' })
        $folder = Publish-AgentInstaller -Folder "$($share.TrimEnd('\'))\Agent" -SourceDir $srcDir -Config $config
        $agentItem = @($ui.GridAd.ContextMenu.Items | Where-Object { $_ -is [Windows.Controls.MenuItem] -and "$($_.Header)" -eq 'Install agent' })[0]
        if ($agentItem) {
            $agentItem.ToolTip = "Puts the agent on the selected PCs over PowerShell remoting or file sharing, for PCs imaged before the agent existed. " +
                "For a PC the console cannot reach: on that PC, right-click $folder\Install-Agent.cmd and pick Run as administrator."
        }
    } catch { }
}

function Search-AdComputers {
    # The whole domain: no OU choice (Patrick, 2026-11-23). A PC typed by IP can still be found without Active Directory.
    # Active Directory (and the name of a PC typed by IP) is asked in its own runspace, so the tab shows at once and the
    # window stays free while it answers (Patrick, 2026-12-01: the Computers tab took long to load); Complete-AdSearch
    # shows the list, then the online check runs in the background (Start-AdOnlineCheck).
    # -Select: the PC to select once the list shows. -Quiet: a failure is one line in the status bar, not a message.
    param([string]$Select, [switch]$Quiet)
    Stop-AdSearch
    # The Name box takes a name or pattern, an IP address, or both (GWHZLG3 10.1.2.34). With an IP, the PC is
    # reached at that address, so an old DNS record doesn't matter.
    $find = ConvertFrom-AdSearchText $ui.TxtAdName.Text
    $cred = $null; $skipAd = $false
    $ad = Get-AdSettings
    $share = $null
    try { $cred = Get-AdCredential; $share = Get-ShareAccount }
    catch {
        # A PC typed by IP can still be reimaged without Active Directory (a laptop outside the domain).
        if (-not $find.Ip) { throw }
        $skipAd = $true
    }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Name, $Ip, $SkipAd, $Server, $Account, $Saved, $Cred)
        try {
            Import-Module $Module -Force
            $note = ''
            if ($Ip -and -not $Name) { $Name = Resolve-AdComputerNameFromIp -Ip $Ip }
            $found = @()
            if (-not $SkipAd -and ($Name -or -not $Ip)) {
                try {
                    # This PC's own domain is only asked when the domain controller and the account don't name one:
                    # asking it can take long on a PC outside the domain.
                    $domain = Resolve-AdDomain -Server $Server -Account $Account -Saved $Saved -Default ''
                    if (-not $domain) { $domain = Get-AdDefaultDomain }
                    $found = @(Get-AdComputers -Domain $domain -Server $Server -Name $Name -Credential $Cred)
                } catch {
                    if (-not $Ip) { throw }
                    $found = @()
                }
            }
            if ($Ip) {
                $found = @($found | Where-Object { $Name -and $_.Name -eq $Name.ToUpperInvariant() })
                if (-not $found) {
                    # Not in Active Directory (or no name answered): a PC outside the domain. It has no agent, so it is
                    # reimaged from the USB stick.
                    $found = @(New-LocalComputerRow -Ip $Ip -Name $Name)
                    $note = " $Ip is not in Active Directory: reimage it from the USB stick."
                }
                foreach ($r in $found) { $r.Address = $Ip }
            }
            [pscustomobject]@{ Rows = $found; Note = $note; Error = '' }
        } catch { [pscustomobject]@{ Rows = @(); Note = ''; Error = $_.Exception.Message } }
    })
    $argList = @((Join-Path $srcDir 'ActiveDirectory.psm1'), "$($find.Name)", "$($find.Ip)", $skipAd, "$($ad.server)".Trim(),
        $(if ($share) { "$($share.ShareUser)" } else { '' }), "$($ad.domain)", $cred)
    foreach ($a in $argList) { [void]$ps.AddArgument($a) }
    $script:adSearch = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Select = $Select; Quiet = [bool]$Quiet }
    $window.Cursor = 'AppStarting'
    Set-Status $(if ($find.Ip -and -not $find.Name) { "Asking $($find.Ip) for its name..." } else { 'Searching Active Directory...' })
    $script:adSearchTimer.Start()
}

$script:adSearch = $null
$script:adSearchTimer = [Windows.Threading.DispatcherTimer]::new()
$script:adSearchTimer.Interval = [timespan]::FromMilliseconds(150)
$script:adSearchTimer.Add_Tick({ try { Complete-AdSearch } catch { Stop-AdSearch; Set-Status "Search failed: $($_.Exception.Message)" } })

function Stop-AdSearch {
    # A new search replaces the one still running: its answer is dropped.
    $s = $script:adSearch
    $script:adSearch = $null
    $script:adSearchTimer.Stop()
    $window.Cursor = $null
    if ($s) { try { [void]$s.PS.BeginStop($null, $null) } catch { } }
}

function Complete-AdSearch {
    # Timer tick: when Active Directory answered, the list shows; the PCs with no agent are then checked in the background.
    $s = $script:adSearch
    if (-not $s) { $script:adSearchTimer.Stop(); return }
    if (-not $s.Handle.IsCompleted) { return }
    $script:adSearchTimer.Stop()
    $script:adSearch = $null
    $window.Cursor = $null
    $r = try { @($s.PS.EndInvoke($s.Handle))[0] } catch { [pscustomobject]@{ Rows = @(); Note = ''; Error = $_.Exception.Message } } finally { try { $s.PS.Dispose() } catch { } }
    if (-not $r) { $r = [pscustomobject]@{ Rows = @(); Note = ''; Error = 'Active Directory gave no answer.' } }
    if ("$($r.Error)") {
        if ($s.Quiet) { Set-Status "Could not connect to Active Directory by itself: $($r.Error)" } else { Show-Error "$($r.Error)" }
        return
    }
    $localNote = "$($r.Note)"
    $script:adRows = @($r.Rows | Where-Object { $_ })
    # The list shows now; the Agent column of PCs with no agent fills in when the check in the background is done (Patrick, 2026-11-25: the
    # tab waited for every PC's network check before it showed anything).
    Start-AdOnlineCheck -Note $localNote
    Show-AdRows
    Set-Status "$($script:adRows.Count) computer(s) found.$(if ($script:adCheck) { ' Checking the PCs with no agent...' } elseif ($script:adRows) { " $(Get-AdOnlineSummary)" })$localNote"
    if ($s.Select) { Select-AdRow $s.Select }
}

function Select-AdRow([string]$Name) {
    # Reimage... from the Dashboard: the PC selected on the Computers tab.
    $ui.TxtFilterAd.Text = ''   # so the PC is visible even when the list was filtered
    $row = @($script:rowsAd | Where-Object { "$($_.Name)" -eq $Name })[0]
    if ($row) {
        $ui.GridAd.SelectedItems.Clear(); $ui.GridAd.SelectedItem = $row; $ui.GridAd.ScrollIntoView($row)
        Set-Status "$Name is selected: choose the answer file and click Reimage."
    } else { Set-Status "$Name is not in the domain list: search for it by name or IP on this tab." }
}

$script:adCheck = $null
$script:adCheckTimer = [Windows.Threading.DispatcherTimer]::new()
$script:adCheckTimer.Interval = [timespan]::FromMilliseconds(250)
$script:adCheckTimer.Add_Tick({ try { Complete-AdOnlineCheck } catch { $script:adCheckTimer.Stop(); $script:adCheck = $null; Set-Status "Online check failed: $($_.Exception.Message)" } })

function Stop-AdOnlineCheck {
    # A new search replaces the check still running: it is told to stop and its answer is dropped.
    $c = $script:adCheck
    $script:adCheck = $null
    $script:adCheckTimer.Stop()
    if ($c) { try { [void]$c.PS.BeginStop($null, $null) } catch { } }
}

function Start-AdOnlineCheck {
    # Get-RemoteOnlineState in its own runspace, so the window stays free while it runs; Complete-AdOnlineCheck
    # takes its answer. Only PCs with no agent checking in are checked: the others are reached through their agent.
    # The addresses an agent that stopped checking in last reported are knocked on first: DNS can be old or give a
    # second adapter's address.
    param([string]$Note = '')
    Stop-AdOnlineCheck
    $script:adOnline = @{}
    if (-not $script:adRows) { return }
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $targets = @(Select-RowsWithoutAgent -Rows $script:adRows -CheckIns $checkIns)
    if (-not $targets) { return }
    $known = Get-AgentKnownAddresses -CheckIns $checkIns -Targets $targets
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Names, $Known)
        Import-Module $Module -Force
        Get-RemoteOnlineState -ComputerName $Names -KnownAddress $Known
    }).AddArgument((Join-Path $srcDir 'RemoteReimage.psm1')).AddArgument([string[]]@($targets | ForEach-Object Address)).AddArgument($known)
    $script:adCheck = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Note = $Note }
    $script:adCheckTimer.Start()
}

function Complete-AdOnlineCheck {
    # Timer tick: when the background check is done, its answer fills the Agent column (PCs with no agent) and IP address.
    $c = $script:adCheck
    if (-not $c) { $script:adCheckTimer.Stop(); return }
    if (-not $c.Handle.IsCompleted) { return }
    $script:adCheckTimer.Stop()
    $script:adCheck = $null
    try {
        $out = @($c.PS.EndInvoke($c.Handle))
        $h = if ($out) { $out[0] } else { $null }
        # Every object is -is [psobject], and .BaseObject on a hashtable is a key lookup: unwrap through .PSObject.
        if ($null -ne $h) { $h = $h.PSObject.BaseObject }
        $script:adOnline = if ($h -is [hashtable]) { $h } else { @{} }
        if (-not ($h -is [hashtable]) -and $c.PS.Streams.Error.Count) { throw $c.PS.Streams.Error[0].Exception }
    } catch {
        $script:adOnline = @{}
        Show-AdRows
        Set-Status "$($script:adRows.Count) computer(s) found. Online check failed: $($_.Exception.Message)$($c.Note)"
        return
    } finally { try { $c.PS.Dispose() } catch { } }
    Show-AdRows
    Set-Status "$($script:adRows.Count) computer(s) found. $(Get-AdOnlineSummary)$($c.Note)"
}

function Get-AdOnlineSummary {
    # One line: how many can be reimaged (their agent checks in), and what to do about the first one that can't.
    Get-OnlineSummaryText -Rows @($script:adRows | Where-Object { $script:adOnline[$_.Address] -or $_.HasAgent } | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; State = $(if ($script:adOnline[$_.Address]) { $script:adOnline[$_.Address].State } else { '' }); HasAgent = [bool]$_.HasAgent } })
}

function Invoke-AdAutoConnect {
    # The first time the Computers tab opens: list the computers by itself, unless the Deploy
    # Settings account has no saved password yet. A failure is one line in the status bar; Search tries again.
    if (-not (Test-ContentRoot $script:root)) { return }
    # A search already running (Reimage... from the Dashboard) is not replaced.
    if ($script:adSearch) { return }
    if ((Get-ShareAccount) -and -not (Get-SharePassword -ContentRoot $script:root)) { return }
    try { Search-AdComputers -Quiet }
    catch {
        $window.Cursor = $null
        Set-Status "Could not connect to Active Directory by itself: $($_.Exception.Message)"
    }
}

$ui.BtnAdSearch.Add_Click({ Invoke-Safely { Search-AdComputers } })
$ui.TxtAdName.Add_KeyDown({ param($sender, $e) if ($e.Key -eq 'Return') { Invoke-Safely { Search-AdComputers } } })

function Start-NetworkBootBuild {
    # Builds the network boot image, then starts the reimage waiting in $script:pendingReimage. Reimage calls it when
    # the image is missing, maps another share or is older than the tool (there is no button for it).
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build the network boot image on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return $false }
    $out = Join-Path $script:root 'Boot'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    # No WinPE password: nobody is at the PCs to type it. The share password goes in encrypted with the answer file key.
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"),
        '-SettingsPath', (ConvertTo-Arg (Join-Path $script:root 'config\deploy-settings.json')), '-Target', 'Wim', '-OutputPath', (ConvertTo-Arg $out))
    $job = Start-ConsoleJob -Name 'network-boot' -ArgumentList $buildArgs -Hidden
    $script:bootBuilding = $true
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title 'Building the network boot image' -Hidden -OnFinished {
        $script:bootBuilding = $false
        Invoke-Safely { Start-PendingReimage }
    }
    Set-Status 'Building the network boot image first; the reimage starts when it is done.'
    $true
}

function Start-PendingReimage {
    # The reimage prepared by Reimage..., once the network boot image is ready and the agent installed on the PCs
    # that had none: both run at the same time, and whichever finishes last starts the reimage.
    $p = $script:pendingReimage
    if (-not $p) { return }
    if ($script:bootBuilding -or $p.WaitingAgent) { return }
    $script:pendingReimage = $null
    $why = Get-NetworkBootRebuild
    if ($why) { Show-Error "The reimage did not start: the network boot image build did not finish ($why). Its log is in the Progress window."; return }
    # Only the PCs whose agent checks in now (the ones that just got it included).
    $script:agentCache = $null
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $rows = @($p.Rows | Where-Object { $a = Find-AgentCheckIn -CheckIns $checkIns -ComputerName $_.Name; $a -and $a.Online })
    $left = @($p.Rows | Where-Object { $rows -notcontains $_ } | ForEach-Object Name)
    if (-not $rows) { Show-Error "The reimage did not start: no agent checks in from $($left -join ', ') (see their Agent column)."; return }
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "reimage-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = $_.JoinOU } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Start-RemoteReimage.ps1"),
        '-ContentRoot', (ConvertTo-Arg $p.Share), '-BootWim', (ConvertTo-Arg (Get-NetworkBootImage -ContentRoot $script:root).Path),
        '-AnswerFile', (ConvertTo-Arg $p.Answer), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    # Each PC's agent takes the job: it checks in to the Dashboard's folder, and jobs are signed with this content
    # root's key.
    $statusFolder = Get-DashboardFolder
    if ($statusFolder) { $runArgs += @('-StatusFolder', (ConvertTo-Arg $statusFolder), '-KeyRoot', (ConvertTo-Arg $script:root)) }
    # Each PC is named by the answer file (e.g. its serial) and joins back into the OU it is in now (Patrick, 2026-11-30).
    $runArgs += @('-KeepOU')
    # A time picked in When: the agents keep the job until then (a time that passed while the agents were installed runs now).
    if ($p.StartAt -and $p.StartAt -gt (Get-Date)) { $runArgs += @('-StartAt', (ConvertTo-Arg $p.StartAt.ToString('o'))) }
    $job = Start-ConsoleJob -Name 'reimage' -ArgumentList $runArgs -Hidden
    # Each PC's Reimage column shows its part (RowProgress.ps1), not the Progress window (Patrick, 2026-11-27).
    $null = Start-RowJob -Job $job -Title "Reimaging $($rows.Count) PC(s) with $($p.Answer)$(if ($p.StartAt) { " at $(Format-ReimageStartTime $p.StartAt)" })" -Grid 'ad' -Column 'Reimage' -Keys @($rows | ForEach-Object Name) `
        -Noun 'reimage' -Owner $window -OnFinished { try { Show-AdRows } catch { } }
    Set-Status "Reimage of $($rows.Count) PC(s) started. Each deploy then shows on the Dashboard.$(if ($left) { " Not reimaged (no agent checking in): $($left -join ', ')." })"
}

function Start-AgentInstall {
    # Install agent on -Rows (Install-RemoteAgent.ps1, hidden, shown in each PC's Agent column). It waits for each
    # PC's first check-in. -OnFinished runs when it is done. $false when it can't start (the reason was shown).
    param([object[]]$Rows, [scriptblock]$OnFinished = { try { Show-AdRows } catch { } })
    $statusFolder = Get-DashboardFolder
    if (-not (Get-ReimageShare) -or -not $statusFolder -or $statusFolder -notlike '\\*') {
        Show-Error 'Set Network share on the Deploy Settings tab first: the agents check in to its Status folder.'; return $false
    }
    $local = @($Rows | Where-Object { $_.PSObject.Properties['NotInDomain'] -and $_.NotInDomain })
    if ($local) { Show-Error "$($local[0].Name) is not in the domain: the agent checks in as the computer account, so it only works on domain PCs. Reimage it from the USB stick."; return $false }
    # The key pair is made the first time: the PCs get the public key, the jobs are signed with the private one.
    $null = Get-AgentPublicKey -ContentRoot $script:root -Create
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "agent-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($Rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = ''; local = $false; credentialFile = '' } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Install-RemoteAgent.ps1"),
        '-ContentRoot', (ConvertTo-Arg $script:root), '-StatusFolder', (ConvertTo-Arg $statusFolder), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    $cred = Get-AdCredential
    if ($cred) {
        $credFile = Join-Path $env:TEMP "agent-$stamp-$tag-cred.xml"
        $cred | Export-Clixml -Path $credFile
        $runArgs += @('-CredentialFile', (ConvertTo-Arg $credFile))
    }
    $job = Start-ConsoleJob -Name 'agent' -ArgumentList $runArgs -Hidden
    $null = Start-RowJob -Job $job -Title "Installing the agent on $($Rows.Count) PC(s)" -Grid 'ad' -Column 'Agent' -Keys @($Rows | ForEach-Object Name) `
        -Noun 'install' -Owner $window -OnFinished $OnFinished
    $true
}

# Right-click a PC: Reimage, Cancel reimage, Install agent, then two submenus (On the PC: jobs through its agent;
# Look up: history, installed apps and what Active Directory keeps for it), then Open the log and Clear the message.
# Right-click a column header: tick the columns to show (kept in console.json).
Add-ColumnChooser -DataGrid $ui.GridAd -Key 'ad'
$adHasAgent = { param($r) [bool]($r -and $r.HasAgent) }
$adInDirectory = { param($r) [bool]($r -and $r.DistinguishedName) }
Add-RowJobMenu -DataGrid $ui.GridAd -Grid 'ad' -Items @(
    @{ Header = 'Reimage...'; Click = { Start-AdReimage } }
    @{ Header = 'Cancel reimage'; Click = { Stop-AdReimage } }
    @{ Header = 'Install agent'; Click = { Install-AgentOnSelected }; ToolTip = 'Puts the agent on the selected PCs over PowerShell remoting or file sharing, for PCs imaged before the agent existed. From then on they check in by themselves and take reimage jobs through it. Newly deployed PCs get it at deploy.' }
    @{ Separator = $true }
    @{ Header = 'On the PC'; When = $adHasAgent; ToolTip = 'Jobs the PC''s agent runs without a reimage. Needs the agent checking in.'; Items = @(
        @{ Header = 'Install an app...'; Click = { Send-AdAgentJob -Action installapps }; When = $adHasAgent
           ToolTip = 'Installs an application pack on this PC through its agent, without reimaging. Whoever is signed in can keep working.' }
        @{ Header = 'Run a task...'; Click = { Send-AdAgentJob -Action runtask }; When = $adHasAgent
           ToolTip = 'Runs a script from the task library on this PC now, through its agent, as SYSTEM.' }
        @{ Header = 'Restart...'; Click = { Send-AdAgentJob -Action restart }; When = $adHasAgent
           ToolTip = 'Restarts this PC through its agent, after a 2-minute notice to whoever is signed in.' }
        @{ Header = 'Rename...'; Click = { Send-AdAgentJob -Action rename }; When = $adHasAgent
           ToolTip = 'Renames this PC through its agent, then restarts it. In a domain the PC renames its own computer account, which the domain may refuse: the Agent column then says why.' }
    ) }
    @{ Header = 'Look up'; Items = @(
        @{ Header = 'Deploy history'; Click = { Show-AdDeployHistory }; ToolTip = 'Every deployment of this PC: date, result, answer file, image and time.' }
        @{ Header = 'Installed apps'; Click = { Show-AdInstalledApps }; ToolTip = 'Every app installed on this PC, with a search box. Double-clicking the PC opens it too.' }
        @{ Header = 'BitLocker recovery key'; Click = { Show-AdBitLockerKey }; When = $adInDirectory
           ToolTip = 'The BitLocker recovery keys saved in Active Directory for this PC (needs the right to read them).' }
        @{ Header = 'LAPS password'; Click = { Show-AdLapsPassword }; When = $adInDirectory
           ToolTip = 'The local administrator password Windows LAPS (or legacy LAPS) saved in Active Directory for this PC.' }
    ) }
    @{ Header = 'Delete old AD account...'; Click = { Remove-AdRenamedAccount }; When = { param($r) [bool]($r -and $r.RenamedTo -and $r.DistinguishedName) }
       ToolTip = 'A reimage renamed this PC (the answer file names it), so this computer account is no longer used. Deletes it from Active Directory, with the Deploy Settings account.' }
)
function Show-PickList {
    # A small list to pick one item from (Install an app...); $null when cancelled.
    param([string]$Title, [string]$Prompt, [string[]]$Items)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 420; $w.Height = 460; $w.WindowStartupLocation = 'CenterOwner'; $w.ResizeMode = 'CanResizeWithGrip'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $dock = New-Object Windows.Controls.DockPanel; $dock.Margin = '14'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,8'
    [Windows.Controls.DockPanel]::SetDock($label, 'Top'); [void]$dock.Children.Add($label)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'OK'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [Windows.Controls.DockPanel]::SetDock($buttons, 'Bottom'); [void]$dock.Children.Add($buttons)
    $list = New-Object Windows.Controls.ListBox; $list.ItemsSource = @($Items); [void]$dock.Children.Add($list)
    $w.Content = $dock
    $pick = @{ Value = $null }
    $ok.Add_Click({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    $list.Add_MouseDoubleClick({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    [void]$w.ShowDialog()
    $pick.Value
}

function Show-NamePrompt {
    # A small box to type a new computer name (Rename...), checked as it is typed with the answer file's rules
    # (Test-UnattendComputerName): OK only for a valid name that differs from the current one; $null when cancelled.
    param([string]$Title, [string]$Prompt, [string]$Current, [string]$Suggested)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 440; $w.SizeToContent = 'Height'; $w.ResizeMode = 'NoResize'; $w.WindowStartupLocation = 'CenterOwner'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $panel = New-Object Windows.Controls.StackPanel; $panel.Margin = '16'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,10'
    [void]$panel.Children.Add($label)
    $box = New-Object Windows.Controls.TextBox; $box.MaxLength = 15; $box.CharacterCasing = 'Upper'; $box.Text = "$Suggested".ToUpperInvariant()
    [void]$panel.Children.Add($box)
    $why = New-Object Windows.Controls.TextBlock; $why.TextWrapping = 'Wrap'; $why.Margin = '0,6,0,0'; $why.MinHeight = 18
    try { $why.Foreground = $window.FindResource('WarningBrush') } catch { }
    [void]$panel.Children.Add($why)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'Rename'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [void]$panel.Children.Add($buttons)
    $w.Content = $panel
    $check = {
        $name = $box.Text.Trim()
        $problem = if (-not $name) { '' } elseif ($name -eq "$Current".ToUpperInvariant()) { 'That is its name now.' } else { "$(Test-UnattendComputerName $name)" }
        $why.Text = $problem
        $ok.IsEnabled = [bool]($name -and -not $problem)
    }
    $box.Add_TextChanged($check)
    & $check
    $pick = @{ Value = $null }
    $ok.Add_Click({ $pick.Value = $box.Text.Trim(); $w.DialogResult = $true })
    $w.Add_ContentRendered({ $box.Focus(); $box.SelectAll() })
    [void]$w.ShowDialog()
    $pick.Value
}

function Send-AdAgentJob {
    # Computers tab right-click: Install an app..., Run a task..., Restart..., Rename... through the PC's agent (Patrick, 2026-12-01).
    param([ValidateSet('installapps', 'runtask', 'restart', 'rename')][string]$Action)
    if (-not (Test-RootReady)) { return }
    $row = $ui.GridAd.SelectedItem
    if (-not $row) { return }
    $agent = Find-AgentCheckIn -CheckIns (Get-ConsoleAgentCheckIns) -ComputerName $row.Name
    if (-not $agent -or -not $agent.Online) { Show-Error "$($row.Name) has no agent checking in now: turn it on (and connect it to the network), or Install agent first."; return }
    if ($Action -ne 'installapps' -and -not (Test-AgentFeature -Agent $agent -Feature $Action)) { Show-Error "$($row.Name)'s agent is too old for this. It updates itself while this tab is open; try again in a few minutes."; return }
    $statusFolder = Get-DashboardFolder
    $key = Get-AgentSigningKey -ContentRoot $script:root
    if (-not $key) { Show-Error 'This content root has no agent key (config\secrets\agent-key.xml): the PCs would not trust the job.'; return }
    $who = if ($agent.userSignedIn) { " $($agent.userSignedIn) is signed in." } else { ' Nobody is signed in.' }
    switch ($Action) {
        'installapps' {
            $appRoot = Join-Path $script:root 'Applications'
            $apps = @(Get-AppPackNames -AppRoot $appRoot)
            if (-not $apps) { Show-Error "There is no application pack in $appRoot."; return }
            $app = Show-PickList -Title "Install an app on $($row.Name)" -Prompt 'Pick the application to install. The agent installs it in the background, as first boot does.' -Items $apps
            if (-not $app) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action installapps -Apps @($app) -AppRoot $appRoot -Message "IT is installing $app on this PC."
            Set-Status "Sent $($row.Name) a job to install $app (job $($job.id.Substring(0, 8))). Its Agent column shows how it goes."
        }
        'runtask' {
            $taskRoot = Join-Path $script:root 'Tasks'
            $tasks = @(Get-TaskPackNames -TaskRoot $taskRoot)
            if (-not $tasks) { Show-Error "There is no task in $taskRoot. Add one on the Applications and Tasks tab."; return }
            $task = Show-PickList -Title "Run a task on $($row.Name)" -Prompt 'Pick the task to run. The agent runs it now as SYSTEM, with its timeout and success codes, as first boot does (a FIRSTLOGON task too, so not as the user).' -Items $tasks
            if (-not $task) { return }
            $def = Read-TaskPack -TaskRoot $taskRoot -Name $task
            if ($def.phase -eq 'POSTIMAGE' -and -not (Confirm-Action "$task is a POSTIMAGE task: it was made to run in WinPE on the new Windows partition (W:). Run it on $($row.Name)'s Windows anyway?")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action runtask -Task $task -TaskRoot $taskRoot -Message "IT is running $task on this PC."
            Set-Status "Sent $($row.Name) a job to run $task (job $($job.id.Substring(0, 8))). Its Agent column shows the result."
        }
        'restart' {
            if (-not (Confirm-Action "Restart $($row.Name) in 2 minutes?$who They get a notice to save their work.")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action restart -DelaySeconds 120 -Message 'IT is restarting this PC in 2 minutes. Save your work.'
            Set-Status "Sent $($row.Name) a restart (job $($job.id.Substring(0, 8)))."
        }
        'rename' {
            $new = Show-NamePrompt -Title "Rename $($row.Name)" -Current $row.Name -Suggested $(if ($agent.serial) { "$($agent.serial)" } else { $row.Name }) `
                -Prompt "New name for $($row.Name): letters, digits and dashes, 15 at most. The PC restarts 2 minutes later to take it.$who"
            if (-not $new) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action rename -NewName $new -DelaySeconds 120 -Message "IT is renaming this PC $new. It restarts in 2 minutes: save your work."
            Set-Status "Sent $($row.Name) a rename to $new (job $($job.id.Substring(0, 8))). The new name shows after its restart; the old AD account, if any is left, gets Delete old AD account."
        }
    }
    $script:agentCache = $null
}

function Show-AdBitLockerKey {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.DistinguishedName) { return }
    $conn = Get-AdConnection
    $keys = @(Get-AdBitLockerKeys -DistinguishedName $row.DistinguishedName -Server $conn.Server -Credential (Get-AdCredential))
    if (-not $keys) { Set-Status "No BitLocker recovery key for $($row.Name) in Active Directory (or this account may not read them)."; return }
    $lines = @($keys | ForEach-Object { "Key ID $($_.KeyId.Substring(0, [Math]::Min(8, $_.KeyId.Length)))  saved $(if ($_.Date) { $_.Date.ToString('yyyy-MM-dd HH:mm') } else { '?' })`n$($_.Password)" })
    try { [Windows.Clipboard]::SetText("$($keys[0].Password)") } catch { }
    Show-DetailsWindow -Owner $window -Title 'BitLocker recovery key' -Heading "$($row.Name): match the Key ID the PC shows on its recovery screen" `
        -Lines @($lines -join "`n`n") -Note 'The newest key is copied to the clipboard.'
}

function Show-AdLapsPassword {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.DistinguishedName) { return }
    $conn = Get-AdConnection
    $p = Get-AdLapsPassword -DistinguishedName $row.DistinguishedName -Name $row.Name -Server $conn.Server -Credential (Get-AdCredential)
    if (-not $p) { Set-Status "No LAPS password for $($row.Name) in Active Directory (LAPS is not on, or this account may not read it)."; return }
    if ($p.Encrypted) { Show-Error "$($row.Name)'s LAPS password is encrypted. Install the LAPS PowerShell module on this PC (it comes with Windows 11 and Server 2019+ updates) so the console can decrypt it, or use Get-LapsADPassword."; return }
    try { [Windows.Clipboard]::SetText("$($p.Password)") } catch { }
    Show-DetailsWindow -Owner $window -Title 'LAPS password' -Heading "$($row.Name), $($p.Kind)" `
        -Lines @("Account:    $($p.Account)", "Password:   $($p.Password)", $(if ($p.Expires) { "Changes on: $($p.Expires.ToString('yyyy-MM-dd HH:mm'))" })) `
        -Note 'The password is copied to the clipboard.'
}

function Show-AdInstalledApps {
    # Every app installed on the selected PC (InstalledApps.ps1): its agent's list, else read from the PC now.
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.Name) { Set-Status 'Select a PC first.'; return }
    $folder = $(if (Test-ContentRoot $script:root) { Get-DashboardFolder })
    $cred = $null; $credProblem = ''
    try { if (Test-ContentRoot $script:root) { $cred = Get-AdCredential } } catch { $credProblem = $_.Exception.Message }
    # Its name first, then the address the tab reached (DNS can be old).
    $addresses = [string[]]@(@("$($row.Address)", "$($row.IpAddress)") | Where-Object { $_ })
    $next = Show-InstalledAppsDialog -Owner $window -ComputerName "$($row.Name)" -Address $addresses -Serial "$($row.Serial)" -StatusFolder "$folder" `
        -Credential $cred -CredentialProblem $credProblem -HasAgent:([bool]$row.HasAgent) -SrcDir $srcDir
    if ($next -eq 'installapps') { Send-AdAgentJob -Action installapps }
}
# Double-click a PC (or right-click > Look up > Installed apps): its installed apps (Patrick, 2026-12-01).
$ui.GridAd.Add_MouseDoubleClick({
    param($s, $e)
    Invoke-Safely {
        $hit = $e.OriginalSource -as [Windows.DependencyObject]
        while ($hit -and -not ($hit -is [Windows.Controls.DataGridRow])) { $hit = [Windows.Media.VisualTreeHelper]::GetParent($hit) }
        if ($hit) { Show-AdInstalledApps }
    }
})

function Show-AdDeployHistory {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not (Test-ContentRoot $script:root)) { return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $lines = @(Get-PcDeployHistory -Rows (@($live) + @($history)) -Serial "$($row.Serial)" -ComputerName "$($row.Name)")
    if (-not $lines) { Set-Status "No deployment of $($row.Name) on the Dashboard or in History.$(if (-not $row.Serial) { ' Its serial is not known (no agent), so only its name was looked for.' })"; return }
    Show-DetailsWindow -Owner $window -Title 'Deploy history' -Heading "$($row.Name): $($lines.Count) deployment(s)" -Lines $lines
}
function Remove-AdRenamedAccount {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.RenamedTo -or -not $row.DistinguishedName) { return }
    if (-not (Confirm-Action "Delete the computer account $($row.Name) from Active Directory?`n`nA reimage renamed this PC $($row.RenamedTo), which has its own account now. Its BitLocker recovery keys saved under $($row.Name) go too (the new account has the new ones).`n`n$($row.DistinguishedName)")) { return }
    $conn = Get-AdConnection
    Remove-AdComputerAccount -DistinguishedName $row.DistinguishedName -Server $conn.Server -Credential (Get-AdCredential)
    $script:adRows = @($script:adRows | Where-Object { $_ -ne $row })
    Show-AdRows
    Set-Status "Deleted $($row.Name) from Active Directory (the PC is $($row.RenamedTo) now)."
}
function Start-AdReimage {
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select one or more PCs first (Ctrl+click or Shift+click for several).'; return }
    $answer = $ui.CmbAdAnswer.SelectedItem
    if (-not $answer) { Set-Status 'Choose the answer file to deploy.'; return }
    try { $startAt = Get-ReimageStartTime -At $ui.CmbAdWhen.Text } catch { Show-Error $_.Exception.Message; return }
    $self = @($rows | Where-Object { $_.Name -eq "$env:COMPUTERNAME".ToUpperInvariant() })
    if ($self) { Show-Error "$($self[0].Name) is this PC, the one running the console: reimage it from the USB stick."; return }
    $problems = @(Get-RemoteReimageProblems -Settings (Get-DeploySettings -ContentRoot $script:root))
    if ($problems) { Show-Error $problems[0]; return }
    if ($script:bootBuilding -or $script:pendingReimage) { Show-Error 'A reimage is already waiting (network boot image build or agent install). Try again when it has started.'; return }
    $rebuild = Get-NetworkBootRebuild
    $share = Get-ReimageShare
    if (-not (Test-Path -LiteralPath (Join-Path $share "AnswerFiles\$answer.xml"))) {
        Show-Error "Answer file $answer is not on $share, where the PCs read it. Use the share as the content root, or copy the answer file and its image there."; return
    }
    # Reimage goes through each PC's agent only: a PC without one gets it first (Install agent), then is reimaged
    # once it checks in. A PC outside the domain can't run the agent.
    $local = @($rows | Where-Object { -not $_.HasAgent -and $_.PSObject.Properties['NotInDomain'] -and $_.NotInDomain })
    if ($local) { Show-Error "$($local[0].Name) is not in the domain, so it can't have the agent: reimage it from the USB stick."; return }
    # A PC whose agent trusts another console key (TES: "Refused, it is not signed by the console") gets the agent
    # again too: Install agent gives it this console's key.
    $otherKey = @($rows | Where-Object { $_.HasAgent -and $_.PSObject.Properties['AgentOtherKey'] -and $_.AgentOtherKey })
    $noAgent = @($rows | Where-Object { -not $_.HasAgent }) + $otherKey
    $when = if ($startAt) { " at $(Format-ReimageStartTime $startAt) ($($startAt.ToString('yyyy-MM-dd HH:mm')))" } else { '' }
    $text = "ERASE and reinstall Windows on $($rows.Count) PC(s) with answer file ${answer}${when}?`n`n$(($rows | ForEach-Object Name) -join ', ')`n`n" +
        $(if ($startAt) { 'Each PC must stay on until then. At that time it restarts after a 60 second warning, and anyone logged on loses unsaved work.' }
          else { 'Each PC restarts after a 60 second warning, and anyone logged on loses unsaved work.' })
    if ($noAgent) {
        $names = (@($noAgent | Select-Object -First 5 | ForEach-Object Name) -join ', ') + $(if ($noAgent.Count -gt 5) { ', ...' })
        $text += "`n`nNo agent (or one with another console's key) on ${names}: it is installed first (PowerShell remoting or file sharing, your Deploy Settings account), and each one is reimaged once it checks in. One that can't get it is left as it is."
    }
    if ($rebuild) { $text += "`n`nThe network boot image is built first ($rebuild), which takes a few minutes." }
    # Files people keep only on these PCs (their agents count them about once an hour): nothing copies them.
    $userFiles = @(try { Get-UserFilesWarning -Rows $rows -CheckIns @(Get-ConsoleAgentCheckIns) } catch { })
    if ($userFiles) {
        $text += "`n`nFILES ONLY ON THESE PCS (Desktop, Documents, Downloads, not in OneDrive). They are erased; copy them first if they are needed:`n" +
            ((@($userFiles | Select-Object -First 8) + $(if ($userFiles.Count -gt 8) { "... and $($userFiles.Count - 8) more PC(s)" })) -join "`n")
    }
    if (-not (Confirm-Action $text)) { return }

    $script:pendingReimage = [pscustomobject]@{ Rows = $rows; Answer = "$answer"; Share = $share; WaitingAgent = [bool]$noAgent; StartAt = $startAt }
    if ($rebuild -and -not (Start-NetworkBootBuild)) { $script:pendingReimage = $null; return }
    if ($noAgent) {
        $started = Start-AgentInstall -Rows $noAgent -OnFinished {
            try { Show-AdRows } catch { }
            if ($script:pendingReimage) { $script:pendingReimage.WaitingAgent = $false }
            Invoke-Safely { Start-PendingReimage }
        }
        if (-not $started) { $script:pendingReimage = $null; return }
    }
    if ($noAgent -or $rebuild) {
        $what = if ($noAgent -and $rebuild) { "Installing the agent on $($noAgent.Count) PC(s) and building the network boot image" }
            elseif ($noAgent) { "Installing the agent on $($noAgent.Count) PC(s)" } else { 'Building the network boot image' }
        Set-Status "$what; the reimage starts when it is done."
        return
    }
    Start-PendingReimage
}
$ui.BtnAdReimage.Add_Click({ Invoke-Safely { Start-AdReimage } })
# When: now, or the evening and night hours (any other time can be typed).
foreach ($t in @('Now', '18:00', '19:00', '20:00', '21:00', '22:00', '23:00', '00:00', '02:00', '05:00', '06:00')) { [void]$ui.CmbAdWhen.Items.Add($t) }
$ui.CmbAdWhen.SelectedIndex = 0

function Stop-AdReimage {
    # Cancel reimage (the Computers tab's right-click menu): removes the waiting job of the selected PCs.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs whose reimage to cancel.'; return }
    $share = Get-ReimageShare
    if (-not $share) { return }
    $n = 0
    foreach ($r in $rows) {
        $job = Find-ReimageJobByName -ContentRoot $share -ComputerName $r.Name
        if ($job) {
            Remove-ReimageJob -ContentRoot $share -Serial $job.serial; $n++
            $statusFolder = Get-DashboardFolder
            if ($statusFolder) { try { Remove-AgentJob -StatusFolder $statusFolder -Serial $job.serial } catch { } }
        }
    }
    Show-AdRows
    Set-Status "Cancelled $n waiting reimage(s). A PC already restarting into WinPE then waits for someone at its screen."
}

function Install-AgentOnSelected {
    # Install agent (the Computers tab's right-click menu).
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs to put the agent on (Ctrl+click or Shift+click for several).'; return }
    if (Start-AgentInstall -Rows $rows) { Set-Status "Installing the agent on $($rows.Count) PC(s). Each one checks in within a few minutes." }
}

#endregion

#region Media

$ui.LstMediaPacks.Add_SelectionChanged({ Update-MediaPackTotal })
# The stick type picked last time on this PC (console.json).
if ($config.PSObject.Properties['mediaFromShare'] -and $config.mediaFromShare) { $ui.RdoMediaShare.IsChecked = $true }
$onMediaKind = {
    Invoke-Safely {
        Update-MediaKind
        $c = Get-ConsoleConfig
        $c | Add-Member -NotePropertyName mediaFromShare -NotePropertyValue ($ui.RdoMediaShare.IsChecked -eq $true) -Force
        Save-ConsoleConfig $c
    }
}
$ui.RdoMediaFull.Add_Checked($onMediaKind)
$ui.RdoMediaShare.Add_Checked($onMediaKind)
$ui.BtnUsbRefresh.Add_Click({ Invoke-Safely { Update-UsbDisks } })

function Show-StickCheck {
    # Check the stick: a plugged-in stick this tool built against the content root, for the answer files and driver
    # packs it holds. The list opens in the Details window.
    if (-not (Test-RootReady)) { return }
    $roots = @(Get-DeployStickRoots)
    if (-not $roots) { Show-Error 'No stick built by this tool is plugged in. Its DEPLOY partition needs a drive letter: click Refresh after plugging it in.'; return }
    $stick = $roots[0]
    $d = $ui.CmbUsb.SelectedItem
    if ($d -and $roots.Count -gt 1) {
        foreach ($r in $roots) {
            $n = try { (Get-Partition -DriveLetter $r.Substring(0, 1) -ErrorAction Stop).DiskNumber } catch { $null }
            if ($null -ne $n -and $n -eq $d.Number) { $stick = $r }
        }
    }
    if (Test-NetworkStick -StickRoot $stick) {
        Set-Status "$stick is a WinPE-only stick: it loads the answer files, images, drivers and apps from the share at deploy, so there is nothing on it to compare."
        return
    }
    $on = Get-StickContentChoice -StickRoot $stick
    $names = @($on.AnswerFiles | Where-Object { [IO.File]::Exists([IO.Path]::Combine($script:root, 'AnswerFiles', "$_.xml")) })
    if (-not $names) { Show-Error "None of the answer files on $stick ($(@($on.AnswerFiles) -join ', ')) is in $script:root\AnswerFiles, so there is nothing to compare it with."; return }
    Set-Status "Checking $stick against $script:root..."
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names -DriverPacks @($on.DriverPacks)
        $plan = Get-MediaCopyPlan -ContentRoot $script:root -Folders $content.Folders -Files $content.Files -Exclude $content.Exclude
        $check = Compare-StickContent -Plan $plan -StickRoot $stick
    } finally { $window.Cursor = $null }
    $text = Format-StickCheck -Check $check -StickRoot $stick -ContentRoot $script:root
    $gone = @($on.AnswerFiles | Where-Object { $names -notcontains $_ })
    if ($gone) { $text += [Environment]::NewLine + [Environment]::NewLine + "Answer files on the stick that the content root no longer has: $($gone -join ', ')" }
    $verdict = if ($check.UpToDate) { "$stick matches the content root." } else { "$stick is not up to date: $(@($check.Missing).Count) missing, $(@($check.Changed).Count) changed. Build media updates it." }
    Set-Status $verdict
    Show-DetailsWindow -Owner $window -Title 'Check the stick' -Heading $verdict -Lines @($text)
}
$ui.BtnStickCheck.Add_Click({ Invoke-Safely { Show-StickCheck } })
$ui.CmbUsb.Add_SelectionChanged({ Invoke-Safely { Update-UsbMode } })
$ui.PwdWinPE.Add_PasswordChanged({ Update-WinPEPasswordAgain })
$ui.BtnAdkCheck.Add_Click({ Invoke-Safely { $s = Update-AdkStatus; Set-Status $(if ($s.Ready) { 'Windows ADK and WinPE add-on found' } else { 'Windows ADK or WinPE add-on missing' }) } })
$ui.BtnAdkDownload.Add_Click({ Invoke-Safely { Start-Process (Get-AdkDownloadUrl) } })

$ui.BtnBuild.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build media on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return }
    $settingsPath = Join-Path $script:root 'config\deploy-settings.json'
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"), '-SettingsPath', (ConvertTo-Arg $settingsPath))

    $disk = $ui.CmbUsb.SelectedItem
    if (-not $disk) { Set-Status 'No USB stick selected. Plug one in (under 150 GB) and click Refresh.'; return }
    # A stick always has a WinPE password: the answer files' passwords and the key that decrypts them are on it.
    $pePw = $ui.PwdWinPE.Password
    if (-not $pePw) { Show-Error 'Type the WinPE password. Every stick needs one: it locks the passwords on the stick.'; [void]$ui.PwdWinPE.Focus(); return }
    if ($pePw -ne $ui.PwdWinPE2.Password) { Show-Error 'The two WinPE passwords are not the same.'; [void]$ui.PwdWinPE2.Focus(); return }
    if ($pePw.Length -lt 8) { Show-Error 'The WinPE password needs at least 8 characters.'; [void]$ui.PwdWinPE.Focus(); return }
    $fromShare = $ui.RdoMediaShare.IsChecked -eq $true
    if ($fromShare) {
        # WinPE only: the share must be set, its account usable at deploy, and hold answer files. A share this PC
        # can't read is not a stop: the deploy uses the share account, which this Windows account may not have.
        $share = Get-MediaShare
        $shareNames = @(); $unreachable = $false
        if ($share) {
            try {
                if ([IO.Directory]::Exists($share)) {
                    $af = [IO.Path]::Combine($share, 'AnswerFiles')
                    if ([IO.Directory]::Exists($af)) { $shareNames = @([IO.Directory]::GetFiles($af, '*.xml') | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) }) }
                } else { $unreachable = $true }
            } catch { $unreachable = $true }
        }
        $problems = @(Get-NetworkStickProblems -Settings (Get-DeploySettings -ContentRoot $script:root) -ShareAnswerFiles $shareNames -ShareUnreachable:$unreachable)
        if ($problems) { Show-Error $problems[0]; return }
        $text = if ($disk.Ours) { "USB disk $($disk.Label) becomes a WinPE-only stick: WinPE is replaced and any images, drivers and apps on it are deleted (its Logs folder is kept)." }
            else { "Everything on USB disk $($disk.Label) will be erased." }
        $text += "`n`nAt deploy it loads everything from $share, so the PC needs a network cable."
        if ($unreachable) { $text += " This PC can't open $share right now, so its answer files were not checked." }
        if (-not (Confirm-Action "$text`n`nContinue?")) { return }
    } else {
        # Check the answer files and their images before erasing the stick: without them it boots but can't deploy.
        $names = @($ui.LstMediaAnswers.SelectedItems | ForEach-Object Name)
        if (-not $names) { Show-Error 'Check at least one answer file to put on the USB stick. It says which image the stick deploys.'; return }
        # Every pack checked: the whole driver folder, as before. Otherwise only the checked packs.
        $packArgs = @{}
        $allPacks = @($ui.LstMediaPacks.Items)
        $packs = @($ui.LstMediaPacks.SelectedItems | ForEach-Object Path)
        if ($allPacks -and $packs.Count -lt $allPacks.Count) { $packArgs.DriverPacks = $packs }
        $content = Get-MediaContent -ContentRoot $script:root -AnswerFiles $names @packArgs
        if ($content.Problems) { Show-Error ("The USB stick would not deploy:`n`n" + ($content.Problems -join "`n`n")); return }
        if ($allPacks -and -not $packs -and -not (Confirm-Action 'No driver packs are checked, so PCs deployed from this stick get Windows inbox drivers only. Continue?')) { return }
        if ($disk.Ours) {
            if (-not (Confirm-Action "USB disk $($disk.Label) is updated in place: WinPE is replaced, changed files are copied and files the new content no longer has are deleted (its Logs folder is kept). Continue?")) { return }
        } elseif (-not (Confirm-Action "Everything on USB disk $($disk.Label) will be erased. Continue?")) { return }
    }
    # Deployments the stick holds go to the dashboard first: erasing it would lose them.
    $dashFolder = Get-DashboardFolder
    if ($dashFolder) { Import-StickDashboard $dashFolder }
    $buildArgs += @('-Target', 'Usb', '-UsbDiskNumber', $disk.Number, '-Force')
    if ($disk.Ours) { $buildArgs += '-UpdateOnly' }
    if ($fromShare) { $buildArgs += '-ContentFromShare' }
    else { $buildArgs += @('-ContentSource', (ConvertTo-Arg $script:root), '-AnswerFiles', ($names -join ',')) }
    if (-not $fromShare -and $packArgs.ContainsKey('DriverPacks')) {
        if ($packs) { $buildArgs += @('-DriverPacks', (ConvertTo-Arg ($packs -join '|'))) } else { $buildArgs += '-NoDriverPacks' }
    }
    # WinPE password: checked here, handed to the build in a file in %TEMP% that the build deletes once read
    # (a command line argument would show in the process list).
    # Required (checked before anything is asked, see the top of this handler).
    $pwFile = Join-Path $env:TEMP ("winpe-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($pwFile, $ui.PwdWinPE.Password, (New-Object Text.UTF8Encoding($false)))
    try { Save-WinPEPassword -Password $pePw; $script:winPeSaved = $pePw; Update-WinPEPasswordAgain } catch { }
    $buildArgs += @('-WinPEPasswordFile', (ConvertTo-Arg $pwFile))

    # Its own hidden process: the build takes minutes and must not freeze the console. The Progress window shows
    # each step; the build's log (Open log) has every line.
    $job = Start-ConsoleJob -Name 'media-build' -ArgumentList $buildArgs -Hidden
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title "Building USB stick $($disk.Label)" -Hidden
    Set-Status 'Media build started. The Build progress window shows each step.'
} })

#endregion

#region Settings

function Set-ShareTestText([string]$Text, [string]$Brush) {
    $ui.TxtShareTest.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $Brush)
    $ui.TxtShareTest.Text = $Text
}
$ui.TxtSharePath.Add_TextChanged({ Update-SettingsState })
$ui.PwdShare.Add_PasswordChanged({ Update-SettingsState })
$ui.TxtShareUser.Add_TextChanged({ Update-SettingsState })

$ui.BtnShareTest.Add_Click({ Invoke-Safely {
    $target = $ui.TxtSharePath.Text.Trim()
    if (-not (Get-UncRoot $target)) { Set-ShareTestText 'Type a share like \\SERVER01\Deploy first.' 'ErrorBrush'; return }
    $user = $ui.TxtShareUser.Text.Trim()
    $pw = $ui.PwdShare.Password
    if ($user -and -not $pw -and $script:sharePwSaved) { $pw = Get-SharePassword -ContentRoot $script:root }
    Set-ShareTestText "Connecting to $target..." 'MutedBrush'
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $window.Dispatcher.Invoke([action]{}, 'Background')   # let the line paint before net use blocks
        $r = Test-ShareConnection -SharePath $target -User $user -Password $pw
    } finally { $window.Cursor = $null; $pw = $null }
    Set-ShareTestText $r.Message $(if ($r.Ok) { 'SuccessBrush' } else { 'ErrorBrush' })
    Set-Status $(if ($r.Ok) { 'Share connection works' } else { 'Share connection failed' })
} })

$ui.BtnScanTipOpen.Add_Click({ Invoke-Safely { Start-Process 'windowsdefender://threatsettings' } })
$ui.BtnScanTipCopy.Add_Click({ Invoke-Safely {
    $tip = Get-ScanExclusionTip -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root } else { '' })
    if ($tip) { [Windows.Clipboard]::SetText(($tip.Folders -join [Environment]::NewLine)); Set-Status 'Folders copied: paste each one in Windows Security, Add an exclusion, Folder.' }
} })
$ui.BtnScanTipDone.Add_Click({ Invoke-Safely {
    $c = Get-ConsoleConfig
    $tip = Get-ScanExclusionTip -ContentRoot $(if (Test-ContentRoot $script:root) { $script:root } else { '' }) -Config $c
    $hide = @(@(if ($c.PSObject.Properties['scanTipDismissed']) { @($c.scanTipDismissed) }) + @(if ($tip) { $tip.Folders }) | Where-Object { $_ } | Select-Object -Unique)
    $c | Add-Member -NotePropertyName scanTipDismissed -NotePropertyValue $hide -Force
    Save-ConsoleConfig $c
    Update-ScanTip
} })


$ui.BtnSettingsSave.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $notifyPage = Get-NotifyPage
    $maxText = $ui.TxtMaxAtOnce.Text.Trim()
    $maxAtOnce = 0
    if ($maxText -and (-not [int]::TryParse($maxText, [ref]$maxAtOnce) -or $maxAtOnce -lt 1 -or $maxAtOnce -gt 500)) {
        $ui.TxtSettingsProblem.Text = 'PCs at once must be a number from 1 to 500, or empty for no limit.'; Set-Status "Not saved: $($ui.TxtSettingsProblem.Text)"; return
    }
    $contentUrl = $ui.TxtContentUrl.Text.Trim().TrimEnd('/')
    $problems = @(@(Get-DeploySettingsProblems -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -PasswordSaved $script:sharePwSaved -NewPassword $ui.PwdShare.Password) + @($notifyPage.Problems) + @(Get-ContentServiceUrlProblem $contentUrl) | Where-Object { $_ })
    if ($problems) { $ui.TxtSettingsProblem.Text = $problems[0]; Set-Status "Not saved: $($problems[0])"; return }
    $ui.TxtSettingsProblem.Text = ''
    $r = Save-DeploySettingsPage -ContentRoot $script:root -SharePath $ui.TxtSharePath.Text -ShareUser $ui.TxtShareUser.Text `
        -NewPassword $ui.PwdShare.Password
    $s = Get-DeploySettings -ContentRoot $script:root
    $checks = [pscustomobject]@{
        enabled       = $true
        ignoreDevices = @($ui.TxtCheckIgnore.Text -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    if ($s.PSObject.Properties['checks']) { $s.checks = $checks } else { $s | Add-Member -NotePropertyName checks -NotePropertyValue $checks }
    # PCs at once: share.maxDeploysAtOnce, read by WinPE (Get-MaxDeploysAtOnce).
    if ($s.PSObject.Properties['share'] -and $s.share) {
        $oldMax = if ($s.share.PSObject.Properties['maxDeploysAtOnce']) { [int]"$($s.share.maxDeploysAtOnce)" } else { 0 }
        $s.share.PSObject.Properties.Remove('maxDeploysAtOnce')
        if ($maxAtOnce -gt 0) { $s.share | Add-Member -NotePropertyName maxDeploysAtOnce -NotePropertyValue $maxAtOnce }
        if ($oldMax -ne $maxAtOnce) { $r.MediaOutOfDate = $true }
    }
    # Content service: contentService.url, read by WinPE (Find-ContentRoot); its installer goes in <content root>\ContentService.
    $oldUrl = if ($s.PSObject.Properties['contentService'] -and $s.contentService -and $s.contentService.PSObject.Properties['url']) { "$($s.contentService.url)" } else { '' }
    $s.PSObject.Properties.Remove('contentService')
    if ($contentUrl) {
        $s | Add-Member -NotePropertyName contentService -NotePropertyValue ([pscustomobject]@{ url = $contentUrl })
        try { [void](Publish-ContentServiceInstaller -ContentRoot $script:root -SourceDir $srcDir -Port (Get-ContentServicePort $contentUrl)) }
        catch { Show-Error "The content service installer could not be put in $(Join-Path $script:root 'ContentService'): $($_.Exception.Message)" }
    }
    if ($oldUrl -ne $contentUrl) { $r.MediaOutOfDate = $true }
    # Wired network sign-in (802.1X) in WinPE: network.signIn, read by Find-ContentRoot.
    $signIn = [bool]$ui.ChkNetworkSignIn.IsChecked
    if ($signIn -ne (Test-WiredSignInEnabled $s)) { $r.MediaOutOfDate = $true }
    $s.PSObject.Properties.Remove('network')
    if ($signIn) { $s | Add-Member -NotePropertyName network -NotePropertyValue ([pscustomobject]@{ signIn = $true }) }
    $notifyBefore = if ($s.PSObject.Properties['notify']) { $s.notify | ConvertTo-Json -Compress } else { '' }
    $s.PSObject.Properties.Remove('notify')
    if ($notifyPage.Settings) { $s | Add-Member -NotePropertyName notify -NotePropertyValue $notifyPage.Settings }
    $notifyChanged = $notifyBefore -ne $(if ($notifyPage.Settings) { $notifyPage.Settings | ConvertTo-Json -Compress } else { '' })
    if ($notifyChanged) { $r.MediaOutOfDate = $true }
    Save-DeploySettings -ContentRoot $script:root -Settings $s
    Save-WarrantyPage
    # The weekly summary: a scheduled task on this PC (Send-WeeklySummary.ps1), only when a message is set up.
    $weekly = [bool]$ui.ChkNotifyWeekly.IsChecked -and [bool]$notifyPage.Settings
    if ($weekly -ne (Test-WeeklySummaryTask)) {
        try { Set-WeeklySummaryTask -Enable:$weekly -ScriptPath (Join-Path $PSScriptRoot 'Send-WeeklySummary.ps1') -ContentRoot $script:root }
        catch { Show-Error "The weekly summary task could not be $(if ($weekly) { 'created' } else { 'removed' }): $($_.Exception.Message)" }
    }
    Update-MediaKind   # the Media tab names the share a WinPE-only stick loads from
    # The domain controller is this console's own (console.json). The Computers tab's next Search uses this account
    # and domain controller.
    Save-AdSettings -Server $ui.TxtAdServer.Text
    # The Computers tab uses this account and share: show the change there too.
    Update-Answers; Update-Settings; Update-Computers; Update-Dashboard
    $null = Get-SettingsChangedAt -Fresh
    Update-StickVersionBanner
    Set-Status $(if ($r.MediaOutOfDate) { 'Deploy settings saved. WinPE reads them from the boot image: a stick built before now gets the Update the stick banner when it is plugged in (Reimage rebuilds the network boot image by itself).' } else { 'Deploy settings saved' })
} })

$ui.BtnNotifyTest.Add_Click({ Invoke-Safely {
    # Sends a sample from this PC, the same way the PCs will (Send-DeployNotice). The PCs send through the same
    # relay, so it must also accept mail from them.
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type a Teams webhook, or a mail server and who gets the mail, first.'; return }
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try {
        $failed = @(Send-DeployNotice -Notify $n -Subject "$env:COMPUTERNAME - Test message from the imaging console" `
            -Body "Each PC sends a message like this when its deployment ends.$([Environment]::NewLine)Sent for: $(if ($n.Only -eq 'all') { 'every deploy' } else { 'problems only' })")
    } finally { $window.Cursor = $null }
    $ui.TxtNotifyTest.Text = if ($failed) { $failed -join ' ' } else { 'Sent. Check Teams or the mailbox. Click Save to keep it.' }
} })

#endregion

#region Dashboard

# The count boxes filter the list (PCs listed: all); History shows deployments removed or cleared from here.
foreach ($card in $ui.CardDashRunning, $ui.CardDashSucceeded, $ui.CardDashWarning, $ui.CardDashFailed, $ui.CardDashTotal) {
    $card.Add_MouseLeftButtonUp({ param($sender, $e) Invoke-Safely { $script:dashFilter = "$($sender.Tag)"; Update-Dashboard } })
}
$ui.BtnDashHistory.Add_Click({ Invoke-Safely { $script:dashFilter = 'History'; Update-Dashboard } })
$ui.BtnDashExport.Add_Click({ Invoke-Safely {
    # Every deployment, on the Dashboard and in History, to a CSV for Excel (its list separator: ; on a French PC).
    if (-not (Test-RootReady)) { return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $report = @(ConvertTo-DeploymentReportRows -Rows (@($live) + @($history)))
    if (-not $report) { Show-Error 'There is no deployment to export yet.'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'CSV file (*.csv)|*.csv'
    $dlg.FileName = 'Deployments-{0:yyyy-MM-dd}.csv' -f (Get-Date)
    if (-not $dlg.ShowDialog($window)) { return }
    $report | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -UseCulture -Encoding UTF8
    Set-Status "Exported $($report.Count) deployment(s) to $($dlg.FileName)"
} })

$ui.BtnNotifyWeeklyNow.Add_Click({ Invoke-Safely {
    # The weekly summary right now, with the boxes as they are (saved or not).
    if (-not (Test-RootReady)) { return }
    $page = Get-NotifyPage
    if ($page.Problems) { $ui.TxtNotifyTest.Text = $page.Problems[0]; return }
    $n = if ($page.Settings) { Get-DeployNotifySettings ([pscustomobject]@{ notify = $page.Settings }) }
    if (-not $n) { $ui.TxtNotifyTest.Text = 'Type a Teams webhook, or a mail server and who gets the mail, first.'; return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $summary = New-WeeklySummary -Rows (@($live) + @($history))
    $window.Cursor = [Windows.Input.Cursors]::Wait
    try { $failed = @(Send-DeployNotice -Notify $n -Subject $summary.Subject -Body $summary.Body) } finally { $window.Cursor = $null }
    $ui.TxtNotifyTest.Text = if ($failed) { $failed -join ' ' } else { "Sent: $($summary.Subject)" }
} })

function Open-DashLog {
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.LogPath) { Show-Error 'This PC has not sent a log yet.'; return }
    Start-Process -FilePath notepad.exe -ArgumentList (ConvertTo-Arg $r.LogPath)
}

function Show-DashPcOnComputers {
    # The Computers tab has the answer file, the boot image and the confirmation: open the PC there.
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or -not $r.ComputerName) { return }
    $name = "$($r.ComputerName)".ToUpperInvariant()
    $ui.Tabs.SelectedItem = $ui.TabComputers
    if (@($ui.GridAd.ItemsSource | Where-Object { "$($_.Name)" -eq $name })) { Select-AdRow $name; return }
    # Not listed yet: searched in the background, selected when the list shows.
    $ui.TxtAdName.Text = $name
    Search-AdComputers -Select $name
}

function Start-DashRetry {
    if (-not (Test-RootReady)) { return }
    $r = $ui.GridDash.SelectedItem
    if (-not $r -or $r.PSObject.Properties['IsHistory']) { return }
    $apps = @(Get-FailedApps -Row $r)
    if (-not $apps) { Set-Status 'No application failed on this PC.'; return }
    $statusFolder = Get-DashboardFolder
    $agent = if ($r.Agent) { $r.Agent } else { Find-AgentCheckIn -CheckIns (Get-ConsoleAgentCheckIns) -Serial "$($r.Serial)" }
    if (-not $agent) { Show-Error "$($r.ComputerName) has no agent checking in. Install it from the Computers tab (Install agent), then try again."; return }
    if (-not $agent.Online) { Show-Error "$($r.ComputerName)'s agent last checked in $("$($agent.LastSeenText)".ToLowerInvariant()). Turn the PC on (and connect it to the network), then try again."; return }
    $appRoot = Join-Path $script:root 'Applications'
    $missing = @($apps | Where-Object { -not (Test-Path -LiteralPath (Join-Path $appRoot $_)) })
    if ($missing) { Show-Error "The application pack $($missing -join ', ') is not in $appRoot."; return }
    if (-not (Confirm-Action "Install $($apps -join ', ') again on $($r.ComputerName)?`n`nIts agent takes the job within a minute and installs in the background; whoever is signed in can keep working. The result shows here when it is done.")) { return }
    $key = Get-AgentSigningKey -ContentRoot $script:root
    if (-not $key) { Show-Error 'This content root has no agent key (config\secrets\agent-key.xml): the PCs would not trust the job.'; return }
    $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action installapps -Apps $apps -AppRoot $appRoot `
        -Message "IT is installing $($apps -join ', ') on this PC."
    $script:agentCache = $null
    Set-Status "Sent $($r.ComputerName) a job to install $($apps -join ', ') (job $($job.id.Substring(0, 8))). Agent job shows its progress under the list."
}
$ui.GridDash.Add_SelectionChanged({ Invoke-Safely { Update-DashboardDetail } })

function Remove-DashRow {
    $r = $ui.GridDash.SelectedItem
    if (-not $r) { Set-Status 'Select a PC first.'; return }
    if ($r.PSObject.Properties['IsHistory']) { Show-Error 'This deployment is already off the Dashboard.'; return }
    if ($r.State -eq 'Running' -and -not (Confirm-Action "$($r.ComputerName) ($($r.Serial)) is still deploying. Remove it from the dashboard anyway? It reappears at its next update.")) { return }
    Remove-DeploymentStatus -Rows @($r)
    Update-Dashboard
    Set-Status "Removed $($r.Serial) from the dashboard. History has its final log."
}
# Right-click a PC: Open log, Retry failed apps, Reimage..., Remove (also the Delete key). Each is greyed out when it
# does not apply to that PC.
$dashLive = { param($r) [bool]($r -and -not $r.PSObject.Properties['IsHistory']) }
[void](Add-RowMenu -DataGrid $ui.GridDash -Items @(
    @{ Header = 'Open log'; Click = { Open-DashLog }; When = { param($r) [bool]($r -and $r.LogPath) } }
    @{ Header = 'Retry failed apps'; Click = { Start-DashRetry }; Data = $dashLive
       ToolTip = 'Sends this PC''s agent a signed job to install again only the applications that failed, without reimaging. The PC must be on with its agent checking in.'
       When = { param($r, $live) $failed = @(if (& $live $r) { Get-FailedApps -Row $r }); [bool]($failed -and $r.State -notin 'Running', 'Stalled') }
       Text = { param($r, $live) $failed = @(if (& $live $r) { Get-FailedApps -Row $r }); if ($failed.Count -eq 1) { "Retry $($failed[0])" } else { 'Retry failed apps' } } }
    @{ Header = 'Reimage...'; Click = { Show-DashPcOnComputers }; Data = $dashLive
       ToolTip = 'Opens this PC on the Computers tab, where you choose the answer file and reimage it.'
       When = { param($r, $live) [bool]((& $live $r) -and $r.ComputerName -and $r.State -ne 'Running') } }
    @{ Separator = $true }
    @{ Header = 'Remove from the Dashboard'; Click = { Remove-DashRow }; Data = $dashLive; When = { param($r, $live) & $live $r } }
))
Add-RowDeleteKey -DataGrid $ui.GridDash -Action { Remove-DashRow }

$ui.BtnDashOpen.Add_Click({ Invoke-Safely {
    if (-not (Test-RootReady)) { return }
    $folder = Get-DashboardFolder
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Invoke-Item $folder
} })

# Live refresh while the Dashboard tab is open. Errors go to the status bar, not a dialog every 10 seconds.
$script:dashTimer = [Windows.Threading.DispatcherTimer]::new()
$script:dashTimer.Interval = [timespan]::FromSeconds(10)
$script:dashTick = 0
$script:dashTimer.Add_Tick({
    $script:dashTick++
    if ($ui.Tabs.SelectedItem -eq $ui.TabComputers -and -not ($script:dashTick % 3)) {
        try { Update-AdRowsLive } catch { Set-Status "Computers refresh failed: $($_.Exception.Message)" }
    }
    if ($ui.Tabs.SelectedItem -ne $ui.TabDashboard) {
        # On another tab: every 30 seconds, only look for PCs that finished or failed, to tell you.
        if ($script:dashTick % 3) { return }
        try { $f = Get-DashboardFolder; if ($f) { Show-DashboardNotices -Rows @(Get-DeploymentStatus -Folder $f) } } catch { }
        return
    }
    try { Update-Dashboard } catch { Set-Status "Dashboard refresh failed: $($_.Exception.Message)" }
})
$script:dashTimer.Start()
# Close to real time: every 3 seconds, while the Dashboard or Computers tab is open, a new check-in refreshes it.
$script:agentTimer = [Windows.Threading.DispatcherTimer]::new()
$script:agentTimer.Interval = [timespan]::FromSeconds(3)
$script:agentTimer.Add_Tick({
    $tab = $ui.Tabs.SelectedItem
    if ($tab -ne $ui.TabComputers -and $tab -ne $ui.TabDashboard) { return }
    try {
        if (-not (Test-AgentFolderChanged)) { return }
        if ($tab -eq $ui.TabComputers) { Update-AdRowsLive } else { Update-Dashboard }
    } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
})
$script:agentTimer.Start()
# The "Filter rows" boxes: narrow the grid as you type; the full list stays in the $script:rows* variable.
$ui.TxtFilterDrivers.Add_TextChanged({ Set-ListFilter -Grid $ui.GridDrivers -Rows $script:rowsDrivers -Box $ui.TxtFilterDrivers })
$ui.TxtFilterLibrary.Add_TextChanged({ Set-ListFilter -Grid $ui.GridLibrary -Rows $script:rowsLibrary -Box $ui.TxtFilterLibrary })
$ui.TxtFilterAd.Add_TextChanged({ Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd })
$ui.TxtFilterDash.Add_TextChanged({ Set-ListFilter -Grid $ui.GridDash -Rows $script:rowsDash -Box $ui.TxtFilterDash })

$ui.Tabs.Add_SelectionChanged({
    param($sender, $e)
    # SelectionChanged bubbles up from the grids and combo boxes inside the tabs; only react to tab switches.
    # Each tab reloads when it is opened (no Refresh buttons). The Driver Library keeps rows being edited until Save.
    if ($e.OriginalSource -eq $ui.Tabs -and (Test-ContentRoot $script:root)) {
        $tab = $ui.Tabs.SelectedItem
        try {
            if ($tab -eq $ui.TabDashboard) { Update-Dashboard }
            elseif ($tab -eq $ui.TabImages) { Update-Images }
            elseif ($tab -eq $ui.TabAnswers) { Update-Answers }
            elseif ($tab -eq $ui.TabLibrary) { Update-Library }
            elseif ($tab -eq $ui.TabDrivers -and -not $script:driversEdited) { Update-Drivers }
        } catch { Set-Status "Refresh failed: $($_.Exception.Message)" }
    }
    if ($e.OriginalSource -eq $ui.Tabs -and $ui.Tabs.SelectedItem -eq $ui.TabComputers -and -not $script:adAutoTried) {
        # Once per console session, after the tab has painted.
        $script:adAutoTried = $true
        # Priority first: BeginInvoke(action, 'Background') passes 'Background' as an argument to the action, which
        # takes none, and WPF then stops the console with 'Parameter count mismatch'.
        [void]$window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [action]{
            try { Invoke-AdAutoConnect } catch { Set-Status "Could not connect to Active Directory by itself: $($_.Exception.Message)" }
        })
    }
})
# An error in a timer or a queued UI callback (not a button, which runs through Invoke-Safely) would otherwise
# stop the whole console at ShowDialog: log it in full, show one line, and keep the console open.
$window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $rec = [Management.Automation.ErrorRecord]::new($e.Exception, 'ConsoleUnhandled', 'NotSpecified', $null)
    $log = Write-ConsoleErrorLog $rec
    $e.Handled = $true
    try { Show-Error "$($e.Exception.Message) (details in $log)" } catch { }
})
# Progress windows hide instead of closing while their work runs; when the console closes, they close with it.
$window.Add_Closing({ $script:ConsoleClosing = $true })
$window.Add_Closed({ Close-ProgressHub })
$window.Add_Closed({ if ($script:dashNotifyIcon) { try { $script:dashNotifyIcon.Visible = $false; $script:dashNotifyIcon.Dispose() } catch { } } })
$window.Add_Closed({ $script:dashTimer.Stop(); $script:agentTimer.Stop(); $script:scanTimer.Stop(); $script:stickTimer.Stop(); Stop-AdOnlineCheck; Stop-AdSearch })

# A stick can be plugged in at any time: look every 5 seconds (DriveInfo only, no disk queries).
$ui.BtnStickOldUpdate.Add_Click({ Invoke-Safely { Select-StickForUpdate } })
$ui.BtnStickOldHide.Add_Click({ $script:stickOldHidden = $ui.TxtStickOld.Text; $ui.BdrStickOld.Visibility = 'Collapsed' })
$script:stickTimer = [Windows.Threading.DispatcherTimer]::new()
$script:stickTimer.Interval = [timespan]::FromSeconds(5)
$script:stickTimer.Add_Tick({ try { Update-StickVersionBanner } catch { $script:stickTimer.Stop(); Set-Status "USB stick version check failed: $($_.Exception.Message)" } })
$script:stickTimer.Start()

#endregion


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
