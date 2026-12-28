# Plain-PowerShell tests for application packs: app.json, installer inspection, export/import,
# requirements and detection. Run: pwsh -File tests/AppPack.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
Import-Module (Join-Path $repo 'src/AppPack.psm1') -Force
Import-Module (Join-Path $repo 'src/LibraryPack.psm1') -Force
Import-Module (Join-Path $repo 'src/MediaCopy.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("apppack-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    # Old app.json files keep working; new fields get defaults.
    $old = ConvertTo-AppDefinition -Name 'Zoom' -Json ('{ "command": "msiexec /i zoom.msi /qn", "successCodes": [0] }' | ConvertFrom-Json)
    Assert-Equal "$($old.command)|$($old.successCodes -join ',')|$($old.rebootCodes -join ',')|$($old.timeoutMinutes)|$($old.detection.rules.Count)|$($old.skipIfDetected)" 'msiexec /i zoom.msi /qn|0|3010,1641|60|0|True' 'old app.json gets defaults'
    $short = ConvertTo-AppDefinition -Name 'X' -Json ('{ "command": "x", "detection": [ { "type": "MSI", "productCode": "{11111111-2222-3333-4444-555555555555}" } ] }' | ConvertFrom-Json)
    Assert-Equal "$($short.detection.match)|$($short.detection.rules[0].type)|$($short.detection.rules[0].target)|$($short.detection.rules[0].operator)" 'all|msi|{11111111-2222-3333-4444-555555555555}|exists' 'detection can be a plain list of rules'
    Assert-Throws { ConvertTo-DetectionRule ([pscustomobject]@{ type = 'wmi'; target = 'x' }) } '*Unknown detection rule type*' 'unknown rule types are refused'
    $r = ConvertTo-DetectionRule ([pscustomobject]@{ type = 'file'; path = '%ProgramFiles%\VLC\vlc.exe'; version = '3.0' })
    Assert-Equal "$($r.target)|$($r.operator)" '%ProgramFiles%\VLC\vlc.exe|>=' 'a version without operator means at least'

    # Validation.
    $bad = ConvertTo-AppDefinition -Name 'Bad name' -Json ([pscustomobject]@{ command = 'x.exe --server REPLACE_SERVER'; timeoutMinutes = 0
        detection = @{ rules = @(@{ type = 'msi'; target = 'not-a-guid' }) } })
    $issues = @(Test-AppPack -Definition $bad)
    Assert-Equal $issues.Count 4 'name, placeholder, timeout and product code problems are found'
    Assert-Equal (@(Test-AppPack -Definition $old) -join '|') 'Warning: no detection rule, so the result cannot be checked and the app is reinstalled on every run.' 'no detection is only a warning'

    # Version comparison.
    Assert-Equal (Compare-AppVersion '6.2.0.1234' '>=' '6.2') $true '6.2.0.1234 >= 6.2'
    Assert-Equal (Compare-AppVersion '3.0.9' '>=' '3.0.20') $false '3.0.9 < 3.0.20 compares numerically'
    Assert-Equal (Compare-AppVersion '6.2' '=' '6.2.0.0') $true 'missing version parts count as 0'
    Assert-Equal (Compare-AppVersion '' '>=' '1.0') $false 'no version found fails a version check'
    Assert-Equal (Compare-AppVersion '' 'exists' '') $true 'exists needs no version'

    # Installer framework detection from markers in the .exe.
    $mk = { param($name, [string]$marker, [switch]$Unicode)
        $p = Join-Path $tmp $name
        $enc = if ($Unicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::ASCII }
        [IO.File]::WriteAllBytes($p, [byte[]](@(0x4D, 0x5A) + [byte[]]::new(200) + $enc.GetBytes($marker) + [byte[]]::new(50)))
        $p }
    Assert-Equal (Find-InstallerFramework (& $mk 'vlc-3.0.21-win64.exe' 'Nullsoft.NSIS.exehead')) 'nsis' 'NSIS installer is recognized'
    Assert-Equal (Find-InstallerFramework (& $mk 'inno.exe' 'Inno Setup Setup Data' -Unicode)) 'inno' 'Inno Setup (UTF-16 marker) is recognized'
    Assert-Equal (Find-InstallerFramework (& $mk 'burn.exe' '.wixburn')) 'burn' 'WiX Burn bundle is recognized'
    Assert-Equal (Find-InstallerFramework (& $mk 'plain.exe' 'hello')) 'exe' 'unknown installer falls back to exe'
    Assert-Equal (Get-SilentInstallCommand -Installer 'setup.exe' -Type 'inno') '"setup.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-' 'Inno Setup silent switches'
    Assert-Equal (Get-SilentInstallCommand -Installer 'ZoomInstallerFull.msi' -Type 'msi') 'msiexec /i "ZoomInstallerFull.msi" /qn /norestart /l*v "%WINDIR%\Temp\ZoomInstallerFull-install.log"' 'MSI silent command logs to Temp'
    $info = Get-InstallerInfo (Join-Path $tmp 'vlc-3.0.21-win64.exe')
    Assert-Equal "$($info.Type)|$($info.Command)|$($info.Detection.type)" 'nsis|"vlc-3.0.21-win64.exe" /S|uninstall' 'exe inspection suggests the command and a detection rule'

    # MSIX identity from the manifest inside the package.
    $msixDir = Join-Path $tmp 'msix'; New-Item -ItemType Directory $msixDir | Out-Null
    '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="MSTeams" Version="24.1.0.0" Publisher="CN=Microsoft Corporation, O=Microsoft Corporation"/></Package>' |
        Set-Content (Join-Path $msixDir 'AppxManifest.xml')
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $msix = Join-Path $tmp 'MSTeams-x64.msix'
    [IO.Compression.ZipFile]::CreateFromDirectory($msixDir, $msix)
    $mi = Get-InstallerInfo $msix
    Assert-Equal "$($mi.Type)|$($mi.PackageName)|$($mi.Version)|$($mi.Publisher)|$($mi.Detection.type) $($mi.Detection.target)" 'msix|MSTeams|24.1.0.0|Microsoft Corporation|appx MSTeams' 'MSIX identity is read from AppxManifest.xml'

    $catRoot = Join-Path $tmp 'CatalogApps'
    # Packs that download at first boot, as Find an app online saves them.
    foreach ($o in @(@{ Name = 'Zoom'; File = 'ZoomInstallerFull.msi'; Url = 'https://zoom.us/client/latest/ZoomInstallerFull.msi' },
                     @{ Name = 'Google-Chrome'; File = 'googlechromestandaloneenterprise64.msi'; Url = 'https://dl.google.com/edgedl/chrome/install/GoogleChromeStandaloneEnterprise64.msi' })) {
        $null = Save-AppPack -AppRoot $catRoot -Definition (ConvertTo-AppDefinition -Name $o.Name -Json @{ installer = $o.File; command = "msiexec /i $($o.File) /qn"; downloadUrl = $o.Url })
    }
    Assert-Throws { Save-AppPack -AppRoot $catRoot -Definition (ConvertTo-AppDefinition -Name 'Zoom' -Json @{ installer = 'z.msi'; command = 'msiexec /i z.msi /qn'; downloadUrl = 'https://zoom.us/z.msi' }) } '*already exists*' 'adding the same application twice is refused'
    # No app templates since 2026-12-11 (Patrick): Find an app online, or the installer read by the builder.
    Assert-Equal (Test-Path -LiteralPath (Join-Path $repo 'config/app-templates.json')) $false 'there are no app templates'
    $bad = ConvertTo-AppDefinition -Name 'Bad' -Json @{ command = 'x.exe'; downloadUrl = 'ftp://x/y.exe' }
    Assert-Equal @(@(Test-AppPack -Definition $bad) -like '*must start with https*').Count 1 'a download address must be https'
    $plainHttp = ConvertTo-AppDefinition -Name 'PlainHttp' -Json @{ command = 'x.exe'; installer = 'x.exe'; downloadUrl = 'http://x.example/x.exe' }
    Assert-Equal @(@(Test-AppPack -Definition $plainHttp) -like '*must start with https*').Count 1 'a plain http:// download address is refused (the installer runs as SYSTEM)'
    $httpFolder = Join-Path $catRoot 'PlainHttp'; New-Item -ItemType Directory -Path $httpFolder -Force | Out-Null
    $httpTried = [Collections.Generic.List[string]]::new()
    Assert-Throws { Get-AppDownload -Definition $plainHttp -AppFolder $httpFolder -Log { param($m) } -Attempts 1 -WaitSeconds 0 -Downloader { param($u, $p) $httpTried.Add($u) } } '*not an https*' 'first boot refuses an http:// download from a hand-edited app.json'
    Assert-Equal $httpTried.Count 0 'and does not even try it'
    Assert-Equal @(@(Test-AppPack -Definition $bad) -like '*installer file name*').Count 1 'a download needs the file name to save it as'
    $missing = ConvertTo-AppDefinition -Name 'Local' -Json @{ command = 'x.exe'; installer = 'x.exe' }
    Assert-Equal @(@(Test-AppPack -Definition $missing -Folder $catRoot) -like '*not in the application folder*').Count 1 'without a download the installer must be in the folder'

    # Download at first boot (Get-AppDownload, called by Invoke-AppInstall).
    $zd = Read-AppPack -AppRoot $catRoot -Name 'Zoom'
    $zf = Join-Path $catRoot 'Zoom'
    $script:dlCalls = 0
    $fake = { param($Url, $Path) $script:dlCalls++; Set-Content -LiteralPath $Path -Value "from $Url" }
    Get-AppDownload -Definition $zd -AppFolder $zf -Log { param($m) } -Downloader $fake
    Assert-Equal "$script:dlCalls|$((Get-Content -Raw (Join-Path $zf 'ZoomInstallerFull.msi')).Trim())" '1|from https://zoom.us/client/latest/ZoomInstallerFull.msi' 'the installer is downloaded into the application folder'
    Get-AppDownload -Definition $zd -AppFolder $zf -Log { param($m) } -Downloader $fake
    Assert-Equal $script:dlCalls 1 'an installer already in the folder is not downloaded again'
    $cf = Join-Path $catRoot 'Google-Chrome'
    $script:tries = 0
    $broken = { param($Url, $Path) $script:tries++; throw 'The remote name could not be resolved' }
    Assert-Throws { Get-AppDownload -Definition (Read-AppPack -AppRoot $catRoot -Name 'Google-Chrome') -AppFolder $cf -Log { param($m) } -Attempts 3 -WaitSeconds 0 -Downloader $broken } '*could not download*' 'no internet: the download fails after its attempts'
    Assert-Equal "$script:tries|$(Test-Path (Join-Path $cf 'googlechromestandaloneenterprise64.msi'))" '3|False' 'it tried each attempt and left no partial file'

    # Find an app online (winget catalog). French winget, with the spinner before the header and a cut-off id.
    $ell = [string][char]0x2026
    $search = @(
        "`r   - `r   \ `rNom                 ID                    Version Correspondance Source",
        '-------------------------------------------------------------------------------',
        'VLC media player    VideoLAN.VLC          3.0.21                 winget',
        'VLC UWP             9NBLGGH4VVNH          Unknown                msstore',
        'VLC Nightly build   VideoLAN.VLC.Nightly  4.0.0   Tag: vlc       winget',
        "A very long name    Publisher.VeryLongI$ell 1.0                    winget",
        '')
    $found = @(ConvertFrom-WingetSearch -Lines $search)
    Assert-Equal $found.Count 2 'winget search: rows without a full catalog id are left out'
    Assert-Equal "$($found[0].Name)|$($found[0].Id)|$($found[0].Version)" 'VLC media player|VideoLAN.VLC|3.0.21' 'winget search: name, id and version from the French columns'
    Assert-Equal "$($found[1].Id)|$($found[1].Version)" 'VideoLAN.VLC.Nightly|4.0.0' 'winget search: the match column is not part of the version'
    Assert-Equal @(ConvertFrom-WingetSearch -Lines @('Aucun package ne correspond aux criteres d''entree.')).Count 0 'winget search: no result gives an empty list'
    # Newer winget writes colour and taskbar progress codes before the header: they must not shift the columns.
    $esc = [string][char]27; $bel = [string][char]7; $wide = [string][char]0x8C37 + [char]0x6B4C
    $search = @(
        "$esc]9;4;3;0$bel$esc[2K`r$esc[0mName                     Id                       Version       Match       Source",
        '----------------------------------------------------------------------------------------------',
        'Google Chrome            Google.Chrome            142.0.7444.60               winget',
        "$wide Chrome Helper       Wide.ChromeHelper        1.2           Tag: chrome winget",
        'Chromium                 Hibbiki.Chromium         142.0.7444.0  Tag: chrome winget')
    $found = @(ConvertFrom-WingetSearch -Lines $search)
    Assert-Equal (($found | ForEach-Object { "$($_.Id) $($_.Version)" }) -join ';') 'Google.Chrome 142.0.7444.60;Wide.ChromeHelper 1.2;Hibbiki.Chromium 142.0.7444.0' 'winget search: escape codes before the header and wide letters in a name are read'
    $logFile = Join-Path $tmp 'winget-search.log'
    $run = { param($a) [pscustomobject]@{ Lines = $search; ExitCode = 0 } }
    Assert-Equal @(Find-WingetPackage -Query chrome -Runner $run -LogPath $logFile).Count 3 'winget search: rows come back through Find-WingetPackage'
    Assert-Equal ((Get-Content -LiteralPath $logFile -Raw) -match 'Exit code: 0x00000000  Rows read: 3') $true 'winget search: every search is logged with its exit code'
    $none = { param($a) [pscustomobject]@{ Lines = @('No package found matching input criteria.'); ExitCode = -1978335212 } }
    Assert-Equal @(Find-WingetPackage -Query zzz -Runner $none -LogPath $logFile).Count 0 'winget search: no match is an empty list, not an error'
    $failed = { param($a) [pscustomobject]@{ Lines = @('   - ', 'Failed when searching source: winget', 'An unexpected error occurred while executing the command:', '0x8a15000f : Data required by the source is missing'); ExitCode = -1978335217 } }
    Assert-Throws { Find-WingetPackage -Query chrome -Runner $failed -LogPath $logFile } "*catalog is missing*" 'winget search: a missing catalog says why'
    $odd = { param($a) [pscustomobject]@{ Lines = @('Something went wrong: 0x80072ee7'); ExitCode = -2147012889 } }
    Assert-Throws { Find-WingetPackage -Query chrome -Runner $odd -LogPath $logFile } "*0x80072EE7*Something went wrong*" 'winget search: another failure shows the exit code and winget''s last message'
    $script:calls = @()
    $oldWinget = { param($a) $script:calls += , @($a); if ($a -contains '--disable-interactivity') { [pscustomobject]@{ Lines = @('Argument name was not recognized'); ExitCode = -1978335230 } } else { [pscustomobject]@{ Lines = $search; ExitCode = 0 } } }
    Assert-Equal "$(@(Find-WingetPackage -Query chrome -Runner $oldWinget -LogPath $logFile).Count)|$($script:calls.Count)" '3|2' 'winget search: an old winget is asked again without --disable-interactivity'
    # Console PC, 2026-11-20: winget refused --disable-interactivity, then crashed (0xC0000005) without it.
    $crash = { param($a) if ($a -contains '--disable-interactivity') { [pscustomobject]@{ Lines = @('Argument name was not recognized'); ExitCode = -1978335230 } } else { [pscustomobject]@{ Lines = @('   -\'); ExitCode = -1073741819 } } }
    Assert-Throws { Find-WingetPackage -Query mirrorop -Runner $crash -LogPath $logFile } '*too old*0xC0000005*App Installer*' 'winget search: an old winget that crashes says to update App Installer'
    Assert-Equal (Get-WingetManifestUrl -Id 'VideoLAN.VLC' -Version '3.0.21') 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/v/VideoLAN/VLC/3.0.21/VideoLAN.VLC.installer.yaml' 'winget manifest address'

    $vlcYaml = @'
# yaml-language-server: $schema=https://aka.ms/winget-manifest.installer.1.9.0.schema.json
PackageIdentifier: VideoLAN.VLC
PackageVersion: 3.0.21
Platform:
- Windows.Desktop
Scope: machine
InstallerSwitches:
  Silent: /S
Commands:
- vlc
Installers:
- Architecture: x86
  InstallerType: nullsoft
  InstallerUrl: https://download.videolan.org/videolan/vlc/3.0.21/win32/vlc-3.0.21-win32.exe
  InstallerSha256: 4BD03202B6633F9611B3FC8757880A9B2B38C7C0C40ED6BCBEFEC71C0099D493
  AppsAndFeaturesEntries:
  - DisplayName: VLC media player
    Publisher: VideoLAN
- Architecture: x64
  InstallerType: nullsoft
  InstallerUrl: https://download.videolan.org/videolan/vlc/3.0.21/win64/vlc-3.0.21-win64.exe
  InstallerSha256: 9742689A50E96DDC04D80CEFF046B28DA2BEEFD617BE18166F8C5E715EC60C59
  AppsAndFeaturesEntries:
  - DisplayName: VLC media player
    Publisher: VideoLAN
ManifestType: installer
ManifestVersion: 1.9.0
'@
    $inst = @(ConvertFrom-WingetInstallerYaml -Text $vlcYaml)
    Assert-Equal "$($inst.Count)|$($inst[1].Architecture)|$($inst[1].Silent)|$($inst[1].Scope)|$($inst[1].DisplayName)" '2|x64|/S|machine|VLC media player' 'winget manifest: installers with the root defaults filled in'
    $pick = Select-WingetInstaller -Installers $inst
    Assert-Equal $pick.InstallerUrl 'https://download.videolan.org/videolan/vlc/3.0.21/win64/vlc-3.0.21-win64.exe' 'winget manifest: the 64-bit installer is picked'
    $wd = New-AppDefinitionFromWinget -Installer $pick -Id 'VideoLAN.VLC' -Version '3.0.21'
    Assert-Equal "$($wd.name)|$($wd.installer)|$($wd.installerType)|$($wd.command)|$($wd.detection.rules[0].type)|$($wd.detection.rules[0].target)" 'VideoLAN-VLC|vlc-3.0.21-win64.exe|nsis|"vlc-3.0.21-win64.exe" /S|uninstall|VLC media player*' 'winget app: name, file, silent command and detection'
    Assert-Equal @(Test-AppPack -Definition $wd | Where-Object { $_ -notlike 'Warning:*' }).Count 0 'winget app: the pack is valid'
    $ffInst = [pscustomobject]@{ InstallerUrl = 'https://download-installer.cdn.mozilla.net/pub/firefox/releases/160.0.1/win64/en-US/Firefox%20Setup%20160.0.1.exe'; InstallerType = 'nullsoft'; Silent = '/S'; DisplayName = 'Mozilla Firefox (en-US)'; ProductCode = ''; InstallerSha256 = 'AB' }
    $ffw = New-AppDefinitionFromWinget -Installer $ffInst -Id 'Mozilla.Firefox' -Version '160.0.1'
    Assert-Equal $ffw.detection.rules[0].target 'Mozilla Firefox*' 'winget app: detection leaves out the language in brackets'
    Assert-Equal @($ffw.requirements.makers).Count 0 'winget app: an ordinary app is for every maker'
    $lsu = New-AppDefinitionFromWinget -Installer $ffInst -Id 'Lenovo.SystemUpdate' -Version '5.08'
    $dcu = New-AppDefinitionFromWinget -Installer $ffInst -Id 'Dell.CommandUpdate.Universal' -Version '5.7.2'
    Assert-Equal "$(@($lsu.requirements.makers) -join ',')|$(@($dcu.requirements.makers) -join ',')|$(Get-VendorToolMaker -Id 'HP.ImageAssistant')" 'Lenovo|Dell|HP' 'winget app: a maker''s update tool is only for that maker'
    $lenovoPC = [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14'; MachineType = '21HD' }
    $dellPC = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; MachineType = $null }
    Assert-Equal "$(Test-PackRequirement -Definition (ConvertTo-AppDefinition -Name x -Json ($lsu | ConvertTo-Json -Depth 8 | ConvertFrom-Json)) -Identity $dellPC)|$(Test-PackRequirement -Definition $lsu -Identity $lenovoPC)" 'False|True' 'winget app: Lenovo System Update is skipped on a Dell, kept on a Lenovo'
    $asus = New-AppDefinitionFromWinget -Installer $ffInst -Id 'ASUS.MyASUS' -Version '1'
    Assert-Equal (Test-PackRequirement -Definition $asus -Identity @{ Maker = 'ASUSTeK COMPUTER INC.' }) $true 'ASUS utility matches the firmware manufacturer'
    Assert-Equal (Test-PackRequirement -Definition $asus -Identity $dellPC) $false 'ASUS utility is skipped on Dell'
    $oldLsu = ConvertTo-AppDefinition -Name 'Lenovo-SystemUpdate' -Json @{ installer = 'x.exe'; notes = 'From the winget catalog (Lenovo.SystemUpdate 5.08.03.59). The PC downloads it.'; requirements = @{ makers = @(); models = @() } }
    $oldDcu = ConvertTo-AppDefinition -Name 'Dell-CommandUpdate' -Json @{ installer = 'x.exe'; requirements = @{ makers = @(); models = @() } }
    $setByHand = ConvertTo-AppDefinition -Name 'Lenovo-SystemUpdate' -Json @{ installer = 'x.exe'; requirements = @{ makers = @('LENOVO*'); models = @() } }
    $chrome = ConvertTo-AppDefinition -Name 'Google-Chrome' -Json @{ installer = 'x.exe'; notes = 'From the winget catalog (Google.Chrome 1).' }
    Assert-Equal "$(@($oldLsu.requirements.makers) -join ',')|$(@($oldDcu.requirements.makers) -join ',')|$(@($setByHand.requirements.makers) -join ',')|$(@($chrome.requirements.makers).Count)" 'Lenovo|Dell|LENOVO*|0' 'old winget pack: a maker''s update tool with an empty Makers box gets its maker when read'
    Assert-Equal (Test-PackRequirement -Definition $oldLsu -Identity $dellPC) $false 'old winget pack: Lenovo System Update with an empty Makers box is skipped on a Dell'

    $msiYaml = @"
PackageIdentifier: Contoso.Tool
PackageVersion: 2.1
Installers:
- Architecture: x64
  InstallerType: wix
  Scope: user
  InstallerUrl: https://contoso.example/tool-user.msi
  InstallerSha256: 1111111111111111111111111111111111111111111111111111111111111111
- Architecture: x64
  InstallerType: wix
  Scope: machine
  InstallerUrl: https://contoso.example/download?file=tool
  InstallerSha256: abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd
  ProductCode: '{12345678-1234-1234-1234-123456789ABC}'
- Architecture: arm64
  InstallerType: wix
  InstallerUrl: https://contoso.example/tool-arm.msi
- Architecture: neutral
  InstallerType: zip
  InstallerUrl: https://contoso.example/tool.zip
"@
    $mi = Select-WingetInstaller -Installers @(ConvertFrom-WingetInstallerYaml -Text $msiYaml)
    Assert-Equal $mi.InstallerUrl 'https://contoso.example/download?file=tool' 'winget manifest: the machine-wide installer before the per-user one'
    $md = New-AppDefinitionFromWinget -Installer $mi -Id 'Contoso.Tool' -Version '2.1' -DisplayName 'Contoso Tool'
    Assert-Equal "$($md.installer)|$($md.installerType)|$($md.detection.rules[0].type)|$($md.detection.rules[0].target)|$($md.downloadSha256)" 'Contoso.Tool-setup.msi|msi|msi|{12345678-1234-1234-1234-123456789ABC}|ABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCD' 'winget MSI: file name, product code detection, SHA256'
    Assert-Equal ($md.command -like 'msiexec /i "Contoso.Tool-setup.msi" /qn*') $true 'winget MSI: msiexec silent command'
    # HP Support Assistant 9 (5CD5486G4X, 2026-12-18): the SoftPaq puts an MSIX app on the PC, with no Programs and
    # Features entry, so 'HP Support Assistant*' was never found: exit 0 but not detected.
    $hpsaYaml = @"
PackageIdentifier: HP.SupportAssistant
PackageVersion: 9.55.10.0
InstallerType: exe
InstallerSwitches:
  Silent: /s /a /s
  SilentWithProgress: /s /a /s
PackageFamilyName: AD2F1837.HPSupportAssistant_v10z8vjag6ke6
AppsAndFeaturesEntries:
- InstallerType: msix
Installers:
- Architecture: x64
  InstallerUrl: https://ftp.hp.com/pub/softpaq/sp174001-174500/sp174448.exe
  InstallerSha256: 20ADEE89A8720497840F1706FA00FD84DF85BA393AF8081A16EEDD9D6EEA278C
ManifestType: installer
"@
    $hi = Select-WingetInstaller -Installers @(ConvertFrom-WingetInstallerYaml -Text $hpsaYaml)
    $hd = New-AppDefinitionFromWinget -Installer $hi -Id 'HP.SupportAssistant' -Version '9.55.10.0' -DisplayName 'HP Support Assistant'
    Assert-Equal "$($hd.detection.rules[0].type)|$($hd.detection.rules[0].target)|$(@($hd.requirements.makers) -join ',')" 'appx|AD2F1837.HPSupportAssistant|HP' 'winget MSIX app: detected by its package name, not a Programs and Features entry'
    # Installed as SYSTEM it was only registered for the accounts already there: a later domain user got a blank
    # shortcut (2026-12-21). The command provisions the app HP unpacked, for every new user.
    Assert-Equal ($hd.command -like 'sp174448.exe /s /a /s && powershell.exe *C:\SWSetup\sp*\HPSA9x*Add-AppxProvisionedPackage -Online*_License1.xml*Dependencies\x64\*.appx*') $true 'HP Support Assistant: HP''s install, then provisioned for every user'
    Assert-Equal ($hd.command -like '*Public\Desktop\HP Support Assistant*.lnk*Remove-Item*Add-AppxProvisionedPackage*') $true 'HP Support Assistant: the desktop shortcut is removed, before provisioning (whose result is the exit code)'
    $earlier = 'sp174448.exe /s /a /s && powershell.exe -NoProfile -Command "$d=(Get-ChildItem C:\SWSetup\sp*\HPSA9x -Directory).FullName; Add-AppxProvisionedPackage -Online"'
    Assert-Equal ((ConvertTo-AppDefinition -Name 'HP-SupportAssistant' -Json @{ installer = 'sp174448.exe'; command = $earlier; notes = 'From the winget catalog (HP.SupportAssistant 9.55.10.0).' }).command -like '*Remove-Item*') $true 'HP Support Assistant: a command the tool wrote earlier is brought up to date'
    Assert-Equal $hd.command.StartsWith('"') $false 'HP Support Assistant: the command does not start with a quote (cmd /c would strip the outer quotes)'
    Assert-Equal ($hd.command -split '"').Count 3 'HP Support Assistant: the PowerShell part is one quoted argument'
    $oldHpsa = ConvertTo-AppDefinition -Name 'HP-SupportAssistant' -Json @{ installer = 'sp174448.exe'; notes = 'From the winget catalog (HP.SupportAssistant 9.55.10.0). The PC downloads it.'; detection = @{ match = 'all'; rules = @(@{ type = 'uninstall'; target = 'HP Support Assistant*' }) } }
    Assert-Equal "$($oldHpsa.detection.rules[0].type)|$($oldHpsa.detection.rules[0].target)" 'appx|AD2F1837.HPSupportAssistant' 'old HP Support Assistant pack: its uninstall rule becomes the package name when read'
    $oldCmd = ConvertTo-AppDefinition -Name 'HP-SupportAssistant' -Json @{ installer = 'sp174448.exe'; command = '"sp174448.exe" /s /a /s'; notes = 'From the winget catalog (HP.SupportAssistant 9.55.10.0).' }
    Assert-Equal ($oldCmd.command -like 'sp174448.exe /s /a /s && powershell.exe *Add-AppxProvisionedPackage*') $true 'old HP Support Assistant pack: its command provisions the app when read'
    $ownCmd = ConvertTo-AppDefinition -Name 'HP-SupportAssistant' -Json @{ installer = 'sp174448.exe'; command = 'my.cmd Add-AppxProvisionedPackage'; notes = 'From the winget catalog (HP.SupportAssistant 9.55.10.0).' }
    Assert-Equal $ownCmd.command 'my.cmd Add-AppxProvisionedPackage' 'HP Support Assistant pack that already provisions: command kept'
    Assert-Equal (ConvertTo-AppDefinition -Name 'Other' -Json @{ installer = 'x.exe'; command = '"x.exe" /S' }).command '"x.exe" /S' 'other packs: command unchanged'
    $handHpsa = ConvertTo-AppDefinition -Name 'HP-SupportAssistant' -Json @{ installer = 'x.exe'; notes = 'From the winget catalog (HP.SupportAssistant 9.55.10.0).'; detection = @{ rules = @(@{ type = 'file'; target = 'C:\x.exe' }) } }
    Assert-Equal $handHpsa.detection.rules[0].type 'file' 'old HP Support Assistant pack: a rule changed by hand is kept'
    $zipOnly = "PackageIdentifier: X.Y`nInstallers:`n- Architecture: x64`n  InstallerType: zip`n  InstallerUrl: https://x.example/y.zip`n"
    Assert-Equal (@(Select-WingetInstaller -Installers @(ConvertFrom-WingetInstallerYaml -Text $zipOnly)).Count) 0 'winget manifest: zip files are not installers'

    $wRoot = Join-Path $tmp 'winget-apps'
    $script:fetched = @()
    $fetch = { param($Url) $script:fetched += $Url; if ($Url -like '*.installer.yaml') { throw '404' }; "Publisher: VideoLAN`n" + $vlcYaml }
    $added = New-AppFromWinget -AppRoot $wRoot -Id 'VideoLAN.VLC' -Version '3.0.21' -DisplayName 'VLC media player' -Fetch $fetch
    $saved = Read-AppPack -AppRoot $wRoot -Name 'VideoLAN-VLC'
    Assert-Equal "$($script:fetched.Count)|$($script:fetched[1])" '2|https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/v/VideoLAN/VLC/3.0.21/VideoLAN.VLC.yaml' 'winget app: a single-file manifest is read when there is no installer manifest'
    Assert-Equal "$($added.name)|$($saved.publisher)|$($saved.version)|$($saved.downloadUrl)|$($saved.downloadSha256)" 'VideoLAN-VLC|VideoLAN|3.0.21|https://download.videolan.org/videolan/vlc/3.0.21/win64/vlc-3.0.21-win64.exe|9742689A50E96DDC04D80CEFF046B28DA2BEEFD617BE18166F8C5E715EC60C59' 'winget app: saved pack downloads from the publisher with its SHA256'
    Assert-Equal (Test-Path (Join-Path $wRoot 'VideoLAN-VLC/vlc-3.0.21-win64.exe')) $false 'winget app: nothing big is downloaded when it is added'
    Assert-Throws { New-AppFromWinget -AppRoot $wRoot -Id 'VideoLAN.VLC' -Version '3.0.21' -Fetch $fetch } '*already exists*' 'winget app: adding it twice is refused'
    $chromeYaml = "PackageIdentifier: Google.Chrome`nInstallers:`n- Architecture: x64`n  InstallerType: wix`n  Scope: machine`n  InstallerUrl: https://dl.google.com/edgedl/chrome/install/GoogleChromeStandaloneEnterprise64.msi`n  InstallerSha256: 3A6E02F372F35DD9F97B4109440C5622E02DB4C42406A7FD99D08145A5276BA0`n"
    $fetchChrome = { param($Url) if ($Url -like '*.locale.en-US.yaml') { "PackageIdentifier: Google.Chrome`nPublisher: Google LLC`n" } elseif ($Url -like '*.installer.yaml') { $chromeYaml } else { throw '404' } }
    New-AppFromWinget -AppRoot $wRoot -Id 'Google.Chrome' -Version '131.0' -Fetch $fetchChrome | Out-Null
    Assert-Equal (Read-AppPack -AppRoot $wRoot -Name 'Google-Chrome').publisher 'Google LLC' 'winget app: the publisher is read from the locale manifest'
    Assert-Throws { New-AppFromWinget -AppRoot $wRoot -Id 'No.Such' -Version '1' -Fetch { param($Url) throw '404' } } '*Could not read the winget manifest*' 'winget app: no manifest gives a short error'

    # The download is checked against the catalog's SHA256 (SHA256 of "abc").
    $abc = { param($Url, $Path) [IO.File]::WriteAllText($Path, 'abc') }
    $hd = ConvertTo-AppDefinition -Name 'Hashed' -Json @{ installer = 'h.exe'; command = '"h.exe" /S'; downloadUrl = 'https://x.example/h.exe'; downloadSha256 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' }
    $hf = Join-Path $tmp 'hashed'; New-Item -ItemType Directory -Path $hf -Force | Out-Null
    Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Downloader $abc
    Assert-Equal (Test-Path (Join-Path $hf 'h.exe')) $true 'a download with the expected SHA256 is kept'
    Remove-Item (Join-Path $hf 'h.exe')
    $hd.downloadSha256 = '0' * 64
    $script:abcCalls = 0
    $abcCount = { param($Url, $Path) $script:abcCalls++; [IO.File]::WriteAllText($Path, 'abc') }
    $unsigned = { param($Path) [pscustomobject]@{ Status = 'NotSigned'; Subject = '' } }
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Attempts 3 -WaitSeconds 0 -Downloader $abcCount -Signature $unsigned } 'download refused: the file changed and its signature is NotSigned' 'a download with another SHA256 and no signature fails'
    Assert-Equal $script:abcCalls 1 'a download with another SHA256 is not downloaded again (same file every time)'
    Assert-Equal (Test-Path (Join-Path $hf 'h.exe')) $false 'a download with another SHA256 is deleted'
    # Office's setup.exe behind a "latest" link changes: a valid signature from the pack's publisher is enough.
    $hd.publisher = 'Microsoft Corporation'
    $msSigned = { param($Path) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US' } }
    $script:dlLog = @()
    Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) $script:dlLog += $m } -Downloader $abc -Signature $msSigned
    Assert-Equal "$(Test-Path (Join-Path $hf 'h.exe'))|$(@($script:dlLog -like '*New version from the publisher*kept: signed by Microsoft Corporation').Count)" 'True|1' 'another SHA256 signed by the publisher is kept and logged'
    Remove-Item (Join-Path $hf 'h.exe')
    $otherSigned = { param($Path) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=Contoso Ltd, O=Contoso Ltd, C=US' } }
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Downloader $abc -Signature $otherSigned } 'download refused: the file changed and is signed by Contoso Ltd, not Microsoft Corporation' 'another SHA256 signed by someone else fails'
    $badSig = { param($Path) [pscustomobject]@{ Status = 'HashMismatch'; Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation' } }
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Downloader $abc -Signature $badSig } '*signature is HashMismatch' 'another SHA256 with a broken signature fails'
    # GWHZLG3, 2026-12-23: Chrome's new file gave UnknownError (Windows could not check the certificate chain).
    $unknownSig = { param($Path) [pscustomobject]@{ Status = 'UnknownError'; Subject = 'CN=Google LLC, O=Google LLC'; Message = 'A certificate chain could not be built to a trusted root authority.' } }
    $script:uLog = @()
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) $script:uLog += $m } -Downloader $abc -Signature $unknownSig } '*Windows could not check its signature (UnknownError)*' 'a signature Windows cannot check gives a short reason'
    Assert-Equal (@($script:uLog | Where-Object { $_ -like '*UnknownError (A certificate chain could not be built*' }).Count) 1 'the log says why Windows could not check the signature'
    $hd.publisher = ''
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Downloader $abc -Signature $msSigned } '*signed by Microsoft Corporation, not a known publisher' 'with no publisher in the pack and an unknown site, a signature alone is not enough'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN="Google LLC", O="Google LLC", L=Mountain View' -Publisher 'Google LLC') $true 'signer match: quoted names'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN=VideoLAN, O=VideoLAN, L=Paris' -Publisher 'videolan.') $true 'signer match: case and trailing dot ignored'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN=Not Microsoft Corporation, O=Evil' -Publisher 'Microsoft Corporation') $false 'signer match: the whole name must match'
    # Chrome on the 5521 (v1.11): winget pack with no publisher saved, "latest" MSI from dl.google.com, new SHA256.
    $googleSubject = 'CN=Google LLC, O=Google LLC, L=Mountain View, S=California, C=US, SERIALNUMBER=3582691, OID.2.5.4.15=Private Organization, OID.1.3.6.1.4.1.311.60.2.1.2=Delaware, OID.1.3.6.1.4.1.311.60.2.1.3=US'
    $googleSigned = { param($Path) [pscustomobject]@{ Status = 'Valid'; Subject = $googleSubject } }
    $cd = ConvertTo-AppDefinition -Name 'Google-Chrome' -Json @{ installer = 'c.msi'; command = 'msiexec /i c.msi /qn'; downloadUrl = 'https://dl.google.com/edgedl/chrome/install/GoogleChromeStandaloneEnterprise64.msi'; downloadSha256 = '3A6E02F372F35DD9F97B4109440C5622E02DB4C42406A7FD99D08145A5276BA0' }
    $cf = Join-Path $tmp 'chrome'; New-Item -ItemType Directory -Path $cf -Force | Out-Null
    Get-AppDownload -Definition $cd -AppFolder $cf -Log { param($m) } -Downloader $abc -Signature $googleSigned
    Assert-Equal (Test-Path (Join-Path $cf 'c.msi')) $true 'Chrome with no publisher saved: signed by Google LLC and from dl.google.com is kept'
    Remove-Item (Join-Path $cf 'c.msi')
    $cd.publisher = 'Google'
    $cd.downloadUrl = 'https://mirror.example/chrome.msi'
    Get-AppDownload -Definition $cd -AppFolder $cf -Log { param($m) } -Downloader $abc -Signature $googleSigned
    Assert-Equal (Test-Path (Join-Path $cf 'c.msi')) $true 'publisher Google accepts a file signed by Google LLC'
    Remove-Item (Join-Path $cf 'c.msi')
    $cd.publisher = ''
    $script:cLog = @()
    $err = try { Get-AppDownload -Definition $cd -AppFolder $cf -Log { param($m) $script:cLog += $m } -Downloader $abc -Signature $googleSigned; '' } catch { $_.Exception.Message }
    Assert-Equal $err 'download refused: the file changed and is signed by Google LLC, not a known publisher' 'refusal is one short line'
    Assert-Equal @($script:cLog -like '*Download refused: SHA256*expected signer: none known').Count 1 'the details go to the log'
    Assert-Equal (Test-AppSignerMatch -Subject $googleSubject -Publisher 'Google') $true 'signer match: Google = Google LLC'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN="Zoom Video Communications, Inc.", O="Zoom Video Communications, Inc.", C=US' -Publisher @(Get-AppExpectedSigners -Definition @{ publisher = 'Zoom' })) $true 'signer match: Zoom = Zoom Video Communications, Inc.'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN=Mozilla Corporation, O=Mozilla Corporation' -Publisher @(Get-AppExpectedSigners -Definition @{ downloadUrl = 'https://download.mozilla.org/?product=firefox' })) $true 'signer match: Mozilla from the download site'
    Assert-Equal (Test-AppSignerMatch -Subject 'CN=Google Tools Inc, O=Google Tools Inc' -Publisher @(Get-AppExpectedSigners -Definition @{ publisher = 'Google' })) $false 'signer match: a lookalike company is not the publisher'
    Assert-Equal (@(Get-AppExpectedSigners -Definition @{ downloadUrl = 'https://evilgoogle.com/x.msi' }).Count) 0 'expected signers: a lookalike domain is not Google'
    Assert-Equal (Get-WingetManifestUrl -Id 'Google.Chrome' -Version '1' -Locale 'en-US') 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/g/Google/Chrome/1/Google.Chrome.locale.en-US.yaml' 'winget locale manifest address'
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Attempts 2 -WaitSeconds 0 -Downloader $broken } '*after 2 tries*Last error: The remote name could not be resolved*' 'no internet: the message gives the last error'
    # A refused link (Dell Command Update got 403 ten times, 2026-11-05) is not tried again.
    $script:refusedCalls = 0
    $refused = { param($Url, $Path) $script:refusedCalls++; throw 'The remote server returned an error: (403) Forbidden.' }
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Attempts 5 -WaitSeconds 0 -Downloader $refused } '*server refused the link (HTTP 403)' 'HTTP 403: short message'
    Assert-Equal $script:refusedCalls 1 'HTTP 403: not tried again'
    Assert-Equal (Get-HttpErrorStatus ([Exception]::new('Response status code does not indicate success: 404 (Not Found).'))) 404 'HTTP status read from a PowerShell 7 message'
    Assert-Equal (Get-HttpErrorStatus ([Exception]::new('The remote name could not be resolved'))) 0 'no HTTP status when there is no network'
    # After a download found no internet, the next application tries once instead of waiting minutes.
    $script:tries = 0
    $script:offLog = @()
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) $script:offLog += $m } -WaitSeconds 0 -Downloader $broken } '*after 1 tries*' 'offline: the next download tries once'
    Assert-Equal "$($script:tries)|$(@($script:offLog -like '*No internet for the last download*').Count)" '1|1' 'offline: one try, and the log says why'
    $plainDef = ConvertTo-AppDefinition -Name 'Plain' -Json @{ installer = 'p.exe'; command = 'p.exe /S'; downloadUrl = 'https://x.example/p.exe' }
    Get-AppDownload -Definition $plainDef -AppFolder $hf -Log { param($m) } -WaitSeconds 0 -Downloader $abc
    Remove-Item (Join-Path $hf 'p.exe')
    $script:tries = 0
    Assert-Throws { Get-AppDownload -Definition $hd -AppFolder $hf -Log { param($m) } -Attempts 2 -WaitSeconds 0 -Downloader $broken } '*after 2 tries*' 'a download that worked clears the offline memory'

    # An installer stuck on a window with nothing happening is stopped early, not after its whole timeout.
    $runner = (Get-Process -Id $PID).Path
    $pLog = Join-Path $tmp 'stuck.log'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $stuckRun = Invoke-PackProcess -FilePath $runner -Arguments '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 120' -TimeoutMinutes 5 -LogPath $pLog -Log { param($m) } -IdleSeconds 8 -Activity { param($Id) [pscustomobject]@{ Work = 42; HasWindow = $true } }
    Assert-Equal "$($stuckRun.Stuck)|$($stuckRun.TimedOut)|$($sw.Elapsed.TotalSeconds -lt 60)" 'True|True|True' 'stuck installer: stopped after the idle time'
    $script:work = 0
    $busyRun = Invoke-PackProcess -FilePath $runner -Arguments '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 16' -TimeoutMinutes 5 -LogPath $pLog -Log { param($m) } -IdleSeconds 8 -Activity { param($Id) $script:work++; [pscustomobject]@{ Work = $script:work; HasWindow = $true } }
    Assert-Equal "$($busyRun.Stuck)|$($busyRun.ExitCode)" 'False|0' 'busy installer with a window: left to finish'
    $quietRun = Invoke-PackProcess -FilePath $runner -Arguments '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 16' -TimeoutMinutes 5 -LogPath $pLog -Log { param($m) } -IdleSeconds 8 -Activity { param($Id) [pscustomobject]@{ Work = 1; HasWindow = $false } }
    Assert-Equal "$($quietRun.Stuck)|$($quietRun.ExitCode)" 'False|0' 'quiet installer without a window (msiexec /qn): left to finish'
    # Chrome's "latest" MSI brings a new product code: detection follows the MSI that was downloaded (5521, 2026-11-24).
    $md = ConvertTo-AppDefinition -Name 'Chrome' -Json @{ installer = 'c.msi'; command = 'msiexec /i c.msi /qn'; detection = @{ match = 'all'; rules = @(@{ type = 'msi'; target = '{1B4E8B6D-8317-3063-B39C-D6EFE62A6D47}' }) } }
    $script:mLog = @()
    Update-MsiDetectionRule -Definition $md -ProductCode '{AAAAAAAA-1111-2222-3333-444444444444}' -Log { param($m) $script:mLog += $m }
    Assert-Equal "$($md.detection.rules[0].target)|$(@($script:mLog -like '*downloaded MSI is*').Count)" '{AAAAAAAA-1111-2222-3333-444444444444}|1' 'MSI detection follows the downloaded product code'
    Update-MsiDetectionRule -Definition $md -ProductCode 'not-a-code'
    Assert-Equal $md.detection.rules[0].target '{AAAAAAAA-1111-2222-3333-444444444444}' 'MSI detection: no product code read, rule kept'
    $suite = ConvertTo-AppDefinition -Name 'Suite' -Json @{ installer = 's.msi'; command = 'msiexec /i s.msi /qn'; detection = @{ match = 'all'; rules = @(@{ type = 'msi'; target = '{11111111-1111-1111-1111-111111111111}' }, @{ type = 'msi'; target = '{22222222-2222-2222-2222-222222222222}' }) } }
    Update-MsiDetectionRule -Definition $suite -ProductCode '{AAAAAAAA-1111-2222-3333-444444444444}'
    Assert-Equal "$($suite.detection.rules[0].target)" '{11111111-1111-1111-1111-111111111111}' 'MSI detection: a pack with several MSI rules is left alone'
    if ($env:OS -eq 'Windows_NT') {
        $real = Get-ProcessTreeActivity -Id $PID
        Assert-Equal ($real.Work -gt 0) $true 'process activity: CPU and I/O counted'
    } else { Write-Host 'SKIP Windows process activity counters' }
    $hd.downloadSha256 = 'xyz'
    Assert-Equal @(@(Test-AppPack -Definition $hd) -like '*64 hexadecimal*').Count 1 'a SHA256 must be 64 hexadecimal characters'

    # Online applications downloaded onto the stick at build time (Get-MediaAppDownloads, New-DeploymentMedia.ps1).
    $mRoot = Join-Path $tmp 'media-content'
    foreach ($a in 'Online', 'Hashed', 'HasFile', 'Local', 'Broken') { New-Item -ItemType Directory -Path (Join-Path $mRoot "Applications/$a") -Force | Out-Null }
    $mjson = @{
        Online  = @{ installer = 'o.exe'; command = 'o.exe /S'; downloadUrl = 'https://x.example/o.exe' }
        Hashed  = @{ installer = 'h.exe'; command = 'h.exe /S'; downloadUrl = 'https://x.example/h.exe'; downloadSha256 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' }
        HasFile = @{ installer = 'f.exe'; command = 'f.exe /S'; downloadUrl = 'https://x.example/f.exe' }
        Local   = @{ installer = 'l.msi'; command = 'msiexec /i l.msi /qn' }
        Broken  = @{ installer = 'b.exe'; command = 'b.exe /S'; downloadUrl = 'https://x.example/b.exe' }
    }
    foreach ($k in $mjson.Keys) { $mjson[$k] | ConvertTo-Json | Set-Content (Join-Path $mRoot "Applications/$k/app.json") }
    'already here' | Set-Content (Join-Path $mRoot 'Applications/HasFile/f.exe')
    'msi' | Set-Content (Join-Path $mRoot 'Applications/Local/l.msi')
    $mPlan = Get-MediaCopyPlan -ContentRoot $mRoot -Folders @('Applications')
    $mCache = Join-Path $tmp 'app-cache'
    $script:mUrls = @()
    $mDl = { param($Url, $Path) $script:mUrls += $Url; if ($Url -like '*b.exe') { throw '403' }; [IO.File]::WriteAllText($Path, 'abc') }
    $r1 = Get-MediaAppDownloads -Plan $mPlan -CacheRoot $mCache -Log { param($m) } -WaitSeconds 0 -Downloader $mDl
    Assert-Equal (@($r1.Items | ForEach-Object Relative | Sort-Object) -join '|') 'Applications\Hashed\h.exe|Applications\Online\o.exe' 'stick build: only online apps without their installer are downloaded'
    Assert-Equal ($r1.Failed -join '|') 'Broken' 'stick build: a refused download is reported, not an error'
    Assert-Equal (@($script:mUrls | Where-Object { $_ -like '*b.exe' }).Count) 2 'stick build: a failed download is tried again once'
    Assert-Equal ([IO.File]::Exists((Join-Path $mRoot 'Applications/Online/o.exe'))) $false 'stick build: nothing is written into the content root'
    $mAll = Add-MediaCopyItems -Plan $mPlan -Items $r1.Items
    Assert-Equal "$($mAll.FileCount)|$($mAll.TotalBytes)" "$($mPlan.FileCount + 2)|$($mPlan.TotalBytes + 6)" 'stick build: the downloads are added to the copy plan and its total'
    $script:mUrls = @()
    $null = Get-MediaAppDownloads -Plan $mPlan -CacheRoot $mCache -Log { param($m) } -WaitSeconds 0 -Downloader $mDl
    Assert-Equal (@($script:mUrls | Where-Object { $_ -notlike '*b.exe' }).Count) 0 'stick build: the next build reuses the downloads'
    [IO.File]::SetLastWriteTime((Join-Path $mCache 'Applications/Online/o.exe'), (Get-Date).AddDays(-8))
    [IO.File]::WriteAllText((Join-Path $mCache 'Applications/Hashed/h.exe'), 'changed')
    $script:mUrls = @()
    $null = Get-MediaAppDownloads -Plan $mPlan -CacheRoot $mCache -Log { param($m) } -WaitSeconds 0 -Downloader $mDl
    Assert-Equal (@($script:mUrls | Where-Object { $_ -notlike '*b.exe' } | Sort-Object) -join '|') 'https://x.example/h.exe|https://x.example/o.exe' 'stick build: a week-old download or one with the wrong SHA256 is downloaded again'

    # Requirements: maker and model wildcards.
    $dcu = ConvertTo-AppDefinition -Name 'Dell-Command-Update' -Json @{ installer = 'dcu.exe'; command = 'dcu.exe /s'; requirements = @{ makers = @('Dell*') } }
    $vlc = ConvertTo-AppDefinition -Name 'VLC' -Json @{ displayName = 'VLC media player'; publisher = 'VideoLAN'; installerType = 'nsis'
        installer = 'vlc-3.0.21-win64.exe'; command = '"vlc-3.0.21-win64.exe" /L=1033 /S'; timeoutMinutes = 15
        detection = @{ match = 'all'; rules = @(@{ type = 'file'; target = '%ProgramFiles%\VideoLAN\VLC\vlc.exe' }) } }
    Assert-Equal (Test-PackRequirement -Definition $dcu -Identity ([pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440' })) $true 'Dell app is for Dell PCs'
    Assert-Equal (Test-PackRequirement -Definition $dcu -Identity ([pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14' })) $false 'Dell app is skipped on a Lenovo'
    $dcu.requirements.models = @('OptiPlex*')
    Assert-Equal (Test-PackRequirement -Definition $dcu -Identity ([pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440' })) $false 'model wildcard limits further'
    Assert-Equal (Test-PackRequirement -Definition $vlc -Identity ([pscustomobject]@{ Maker = 'HP'; Model = 'x' })) $true 'no requirement means every PC'

    # Detection against a given list of Programs and Features entries, and the file system.
    $entries = @([pscustomobject]@{ KeyName = '{11111111-2222-3333-4444-555555555555}'; DisplayName = 'Zoom Workplace (64-bit)'; DisplayVersion = '6.2.5.1234' })
    $z = ConvertTo-AppDefinition -Name 'Zoom' -Json ([pscustomobject]@{ command = 'x'; detection = @{ match = 'all'; rules = @(
        @{ type = 'uninstall'; target = 'Zoom Workplace*'; version = '6.0' }, @{ type = 'msi'; target = '{11111111-2222-3333-4444-555555555555}' }) } })
    Assert-Equal (Test-AppDetection -Definition $z -UninstallEntries $entries).Detected $true 'uninstall name and product code are found'
    $z.detection.rules[0].version = '7.0'
    Assert-Equal (Test-AppDetection -Definition $z -UninstallEntries $entries).Detected $false 'all rules must match: version too old'
    $z.detection.match = 'any'
    Assert-Equal (Test-AppDetection -Definition $z -UninstallEntries $entries).Detected $true 'any rule is enough with match any'
    # Firefox 160 registers 'Mozilla Firefox (x64 en-US)'; a winget pack looked for 'Mozilla Firefox (en-US)*'.
    $ffEntries = @([pscustomobject]@{ KeyName = 'Mozilla Firefox 160.0.1 (x64 en-US)'; DisplayName = 'Mozilla Firefox (x64 en-US)'; DisplayVersion = '160.0.1' })
    $ff = ConvertTo-AppDefinition -Name 'Mozilla-Firefox' -Json ([pscustomobject]@{ command = 'x'; detection = @(@{ type = 'uninstall'; target = 'Mozilla Firefox (en-US)*' }) })
    $ffr = Test-AppDetection -Definition $ff -UninstallEntries $ffEntries
    Assert-Equal "$($ffr.Detected)|$($ffr.Details[0].Detail -like '*matched Mozilla Firefox`**')" 'True|True' 'uninstall name: a different bracketed part still matches, and says so'
    $ff.detection.rules[0].target = 'Mozilla Thunderbird (en-US)*'
    Assert-Equal (Test-AppDetection -Definition $ff -UninstallEntries $ffEntries).Detected $false 'uninstall name: another program is not matched'
    Assert-Equal "$(Get-UninstallNameStem 'Mozilla Firefox (x64 en-US)')|$(Get-UninstallNameStem '7-Zip 24.08 (x64)')|$(Get-UninstallNameStem 'VLC media player*')" 'Mozilla Firefox|7-Zip|VLC media player' 'uninstall name without language, architecture and version'
    $marker = Join-Path $tmp 'installed.txt'; Set-Content $marker 'x'
    $f = ConvertTo-AppDefinition -Name 'F' -Json ([pscustomobject]@{ command = 'x'; detection = @(@{ type = 'file'; target = $marker }) })
    Assert-Equal (Test-AppDetection -Definition $f -UninstallEntries @()).Detected $true 'file rule finds an existing file'
    $f.detection.rules[0].target = Join-Path $tmp 'missing.txt'
    Assert-Equal (Test-AppDetection -Definition $f -UninstallEntries @()).Detected $false 'file rule reports a missing file'
    Assert-Equal (Test-AppDetection -Definition $old -UninstallEntries @()).HasRules $false 'no rules is reported as such'

    # Save, list, export, import and remove through the console data layer.
    $root = Join-Path $tmp 'root'
    Initialize-ContentRoot -Path $root
    $vlcSrc = Join-Path $tmp 'vlc-3.0.21-win64.exe'
    New-Application -ContentRoot $root -Name 'VLC' -Source $vlcSrc -Definition $vlc | Out-Null
    $json = Get-Content -Raw (Join-Path $root 'Applications/VLC/app.json') | ConvertFrom-Json
    Assert-Equal "$($json.installer)|$($json.detection.rules[0].type)|$($json.PSObject.Properties['name'])" 'vlc-3.0.21-win64.exe|file|' 'app.json keeps the full definition without the name'
    $back = Read-AppPack -AppRoot (Join-Path $root 'Applications') -Name 'VLC'
    Assert-Equal "$($back.command)|$($back.detection.rules[0].target)" "$($vlc.command)|$($vlc.detection.rules[0].target)" 'saved pack reads back the same'
    Assert-Throws { New-Application -ContentRoot $root -Name 'VLC' -Source $vlcSrc -Definition $vlc } '*already exists*' 'an existing application is not overwritten'
    $noFile = ConvertTo-AppDefinition -Name 'Ghost' -Json ([pscustomobject]@{ command = 'x'; installer = 'ghost.exe' })
    Assert-Throws { Save-AppPack -AppRoot (Join-Path $root 'Applications') -Definition $noFile } '*not in the application folder*' 'a missing installer file is refused'

    $back.version = '3.0.21'
    Save-Application -ContentRoot $root -Definition $back | Out-Null
    $list = @(Get-ApplicationList -ContentRoot $root)
    Assert-Equal "$($list.Name)|$($list.Version)|$($list.Type)|$($list.Status)|$($list.For)" 'VLC|3.0.21|nsis|Ready|All PCs' 'application list shows version, type and status'

    $a = Get-NewAnswer -Name 'Lab'
    $a.Applications = @('VLC')
    Save-AnswerFromEditor -ContentRoot $root -Answer $a -IsNew | Out-Null
    Assert-Equal ((Get-ApplicationList -ContentRoot $root | Where-Object Name -eq 'VLC').UsedBy) 'Lab' 'list shows which answer files use an app'
    Assert-Throws { Remove-LibraryItem -Kind Application -ContentRoot $root -Name 'VLC' } '*still in these templates*' 'an app in use cannot be removed'
    Copy-Item -Recurse (Join-Path $root 'Applications/VLC') (Join-Path $root 'Applications/VLC-copy')
    Remove-LibraryItem -Kind Application -ContentRoot $root -Name 'VLC-copy'
    Assert-Equal (Test-Path (Join-Path $root 'Applications/VLC-copy')) $false 'unused app is removed'

    # Answer file issues include broken packs.
    '{ "command": "x --server REPLACE_SERVER" }' | Set-Content (Join-Path $root 'Applications/VLC/app.json')
    $issues = @(Get-AnswerFileIssues -ContentRoot $root -Answer (Read-AnswerFile -Path (Join-Path $root 'Templates/Lab.xml') -SkipValidation))
    Assert-Equal (@($issues | Where-Object { $_ -like 'Application VLC:*placeholder*' }).Count) 1 'answer file issues report a placeholder in an app command'

    # First boot plan keeps the detection rules through JSON.
    $plan = [pscustomobject]@{ applications = @($vlc) } | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $again = ConvertTo-AppDefinition -Name $plan.applications[0].name -Json $plan.applications[0]
    Assert-Equal "$($again.detection.rules[0].type)|$($again.detection.rules[0].target)|$($again.timeoutMinutes)" "file|$($vlc.detection.rules[0].target)|15" 'definition survives the first boot plan JSON'

    # One retry for the apps that failed at first boot (Invoke-AppRetryPlan): the agent, hourly.
    $rdir = Join-Path $tmp 'RetryPlan'
    New-Item -ItemType Directory -Path (Join-Path $rdir 'Apps\Bad') -Force | Out-Null
    $created = (Get-Date).AddMinutes(-10).ToUniversalTime().ToString('o')
    [pscustomobject]@{ apps = @([pscustomobject]@{ name = 'Bad'; command = 'exit 1' }); attempts = 0; maxAttempts = 2; created = $created } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $rdir 'retry.json')
    $r = Invoke-AppRetryPlan -Dir $rdir -By 'the agent' -WaitMinutes 0 -MinMinutes 60
    Assert-Equal "$($r.Ran)|$($r.Left -join ',')" 'False|Bad' 'the agent waits an hour after first boot before the first retry'
    Assert-Equal "$((Invoke-AppRetryPlan -Dir (Join-Path $tmp 'none')).Ran)" 'False' 'no retry.json: nothing to do'
    if ($env:OS -eq 'Windows_NT') {
        $script:reported = $null
        $r = Invoke-AppRetryPlan -Dir $rdir -By 'the agent' -WaitMinutes 0 -OnResults { param($p, $res) $script:reported = "$($p.attempts):$(@($res)[0].name)=$(@($res)[0].ok)" }
        Assert-Equal "$($r.Ran)|$($r.Left -join ',')|$script:reported" 'True|Bad|1:Bad=False' 'a failed install stays in the plan and is reported'
        Assert-Equal "$((Invoke-AppRetryPlan -Dir $rdir -WaitMinutes 0 -MinMinutes 60).Ran)" 'False' 'tried just now: the agent waits an hour'
        $r = Invoke-AppRetryPlan -Dir $rdir -WaitMinutes 0
        Assert-Equal "$($r.Ran)|$(Test-Path $rdir)" 'True|False' 'out of tries: the folder goes'
    }
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests 'All tests passed'
