# Windows straight from Microsoft, with no golden image: a template whose image is "Windows 11 from Microsoft" gets
# the newest Windows 11 install file (.esd) for its edition and language from Microsoft's download servers at deploy.
# The list of those files is the same catalog the Media Creation Tool reads (products.cab, from Microsoft's update
# service). Every file in it has its SHA-256, checked after the download.
# The console saves a copy of the catalog in config\windows-catalog.xml (content root and boot image), so WinPE needs
# no HTTPS to Microsoft: it tries the live catalog first and falls back to that copy. The install file itself comes
# over plain HTTP from Microsoft's download servers (as for Windows Update) and is trusted only after its hash matches.
# PowerShell 5.1 compatible; nothing Windows-only runs at import.

# The Media Creation Tool's catalog query (Windows 11, x64). Microsoft's update service answers with the current
# products.cab and its SHA-256.
$script:CatalogService = 'https://fe3.delivery.mp.microsoft.com/UpdateMetadataService/updates/search/v1/bydeviceinfo'
$script:CatalogQuery = [ordered]@{ Products = 'PN=Windows.Products.Cab.amd64&V=0.0.0.0'; DeviceAttributes = 'DUScan=1;OSVersion=10.0.26100.1' }
# Windows 11 25H2's catalog on the Microsoft Download Center (products.xml, published 2025-09-30), used when the
# update service can't be reached.
$script:CatalogFallback = 'https://download.microsoft.com/download/eb1cc454-1c9a-4c94-adf8-b30c7f3d03d1/products.xml'

# The editions a template can pick, as the catalog and Windows name them (EditionID), with their label.
$script:Editions = [ordered]@{ Professional = 'Pro'; Education = 'Education'; Enterprise = 'Enterprise'; Core = 'Home' }

function Get-MicrosoftEditions {
    # Edition (EditionID) and Label, in the order the template editor lists them.
    foreach ($k in $script:Editions.Keys) { [pscustomobject]@{ Edition = $k; Label = $script:Editions[$k] } }
}

function Get-MicrosoftEditionLabel([string]$Edition) {
    foreach ($k in $script:Editions.Keys) { if ($k -eq $Edition) { return "Windows 11 $($script:Editions[$k])" } }
    "Windows 11 $Edition"
}

function ConvertFrom-WindowsCatalog {
    <#
    .SYNOPSIS
        The install files (.esd) in a Media Creation Tool catalog (products.xml): one row per file and edition.
    .OUTPUTS
        FileName, LanguageCode (lower case), Edition, Architecture, Size, Sha256, Sha1, Url, Build ([version] 0.0.26200.6584).
    #>
    param([Parameter(Mandatory)][string]$XmlText)
    $doc = New-Object Xml.XmlDocument
    $doc.XmlResolver = $null
    $doc.LoadXml($XmlText.TrimStart([char]0xFEFF))
    # The update service's file nests the list in MCT/Catalogs/Catalog/PublishedMedia, the Download Center's does not.
    foreach ($f in @($doc.SelectNodes('//PublishedMedia/Files/File'))) {
        $name = "$($f.SelectSingleNode('FileName').InnerText)".Trim()
        $url = "$($f.SelectSingleNode('FilePath').InnerText)".Trim()
        if ($name -notlike '*.esd' -or $url -notmatch '^https?://') { continue }
        $text = { param($tag) $n = $f.SelectSingleNode($tag); if ($n) { "$($n.InnerText)".Trim() } else { '' } }
        $size = [int64]0; [void][int64]::TryParse((& $text 'Size'), [ref]$size)
        $build = if ($name -match '^(\d{5})\.(\d+)') { [version]"0.0.$($Matches[1]).$($Matches[2])" } else { [version]'0.0.0.0' }
        [pscustomobject]@{
            FileName     = $name
            LanguageCode = (& $text 'LanguageCode').ToLowerInvariant()
            Edition      = & $text 'Edition'
            Architecture = (& $text 'Architecture').ToLowerInvariant()
            Size         = $size
            Sha256       = (& $text 'Sha256').ToLowerInvariant()
            Sha1         = (& $text 'Sha1').ToLowerInvariant()
            Url          = $url
            Build        = $build
        }
    }
}

function Select-WindowsCatalogFile {
    <#
    .SYNOPSIS
        The install file for an edition and language: the newest build, x64, from the regular client media (not the
        N, China or other special files). A language the catalog does not have falls back to en-us (Language says
        which one was taken, Fallback that it was not the one asked for).
    #>
    param([object[]]$Entries, [Parameter(Mandatory)][string]$Edition, [string]$Language = 'en-us', [string]$Architecture = 'x64')
    $usable = @($Entries | Where-Object {
        $_ -and $_.Edition -eq $Edition -and $_.Architecture -eq $Architecture -and $_.FileName -match '_CLIENT(CONSUMER|BUSINESS)_' -and
        ($_.Sha256 -or $_.Sha1) -and $_.Size -gt 0
    })
    $want = "$Language".Trim().ToLowerInvariant()
    foreach ($lang in @($want, 'en-us') | Where-Object { $_ } | Select-Object -Unique) {
        $hit = @($usable | Where-Object LanguageCode -eq $lang | Sort-Object Build -Descending) | Select-Object -First 1
        if ($hit) { return [pscustomobject]@{ File = $hit; Language = $lang; Fallback = $lang -ne $want } }
    }
}

function Read-WebText([string]$Uri, [string]$Method = 'GET', [string]$Body, [int]$TimeoutSeconds = 60) {
    $request = [Net.HttpWebRequest]::Create($Uri)
    $request.Method = $Method
    $request.Timeout = $TimeoutSeconds * 1000
    $request.ReadWriteTimeout = $TimeoutSeconds * 1000
    $request.Accept = '*/*'
    if ($Body) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
        $request.ContentType = 'application/json'
        $s = $request.GetRequestStream(); try { $s.Write($bytes, 0, $bytes.Length) } finally { $s.Dispose() }
    }
    $response = $request.GetResponse()
    try { $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8, $true); try { $reader.ReadToEnd() } finally { $reader.Dispose() } }
    finally { $response.Dispose() }
}

function Save-WebFile([string]$Uri, [string]$Path, [int]$TimeoutSeconds = 60) {
    $request = [Net.HttpWebRequest]::Create($Uri)
    $request.Timeout = $TimeoutSeconds * 1000
    $request.ReadWriteTimeout = $TimeoutSeconds * 1000
    $response = $request.GetResponse()
    try {
        $in = $response.GetResponseStream(); $out = [IO.File]::Create($Path)
        try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
    } finally { $response.Dispose() }
}

function Get-FileSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create(); $s = [IO.File]::OpenRead($Path)
    try { $sha.ComputeHash($s) } finally { $s.Dispose(); $sha.Dispose() }
}

function Get-LiveWindowsCatalog {
    # The current catalog from Microsoft's update service: products.cab, checked against the size and SHA-256 the
    # service gave (over HTTPS), then opened with expand.exe. Throws when any part fails.
    param([string]$WorkFolder = [IO.Path]::GetTempPath())
    Enable-ModernTls
    $answer = Read-WebText -Uri $script:CatalogService -Method POST -Body ($script:CatalogQuery | ConvertTo-Json -Compress) | ConvertFrom-Json
    $loc = @(@($answer) | ForEach-Object { @($_.FileLocations) } | Where-Object { $_ -and $_.FileName -eq 'products.cab' }) | Select-Object -First 1
    if (-not $loc -or -not $loc.Url -or -not $loc.Digest) { throw "Microsoft's update service gave no Windows catalog." }
    $dir = [IO.Path]::Combine($WorkFolder, 'ImagingWindowsCatalog')
    if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir, $true) }
    [void][IO.Directory]::CreateDirectory($dir)
    try {
        $cab = [IO.Path]::Combine($dir, 'products.cab')
        Save-WebFile -Uri $loc.Url -Path $cab
        if ([IO.FileInfo]::new($cab).Length -ne [int64]$loc.Size) { throw 'The Windows catalog download is incomplete.' }
        if ([Convert]::ToBase64String((Get-FileSha256 $cab)) -ne "$($loc.Digest)") { throw 'The Windows catalog does not match the hash Microsoft gave.' }
        $out = & expand.exe $cab -F:* $dir 2>&1
        if ($LASTEXITCODE -ne 0) { throw "expand.exe could not open the Windows catalog ($LASTEXITCODE): $(@($out) -join ' ')" }
        $xml = @([IO.Directory]::GetFiles($dir, '*.xml')) | Select-Object -First 1
        if (-not $xml) { throw 'The Windows catalog holds no products.xml.' }
        [IO.File]::ReadAllText($xml)
    } finally { try { [IO.Directory]::Delete($dir, $true) } catch { Write-Verbose "Left $($dir): $($_.Exception.Message)" } }
}

function Enable-ModernTls {
    # Windows PowerShell 5.1 (and WinPE) may still offer only TLS 1.0 by default.
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { Write-Verbose 'TLS 1.2 already on' }
}

function Get-WindowsCatalog {
    <#
    .SYNOPSIS
        The Windows install file catalog: live from Microsoft (the update service, else the Download Center), else the
        newest saved copy among -CachePaths. With -SaveTo, the catalog used is also saved there (for WinPE, offline).
    .OUTPUTS
        Entries (ConvertFrom-WindowsCatalog rows), Source (where it came from), Problems (why the live ones failed).
    #>
    param([string[]]$CachePaths = @(), [string]$SaveTo, [switch]$NoLive, [scriptblock]$Live = { Get-LiveWindowsCatalog },
        [scriptblock]$Fallback = { Enable-ModernTls; Read-WebText -Uri $script:CatalogFallback -TimeoutSeconds 120 })
    $problems = @()
    $sources = @(if (-not $NoLive) { @{ Name = "Microsoft's update service"; Get = $Live }; @{ Name = 'the Microsoft Download Center'; Get = $Fallback } })
    foreach ($s in $sources) {
        try {
            $text = & $s.Get
            $entries = @(ConvertFrom-WindowsCatalog -XmlText $text)
            if (-not $entries) { throw 'it lists no install files' }
            if ($SaveTo) {
                try { [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($SaveTo)); [IO.File]::WriteAllText($SaveTo, $text, (New-Object Text.UTF8Encoding($false))) }
                catch { $problems += "Could not save the catalog to $($SaveTo): $($_.Exception.Message)" }
            }
            return [pscustomobject]@{ Entries = $entries; Source = $s.Name; Problems = $problems }
        } catch { $problems += "Windows catalog from $($s.Name): $($_.Exception.Message)" }
    }
    $saved = @($CachePaths | Where-Object { $_ -and [IO.File]::Exists($_) } | Sort-Object { [IO.File]::GetLastWriteTimeUtc($_) } -Descending)
    foreach ($p in $saved) {
        try {
            $entries = @(ConvertFrom-WindowsCatalog -XmlText ([IO.File]::ReadAllText($p)))
            if ($entries -and $SaveTo -and [IO.Path]::GetFullPath($SaveTo) -ne [IO.Path]::GetFullPath($p)) {
                try { [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($SaveTo)); [IO.File]::Copy($p, $SaveTo, $true) }
                catch { $problems += "Could not save the catalog to $($SaveTo): $($_.Exception.Message)" }
            }
            if ($entries) { return [pscustomobject]@{ Entries = $entries; Source = "$p (saved $([IO.File]::GetLastWriteTime($p).ToString('yyyy-MM-dd')))"; Problems = $problems } }
        } catch { $problems += "Saved catalog $($p): $($_.Exception.Message)" }
    }
    throw ("No Windows catalog: " + $(if ($problems) { $problems -join ' ' } else { 'none saved and the live one was not tried.' }))
}

function Test-WindowsFileReachable {
    # A one-byte request for the install file: the deploy checks that this PC can download it before the disk is wiped.
    param([Parameter(Mandatory)]$File, [int]$TimeoutSeconds = 30)
    try {
        $request = [Net.HttpWebRequest]::Create($File.Url)
        $request.Timeout = $TimeoutSeconds * 1000
        $request.AddRange([int64]0, [int64]0)
        $response = $request.GetResponse()
        try { [pscustomobject]@{ Ok = $true; Problem = '' } } finally { $response.Dispose() }
    } catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        [pscustomobject]@{ Ok = $false; Problem = $e.Message }
    }
}

function Test-WindowsFileHash {
    # The downloaded file against the catalog's SHA-256 (else SHA-1).
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$File)
    if ($File.Sha256) { $algorithm = [Security.Cryptography.SHA256]::Create(); $want = $File.Sha256 }
    else { $algorithm = [Security.Cryptography.SHA1]::Create(); $want = $File.Sha1 }
    $s = [IO.File]::OpenRead($Path)
    try { $got = ([BitConverter]::ToString($algorithm.ComputeHash($s)) -replace '-', '').ToLowerInvariant() } finally { $s.Dispose(); $algorithm.Dispose() }
    $got -eq $want
}

function Save-WindowsFile {
    <#
    .SYNOPSIS
        Downloads an install file into -Folder, picking up where a dropped connection stopped (up to -Tries), then
        checks its hash. Returns the file's path. -OnProgress gets the percent (0-100) every few seconds.
    #>
    param([Parameter(Mandatory)]$File, [Parameter(Mandatory)][string]$Folder, [int]$Tries = 6, [scriptblock]$OnProgress,
        [int]$TimeoutSeconds = 60)
    [void][IO.Directory]::CreateDirectory($Folder)
    $path = [IO.Path]::Combine($Folder, $File.FileName)
    $total = [int64]$File.Size
    $buffer = New-Object byte[] (4MB)
    $lastReport = [DateTime]::MinValue
    for ($try = 1; ; $try++) {
        $have = if ([IO.File]::Exists($path)) { [IO.FileInfo]::new($path).Length } else { [int64]0 }
        if ($have -gt $total) { [IO.File]::Delete($path); $have = 0 }
        if ($have -lt $total) {
            try {
                $request = [Net.HttpWebRequest]::Create($File.Url)
                $request.Timeout = $TimeoutSeconds * 1000
                $request.ReadWriteTimeout = $TimeoutSeconds * 1000
                if ($have -gt 0) { $request.AddRange($have) }
                $response = $request.GetResponse()
                try {
                    # A server that ignored the range sends the whole file again: start over.
                    $mode = if ($have -gt 0 -and [int]$response.StatusCode -eq 206) { 'Append' } else { $have = 0; 'Create' }
                    $in = $response.GetResponseStream()
                    $out = New-Object IO.FileStream($path, $mode, 'Write', 'None', 1MB)
                    try {
                        while (($n = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $out.Write($buffer, 0, $n); $have += $n
                            if ($OnProgress -and ([DateTime]::UtcNow - $lastReport).TotalSeconds -ge 3) {
                                $lastReport = [DateTime]::UtcNow
                                & $OnProgress ([int][math]::Floor(100 * $have / [math]::Max($total, 1)))
                            }
                        }
                    } finally { $out.Dispose(); $in.Dispose() }
                } finally { $response.Dispose() }
            } catch {
                if ($try -ge $Tries) { throw "Downloading $($File.FileName) from Microsoft failed $Tries times: $($_.Exception.Message)" }
                Start-Sleep -Seconds ([math]::Min(5 * $try, 30))
                continue
            }
        }
        $have = if ([IO.File]::Exists($path)) { [IO.FileInfo]::new($path).Length } else { [int64]0 }
        if ($have -lt $total) {
            if ($try -ge $Tries) { throw "Downloading $($File.FileName) from Microsoft stopped at $have of $total bytes, $Tries times." }
            continue
        }
        if ($OnProgress) { & $OnProgress 100 }
        if (Test-WindowsFileHash -Path $path -File $File) { return $path }
        [IO.File]::Delete($path)
        if ($try -ge $Tries) { throw "$($File.FileName) from Microsoft does not match the catalog's hash, $Tries times." }
    }
}

function Find-WindowsEditionIndex {
    # The index of an edition (EditionID: Professional, Education...) in an install file. Microsoft's files also hold
    # setup and WinPE images, and an edition's index differs between files, so it is looked up by name every time.
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Edition)
    foreach ($i in @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)) {
        $detail = Get-WindowsImage -ImagePath $ImagePath -Index $i.ImageIndex -ErrorAction Stop
        if ("$($detail.EditionId)" -eq $Edition) { return [int]$i.ImageIndex }
    }
    throw "$([IO.Path]::GetFileName($ImagePath)) has no $(Get-MicrosoftEditionLabel $Edition) edition."
}

function Test-MicrosoftTemplates {
    # $true when a template in <ContentRoot>\Templates takes Windows from Microsoft (<image source="Microsoft">).
    param([Parameter(Mandatory)][string]$ContentRoot)
    $dir = [IO.Path]::Combine($ContentRoot, 'Templates')
    if (-not [IO.Directory]::Exists($dir)) { return $false }
    foreach ($f in [IO.Directory]::GetFiles($dir, '*.xml')) {
        try { if ([IO.File]::ReadAllText($f) -match '<image\s[^>]*source\s*=\s*"Microsoft"') { return $true } } catch { Write-Verbose "Skipped $($f): $($_.Exception.Message)" }
    }
    $false
}

function Get-MicrosoftImageLanguage($Answer) {
    # Windows comes in the template's system language (fr-CA -> fr-ca); none set: English (United States).
    $lang = "$($Answer.UILanguage)".Trim()
    if ($lang) { $lang.ToLowerInvariant() } else { 'en-us' }
}

Export-ModuleMember -Function Get-MicrosoftEditions, Get-MicrosoftEditionLabel, ConvertFrom-WindowsCatalog, Select-WindowsCatalogFile,
    Get-LiveWindowsCatalog, Get-WindowsCatalog, Test-WindowsFileReachable, Test-WindowsFileHash, Save-WindowsFile, Find-WindowsEditionIndex,
    Get-MicrosoftImageLanguage, Test-MicrosoftTemplates
