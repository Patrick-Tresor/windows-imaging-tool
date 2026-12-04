# The content service: WinPE loads the deployment content over HTTP from a small service on the server that holds the
# content root, instead of mapping the share. For networks that let a PC reach the server but drop file sharing
# (TCP 445) from PCs that are not in Windows yet, such as a bench port or a guest VLAN.
#
# Server (ContentService.ps1, a SYSTEM task made by Install-ContentService.ps1): answers on one TCP port (8080 by
# default). Read only: Images, Drivers, Applications, Tasks, AnswerFiles, LanguagePacks and a few config files, never
# config\secrets. Writes only into Status and Logs (the dashboard and the deploy logs). Takes reimage jobs for WinPE.
# Every request is signed with the content root's answer file key (HMAC-SHA256), which the boot image already has:
# nothing new to set up, and a PC without the key gets nothing.
#
# WinPE (Deploy-Image.ps1): Connect-ContentService, then Sync-ContentServiceMirror copies the small files (answer
# files, config, app.json, task.json...) to X:\HttpContent and leaves an empty file for each big one, so the deploy
# reads its content as from a share. Once the disk is partitioned, Get-ContentServiceItem downloads the big files the
# deploy uses (the image, the driver pack, applications, tasks, language packs) onto the new Windows partition, the
# way Configuration Manager downloads content to the disk before it applies it.
# PowerShell 5.1 compatible; the protocol and the mirror work off Windows, for the tests.

$script:ReadFolders = @('Images', 'Drivers', 'Applications', 'Tasks', 'AnswerFiles', 'LanguagePacks')
$script:ConfigFiles = @('deploy-settings.json', 'driver-catalog.json', 'agent-public-key.xml')
$script:WriteFolders = @('Status', 'Logs')
$script:EagerBytes = 256KB          # a file at most this big with an extension below is copied to X: right away
$script:EagerTotal = 24MB           # X: is a RAM disk with little room: past this, small files wait like big ones
$script:EagerExtensions = @('.json', '.xml', '.txt')
$script:MaxUpload = 64MB
$script:SkewHours = 24              # WinPE's clock can be hours off (see Receive-ReimageJob)
$script:Http = $null                # WinPE: { Url, Key, Mirror, Lazy, Sizes }

#region Shared: paths and signatures

function ConvertTo-ContentRelativePath {
    # 'Images/W11.wim' -> 'Images\W11.wim'. Throws on anything that could leave the content root (.., a drive, a
    # device name, characters Windows refuses).
    param([AllowEmptyString()][string]$Path)
    $p = ("$Path" -replace '/', '\').Trim().Trim('\')
    if (-not $p) { return '' }
    foreach ($seg in $p -split '\\') {
        if ($seg -in '', '.', '..' -or $seg -match '[:*?"<>|\x00-\x1f]' -or $seg -ne $seg.Trim() -or $seg.EndsWith('.')) { throw "Not a content path: $Path" }
        if ($seg -match '^(?i)(con|prn|aux|nul|com\d|lpt\d)(\..*)?$') { throw "Not a content path: $Path" }
    }
    $p
}

function Test-ContentServicePath {
    # Whether the service may read (or with -Write, write) this content path. Never config\secrets.
    param([AllowEmptyString()][string]$Path, [switch]$Write)
    $p = try { ConvertTo-ContentRelativePath $Path } catch { return $false }
    if (-not $p) { return $false }
    $parts = @($p -split '\\')
    $top = $parts[0]
    if ($Write) {
        if ($script:WriteFolders -notcontains $top -or $parts.Count -lt 2) { return $false }
        # Agents and their signed jobs are the console's business, not WinPE's.
        if ($top -eq 'Status' -and $parts[1] -eq 'Agents') { return $false }
        return $true
    }
    if ($script:ReadFolders -contains $top) { return $true }
    ($top -eq 'config' -and $parts.Count -eq 2 -and $script:ConfigFiles -contains $parts[1])
}

function Get-ContentServiceKeyBytes {
    # The HMAC key: the second half of the answer file key (SecretVault.psm1 keeps the first half for AES).
    param([Parameter(Mandatory)][string]$Key)
    $b = try { [Convert]::FromBase64String("$Key".Trim()) } catch { $null }
    if (-not $b -or $b.Length -ne 64) { throw 'The answer file key is not valid (answer-key.txt must hold 64 bytes in base64).' }
    [byte[]]($b[32..63])
}

function Get-ContentServiceRequestText {
    # What a request signs: its method, operation, content path and extra values, one per line.
    param([string]$Method, [string]$Op, [string]$Path, [string]$Extra, [string]$Stamp)
    "{0}`n{1}`n{2}`n{3}`n{4}" -f "$Method".ToUpperInvariant(), "$Op".ToLowerInvariant(), "$Path".ToLowerInvariant(), "$Extra", "$Stamp"
}

function New-ContentServiceAuth {
    # The X-Imaging-Auth header: '<UTC time> <base64 HMAC-SHA256>'.
    param([Parameter(Mandatory)][string]$Key, [string]$Method = 'GET', [string]$Op, [string]$Path, [string]$Extra, [datetime]$Now = (Get-Date))
    $stamp = $Now.ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $h = New-Object Security.Cryptography.HMACSHA256 (, (Get-ContentServiceKeyBytes $Key))
    try { $sig = $h.ComputeHash([Text.Encoding]::UTF8.GetBytes((Get-ContentServiceRequestText $Method $Op $Path $Extra $stamp))) } finally { $h.Dispose() }
    "$stamp $([Convert]::ToBase64String($sig))"
}

function Test-ContentServiceAuth {
    # True when the header was made with this key for this request, within SkewHours of now.
    param([Parameter(Mandatory)][string]$Key, [string]$Method, [string]$Op, [string]$Path, [string]$Extra, [string]$Header, [datetime]$Now = (Get-Date))
    if ("$Header" -notmatch '^(\d{8}T\d{6}Z) ([A-Za-z0-9+/=]+)$') { return $false }
    $stamp = $Matches[1]; $given = $Matches[2]
    $when = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($stamp, 'yyyyMMddTHHmmssZ', [Globalization.CultureInfo]::InvariantCulture,
        ([Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal), [ref]$when)) { return $false }
    if ([Math]::Abs(($Now.ToUniversalTime() - $when).TotalHours) -gt $script:SkewHours) { return $false }
    $h = New-Object Security.Cryptography.HMACSHA256 (, (Get-ContentServiceKeyBytes $Key))
    try { $want = $h.ComputeHash([Text.Encoding]::UTF8.GetBytes((Get-ContentServiceRequestText $Method $Op $Path $Extra $stamp))) } finally { $h.Dispose() }
    $got = try { [Convert]::FromBase64String($given) } catch { return $false }
    if ($got.Length -ne $want.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $want.Length; $i++) { $diff = $diff -bor ($want[$i] -bxor $got[$i]) }
    $diff -eq 0
}

function Get-ContentServicePort {
    # The port in http://server:8080 (80 when none), or 0 for something that is not an http URL.
    param([string]$Url)
    $u = $null
    if (-not [Uri]::TryCreate("$Url".Trim(), [UriKind]::Absolute, [ref]$u) -or $u.Scheme -ne 'http') { return 0 }
    $u.Port
}

function Get-ContentServiceUrlProblem {
    # Why the Deploy Settings' content service address can't be used, or '' (empty is fine: no service).
    param([string]$Url)
    $t = "$Url".Trim()
    if (-not $t) { return '' }
    $u = $null
    if (-not [Uri]::TryCreate($t, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -ne 'http' -or -not $u.Host) {
        return 'Content service must look like http://SERVER01:8080 (http, the server, the port).'
    }
    if ($u.AbsolutePath -ne '/' -or $u.Query) { return 'Content service is only http://SERVER:PORT, with no folder after it.' }
    ''
}

#endregion

#region Server

function Get-ContentTree {
    <#
    .SYNOPSIS
        Server: the folders and files under a content path, as rows { p (path under the content root); s (bytes); d
        (folder) }. Under Drivers only folders, .wim packs and one .inf per folder are listed unless -Full: WinPE only
        needs to know which packs exist until it downloads one.
    #>
    param([Parameter(Mandatory)][string]$Root, [AllowEmptyString()][string]$Path, [switch]$Full)
    $rel = ConvertTo-ContentRelativePath $Path
    $base = if ($rel) { [IO.Path]::Combine($Root, ($rel -replace '\\', [IO.Path]::DirectorySeparatorChar)) } else { $Root }
    $rows = [Collections.Generic.List[object]]::new()
    if ([IO.File]::Exists($base)) {
        $rows.Add([pscustomobject]@{ p = $rel; s = (New-Object IO.FileInfo $base).Length; d = $false })
        return $rows.ToArray()
    }
    if (-not [IO.Directory]::Exists($base)) { return }
    $drivers = -not $Full -and ($rel -split '\\')[0] -eq 'Drivers'
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($base)
    $sep = [IO.Path]::DirectorySeparatorChar
    while ($stack.Count) {
        $dir = $stack.Pop()
        $infListed = $false
        foreach ($d in [IO.Directory]::GetDirectories($dir)) {
            $rows.Add([pscustomobject]@{ p = (Join-ContentServiceRel $rel $d.Substring($base.Length)); s = 0; d = $true })
            $stack.Push($d)
        }
        foreach ($f in [IO.Directory]::GetFiles($dir)) {
            if ($drivers) {
                $ext = [IO.Path]::GetExtension($f).ToLowerInvariant()
                if ($ext -eq '.inf' -and -not $infListed) { $infListed = $true }
                elseif ($ext -ne '.wim') { continue }
            }
            $rows.Add([pscustomobject]@{ p = (Join-ContentServiceRel $rel $f.Substring($base.Length)); s = (New-Object IO.FileInfo $f).Length; d = $false })
        }
    }
    $rows.ToArray()
}

function Join-ContentServiceRel([string]$Rel, [string]$Tail) {
    $t = ($Tail -replace '/', '\').Trim('\')
    if ($Rel) { "$Rel\$t" } else { $t }
}

function Get-ContentServiceLocalPath([string]$Root, [string]$Rel) {
    [IO.Path]::Combine($Root, ($Rel -replace '\\', [IO.Path]::DirectorySeparatorChar))
}

function Send-ContentServiceText($Response, [int]$Code, [string]$Text, [string]$Type = 'text/plain; charset=utf-8') {
    $bytes = [Text.Encoding]::UTF8.GetBytes("$Text")
    $Response.StatusCode = $Code
    $Response.ContentType = $Type
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-ContentServiceFileBody($Request, $Response, [string]$File) {
    # The file, or the part a Range: bytes=N- header asks for (WinPE resumes a download cut short).
    $fs = [IO.File]::Open($File, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $len = $fs.Length
        $start = [int64]0
        $range = "$($Request.Headers['Range'])"
        if ($range -match '^bytes=(\d+)-$' -and [int64]$Matches[1] -lt $len) {
            $start = [int64]$Matches[1]
            $Response.StatusCode = 206
            $Response.AddHeader('Content-Range', "bytes $start-$($len - 1)/$len")
        } else { $Response.StatusCode = 200 }
        $Response.ContentType = 'application/octet-stream'
        $Response.ContentLength64 = $len - $start
        [void]$fs.Seek($start, 'Begin')
        $buf = New-Object byte[] (1MB)
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) { $Response.OutputStream.Write($buf, 0, $n) }
    } finally { $fs.Dispose() }
}

function Invoke-ContentServiceHandler {
    <#
    .SYNOPSIS
        Server: answers one request. GET ping | tree | file | wiminfo, PUT file (Status and Logs only), POST claim (a
        reimage job for a serial). Returns a line for the service's log.
    #>
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][string]$Root, [scriptblock]$ImageSize, [datetime]$Now = (Get-Date))
    $req = $Context.Request; $res = $Context.Response
    $op = $req.Url.AbsolutePath.Trim('/').ToLowerInvariant()
    $path = "$($req.QueryString['path'])"
    $line = "$($req.RemoteEndPoint.Address) $($req.HttpMethod) $op $path"
    try {
        $keyFile = [IO.Path]::Combine($Root, 'config', 'secrets', 'answer-key.txt')
        if (-not [IO.File]::Exists($keyFile)) { Send-ContentServiceText $res 503 'This content root has no answer file key yet (config\secrets\answer-key.txt): open it in the console once.'; return "$line -> 503 no key" }
        $key = ([IO.File]::ReadAllText($keyFile)).Trim()
        $extra = switch ($op) { 'wiminfo' { "$($req.QueryString['index'])" } 'claim' { "$($req.QueryString['serial'])|$($req.QueryString['uuid'])" } default { '' } }
        if (-not (Test-ContentServiceAuth -Key $key -Method $req.HttpMethod -Op $op -Path $path -Extra $extra -Header $req.Headers['X-Imaging-Auth'] -Now $Now)) {
            Send-ContentServiceText $res 401 'Not signed with this content root''s answer file key (or the PC clock is more than a day off). Rebuild the stick from this content root.'
            return "$line -> 401"
        }
        switch ("$($req.HttpMethod) $op") {
            'GET ping' {
                Send-ContentServiceText $res 200 (ConvertTo-Json -Compress -InputObject ([pscustomobject]@{ ok = $true; service = 'imaging-content'; root = [IO.Path]::GetFileName($Root.TrimEnd('\', '/')) })) 'application/json'
                return "$line -> 200"
            }
            'GET tree' {
                if ($path -and -not (Test-ContentServicePath $path)) { Send-ContentServiceText $res 403 'Not shared by the content service.'; return "$line -> 403" }
                $rows = @(Get-ContentTree -Root $Root -Path $path -Full:($req.QueryString['full'] -eq '1'))
                Send-ContentServiceText $res 200 (ConvertTo-Json -Compress -Depth 3 -InputObject @($rows)) 'application/json'
                return "$line -> 200 ($($rows.Count) entries)"
            }
            'GET file' {
                if (-not (Test-ContentServicePath $path)) { Send-ContentServiceText $res 403 'Not shared by the content service.'; return "$line -> 403" }
                $file = Get-ContentServiceLocalPath $Root (ConvertTo-ContentRelativePath $path)
                if (-not [IO.File]::Exists($file)) { Send-ContentServiceText $res 404 'No such file.'; return "$line -> 404" }
                Send-ContentServiceFileBody $req $res $file
                return "$line -> $($res.StatusCode)"
            }
            'GET wiminfo' {
                if (-not (Test-ContentServicePath $path)) { Send-ContentServiceText $res 403 'Not shared by the content service.'; return "$line -> 403" }
                $file = Get-ContentServiceLocalPath $Root (ConvertTo-ContentRelativePath $path)
                if (-not [IO.File]::Exists($file)) { Send-ContentServiceText $res 404 'No such file.'; return "$line -> 404" }
                $index = 1; [void][int]::TryParse("$($req.QueryString['index'])", [ref]$index)
                $size = [int64]0
                try { $size = if ($ImageSize) { [int64](& $ImageSize $file $index) } else { [int64](Get-WindowsImage -ImagePath $file -Index $index -ErrorAction Stop).ImageSize } } catch { $size = 0 }
                Send-ContentServiceText $res 200 (ConvertTo-Json -Compress -InputObject ([pscustomobject]@{ size = $size })) 'application/json'
                return "$line -> 200 ($size)"
            }
            'PUT file' {
                if (-not (Test-ContentServicePath $path -Write)) { Send-ContentServiceText $res 403 'The content service only writes into Status and Logs.'; return "$line -> 403" }
                if ($req.ContentLength64 -gt $script:MaxUpload) { Send-ContentServiceText $res 413 'Too big.'; return "$line -> 413" }
                $file = Get-ContentServiceLocalPath $Root (ConvertTo-ContentRelativePath $path)
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
                # Written next to it, then swapped in: the console never reads half a status file.
                $tmp = "$file.$([guid]::NewGuid().ToString('N')).tmp"
                $fs = [IO.File]::Create($tmp)
                try { $req.InputStream.CopyTo($fs) } finally { $fs.Dispose() }
                if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
                [IO.File]::Move($tmp, $file)
                Send-ContentServiceText $res 200 'Saved.'
                return "$line -> 200"
            }
            'POST claim' {
                $serial = "$($req.QueryString['serial'])"; $uuid = "$($req.QueryString['uuid'])"
                $notes = [Collections.Generic.List[string]]::new()
                $job = Receive-ReimageJob -ContentRoot $Root -Serial $serial -Uuid $uuid -Now $Now -OnNote { param($m) $notes.Add($m) }
                if ($job) {
                    Send-ContentServiceText $res 200 (ConvertTo-Json -Compress -Depth 6 -InputObject $job) 'application/json'
                    return "$line -> 200 job for $serial"
                }
                Send-ContentServiceText $res 200 (ConvertTo-Json -Compress -InputObject ([pscustomobject]@{ job = $null; notes = @($notes) })) 'application/json'
                return "$line -> 200 no job$(if ($notes.Count) { " ($($notes -join ' '))" })"
            }
            default { Send-ContentServiceText $res 404 'Unknown request.'; return "$line -> 404" }
        }
    } catch {
        try { Send-ContentServiceText $res 500 "Error: $($_.Exception.Message)" } catch { }
        return "$line -> 500 $($_.Exception.Message)"
    } finally {
        try { $res.OutputStream.Close() } catch { }
        try { $res.Close() } catch { }
    }
}

function Get-ContentServiceInstallerFiles {
    # What Install-ContentService.ps1 copies onto the server: the service and the modules it loads.
    @('ContentService.ps1', 'ContentService.psm1', 'RemoteReimage.psm1', 'JsonFile.psm1', 'AnswerFile.psm1', 'AppPack.psm1', 'LibraryPack.psm1',
      'Install-ContentService.ps1', 'Install-ContentService.cmd')
}

function Publish-ContentServiceInstaller {
    <#
    .SYNOPSIS
        Console: puts the content service and its installer in <content root>\ContentService with contentservice.json
        (the port). On the server, run Install-ContentService.cmd from there as administrator once.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$SourceDir, [Parameter(Mandatory)][int]$Port)
    $folder = [IO.Path]::Combine($ContentRoot, 'ContentService')
    [void][IO.Directory]::CreateDirectory($folder)
    foreach ($f in Get-ContentServiceInstallerFiles) {
        $src = [IO.Path]::Combine($SourceDir, $f); $dst = [IO.Path]::Combine($folder, $f)
        $si = New-Object IO.FileInfo $src; $di = New-Object IO.FileInfo $dst
        if ($di.Exists -and $di.Length -eq $si.Length -and $di.LastWriteTimeUtc -eq $si.LastWriteTimeUtc) { continue }
        [IO.File]::Copy($src, $dst, $true)
    }
    $cfg = [IO.Path]::Combine($folder, 'contentservice.json')
    $json = ConvertTo-Json -InputObject ([pscustomobject]@{ port = $Port })
    $old = try { [IO.File]::ReadAllText($cfg) } catch { $null }
    if ($old -ne $json) { [IO.File]::WriteAllText($cfg, $json) }
    $folder
}

#endregion

#region WinPE

function Invoke-ContentServiceRequest {
    <#
    .SYNOPSIS
        WinPE: one signed request. Returns the body as text, or with -OutFile writes it there (appending from -Offset,
        a resumed download) and returns the HTTP status. OnProgress gets (bytes written so far, total bytes or 0).
    #>
    param(
        [Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Key,
        [string]$Method = 'GET', [Parameter(Mandatory)][string]$Op, [string]$Path = '', [hashtable]$Query = @{}, [string]$Extra = '',
        [byte[]]$Body, [string]$OutFile, [int64]$Offset = 0, [scriptblock]$OnProgress, [int]$TimeoutSec = 30
    )
    $q = @("path=$([Uri]::EscapeDataString($Path))") + @($Query.Keys | Sort-Object | ForEach-Object { "$_=$([Uri]::EscapeDataString("$($Query[$_])"))" })
    $uri = "$($Url.TrimEnd('/'))/$Op`?$($q -join '&')"
    $r = [Net.HttpWebRequest]::Create($uri)
    $r.Method = $Method
    $r.Timeout = $TimeoutSec * 1000
    $r.ReadWriteTimeout = [Math]::Max(60, $TimeoutSec) * 1000
    $r.Proxy = $null
    $r.KeepAlive = $false
    $r.Headers['X-Imaging-Auth'] = New-ContentServiceAuth -Key $Key -Method $Method -Op $Op -Path $Path -Extra $Extra
    if ($Offset -gt 0) { $r.AddRange($Offset) }
    if ($null -ne $Body) {
        $r.ContentType = 'application/octet-stream'
        $r.ContentLength = $Body.Length
        $s = $r.GetRequestStream()
        try { $s.Write($Body, 0, $Body.Length) } finally { $s.Dispose() }
    } elseif ($Method -in 'PUT', 'POST') { $r.ContentLength = 0 }
    $resp = $null
    try { $resp = $r.GetResponse() }
    catch {
        # PowerShell wraps the WebException of a .NET method call: find it.
        $we = $_.Exception
        while ($we -and -not ($we -is [Net.WebException])) { $we = $we.InnerException }
        if (-not $we) { throw }
        $er = $we.Response
        if ($er) {
            $httpCode = [int]$er.StatusCode
            $text = try { (New-Object IO.StreamReader $er.GetResponseStream()).ReadToEnd() } catch { '' } finally { $er.Close() }
            $e = New-Object Exception "Content service: HTTP $httpCode $text".Trim()
            $e.Data['HttpCode'] = $httpCode
            throw $e
        }
        throw (New-Object Exception "Content service at $Url not reached: $($we.Message)")
    }
    try {
        $stream = $resp.GetResponseStream()
        if (-not $OutFile) { return (New-Object IO.StreamReader $stream).ReadToEnd() }
        $code = [int]$resp.StatusCode
        $total = if ($resp.ContentLength -ge 0) { $resp.ContentLength + $(if ($code -eq 206) { $Offset } else { 0 }) } else { 0 }
        $mode = if ($code -eq 206 -and $Offset -gt 0) { 'Append' } else { 'Create' }
        $done = if ($mode -eq 'Append') { $Offset } else { [int64]0 }
        $fs = [IO.File]::Open($OutFile, $mode, 'Write', 'Read')
        try {
            $buf = New-Object byte[] (1MB)
            $last = [Diagnostics.Stopwatch]::StartNew()
            while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
                $fs.Write($buf, 0, $n)
                $done += $n
                if ($OnProgress -and $last.ElapsedMilliseconds -ge 1000) { $last.Restart(); & $OnProgress $done $total }
            }
        } finally { $fs.Dispose() }
        if ($OnProgress) { & $OnProgress $done $total }
        $code
    } finally { $resp.Close() }
}

function Connect-ContentService {
    <#
    .SYNOPSIS
        WinPE: whether the content service answers and takes this boot image's key. Returns { Ok; Message }. When it
        works, the next calls (Sync-ContentServiceMirror...) use it.
    #>
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Key, [string]$MirrorRoot = 'X:\HttpContent', [int]$TimeoutSec = 8)
    try {
        $text = Invoke-ContentServiceRequest -Url $Url -Key $Key -Op 'ping' -TimeoutSec $TimeoutSec
        $p = $text | ConvertFrom-Json
        if (-not $p.ok) { return [pscustomobject]@{ Ok = $false; Message = "$Url answered, but not as the content service" } }
        $script:Http = [pscustomobject]@{ Url = $Url.TrimEnd('/'); Key = $Key; Mirror = $MirrorRoot.TrimEnd('\', '/'); Lazy = @{}; Downloaded = @{} }
        [pscustomobject]@{ Ok = $true; Message = "content service at $Url ($($p.root))" }
    } catch {
        $script:Http = $null
        [pscustomobject]@{ Ok = $false; Message = $_.Exception.Message }
    }
}

function Test-ContentServiceMode { [bool]$script:Http }

function Disconnect-ContentService { $script:Http = $null }

function Get-ContentServiceTree([string]$Path, [switch]$Full) {
    $h = $script:Http
    $q = @{}; if ($Full) { $q.full = '1' }
    $text = Invoke-ContentServiceRequest -Url $h.Url -Key $h.Key -Op 'tree' -Path $Path -Query $q
    @(if ("$text".Trim()) { $text | ConvertFrom-Json | ForEach-Object { $_ } })
}

function Test-ContentServiceEager {
    # Whether a file is copied to X: by Sync-ContentServiceMirror (small, read before the disk is erased).
    param([Parameter(Mandatory)][string]$RelativePath, [int64]$Size)
    $top = ($RelativePath -split '\\')[0]
    if ($top -eq 'config') { return $true }
    if ($top -eq 'Drivers') { return $false }
    if ($top -eq 'AnswerFiles') { return $Size -le 4MB }
    $Size -le $script:EagerBytes -and $script:EagerExtensions -contains [IO.Path]::GetExtension($RelativePath).ToLowerInvariant()
}

function Get-ContentServiceFile {
    # Downloads one content file to -Destination, resuming after a cut (5 tries). OnProgress: (done, total).
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination, [int64]$Size = -1, [scriptblock]$OnProgress, [int]$Tries = 5, [scriptblock]$Sleep = { Start-Sleep -Seconds 5 })
    $h = $script:Http
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Destination))
    if ([IO.File]::Exists($Destination)) { [IO.File]::Delete($Destination) }
    for ($try = 1; ; $try++) {
        $have = if ([IO.File]::Exists($Destination)) { (New-Object IO.FileInfo $Destination).Length } else { [int64]0 }
        try {
            if ($Size -ge 0 -and $have -eq $Size -and $Size -gt 0) { return $Destination }
            [void](Invoke-ContentServiceRequest -Url $h.Url -Key $h.Key -Op 'file' -Path $Path -OutFile $Destination -Offset $have -OnProgress $OnProgress -TimeoutSec 60)
            $got = (New-Object IO.FileInfo $Destination).Length
            if ($Size -lt 0 -or $got -eq $Size) { return $Destination }
            throw "got $got of $Size bytes"
        } catch {
            if ($_.Exception.Data.Contains('HttpCode') -and [int]$_.Exception.Data['HttpCode'] -in 401, 403, 404) { throw }
            if ($try -ge $Tries) { throw "Could not download $Path from the content service: $($_.Exception.Message)" }
            if (Get-Command Write-DeployLog -ErrorAction SilentlyContinue) { Write-DeployLog "Download of $Path cut ($($_.Exception.Message)); trying again ($try of $Tries)" -Level WARN }
            & $Sleep
        }
    }
}

function Sync-ContentServiceMirror {
    <#
    .SYNOPSIS
        WinPE: the content root's layout in the mirror (X:\HttpContent): the config files and small files copied, an
        empty file for every other one (downloaded when the deploy needs it, Get-ContentServiceItem). Returns the
        mirror's path with a trailing \, used as the content root.
    #>
    param([scriptblock]$OnNote = { param($m) })
    $h = $script:Http
    if (-not $h) { throw 'The content service is not connected.' }
    [void][IO.Directory]::CreateDirectory($h.Mirror)
    $eager = [int64]0; $files = 0; $copied = 0
    foreach ($c in $script:ConfigFiles) {
        $rel = "config\$c"
        $dst = Get-ContentServiceLocalPath $h.Mirror $rel
        try { [void](Get-ContentServiceFile -Path $rel -Destination $dst -Tries 2 -Sleep { Start-Sleep -Seconds 1 }); $copied++ }
        catch { if ([IO.File]::Exists($dst)) { [IO.File]::Delete($dst) } }   # not on the server: fine (no catalog, no agent key yet)
    }
    foreach ($folder in $script:ReadFolders) {
        $rows = @(Get-ContentServiceTree -Path $folder)
        if (-not $rows) { continue }
        [void][IO.Directory]::CreateDirectory((Get-ContentServiceLocalPath $h.Mirror $folder))
        foreach ($r in @($rows | Where-Object { $_.d })) { [void][IO.Directory]::CreateDirectory((Get-ContentServiceLocalPath $h.Mirror $r.p)) }
        foreach ($r in @($rows | Where-Object { -not $_.d })) {
            $files++
            $dst = Get-ContentServiceLocalPath $h.Mirror $r.p
            $size = [int64]$r.s
            if ((Test-ContentServiceEager -RelativePath $r.p -Size $size) -and $eager + $size -le $script:EagerTotal) {
                [void](Get-ContentServiceFile -Path $r.p -Destination $dst -Size $size -Tries 3 -Sleep { Start-Sleep -Seconds 2 })
                $eager += $size; $copied++
            } else {
                [IO.File]::WriteAllBytes($dst, [byte[]]@())
                $h.Lazy[$dst.ToLowerInvariant()] = [pscustomobject]@{ Path = $r.p; Size = $size }
            }
        }
    }
    & $OnNote ("Content service: {0} files listed, {1} small ones copied to {2} ({3:N1} MB); the image, drivers and apps download once the disk is ready" -f $files, $copied, $h.Mirror, ($eager / 1MB))
    "$($h.Mirror)\"
}

function Get-ContentServiceRelative {
    # The content path of a mirror path (X:\HttpContent\Images\W11.wim -> Images\W11.wim), or $null outside the mirror.
    param([Parameter(Mandatory)][string]$Path)
    $h = $script:Http
    if (-not $h) { return $null }
    $m = $h.Mirror.TrimEnd('\', '/')
    $p = $Path.TrimEnd('\', '/')
    if ($p.Equals($m, [StringComparison]::OrdinalIgnoreCase)) { return '' }
    if (-not $p.StartsWith("$m\", [StringComparison]::OrdinalIgnoreCase) -and -not $p.StartsWith("$m/", [StringComparison]::OrdinalIgnoreCase)) { return $null }
    ConvertTo-ContentRelativePath $p.Substring($m.Length + 1)
}

function Test-ContentServiceLazy {
    # True for a mirror file that is only an empty stand-in for a file still on the server.
    param([string]$Path)
    $h = $script:Http
    if (-not $h -or -not $Path) { return $false }
    $h.Lazy.ContainsKey($Path.TrimEnd('\', '/').ToLowerInvariant())
}

function Get-ContentServiceItem {
    <#
    .SYNOPSIS
        WinPE: where to read a content file or folder from. Outside content service mode, or for a file already in
        the mirror, the path itself. A file still on the server is downloaded to StageRoot (on the new Windows
        partition); a folder is downloaded whole there. OnProgress: (done bytes, total bytes).
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$StageRoot, [scriptblock]$OnProgress)
    $h = $script:Http
    if (-not $h) { return $Path }
    $rel = Get-ContentServiceRelative $Path
    if ($null -eq $rel) { return $Path }
    $key = $Path.TrimEnd('\', '/').ToLowerInvariant()
    if ($h.Downloaded.ContainsKey($key)) { return $h.Downloaded[$key] }
    $dest = Get-ContentServiceLocalPath $StageRoot $rel
    if ([IO.Directory]::Exists($Path)) {
        $rows = @(Get-ContentServiceTree -Path $rel -Full)
        $total = [int64](($rows | Where-Object { -not $_.d } | Measure-Object s -Sum).Sum)
        $before = [int64]0
        [void][IO.Directory]::CreateDirectory($dest)
        foreach ($r in @($rows | Where-Object { $_.d })) { [void][IO.Directory]::CreateDirectory((Get-ContentServiceLocalPath $StageRoot $r.p)) }
        foreach ($r in @($rows | Where-Object { -not $_.d })) {
            $b = $before
            $p = if ($OnProgress) { { param($d, $t) & $OnProgress ($b + $d) $total }.GetNewClosure() } else { $null }
            [void](Get-ContentServiceFile -Path $r.p -Destination (Get-ContentServiceLocalPath $StageRoot $r.p) -Size ([int64]$r.s) -OnProgress $p)
            $before += [int64]$r.s
        }
    } elseif (Test-ContentServiceLazy $Path) {
        $size = [int64]$h.Lazy[$key].Size
        [void](Get-ContentServiceFile -Path $rel -Destination $dest -Size $size -OnProgress $OnProgress)
    } else { return $Path }
    $h.Downloaded[$key] = $dest
    $dest
}

function Get-ContentServiceImageSize {
    # The bytes an image index takes once applied, read by the server (WinPE has only the empty stand-in), or 0.
    param([Parameter(Mandatory)][string]$Path, [int]$Index = 1)
    $h = $script:Http
    $rel = Get-ContentServiceRelative $Path
    if (-not $h -or $null -eq $rel) { return [int64]0 }
    try { [int64](Invoke-ContentServiceRequest -Url $h.Url -Key $h.Key -Op 'wiminfo' -Path $rel -Query @{ index = $Index } -Extra "$Index" | ConvertFrom-Json).size }
    catch { [int64]0 }
}

function Send-ContentServiceFile {
    # WinPE: writes a mirror file (status, log) back to the server, under the same content path. Status and Logs only.
    param([Parameter(Mandatory)][string]$Path, [string]$RelativePath)
    $h = $script:Http
    if (-not $h) { return $false }
    if (-not $RelativePath) { $RelativePath = Get-ContentServiceRelative $Path }
    if (-not $RelativePath -or -not (Test-ContentServicePath $RelativePath -Write)) { return $false }
    $bytes = $null
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try { $ms = New-Object IO.MemoryStream; $fs.CopyTo($ms); $bytes = $ms.ToArray() } finally { $fs.Dispose() }
    [void](Invoke-ContentServiceRequest -Url $h.Url -Key $h.Key -Method 'PUT' -Op 'file' -Path $RelativePath -Body $bytes)
    $true
}

function Receive-ContentServiceReimageJob {
    # WinPE: takes this PC's reimage job through the server (Receive-ReimageJob runs there). The job, or $null.
    param([AllowEmptyString()][string]$Serial, [string]$Uuid, [scriptblock]$OnNote = { param($m) })
    $h = $script:Http
    if (-not $h) { return $null }
    $text = Invoke-ContentServiceRequest -Url $h.Url -Key $h.Key -Method 'POST' -Op 'claim' -Query @{ serial = $Serial; uuid = $Uuid } -Extra "$Serial|$Uuid"
    $r = $text | ConvertFrom-Json
    if ($r.PSObject.Properties['job'] -and $null -eq $r.job) {
        foreach ($n in @($r.notes | Where-Object { $_ })) { & $OnNote $n }
        return $null
    }
    $r
}

#endregion

Export-ModuleMember -Function ConvertTo-ContentRelativePath, Test-ContentServicePath, New-ContentServiceAuth, Test-ContentServiceAuth,
    Get-ContentServicePort, Get-ContentServiceUrlProblem, Get-ContentTree, Invoke-ContentServiceHandler, Get-ContentServiceInstallerFiles,
    Publish-ContentServiceInstaller, Invoke-ContentServiceRequest, Connect-ContentService, Test-ContentServiceMode, Disconnect-ContentService,
    Test-ContentServiceEager, Get-ContentServiceFile, Sync-ContentServiceMirror, Get-ContentServiceRelative, Test-ContentServiceLazy,
    Get-ContentServiceItem, Get-ContentServiceImageSize, Send-ContentServiceFile, Receive-ContentServiceReimageJob
