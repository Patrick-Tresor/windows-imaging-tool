# Plain-PowerShell tests for the console data layer and driver matching. Run: pwsh -File tests/ConsoleData.Tests.ps1
# Works on Windows and Linux; exits non-zero on the first failing group.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/SecretVault.psm1') -Force
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
$common = Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force -PassThru

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("imaging-test-" + [guid]::NewGuid())
Set-DeployLogPath -Path (Join-Path $root 'test.log')
try {
    Initialize-ContentRoot -Path $root
    Copy-Item (Join-Path $PSScriptRoot 'fixtures/driver-catalog-sample.json') (Join-Path $root 'config/driver-catalog.json') -Force   # the old example rows
    Assert-Equal (Test-ContentRoot $root) $true 'content root is created and recognized'

    # Seed a driver folder and import a second pack from a folder.
    $src = Join-Path $root 'src-pack'
    New-Item -ItemType Directory -Path (Join-Path $src 'net') -Force | Out-Null
    Set-Content (Join-Path $src 'net/e1d.inf') '[Version]'
    $result = Import-DriverPack -ContentRoot $root -Source $src -Maker 'HP' -Model 'ProBook 450 G10' -Sku '8B41'
    Assert-Equal $result.InfCount 1 'import copies the .inf files'
    Assert-Equal $result.Path 'HP\ProBook 450 G10' 'import returns the catalog-relative path'

    # A row saved from Dell's catalog before 2026-12-07 named the product line twice: fixed once, on disk too.
    $catPath = Join-Path $root 'config/driver-catalog.json'
    $cat = Get-Content -Raw $catPath | ConvertFrom-Json
    $cat.entries += [pscustomobject]@{ maker = 'Dell'; model = 'Latitude Latitude 5531'; path = 'Dell\Latitude Latitude 5531' }
    $cat | ConvertTo-Json -Depth 5 | Set-Content $catPath
    Assert-Equal (@(Repair-DriverCatalogModels -ContentRoot $root) -join '|') 'Latitude 5531' 'doubled product line: the model is fixed'
    $saved = @((Get-Content -Raw $catPath | ConvertFrom-Json).entries | Where-Object { $_.path -eq 'Dell\Latitude Latitude 5531' })
    Assert-Equal "$($saved.model)" 'Latitude 5531' 'doubled product line: saved, the folder keeps its name'
    Assert-Equal (Find-DriverCatalogMatch -Identity ([pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5531'; Sku = ''; MachineType = '' }) -CatalogPath $catPath).Status 'Matched' 'doubled product line: a Latitude 5531 finds its pack again'
    Assert-Equal @(Repair-DriverCatalogModels -ContentRoot $root).Count 0 'doubled product line: nothing left to fix the next time'

    $rows = @(Get-DriverCatalogRows -ContentRoot $root)
    $hp = $rows | Where-Object Sku -eq '8B41'
    Assert-Equal $hp.Status '1 driver' 'catalog row shows the singular driver count'
    Assert-Equal (($rows | Where-Object Model -eq 'Latitude 5440').Status) 'Missing folder' 'catalog row flags a missing folder'
    Assert-Equal @($rows | Where-Object Model -eq 'Virtual Machine').Count 0 'the Microsoft Corporation Virtual Machine row (no folder) is not listed'
    Assert-Equal "$(Test-VirtualMachineModel -Maker 'VMware, Inc.' -Model 'VMware20,1')|$(Test-VirtualMachineModel -Maker 'Dell Inc.' -Model 'Latitude 5521')" 'True|False' 'virtual machine models are recognised'

    # The import reads the maker from the model or the pack's name.
    Assert-Equal (Get-DriverPackMaker -Model 'Latitude 5521') 'Dell' 'maker: Dell product line'
    Assert-Equal (Get-DriverPackMaker -Model 'EliteBook 840 G8') 'HP' 'maker: HP product line'
    Assert-Equal (Get-DriverPackMaker -Model 'ThinkPad T14 Gen 4') 'Lenovo' 'maker: Lenovo product line'
    Assert-Equal (Get-DriverPackMaker -Model 'HP 250 G9') 'HP' 'maker: maker word in the model'
    Assert-Equal (Get-DriverPackMaker -Model '5521' -Source 'C:\Packs\Latitude-5521-WIN11-A05-XXXX.CAB') 'Dell' 'maker: from the file name'
    Assert-Equal (Get-DriverPackMaker -Model 'Model 1' -Source 'C:\Packs\sp173204.exe') 'HP' 'maker: HP SoftPaq file'
    Assert-Equal (Get-DriverPackMaker -Model 'Model 1' -Source 'C:\Packs\tp_t14_gen4_w11_202310.exe') 'Lenovo' 'maker: Lenovo pack file'
    Assert-Equal (Get-DriverPackMaker -Model 'Model 1' -Source 'C:\Packs\drivers') '' 'maker: unknown stays empty'

    # Saving drops empty fields and keeps fallbacks.
    Save-DriverCatalog -ContentRoot $root -Rows ($rows | Where-Object Maker -ne 'Dell')
    $catalog = Get-DriverCatalog -ContentRoot $root
    Assert-Equal (@($catalog.entries | Where-Object maker -eq 'Dell').Count) 0 'removed rows are dropped on save'
    Assert-Equal ($catalog.fallbacks.HP) 'HP\_Generic WinPE-Storage-Net' 'fallbacks survive a save'
    Assert-Equal ($null -eq ($catalog.entries | Where-Object sku -eq '8B41').PSObject.Properties['modelPattern']) $true 'empty match fields are not written'

    $threw = $false
    try { Save-DriverCatalog -ContentRoot $root -Rows @([pscustomobject]@{ Maker = 'Acer'; Path = 'Acer\X' }) } catch { $threw = $true }
    Assert-Equal $threw $true 'an entry with nothing to match on is rejected'

    # The imported pack is what the deploy script would pick for that PC.
    $hw = [pscustomobject]@{ Maker = 'HP'; Model = 'HP ProBook 450 15.6 inch G10'; MachineType = $null; Sku = '8B41' }
    $pack = Resolve-DriverPack -Identity $hw -CatalogPath (Join-Path $root 'config/driver-catalog.json') -DriverRoot (Join-Path $root 'Drivers') 6>$null
    Assert-Equal ([IO.Path]::GetFileName($pack)) 'ProBook 450 G10' 'deploy matches the imported pack by SKU'

    # Disk layout: GPT with an EFI partition (UEFI only).
    $gpt = New-DiskpartScript -DiskNumber 1
    Assert-Equal (($gpt -match 'convert gpt') -and ($gpt -match 'create partition efi') -and ($gpt -notmatch 'active')) $true 'UEFI layout is GPT with an EFI partition'
    Assert-Equal (($gpt -match 'select disk 1') -and ($gpt -match 'assign letter=S') -and ($gpt -match 'assign letter=W')) $true 'the layout selects the disk and uses S: and W:'
    # Windows Recovery goes on partition 4 (Recovery) through a letter given and taken back.
    $re = New-RecoveryLetterScript -DiskNumber 1 -Letter 'T:'
    Assert-Equal (($re -match '(?m)^select disk 1\r?$') -and ($re -match '(?m)^select partition 4\r?$') -and ($re -match '(?m)^assign letter=T\r?$')) $true 'recovery: the letter goes on the Recovery partition'
    Assert-Equal ((New-RecoveryLetterScript -DiskNumber 1 -Letter 'T' -Remove) -match '(?m)^remove letter=T\r?$') $true 'recovery: and is taken back'
    Assert-Equal (Get-FreeDriveLetter -Drives @('C:\', 'T:\', 'X:\')) 'U' 'recovery: a free letter, never one in use'
    Assert-Equal (Get-FreeDriveLetter -Drives @([char[]]'DEFGHIJKLMNOPQTUV' | ForEach-Object { "${_}:\" })) $null 'recovery: never R, S, W, X or Z'

    # Images: .wim and .esd are listed; split parts (.swm) are no longer images.
    Set-Content (Join-Path $root 'Images/Win11.wim') 'x'
    Set-Content (Join-Path $root 'Images/Small.esd') 'x'
    Set-Content (Join-Path $root 'Images/Big.swm') 'x'
    $images = @(Get-ImageList -ContentRoot $root)
    Assert-Equal ($images.Name -join ',') 'Small.esd,Win11.wim' 'image list: .wim and .esd only'
    # The card's Windows line: release name and build from the image's version.
    Assert-Equal (Format-ImageRelease -Version '10.0.26200.8037') 'Windows 11 25H2, build 26200.8037' 'image release: 26200 is 25H2'
    Assert-Equal (Format-ImageRelease -Version '10.0.26300.10253') 'Windows 11 26H2, build 26300.10253' 'image release: 26300 is 26H2'
    Assert-Equal (Format-ImageRelease -Version '10.0.99999.1') 'Windows build 99999.1' 'image release: an unknown build still shows its number'
    Assert-Equal (Format-ImageRelease -Version '') '' 'image release: nothing read, nothing shown'
    Assert-Equal ($images[0].PSObject.Properties.Name -contains 'Release') $true 'image list: every row has its Release'

    # Mock DISM in the module scope. A failed optional lookup must leave the
    # editor's edition choices intact, including any punctuation in the names.
    $releaseRows = & (Get-Module ConsoleData) {
        param($dir)
        function Get-WindowsImage {
            param($ImagePath, $Index)
            if (-not $Index) {
                [pscustomobject]@{ ImageIndex = 1; ImageName = 'Home; English' }
                [pscustomobject]@{ ImageIndex = 2; ImageName = 'Pro' }
            } elseif ($Index -eq 1) { [pscustomobject]@{ Version = '10.0.26100.1' } }
            elseif ($ImagePath -like '*.esd') { throw 'Optional version unavailable' }
            else { [pscustomobject]@{ Version = '10.0.26200.2' } }
        }
        Get-ImageList -ContentRoot $dir
    } $root
    $unreadable = $releaseRows | Where-Object Name -eq 'Small.esd'
    Assert-Equal "$($unreadable.Release)|$($unreadable.EditionChoices.Count)|$($unreadable.Indexes)" '|2|1: Home; English; 2: Pro' 'an unavailable build never removes a valid edition'
    $mixed = $releaseRows | Where-Object Name -eq 'Win11.wim'
    Assert-Equal ($mixed.Release -like 'Multiple builds (*1: *26100.1*2: *26200.2*)') $true 'mixed editions identify both indexes and builds'
    $refreshed = & (Get-Module ConsoleData) {
        param($dir)
        function Get-WindowsImage {
            param($ImagePath, $Index)
            if (-not $Index) {
                [pscustomobject]@{ ImageIndex = 1; ImageName = 'Home; English' }
                [pscustomobject]@{ ImageIndex = 2; ImageName = 'Pro' }
            } else { [pscustomobject]@{ Version = '10.0.26200.3'; Architecture = $(if ($ImagePath -like '*.esd') { 12 } else { 9 }) } }
        }
        Get-ImageList -ContentRoot $dir
        Add-Content -LiteralPath (Join-Path $dir 'Images/Win11.wim') -Value 'updated'
        Get-ImageList -ContentRoot $dir
    } $root
    Assert-Equal $refreshed[0].Release 'Windows 11 25H2, build 26200.3' 'a failed build lookup is retried and identical versions are combined'
    Assert-Equal $refreshed[1].Release $mixed.Release 'an unchanged image reuses its complete release label'
    Assert-Equal $refreshed[3].Release 'Windows 11 25H2, build 26200.3' 'a changed image refreshes the build metadata'
    Assert-Equal "$($refreshed[0].SupportsCatalog)|$($refreshed[3].SupportsCatalog)" 'False|True' 'automatic x64 lookup disabled for ARM64 images'
    Assert-Equal $refreshed[3].UpgradeOptions[0].Target '26H2' 'the update dialog offers the supported upgrade for a 25H2 WIM'
    Assert-Equal $mixed.UpgradeOptions.Count 0 'the console excludes mixed editions from release selection'
    $none = & (Get-Module ConsoleData) {
        param($dir)
        Add-Content -LiteralPath (Join-Path $dir 'Images/Small.esd') -Value 'replaced'
        function Get-WindowsImage { throw 'Cannot read the edition list' }
        Get-ImageList -ContentRoot $dir
    } $root
    Assert-Equal "$($none[0].EditionChoices.Count)|$($none[0].Indexes)" '0|' 'a failed edition query gives no selectable placeholder'

    $build = & (Get-Module ConsoleData) {
        param($dir)
        $path = Join-Path $dir 'swap.wim'
        [IO.File]::WriteAllText($path, 'first')
        $stamp = [IO.File]::GetLastWriteTimeUtc($path)
        $null = Get-ImageEditionDetails (Get-Item $path) @([pscustomobject]@{ ImageIndex=1; Version='10.0.26200.1' })
        [IO.File]::WriteAllText($path, 'other')
        [IO.File]::SetLastWriteTimeUtc($path, $stamp)
        (Get-ImageEditionDetails (Get-Item $path) @([pscustomobject]@{ ImageIndex=1; Version='10.0.26300.1' })).Version
    } $root
    Assert-Equal "$build" '10.0.26300.1' 'replacing a header invalidates the build even with equal size and time'

    # What DISM said is kept in %LOCALAPPDATA%\ImagingConsole\image-info.json: the next console start shows the
    # editions and builds without asking DISM again, until the image changes.
    $savedLocal = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $root 'LocalAppData'
    try {
        $kept = & (Get-Module ConsoleData) {
            param($dir)
            $script:dismCalls = 0
            $script:editionCache = @{}; $script:VersionCache = @{}; $script:imageInfoLoaded = $false
            function Get-WindowsImage {
                param($ImagePath, $Index)
                $script:dismCalls++
                if (-not $Index) { [pscustomobject]@{ ImageIndex = 1; ImageName = 'Enterprise' } }
                else { [pscustomobject]@{ Version = '10.0.26200.4'; Architecture = 9; EditionId = 'Enterprise'; InstallationType = 'Client' } }
            }
            $first = Get-ImageList -ContentRoot $dir
            $asked = $script:dismCalls
            # A new console: nothing in memory, DISM refuses every call.
            $script:editionCache = @{}; $script:VersionCache = @{}; $script:imageInfoLoaded = $false
            function Get-WindowsImage { $script:dismCalls++; throw 'DISM should not be asked' }
            $script:dismCalls = 0
            $second = Get-ImageList -ContentRoot $dir
            $again = $script:dismCalls
            Add-Content -LiteralPath (Join-Path $dir 'Images/Win11.wim') -Value 'changed'
            $third = Get-ImageList -ContentRoot $dir
            @{ First = $first; Second = $second; Third = $third; Asked = $asked; Again = $again; Changed = $script:dismCalls }
        } $root
        $w = $kept.Second | Where-Object Name -eq 'Win11.wim'
        Assert-Equal ($kept.Asked -gt 0) $true 'image info: DISM asked the first time'
        Assert-Equal $kept.Again 0 'image info: the next console start does not ask DISM for unchanged images'
        Assert-Equal "$($w.Indexes)|$($w.Release)|$($w.SupportsCatalog)" '1: Enterprise|Windows 11 25H2, build 26200.4|True' 'image info: editions, build and architecture come back from the file'
        Assert-Equal ($kept.Changed -gt 0) $true 'image info: a changed image is asked again'
        Assert-Equal (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'ImagingConsole/image-info.json')) $true 'image info: kept in the console settings folder'
    } finally {
        $env:LOCALAPPDATA = $savedLocal
        & (Get-Module ConsoleData) { $script:editionCache = @{}; $script:VersionCache = @{}; $script:imageInfoLoaded = $false }
    }

    # A fresh capture has no update history: its build tells which cumulative update it holds (looked up once in the
    # catalog by the Images tab, kept in UpdateBuilds.json).
    $buildCache = Join-Path $root 'UpdateBuilds.json'
    $byBuild = & (Get-Module ConsoleData) {
        param($dir, $cachePath)
        $script:BuildUpdateCachePath = $cachePath; $script:BuildUpdates = $null; $script:BuildUpdateMissing = @{}
        function Get-WindowsImage {
            param($ImagePath, $Index)
            if (-not $Index) { [pscustomobject]@{ ImageIndex = 1; ImageName = 'Pro' }; [pscustomobject]@{ ImageIndex = 2; ImageName = 'Enterprise' } }
            elseif ($ImagePath -like '*.esd') { [pscustomobject]@{ Version = '10.0.19045.6456' } }
            else { [pscustomobject]@{ Version = '10.0.26300.10253' } }
        }
        Add-Content -LiteralPath (Join-Path $dir 'Images/Win11.wim') -Value 'recaptured'
        $first = Get-ImageList -ContentRoot $dir -Now (Get-Date)
        Set-BuildUpdateResult -Build '26300.10253' -Update ([pscustomobject]@{ Kb = 'KB5143899'; Month = '2026-12'; Preview = $false })
        Set-BuildUpdateResult -Build '19045.6456' -Update $null
        $second = Get-ImageList -ContentRoot $dir -Now (Get-Date)
        $script:BuildUpdates = $null   # the next console start reads the file
        $third = Get-ImageList -ContentRoot $dir -Now (Get-Date)
        Set-BuildUpdateResult -Build '19045.6456' -Update $null -Problem 'offline'
        $fourth = Get-ImageList -ContentRoot $dir -Now (Get-Date)
        # Leave no build answers for the tests below.
        $script:BuildUpdates = @{}; $script:BuildUpdateMissing = @{}
        @{ First = $first; Second = $second; Third = $third; Fourth = $fourth }
    } $root $buildCache
    $w1 = $byBuild.First | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($w1.LookupBuild)|$($w1.UpdatedWarn)|$($w1.UpdatedDetail -like '*Build 26300.10253: looking up its cumulative update in the Microsoft Update Catalog.*')" '26300.10253|True|True' 'build lookup: a fresh capture asks for its build to be looked up'
    $w2 = $byBuild.Second | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($w2.LookupBuild)|$($w2.InstalledKBs)|$($w2.UpdatedWarn)" '|December 2026 update (KB5143899)|False' 'build lookup: the card shows the month and KB the image holds'
    Assert-Equal ($w2.UpdatedDetail -like '*Build 26300.10253 has the December 2026 cumulative update (KB5143899).*') $true 'build lookup: the tooltip says which update the build has'
    Assert-Equal ($w2.UpdatedDetail -like '*could not be verified*') $false 'build lookup: no "could not be verified" once the build is known'
    Assert-Equal ($w2.Updated -like 'Captured 20??-??-?? (KB5143899)*') $true 'build lookup: the list column shows the KB'
    $e2 = $byBuild.Second | Where-Object Name -eq 'Small.esd'
    Assert-Equal "$($e2.LookupBuild)|$($e2.InstalledKBs)|$($e2.UpdatedDetail -like '*Build 19045.6456: no cumulative update with this build in the Microsoft Update Catalog.*')" '||True' 'build lookup: a build the catalog does not know is said, and not asked again'
    $w3 = $byBuild.Third | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($w3.InstalledKBs)|$((Get-Content -Raw $buildCache | ConvertFrom-Json).'26300.10253'.month)" 'December 2026 update (KB5143899)|2026-12' 'build lookup: the answer is kept in the file'
    $e4 = $byBuild.Fourth | Where-Object Name -eq 'Small.esd'
    Assert-Equal ($e4.UpdatedDetail -like '*could not be reached*') $true 'build lookup: an unreachable catalog is said'

    # Logs: name parsing.
    Set-Content (Join-Path $root 'Logs/ABC123_20261022-1530_OK.log') 'done'
    $log = Get-DeploymentLogs -ContentRoot $root | Select-Object -First 1
    Assert-Equal "$($log.Serial)|$($log.Status)|$($log.When.ToString('yyyy-MM-dd HH:mm'))" 'ABC123|OK|2026-10-22 15:30' 'log name is parsed'

    # Settings round-trip.
    $s = Get-DeploySettings -ContentRoot $root
    $s.share.path = '\\server\Deploy'
    Save-DeploySettings -ContentRoot $root -Settings $s
    $back = Get-DeploySettings -ContentRoot $root
    Assert-Equal "$($back.share.path)" '\\server\Deploy' 'settings round-trip'


    # Answer files.
    $rows = @(Get-AnswerFileRows -ContentRoot $root)
    Assert-Equal "$($rows.Name)" 'Default' 'content root is seeded with the Default answer file'
    Assert-Equal ($rows[0].Issues -join '') 'Image Images\Win11-Enterprise.wim is not in the content root.' 'missing image is reported'
    Copy-Item (Get-AnswerFilePath -ContentRoot $root -Name 'Default') (Get-AnswerFilePath -ContentRoot $root -Name 'Lab')

    Assert-Equal ((Get-ImageUsage -ContentRoot $root)['Win11-Enterprise.wim'] -join ',') 'Default,Lab' 'image usage lists the answer files using it'

    # Capture wizard data.
    Assert-Equal (Test-Path (Join-Path $root 'Tools/Prepare-Reference.ps1')) $true 'content root gets the prepare script'
    Assert-Equal (Test-ImageName 'Win11_24H2-v1.0') $true 'valid image name accepted'
    Assert-Equal (Test-ImageName 'Win 11') $false 'image name with a space rejected'

    Set-Content (Join-Path $root 'Logs/CAPTURE-Win11_Ref_20261022-1700_FAILED.log') 'x'
    $cap = Get-DeploymentLogs -ContentRoot $root | Where-Object Serial -like 'CAPTURE-*'
    Assert-Equal "$($cap.Serial)|$($cap.Status)" 'CAPTURE-Win11_Ref|FAILED' 'capture log with underscore in the name is parsed'

    # Answer file editor data.
    $inst = Join-Path $root 'zoom-src.msi'
    Set-Content $inst 'msi'
    New-Application -ContentRoot $root -Name 'Zoom' -Source $inst -Command 'msiexec /i zoom-src.msi /qn' | Out-Null
    $appList = @(Get-ApplicationList -ContentRoot $root)
    Assert-Equal "$($appList.Name)|$($appList.Status)|$(Test-Path (Join-Path $root 'Applications/Zoom/zoom-src.msi'))" 'Zoom|Ready (no detection)|True' 'new application copies the installer and writes app.json'

    $ed = Get-NewAnswer -Name 'Office'
    $ed.Membership = 'Domain'; $ed.Domain = 'corp.example.com'; $ed.JoinUser = 'svc-join'
    $ed.Applications = @('Zoom')
    $saved = Save-AnswerFromEditor -ContentRoot $root -Answer $ed -JoinPassword 'J0in!' -IsNew
    $back = Read-AnswerFile -Path $saved
    Assert-Equal "$($back.Membership)|$($back.JoinPasswordFile)|$($back.Applications)" 'Domain|config\secrets\Office-join.txt|Zoom' 'editor save writes the answer file with password file paths'
    $key = Get-AnswerKey -ContentRoot $root
    Assert-Equal "$(Unprotect-AnswerPassword -Value $back.JoinPasswordEncrypted -Key $key)" 'J0in!' 'typed passwords are saved encrypted in the answer file'
    Assert-Equal "$(Test-Path (Join-Path $root 'config/secrets/Office-join.txt'))" 'False' 'and not in password files'
    Assert-Equal ((Get-Content -Raw $saved) -match 'J0in!') $false 'the answer file holds no password in plain text'
    Assert-Equal (@(Get-AnswerFileIssues -ContentRoot $root -Answer $back | Where-Object { $_ -like '*password*' }).Count) 0 'encrypted passwords count as saved'
    $kept = Save-AnswerFromEditor -ContentRoot $root -Answer $back
    Assert-Equal "$((Read-AnswerFile -Path $kept).JoinPasswordEncrypted)" "$($back.JoinPasswordEncrypted)" 'saving again without typing keeps the encrypted password'
    Assert-Equal (Test-SavedPassword -Encrypted $back.JoinPasswordEncrypted) $true 'the editor shows the password as saved'
    $threw = $false
    try { Save-AnswerFromEditor -ContentRoot $root -Answer $ed -IsNew | Out-Null } catch { $threw = $true }
    Assert-Equal $threw $true 'a new answer file cannot overwrite an existing one'
    $ed.Name = 'Broken'; $ed.Domain = ''
    $msg = try { Save-AnswerFromEditor -ContentRoot $root -Answer $ed -IsNew | Out-Null; '' } catch { $_.Exception.Message }
    Assert-Equal ($msg -like '*needs network/domain*') $true 'editor save reports validation problems'
    $ed.Name = 'NoUser'; $ed.Domain = 'corp.example.com'; $ed.JoinUser = ''; $ed.JoinPasswordFile = $null
    $msg = try { Save-AnswerFromEditor -ContentRoot $root -Answer $ed -JoinPassword 'J0in!' -IsNew | Out-Null; '' } catch { $_.Exception.Message }
    Assert-Equal ($msg -like '*join account user name*' -and $msg -notlike '*passwordFile*') $true 'a missing join user is reported on its own; the password file is named by the save'
    $ed.JoinUser = 'svc-join'; $ed.JoinPasswordFile = 'config\secrets\Office-join.txt'

    # Domain join fields the editor points at before saving.
    $j = Get-NewAnswer -Name 'Join'
    Assert-Equal (Get-DomainJoinProblem -Answer $j) $null 'a workgroup answer needs no join account'
    $j.Membership = 'Domain'; $j.Domain = ''; $j.JoinUser = ''
    Assert-Equal (Get-DomainJoinProblem -Answer $j).Control 'TxtDomain' 'missing domain points at the Domain box'
    $j.Domain = 'corp.example.com'
    Assert-Equal (Get-DomainJoinProblem -Answer $j -PasswordTyped $true).Control 'TxtJoinUser' 'missing join user points at the user name box'
    $j.JoinUser = 'svc-join'
    Assert-Equal (Get-DomainJoinProblem -Answer $j).Control 'PwdJoin' 'no typed or saved password points at the password box'
    Assert-Equal (Get-DomainJoinProblem -Answer $j -PasswordSaved $true) $null 'a saved password is enough'
    Assert-Equal (Get-DomainJoinProblem -Answer $j -PasswordTyped $true) $null 'a typed password is enough'
    $s = Split-JoinAccount -User ' CORP\svc-join ' -Domain ''
    Assert-Equal "$($s.User)|$($s.Domain)" 'svc-join|CORP' 'DOMAIN\user fills in the account domain'
    $s = Split-JoinAccount -User 'svc-join@corp.example.com' -Domain ''
    Assert-Equal "$($s.User)|$($s.Domain)" 'svc-join@corp.example.com|' 'a UPN is kept as typed'
    $s = Split-JoinAccount -User 'CORP\svc' -Domain 'svc'
    Assert-Equal "$($s.User)|$($s.Domain)" 'svc|CORP' 'DOMAIN\user wins over a different account domain (kept both, Windows signed in as svc\CORP\svc)'
    $s = Split-JoinAccount -User 'svc-join@corp.example.com' -Domain 'CORP'
    Assert-Equal "$($s.User)|$($s.Domain)" 'svc-join@corp.example.com|' 'a UPN needs no account domain'
    $j.JoinUser = 'CORP\svc\x'
    Assert-Equal (Get-DomainJoinProblem -Answer $j -PasswordSaved $true).Control 'TxtJoinUser' 'a user name with two backslashes points at the user name box'
    $j.JoinUser = 'svc-join'; $j.JoinDomain = 'svc\CORP'
    Assert-Equal (Get-DomainJoinProblem -Answer $j -PasswordSaved $true).Control 'TxtJoinDomain' 'an account domain with a backslash points at the account domain box'
    $j.JoinDomain = 'CORP'
    $ed.Name = 'Secure'; $ed.Domain = 'corp.example.com'
    $ed.BitLocker.Enabled = $true
    $saved = Save-AnswerFromEditor -ContentRoot $root -Answer $ed -IsNew
    $back = Read-AnswerFile -Path $saved
    Assert-Equal "$($back.BitLocker.Enabled)" 'True' 'editor save: BitLocker on'
    Assert-Equal ((Get-Content -Raw $saved) -match 'pinFile|encryptedPin|protector|encryptionMethod') $false 'editor save writes no PIN, protector or method'

    # Offline image updates.
    Assert-Equal (Test-Path (Join-Path $root 'Updates')) $true 'content root gets an Updates folder'
    $upd = Join-Path $root 'Updates'
    foreach ($n in 'windows11.0-kb5045934-x64-ndp481_abc.msu', 'windows11.0-kb5044284-x64_def.msu', 'windows11.0-kb5043080-x64_aaa.msu', 'custom-fix.cab', 'readme.txt') {
        Set-Content (Join-Path $upd $n) 'x'
    }
    $pk = @(Get-UpdatePackageRows -Path @($upd))
    Assert-Equal ($pk.KB -join ',') 'KB5043080,KB5044284,KB5045934,' 'updates are ordered Windows, .NET, other, oldest KB first'
    Assert-Equal ($pk.Kind -join ',') 'Windows,Windows,.NET,Other' 'update kind is guessed from the catalog file name'
    Assert-Equal (@(Get-UpdatePackageRows -Path @($upd, $pk[0].FullName)).Count) 4 'a file listed twice is added once'
    Set-Content (Join-Path $upd 'ssu-19041.3570-x64.cab') 'x'
    Assert-Equal ((@(Get-UpdatePackageRows -Path @($upd))[0]).Kind) 'SSU' 'a standalone servicing stack update goes first'
    Remove-Item (Join-Path $upd 'ssu-19041.3570-x64.cab')
    # The enablement package (KB5121794, 26H2) has a lower KB than the cumulative update it needs: it still goes after it.
    Set-Content (Join-Path $upd 'windows11.0-kb5121794-x64.msu') 'x'
    Set-Content (Join-Path $upd 'windows11.0-kb5143899-x64_abc.msu') 'x'
    $ek = @(Get-UpdatePackageRows -Path @($upd))
    Assert-Equal (($ek | Where-Object Kind -ne 'Other').KB -join ',') 'KB5043080,KB5044284,KB5143899,KB5121794,KB5045934' 'an enablement package goes after the Windows cumulative updates'
    Assert-Equal (($ek | Where-Object KB -eq 'KB5121794').Kind) 'Enablement' 'the enablement package is shown as such'
    Remove-Item (Join-Path $upd 'windows11.0-kb5121794-x64.msu'), (Join-Path $upd 'windows11.0-kb5143899-x64_abc.msu')

    $wimPath = Join-Path $root 'Images/Win11.wim'
    $capRow = Get-ImageList -ContentRoot $root | Where-Object Name -eq 'Win11.wim'
    Assert-Equal ($capRow.Updated -like 'Captured 20??-??-??*') $true 'a never updated image shows its capture date in Last updated (no Modified column)'
    Assert-Equal (@(Get-ImageServicingHistory -ImagePath $wimPath).Count) 0 'a captured image has no update history'
    $res = @(
        [pscustomobject]@{ index = 1; package = $pk[1].Name; result = 'Installed' }
        [pscustomobject]@{ index = 1; package = $pk[2].Name; result = 'Not applicable' }
    )
    Add-ImageServicingRecord -ImagePath $wimPath -Results $res -Builds '10.0.26100.2033' -Cleanup -Date ([datetime]'2026-10-23 10:00')
    Add-ImageServicingRecord -ImagePath $wimPath -Results @($res[0]) -Builds '10.0.26100.2314' -Date ([datetime]'2026-11-12 09:30')
    $hist = @(Get-ImageServicingHistory -ImagePath $wimPath)
    Assert-Equal "$($hist.Count)|$($hist[0].cleanup)|$($hist[1].builds)" '2|True|10.0.26100.2314' 'update history is appended'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $wimPath) -join ',') 'KB5044284' 'installed KBs come from the history; not applicable ones are not counted'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $wimPath -Index 1) -join ',') 'KB5044284' 'installed in the selected edition'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $wimPath -Index 1, 2) -join ',') '' 'a KB counts only when every selected edition has it'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath (Join-Path $root 'Images/None.wim')) -join ',') '' 'no history, no KBs'
    # History belongs to one image file: a .wim replaced by hand (or a new capture) does not inherit it.
    $keyed = Join-Path $root 'Images/Keyed.wim'
    Set-Content -LiteralPath $keyed -Value 'first'
    Add-ImageServicingRecord -ImagePath $keyed -Results @($res[0]) -Date ([datetime]'2026-12-13 13:05')
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $keyed) -join ',') 'KB5044284' 'history counts for the file it was written for'
    Set-Content -LiteralPath $keyed -Value 'a different, replaced image'
    Assert-Equal "$(@(Get-ImageServicingHistory -ImagePath $keyed).Count)|$((Get-ImageInstalledKBs -ImagePath $keyed) -join ',')" '0|' 'history written for another file is ignored'
    # Make the replacement indistinguishable by length, timestamp and even the first 4 KiB.
    $fixture = New-Object byte[] 8192
    [IO.File]::WriteAllBytes($keyed, $fixture)
    $written = [IO.File]::GetLastWriteTimeUtc($keyed)
    Add-ImageServicingRecord -ImagePath $keyed -Results @($res[0])
    Assert-Equal @(Get-ImageServicingHistory -ImagePath $keyed -VerifyContent).Count 1 'verified history belongs to these exact bytes'
    $fixture[-1] = 1
    [IO.File]::WriteAllBytes($keyed, $fixture)
    [IO.File]::SetLastWriteTimeUtc($keyed, $written)
    Assert-Equal @(Get-ImageServicingHistory -ImagePath $keyed -VerifyContent).Count 0 'servicing cannot skip a KB after an equal-metadata image substitution'
    Set-Content -LiteralPath (Join-Path $root 'Images/Keyed.updates.json') -Value '{broken'
    Assert-Equal @(Get-ImageServicingHistory -ImagePath $keyed -WarningAction SilentlyContinue).Count 0 'one corrupt history is isolated from other images'
    $kept = @(Get-ImageServicingHistory -ImagePath $wimPath)
    Set-Content -LiteralPath $keyed -Value 'serviced'
    Add-ImageServicingRecord -ImagePath $keyed -Results @($res[0]) -Date ([datetime]'2026-12-14') -History $kept
    Assert-Equal @(Get-ImageServicingHistory -ImagePath $keyed).Count 3 'an update job keeps the history it read before it replaced the file'
    $legacyKeyless = Join-Path $root 'Images/Old.wim'
    Set-Content -LiteralPath $legacyKeyless -Value 'x'
    (Get-Item -LiteralPath $legacyKeyless).LastWriteTime = [datetime]'2026-11-01 08:00'
    Set-Content -LiteralPath (Join-Path $root 'Images/Old.updates.json') -Value ('{"history":[{"date":"2026-11-01 09:00","packages":[{"index":1,"package":"' + $pk[1].Name + '","result":"Installed"}]}]}')
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $legacyKeyless) -join ',') 'KB5044284' 'an older history file without a key still counts for its image'
    (Get-Item -LiteralPath $legacyKeyless).LastWriteTime = [datetime]'2026-12-10 08:00'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath $legacyKeyless) -join ',') '' 'an older history file is ignored when the image was written well after it (a later capture)'
    Remove-Item -LiteralPath $keyed, $legacyKeyless, (Join-Path $root 'Images/Old.updates.json'), (Join-Path $root 'Images/Keyed.updates.json')
    $partial = Get-ImageList -ContentRoot $root -Now ([datetime]'2026-12-01') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($partial.UpdatedWarn)|$($partial.InstalledKBs)" 'True|' 'one of two editions cannot establish image freshness'
    Add-ImageServicingRecord -ImagePath $wimPath -Results @([pscustomobject]@{ index = 2; package = $pk[1].Name; result = 'Installed' }) -Date ([datetime]'2026-11-14 11:00')
    $imgRow = Get-ImageList -ContentRoot $root -Now ([datetime]'2026-12-01') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal $imgRow.Updated '2026-11-12 09:30 (KB5044284)' 'image list shows the last update and its installed KBs'
    Assert-Equal "$($imgRow.UpdatedWarn)|$($imgRow.UpdatedDetail -like 'Last updated 2026-11-12, 19 days ago. File saved 20*')" 'False|True' 'an image updated 19 days ago is not old; the tooltip has the file date'
    $oldRow = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($oldRow.Updated)|$($oldRow.UpdatedWarn)" '2026-11-12 09:30 (KB5044284), 64 days old: update it|True' 'an image last updated over 45 days ago is orange'
    $f1 = Get-ImageFreshness -LastUpdated '' -Captured ([datetime]'2026-09-01') -Now ([datetime]'2026-12-01')
    Assert-Equal "$($f1.Text)|$($f1.Warn)|$($f1.Detail -like 'Last captured 2026-09-01, 91 days ago. More than 45 days*')" '91 days old: update it|True|True' 'a never updated image counts from its capture'
    $f2 = Get-ImageFreshness -LastUpdated '' -Captured ([datetime]'2026-11-30') -Now ([datetime]'2026-12-01')
    Assert-Equal "$($f2.Text)|$($f2.Warn)" '|False' 'a new capture is fine'
    Assert-Equal (@(Get-ImageList -ContentRoot $root).Name -contains 'Win11.updates.json') $false 'history file is not listed as an image'

    Assert-Equal "$($imgRow.InstalledKBs)|$($imgRow.UpdatedDateText)|$($imgRow.LastAttempt)" 'KB5044284|2026-11-12 09:30|' 'the card separates installed KBs from the date'
    Add-ImageServicingRecord -ImagePath $wimPath -Results @($res[1]) -Date ([datetime]'2027-01-14')
    $unchanged = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($unchanged.Updated)|$($unchanged.UpdatedWarn)|$($unchanged.InstalledKBs)" "$($oldRow.Updated)|True|KB5044284" 'no applicable update leaves the last installation date, age warning and installed KBs intact'
    Assert-Equal ($unchanged.LastAttempt -like '2027-01-14*no packages installed*') $true 'an inapplicable attempt remains visible'
    Add-ImageServicingRecord -ImagePath $wimPath -Results @([pscustomobject]@{ index = 1; package = $pk[2].Name; result = 'Installed' }) -Date ([datetime]'2027-01-14')
    $netOnly = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($netOnly.Updated)|$($netOnly.UpdatedWarn)" "$($oldRow.Updated)|True" '.NET does not refresh the Windows update date'
    Add-ImageServicingRecord -ImagePath $wimPath -Results @([pscustomobject]@{ index = 1; package = 'windows11.0-kb5143899-x64.msu'; result = 'Installed' }) -Date ([datetime]'2027-01-14')
    $mixed = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Win11.wim'
    Assert-Equal "$($mixed.UpdatedWarn)|$($mixed.InstalledKBs)" 'True|' 'different cumulative updates across editions need review'
    $esd = Join-Path $root 'Images/Small.esd'
    Add-ImageServicingRecord -ImagePath $esd -Results @($res[1]) -Date ([datetime]'2027-01-14') -Captured ([datetime]'2026-11-12')
    $captured = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Small.esd'
    Assert-Equal "$($captured.Updated)|$($captured.InstalledKBs)" 'Captured 2026-11-12, 64 days old: update it|' 'no installations: use the original capture date and show no installed KB'
    $legacy = Join-Path $root 'Images/Small.updates.json'
    Set-Content -LiteralPath $legacy -Value '{"history":[{"date":"2027-01-14 12:30","packages":[{"result":"Not applicable"}]}]}'
    $unknown = Get-ImageList -ContentRoot $root | Where-Object Name -eq 'Small.esd'
    Assert-Equal "$($unknown.Updated)|$($unknown.UpdatedWarn)" 'Capture date unknown|True' 'legacy no-op without a baseline never looks current'
    $oldFile = New-Item -Path (Join-Path $root 'Images/Previous/Small_20270114-1230/Small.esd') -ItemType File -Force
    $oldFile.LastWriteTime = [datetime]'2026-11-12'
    $recovered = Get-ImageList -ContentRoot $root -Now ([datetime]'2027-01-15') | Where-Object Name -eq 'Small.esd'
    Assert-Equal $recovered.Updated $captured.Updated 'legacy no-op recovers capture date from the corresponding archive'

    $ua = Get-ImageUpdateArguments -ScriptPath 'C:\Imaging Tool\src\Update-OfflineImage.ps1' -ImagePath "\\srv\Deploy\Images\O'Brien.wim" `
        -Packages @('D:\Up dates\a.msu', 'D:\b.msu') -Cleanup
    $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ua[-1]))
    Assert-Equal $decoded "& 'C:\Imaging Tool\src\Update-OfflineImage.ps1' -ImagePath '\\srv\Deploy\Images\O''Brien.wim' -PackagePath 'D:\Up dates\a.msu','D:\b.msu' -Cleanup" 'update command quotes paths and lists packages in order'
    $parsed = [System.Management.Automation.Language.Parser]::ParseInput($decoded, [ref]$null, [ref]$null)
    $cmdAst = $parsed.EndBlock.Statements[0].PipelineElements[0]
    Assert-Equal ($cmdAst.CommandElements[4].Elements.Count) 2 'update command passes the packages as one array'
    $ua = Get-ImageUpdateArguments -ScriptPath 'x.ps1' -ImagePath 'y.wim' -Packages @() -LatestUpdate
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ua[-1]))) "& 'x.ps1' -ImagePath 'y.wim' -LatestUpdate" 'latest update alone: no package list'
    $ua = Get-ImageUpdateArguments -ScriptPath 'x.ps1' -ImagePath 'y.wim' -Packages @() -LatestUpdate -Reinstall
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ua[-1]))) "& 'x.ps1' -ImagePath 'y.wim' -LatestUpdate -Reinstall" 'Reinstall anyway is passed on'
    $ua = Get-ImageUpdateArguments -ScriptPath 'x.ps1' -ImagePath 'y.wim' -Packages @() -UpgradeTo 26H2
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ua[-1]))) "& 'x.ps1' -ImagePath 'y.wim' -UpgradeTo '26H2'" 'explicit upgrade without a cumulative update'
    Assert-Throws { Get-ImageUpdateArguments -ScriptPath 'x.ps1' -ImagePath 'y.wim' -Packages @() } '*latest cumulative update*' 'nothing to apply is rejected'
    $threw = $false
    try { Get-ImageUpdateArguments -ScriptPath 'x.ps1' -ImagePath 'y.wim' -Packages @('a.msu') -ResetBase | Out-Null } catch { $threw = $true }
    Assert-Equal $threw $true 'reset base without cleanup is rejected'

    $vc = Get-VMCaptureArguments -ScriptPath 'C:\Imaging Tool\src\Capture-VMImage.ps1' -ContentRoot 'D:\Deploy Share' -DiskPath "D:\VMs\Win11's Ref\Ref.vmdk" `
        -Name 'Win11-24H2' -Description 'Lab build'
    $vcDecoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($vc[-1]))
    Assert-Equal $vcDecoded "& 'C:\Imaging Tool\src\Capture-VMImage.ps1' -DiskPath 'D:\VMs\Win11''s Ref\Ref.vmdk' -Name 'Win11-24H2' -ContentRoot 'D:\Deploy Share' -Compression max -Description 'Lab build'" 'VM capture command quotes the disk path and adds the options'
    $threw = $false
    try { Get-VMCaptureArguments -ScriptPath 'x.ps1' -ContentRoot 'y' -DiskPath 'v.vmdk' -Name 'bad name' | Out-Null } catch { $threw = $true }
    Assert-Equal $threw $true 'VM capture rejects an image name with spaces'
    $vcp = Get-VMCaptureArguments -ScriptPath 'x.ps1' -ContentRoot 'D:\Share' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' `
        -ReuseConvertedDisk 'C:\Temp\capture-check-1.vhd' -ProgressFile 'C:\Temp\p.json' -LogPath 'C:\Logs\c.log'
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($vcp[-1]))) "& 'x.ps1' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' -ContentRoot 'D:\Share' -Compression max -ReuseConvertedDisk 'C:\Temp\capture-check-1.vhd' -ProgressFile 'C:\Temp\p.json' -LogPath 'C:\Logs\c.log'" 'VM capture command passes the checked copy, progress file and log'

    $vcs = Get-VMCaptureArguments -ScriptPath 'x.ps1' -ContentRoot 'D:\Share' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' -SysprepAtDeploy
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($vcs[-1]))) "& 'x.ps1' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' -ContentRoot 'D:\Share' -Compression max -SysprepAtDeploy" 'VM capture command passes sysprep on each PC'
    $vci = Get-VMCaptureArguments -ScriptPath 'x.ps1' -ContentRoot 'D:\Share' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' -ImagesDir '\\SERVER\Deploy\Images'
    Assert-Equal ([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($vci[-1]))) "& 'x.ps1' -DiskPath 'D:\VMs\a.vmdk' -Name 'W11' -ContentRoot 'D:\Share' -Compression max -ImagesDir '\\SERVER\Deploy\Images'" 'VM capture command passes the chosen Save to folder'
    Assert-Equal ([bool](Get-CaptureSaveFolderProblem -Path '')) $true 'Save to: an empty folder is refused'
    Assert-Equal ([bool](Get-CaptureSaveFolderProblem -Path 'Images')) $true 'Save to: a relative folder is refused'
    Assert-Equal ([bool](Get-CaptureSaveFolderProblem -Path '\\SERVER')) $true 'Save to: a server name without a share is refused'
    $saveRoot = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'savetest-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($saveRoot)
    if ($saveRoot -match '^[A-Za-z]:\\') {
        Assert-Equal (Get-CaptureSaveFolderProblem -Path $saveRoot) $null 'Save to: an existing folder is accepted'
        Assert-Equal (Get-CaptureSaveFolderProblem -Path ([IO.Path]::Combine($saveRoot, 'Images'))) $null 'Save to: a new folder in an existing one is accepted'
        Assert-Equal ([bool](Get-CaptureSaveFolderProblem -Path ([IO.Path]::Combine($saveRoot, 'a', 'b')))) $true 'Save to: a folder whose parent is missing is refused'
    }
    [IO.Directory]::Delete($saveRoot, $true)

    $vhdxConv = Get-DiskConversionCommand -SourcePath 'D:\VMs\a.vhdx' -DestinationPath 'T\b.vhd' -QemuImg 'C:\qemu\qemu-img.exe'
    Assert-Equal $vhdxConv $null 'a VHDX needs no conversion'
    $vmdkConv = Get-DiskConversionCommand -SourcePath 'D:\VMs\a.vmdk' -DestinationPath 'T\b.vhd' -QemuImg 'C:\qemu\qemu-img.exe'
    Assert-Equal ($vmdkConv.ArgumentList -join ' ') 'convert -p -O vpc D:\VMs\a.vmdk T\b.vhd' 'a VMDK converts with qemu-img'
    Assert-Throws { Get-DiskConversionCommand -SourcePath 'D:\VMs\a.vmdk' -DestinationPath 'T\b.vhd' } '*install qemu-img*' 'a VMDK without qemu-img is refused'
    Assert-Throws { Get-DiskConversionCommand -SourcePath 'D:\VMs\a.qcow2' -DestinationPath 'T\b.vhd' -QemuImg 'C:\qemu\qemu-img.exe' } '*not a VMDK, VHD or VHDX*' 'other disk formats are refused'

    Set-Content (Join-Path $root 'Logs/SERVICE-Win11_20261023-1000_OK.log') 'x'
    Assert-Equal ((Get-DeploymentLogs -ContentRoot $root | Where-Object Serial -like 'SERVICE-*').Status) 'OK' 'update log is parsed'

    # Deleting an answer file (Answer Files tab, Delete): asks first, then the file is gone.
    Set-Content (Join-Path $root 'Templates/ToDelete.xml') '<x/>'
    $chk = Get-AnswerFileDeleteCheck -ContentRoot $root -Name 'ToDelete'
    Assert-Equal ($chk.Text -like '*Delete the template ToDelete (Templates*') $true 'delete check: the question names it'
    [void](Remove-AnswerFile -ContentRoot $root -Name 'ToDelete')
    Assert-Equal (Test-Path (Join-Path $root 'Templates/ToDelete.xml')) $false 'delete: the file is gone'
    Assert-Throws { Get-AnswerFileDeleteCheck -ContentRoot $root -Name 'ToDelete' } '*no template named ToDelete*' 'delete: a missing answer file is refused'

    # Dashboard History: deployments no longer on the Dashboard, never captures or image updates.
    $tab = @(Get-DeploymentHistoryRows -ContentRoot $root -DashboardLogFiles @('abc123_20261022-1530_OK.log'))
    Assert-Equal $tab.Count 0 'History hides a deployment that is still on the Dashboard, and has no capture or update logs'
    $tab = @(Get-DeploymentHistoryRows -ContentRoot $root)
    Assert-Equal "$($tab.Serial)|$($tab.State)|$($tab.IsHistory)" 'ABC123|Succeeded|True' 'History lists a deployment cleared from the Dashboard as a Dashboard row'
    Set-Content (Join-Path $root 'Logs/ABC123_20261023-0900_FAILED.log') 'x'
    Set-Content (Join-Path $root 'Logs/abc123_20261024-1000_OK.log') 'x'
    Set-Content (Join-Path $root 'Logs/XYZ9_20261021-0800_OK.log') 'x'
    Set-Content (Join-Path $root 'Logs/CHECK-Win11_20261025-0800_OK.log') 'x'
    $tab = @(Get-DeploymentHistoryRows -ContentRoot $root)
    Assert-Equal (($tab | ForEach-Object { "$($_.Serial):$($_.Deploys)" }) -join ',') 'abc123:3,XYZ9:1' 'History: one row per PC (newest deploy, how many), newest PC first, no image check logs'
    Assert-Equal $tab[0].Id 'log:abc123_20261024-1000_OK.log' 'History: the PC row opens its newest log'
    Remove-Item (Join-Path $root 'Logs/ABC123_20261023-0900_FAILED.log'), (Join-Path $root 'Logs/abc123_20261024-1000_OK.log'), (Join-Path $root 'Logs/XYZ9_20261021-0800_OK.log'), (Join-Path $root 'Logs/CHECK-Win11_20261025-0800_OK.log')

    # Images tab, Open log: the newest capture or update log of that image only.
    Set-Content (Join-Path $root 'Logs/CAPTURE-VM-Win11_20261024-0900_OK.log') 'x'
    Set-Content (Join-Path $root 'Logs/CAPTURE-VM-Win11_Ref_20261025-0900_OK.log') 'x'
    Assert-Equal ([IO.Path]::GetFileName((Get-ImageLogPath -ContentRoot $root -ImageName 'Win11'))) 'CAPTURE-VM-Win11_20261024-0900_OK.log' 'image log: newest of its capture and update logs'
    Assert-Equal ($null -eq (Get-ImageLogPath -ContentRoot $root -ImageName 'Other')) $true 'image log: none for an image never captured here'
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

# The example driver rows (Patrick, 2026-11-11: "remove all the demo driver"): a new content root has none.
$root = Join-Path ([IO.Path]::GetTempPath()) ("sample-drivers-" + [guid]::NewGuid())
try {
    Initialize-ContentRoot -Path $root
    Assert-Equal @((Get-DriverCatalog -ContentRoot $root).entries).Count 0 'new content root: no example driver rows, no Virtual Machine row'
    Assert-Equal "$([IO.File]::Exists((Join-Path $root 'Templates/Default.xml')))|$([IO.Directory]::Exists((Join-Path $root 'AnswerFiles')))" 'True|False' 'new content root: the sample template is in Templates'
} finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }

# A folder made before 2026-12-13 has its templates in AnswerFiles: it is renamed, not joined by an empty Templates.
$root = Join-Path ([IO.Path]::GetTempPath()) ("old-templates-" + [guid]::NewGuid())
try {
    New-Item -ItemType Directory -Path (Join-Path $root 'AnswerFiles') -Force | Out-Null
    Set-Content (Join-Path $root 'AnswerFiles/Staff.xml') '<x/>'
    Initialize-ContentRoot -Path $root
    Assert-Equal "$([IO.Directory]::Exists((Join-Path $root 'AnswerFiles')))|$(@(Get-AnswerFileRows -ContentRoot $root | ForEach-Object Name) -join ',')" 'False|Staff' 'old folder: AnswerFiles becomes Templates with its files (no sample added)'
    Assert-Equal (Get-AnswerFilePath -ContentRoot $root -Name 'Lab') ([IO.Path]::Combine($root, 'Templates', 'Lab.xml')) 'a new template is saved in Templates'
} finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }

# Faster builds: the folders the console adds to Defender's exclusions itself; the Media tab lists them only on failure.

# Deploy Settings: message when a deploy ends.

# An error the console carries on after is written to console-error.log once, with where it happened.
$oldLocal = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path ([IO.Path]::GetTempPath()) ("imaging-note-" + [guid]::NewGuid())
try {
    foreach ($i in 1..3) { try { throw 'the list could not be read' } catch { Write-ConsoleNote $_ } }
    try { throw 'another problem' } catch { Write-ConsoleNote $_ }
    Write-ConsoleNote $null
    $lines = @([IO.File]::ReadAllLines((Join-Path $env:LOCALAPPDATA 'ImagingConsole/console-error.log')))
    Assert-Equal $lines.Count 2 'console note: each error written once'
    Assert-Equal ($lines[0] -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d ConsoleData\.Tests\.ps1:\d+: the list could not be read$') $true "console note: when, where, what ($($lines[0]))"
} finally {
    Remove-Item -LiteralPath $env:LOCALAPPDATA -Recurse -Force -ErrorAction SilentlyContinue
    $env:LOCALAPPDATA = $oldLocal
}
$env:LOCALAPPDATA = ''
try { throw 'no local app data' } catch { Write-ConsoleNote $_ }   # never throws
$env:LOCALAPPDATA = $oldLocal

Complete-Tests 'All tests passed'
