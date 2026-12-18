# Plain-PowerShell tests for the driver pack builder: vendor catalog parsing and library registration.
# Run: pwsh -File tests/DriverPacks.Tests.ps1. Uses the sample catalogs in tests/fixtures/driverpacks, no network.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/Console/DriverPacks.psm1') -Force
Import-Module (Join-Path $repo 'src/JsonFile.psm1') -Force
$common = Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force -PassThru
$fixtures = Join-Path $PSScriptRoot 'fixtures/driverpacks'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dell names newer models with the brand already in the model's Display ("Latitude 5531" under brand Latitude):
# the console showed "Dell Latitude Latitude 5531" and the folder and model matched no PC.
$brandXml = Join-Path ([IO.Path]::GetTempPath()) ("dell-brand-" + [guid]::NewGuid() + '.xml')
try {
    Set-Content -Path $brandXml -Encoding utf8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<DriverPackManifest xmlns="openmanage/cm/dm" baseLocation="downloads.dell.com">
  <DriverPackage dateTime="2025-06-10T10:00:00-05:00" path="F/1/Latitude-5531-Win11-A10.cab" releaseID="R5531" size="2907000000" type="win" vendorVersion="A10">
    <SupportedOperatingSystems><OperatingSystem osCode="Windows11" osArch="x64"/></SupportedOperatingSystems>
    <SupportedSystems>
      <Brand prefix="LAT"><Display lang="en">Latitude</Display>
        <Model systemID="0B13" name="5531"><Display lang="en">Latitude 5531</Display></Model>
        <Model systemID="0B14" name="5431"><Display lang="en">5431</Display></Model>
      </Brand>
    </SupportedSystems>
  </DriverPackage>
</DriverPackManifest>
'@
    $named = @(ConvertFrom-DellDriverPackCatalog -Path $brandXml)
    Assert-Equal (($named | ForEach-Object Model | Sort-Object) -join ',') 'Latitude 5431,Latitude 5531' 'dell: the brand is not repeated when the model already names it'
} finally { Remove-Item $brandXml -Force -ErrorAction SilentlyContinue }

# Dell: one row per model and OS, WinPE packs skipped, SHA256 preferred over MD5.
$dell = @(ConvertFrom-DellDriverPackCatalog -Path (Join-Path $fixtures 'DriverPackCatalog.xml'))
Assert-Equal $dell.Count 3 'dell: WinPE packs are skipped'
$d = $dell | Where-Object { $_.Model -eq 'Latitude 5440' -and $_.Os -eq 'Windows 11' }
Assert-Equal ($d.Skus -join ',') '0B0B,0C1D' 'dell: model gets all of its system IDs'
Assert-Equal $d.Url 'https://downloads.dell.com/FOLDER1/1/Latitude-5440-5540-Win11-A07.exe' 'dell: url is built from baseLocation'
Assert-Equal "$($d.HashType) $($d.Hash.Substring(0, 4))" 'SHA256 AAAA' 'dell: SHA256 is used when present'
Assert-Equal "$($d.Version) $($d.SizeMB)" 'A07 1536' 'dell: version and size'
Assert-Equal (($dell | Where-Object Os -eq 'Windows 10').HashType) 'MD5' 'dell: falls back to MD5'
Assert-Equal (($dell | Where-Object Model -eq 'Latitude 5540').Skus -join ',') '0B0C' 'dell: second model in the same pack'

# Dell WinPE packs (Intel RST/VMD storage, network) for boot.wim: WinPE 11 before 10, whatever the dates.
$pe = @(ConvertFrom-DellWinPEDriverPacks -Path (Join-Path $fixtures 'DriverPackCatalog.xml'))
Assert-Equal ($pe | ForEach-Object { "$($_.WinPEVersion) $($_.Version)" }) '11 A02 10 A33' 'dell winpe: only winpe packs, newest WinPE first'
Assert-Equal "$($pe[0].Url)|$($pe[0].HashType)|$($pe[0].FileName)" 'https://downloads.dell.com/FOLDER3/1/WinPE11.0-Drivers-A02.CAB|MD5|WinPE11.0-Drivers-A02.CAB' 'dell winpe: url, hash and file name'
# What a catalog download really is: expand.exe "succeeds" on a non-cab and leaves no XML (Patrick's build).
$kindDir = Join-Path ([IO.Path]::GetTempPath()) ("kind-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $kindDir | Out-Null
try {
    $samples = [ordered]@{
        Cab  = [byte[]](0x4D, 0x53, 0x43, 0x46, 0, 0, 0, 0)
        Gzip = [byte[]](0x1F, 0x8B, 8, 0)
        Zip  = [byte[]](0x50, 0x4B, 3, 4)
        Xml  = [Text.Encoding]::UTF8.GetBytes("$([char]0xFEFF)<?xml version=`"1.0`"?><DriverPackManifest/>")
        Html = [Text.Encoding]::ASCII.GetBytes("`r`n<!DOCTYPE html><html><body>Access denied</body></html>")
        Unknown = [byte[]](1, 2, 3)
        Utf16 = [Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes('<?xml version="1.0" encoding="utf-16"?><DriverPackManifest/>')
    }
    foreach ($k in $samples.Keys) {
        $f = Join-Path $kindDir "$k.bin"
        [IO.File]::WriteAllBytes($f, $samples[$k])
        Assert-Equal (Get-DownloadKind -Path $f) $(if ($k -eq 'Utf16') { 'Xml' } else { $k }) "download kind: $k"
    }
} finally { Remove-Item $kindDir -Recurse -Force -ErrorAction SilentlyContinue }

# HP WinPE pack: the highest SoftPaq linked on HP's page, over https.
$hpHtml = '<tr><td>3.30</td><td><a href="http://ftp.ext.hp.com/pub/softpaq/sp172001-172500/sp172442.exe">sp172442</a></td></tr>' +
    '<tr><td>3.40</td><td><a href="https://ftp.ext.hp.com/pub/softpaq/sp173001-173500/sp173204.exe">sp173204</a></td></tr>' +
    '<a href="https://ftp.ext.hp.com/pub/softpaq/sp173001-173500/sp173204.html">notes</a>'
$hpPe = ConvertFrom-HpWinPEPage -Html $hpHtml
Assert-Equal "$($hpPe.Version)|$($hpPe.Url)|$($hpPe.FileName)" 'sp173204|https://ftp.ext.hp.com/pub/softpaq/sp173001-173500/sp173204.exe|sp173204.exe' 'hp winpe: newest softpaq'
Assert-Equal "$($null -eq (ConvertFrom-HpWinPEPage -Html '<html>maintenance</html>'))" 'True' 'hp winpe: page without softpaqs gives none'

$vmdDir = Join-Path ([IO.Path]::GetTempPath()) ("vmd-" + [guid]::NewGuid())
try {
    New-Item -ItemType Directory -Path (Join-Path $vmdDir 'x64/network') -Force | Out-Null
    Set-Content (Join-Path $vmdDir 'x64/network/e1d.inf') 'inf'
    Assert-Equal (Test-VmdDriverPresent -Folder $vmdDir) $false 'vmd: a pack without iaStorVD has no VMD driver'
    New-Item -ItemType Directory -Path (Join-Path $vmdDir 'x64/storage/RST') -Force | Out-Null
    Set-Content (Join-Path $vmdDir 'x64/storage/RST/iaStorVD.inf') 'inf'
    Assert-Equal (Test-VmdDriverPresent -Folder $vmdDir) $true 'vmd: iaStorVD.inf is the VMD driver'
} finally { Remove-Item $vmdDir -Recurse -Force -ErrorAction SilentlyContinue }

# HP: SoftPaq joined by id, SystemId list split, ftp/http rewritten to https, rows with a missing SoftPaq skipped.
$hp = @(ConvertFrom-HpDriverPackCatalog -Path (Join-Path $fixtures 'HPClientDriverPackCatalog.xml'))
Assert-Equal $hp.Count 2 'hp: rows without a SoftPaq are skipped'
$h = $hp | Where-Object Release -eq '24H2'
Assert-Equal ($h.Skus -join ',') '8A86,8A87' 'hp: system IDs are split'
Assert-Equal $h.Url 'https://ftp.hp.com/pub/softpaq/sp150001-150500/sp150001.exe' 'hp: url uses https'
Assert-Equal "$($h.Model)|$($h.Os)|$($h.Version)|$($h.FileName)" 'HP EliteBook 840 14 inch G9 Notebook PC|Windows 11|1.00 A 4|sp150001.exe' 'hp: fields'
$latest = @($hp | Select-LatestDriverPacks)
Assert-Equal "$($latest.Count) $($latest.Release)" '1 24H2' 'hp: newest release wins'

# Lenovo: friendly name without "(Type ...)", machine types, one row per OS release, crc used as SHA256.
$len = @(ConvertFrom-LenovoDriverPackCatalog -Path (Join-Path $fixtures 'catalogv2.xml'))
Assert-Equal $len.Count 4 'lenovo: one row per SCCM pack'
$latest = @($len | Where-Object Os -eq 'Windows 11' | Select-LatestDriverPacks)
Assert-Equal ($latest.Model -join ',') 'ThinkCentre M70q Gen 4,ThinkPad T14 Gen 4' 'lenovo: names drop the type list and are sorted'
$t = $latest | Where-Object Model -eq 'ThinkPad T14 Gen 4'
Assert-Equal "$($t.Release) $($t.HashType) $($t.MachineTypes -join ',')" '24H2 SHA256 21HD,21HE' 'lenovo: newest release, hash and types'
Assert-Equal (($latest | Where-Object Model -like 'ThinkCentre*').Hash) '' 'lenovo: no crc means no hash'

$packs = @(Get-VendorDriverPacks -Maker Dell -Os 'Windows 11' -CatalogPath (Join-Path $fixtures 'DriverPackCatalog.xml'))
Assert-Equal ($packs.Model -join ',') 'Latitude 5440,Latitude 5540' 'get-vendordriverpacks filters by OS'

# Registration in a content root.
$root = Join-Path ([IO.Path]::GetTempPath()) ("driverpacks-test-" + [guid]::NewGuid())
Set-DeployLogPath -Path (Join-Path $root 'test.log')
try {
    Initialize-ContentRoot -Path $root
    Copy-Item (Join-Path $PSScriptRoot 'fixtures/driver-catalog-sample.json') (Join-Path $root 'config/driver-catalog.json') -Force   # the old example rows
    $relative = Get-DriverPackFolder $d
    Assert-Equal $relative 'Dell\Latitude 5440' 'pack folder is Maker\Model'
    $count = Register-DriverPack -ContentRoot $root -Pack $d -Path $relative
    # One row per pack (Patrick, 2026-11-11: a SKU row and a model row looked like the same driver twice).
    Assert-Equal $count 1 'one entry for the pack'
    $entries = @((Get-DriverCatalog -ContentRoot $root).entries | Where-Object maker -eq 'Dell')
    $mine = @($entries | Where-Object path -eq 'Dell\Latitude 5440')
    Assert-Equal $mine.Count 1 'the old SKU and model rows are replaced by one'
    Assert-Equal "$($mine[0].sku)|$($mine[0].model)" '0B0B, 0C1D|Latitude 5440' 'the entry holds every SKU and the model'
    Assert-Equal (@($entries | Where-Object modelPattern).Count) 1 'unrelated entries are kept'
    Register-DriverPack -ContentRoot $root -Pack $d -Path $relative | Out-Null
    Assert-Equal (@((Get-DriverCatalog -ContentRoot $root).entries | Where-Object maker -eq 'Dell').Count) 2 'registering twice adds nothing'
    Assert-Equal @(Get-DriverCatalogRows -ContentRoot $root | Where-Object Path -eq 'Dell\Latitude 5440').Count 1 'the library shows the pack once'

    # The deploy picks the downloaded pack for a PC with the new SKU.
    New-Item -ItemType Directory -Path (Join-Path $root 'Drivers/Dell/Latitude 5440') -Force | Out-Null
    Set-Content (Join-Path $root 'Drivers/Dell/Latitude 5440/a.inf') '[Version]'
    $hw = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440'; MachineType = $null; Sku = '0C1D' }
    $pack = Resolve-DriverPack -Identity $hw -CatalogPath (Join-Path $root 'config/driver-catalog.json') -DriverRoot (Join-Path $root 'Drivers') 6>$null
    Assert-Equal ([IO.Path]::GetFileName($pack)) 'Latitude 5440' 'deploy matches the downloaded pack by SKU'
    $hwModel = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440'; MachineType = $null; Sku = '0FFF' }
    $byModel = Find-DriverCatalogMatch -Identity $hwModel -CatalogPath (Join-Path $root 'config/driver-catalog.json')
    Assert-Equal "$($byModel.MatchedBy)|$($byModel.Path)" 'model|Dell\Latitude 5440' 'an unknown SKU still matches the pack by model'
    Assert-Equal (& $common { Test-CatalogIdMatch '0B0B, 0C1D' '0c1d' }) $true 'a SKU list matches any of its SKUs'
    Assert-Equal (& $common { Test-CatalogIdMatch '0B0B' '0B0' }) $false 'a SKU list matches whole SKUs only'

    # Library status from pack.json.
    Assert-Equal ((@($d) | Add-DriverPackLibraryStatus -ContentRoot $root).Installed) '' 'not downloaded yet'
    @{ url = $d.Url; os = 'Windows 11'; version = 'A07' } | ConvertTo-Json | Set-Content (Join-Path $root 'Drivers/Dell/Latitude 5440/pack.json')
    Assert-Equal ((@($d) | Add-DriverPackLibraryStatus -ContentRoot $root).Installed) 'Yes (Windows 11 A07)' 'downloaded pack is shown as installed'
    @{ url = 'https://downloads.dell.com/old.cab'; os = 'Windows 11'; version = 'A05' } | ConvertTo-Json | Set-Content (Join-Path $root 'Drivers/Dell/Latitude 5440/pack.json')
    Assert-Equal ((@($d) | Add-DriverPackLibraryStatus -ContentRoot $root).Installed) 'Update available (have Windows 11 A05)' 'older pack shows an update'

    # Driver Library: packs the maker has replaced since they were downloaded.
    @{ model = 'Latitude 5440'; url = 'https://downloads.dell.com/old.cab'; os = 'Windows 11'; version = 'A05'; released = '2025-01-01' } |
        ConvertTo-Json | Set-Content (Join-Path $root 'Drivers/Dell/Latitude 5440/pack.json')
    $newer = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440'; Version = 'A07'; Released = '2026-11-02'; Url = $d.Url }
    $older = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5440'; Version = 'A04'; Released = '2024-06-01'; Url = 'https://downloads.dell.com/a04.cab' }
    $u = Get-DriverPackUpdates -ContentRoot $root -Packs @($newer)
    Assert-Equal "$(@($u.Updates).Count)|$($u.Updates[0].Path)|$($u.Updates[0].Pack.Version)" '1|Dell\Latitude 5440|A07' 'a newer catalog pack is an update'
    Assert-Equal (Format-DriverPackUpdate $u.Updates[0]) 'Newer pack: A07, 2026-11-02' 'update status text'
    Assert-Equal @((Get-DriverPackUpdates -ContentRoot $root -Packs @($older)).Updates).Count 0 'an older catalog pack is not an update'
    @{ model = 'Latitude 5440'; url = $d.Url; os = 'Windows 11'; version = 'A07' } | ConvertTo-Json | Set-Content (Join-Path $root 'Drivers/Dell/Latitude 5440/pack.json')
    Assert-Equal @((Get-DriverPackUpdates -ContentRoot $root -Packs @($newer)).Updates).Count 0 'the same pack is not an update'

    # A .zip pack (no vendor .exe) goes through the whole install without the network: the url is a local file.
    $zipSrc = Join-Path $root 'zipsrc'
    New-Item -ItemType Directory -Path (Join-Path $zipSrc 'net') -Force | Out-Null
    Set-Content (Join-Path $zipSrc 'net/e1d.inf') '[Version]'
    $zip = Join-Path $root 'downloads/pack.zip'
    New-Item -ItemType Directory -Path (Split-Path $zip) -Force | Out-Null
    Compress-Archive -Path (Join-Path $zipSrc '*') -DestinationPath $zip
    $zipPack = [pscustomobject]@{
        Maker = 'Lenovo'; Model = 'ThinkPad X1 Carbon Gen 12'; Os = 'Windows 11'; Release = '24H2'; Version = '24H2'; Released = '2026-04-02'
        Url = 'https://example.invalid/pack.zip'; SizeMB = 1; Hash = (Get-FileHash $zip -Algorithm SHA256).Hash; HashType = 'SHA256'
        Skus = @(); MachineTypes = @('21KC'); Id = '21KC'; FileName = 'pack.zip'
    }
    $r = Install-VendorDriverPack -ContentRoot $root -Pack $zipPack -DownloadDir (Split-Path $zip) -KeepDownload 6>$null
    Assert-Equal "$($r.Path)|$($r.InfCount)|$($r.Entries)" 'Lenovo\ThinkPad X1 Carbon Gen 12|1|1' 'install extracts and registers a pack as one entry'
    Assert-Equal ((Get-InstalledDriverPack -ContentRoot $root -Pack $zipPack).version) '24H2' 'install writes pack.json'
    Assert-Equal (Test-Path (Join-Path $root 'Drivers/Lenovo/ThinkPad X1 Carbon Gen 12.new')) $false 'staging folder is gone'

    $zipPack.Hash = 'DEADBEEF'
    $threw = $false
    try { Install-VendorDriverPack -ContentRoot $root -Pack $zipPack -DownloadDir (Join-Path $root 'nowhere') 6>$null 3>$null } catch { $threw = $true }
    Assert-Equal $threw $true 'a failed download stops the install'
    Assert-Equal (Test-Path (Join-Path $root 'Drivers/Lenovo/ThinkPad X1 Carbon Gen 12/net/e1d.inf')) $true 'a failed update keeps the old drivers'

    # Vendor .exe extraction. HP's sp173204.exe (WinPE pack) exited 1168 for /s /e /f: the drivers that came out
    # count, then HP's CMSL form (-e -f <folder> -s) is tried, and only no drivers at all fails.
    $ex = Join-Path $root 'extract'
    $calls = [Collections.ArrayList]@()
    $writeInf = { param($Exe, $Arguments) [void]$calls.Add($Arguments -join ' '); New-Item -ItemType Directory -Path $ex -Force | Out-Null; Set-Content (Join-Path $ex 'x.inf') '[Version]'; 1168 }
    Invoke-VendorExtract -File 'C:\x\sp173204.exe' -Maker HP -Destination $ex -Runner $writeInf 6>$null
    Assert-Equal $calls.Count 1 'HP: an error exit with drivers extracted is accepted'
    Remove-Item $ex -Recurse -Force
    $calls.Clear()
    $secondWorks = { param($Exe, $Arguments) [void]$calls.Add($Arguments -join ' '); if ($Arguments[0] -eq '-e') { New-Item -ItemType Directory -Path $ex -Force | Out-Null; Set-Content (Join-Path $ex 'x.inf') '[Version]'; 0 } else { 1168 } }
    Invoke-VendorExtract -File 'C:\x\sp173204.exe' -Maker HP -Destination $ex -Runner $secondWorks 6>$null
    Assert-Equal ($calls -join '|') "/s /e /f `"$ex`"|-e -f `"$ex`" -s" 'HP: 1168 with nothing extracted retries with -e -f <folder> -s'
    Remove-Item $ex -Recurse -Force
    $msg = $null
    try { Invoke-VendorExtract -File 'C:\x\sp173204.exe' -Maker HP -Destination $ex -Runner { 1168 } 6>$null } catch { $msg = $_.Exception.Message }
    Assert-Equal $msg 'sp173204.exe exited with code 1168, then 1168 while extracting.' 'HP: no drivers after both tries fails with both codes'
    $msg = $null
    try { Invoke-VendorExtract -File 'C:\x\dell.exe' -Maker Dell -Destination $ex -Runner { 2 } 6>$null } catch { $msg = $_.Exception.Message }
    Assert-Equal $msg 'dell.exe exited with code 2 while extracting.' 'Dell: one try, its exit code reported'

    # Lenovo SCCM packs are Inno Setup. The X1 Yoga 1st gen 1909 pack exited 1 with nothing extracted for
    # /DIR=<folder>: the second try leaves /DIR out, reads where the files went from its /LOG, and moves them.
    $lenovoDefault = Join-Path $root 'DRIVERS\SCCM\x1yoga'
    $setupTemp = Join-Path ([IO.Path]::GetTempPath()) 'is-AB12C.tmp'
    $logOf = { param($Arguments) (@($Arguments | Where-Object { $_ -like '/LOG=*' })[0]) -replace '^/LOG="?', '' -replace '"$', '' }
    $refused = @(
        '2026-11-22 20:40:50.100   Log opened. (Time zone: UTC-05:00)',
        '2026-11-22 20:40:50.110   Setup version: Inno Setup version 5.5.9 (u)',
        '2026-11-22 20:40:50.120   Defaulting to No for suppressed message box (Yes/No):',
        'You have changed the extraction location.',
        'Do you want to continue?',
        '2026-11-22 20:40:50.130   InitializeSetup returned False; aborting.',
        '2026-11-22 20:40:50.140   Got EAbort exception.',
        '2026-11-22 20:40:50.150   Log closed.')
    $calls.Clear()
    $lenovoRunner = {
        param($Exe, $Arguments)
        [void]$calls.Add(($Arguments | Where-Object { $_ -notlike '/LOG=*' }) -join ' ')
        $log = & $logOf $Arguments
        if ($Arguments -like '/DIR=*') { Set-Content -LiteralPath $log -Value $refused; return 1 }
        New-Item -ItemType Directory -Path (Join-Path $lenovoDefault '10x64\Audio') -Force | Out-Null
        Set-Content (Join-Path $lenovoDefault '10x64\Audio\audio.inf') '[Version]'
        Set-Content (Join-Path $lenovoDefault 'readme.txt') 'x'
        Set-Content -LiteralPath $log -Value @(
            '2026-11-22 20:41:00.000   Log opened.',
            "2026-11-22 20:41:00.010   Dest filename: $setupTemp\_isetup\_shfoldr.dll",
            "2026-11-22 20:41:00.020   Dest filename: $(Join-Path $lenovoDefault '10x64\Audio\audio.inf')",
            "2026-11-22 20:41:00.030   Dest filename: $(Join-Path $lenovoDefault 'readme.txt')",
            '2026-11-22 20:41:00.040   Log closed.')
        0
    }
    Invoke-VendorExtract -File 'C:\x\tp_x1yoga_1909.exe' -Maker Lenovo -Destination $ex -Runner $lenovoRunner 6>$null
    Assert-Equal ($calls -join '|') "/VERYSILENT /SUPPRESSMSGBOXES /DIR=`"$ex`" /EXTRACT=YES|/VERYSILENT /SUPPRESSMSGBOXES /EXTRACT=YES" 'Lenovo: a refused /DIR is retried without /DIR'
    Assert-Equal (Test-Path (Join-Path $ex '10x64\Audio\audio.inf')) $true 'Lenovo: drivers are moved from the pack''s own folder into place'
    Assert-Equal (Test-Path $lenovoDefault) $false 'Lenovo: the pack''s own folder is moved away'
    Remove-Item $ex -Recurse -Force

    $msg = $null
    $alwaysRefused = { param($Exe, $Arguments) Set-Content -LiteralPath (& $logOf $Arguments) -Value $refused; 1 }
    try { Invoke-VendorExtract -File 'C:\x\tp_x1yoga_1909.exe' -Maker Lenovo -Destination $ex -Runner $alwaysRefused 6>$null } catch { $msg = $_.Exception.Message }
    Assert-Equal $msg ('tp_x1yoga_1909.exe exited with code 1, then 1 while extracting. Setup said: Defaulting to No for suppressed message box (Yes/No): ' +
        'You have changed the extraction location. Do you want to continue? InitializeSetup returned False; aborting.') 'Lenovo: the failure says what the setup log says'

    Assert-Equal (Get-InnoSetupExtractFolder -LogLines @('Dest filename: C:\a.inf', 'Dest filename: D:\b.inf')) '' 'Inno log: no common folder, nothing taken'
    Assert-Equal (Get-InnoSetupExtractFolder -LogLines @('2026-01-01 10:00:00.000   Dest filename: C:\DRIVERS\SCCM\x\a\a.inf', 'Dest filename: C:\DRIVERS\SCCM\x\b\b.inf')) 'C:\DRIVERS\SCCM\x' 'Inno log: deepest common folder'
    Assert-Equal (Get-InnoSetupExtractFolder -LogLines @('Dest filename: C:\a.inf')) '' 'Inno log: a drive root is never taken'
    Assert-Equal (Get-InnoSetupExtractFolder -LogLines @('Dest filename: \\srv\share\x\a.inf', 'Dest filename: \\srv\share\y\b.inf')) '' 'Inno log: a share root is never taken'
    Assert-Equal (Get-InnoSetupExtractFolder -LogLines @('Dest filename: \\srv\share\x\a.inf', 'Dest filename: \\srv\share\x\y\b.inf')) '\\srv\share\x' 'Inno log: a folder on a share'
} finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Find a model online: what the admin types against all three catalogs.
$cats = @{ Dell = (Join-Path $fixtures 'DriverPackCatalog.xml'); HP = (Join-Path $fixtures 'HPClientDriverPackCatalog.xml'); Lenovo = (Join-Path $fixtures 'catalogv2.xml') }
$every = @(foreach ($m in 'Dell', 'HP', 'Lenovo') { Get-VendorDriverPacks -Maker $m -Os 'Windows 11' -CatalogPath $cats[$m] })
function Get-Found([string]$q) { (@(Find-VendorDriverPack -Query $q -Packs $every) | ForEach-Object { "$($_.Maker) $($_.Model)" }) -join ',' }
Assert-Equal (Get-Found 'Latitude 5440') 'Dell Latitude 5440' 'find: model name'
Assert-Equal (Get-Found 'dell 5540') 'Dell Latitude 5540' 'find: maker and number, any case'
Assert-Equal (Get-Found '544') '' 'find: a number must match a whole word'
Assert-Equal (Get-Found 'lat') 'Dell Latitude 5440,Dell Latitude 5540' 'find: a word matches the start of a word'
Assert-Equal (Get-Found 'elitebook 840 g9') 'HP HP EliteBook 840 14 inch G9 Notebook PC' 'find: HP model in any order of words found'
Assert-Equal (Get-Found 't14 gen 4') 'Lenovo ThinkPad T14 Gen 4' 'find: Lenovo model'
Assert-Equal (Get-Found '21he') 'Lenovo ThinkPad T14 Gen 4' 'find: Lenovo machine type'
Assert-Equal (Get-Found '0C1D') 'Dell Latitude 5440' 'find: Dell SKU'
Assert-Equal (Get-Found 'Latitude 9999') '' 'find: every word must match'
Assert-Equal (Get-Found '   ') '' 'find: blank finds nothing'
$yogas = @([pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad X1 Yoga Type 20FQ 20FR'; Skus = @(); MachineTypes = @('20FQ', '20FR') },
           [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad X13 Yoga Gen 1'; Skus = @(); MachineTypes = @('20SX', '20SY') })
Assert-Equal ((@(Find-VendorDriverPack -Query 'X1 Yoga' -Packs $yogas)).Model -join ',') 'ThinkPad X1 Yoga Type 20FQ 20FR' 'find: a word with a digit matches a whole word (X1 is not X13)'
# Import a driver pack: the model typed by hand gets its SKUs / machine types from the catalog.
$ids = Find-DriverPackIds -Maker 'Dell' -Model 'latitude 5440' -Packs $every
Assert-Equal "$($ids.Model)|$($ids.Sku -match '0C1D')" 'Latitude 5440|True' 'import ids: Dell SKUs from the catalog, any case'
$ids = Find-DriverPackIds -Maker 'Lenovo' -Model 'T14 Gen 4' -Packs $every
Assert-Equal "$($ids.MachineType -match '21HE')" 'True' 'import ids: Lenovo machine types from the search when the name is shorter'
Assert-Equal (Find-DriverPackIds -Maker 'Dell' -Model 'Latitude' -Packs $every) $null 'import ids: a search that finds several models gives nothing'
Assert-Equal (Find-DriverPackIds -Maker 'Dell' -Model 'Precision 9999' -Packs $every) $null 'import ids: a model not in the catalog gives nothing'
$r = Find-VendorDriverPackOnline -Query 'lenovo t14' -CatalogPaths $cats
Assert-Equal "$(@($r.Packs).Count) $($r.Packs[0].Model) $(@($r.Errors).Count)" '1 ThinkPad T14 Gen 4 0' 'find online: maker word reads only that catalog'
$r = Find-VendorDriverPackOnline -Query 'thinkpad' -CatalogPaths @{ Dell = (Join-Path $fixtures 'missing.xml'); HP = $cats.HP; Lenovo = $cats.Lenovo }
Assert-Equal "$(@($r.Packs).Count) $(@($r.Errors).Count) $(@($r.Errors)[0] -like 'Could not read the Dell catalog*')" '1 1 True' 'find online: one broken catalog does not stop the others'
$d5440 = $every | Where-Object Model -eq 'Latitude 5440'
Assert-Equal (Format-VendorDriverPack $d5440) 'Dell Latitude 5440 - Windows 11 A07, 2026-06-10, 1536 MB' 'format: maker, model, version, date, size'
$hp9 = $every | Where-Object Maker -eq 'HP'
Assert-Equal ((Format-VendorDriverPack $hp9) -like 'HP EliteBook 840 14 inch G9 Notebook PC - Windows 11 24H2 1.00 A 4*') $true 'format: HP model is not prefixed twice'
$lt = ($every | Where-Object Model -eq 'ThinkPad T14 Gen 4').PSObject.Copy()
$lt | Add-Member -NotePropertyName Installed -NotePropertyValue 'Yes (Windows 11 24H2)' -Force
Assert-Equal ((Format-VendorDriverPack $lt) -like '*- already in the library') $true 'format: library status'

# A catalog cab whose XML has another name or extension, is UTF-16, or sits in a cab inside the cab (the Dell
# catalog on Patrick's console PC, 2026-11-10, came out with no DriverPackCatalog.xml). makecab.exe is Windows only.
$makecab = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\makecab.exe' }
if ($makecab -and (Test-Path $makecab)) {
    $cabDir = Join-Path ([IO.Path]::GetTempPath()) ("cab-" + [guid]::NewGuid())
    $srcDir = Join-Path $cabDir 'src'
    $dlDir = Join-Path $cabDir 'dl'   # only the download in it, as in the vendor cache folder
    New-Item -ItemType Directory -Path $srcDir, $dlDir | Out-Null
    try {
        function New-TestCab([string]$Source, [string]$Cab) { & $makecab $Source $Cab | Out-Null; if ($LASTEXITCODE) { throw "makecab exited $LASTEXITCODE" } }
        $src = Join-Path $srcDir 'catalog.bin'
        [IO.File]::WriteAllBytes($src, [Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes('<?xml version="1.0" encoding="utf-16"?><DriverPackManifest version="9"/>'))
        $dl = Join-Path $dlDir 'DriverPackCatalog.cab'
        New-TestCab $src $dl
        $out = Join-Path $dlDir 'DriverPackCatalog.xml'
        Resolve-CatalogDownload -Download $dl -Xml $out -Maker Dell
        Assert-Equal "$(([xml](Get-Content -Raw $out)).DocumentElement.version) $(Test-Path $dl)" '9 False' 'catalog cab: UTF-16 XML under another name is found, cab removed'

        Remove-Item $out -Force
        $inner = Join-Path $srcDir 'inner.cab'
        New-TestCab $src $inner
        New-TestCab $inner $dl
        Resolve-CatalogDownload -Download $dl -Xml $out -Maker Dell
        Assert-Equal (Test-Path $out) $true 'catalog cab: XML in a cab inside the cab is found'

        Remove-Item $out -Force
        $junk = Join-Path $srcDir 'readme.bin'
        [IO.File]::WriteAllBytes($junk, [byte[]](1, 2, 3, 4))
        New-TestCab $junk $dl
        $msg = $null
        try { Resolve-CatalogDownload -Download $dl -Xml $out -Maker Dell } catch { $msg = $_.Exception.Message }
        # makecab stores a single file under the cab's own name, so only the kind and size are checked.
        Assert-Equal ("$msg" -replace 'it held \S+ \(', 'it held <file> (') "The Dell catalog (Cab) gave no catalog XML; it held <file> (Unknown, 4 bytes). The download was kept as $dl." 'catalog cab: no XML lists what it held'
        Assert-Equal (Test-Path $dl) $true 'catalog cab: no XML keeps the download'
    } finally { Remove-Item $cabDir -Recurse -Force -ErrorAction SilentlyContinue }
} else { Write-Host 'SKIP catalog cab tests: no makecab.exe' }

# Seamless downloads (Patrick, 2026-11-11): the console runs Get-DriverPacks.ps1 hidden and shows its progress.
Assert-Equal (Get-BitsPercent -Transferred 512 -Total 1024) 50 'bits: percent from bytes'
Assert-Equal (Get-BitsPercent -Transferred 0 -Total ([uint64]::MaxValue)) -1 'bits: unknown size is -1'
Assert-Equal (Get-BitsPercent -Transferred 5 -Total 0) -1 'bits: no size yet is -1'
Assert-Equal (Format-DriverPackName ([pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T570' })) 'Lenovo ThinkPad T570' 'name: maker and model'
Assert-Equal (Format-DriverPackName ([pscustomobject]@{ Maker = 'HP'; Model = 'HP EliteBook 840 G9' })) 'HP EliteBook 840 G9' 'name: HP not twice'
$dl = Get-Content -Raw (Join-Path $repo 'src/Console/DriverDownloader.ps1')
$start = $dl.Substring($dl.IndexOf('function Start-DriverPackDownload'))
if ($start.IndexOf("`nfunction ", 10) -gt 0) { $start = $start.Substring(0, $start.IndexOf("`nfunction ", 10)) }
Assert-Equal ($start -match "Start-ConsoleJob ") $true 'download: the worker runs as a console job (always hidden)'
Assert-Equal ($start -notmatch "-NoExit") $true 'download: no window left open'
Assert-Equal ($start -match 'Show-BuildProgress ' -and $start -match '-RemoveWhenDoneSeconds 5 -NoWindow') $true 'download: no Progress window, done 5 s after it worked'
Assert-Equal ($start -match '-OnUpdate \{ param\(\$job\) Update-DriverDownloadRows \}') $true 'download: each read updates the library rows'

# Patrick 2026-11-27: the download shows in the driver library, its row right away with "downloading" in front.
if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
    Write-Host 'SKIP driver library download rows: the console runs on Windows' -ForegroundColor Yellow
} else {
    . (Join-Path $repo 'src/Console/DriverDownloader.ps1')
    . (Join-Path $repo 'src/Console/RowProgress.ps1')   # the row status and the right-click menu are shared
    function Remove-ProgressJob { param($Ctx) $script:removedJob = $Ctx }
    $script:removedJob = $null
    $step = { param($state, $pct, $status, $detail, [bool]$busy) [pscustomobject]@{ State = $state; Percent = $pct; Status = $status; Detail = $detail; Indeterminate = $busy } }
    $running = [pscustomobject]@{ SummaryState = 'muted'; Finished = $false; Summary = '' }
    $st = Get-DriverDownloadStatus -Step (& $step 'running' 40 '40%, under 1 min left' 'Downloading 812 MB' $false) -Job $running
    Assert-Equal "$($st.Text)|$($st.Percent)|$($st.Busy)|$($st.Failed)" 'Downloading 40%, under 1 min left|40|True|False' 'row status: downloading with percent and time left'
    $st = Get-DriverDownloadStatus -Step (& $step 'running' 0 '' 'Checking the file (hash and vendor signature)' $true) -Job $running
    Assert-Equal "$($st.Text)|$($st.Indeterminate)" 'Checking the file|True' 'row status: checking, busy bar'
    $st = Get-DriverDownloadStatus -Step (& $step 'running' 0 '' 'Extracting the drivers' $true) -Job $running
    Assert-Equal $st.Text 'Extracting the drivers' 'row status: extracting'
    $st = Get-DriverDownloadStatus -Step $null -Job $running
    Assert-Equal "$($st.Text)|$($st.Busy)" 'Starting the download|True' 'row status: before the first read'
    Assert-Equal (Get-DriverDownloadStatus -Step (& $step 'done' 100 'Complete' '512 drivers in Drivers\Lenovo\T14' $false) -Job $running) $null 'row status: done, the row shows its drivers'
    $st = Get-DriverDownloadStatus -Step (& $step 'failed' 0 'Failed' 'HTTP 403 from download.lenovo.com' $false) -Job ([pscustomobject]@{ SummaryState = 'error'; Finished = $true; Summary = 'x' })
    Assert-Equal "$($st.Text)|$($st.Failed)|$($st.Busy)" 'Download failed: HTTP 403 from download.lenovo.com|True|False' 'row status: failed with its one-line reason'
    $st = Get-DriverDownloadStatus -Step (& $step 'running' 40 '40%' 'Downloading' $false) -Job ([pscustomobject]@{ SummaryState = 'error'; Finished = $true; Summary = 'stopped' })
    Assert-Equal "$($st.Text)|$($st.Failed)" 'Download failed: it stopped before the end|True' 'row status: the worker died mid-download'
    $st = Get-DriverDownloadStatus -Step (& $step 'running' 40 '40%' 'Downloading' $false) -Job ([pscustomobject]@{ SummaryState = 'muted'; Finished = $true; Summary = '' })
    Assert-Equal "$($st.Text)|$($st.Failed)" 'Download failed|True' 'row status: the job ended with the pack not in the library'
    $st = Get-DriverDownloadStatus -Step (& $step 'pending' 0 '' '' $false) -Job $running
    Assert-Equal "$($st.Text)|$($st.Indeterminate)" 'Waiting to download|False' 'row status: waiting for the packs before it'

    $pack = [pscustomobject]@{ Maker = 'Lenovo'; Model = 'ThinkPad T14 Gen 6'; Skus = @(); MachineTypes = @('21QC', '21QD'); SizeMB = 900 }
    $r = New-Object ImagingTool.DriverRow; $r.Maker = 'Lenovo'; $r.Model = 'ThinkPad T14 Gen 6 old name'; $r.MachineType = '21QD'
    Assert-Equal (Test-DriverRowForPack -Row $r -Pack $pack) $true 'row match: a shared machine type'
    $r.MachineType = '21QE'
    Assert-Equal (Test-DriverRowForPack -Row $r -Pack $pack) $false 'row match: another model'

    # A new model: a row on top at once, its Status the download; it goes when the download ends (the reload adds
    # the real row). A re-download overlays the existing row and gives its Status back.
    $script:drivers = New-Object 'Collections.ObjectModel.ObservableCollection[ImagingTool.DriverRow]'
    $vm = New-Object ImagingTool.DriverRow; $vm.Maker = 'Microsoft Corporation'; $vm.Model = 'Virtual Machine'; $vm.Status = 'Inbox drivers only'
    $script:drivers.Add($vm)
    $script:WindowlessJobs = New-Object Collections.ArrayList
    $jobRows = New-Object Collections.ArrayList
    $job = @{ Packs = @($pack); Rows = $jobRows; View = $running; Dismissed = @{} }
    [void]$script:WindowlessJobs.Add($job)
    Update-DriverDownloadRows
    $top = $script:drivers[0]
    Assert-Equal "$($script:drivers.Count)|$($top.Model)|$($top.MachineType)|$($top.IsDownloadEntry)|$($top.Busy)" '2|ThinkPad T14 Gen 6|21QC, 21QD|True|True' 'library: the downloading model shows at once, on top'
    [void]$jobRows.Add((& $step 'running' 40 '40%, under 1 min left' 'Downloading 900 MB' $false))
    Update-DriverDownloadRows
    Assert-Equal "$($script:drivers.Count)|$($script:drivers[0].Status)|$($script:drivers[0].Percent)" '2|Downloading 40%, under 1 min left|40' 'library: the row shows the percent, no second row'
    Assert-Equal "$(Clear-RowJobMessage -Grid 'drivers' -Row $script:drivers[0])|$($script:drivers.Count)" '0|2' 'library: Clear the message leaves a running download alone'
    Assert-Equal @(Get-RowJobsOn -Grid 'drivers' -Row $script:drivers[0]).Count 1 'library: the right-click menu sees the download (Open the log)'
    $jobRows[0] = (& $step 'done' 100 'Complete' '' $false)
    Update-DriverDownloadRows
    Assert-Equal "$($script:drivers.Count)|$($script:drivers[0].Model)" '1|Virtual Machine' 'library: the download row goes when it worked (the reload shows the real row)'

    $vmPack = [pscustomobject]@{ Maker = 'Microsoft Corporation'; Model = 'Virtual Machine'; Skus = @(); MachineTypes = @() }
    $job2 = @{ Packs = @($vmPack); Rows = (New-Object Collections.ArrayList); View = $running; Dismissed = @{} }
    [void]$job2.Rows.Add((& $step 'running' 10 '10%' 'Downloading' $false))
    [void]$script:WindowlessJobs.Add($job2)
    Update-DriverDownloadRows
    Assert-Equal "$($script:drivers.Count)|$($vm.Status)|$($vm.LibraryStatus)" '1|Downloading 10%|Inbox drivers only' 'library: a re-download shows on the model''s own row'
    $job2.Rows[0] = (& $step 'failed' 0 'Failed' 'hash check failed' $false)
    $job2.View = [pscustomobject]@{ SummaryState = 'error'; Finished = $true; Summary = 'x' }
    Update-DriverDownloadRows
    Assert-Equal "$($vm.Status)|$($vm.Failed)|$($vm.Busy)" 'Download failed: hash check failed|True|False' 'library: a failed download stays on its row with the reason'
    Assert-Equal (Clear-RowJobMessage -Grid 'drivers' -Row $vm) 1 'library: Clear the message clears the failed download'
    Assert-Equal "$($script:drivers.Count)|$($vm.Status)|$($vm.Failed)|$($script:removedJob -eq $job2)" '1|Inbox drivers only|False|True' 'library: the row gets its own Status back, the job is let go'
    Assert-Equal @(Get-RowJobsOn -Grid 'drivers' -Row $vm).Count 0 'library: a plain row has no download (Remove row removes the entry as usual)'
    $consoleSrc = (Get-ConsoleCode)
    Assert-Equal ($consoleSrc -match 'Save-DriverCatalog [^\n]*-not \$_\.IsDownloadEntry') $true 'library: Save leaves out rows that only show a download'
    Assert-Equal ($consoleSrc -match 'Update-DriverDownloadRows\s+\$script:rowsDrivers = \$script:drivers\s+Set-ListFilter -Grid \$ui\.GridDrivers') $true 'library: a reload keeps showing the downloads'
    Assert-Equal ($consoleSrc -match 'Add-RowJobMenu -DataGrid \$ui\.GridDrivers -Grid ''drivers''') $true 'library: the same right-click menu as the Images and Computers tabs'
}
$gdp = Get-Content -Raw (Join-Path $repo 'src/Get-DriverPacks.ps1')
Assert-Equal ($gdp -match 'Install-VendorDriverPack .*-OnStage \$onStage') $true 'download: each pack reports its stage'

$bs = Import-Module (Join-Path $repo 'src/BuildSteps.psm1') -Force -PassThru
$pf = Join-Path ([IO.Path]::GetTempPath()) ("dlprogress-" + [guid]::NewGuid() + '.json')
try {
    Start-BuildProgress -Path $pf -Title 'Downloading 2 driver packs' -Steps @(@('pack1', 'Dell Latitude 5531'), @('pack2', 'Lenovo ThinkPad T570'))
    Start-BuildStep 'pack1'; Set-BuildStepProgress 'pack1' -Percent 40 -Detail 'Downloading 1650 MB'
    Complete-BuildStep 'pack1' -State failed -Detail 'hash check failed'
    Start-BuildStep 'pack2'; Complete-BuildStep 'pack2' -Detail '105 drivers in Drivers\Lenovo\ThinkPad T570'
    Stop-BuildProgress -Message '1 of 2 packs failed, see the rows below.'
    $v = Get-BuildStepView -Data (Read-BuildProgress -Path $pf)
    Assert-Equal (($v.Rows | ForEach-Object { "$($_.Status)|$($_.Percent)" }) -join ',') 'Failed|40,Complete|100' 'progress: a failed pack keeps its bar, the next one completes'
    Assert-Equal "$($v.Failed) $($v.Summary)" 'True Failed: 1 of 2 packs failed, see the rows below.' 'progress: the summary says how many failed'
} finally { Remove-Item $pf -Force -ErrorAction SilentlyContinue }

# No Windows 10/11 choice (Patrick, 2026-11-11): the Windows 11 pack, or Windows 10 for a model without one.
$anyXml = Join-Path ([IO.Path]::GetTempPath()) ("lenovo-any-" + [guid]::NewGuid() + '.xml')
try {
    Set-Content -Path $anyXml -Encoding utf8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<ModelList>
  <Model name="ThinkPad T570 (Type 20H9, 20HA)">
    <Types><Type>20H9</Type><Type>20HA</Type></Types>
    <SCCM os="win10" version="20H2" date="2020-12-08">https://download.lenovo.com/pccbbs/mobiles/tp_t570_w1020h2.exe</SCCM>
  </Model>
  <Model name="ThinkPad T14 Gen 4 (Type 21HD, 21HE)">
    <Types><Type>21HD</Type></Types>
    <SCCM os="win10" version="22H2" date="2026-05-01">https://download.lenovo.com/pccbbs/mobiles/t14_w1022h2.exe</SCCM>
    <SCCM os="win11" version="24H2" date="2026-04-02">https://download.lenovo.com/pccbbs/mobiles/t14_w1124h2.exe</SCCM>
  </Model>
</ModelList>
'@
    $any = @(Get-VendorDriverPacks -Maker Lenovo -CatalogPath $anyXml)
    Assert-Equal (($any | ForEach-Object { "$($_.Model)=$($_.Os)" }) -join ',') 'ThinkPad T14 Gen 4=Windows 11,ThinkPad T570=Windows 10' 'any windows: 11 when there is one, else 10'
    $r = Find-VendorDriverPackOnline -Query 'lenovo t570' -CatalogPaths @{ Lenovo = $anyXml }
    Assert-Equal ((Format-VendorDriverPack @($r.Packs)[0]) -like 'Lenovo ThinkPad T570 - Windows 10 20H2*') $true 'find online: an older model gets its Windows 10 pack, and says so'
} finally { Remove-Item $anyXml -Force -ErrorAction SilentlyContinue }

# Missing driver files downloaded by the console itself: each pack at most once a day, so a failed one is not
# downloaded again on every refresh; the record is kept in a small file.
$autoState = [IO.Path]::Combine([IO.Path]::GetTempPath(), "auto-dl-$([guid]::NewGuid().ToString('N'))", 'auto-driver-downloads.json')
try {
    $a = [pscustomobject]@{ Model = 'A'; Url = 'https://example.test/a.exe' }
    $b = [pscustomobject]@{ Model = 'B'; Url = 'https://example.test/b.exe' }
    $t0 = [datetime]'2026-12-05T10:00:00'
    Assert-Equal (@(Select-AutoDownloadPacks -Packs @($a) -StatePath $autoState -Now $t0).Model -join ',') 'A' 'auto download: a missing pack is downloaded'
    Assert-Equal (@(Select-AutoDownloadPacks -Packs @($a, $b) -StatePath $autoState -Now $t0.AddHours(2)).Model -join ',') 'B' 'auto download: not the same pack again the same day'
    Assert-Equal (@(Select-AutoDownloadPacks -Packs @($a, $b) -StatePath $autoState -Now $t0.AddHours(25)).Model -join ',') 'A' 'auto download: tried again the next day'
    Assert-Equal @(Select-AutoDownloadPacks -Packs @() -StatePath $autoState -Now $t0).Count 0 'auto download: nothing missing, nothing to do'
    $c = [pscustomobject]@{ Model = 'C'; Url = 'https://example.test/c.exe' }
    $d = [pscustomobject]@{ Model = 'D'; Url = 'https://example.test/d.exe' }
    $stuck = [Collections.ArrayList]@($c, $d)
    Assert-Equal (@(Select-AutoDownloadPacks -Packs @(, $stuck) -StatePath $autoState -Now $t0).Model -join ',') 'C,D' 'auto download: a list passed as one item becomes one download per pack'
    $jobFile = [IO.Path]::Combine([IO.Path]::GetDirectoryName($autoState), 'job.json')
    Save-JsonFile -Path $jobFile -InputObject @($c, $d) -Depth 4
    $job = @(Read-DriverPackJob -Path $jobFile)
    Assert-Equal "$($job.Count)|$($job[0].Model)|$($job[1].Url -is [string])" '2|C|True' 'download job: two packs read back as two (PS 5.1 ConvertFrom-Json)'
    Set-Content -LiteralPath $autoState -Value 'not json'
    Assert-Equal (@(Select-AutoDownloadPacks -Packs @($a) -StatePath $autoState -Now $t0).Model -join ',') 'A' 'auto download: an unreadable record starts over'
} finally { Remove-Item ([IO.Path]::GetDirectoryName($autoState)) -Recurse -Force -ErrorAction SilentlyContinue }

# A vendor's WinPE link that moved, or no internet: the pack already in the cache is used; with none, the message
# names the pack and why (2026-12-15 list, item 10).
$peCache = Join-Path ([IO.Path]::GetTempPath()) "PeCache-$([guid]::NewGuid().ToString('N'))"
try {
    & (Get-Module DriverPacks) { function script:Install-WinPEPackToCache { throw 'HTTP 404' } }
    $pePack = [pscustomobject]@{ Version = 'A12'; Url = 'https://example.invalid/x.cab' }
    $peArgs = @{ Pack = $pePack; Maker = 'Dell'; Destination = (Join-Path $peCache 'WinPE/Dell-WinPE11-A12'); Source = 'Dell WinPE 11 driver pack A12'; CacheDir = $peCache; Prefix = 'Dell-WinPE'; Why = 'the Dell catalog could not be read' }
    Assert-Throws { Install-WinPEPackOrCached @peArgs } '*A12 could not be downloaded (HTTP 404); the Dell catalog could not be read. No earlier Dell WinPE pack*' 'WinPE pack: no download and nothing cached says why'
    $old = New-Item -ItemType Directory -Path (Join-Path $peCache 'WinPE/Dell-WinPE11-A11') -Force
    Set-Content -LiteralPath (Join-Path $old.FullName 'pack.json') -Value '{}'
    $got = Install-WinPEPackOrCached @peArgs 3>$null
    Assert-Equal "$($got.Path)|$($got.Version)" "$($old.FullName)|11-A11" 'WinPE pack: a failed download uses the pack already in the cache'
} finally {
    Import-Module (Join-Path $repo 'src/Console/DriverPacks.psm1') -Force
    Remove-Item -LiteralPath $peCache -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests 'All tests passed'
