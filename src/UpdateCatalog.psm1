# Finds and downloads the latest Windows cumulative update for an image from the Microsoft Update Catalog
# (www.catalog.update.microsoft.com), for Update-OfflineImage.ps1 -LatestUpdate.
#
# The catalog has no API: this reads its search page and its download dialog, the way a browser does. When Microsoft
# changes those pages the search fails with a clear message, and the operator downloads the .msu by hand into the
# content root's Updates folder (the Update image window lists it).

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

$script:CatalogUrl = 'https://www.catalog.update.microsoft.com'

# Feature updates by enablement package: a small .msu that switches on the next release of the same build family
# (Windows 10 21H2 and 22H2, Windows 11 23H2, 25H2 and 26H2). It is not a cumulative update: it goes after the
# cumulative update it needs, never in place of it.
$script:EnablementKbs = @('KB5003791', 'KB5015684', 'KB5027397', 'KB5054156', 'KB5121794')

function Test-EnablementPackage {
    # True for the file of a known enablement package (windows11.0-kb5121794-x64.msu and so on).
    param([AllowEmptyString()][string]$Name)
    $Name -match '(?i)kb(\d{6,8})' -and "KB$($Matches[1])" -in $script:EnablementKbs
}

function Get-WindowsReleaseName {
    # The name the catalog uses in update titles for a Windows build (10.0.26100.x or 26100), or $null when unknown.
    param([Parameter(Mandatory)][string]$Build)
    $n = if ($Build -match '^\d+\.\d+\.(\d+)') { [int]$Matches[1] } elseif ($Build -match '^(\d+)$') { [int]$Matches[1] } else { 0 }
    switch ($n) {
        26300 { 'Windows 11 Version 26H2' }
        26200 { 'Windows 11 Version 25H2' }
        26100 { 'Windows 11 Version 24H2' }
        22631 { 'Windows 11 Version 23H2' }
        22621 { 'Windows 11 Version 22H2' }
        19045 { 'Windows 10 Version 22H2' }
        19044 { 'Windows 10 Version 21H2' }
        17763 { 'Windows 10 Version 1809' }
        default { $null }
    }
}

function Get-CatalogReleaseNames {
    # The release names to search the catalog for, best first. 24H2, 25H2 and 26H2 share one cumulative update (same KB,
    # same .msu): when the catalog has no row titled for the newer release yet, the older release's row is that update.
    param([Parameter(Mandatory)][string]$Release)
    switch ($Release) {
        'Windows 11 Version 26H2' { @($Release, 'Windows 11 Version 25H2') }
        default { @($Release) }
    }
}

function ConvertFrom-CatalogSearch {
    # The result rows of a catalog search page: Id (the update's GUID), Title, Kb and Date (last updated).
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Html)
    # The id is in single quotes on the live page (2026-12) and was in double quotes before: accept both.
    $rows = [regex]::Matches($Html, '<a[^>]*\bid=[''"]([0-9a-fA-F-]{36})_link[''"][^>]*>\s*([^<]+?)\s*</a>')
    foreach ($m in $rows) {
        $id = $m.Groups[1].Value
        $title = [Net.WebUtility]::HtmlDecode($m.Groups[2].Value) -replace '\s+', ' '
        $date = $null
        $d = [regex]::Match($Html, 'id=[''"]' + [regex]::Escape($id) + '_C4_R\d+[''"][^>]*>\s*([^<]+?)\s*<')
        if ($d.Success) {
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParseExact($d.Groups[1].Value, 'M/d/yyyy', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$parsed)) { $date = $parsed }
        }
        [pscustomobject]@{
            Id    = $id
            Title = $title
            Kb    = if ($title -match '\b(KB\d{6,8})\b') { $Matches[1] } else { '' }
            Date  = $date
        }
    }
}

function Select-LatestCumulativeUpdate {
    # The newest regular x64 cumulative update for that release: not a preview, not a Dynamic (setup) update,
    # not .NET, not Server or Arm64. Newest = the "yyyy-MM" in the title, then the catalog date.
    param([AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory)][string]$Release)
    # The catalog writes both "Windows 11 Version 24H2" and "Windows 11, version 24H2".
    $parts = $Release -split ' Version '
    $name = [regex]::Escape($parts[0]) + ',? [Vv]ersion ' + [regex]::Escape($parts[1])
    $pattern = "^(\d{4}-\d{2} )?Cumulative Update for $name for x64-based Systems \(KB\d+\)"
    @($Rows | Where-Object { $_.Title -match $pattern -and $_.Title -notmatch 'Preview|Dynamic|\.NET|Server|arm64' }) |
        Sort-Object @{ Expression = { if ($_.Title -match '^(\d{4}-\d{2})') { $Matches[1] } else { '' } }; Descending = $true },
                    @{ Expression = { if ($_.Date) { $_.Date } else { [datetime]::MinValue } }; Descending = $true } |
        Select-Object -First 1
}

function Select-CumulativeUpdateForBuild {
    # The x64 cumulative update whose title ends with that build, e.g. "2026-12 Cumulative Update for Windows 11,
    # version 26H2 for x64-based Systems (KB5143899) (26300.10253)". Previews count: an image can hold one.
    param([AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory)][string]$Build)
    $pattern = '\(' + [regex]::Escape($Build) + '\)$'
    @($Rows | Where-Object { $_.Title -match $pattern -and $_.Title -match 'Cumulative Update' -and $_.Title -match 'x64' -and
        $_.Title -notmatch 'Dynamic|\.NET|Server|arm64' }) | Select-Object -First 1
}

function Find-CumulativeUpdateForBuild {
    <#
    .SYNOPSIS
        Which monthly cumulative update an image holds, from its build (10.0.26300.10253): Build, Kb, Month ('2026-12'),
        Preview and Title, or $null when the catalog has no update titled with that build (Windows 10 titles have none).
    .DESCRIPTION
        24H2, 25H2 and 26H2 share one update with the same revision (26100.x, 26200.x, 26300.x), so the other two
        names are tried when the image's own has no row. Throws a short message when the catalog cannot be reached.
    #>
    param(
        [Parameter(Mandatory)][string]$Build,
        [scriptblock]$Request = { param($Url, $Body) Invoke-CatalogRequest -Url $Url }
    )
    if ($Build -notmatch '^(?:\d+\.\d+\.)?(\d+)\.(\d+)$') { return $null }
    $major = [int]$Matches[1]; $revision = $Matches[2]
    $family = @(26300, 26200, 26100)
    $majors = if ($major -in $family) { @($major) + @($family | Where-Object { $_ -ne $major }) } else { @($major) }
    foreach ($m in $majors) {
        $query = "$m.$revision"
        try { $html = & $Request "$script:CatalogUrl/Search.aspx?q=$([Uri]::EscapeDataString($query))" $null }
        catch { throw "Could not reach the Microsoft Update Catalog: $($_.Exception.Message)" }
        $row = Select-CumulativeUpdateForBuild -Rows @(ConvertFrom-CatalogSearch -Html "$html") -Build $query
        if ($row) {
            return [pscustomobject]@{
                Build   = "$major.$revision"
                Kb      = $row.Kb
                Month   = $(if ($row.Title -match '^(\d{4}-\d{2})') { $Matches[1] } else { '' })
                Preview = [bool]($row.Title -match 'Preview')
                Title   = $row.Title
            }
        }
    }
    $null
}

function ConvertFrom-CatalogDownloadDialog {
    # The file addresses in the catalog's download dialog. A Windows 11 24H2 and later update can have two .msu files
    # (the checkpoint update and the latest one); both are needed, in the same folder.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Html)
    @([regex]::Matches($Html, "files\[\d+\]\.url\s*=\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value } |
        Where-Object { $uri = $_ -as [uri]; $uri -and $uri.IsAbsoluteUri -and $uri.AbsolutePath -match '\.(msu|cab)$' } | Select-Object -Unique)
}

function Get-UpdatePackageInfo {
    # Use the same package classification for the console, manual selection, history and DISM.
    param([Parameter(Mandatory)][string]$Path)
    $name = [IO.Path]::GetFileName($Path)
    $kb = if ($name -match 'kb(\d{6,8})') { "KB$($Matches[1])" } else { '' }
    $kind = if ($name -match '(?:^|[-_.])ssu(?=[_.-])') { 'SSU' }
            elseif (Test-EnablementPackage -Name $name) { 'Enablement' }
            elseif ($name -match '(?:^|[-_.])(?:ndp\d*|dotnet|net)(?=[_.-])') { '.NET' }
            elseif ($name -match '^windows\d') { 'Windows' }
            else { 'Other' }
    [pscustomobject]@{
        Path = $Path
        Name = $name
        Kind = $kind
        KB = $kb
        KBNumber = if ($kb) { [int]$kb.Substring(2) } else { [int]::MaxValue }
        Order = @{ 'SSU' = 0; 'Windows' = 1; 'Enablement' = 2; '.NET' = 3; 'Other' = 4 }[$kind]
        Cumulative = $kind -eq 'Windows' -and $name -match '^windows(10|11)\.0-kb\d{6,8}-(x64|amd64|arm64|x86)(?=[_.-]).*\.msu$'
    }
}

function Get-CheckpointPlan {
    # KB numbers do not establish supersedence. Only the catalog bundle identifies
    # dependencies, except for the known Windows 11 KB5043080 manual pairing.
    param([AllowEmptyCollection()][string[]]$Paths, [string]$CatalogKb, [string[]]$CatalogFiles,
        [string]$Build, [string]$Architecture)
    $all = @($Paths | Where-Object { $_ } | Select-Object -Unique)
    $arch = switch ("$Architecture") { '9' {'x64'} 'amd64' {'x64'} '12' {'arm64'} '0' {'x86'} default {$Architecture} }
    $release = if ($Build) { Get-WindowsReleaseName -Build $Build }
    $family = if ($release -match '^Windows (\d+) ') { $Matches[1] }
    $items = @($all | ForEach-Object { Get-UpdatePackageInfo -Path $_ } | Sort-Object Order, KBNumber, Name)
    $windows = @(foreach ($item in $items) {
        $name = $item.Name
        # Check known architectures even on .NET and servicing stack packages.
        if ($name -match '(?:^|[-_.])(x64|amd64|arm64|x86)(?=[_.-])') {
            $packageArch = $Matches[1] -replace '^amd64$', 'x64'
            if ($arch -and $packageArch -ne $arch) { throw "Package $name does not match the $arch architecture." }
            $arch = $packageArch
        }
        if ($name -match '^windows(10|11)\.0-') {
            if ($family -and $family -ne $Matches[1]) { throw "Package $name does not match Windows $family." }
            $family = $Matches[1]
        }
        if ($name -match '\.msu$' -and -not $item.Cumulative -and $item.Kind -in 'Other','Windows') {
            throw "Cannot identify $name. Use the original catalog filename to verify the update type."
        }
        if ($item.Cumulative) {
            $item
        } elseif ($name -match 'kb5043080(?!\d)') {
            throw 'Cannot identify the KB5043080 package. Use the original catalog filenames.'
        }
    })
    $target = $null
    $deps = @()
    if ($CatalogKb -and -not $windows) { throw "Could not identify $CatalogKb in the catalog download." }
    if ($windows) {
        $duplicates = @($windows | Group-Object Kb | Where-Object Count -gt 1)
        if ($duplicates) { throw "Multiple copies of $($duplicates.Name -join ', '). Select one file per Windows update." }
        $known = @($windows | Where-Object Kb -eq 'KB5043080')
        if ($known -and ($family -ne '11' -or ($Build -and $Build -notmatch '^(10\.0\.)?26(100|200|300)(\.|$)'))) {
            throw 'KB5043080 requires a compatible Windows 11 24H2, 25H2 or 26H2 image.'
        }
        if ($CatalogKb) {
            $targets = @($windows | Where-Object { $_.Kb -eq $CatalogKb -and $_.Path -in $CatalogFiles })
        } else {
            $targets = @($windows | Where-Object Kb -ne 'KB5043080')
        }
        if ($targets.Count -ne 1 -or $targets[0].Kb -eq 'KB5043080') {
            throw 'Select one target cumulative update. KB5043080 cannot be installed alone. Use Latest update for a catalog bundle.'
        }
        $target = $targets[0].Path
        foreach ($item in $windows) {
            if ($item.Path -eq $target) { continue }
            if ($CatalogKb -and $item.Path -notin $CatalogFiles) {
                throw "Cannot verify $($item.Kb) as a dependency of $CatalogKb. Move unrelated updates out of the Updates folder."
            }
            $deps += $item.Path
        }
    }
    $folder = if ($target) { [IO.Path]::GetDirectoryName($target) }
    [pscustomobject]@{
        Apply = @($items | Where-Object { $_.Path -notin $deps } | ForEach-Object Path)
        Checkpoints = $deps
        Newest = $target
        Together = -not @($deps | Where-Object { [IO.Path]::GetDirectoryName($_) -ne $folder }).Count
    }
}

function Get-FileSha256 {
    # The file's SHA-256 as upper-case hex, or $null when it can't be read. .NET only (WinPE and 5.1 have no extra modules).
    param([Parameter(Mandatory)][string]$Path)
    if (-not [IO.File]::Exists($Path)) { return $null }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try { ([BitConverter]::ToString($sha.ComputeHash($stream))) -replace '-', '' } finally { $stream.Dispose() }
    } catch { $null } finally { $sha.Dispose() }
}

function Test-SameFileContent {
    # True only when both files exist, have the same size and the same SHA-256. The size is checked first, so two
    # different files are told apart without reading them; only same-size files are hashed.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Other)
    if (-not [IO.File]::Exists($Path) -or -not [IO.File]::Exists($Other)) { return $false }
    if ([IO.FileInfo]::new($Path).Length -ne [IO.FileInfo]::new($Other).Length) { return $false }
    $a = Get-FileSha256 -Path $Path
    $a -and $a -eq (Get-FileSha256 -Path $Other)
}

function Select-ManualUpdatePackages {
    <#
    .SYNOPSIS
        With Latest update on, which of the packages picked by hand (every file in the Updates folder) go with the
        catalog's bundle. A Windows cumulative update (windows1x.0-kb...-x64*.msu, checkpoint KB5043080 included) or an
        exact copy of a file the catalog downloaded (same name and same SHA-256) is left out: the catalog's newest update
        replaces it, and DISM refuses a second one (Get-CheckpointPlan). Such a file is usually left over from an earlier
        update that failed. Name and size alone are not enough: two different files can share both.
        Servicing stack, enablement package (26H2 and so on), .NET and other packages are kept.
    .OUTPUTS
        Keep: the paths to add. Skipped: the file names left out.
    #>
    param([AllowEmptyCollection()][string[]]$Paths = @(), [AllowEmptyCollection()][string[]]$CatalogFiles = @())
    # A file with a catalog file's name but other content is ambiguous: kept, so the job refuses it.
    $catalog = @{}
    foreach ($c in @($CatalogFiles | Where-Object { $_ })) { $catalog[[IO.Path]::GetFileName($c).ToLowerInvariant()] = $c }
    $keep = @(); $skipped = @()
    foreach ($p in @($Paths | Where-Object { $_ -and $_ -notin $CatalogFiles })) {
        $name = [IO.Path]::GetFileName($p)
        $key = $name.ToLowerInvariant()
        if ($catalog.ContainsKey($key)) {
            if (Test-SameFileContent -Path $p -Other $catalog[$key]) { $skipped += $name } else { $keep += $p }
            continue
        }
        $isCu = (Get-UpdatePackageInfo -Path $name).Cumulative
        if ($isCu) { $skipped += $name } else { $keep += $p }
    }
    [pscustomobject]@{ Keep = $keep; Skipped = $skipped }
}

function Get-UpdateFileOrder {
    # Stable download order only. The catalog target determines which file DISM receives.
    param([AllowEmptyCollection()][string[]]$Names)
    @($Names | Sort-Object { if ($_ -match 'kb(\d+)') { [int64]$Matches[1] } else { [int64]::MaxValue } }, { $_ })
}

function Invoke-CatalogRequest {
    # GET (no -Body) or form POST to the catalog; returns the page text.
    param([Parameter(Mandatory)][string]$Url, [string]$Body)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    # English titles: the catalog translates them for other languages (a French browser gets "Mise a jour cumulative").
    $headers = @{ 'Accept-Language' = 'en-US' }
    $old = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        if ($PSBoundParameters.ContainsKey('Body')) {
            (Invoke-WebRequest -Uri $Url -Method Post -Body $Body -ContentType 'application/x-www-form-urlencoded' -Headers $headers -UseBasicParsing -TimeoutSec 120).Content
        } else {
            (Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec 120).Content
        }
    } finally { $ProgressPreference = $old }
}

function Find-LatestCumulativeUpdate {
    <#
    .SYNOPSIS
        The newest cumulative update for a Windows build: Title, Kb, Release and Urls (one or more .msu files).
    .DESCRIPTION
        Throws a short message when the build is not one the tool knows, the catalog cannot be reached or the
        update is not found; the caller then tells the operator to download it by hand. -Request is for tests.
    #>
    param(
        [Parameter(Mandatory)][string]$Build,
        [scriptblock]$Request = { param($Url, $Body) if ($null -ne $Body) { Invoke-CatalogRequest -Url $Url -Body $Body } else { Invoke-CatalogRequest -Url $Url } }
    )
    $release = Get-WindowsReleaseName -Build $Build
    if (-not $release) { throw "Windows build $Build is not one the tool knows." }
    $best = $null; $rowCount = 0
    foreach ($name in @(Get-CatalogReleaseNames -Release $release)) {
        $query = [Uri]::EscapeDataString("Cumulative Update for $name for x64-based Systems")
        try { $html = & $Request "$script:CatalogUrl/Search.aspx?q=$query" $null }
        catch { throw "Could not reach the Microsoft Update Catalog: $($_.Exception.Message)" }
        $rows = @(ConvertFrom-CatalogSearch -Html "$html")
        $rowCount += $rows.Count
        $best = Select-LatestCumulativeUpdate -Rows $rows -Release $name
        if ($best) { break }
    }
    # No row at all means the page itself was not understood (Microsoft changed its layout), not a missing update.
    if (-not $best -and -not $rowCount) { throw 'The Microsoft Update Catalog page could not be read (its layout may have changed).' }
    if (-not $best) { throw "No cumulative update for $release found in the Microsoft Update Catalog." }

    $ids = '[{"size":0,"languages":"","uidInfo":"' + $best.Id + '","updateID":"' + $best.Id + '"}]'
    try { $dialog = & $Request "$script:CatalogUrl/DownloadDialog.aspx" ('updateIDs=' + [Uri]::EscapeDataString($ids)) }
    catch { throw "Could not read the download links of $($best.Kb): $($_.Exception.Message)" }
    $urls = @(ConvertFrom-CatalogDownloadDialog -Html "$dialog")
    if (-not $urls) { throw "The Microsoft Update Catalog gave no download link for $($best.Kb)." }
    [pscustomobject]@{ Title = $best.Title; Kb = $best.Kb; Release = $release; Urls = $urls }
}

function Get-VerifiedCacheHash {
    # Only reuse files covered by a prior download record. Nonempty partial files are unsafe.
    param([string]$Path, $Record)
    $name = [IO.Path]::GetFileName($Path)
    if (-not $Record.hashes -or $name -notin $Record.files) { return }
    $expected = $Record.hashes.PSObject.Properties[$name].Value
    if ($expected -notmatch '^[0-9a-f]{64}$' -or -not [IO.File]::Exists($Path) -or [IO.FileInfo]::new($Path).Length -le 0) { return }
    $actual = Get-FileSha256 -Path $Path
    if ($actual -and $actual -eq $expected) { $actual }
}

function Save-CatalogFile {
    # BITS for big files, Invoke-WebRequest where BITS is not available. Downloads to .part and renames, so an
    # interrupted download is never taken for a finished one.
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Destination)
    $part = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Destination), ([IO.Path]::GetRandomFileName() + '.part'))
    try {
        $done = $false
        if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
            try {
                Start-BitsTransfer -Source $Url -Destination $part -DisplayName ([IO.Path]::GetFileName($Destination)) -ErrorAction Stop
                $done = $true
            } catch { }
        }
        if (-not $done) {
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $Url -OutFile $part -UseBasicParsing -ErrorAction Stop
        }
        if (-not [IO.File]::Exists($part) -or [IO.FileInfo]::new($part).Length -eq 0) { throw "Empty or missing download for $Destination." }
        # Catalog names commonly include a SHA-1 or SHA-256 digest. Check it before replacing any existing file.
        if ([IO.Path]::GetFileName($Destination) -match '_([a-f0-9]{40}|[a-f0-9]{64})\.(msu|cab)$') {
            $expected = $Matches[1]
            $algorithm = if ($expected.Length -eq 40) { 'SHA1' } else { 'SHA256' }
            if ((Get-FileHash -LiteralPath $part -Algorithm $algorithm -ErrorAction Stop).Hash -ne $expected) {
                throw "Download checksum mismatch for $Destination."
            }
        }
        Move-Item -LiteralPath $part -Destination $Destination -Force -ErrorAction Stop
    } finally {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    }
}

function Save-LatestCumulativeUpdate {
    <#
    .SYNOPSIS
        Downloads the newest cumulative update for a build into a folder (the content root's Updates folder) and
        returns the update with Files: the full paths, in the order to apply them.
    .DESCRIPTION
        Files matching the saved SHA-256 are reused. -Find and -Download are for tests.
    #>
    param(
        [Parameter(Mandatory)][string]$Build,
        [Parameter(Mandatory)][string]$Folder,
        [scriptblock]$Find = { param($Build) Find-LatestCumulativeUpdate -Build $Build },
        [scriptblock]$Download = { param($Url, $Path) Save-CatalogFile -Url $Url -Destination $Path },
        [scriptblock]$OnFile = { param($Name, $Number, $Count) }
    )
    $update = & $Find $Build
    [void][IO.Directory]::CreateDirectory($Folder)
    $names = @(Get-UpdateFileOrder -Names @($update.Urls | ForEach-Object { [IO.Path]::GetFileName(([Uri]$_).AbsolutePath) }))
    if (-not $names -or -not $update.Kb) { throw 'The catalog did not return a complete update.' }
    # Never replace a usable cache record with an unrelated or incomplete download.
    $null = Get-CheckpointPlan -Paths $names -CatalogFiles $names -CatalogKb $update.Kb -Build $Build -Architecture x64
    $recordPath = Get-SavedUpdatePath -Build $Build -Folder $Folder
    $prior = try { [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json -ErrorAction Stop } catch { $null }
    $hashes = @{}
    $files = @()
    $i = 0
    foreach ($name in $names) {
        $i++
        $path = [IO.Path]::Combine($Folder, $name)
        $hash = Get-VerifiedCacheHash -Path $path -Record $prior
        if (-not $hash) {
            & $OnFile $name $i $names.Count
            $url = @($update.Urls | Where-Object { [IO.Path]::GetFileName(([Uri]$_).AbsolutePath) -eq $name })[0]
            & $Download $url $path
            if (-not [IO.File]::Exists($path) -or [IO.FileInfo]::new($path).Length -eq 0) { throw "Empty or missing download for $name." }
            $hash = Get-FileSha256 -Path $path
            if (-not $hash) { throw "Could not read the downloaded package $name." }
        }
        $hashes[$name] = $hash
        $files += $path
    }
    # What was downloaded for this release, for the day the catalog can't be read (Get-SavedCumulativeUpdate).
    $record = [pscustomobject]@{ kb = "$($update.Kb)"; title = "$(if ($update.PSObject.Properties['Title']) { $update.Title })"; files = @($names); hashes = $hashes; saved = (Get-Date).ToString('yyyy-MM-dd') }
    try { Save-JsonFile -Path $recordPath -InputObject $record -Depth 3 -NoBom }
    catch { Write-Warning "Could not save the update list for $Build. $($_.Exception.Message)" }
    $update | Add-Member -NotePropertyName Files -NotePropertyValue $files -PassThru
}

function Get-SavedUpdatePath {
    # One record per Windows release in the cache directory. The revision changes with each update.
    param([Parameter(Mandatory)][string]$Build, [Parameter(Mandatory)][string]$Folder)
    $release = (@("$Build" -split '\.') | Select-Object -First 3) -join '.'
    [IO.Path]::Combine($Folder, "latest-$release.json")
}

function Get-SavedCumulativeUpdate {
    <#
    .SYNOPSIS
        The cumulative update last downloaded for this build's release, when the catalog can't be read now:
        { Kb, Title, Saved, Files } with the full paths in apply order, or $null when there is none or a
        file is missing, unverified or damaged.
    #>
    param([Parameter(Mandatory)][string]$Build, [Parameter(Mandatory)][string]$Folder)
    $path = Get-SavedUpdatePath -Build $Build -Folder $Folder
    if (-not [IO.File]::Exists($path)) { return $null }
    $r = try { [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { return $null }
    if ($r.kb -notmatch '^KB\d+$' -or @($r.files | Where-Object { $_ -notmatch '^[^\\/:]+\.(msu|cab)$' }).Count) { return $null }
    $files = @(@($r.files) | Where-Object { $_ } | ForEach-Object { [IO.Path]::Combine($Folder, "$_") })
    if (-not $files) { return $null }
    foreach ($file in $files) {
        if (-not (Get-VerifiedCacheHash -Path $file -Record $r)) { return $null }
    }
    try { $null = Get-CheckpointPlan -Paths $files -CatalogFiles $files -CatalogKb $r.kb -Build $Build -Architecture x64 }
    catch { return $null }
    [pscustomobject]@{ Kb = "$($r.kb)"; Title = "$($r.title)"; Saved = "$($r.saved)"; Files = $files }
}

function Remove-AppliedUpdateFiles {
    <#
    .SYNOPSIS
        After an update worked, deletes the update files it added from the Updates folder (the
        4 GB .msu stayed there, and the dialog adds every file in that folder again next time). Files outside -Folder
        are left alone. A latest-<build>.json whose files are now gone is deleted too. Returns the names deleted; a
        file that can't be deleted (open elsewhere) is skipped and listed in Failed.
    #>
    param([Parameter(Mandatory)][string]$Folder, [string[]]$Paths = @())
    $root = [IO.Path]::GetFullPath($Folder).TrimEnd('\', '/')
    $deleted = @(); $failed = @()
    foreach ($p in @($Paths | Where-Object { $_ } | Select-Object -Unique)) {
        $full = [IO.Path]::GetFullPath($p)
        if ([IO.Path]::GetExtension($full) -notin '.msu', '.cab') { continue }
        if ([IO.Path]::GetDirectoryName($full).TrimEnd('\', '/') -ne $root -or -not [IO.File]::Exists($full)) { continue }
        try { [IO.File]::Delete($full); $deleted += [IO.Path]::GetFileName($full) }
        catch { $failed += [IO.Path]::GetFileName($full) }
    }
    if ($deleted -and [IO.Directory]::Exists($root)) {
        foreach ($json in [IO.Directory]::GetFiles($root, 'latest-*.json')) {
            $r = try { [IO.File]::ReadAllText($json) | ConvertFrom-Json } catch { $null }
            $names = @(if ($r) { @($r.files) | Where-Object { $_ } })
            if (-not @($names | Where-Object { $_ -in $deleted }).Count) { continue }
            if (@($names | Where-Object { [IO.File]::Exists([IO.Path]::Combine($root, "$_")) }).Count -eq 0) {
                try { [IO.File]::Delete($json); $deleted += [IO.Path]::GetFileName($json) } catch { $failed += [IO.Path]::GetFileName($json) }
            }
        }
    }
    [pscustomobject]@{ Deleted = $deleted; Failed = $failed }
}

Export-ModuleMember -Function Get-WindowsReleaseName, Test-EnablementPackage, Get-UpdatePackageInfo, Get-CheckpointPlan, Select-ManualUpdatePackages, Get-FileSha256, Test-SameFileContent, ConvertFrom-CatalogSearch, Select-LatestCumulativeUpdate, ConvertFrom-CatalogDownloadDialog,
    Get-UpdateFileOrder, Find-LatestCumulativeUpdate, Select-CumulativeUpdateForBuild, Find-CumulativeUpdateForBuild, Save-LatestCumulativeUpdate, Get-SavedCumulativeUpdate, Remove-AppliedUpdateFiles
