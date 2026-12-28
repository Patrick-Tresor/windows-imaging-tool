# Windows from Microsoft at deploy, with no golden image: src/MicrosoftImage.psm1 (Microsoft's catalog, the file for
# an edition and language, the download with resume and hash check) and how templates and the deploy use it.
# Run: pwsh -File tests/MicrosoftImage.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/MicrosoftImage.psm1') -Force
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force

$sampleText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures/windows-catalog-sample.xml'))

# --- The catalog (a cut of Microsoft's real 25H2 products.xml) ---
$entries = @(ConvertFrom-WindowsCatalog -XmlText $sampleText)
Assert-Equal $entries.Count 17 'every install file and edition row is read'
$pro = $entries | Where-Object { $_.Edition -eq 'Professional' -and $_.LanguageCode -eq 'fr-ca' -and $_.Architecture -eq 'x64' } | Select-Object -First 1
Assert-Equal $pro.Build ([version]'0.0.26200.6584') 'build read from the file name'
Assert-Equal ($pro.Size -gt 4GB) $true 'size read'
Assert-Equal $pro.Sha256.Length 64 'SHA-256 read (lower case hex)'
Assert-Equal ($pro.Url -like 'http://dl.delivery.mp.microsoft.com/*') $true 'download URL read'
# The update service's file nests the list deeper (MCT/Catalogs/Catalog/PublishedMedia).
$nested = $sampleText -replace '<PublishedMedia', '<MCT><Catalogs><Catalog><PublishedMedia' -replace '</PublishedMedia>', '</PublishedMedia></Catalog></Catalogs></MCT>'
Assert-Equal @(ConvertFrom-WindowsCatalog -XmlText $nested).Count 17 'the Media Creation Tool layout is read too'

# --- Which file ---
$pick = Select-WindowsCatalogFile -Entries $entries -Edition Professional -Language fr-CA
Assert-Equal ($pick.File.FileName -like '*CLIENTCONSUMER_RET_x64FRE_fr-ca.esd') $true 'Pro fr-CA: the consumer x64 French Canadian file'
Assert-Equal $pick.Fallback $false 'fr-CA is in the catalog'
$ent = Select-WindowsCatalogFile -Entries $entries -Edition Enterprise -Language en-us
Assert-Equal ($ent.File.FileName -like '*CLIENTBUSINESS_VOL_x64FRE_en-us.esd') $true 'Enterprise: the business (volume) file'
$other = Select-WindowsCatalogFile -Entries $entries -Edition Education -Language de-de
Assert-Equal $other.Language 'en-us' 'a language Microsoft has not got falls back to en-us'
Assert-Equal $other.Fallback $true 'and says so'
Assert-Equal (Select-WindowsCatalogFile -Entries $entries -Edition CoreCountrySpecific -Language zh-cn) $null 'China-only media is never taken'
Assert-Equal (Select-WindowsCatalogFile -Entries $entries -Edition Professional -Language fr-ca -Architecture arm64).File.Architecture 'arm64' 'architecture filter'
$newer = $pro.PSObject.Copy(); $newer.Build = [version]'0.0.26300.100'; $newer.FileName = '26300.100.x_CLIENTCONSUMER_RET_x64FRE_fr-ca.esd'
Assert-Equal (Select-WindowsCatalogFile -Entries (@($entries) + $newer) -Edition Professional -Language fr-ca).File.FileName $newer.FileName 'the newest build wins'
$noHash = $pro.PSObject.Copy(); $noHash.Sha256 = ''; $noHash.Sha1 = ''
Assert-Equal (Select-WindowsCatalogFile -Entries @($noHash) -Edition Professional -Language fr-ca) $null 'a file without a hash is never taken'

# --- Live, then saved copies ---
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("msimage-" + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($tmp)
try {
    $save = [IO.Path]::Combine($tmp, 'boot', 'windows-catalog.xml')
    $live = Get-WindowsCatalog -Live { $sampleText } -Fallback { throw 'not used' } -SaveTo $save
    Assert-Equal $live.Source "Microsoft's update service" 'live catalog first'
    Assert-Equal ([IO.File]::Exists($save)) $true 'saved for WinPE'
    $fb = Get-WindowsCatalog -Live { throw 'no route' } -Fallback { $sampleText }
    Assert-Equal $fb.Source 'the Microsoft Download Center' 'Download Center when the update service fails'
    Assert-Equal (@($fb.Problems)[0] -like '*no route*') $true 'the failure is kept for the log'
    $old = [IO.Path]::Combine($tmp, 'old.xml'); [IO.File]::WriteAllText($old, $sampleText); [IO.File]::SetLastWriteTimeUtc($old, [datetime]'2020-01-01')
    $cached = Get-WindowsCatalog -Live { throw 'a' } -Fallback { throw 'b' } -CachePaths @($old, $save, (Join-Path $tmp 'missing.xml'))
    Assert-Equal ($cached.Source -like "$save*") $true 'offline: the newest saved copy'
    $copy = [IO.Path]::Combine($tmp, 'stick', 'windows-catalog.xml')
    $null = Get-WindowsCatalog -NoLive -CachePaths @($old) -SaveTo $copy
    Assert-Equal ([IO.File]::Exists($copy)) $true 'a saved copy is copied on (media build)'
    Assert-Throws { Get-WindowsCatalog -Live { throw 'a' } -Fallback { throw 'b' } } '*No Windows catalog*' 'nothing at all: a clear error'
    Assert-Throws { Get-WindowsCatalog -Live { '<PublishedMedia><Files/></PublishedMedia>' } -Fallback { throw 'b' } } '*lists no install files*' 'an empty catalog is not used'

    # --- Templates ---
    [void][IO.Directory]::CreateDirectory((Join-Path $tmp 'Templates'))
    Assert-Equal (Test-MicrosoftTemplates -ContentRoot $tmp) $false 'no template uses it'
    $a = Read-AnswerFile -Path (Join-Path $repo 'config/templates/Default.xml')
    Assert-Equal $a.ImageSource 'Library' 'an existing template keeps its image'
    $a.ImageSource = 'Microsoft'; $a.ImageEdition = 'Education'; $a.ImageFile = ''
    $path = Join-Path $tmp 'Templates/FromMicrosoft.xml'
    Export-AnswerFile -Answer $a -Path $path
    Assert-Equal (Test-MicrosoftTemplates -ContentRoot $tmp) $true 'found by the media build'
    $back = Read-AnswerFile -Path $path
    Assert-Equal "$($back.ImageSource)|$($back.ImageEdition)" 'Microsoft|Education' 'source and edition saved and read back'
    Assert-Equal @(Test-AnswerFile $back).Count 0 'valid with no image file'
    $back.ImageEdition = 'Ultimate'
    Assert-Equal ((@(Test-AnswerFile $back) -join ' ') -like '*image/edition*') $true 'an unknown edition is refused'
    $back.ImageEdition = 'Professional'; $back.ImageVersion = '20261022-1530'
    Assert-Equal ((@(Test-AnswerFile $back) -join ' ') -like '*image/version*') $true 'no version with Windows from Microsoft'
    Assert-Equal (Get-MicrosoftImageLanguage ([pscustomobject]@{ UILanguage = 'fr-CA' })) 'fr-ca' 'language from the template'
    Assert-Equal (Get-MicrosoftImageLanguage ([pscustomobject]@{ UILanguage = '' })) 'en-us' 'no language set: en-us'

    # --- Download: resume after a dropped connection, hash check ---
    $bytes = New-Object byte[] (3MB + 123); (New-Object Random 7).NextBytes($bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    $port = Get-Random -Minimum 20000 -Maximum 40000
    $listener = New-Object Net.HttpListener; $listener.Prefixes.Add("http://127.0.0.1:$port/"); $listener.Start()
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($l, $data)
        $served = 0
        while ($l.IsListening) {
            try { $c = $l.GetContext() } catch { break }
            $from = 0
            if ($c.Request.Headers['Range'] -match 'bytes=(\d+)-(\d*)') { $from = [int]$Matches[1]; $to = if ($Matches[2]) { [int]$Matches[2] } else { $data.Length - 1 }; $c.Response.StatusCode = 206 }
            else { $to = $data.Length - 1 }
            $served++
            # The first full download drops halfway.
            $len = $to - $from + 1
            if ($served -eq 1 -and $len -gt 1) { $len = [int]($len / 2) }
            $c.Response.ContentLength64 = $to - $from + 1
            try { $c.Response.OutputStream.Write($data, $from, $len); $c.Response.OutputStream.Close() } catch { }
            try { $c.Response.Abort() } catch { }
        }
    }).AddArgument($listener).AddArgument($bytes)
    $handle = $ps.BeginInvoke()
    try {
        $file = [pscustomobject]@{ FileName = 'win.esd'; Size = [int64]$bytes.Length; Sha256 = $hash; Sha1 = ''; Url = "http://127.0.0.1:$port/win.esd" }
        $seen = New-Object Collections.Generic.List[int]
        $got = Save-WindowsFile -File $file -Folder (Join-Path $tmp 'dl') -OnProgress { param($p) $seen.Add($p) } -TimeoutSeconds 10
        Assert-Equal ([IO.File]::ReadAllBytes($got).Length) $bytes.Length 'the whole file, after a dropped connection'
        Assert-Equal (Test-WindowsFileHash -Path $got -File $file) $true 'hash checked'
        Assert-Equal ($seen[$seen.Count - 1]) 100 'progress ends at 100'
        $bad = $file.PSObject.Copy(); $bad.Sha256 = '0' * 64; $bad.FileName = 'bad.esd'
        Assert-Throws { Save-WindowsFile -File $bad -Folder (Join-Path $tmp 'dl') -Tries 2 -TimeoutSeconds 10 } '*does not match*' 'a file that does not match the catalog is refused'
        Assert-Equal ([IO.File]::Exists((Join-Path $tmp 'dl/bad.esd'))) $false 'and deleted'
        Assert-Equal (Test-WindowsFileReachable -File $file -TimeoutSeconds 10).Ok $true 'reachable'
        Assert-Equal (Test-WindowsFileReachable -File ([pscustomobject]@{ Url = 'http://127.0.0.1:1/x' }) -TimeoutSeconds 5).Ok $false 'unreachable'
    } finally { $listener.Stop(); $listener.Close(); try { [void]$ps.EndInvoke($handle) } catch { }; $ps.Dispose() }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# --- The deploy ---
$plan = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.Plan.ps1')
$apply = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.Apply.ps1')
$plan2 = $plan.Substring($plan.IndexOf('function Get-DeployPlan'))
Assert-Equal ($plan2.IndexOf('Resolve-MicrosoftImage') -lt $plan2.IndexOf('Resolve-TargetDisk')) $true 'the download is settled while nothing is erased'
Assert-Equal ($plan.Contains('Test-WindowsFileReachable')) $true 'this PC reaching Microsoft is checked before the erase'
Assert-Equal ($apply.IndexOf("Invoke-Native -FilePath 'diskpart.exe'") -lt $apply.IndexOf('Save-MicrosoftImage -Image')) $true 'downloaded onto the new partition, after partitioning'
Assert-Equal ($apply.Contains('Remove-MicrosoftImageDownload')) $true 'the download is not left in Windows'
Assert-Equal ((Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.ps1')).Contains("'MicrosoftImage.psm1'")) $true 'the deploy imports the module'

Complete-Tests
