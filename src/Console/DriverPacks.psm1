# Driver pack builder: reads the Dell, HP and Lenovo driver pack catalogs, downloads the packs for chosen
# models, extracts them into Drivers\<Maker>\<Model> and registers them in driver-catalog.json.
# The catalog parsers have no Windows dependencies, so they are tested off Windows with sample XML.

Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -DisableNameChecking
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'JsonFile.psm1')
$ErrorActionPreference = 'Stop'   # a failed download or extraction must stop that pack, not carry on

Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployCommon.psm1') -Function ConvertTo-MakerName

$script:VendorCatalogs = @{
    Dell   = @{ Url = 'https://downloads.dell.com/catalog/DriverPackCatalog.cab'; Xml = 'DriverPackCatalog.xml' }
    HP     = @{ Url = 'https://hpia.hpcloud.hp.com/downloads/driverpackcatalog/HPClientDriverPackCatalog.cab'; Xml = 'HPClientDriverPackCatalog.xml' }
    Lenovo = @{ Url = 'https://download.lenovo.com/cdrt/td/catalogv2.xml'; Xml = 'catalogv2.xml' }
}

# The signer a downloaded .exe must carry before it is run to extract itself.
$script:Signers = @{ Dell = 'Dell'; HP = 'HP Inc'; Lenovo = 'Lenovo' }

function Get-DriverPackCacheDir {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME '.cache' }
    Join-ContentPath $base 'ImagingConsole\VendorCatalogs'
}

function Get-OsKey {
    # Normalizes each vendor's OS naming to 'Windows 10' or 'Windows 11'.
    param([string]$Text)
    # Dell osCode "Windows11", HP "Windows 11 64-bit, 23H2", Lenovo "win11".
    if ($Text -match '(?i)win(dows)?\s*(1[01])\b') { "Windows $($Matches[2])" }
}

function New-PackRow {
    param($Maker, $Model, $Os, $Release, $Version, $Released, $Url, $Size, $Hash, $HashType, $Skus, $MachineTypes, $Id)
    [pscustomobject]@{
        Maker        = $Maker
        Model        = $Model
        Os           = $Os
        Release      = "$Release"
        Version      = "$Version"
        Released     = $Released
        Url          = $Url
        SizeMB       = if ($Size) { [Math]::Round([double]$Size / 1MB) } else { $null }
        Hash         = if ($Hash) { "$Hash".Trim().ToUpperInvariant() } else { $null }
        HashType     = if ($Hash) { $HashType } else { $null }
        Skus         = @($Skus | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToUpperInvariant() } | Select-Object -Unique)
        MachineTypes = @($MachineTypes | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToUpperInvariant() } | Select-Object -Unique)
        Id           = $Id
        FileName     = [IO.Path]::GetFileName(([uri]$Url).AbsolutePath)
    }
}

function ConvertTo-Date([string]$Text) {
    # yyyy-MM-dd text: sorts correctly and survives the JSON job file in PowerShell 5.1, unlike a DateTime.
    if ($Text -match '^\d{4}-\d{2}-\d{2}') { $Matches[0] }
}

#region Catalog parsers

function ConvertFrom-DellDriverPackCatalog {
    # DriverPackCatalog.xml: one DriverPackage per pack, listing the systems (brand + model + systemID) it covers.
    param([Parameter(Mandatory)][string]$Path)
    [xml]$x = Get-Content -Raw -Path $Path
    $base = $x.DocumentElement.GetAttribute('baseLocation')
    if (-not $base) { $base = 'downloads.dell.com' }
    foreach ($p in $x.SelectNodes("//*[local-name()='DriverPackage']")) {
        if ($p.GetAttribute('type') -ne 'win') { continue }   # 'winpe' packs are for the boot image, not the OS
        $os = $p.SelectNodes("*[local-name()='SupportedOperatingSystems']/*[local-name()='OperatingSystem']") |
            Where-Object { $_.GetAttribute('osArch') -eq 'x64' } |
            ForEach-Object { Get-OsKey $_.GetAttribute('osCode') } | Where-Object { $_ } | Select-Object -Unique
        if (-not $os) { continue }
        $sha = $p.SelectSingleNode("*[local-name()='Cryptography']/*[local-name()='Hash'][@algorithm='SHA256']")
        $hash, $hashType = if ($sha) { $sha.InnerText, 'SHA256' } else { $p.GetAttribute('hashMD5'), 'MD5' }
        $url = 'https://' + $base.TrimEnd('/') + '/' + $p.GetAttribute('path').TrimStart('/')

        # One row per model: a pack often covers several models (e.g. Latitude 5440 and 5540), each with its own SKUs.
        $models = [ordered]@{}
        foreach ($b in $p.SelectNodes("*[local-name()='SupportedSystems']/*[local-name()='Brand']")) {
            $brand = $b.SelectSingleNode("*[local-name()='Display']").InnerText.Trim()
            foreach ($m in $b.SelectNodes("*[local-name()='Model']")) {
                $display = $m.SelectSingleNode("*[local-name()='Display']")
                $model = if ($display) { $display.InnerText.Trim() } else { "$($m.GetAttribute('name'))".Trim() }
                # Newer entries already name the brand (Display "Latitude 5531" under brand Latitude), which gave
                # "Latitude Latitude 5531": a folder name and model that match no PC.
                $name = if ($brand -and $model -like "$brand *") { $model } else { "$brand $model".Trim() }
                if (-not $models.Contains($name)) { $models[$name] = [Collections.Generic.List[string]]::new() }
                $models[$name].Add($m.GetAttribute('systemID'))
            }
        }
        foreach ($name in $models.Keys) {
            foreach ($o in $os) {
                New-PackRow -Maker Dell -Model $name -Os $o -Release '' -Version $p.GetAttribute('vendorVersion') `
                    -Released (ConvertTo-Date $p.GetAttribute('dateTime')) -Url $url -Size $p.GetAttribute('size') `
                    -Hash $hash -HashType $hashType -Skus $models[$name] -Id $p.GetAttribute('releaseID')
            }
        }
    }
}

function ConvertFrom-DellWinPEDriverPacks {
    # The WinPE driver packs in Dell's DriverPackCatalog.xml (type 'winpe'): storage (Intel RST/VMD), network and
    # other drivers WinPE itself needs. Intel's drivers in them match on the controller, so they work on any maker's PC.
    # Newest WinPE version first (WinPE 11 before 10), then newest release.
    param([Parameter(Mandatory)][string]$Path)
    [xml]$x = Get-Content -Raw -Path $Path
    $base = $x.DocumentElement.GetAttribute('baseLocation')
    if (-not $base) { $base = 'downloads.dell.com' }
    $rows = foreach ($p in $x.SelectNodes("//*[local-name()='DriverPackage']")) {
        if ($p.GetAttribute('type') -ne 'winpe') { continue }
        $file = $p.GetAttribute('path')
        $pe = if ($file -match '(?i)WinPE(\d+(\.\d+)?)') { [double]$Matches[1] } else { 0 }
        $sha = $p.SelectSingleNode("*[local-name()='Cryptography']/*[local-name()='Hash'][@algorithm='SHA256']")
        $hash, $hashType = if ($sha) { $sha.InnerText, 'SHA256' } else { $p.GetAttribute('hashMD5'), 'MD5' }
        $row = New-PackRow -Maker Dell -Model 'WinPE' -Os "WinPE $pe" -Release '' -Version $p.GetAttribute('vendorVersion') `
            -Released (ConvertTo-Date $p.GetAttribute('dateTime')) -Url ('https://' + $base.TrimEnd('/') + '/' + $file.TrimStart('/')) `
            -Size $p.GetAttribute('size') -Hash $hash -HashType $hashType -Id $p.GetAttribute('releaseID')
        $row | Add-Member -NotePropertyName WinPEVersion -NotePropertyValue $pe -PassThru
    }
    @($rows | Sort-Object @{ Expression = 'WinPEVersion'; Descending = $true }, @{ Expression = 'Released'; Descending = $true })
}

# Used when the catalog lists no WinPE pack or can't be read: Dell's WinPE 11 pack A11 (2026-10-14, 34 MB), with
# Intel RST (VMD) 17.11 to 21.0 and Intel VROC storage drivers. It has no hash here, so its Dell signature is checked.
$script:DellWinPEFallback = @{ Url = 'https://downloads.dell.com/FOLDER15124725M/1/WinPE11.0-Drivers-A11-KHF4P.cab'; Version = 'A11'; WinPEVersion = 11 }

# Intel RST/VMD storage drivers: without one of these, WinPE sees no SSD on a PC with VMD on.
$script:VmdDriverNames = 'iaStorVD.inf', 'iaStorAC.inf', 'iaStorAVC.inf', 'iaVROC.inf', 'iaStorE.inf'

function Test-VmdDriverPresent {
    # True when a folder of drivers includes an Intel RST/VMD storage driver.
    param([Parameter(Mandatory)][string]$Folder)
    [bool](Get-ChildItem -Path $Folder -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -in $script:VmdDriverNames } | Select-Object -First 1)
}

function Install-WinPEPackToCache {
    # Downloads a WinPE driver pack once, checks its hash (or the vendor's signature) and extracts it to Destination.
    param([Parameter(Mandatory)]$Pack, [Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$CacheDir)
    if (Test-Path -LiteralPath (Join-Path $Destination 'pack.json')) { return }
    $file = Join-Path $CacheDir "WinPE\$($Pack.FileName)"
    Write-Host "Downloading the $Source$(if ($Pack.SizeMB) { " ($($Pack.SizeMB) MB)" })..."
    Save-WebFile -Url $Pack.Url -Destination $file -DisplayName "$Maker WinPE driver pack"
    if ($Pack.Hash) {
        $actual = (Get-FileHash $file -Algorithm $Pack.HashType).Hash
        if ($actual -ne $Pack.Hash) { Remove-Item -LiteralPath $file -Force; throw "$($Pack.FileName) failed its $($Pack.HashType) check. Deleted it; build again." }
    } else {
        try { Test-VendorSignature -File $file -Maker $Maker } catch { Remove-Item -LiteralPath $file -Force; throw }
    }
    $staging = "$Destination.new"
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    Expand-VendorDriverPack -File $file -Maker $Maker -Destination $staging
    if (-not (Get-ChildItem -Path $staging -Filter *.inf -Recurse -File | Select-Object -First 1)) {
        Remove-Item -LiteralPath $staging -Recurse -Force
        throw "No .inf files in $($Pack.FileName)."
    }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    Move-Item -LiteralPath $staging $Destination
    Remove-Item -LiteralPath $file -Force
    Save-JsonFile -Path (Join-Path $Destination 'pack.json') -Depth 6 -InputObject ([ordered]@{ maker = $Maker; version = $Pack.Version; url = $Pack.Url
        downloaded = (Get-Date).ToString('yyyy-MM-dd HH:mm') })
}

function Install-WinPEPackOrCached {
    # Install-WinPEPackToCache, but when the download fails (a vendor link moved or the internet is down) the newest
    # pack of that maker already in the cache is used, with a warning. With none cached the message says both why
    # the vendor's list was not used and why the download failed.
    param([Parameter(Mandatory)]$Pack, [Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$CacheDir, [Parameter(Mandatory)][string]$Prefix, [string]$Why)
    try {
        Install-WinPEPackToCache -Pack $Pack -Maker $Maker -Destination $Destination -Source $Source -CacheDir $CacheDir
        return [pscustomobject]@{ Path = $Destination; Source = $Source; Version = $Pack.Version }
    } catch {
        $failure = $_.Exception.Message
        $cached = @(Get-ChildItem -LiteralPath ([IO.Path]::Combine($CacheDir, 'WinPE')) -Directory -Filter "$Prefix*" -ErrorAction SilentlyContinue |
            Where-Object { [IO.File]::Exists([IO.Path]::Combine($_.FullName, 'pack.json')) } | Sort-Object LastWriteTime -Descending)
        if (-not $cached) {
            throw "$Source could not be downloaded ($failure)$(if ($Why) { "; $Why" }). No earlier $Maker WinPE pack is in the cache."
        }
        $version = $cached[0].Name.Substring($Prefix.Length).TrimStart('-')
        Write-Warning "$Source could not be downloaded ($failure). Using the $Maker WinPE pack already in the cache ($($cached[0].Name))."
        [pscustomobject]@{ Path = $cached[0].FullName; Source = "$Maker WinPE driver pack $version (cached)"; Version = $version }
    }
}

# HP lists its WinPE 10/11 driver packs (one pack for all HP business models) on this page, newest first.
# The fallback is the newest one known here: version 3.40, 2026-06-22.
$script:HpWinPE = @{
    InfoUrl  = 'https://ftp.ext.hp.com/pub/caps-softpaq/cmit/HP_WinPE_DriverPack.html'
    Fallback = 'https://ftp.ext.hp.com/pub/softpaq/sp173001-173500/sp173204.exe'
}

function ConvertFrom-HpWinPEPage {
    # The newest SoftPaq on HP's WinPE driver pack page (highest sp number), as a pack row; $null when none is linked.
    param([string]$Html)
    $links = @([regex]::Matches("$Html", '(?i)https?://[^"''\s>]+/sp(\d+)\.exe') | ForEach-Object {
        [pscustomobject]@{ Url = ($_.Value -replace '^http://', 'https://'); Number = [int]$_.Groups[1].Value } })
    $top = $links | Sort-Object Number -Descending | Select-Object -First 1
    if (-not $top) { return $null }
    [pscustomobject]@{ Url = $top.Url; Version = "sp$($top.Number)"; Hash = $null; HashType = $null; FileName = "sp$($top.Number).exe"; SizeMB = $null }
}

function Save-HpWinPEDriverPack {
    <#
    .SYNOPSIS
        HP's WinPE 10/11 driver pack (storage and network for HP business PCs), downloaded once into the cache.
        Same result shape as Save-WinPEDriverPack.
    #>
    $CacheDir = Get-DriverPackCacheDir
    $pack = $null; $why = $null
    try {
        $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { $html = (Invoke-WebRequest -Uri $script:HpWinPE.InfoUrl -UseBasicParsing).Content } finally { $ProgressPreference = $old }
        $pack = ConvertFrom-HpWinPEPage -Html $html
        if (-not $pack) { $why = 'the HP page links no WinPE pack' }
    } catch { $why = "the HP page could not be read ($($_.Exception.Message))" }
    $fallback = -not $pack
    if ($fallback) {
        $pack = ConvertFrom-HpWinPEPage -Html $script:HpWinPE.Fallback
        Write-Host "HP WinPE page not used ($why); using the built-in link instead." -ForegroundColor DarkGray
    }
    $dest = Join-Path $CacheDir "WinPE\HP-WinPE-$($pack.Version)"
    $got = Install-WinPEPackOrCached -Pack $pack -Maker HP -Destination $dest -Source "HP WinPE driver pack $($pack.Version)" -CacheDir $CacheDir -Prefix 'HP-WinPE' -Why $why
    [pscustomobject]@{ Path = $got.Path; Source = $got.Source; Version = $got.Version; HasVmd = Test-VmdDriverPresent -Folder $got.Path; Fallback = $fallback }
}

function Save-WinPEDriverPack {
    <#
    .SYNOPSIS
        Downloads and extracts Dell's newest WinPE driver pack into the cache (once per version). Returns Path,
        Source and Version, and HasVmd (an Intel RST/VMD driver is in it). New-DeploymentMedia.ps1 adds it to
        every build, so WinPE sees SSDs behind Intel RST/VMD (the default on many 11th gen and later laptops).
        Falls back to a known pack when the catalog lists none or can't be read.
    #>
    $CacheDir = Get-DriverPackCacheDir
    $pack = $null; $why = $null
    try {
        $catalogPath = Update-VendorCatalog -Maker Dell -CacheDir $CacheDir
        $pack = ConvertFrom-DellWinPEDriverPacks -Path $catalogPath | Select-Object -First 1
        if (-not $pack) { $why = 'the Dell catalog lists no WinPE pack' }
    } catch { $why = "the Dell catalog could not be read ($($_.Exception.Message))" }
    $fallback = -not $pack
    if ($fallback) {
        $f = $script:DellWinPEFallback
        $pack = [pscustomobject]@{ Url = $f.Url; Version = $f.Version; WinPEVersion = $f.WinPEVersion; Hash = $null; HashType = $null
            FileName = [IO.Path]::GetFileName(([uri]$f.Url).AbsolutePath); SizeMB = 34 }
        Write-Host "Dell catalog not used ($why); using the built-in WinPE pack link instead." -ForegroundColor DarkGray
    }
    $dest = Join-Path $CacheDir "WinPE\Dell-WinPE$($pack.WinPEVersion)-$($pack.Version)"
    $got = Install-WinPEPackOrCached -Pack $pack -Maker Dell -Destination $dest -Source "Dell WinPE $($pack.WinPEVersion) driver pack $($pack.Version)" -CacheDir $CacheDir -Prefix 'Dell-WinPE' -Why $why
    [pscustomobject]@{ Path = $got.Path; Source = $got.Source; Version = $got.Version; HasVmd = Test-VmdDriverPresent -Folder $got.Path; Fallback = $fallback }
}

function ConvertFrom-HpDriverPackCatalog {
    # HPClientDriverPackCatalog.xml: ProductOSDriverPack rows (platform + OS -> SoftPaq id) and a SoftPaqList with the files.
    param([Parameter(Mandatory)][string]$Path)
    [xml]$x = Get-Content -Raw -Path $Path
    $softpaqs = @{}
    foreach ($sp in $x.SelectNodes("//*[local-name()='SoftPaqList']/*[local-name()='SoftPaq']")) { $softpaqs[$sp.Id] = $sp }
    foreach ($r in $x.SelectNodes("//*[local-name()='ProductOSDriverPackList']/*[local-name()='ProductOSDriverPack']")) {
        $os = Get-OsKey $r.OSName
        $sp = $softpaqs[$r.SoftPaqId]
        if (-not $os -or -not $sp -or $r.OSName -notmatch '64') { continue }
        $hash, $hashType = if ($sp.SHA256) { $sp.SHA256, 'SHA256' } else { $sp.MD5, 'MD5' }
        New-PackRow -Maker HP -Model $r.SystemName.Trim() -Os $os -Release ([regex]::Match($r.OSName, '\d{2}H\d').Value) `
            -Version $sp.Version -Released (ConvertTo-Date $sp.DateReleased) -Url ($sp.Url -replace '^(ftp|http)://', 'https://') `
            -Size $sp.Size -Hash $hash -HashType $hashType -Skus ($r.SystemId -split '[,;\s]+') -Id $sp.Id
    }
}

function ConvertFrom-LenovoDriverPackCatalog {
    # catalogv2.xml: one Model per product with its machine types and an SCCM driver pack per OS and release.
    param([Parameter(Mandatory)][string]$Path)
    [xml]$x = Get-Content -Raw -Path $Path
    foreach ($m in $x.SelectNodes("//*[local-name()='Model']")) {
        $name = ($m.GetAttribute('name') -replace '\s*\(Type[^)]*\)\s*$', '').Trim()
        $types = @($m.SelectNodes("*[local-name()='Types']/*[local-name()='Type']") | ForEach-Object { $_.InnerText })
        foreach ($s in $m.SelectNodes("*[local-name()='SCCM']")) {
            $os = Get-OsKey $s.GetAttribute('os')
            $url = $s.InnerText.Trim()
            if (-not $os -or $url -notmatch '^https?://') { continue }
            $crc = $s.GetAttribute('crc')
            New-PackRow -Maker Lenovo -Model $name -Os $os -Release $s.GetAttribute('version') -Version $s.GetAttribute('version') `
                -Released (ConvertTo-Date $s.GetAttribute('date')) -Url ($url -replace '^http://', 'https://') `
                -Hash $(if ($crc -match '^[0-9a-fA-F]{64}$') { $crc }) -HashType SHA256 -MachineTypes $types -Id $types[0]
        }
    }
}

function Select-LatestDriverPacks {
    # Keeps the newest pack per maker, model and OS: highest release (23H2 > 22H2), then newest date.
    param([Parameter(ValueFromPipeline)]$Pack)
    begin { $all = [Collections.Generic.List[object]]::new() }
    process { if ($Pack) { $all.Add($Pack) } }
    end {
        $all | Group-Object Maker, Model, Os | ForEach-Object {
            $_.Group | Sort-Object @{ e = 'Release'; Descending = $true }, @{ e = 'Released'; Descending = $true } | Select-Object -First 1
        } | Sort-Object Model
    }
}

#endregion

#region Vendor catalogs

function Expand-CabFile {
    # expand.exe can exit 0 and write nothing (Dell's DriverPackCatalog.cab on a console PC, extracted into the
    # folder it was downloaded to), so check that files came out and try tar.exe (Windows 10 1803 and later) next.
    param([string]$Cab, [string]$Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $before = @(Get-ChildItem -LiteralPath $Destination -Recurse -File | Where-Object FullName -ne $Cab).Count
    $out = & expand.exe $Cab -F:* $Destination 2>&1
    $after = @(Get-ChildItem -LiteralPath $Destination -Recurse -File | Where-Object FullName -ne $Cab).Count
    if ($LASTEXITCODE -eq 0 -and $after -gt $before) { return }
    $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if ($env:SystemRoot -and (Test-Path -LiteralPath $tar)) {
        $tarOut = & $tar -xf $Cab -C $Destination 2>&1
        $after = @(Get-ChildItem -LiteralPath $Destination -Recurse -File | Where-Object FullName -ne $Cab).Count
        if ($LASTEXITCODE -eq 0 -and $after -gt $before) { return }
        $out = @($out) + @($tarOut)
    }
    throw "Could not extract $([IO.Path]::GetFileName($Cab)): $((@($out) | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' ')"
}

function Save-WebFile {
    # BITS survives large files and flaky links; Invoke-WebRequest is the fallback where BITS is unavailable.
    # -OnProgress { param($percent) } gets the percent about twice a second (BITS only), for the console's progress
    # window: the BITS job then runs in the background with no progress bar of its own.
    param([string]$Url, [string]$Destination, [string]$DisplayName, [scriptblock]$OnProgress)
    # Downloads to .part and renames, so an interrupted download is never mistaken for a finished one.
    New-Item -ItemType Directory -Path (Split-Path $Destination) -Force | Out-Null
    $part = "$Destination.part"
    Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    $done = $false
    if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
        try {
            if ($OnProgress) { Wait-BitsDownload -Url $Url -Destination $part -DisplayName $DisplayName -OnProgress $OnProgress }
            else { Start-BitsTransfer -Source $Url -Destination $part -DisplayName $DisplayName }
            $done = $true
        } catch { Write-Warning "BITS download failed ($($_.Exception.Message)), retrying with Invoke-WebRequest." }
    }
    if (-not $done) {
        $old = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest many times slower in PowerShell 5.1
        try { Invoke-WebRequest -Uri $Url -OutFile $part -UseBasicParsing } finally { $ProgressPreference = $old }
    }
    Move-Item -LiteralPath $part $Destination -Force
}

function Get-BitsPercent {
    # Percent of a BITS job, or -1 while its size is unknown (BITS reports UInt64.MaxValue until it knows).
    param($Transferred, $Total)
    $t = [double]"0$Total"
    if ($t -le 0 -or $t -ge [double][uint64]::MaxValue) { return -1 }
    [Math]::Min(100, [Math]::Floor(100 * [double]"0$Transferred" / $t))
}

function Wait-BitsDownload {
    # An asynchronous BITS job, watched every half second. A transient error that lasts 2 minutes gives up.
    param([string]$Url, [string]$Destination, [string]$DisplayName, [scriptblock]$OnProgress)
    $job = Start-BitsTransfer -Source $Url -Destination $Destination -DisplayName $DisplayName -Asynchronous
    $troubleSince = $null
    try {
        while ($job.JobState -in 'Queued', 'Connecting', 'Transferring', 'TransientError') {
            if ($job.JobState -eq 'TransientError') {
                if (-not $troubleSince) { $troubleSince = Get-Date }
                elseif (((Get-Date) - $troubleSince).TotalMinutes -ge 2) { throw "the server stopped answering ($($job.ErrorDescription))".Trim() }
            } else { $troubleSince = $null }
            $pct = Get-BitsPercent -Transferred $job.BytesTransferred -Total $job.BytesTotal
            try { & $OnProgress $pct } catch { }
            Start-Sleep -Milliseconds 500
        }
        if ($job.JobState -ne 'Transferred') { throw "$($job.JobState): $($job.ErrorDescription)".Trim() }
        Complete-BitsTransfer -BitsJob $job
        $job = $null
        try { & $OnProgress 100 } catch { }
    } finally {
        if ($job) { Remove-BitsTransfer -BitsJob $job -ErrorAction SilentlyContinue }
    }
}

function Get-DownloadKind {
    # What a downloaded file really is, from its first bytes: Cab, Gzip, Zip, Xml, Html or Unknown.
    param([Parameter(Mandatory)][string]$Path)
    $bytes = New-Object byte[] 512
    $fs = [IO.File]::OpenRead($Path)
    try { $n = $fs.Read($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    if ($n -ge 4 -and [Text.Encoding]::ASCII.GetString($bytes, 0, 4) -eq 'MSCF') { return 'Cab' }
    if ($n -ge 2 -and $bytes[0] -eq 0x1F -and $bytes[1] -eq 0x8B) { return 'Gzip' }
    if ($n -ge 2 -and $bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B) { return 'Zip' }
    # UTF-16 XML (with a byte order mark, or '<' then a zero byte), as Dell writes some of its catalogs.
    if ($n -ge 4 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) -or
        ($bytes[0] -eq 0x3C -and $bytes[1] -eq 0) -or ($bytes[0] -eq 0 -and $bytes[1] -eq 0x3C))) {
        $enc = if ($bytes[0] -eq 0xFE -or $bytes[0] -eq 0) { [Text.Encoding]::BigEndianUnicode } else { [Text.Encoding]::Unicode }
        $text = $enc.GetString($bytes, 0, $n - ($n % 2)).TrimStart([char]0xFEFF, ' ', "`t", "`r", "`n")
        if ($text -match '^(?i)<(!doctype html|html)') { return 'Html' }
        if ($text.StartsWith('<')) { return 'Xml' }
    }
    $text = [Text.Encoding]::UTF8.GetString($bytes, 0, $n).TrimStart([char]0xFEFF, ' ', "`t", "`r", "`n")
    if ($text -match '^(?i)<(!doctype html|html)') { return 'Html' }
    if ($text.StartsWith('<')) { return 'Xml' }
    'Unknown'
}

function Expand-GzipFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    $in = [IO.File]::OpenRead($Path)
    try {
        $gz = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
        $out = [IO.File]::Create($Destination)
        try { $gz.CopyTo($out) } finally { $out.Dispose(); $gz.Dispose() }
    } finally { $in.Dispose() }
}

function Resolve-CatalogDownload {
    <#
    .SYNOPSIS
        Turns a downloaded vendor catalog into the catalog XML at Xml, whatever came down: the XML itself, a gzip,
        or a cab (also a cab inside a cab). In a cab it takes the largest file that really is XML, whatever its name
        or extension, also when expand.exe put it next to the cab instead of in the folder it was given (seen
        on a console PC: "The Dell catalog (Cab) did not contain DriverPackCatalog.xml", folder empty).
        On failure the download is kept and the error lists what the cab held.
    #>
    param(
        [Parameter(Mandatory)][string]$Download,
        [Parameter(Mandatory)][string]$Xml,
        [string]$Maker = 'vendor',
        [string]$Url
    )
    $dir = Split-Path $Download
    $kind = Get-DownloadKind -Path $Download
    $seen = @()
    switch ($kind) {
        'Xml'  { if ($Download -ne $Xml) { Copy-Item -LiteralPath $Download $Xml -Force } }
        'Gzip' { Expand-GzipFile -Path $Download -Destination $Xml }
        'Cab'  {
            $started = (Get-Date).AddSeconds(-5)
            $unpack = Join-Path $dir 'unpacked'
            if (Test-Path -LiteralPath $unpack) { Remove-Item -LiteralPath $unpack -Recurse -Force }
            $cabs = @($Download)
            $found = $null
            for ($level = 0; $level -lt 3 -and -not $found -and $cabs; $level++) {
                $next = @()
                foreach ($cab in $cabs) {
                    $to = Join-Path $unpack "$level-$([IO.Path]::GetFileNameWithoutExtension($cab))"
                    # Expand-CabFile throws when nothing lands in $to; the file may still be next to the cab.
                    try { Expand-CabFile -Cab $cab -Destination $to } catch { $seen += "extract error: $($_.Exception.Message)" }
                    # What came out: the folder it was given, plus anything new next to the cab.
                    $files = @(Get-ChildItem -LiteralPath $to -Recurse -File -ErrorAction SilentlyContinue) + @(Get-ChildItem -LiteralPath (Split-Path $cab) -File |
                        Where-Object { $_.FullName -ne $cab -and $_.FullName -ne $Download -and $_.FullName -ne $Xml -and $_.LastWriteTime -ge $started })
                    foreach ($f in @($files | Sort-Object FullName -Unique | Sort-Object Length -Descending)) {
                        $k = Get-DownloadKind -Path $f.FullName
                        $seen += "$($f.Name) ($k, $($f.Length) bytes)"
                        if ($k -eq 'Xml' -and -not $found) { $found = $f.FullName }
                        elseif ($k -eq 'Cab') { $next += $f.FullName }
                        elseif ($k -eq 'Gzip' -and -not $found) {
                            $g = "$($f.FullName).xml"
                            Expand-GzipFile -Path $f.FullName -Destination $g
                            if ((Get-DownloadKind -Path $g) -eq 'Xml') { $found = $g }
                        }
                    }
                }
                $cabs = $next
            }
            if ($found) { Move-Item -LiteralPath $found $Xml -Force }
            Remove-Item -LiteralPath $unpack -Recurse -Force -ErrorAction SilentlyContinue
        }
        default {
            $size = (Get-Item -LiteralPath $Download).Length
            Remove-Item -LiteralPath $Download -Force
            throw ("The $Maker catalog download from $Url is not a catalog ($kind, $size bytes). " +
                $(if ($kind -eq 'Html') { 'A proxy or firewall probably answered instead of the vendor; allow that address.' } else { 'Try again later.' }))
        }
    }
    if (-not (Test-Path -LiteralPath $Xml)) {
        $held = if ($seen) { $seen -join ', ' } else { 'no files' }
        throw "The $Maker catalog ($kind) gave no catalog XML; it held $held. The download was kept as $Download."
    }
    if ($Download -ne $Xml) { Remove-Item -LiteralPath $Download -Force -ErrorAction SilentlyContinue }
}

function Update-VendorCatalog {
    # Downloads a vendor catalog into the cache when it is missing or older than a day. Returns the XML path.
    param(
        [Parameter(Mandatory)][ValidateSet('Dell', 'HP', 'Lenovo')][string]$Maker,
        [string]$CacheDir = (Get-DriverPackCacheDir),
        [switch]$Force
    )
    $info = $script:VendorCatalogs[$Maker]
    $dir = Join-Path $CacheDir $Maker
    $xml = Join-Path $dir $info.Xml
    if (-not $Force -and (Test-Path -LiteralPath $xml) -and (Get-Item -LiteralPath $xml).LastWriteTime -gt (Get-Date).AddHours(-24)) { return $xml }

    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $download = Join-Path $dir ([IO.Path]::GetFileName($info.Url))
    Save-WebFile -Url $info.Url -Destination $download -DisplayName "$Maker driver pack catalog"
    # Check what really came down: expand.exe "succeeds" on a file that is not a cab and leaves no XML behind.
    # Dell's CDN or a proxy can send the XML itself, a gzip, or an HTML page instead of the cab.
    Resolve-CatalogDownload -Download $download -Xml $xml -Maker $Maker -Url $info.Url
    (Get-Item -LiteralPath $xml).LastWriteTime = Get-Date
    $xml
}

function Get-VendorDriverPacks {
    # The newest x64 driver pack for every model a vendor publishes. -Os Any (the default: no
    # Windows 10/11 choice in the console): the Windows 11 pack, or the Windows 10 one for a model that has none
    # (older models such as the ThinkPad T570). Each pack still says which Windows it is for (Os).
    param(
        [Parameter(Mandatory)][ValidateSet('Dell', 'HP', 'Lenovo')][string]$Maker,
        [ValidateSet('Any', 'Windows 10', 'Windows 11')][string]$Os = 'Any',
        [string]$CatalogPath,
        [string]$CacheDir = (Get-DriverPackCacheDir),
        [switch]$Refresh
    )
    if (-not $CatalogPath) { $CatalogPath = Update-VendorCatalog -Maker $Maker -CacheDir $CacheDir -Force:$Refresh }
    $packs = switch ($Maker) {
        'Dell'   { ConvertFrom-DellDriverPackCatalog -Path $CatalogPath }
        'HP'     { ConvertFrom-HpDriverPackCatalog -Path $CatalogPath }
        'Lenovo' { ConvertFrom-LenovoDriverPackCatalog -Path $CatalogPath }
    }
    $latest = @($packs | Where-Object { $Os -eq 'Any' -or $_.Os -eq $Os } | Select-LatestDriverPacks)
    if ($Os -ne 'Any') { return $latest }
    $latest | Group-Object Maker, Model | ForEach-Object { $_.Group | Sort-Object Os -Descending | Select-Object -First 1 } | Sort-Object Model
}

#endregion

#region Library

function Get-DriverPackFolder {
    # Catalog-relative folder for a pack: Drivers\<Maker>\<Model>, the same layout as a manual import.
    param([Parameter(Mandatory)]$Pack)
    "$($Pack.Maker)\$($Pack.Model -replace '[\\/:*?"<>|]', '_')"
}

function Get-InstalledDriverPack {
    # The pack.json written by Install-VendorDriverPack, or $null when the folder was not downloaded by it.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Pack)
    $file = Join-ContentPath $ContentRoot "Drivers\$(Get-DriverPackFolder $Pack)\pack.json"
    if (Test-Path -LiteralPath $file) { Get-Content -Raw $file | ConvertFrom-Json }
}

function Add-DriverPackLibraryStatus {
    # Adds an Installed column to catalog rows: the version in the library, and whether the catalog has a newer one.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(ValueFromPipeline)]$Pack)
    process {
        $have = Get-InstalledDriverPack -ContentRoot $ContentRoot -Pack $Pack
        $status = if (-not $have) { '' }
                  elseif ($have.url -eq $Pack.Url) { "Yes ($($have.os) $($have.version))" }
                  else { "Update available (have $($have.os) $($have.version))" }
        $Pack | Add-Member -NotePropertyName Installed -NotePropertyValue $status -Force -PassThru
    }
}

function Get-DriverPackUpdates {
    <#
    .SYNOPSIS
        The driver packs in the library that their maker has replaced with a newer one (a pack
        otherwise stays old until someone thinks to check). Only packs the tool downloaded are checked: their folder
        holds the pack.json Install-VendorDriverPack wrote, with the download link. The maker's newest pack for the
        same model is newer when its link differs and it is not older than the one in the library.
        -Packs: the catalog packs (tests); otherwise each maker's catalog is read from the cache (downloaded once a day).
        Returns Updates (Path = the row's folder under Drivers, Have = pack.json, Pack = the newer pack) and Errors
        (one line per catalog that could not be read).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [object[]]$Packs, [hashtable]$CatalogPaths = @{})
    $updates = @(); $errors = @()
    foreach ($maker in 'Dell', 'HP', 'Lenovo') {
        $dir = Join-ContentPath $ContentRoot "Drivers\$maker"
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $have = @(foreach ($d in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
            $f = Join-Path $d.FullName 'pack.json'
            if (-not (Test-Path -LiteralPath $f)) { continue }
            try { $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { continue }
            if ($j.model -and $j.url) { [pscustomobject]@{ Path = "$maker\$($d.Name)"; Info = $j } }
        })
        if (-not $have) { continue }
        if ($PSBoundParameters.ContainsKey('Packs')) { $catalog = @($Packs | Where-Object Maker -eq $maker) }
        else {
            try { $catalog = @(Get-VendorDriverPacks -Maker $maker -CatalogPath $CatalogPaths[$maker]) }
            catch { $errors += "Could not read the $maker catalog: $($_.Exception.Message)"; continue }
        }
        foreach ($h in $have) {
            $new = @($catalog | Where-Object { $_.Model -eq $h.Info.model } | Sort-Object Released -Descending)[0]
            if (-not $new -or "$($new.Url)" -eq "$($h.Info.url)") { continue }
            if ($h.Info.released -and $new.Released -and "$($new.Released)" -lt "$($h.Info.released)") { continue }
            $updates += [pscustomobject]@{ Path = $h.Path; Have = $h.Info; Pack = $new }
        }
    }
    [pscustomobject]@{ Updates = $updates; Errors = $errors }
}

function Format-DriverPackUpdate {
    # The Status a library row shows when its pack has a newer version: "Newer pack: A12, 2026-11-02".
    param([Parameter(Mandatory)]$Update)
    $p = $Update.Pack
    $ver = @($p.Version, $p.Released | Where-Object { $_ }) -join ', '
    if ($ver) { "Newer pack: $ver" } else { 'Newer pack available' }
}

function Read-DriverPackJob {
    # The packs of a download job file, one item per pack. Windows PowerShell 5.1's ConvertFrom-Json writes a JSON
    # array as ONE object, so @(... | ConvertFrom-Json) gave a list holding the list: three missing packs became one
    # pack whose Maker, Model and Url were lists (Join-Path ChildPath Object[]).
    param([Parameter(Mandatory)][string]$Path)
    @(Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json | ForEach-Object { $_ })
}

function Select-AutoDownloadPacks {
    <#
    .SYNOPSIS
        The packs the console may download by itself now: those not already started in the last -Hours (a pack that
        failed, or a catalog link that is broken, is not downloaded again on every refresh). Records the ones it
        returns in -StatePath (download link -> time), so the next call skips them.
    #>
    param(
        [AllowEmptyCollection()][object[]]$Packs = @(),
        [string]$StatePath = (Join-ContentPath (Split-Path (Get-DriverPackCacheDir) -Parent) 'auto-driver-downloads-v2.json'),
        [int]$Hours = 24,
        [datetime]$Now = (Get-Date)
    )
    $tried = @{}
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $j = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
            foreach ($p in @($j.PSObject.Properties)) { $tried[$p.Name] = [datetime]::ParseExact("$($p.Value)", 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture) }
        } catch { $tried = @{} }   # one bad entry: start over rather than never downloading again
    }
    # One pack per item: a list that arrived as a single item is unrolled, and an item whose Url is not one link
    # (several packs stuck together) is never downloaded.
    $pick = @(foreach ($p in @($Packs | ForEach-Object { $_ })) {
        if ($p.Url -isnot [string] -or -not $p.Url) { continue }
        $url = "$($p.Url)"
        if ($tried.ContainsKey($url) -and $tried[$url] -gt $Now.AddHours(-$Hours)) { continue }
        $tried[$url] = $Now
        $p
    })
    if ($pick) {
        $keep = [ordered]@{}
        foreach ($k in $tried.Keys) { if ($tried[$k] -gt $Now.AddDays(-30)) { $keep[$k] = $tried[$k].ToString('yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture) } }
        New-Item -ItemType Directory -Path (Split-Path $StatePath -Parent) -Force | Out-Null
        Save-JsonFile -Path $StatePath -InputObject ([pscustomobject]$keep)
    }
    $pick
}

function Register-DriverPack {
    # Points the pack at its folder in driver-catalog.json with ONE entry: its SKUs (Dell, HP), machine types (Lenovo)
    # and model name together (a SKU row and a model row for the same pack looked like the same
    # driver twice). The deploy matches the SKU, then the machine type, then the model, all in that entry.
    # Existing entries for the same maker that share a SKU, machine type or (with no SKU or type) the model are
    # replaced, so a re-download, an update or an older two-row registration leaves no duplicates.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Pack, [Parameter(Mandatory)][string]$Path)
    $skus = @($Pack.Skus | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $types = @($Pack.MachineTypes | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $new = [pscustomobject]@{ Maker = $Pack.Maker; Model = $Pack.Model; Sku = ($skus -join ', '); MachineType = ($types -join ', ')
        ModelPattern = $null; Path = $Path }
    $split = { param($v) @("$v" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $keep = Get-DriverCatalogRows -ContentRoot $ContentRoot | Where-Object {
        $r = $_
        -not ($r.Maker -eq $Pack.Maker -and (
            @(& $split $r.Sku | Where-Object { $_ -in $skus }).Count -or
            @(& $split $r.MachineType | Where-Object { $_ -in $types }).Count -or
            ($r.Model -and $r.Model -eq $Pack.Model -and -not $r.Sku -and -not $r.MachineType)))
    }
    # The new entry goes first: the deploy takes the first match, and it is the most exact.
    Save-DriverCatalog -ContentRoot $ContentRoot -Rows @(@($new) + @($keep))
    1
}

function Test-VendorSignature {
    # Only run a vendor .exe that carries a valid Authenticode signature from that vendor.
    param([string]$File, [string]$Maker)
    $sig = Get-AuthenticodeSignature -FilePath $File
    if ($sig.Status -ne 'Valid') { throw "$([IO.Path]::GetFileName($File)) is not validly signed ($($sig.Status)). Not running it." }
    if ($sig.SignerCertificate.Subject -notmatch [regex]::Escape($script:Signers[$Maker])) {
        throw "$([IO.Path]::GetFileName($File)) is signed by '$($sig.SignerCertificate.Subject)', not $Maker. Not running it."
    }
}

function Expand-VendorDriverPack {
    # Extracts a downloaded pack into Destination with each vendor's own switches.
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $ext = [IO.Path]::GetExtension($File).ToLowerInvariant()
    if ($ext -eq '.cab') { Expand-CabFile -Cab $File -Destination $Destination; return }
    if ($ext -eq '.zip') { Expand-Archive -Path $File -DestinationPath $Destination -Force; return }
    if ($ext -ne '.exe') { throw "Don't know how to extract $ext files." }

    Test-VendorSignature -File $File -Maker $Maker
    Invoke-VendorExtract -File $File -Maker $Maker -Destination $Destination
}

function Get-VendorExtractSwitches {
    # The tries that extract a vendor .exe, in order: Arguments for the .exe, the Log it writes (Lenovo) and
    # FromLog when the files land in the pack's own default folder, which the log names, and are moved from there.
    # HP's newer SoftPaq extractor can exit with an error (1168, "element not found") for /s /e /f; HP's own CMSL
    # extracts with -e -f <folder> -s and ignores the exit code, so that form is the second try.
    # Lenovo SCCM packs are Inno Setup. The X1 Yoga 1st gen 1909 pack (2019) exited 1 ("Setup failed to
    # initialize") with nothing extracted for /DIR=<folder>: older packs can refuse a folder they were not built
    # with ("You have changed the extraction location", answered No when message boxes are suppressed). The second
    # try leaves /DIR out. Each try writes an Inno Setup log so a failure says why.
    param([Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Destination, [string]$LogBase)
    $try = { param($Arguments, $Log, [switch]$FromLog) [pscustomobject]@{ Arguments = $Arguments; Log = $Log; FromLog = [bool]$FromLog } }
    switch ($Maker) {
        'Dell'   { & $try @('/s', "/e=`"$Destination`"") }
        'HP'     { & $try @('/s', '/e', '/f', "`"$Destination`""); & $try @('-e', '-f', "`"$Destination`"", '-s') }
        'Lenovo' {
            $first = "$LogBase-1.log"; $second = "$LogBase-2.log"
            & $try @('/VERYSILENT', '/SUPPRESSMSGBOXES', "/DIR=`"$Destination`"", '/EXTRACT=YES', "/LOG=`"$first`"") $first
            & $try @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/EXTRACT=YES', "/LOG=`"$second`"") $second -FromLog
        }
    }
}

function Remove-InnoLogTime([string]$Line) {
    # "2026-11-22 20:40:50.123   Log opened." -> "Log opened."
    ($Line -replace '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(\.\d+)?\s+', '').Trim()
}

function Get-InnoSetupFailure {
    # One short line from an Inno Setup log on why it stopped: a suppressed message box with its text, then
    # "InitializeSetup returned False", errors and exceptions. Empty when the log says nothing of the kind.
    param([string[]]$LogLines)
    $stamp = '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d'
    $parts = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $LogLines.Count; $i++) {
        $line = Remove-InnoLogTime $LogLines[$i]
        if ($line -match '(?i)message box') {
            # The message text follows on lines without a time stamp.
            $text = @()
            while ($i + 1 -lt $LogLines.Count -and $LogLines[$i + 1] -notmatch $stamp) { $i++; if ($LogLines[$i].Trim()) { $text += $LogLines[$i].Trim() } }
            $parts.Add((@($line) + $text) -join ' ')
        } elseif ($line -match '(?i)returned False|exception|error|fatal|abort' -and
                  $line -notmatch '(?i)^(Got EAbort exception|Dest filename|Time stamp|Installing the file|Setup command line|-- )') {
            $parts.Add($line)
        }
    }
    $out = (@($parts | Select-Object -Unique) -join ' ') -replace '\s+', ' '
    if ($out.Length -gt 300) { $out = $out.Substring(0, 297) + '...' }
    $out
}

function Get-InnoSetupExtractFolder {
    # The folder an Inno Setup pack extracted into, from its log's "Dest filename:" lines: the deepest folder that
    # holds every file, leaving out Setup's own files (in its is-XXXXX.tmp temp folder). Empty when no file or only a drive root.
    param([string[]]$LogLines)
    $dirs = @(foreach ($l in $LogLines) {
        if ((Remove-InnoLogTime $l) -match '^Dest filename:\s*(.+)$') {
            $f = $Matches[1].Trim()
            if ($f -match '(?i)[\\/]is-[^\\/]+\.tmp[\\/]') { continue }
            $f -replace '[\\/][^\\/]*$', ''
        }
    })
    if (-not $dirs) { return }
    $common = @($dirs[0] -split '[\\/]')
    foreach ($d in $dirs) {
        $seg = @($d -split '[\\/]')
        $n = 0
        while ($n -lt $common.Count -and $n -lt $seg.Count -and $common[$n] -eq $seg[$n]) { $n++ }
        $common = @($common | Select-Object -First $n)
    }
    $common = @($common | Where-Object { $_ -ne '' })
    # A drive root or a share root is never taken: only a folder the pack made.
    if ($common.Count -lt 2 -or ($dirs[0] -like '\\*' -and $common.Count -lt 3)) { return }
    $path = $common -join '\'
    if ($dirs[0] -like '\\*') { $path = "\\$path" }
    $path
}

function Invoke-VendorExtract {
    # Runs the vendor's extractor. A non-zero exit code only fails when nothing usable came out: HP SoftPaqs can
    # report an error after extracting every file, and the drivers (.inf files) are what counts. The failure
    # message ends with what the Inno Setup log says (Lenovo); the log's last lines go to the job log.
    param(
        [Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Destination,
        [scriptblock]$Runner = { param($Exe, $Arguments) (Start-Process -FilePath $Exe -ArgumentList $Arguments -Wait -PassThru -WindowStyle Hidden).ExitCode },
        # Moves a folder's contents into Destination. robocopy copes with the long paths driver packs have.
        [scriptblock]$Mover = {
            param($From, $To)
            $null = & robocopy.exe $From $To /E /MOVE /R:1 /W:1 /NFL /NDL /NJH /NJS /NP
            if ($LASTEXITCODE -ge 8) { throw "Moving the drivers from $From failed (robocopy exit code $LASTEXITCODE)." }
            if ((Test-Path -LiteralPath $From) -and -not (Get-ChildItem -LiteralPath $From -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
                Remove-Item -LiteralPath $From -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    )
    $name = [IO.Path]::GetFileName($File)
    $logBase = Join-Path ([IO.Path]::GetTempPath()) ('ImagingConsole-extract-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $hasInf = { param($Dir) [bool](Get-ChildItem -LiteralPath $Dir -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1) }
    $codes = @()
    $reason = ''
    foreach ($try in @(Get-VendorExtractSwitches -Maker $Maker -Destination $Destination -LogBase $logBase)) {
        if ($try.Log) { Remove-Item -LiteralPath $try.Log -Force -ErrorAction SilentlyContinue }
        $code = & $Runner $File $try.Arguments
        $log = @(if ($try.Log -and (Test-Path -LiteralPath $try.Log)) { Get-Content -LiteralPath $try.Log -ErrorAction SilentlyContinue })
        if ($try.Log) { Remove-Item -LiteralPath $try.Log -Force -ErrorAction SilentlyContinue }
        if ($try.FromLog) {
            $from = Get-InnoSetupExtractFolder -LogLines $log
            if ($from -and (Test-Path -LiteralPath $from) -and (& $hasInf $from)) {
                Write-Host "$name extracted to $from; moving the drivers into place." -ForegroundColor DarkGray
                & $Mover $from $Destination
                return
            }
            if ($code -eq 0) { $reason = 'it reported success but its log names no extracted drivers.' }
        } else {
            if ($code -eq 0) { return }
            if (& $hasInf $Destination) {
                Write-Host "$name exited with code $code but its drivers were extracted; using them." -ForegroundColor DarkGray
                return
            }
        }
        $codes += $code
        $said = Get-InnoSetupFailure -LogLines $log
        if ($said) { $reason = $said }
        if ($log) {
            Write-Host "$name setup log (try $($codes.Count), exit code $code), last lines:" -ForegroundColor DarkGray
            $log | Select-Object -Last 30 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        }
    }
    $msg = "$name exited with code $($codes -join ', then ') while extracting."
    if ($reason) { $msg += " Setup said: $reason" }
    throw $msg
}

function Get-DriverSources {
    # Read only administrator-published descriptors. Never build source paths or URLs from a PC report.
    param([string]$ContentRoot)
    $dir = Join-ContentPath $ContentRoot 'DriverSources'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return }
    foreach ($file in Get-ChildItem -LiteralPath $dir -File -Filter '*.json') {
        try {
            $data = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($data.maker -isnot [string] -or $data.model -isnot [string]) { throw 'Expected maker and model.' }
            $maker = ConvertTo-MakerName $data.maker
            $model = $data.model.Trim()
            if (-not $maker -or -not $model -or (Test-VirtualMachineModel -Maker $maker -Model $model)) { continue }
            if ($null -ne $data.url) {
                if ($data.url -isnot [string] -or $data.sha256 -isnot [string]) { throw 'Invalid download descriptor.' }
                $uri = [uri]$data.url
                if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or -not $uri.Host -or $uri.UserInfo -or
                    $uri.AbsolutePath -notmatch '\.(zip|cab)$' -or "$($data.sha256)" -notmatch '^[a-f0-9]{64}$') {
                    throw 'Expected an HTTPS ZIP or CAB and a SHA-256 digest.'
                }
                $source = $uri.AbsoluteUri
                $stamp = $data.sha256
            } else {
                if ($file.BaseName -match '^[. ]*$|[. ]$') { throw 'Invalid source name.' }
                $base = Join-Path $dir $file.BaseName
                $paths = @($base, "$base.zip", "$base.cab" | Where-Object { Test-Path -LiteralPath $_ })
                if ($paths.Count -ne 1) { throw 'Expected one matching folder, ZIP or CAB.' }
                $source = $paths[0]
                $stamp = (Get-Item -LiteralPath $source).LastWriteTimeUtc.Ticks
            }
            [pscustomobject]@{
                Maker = $maker; Model = $model; Source = $source; Remote = [bool]$data.url
                Hash = "$($data.sha256)"; Url = "source:$($file.FullName):$($file.LastWriteTimeUtc.Ticks):$stamp"
            }
        } catch { Write-Warning "$($file.Name): $($_.Exception.Message)" }
    }
}

function Install-DriverSource {
    param($ContentRoot, $Pack, $Stage)
    $matchesForModel = @(Get-DriverSources -ContentRoot $ContentRoot | Where-Object {
        $_.Maker -eq $Pack.Maker -and $_.Model -eq $Pack.Model
    })
    if ($matchesForModel.Count -ne 1 -or $matchesForModel[0].Url -cne $Pack.Url) {
        throw 'Driver source changed or is ambiguous. Refresh the Driver Library.'
    }
    $item = $matchesForModel[0]
    $source = $item.Source
    $temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    try {
        if ($item.Remote) {
            & $Stage 'download'
            $source = Join-Path $temp ('pack' + [IO.Path]::GetExtension(([uri]$item.Source).AbsolutePath))
            Save-WebFile -Url $item.Source -Destination $source -DisplayName $item.Model
            & $Stage 'digest'
            if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $item.Hash) { throw 'Driver source SHA-256 mismatch.' }
        }
        & $Stage 'extract'
        $result = Import-DriverPack -Automatic -ContentRoot $ContentRoot -Source $source -Maker $item.Maker -Model $item.Model -Sku $Pack.Sku -MachineType $Pack.MachineType
        [pscustomobject]@{ Path = $result.Path; InfCount = $result.InfCount; Entries = 1 }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}

function Install-VendorDriverPack {
    # Downloads, checks, extracts and registers one pack. The old folder is only replaced once the new one extracted.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)]$Pack,
        [string]$DownloadDir = (Join-Path ([IO.Path]::GetTempPath()) 'ImagingConsole-Downloads'),
        [switch]$KeepDownload,
        # { param($stage, $percent) }: 'download' with its percent, then 'check', 'extract' and 'register' (-1).
        [scriptblock]$OnStage
    )
    $stage = { param($s, $p = -1) if ($OnStage) { try { & $OnStage $s $p } catch { } } }
    if ($Pack.Url -like 'source:*') { return Install-DriverSource $ContentRoot $Pack $stage }
    $relative = Get-DriverPackFolder $Pack
    $dest = Join-ContentPath $ContentRoot "Drivers\$relative"
    $file = Join-Path $DownloadDir $Pack.FileName

    if (-not (Test-Path -LiteralPath $file) -or ($Pack.Hash -and (Get-FileHash $file -Algorithm $Pack.HashType).Hash -ne $Pack.Hash)) {
        Write-Host "Downloading $($Pack.FileName) ($($Pack.SizeMB) MB)..."
        & $stage 'download' 0
        # Called from inside Save-WebFile, so $stage and $OnStage are found up the call stack.
        $onPct = if ($OnStage) { { param($pct) & $stage 'download' $pct } }
        Save-WebFile -Url $Pack.Url -Destination $file -DisplayName "$($Pack.Maker) $($Pack.Model)" -OnProgress $onPct
    }
    & $stage 'check'
    if ($Pack.Hash) {
        $actual = (Get-FileHash $file -Algorithm $Pack.HashType).Hash
        if ($actual -ne $Pack.Hash) {
            Remove-Item -LiteralPath $file -Force
            throw "$($Pack.FileName) failed its $($Pack.HashType) check (expected $($Pack.Hash), got $actual). Deleted it; try again."
        }
    } else {
        Write-Warning "The $($Pack.Maker) catalog has no hash for $($Pack.FileName); only the signature is checked."
    }

    Write-Host "Extracting to Drivers\$relative..."
    & $stage 'extract'
    $staging = "$dest.new"
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    Expand-VendorDriverPack -File $file -Maker $Pack.Maker -Destination $staging
    $infs = @(Get-ChildItem -Path $staging -Filter *.inf -Recurse -File).Count
    if ($infs -eq 0) {
        Remove-Item -LiteralPath $staging -Recurse -Force
        throw "No .inf files were found after extracting $($Pack.FileName)."
    }
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Move-Item -LiteralPath $staging $dest

    Save-JsonFile -Path (Join-Path $dest 'pack.json') -Depth 6 -InputObject ([ordered]@{
        maker = $Pack.Maker; model = $Pack.Model; os = $Pack.Os; release = $Pack.Release; version = $Pack.Version
        released = $Pack.Released; url = $Pack.Url
        downloaded = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    })

    & $stage 'register'
    $entries = Register-DriverPack -ContentRoot $ContentRoot -Pack $Pack -Path $relative
    if (-not $KeepDownload) { Remove-Item -LiteralPath $file -Force }
    [pscustomobject]@{ Path = $relative; InfCount = $infs; Entries = $entries }
}

#endregion

#region Find a pack online (Add a pack...)

function Find-VendorDriverPack {
    <#
    .SYNOPSIS
        The catalog packs that match what the admin typed: a model name in any form ("Latitude 5521", "dell 5521",
        "EliteBook 840 G9", "t14 gen 4"), or a SKU / machine type ("0A6B", "21HD"). Every word must be found in the
        maker, model, SKUs or machine types. A word with a digit in it (5440, X1, T14) must match a whole word
        (5440 is not 15440, "X1 Yoga" is not the X13 Yoga), other words the start of one. An exact SKU or machine
        type comes first, then the shortest model names.
    #>
    param([Parameter(Mandatory)][string]$Query, [object[]]$Packs)
    $words = @($Query.Trim() -split '[\s,;]+' | Where-Object { $_ })
    if (-not $words) { return }
    $q = $Query.Trim().ToUpperInvariant()
    @($Packs | Where-Object {
        $text = "$($_.Maker) $($_.Model) $(@($_.Skus) -join ' ') $(@($_.MachineTypes) -join ' ')"
        $all = $true
        foreach ($w in $words) {
            $e = [regex]::Escape($w)
            $pattern = if ($w -match '\d') { "(?<![0-9A-Za-z])$e(?![0-9A-Za-z])" } else { "(?<![0-9A-Za-z])$e" }
            if ($text -notmatch "(?i)$pattern") { $all = $false; break }
        }
        $all
    } | Sort-Object @{ e = { if (@($_.Skus) -contains $q -or @($_.MachineTypes) -contains $q) { 0 } else { 1 } } },
        @{ e = { $_.Model.Length } }, Maker, Model)
}

function Find-VendorDriverPackOnline {
    <#
    .SYNOPSIS
        Searches the Dell, HP and Lenovo catalogs (downloaded once a day into the cache) for a model, for the
        console's Add a pack... window. A maker in the query (dell, hp, lenovo) reads only that catalog.
        Returns Packs (with the library's Installed status) and Errors (one line per catalog that could not be read).
    #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [string]$ContentRoot,
        [hashtable]$CatalogPaths = @{},
        [switch]$Refresh
    )
    $makers = @('Dell', 'HP', 'Lenovo' | Where-Object { $Query -match "(?i)(?<![0-9A-Za-z])$_(?![0-9A-Za-z])" })
    if (-not $makers) { $makers = @('Dell', 'HP', 'Lenovo') }
    $all = [Collections.Generic.List[object]]::new()
    $errors = @()
    foreach ($m in $makers) {
        try {
            foreach ($p in @(Get-VendorDriverPacks -Maker $m -CatalogPath $CatalogPaths[$m] -Refresh:$Refresh)) { $all.Add($p) }
        } catch { $errors += "Could not read the $m catalog: $($_.Exception.Message)" }
    }
    $found = @(Find-VendorDriverPack -Query $Query -Packs $all)
    if ($ContentRoot) { $found = @($found | Add-DriverPackLibraryStatus -ContentRoot $ContentRoot) }
    [pscustomobject]@{ Packs = $found; Errors = $errors }
}

function Find-DriverPackIds {
    <#
    .SYNOPSIS
        The SKUs (Dell, HP) and machine types (Lenovo) of a model, read from its maker's catalog, for a pack imported
        by hand: the admin types only the model. The catalog model with the same name wins; otherwise the search
        must find exactly one model. $null when the catalog can't be read or the model is not in it (the pack then
        matches by model name only).
    #>
    param([Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string]$Model, [object[]]$Packs, [string]$CatalogPath)
    if ($Maker -notin 'Dell', 'HP', 'Lenovo') { return $null }
    if (-not $PSBoundParameters.ContainsKey('Packs')) {
        try { $Packs = @(Get-VendorDriverPacks -Maker $Maker -CatalogPath $CatalogPath) } catch { return $null }
    }
    $norm = { param($t) (("$t" -replace "^(?i)(dell|hp|hewlett[- ]packard|lenovo)\s+", '') -replace '\s+', ' ').Trim().ToUpperInvariant() }
    $want = & $norm $Model
    $hits = @($Packs | Where-Object { $_.Maker -eq $Maker -and (& $norm $_.Model) -eq $want })
    if (-not $hits) {
        $hits = @(Find-VendorDriverPack -Query $Model -Packs @($Packs | Where-Object Maker -eq $Maker))
        if ($hits.Count -ne 1) { return $null }
    }
    $skus = @($hits | ForEach-Object { $_.Skus } | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $types = @($hits | ForEach-Object { $_.MachineTypes } | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    if (-not $skus -and -not $types) { return $null }
    [pscustomobject]@{ Model = $hits[0].Model; Sku = ($skus -join ', '); MachineType = ($types -join ', ') }
}

function Format-DriverPackName {
    # "Lenovo ThinkPad T570", "HP EliteBook 840 G9" (HP names already start with HP).
    param([Parameter(Mandatory)]$Pack)
    if (("$($Pack.Model)").StartsWith("$($Pack.Maker)", [StringComparison]::OrdinalIgnoreCase)) { "$($Pack.Model)" } else { "$($Pack.Maker) $($Pack.Model)" }
}

function Format-VendorDriverPack {
    # One line for the results list: "Dell Latitude 5521 - Windows 11 A08, 2025-10-01, 1650 MB - in library".
    param([Parameter(Mandatory)]$Pack)
    $name = Format-DriverPackName $Pack
    $ver = (@($Pack.Os, $Pack.Release) + $(if ($Pack.Version -ne $Pack.Release) { $Pack.Version }) | Where-Object { $_ }) -join ' '
    $line = "$name - $ver" + $(if ($Pack.Released) { ", $($Pack.Released)" }) + $(if ($Pack.SizeMB) { ", $($Pack.SizeMB) MB" })
    if ($Pack.Installed -like 'Yes*') { $line += ' - already in the library' }
    elseif ($Pack.Installed -like 'Update*') { $line += ' - newer than the library''s' }
    $line
}

#endregion

Export-ModuleMember -Function Invoke-VendorExtract, Get-InnoSetupFailure, Get-InnoSetupExtractFolder, Get-DriverPackCacheDir, ConvertFrom-DellDriverPackCatalog, ConvertFrom-DellWinPEDriverPacks, Save-WinPEDriverPack, Install-WinPEPackOrCached, Test-VmdDriverPresent, ConvertFrom-HpWinPEPage, Save-HpWinPEDriverPack, ConvertFrom-HpDriverPackCatalog,
    ConvertFrom-LenovoDriverPackCatalog, Select-LatestDriverPacks, Get-DownloadKind, Get-BitsPercent, Resolve-CatalogDownload, Update-VendorCatalog, Get-VendorDriverPacks,
    Get-DriverSources, Get-DriverPackFolder, Get-InstalledDriverPack, Add-DriverPackLibraryStatus, Get-DriverPackUpdates, Format-DriverPackUpdate, Register-DriverPack, Select-AutoDownloadPacks, Read-DriverPackJob,
    Expand-VendorDriverPack, Install-VendorDriverPack,
    Find-VendorDriverPack, Find-VendorDriverPackOnline, Find-DriverPackIds, Format-DriverPackName, Format-VendorDriverPack
