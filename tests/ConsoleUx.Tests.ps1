# The console's pages (Patrick, 2026-11-30; 2026-12-13 cleanup): an (i) beside each title with the details in a tooltip, row actions in the
# lists' right-click menus (and the Delete key), a Driver Library that saves itself, problem boxes only when there
# is a problem, search bars at the top, Build media and Save always visible, tabs in the order of the work.
# Run: powershell -File tests/ConsoleUx.Tests.ps1 (the WPF part needs Windows).

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$console = Join-Path $repo 'src/Console'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$xamlText = Get-Content -Raw -LiteralPath (Join-Path $console 'MainWindow.xaml')
[xml]$xaml = $xamlText
$code = (Get-ConsoleCode)
$byName = @{}
foreach ($n in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) { $byName[$n.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')] = $n }

# Tabs follow the work.
$tabs = @($xaml.SelectNodes('//*[local-name()="TabItem"]') | ForEach-Object { $_.GetAttribute('Header') })
Assert-Equal ($tabs -join ', ') 'Home, Images, Driver Library, Apps and Tasks, Templates, Media, Computers, Dashboard, Deploy Settings' 'tabs in the order of the work'

# Row actions: in right-click menus, no buttons for them.
foreach ($b in 'BtnImageVersions', 'BtnImageUpdate', 'BtnAnswerEdit', 'BtnAnswerDelete', 'BtnLibEdit', 'BtnLibDelete',
               'BtnDriversSave', 'BtnDriversRemove', 'BtnAdAgent', 'BtnDashRetry', 'BtnDashLog', 'BtnDashReimage', 'BtnDashRemove',
               'BtnImport', 'BtnSrcFile', 'BtnSrcFolder') {
    Assert-Equal $byName.ContainsKey($b) $false "no $b button: the right-click menu (or Import...) has it"
}
foreach ($g in 'GridAnswers', 'GridLibrary', 'GridDash') {
    Assert-Equal ($code -match "Add-RowMenu -DataGrid \`$ui\.$g ") $true "$g has a right-click menu"
}
foreach ($g in 'GridAnswers', 'GridLibrary', 'GridDash', 'GridDrivers') {
    Assert-Equal ($code -match "Add-RowDeleteKey -DataGrid \`$ui\.$g ") $true "${g}: the Delete key removes the row"
}
Assert-Equal ($code -match "Header = 'Update image\.\.\.'" -and $code -match "Header = 'Versions\.\.\.'") $true 'images: Update image and Versions in the right-click menu'
Assert-Equal ($code -match "Header = 'Reinstall agent'" -and $code -match "Header = 'Reimage\.\.\.'; Click = \{ Start-ComputerReimage \}") $true 'computers: Reimage and Reinstall agent in the right-click menu'
Assert-Equal ($code -match "Header = '(Install agent|BitLocker recovery key|LAPS password|Delete old AD account\.\.\.)'") $false 'computers: nothing from Active Directory in the right-click menu (Patrick, 2026-12-11)'
Assert-Equal ($code -match "Header = 'Remove row'; Click = \{ Remove-DriverRow \}") $true 'driver library: Remove row in the right-click menu'
Assert-Equal ($code -notmatch "Header = 'Retry failed apps'" -and $code -match "Header = 'What happened'" -and $code -match "Header = 'Remove from the Dashboard'") $true 'dashboard: the PC''s actions in the right-click menu'
$rowSrc = Get-Content -Raw -LiteralPath (Join-Path $console 'RowProgress.ps1')
Assert-Equal ($rowSrc -match 'GetNewClosure') $false 'menu entries are no closures (they would not see the console''s functions)'
# Windows PowerShell 5.1 has no try inside plain parentheses: (try { }) stops with 'The term try is not recognized'.
# Only `$(try { })` and @(try { }) work there (Patrick, 2026-11-30: right-click on a row).
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Recurse -File -Include '*.ps1', '*.psm1') {
    $bad = [regex]::Matches((Get-Content -Raw -LiteralPath $f.FullName), '(?<![@$])\(\s*try\s*\{')
    Assert-Equal $bad.Count 0 "$($f.Name): no (try { }) in parentheses"
}
Assert-Equal ($rowSrc -match 'TextBoxBase\]') $true 'Delete while typing in a cell deletes a letter, not the row'

# The Driver Library saves itself.
Assert-Equal ($code -match 'GridDrivers\.Add_RowEditEnding' -and $code -match 'Save-DriverLibrary') $true 'driver library: a finished row edit is saved'
Assert-Equal ($code -match "\`$window\.Add_Closing\(\{\s+if \(-not \`$script:driversEdited\)") $true 'driver library: a row still being typed in is saved when the console closes'
Assert-Equal ($byName['GridDrivers'].GetAttribute('CanUserDeleteRows')) 'False' 'driver library: the grid itself never deletes a row without asking'

# Problem and details boxes only when there is something to show.
foreach ($b in 'TxtAnswerIssues', 'TxtLibIssues') {
    Assert-Equal $byName[$b].GetAttribute('Visibility') 'Collapsed' "$b is hidden until a row needs it"
    Assert-Equal ($code -match "\`$ui\.$b\.Visibility = if \(\`$ui\.$b\.Text\)") $true "$b shows when it has text"
}

# Find an app online is inside New application... (Patrick, 2026-12-07), like Driver Library's Add a pack...
foreach ($n in 'TxtAppFind', 'BtnAppFind', 'CmbAppFound', 'BtnAppFoundAdd') { Assert-Equal $byName.ContainsKey($n) $false "Apps and Tasks: no $n on the page (New application... has it)" }
$newApp = Get-Content -Raw -LiteralPath (Join-Path $console 'NewLibraryItemWindow.ps1')
Assert-Equal ($newApp -match 'Find-WingetPackage' -and $code -match '(?s)function New-LibraryItem \{.*?Show-NewLibraryItemDialog.*?New-AppFromWinget') $true 'New application... finds the app online and adds it, or opens the builder'
# One New... button for applications and tasks (Patrick, 2026-12-07); the window's third choice opens the task editor.
Assert-Equal "$($byName.ContainsKey('BtnTaskNew'))|$($byName['BtnAppNew'].GetAttribute('Content'))" 'False|New app or task...' 'Apps and Tasks: one New app or task... button, no New task...'
Assert-Equal ($newApp -match "From = 'task'" -and $code -match "(?s)function New-LibraryItem \{.*?From -eq 'task'.*?Edit-LibraryItem -Kind Task") $true 'New... > A task (script) opens the task editor'
# The Images grid has one date, Last updated (the Modified column folded into it, Patrick 2026-12-07).
Assert-Equal ([bool]($xamlText -match 'Header="Modified"')) $false 'Images: no Modified column'
# The newest 2 image versions are kept: no setting anywhere (Patrick, 2026-12-12).
$versionsXaml = Get-Content -Raw -LiteralPath (Join-Path $console 'ImageVersions.xaml')
Assert-Equal ($versionsXaml -match 'TxtLimit|BtnLimitSave') $false 'Versions window: no keep limit (the newest 2 are kept)'
Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $console 'CaptureWizard.xaml')) -match 'BtnSaveToDefault') $false 'Capture wizard: no Default button next to Save to'

# Build media and Save: the page's main button, top right in its title band like every page's (2026-12-13 cleanup),
# outside the page's scrolling part, so always visible.
foreach ($b in 'BtnBuild', 'BtnSettingsSave') {
    $node = $byName[$b]; $inScroll = $false; $inHeader = $false
    while ($node -and $node.LocalName -ne 'TabItem') {
        if ($node.LocalName -eq 'ScrollViewer') { $inScroll = $true }
        if ($node.GetAttribute('Style') -eq '{StaticResource PageHeader}') { $inHeader = $true }
        $node = $node.ParentNode
    }
    Assert-Equal "$inScroll|$inHeader|$($byName[$b].GetAttribute('Style'))" 'False|True|{StaticResource HeaderAction}' "$b is its page's main button in the title band"
}

# No how-to line under the page titles (2026-12-13 cleanup): each page explains itself in the (i) beside its title.
Assert-Equal ($xamlText -match 'HelpHint') $false 'no how-to lines under the titles'
$pages = @($xaml.SelectNodes('//*[local-name()="TabItem"]'))
foreach ($tab in $pages) {
    $header = $tab.GetAttribute('Header')
    $title = $tab.SelectSingleNode('.//*[local-name()="TextBlock"][@Style="{StaticResource SectionTitle}"]')
    # The title says what the top menu says.
    Assert-Equal "$($title.GetAttribute('Text'))" $header "${header}: the page title is its menu name"
    if ($header -eq 'Home' -or $header -eq 'Dashboard') { continue }
    $info = $tab.SelectSingleNode('.//*[local-name()="TextBlock"][@Style="{StaticResource TitleInfo}"]')
    Assert-Equal ([bool]$info -and [bool]$info.GetAttribute('ToolTip')) $true "${header}: the (i) beside the title explains the page"
}
# One wording for each main button, on its page and on Home.
foreach ($pair in @(@('BtnCapture', 'BtnHomeCapture'), @('BtnDriverImport', 'BtnHomeDrivers'), @('BtnAppNew', 'BtnHomeApp'))) {
    Assert-Equal $byName[$pair[0]].GetAttribute('Content') $byName[$pair[1]].GetAttribute('Content') "$($pair[0]) and $($pair[1]) say the same"
}
Assert-Equal $byName['BtnAnswerNew'].GetAttribute('Content') 'New template...' 'Templates: New template...'
$styles = Get-Content -Raw -LiteralPath (Join-Path $console 'Styles.xaml')
Assert-Equal ($styles -match '<Style TargetType="ToolTip">' -and $styles -match 'TextWrapping="Wrap"') $true 'long tooltips wrap'

# Import a driver pack: its own small window, the same checks as before.
Import-Module (Join-Path $console 'ConsoleData.psm1') -Force
. (Join-Path $console 'DriverImport.ps1')
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("drvimport-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Assert-Equal (Get-DriverImportProblem -Model '' -Source $tmp) 'Type the model, for example Dell Latitude 5521.' 'import: the model is needed'
    Assert-Equal (Get-DriverImportProblem -Model 'Dell Latitude 5521' -Source '') 'Pick the pack: an extracted folder, a .cab or a .zip.' 'import: the source is needed'
    Assert-Equal ((Get-DriverImportProblem -Model 'Dell Latitude 5521' -Source (Join-Path $tmp 'nope')) -like '*does not exist.') $true 'import: a missing source is refused'
    Assert-Equal (Get-DriverImportProblem -Model 'Dell Latitude 5521' -Source $tmp) '' 'import: model and folder are enough'
    Assert-Equal ((Get-DriverImportProblem -Model 'Model 5' -Source $tmp) -like 'Could not tell the maker*') $true 'import: an unknown maker is refused'
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
Assert-Equal ($code -match 'Show-DriverImportDialog -Owner \$window') $true 'Import... opens the import window'

# Second round (Patrick, 2026-12-01): grouped Computers menu, a column chooser, one Details window for lookups,
# folding Deploy Settings sections, hints on the status line, Erase this PC set apart in red.
Assert-Equal ($rowSrc -match 'if \(\$Item\.Items\)' -and $rowSrc -match 'Add-RowMenuItem -Menu \$Menu -Item \$c -Parent \$m') $true 'right-click menus can have submenus'
Assert-Equal ($code -match "Header = 'On the PC'; When = \`$computerHasAgent" -and $code -match "Header = 'Look up'; Items = @\(") $true 'computers: agent jobs under On the PC, lookups under Look up'
Assert-Equal ($rowSrc -match 'function Add-ColumnChooser' -and $rowSrc -match 'hiddenColumns') $true 'a column chooser keeps hidden columns in console.json'
Assert-Equal ($code -match "Add-ColumnChooser -DataGrid \`$ui\.GridImages -Key 'imageList' -DefaultHidden 'Editions'") $true 'images: Editions starts hidden'
# Short Images list headers (third cleanup, 2026-12-14): a header never wraps, so a long one held room for a 1-digit value.
Assert-Equal (@('Size (GB)', 'Earlier versions', 'Last updated', 'Editions (index: name)' | Where-Object { $xamlText.Contains("Header=`"$_`"") }).Count) 0 'images: short list headers (Size, Versions, Updated, Editions)'
# The right details panels and the Dashboard's checks end after their content instead of filling the page.
Assert-Equal ([bool]((Get-Content -Raw -LiteralPath (Join-Path $console 'Styles.xaml')) -match '(?s)x:Key="DetailsPanel".{0,400}?Property="VerticalAlignment" Value="Top"')) $true 'details panels end after their content'
Assert-Equal ($code -match "Add-ColumnChooser -DataGrid \`$ui\.GridDrivers -Key 'drivers' -DefaultHidden 'Model pattern'") $true 'drivers: Model pattern starts hidden'
Assert-Equal ($code -match "Add-ColumnChooser -DataGrid \`$ui\.GridComputers -Key 'ad'") $true 'computers: right-click a column header to hide or show columns'
foreach ($f in 'Show-DeployPreview', 'Show-PcDeployHistory') {
    $body = [regex]::Match($code, "(?s)function $f \{.*?\n\}").Value
    Assert-Equal ($body -match 'Show-DetailsWindow' -and $body -notmatch 'MessageBox') $true "${f}: its result opens in the Details window (selectable, Copy all)"
}
# One deploy history window, from the Computers tab and the Dashboard (Patrick, 2026-12-06).
foreach ($f in 'Show-ComputerDeployHistory', 'Show-DashDeployHistory') {
    Assert-Equal ([regex]::Match($code, "(?s)function $f \{.*?\n\}").Value -match 'Show-PcDeployHistory') $true "${f}: opens the one deploy history window"
}
Assert-Equal ($code -match "Header = 'Deploy history'; Click = \{ Show-DashDeployHistory \}") $true 'Dashboard right-click has Deploy history'
$detailsXaml = Get-Content -Raw -LiteralPath (Join-Path $console 'DetailsWindow.xaml')
Assert-Equal ($detailsXaml -match 'x:Name="TxtDetails"[^>]*IsReadOnly="True"' -and $detailsXaml -match 'x:Name="BtnCopy"') $true 'Details window: read-only selectable text and Copy all'
# Share and account in one card (Patrick, 2026-12-07); no domain controller (Patrick, 2026-12-11).
foreach ($e in 'ExpSettingsAccount', 'ExpSettingsAd') { Assert-Equal $byName.ContainsKey($e) $false "Deploy Settings: no separate $e card" }
$shareCard = $byName['ExpSettingsShare'].OuterXml
Assert-Equal ($shareCard -match 'x:Name="TxtSharePath"' -and $shareCard -match 'x:Name="TxtShareUser"' -and $shareCard -match 'x:Name="BtnShareTest"' -and -not $byName.ContainsKey('TxtAdServer')) $true 'Deploy Settings: share, account, Test connection and domain controller in one card'
# The content root is on Deploy Settings, not in the top bar (Patrick, 2026-12-12).
$rootCard = $byName['ExpSettingsRoot'].OuterXml
Assert-Equal (($rootCard -match 'x:Name="TxtRoot"') -and ($rootCard -match 'x:Name="BtnBrowseRoot"') -and ($rootCard -match 'x:Name="BtnOpenRoot"')) $true 'Deploy Settings: content root, Change... and Open in one card'
Assert-Equal ($byName['BtnShowProgress'].ParentNode.OuterXml -match 'TxtRoot|BtnBrowseRoot') $false 'Top bar: no content root'
foreach ($e in 'ExpSettingsRoot', 'ExpSettingsShare', 'ExpSettingsMore') {
    Assert-Equal ($byName.ContainsKey($e) -and $byName[$e].LocalName -eq 'Expander') $true "Deploy Settings: $e folds"
}
Assert-Equal $byName['ExpSettingsMore'].GetAttribute('IsExpanded') 'False' 'More settings starts folded and Save leaves its state alone'
# Fewer settings (Patrick "all", 2026-12-12): wired sign-in with the share and account, only a Teams box under More
# settings; PCs at once, Ignore devices, mail and Versions to keep are gone.
Assert-Equal ($byName['ExpSettingsShare'].OuterXml.Contains('x:Name="ChkNetworkSignIn"')) $true 'Deploy Settings: wired sign-in is in the share and account card'
Assert-Equal ($byName['ExpSettingsMore'].OuterXml.Contains('x:Name="TxtNotifyTeams"')) $true 'Deploy Settings: the Teams box is under More settings'
foreach ($n in 'TxtMaxAtOnce', 'TxtCheckIgnore', 'TxtVersionsToKeep', 'CmbNotifyWhere', 'CmbNotifyOnly', 'TxtNotifyTo', 'TxtNotifySmtp', 'TxtNotifyFrom', 'LstSettingsNav') {
    Assert-Equal $byName.ContainsKey($n) $false "Deploy Settings: no $n"
}

Assert-Equal ($code -match "Show-Error '(Select |Choose the )") $false 'no pop-up only to say to select something first: the status line says it'
$wizSrc = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/DeployWizard.psm1')
Assert-Equal ($wizSrc -match "\bTroubleshooting\b" -and $wizSrc -match '\$maintenance\.DropDownItems\.Add\(\$eraseItem\)' -and $wizSrc -match '\$w\.EraseConfirm\.Checked') $true 'WinPE: Erase this PC is behind Troubleshooting and Maintenance and still requires confirmation'

# Rename asks in a console-style box that checks the name as it is typed, not the plain Visual Basic input box.
Assert-Equal ($code -match 'Microsoft\.VisualBasic|InputBox\(') $false 'no Visual Basic input box in the console'
$rename = [regex]::Match($code, "(?s)'rename' \{.*?\n        \}").Value
Assert-Equal ($rename -match 'Show-NamePrompt') $true 'Rename asks in the name box'
$prompt = [regex]::Match($code, "(?s)function Show-NamePrompt \{.*?\n\}").Value
Assert-Equal ($prompt -match 'Add_TextChanged' -and $prompt -match 'Test-UnattendComputerName' -and $prompt -match 'MaxLength = 15') $true 'the name box checks the name as it is typed (15 at most, answer file rules)'

# Installed apps: double-click a PC or right-click > Look up; no button of its own beside Search.
Assert-Equal $byName.ContainsKey('BtnAdInstalledApps') $false 'Computers tab: no Installed apps button (double-click or Look up)'
Assert-Equal ($code -match "Header = 'Installed apps'; Click = \{ Show-ComputerInstalledApps \}" -and $code -match 'GridComputers\.Add_MouseDoubleClick') $true 'Installed apps opens from Look up and by double-click'

# One Check / Update the stick button (Patrick, 2026-12-06): no banner; an old stick turns the button into the update.
Assert-Equal ($byName.ContainsKey('BdrStickOld') -or $byName.ContainsKey('BtnStickOldUpdate')) $false 'no old-stick banner'
Assert-Equal ($byName['BtnStickCheck'].GetAttribute('Content')) 'Check selected stick' 'Media tab: one button checks or updates the selected stick'
$fused = [regex]::Match($code, '(?s)function Invoke-StickCheckOrUpdate \{.*?\n\}').Value
Assert-Equal ($fused -match 'Get-SelectedDeployStickRoot' -and $fused -match 'Start-UsbMediaBuild' -and $fused -match 'Show-StickCheck') $true 'the button updates an old stick, else checks it'
# Check the stick and Compare with current: their results in the Details window, not Notepad.
$stickCheck = [regex]::Match($code, "(?s)function Show-StickCheck \{.*?\n\}").Value
Assert-Equal ($stickCheck -match 'Show-DetailsWindow' -and $stickCheck -notmatch '(?i)notepad|MessageBox') $true 'Check the stick: its list in the Details window, WinPE-only stick in the status line'
$versionsCode = Get-Content -Raw -LiteralPath (Join-Path $console 'ImageVersions.ps1')
Assert-Equal ($versionsCode -match '(?s)function Show-FinishedImageCompares.*?Show-DetailsWindow' -and $versionsCode -match '-ReportPath \$report' -and $versionsCode -match 'OnFinished \{ try \{ Show-FinishedImageCompares') $true 'Compare with current: the changes open in the Details window when it ends'
Import-Module (Join-Path $console 'ConsoleData.psm1') -Force
$cmpArgs = Get-ImageCompareArguments -ScriptPath 'C:\t\Compare-ImageVersions.ps1' -ContentRoot 'C:\Root' -ImageName 'Win11.wim' -Version '20261022-1530' -ReportPath 'C:\Root\Logs\COMPARE-Win11_x.txt'
Assert-Equal (($cmpArgs -join ' ') -match '-NoOpen -ReportPath "C:\\Root\\Logs\\COMPARE-Win11_x\.txt"$') $true 'the console names the report and tells the script not to open Notepad'
$cmpScript = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Compare-ImageVersions.ps1')
Assert-Equal ($cmpScript -match '\$report = if \(\$ReportPath\) \{ \$ReportPath \}') $true 'Compare-ImageVersions.ps1 saves to -ReportPath'

# Reimage: one window (PCs, answer file, when, what happens) from the right-click menu; no panel under the list.
foreach ($n in 'CmbAdAnswer', 'CmbAdWhen', 'BtnAdReimage') { Assert-Equal $byName.ContainsKey($n) $false "Computers tab: no $n (the Reimage window has it)" }
$reimage = [regex]::Match($code, "(?s)function Start-ComputerReimage \{.*?\n\}").Value
Assert-Equal ($reimage -match 'Show-ReimageDialog' -and $reimage -notmatch 'Confirm-Action') $true 'Reimage... asks in one window, with no Yes/No after it'
$reimageWin = Get-Content -Raw -LiteralPath (Join-Path $console 'ReimageWindow.ps1')
Assert-Equal ($reimageWin -match 'Get-ReimageStartTime' -and $reimageWin -match 'BtnReimageGo\.IsEnabled') $true 'the Reimage window checks the answer file and time before Erase and reimage'

# Computers has one search bar, over the PCs whose agent checks in (Patrick, 2026-12-11).
foreach ($n in 'TxtAdName', 'TxtAdSearch', 'BtnAdSearch') { Assert-Equal $byName.ContainsKey($n) $false "Computers tab: no $n (one search bar)" }
Assert-Equal ($byName['TxtFilterComputers'].GetAttribute('Tag')) 'Search name or IP' 'the one search bar says what it finds'
Assert-Equal ($code -match 'TxtFilterComputers\.Add_TextChanged') $true 'typing in it filters the list'
Assert-Equal ($code -match 'LstDashStatus\.Add_SelectionChanged[\s\S]+?Show-DashboardRows') $true 'the dashboard status tiles render the cached results'
$filters = @($byName['LstDashStatus'].SelectNodes('./*[local-name()="ListBoxItem"]') | ForEach-Object { $_.GetAttribute('Tag') })
Assert-Equal ($filters -join '|') 'All|Running|Succeeded|Warning|Attention|History' 'all six deployment views remain available'
Assert-Equal ($code -match 'BtnDashOpenLog\.Add_Click[\s\S]+?Open-DashLog') $true 'the selected deployment exposes its log directly'
# One search box behaviour on every tab (Patrick, 2026-12-11): Esc clears it, no Dashboard-only Clear button.
Assert-Equal $byName.ContainsKey('BtnDashClearSearch') $false 'no Clear button on the Dashboard'
foreach ($box in 'TxtFilterDrivers', 'TxtFilterLibrary', 'TxtFilterComputers', 'TxtFilterDash') {
    Assert-Equal ($code -match "Add-FilterBoxEscape \`$ui\.$box\b") $true "Esc clears $box"
    Assert-Equal ($byName[$box].GetAttribute('ToolTip') -like '*Press Esc to clear.*') $true "$box says Esc clears it"
}
Assert-Equal ([object]::ReferenceEquals($byName['TxtUsbMode'].ParentNode, $byName['BtnBuild'].ParentNode)) $true 'the USB outcome is shown next to the build action'
Assert-Equal ($code -match "Header = 'Open in Computers'") $true 'the Dashboard action describes navigation'
# Timed refreshes read in the background (2026-12-11 performance review): the refresh timer never reads the share or
# the disks itself, and the repeating calls reuse one open runspace each.
$dash = Get-Content -Raw -LiteralPath (Join-Path $console 'Tabs/Dashboard.ps1')
$timerBody = $dash.Substring($dash.IndexOf('$script:consoleRefreshTimer.Add_Tick'))
$timerBody = $timerBody.Substring(0, $timerBody.IndexOf('$script:consoleRefreshTimer.Start()'))
foreach ($call in 'Update-Dashboard', 'Update-UsbDisks', 'Get-DeploymentStatus') {
    Assert-Equal ($timerBody -match "(?m)^\s*[^#\r\n]*\b$call\b") $false "the refresh timer does not call $call on the screen's thread"
}
Assert-Equal "$($timerBody -match 'Start-DashboardRefresh')|$($timerBody -match 'Start-UsbDiskRefresh')" 'True|True' 'the timer starts the background refreshes'
foreach ($f in 'Tabs/Dashboard.ps1', 'Tabs/Media.ps1', 'Common/AgentUpdates.ps1') {
    $text = Get-Content -Raw -LiteralPath (Join-Path $console $f)
    Assert-Equal ($text -match 'Start-ConsoleCall -Runspace \(Get-ConsoleRunspace') $true "$f reuses an open runspace for its timed refresh"
}
Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $repo 'src/DeployStatus.psm1')) -match "DriveType -in 'Removable', 'Fixed'") $true 'stick lookup never touches network drives'
# No list ends with an empty row to type a new one in (the Driver Library's looked like a blank line under the packs).
Assert-Equal ($xamlText -match 'CanUserAddRows="True"') $false 'no list shows an empty new-row line'

# Home (2026-12-14 cleanup): the readiness tiles carry the page names, and the latest deployments don't say the
# state twice (the tag at the right of the row says it).
$homeSrc = Get-Content -Raw -LiteralPath (Join-Path $console 'Tabs/Home.ps1')
Assert-Equal ($homeSrc -match "New-HomeCheck '(Golden image|Driver packs)'") $false 'home: tiles named after their pages (Images, Driver Library)'
Assert-Equal ($homeSrc -match "'Success' 'Settings' 'settings'") $false 'home: the share tile links to Deploy Settings by its name'
Assert-Equal ($homeSrc -match 'Get-StaleStickMessage .* -Short') $true 'home: the USB stick tile uses the short stale-stick text'
$homeAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $console 'Tabs/Home.ps1'), [ref]$null, [ref]$null)
. ([scriptblock]::Create($homeAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-HomeDeployRows' }, $true).Extent.Text))
Import-Module (Join-Path $console 'ConsoleData.psm1') -DisableNameChecking
$deployments = @(
    [pscustomobject]@{ ComputerName = 'A'; Model = 'HP EliteBook 840 G9'; State = 'Not ready'; Result = 'Not ready: VPN client failed'; Duration = '36 min'; Updated = [datetime]'2026-12-04 10:00' }
    [pscustomobject]@{ ComputerName = 'B'; Model = 'Dell OptiPlex 7010'; State = 'Succeeded'; Result = 'Ready'; Duration = '38 min'; Updated = [datetime]'2026-12-04 09:00' }
    [pscustomobject]@{ ComputerName = 'C'; Model = 'Lenovo ThinkPad T14'; State = 'Failed'; Result = 'Deployment failed: no disk found'; Duration = '4 min'; Updated = [datetime]'2026-12-04 08:00' }
    [pscustomobject]@{ ComputerName = 'D'; Model = 'Dell Latitude 5521'; State = 'Running'; Step = 'Applying the image'; Percent = 40; Result = 'Still deploying'; Updated = [datetime]'2026-12-04 11:00' })
Set-DashboardRowDisplay -Rows $deployments
$homeRows = @(Get-HomeDeployRows $deployments)
Assert-Equal ($homeRows.Tone -join '|') 'Accent|Error|Success|Error' 'Home uses the same status colors as the Dashboard'
Assert-Equal (@($homeRows | ForEach-Object Detail) -join '|') 'Dell Latitude 5521 - Applying the image|HP EliteBook 840 G9 - VPN client failed|Dell OptiPlex 7010 - 38 min|Lenovo ThinkPad T14 - no disk found' 'home: latest deployments say what happened, not the state again'
Assert-Equal (@($homeRows | ForEach-Object StateText) -join '|') '40%|Not ready|Ready|Failed' 'home: the state stays in the tag'
Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -DisableNameChecking
. ([scriptblock]::Create($homeSrc.Substring(0, $homeSrc.IndexOf('function Update-Home'))))
$script:root = 'fixture'
$script:dashLocation = @{ Root = $script:root; Share = '' }
$script:rowsImages = @([pscustomobject]@{ Name = 'Windows' })
$script:rowsAnswers = @([pscustomobject]@{ Name = 'Staff'; Status = 'Ready' })
foreach ($status in 'Checking...', 'Check failed', 'No .inf files', 'Missing folder', '2 drivers') {
    $script:drivers = @([pscustomobject]@{ Status = $status })
    $state = Get-HomeState
    Assert-Equal ($state.Next.Go -eq 'media') ($status -eq '2 drivers') "Home readiness reflects driver status $status"
    Assert-Equal ($state.Summary -match 'ready for') ($status -eq '2 drivers') "Home summary agrees for $status"
}
Complete-Tests 'All console page tests passed.'
