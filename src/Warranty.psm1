# Warranty end dates of the PCs, from the makers' warranty services (Patrick, 2026-12-01). Console only; PowerShell
# 5.1 compatible.
#
# Each maker needs the IT team's own API key, typed once on the Deploy Settings tab (6. Warranty) and kept on this
# console PC only, encrypted for this Windows account (DPAPI):
#   Dell     TechDirect (techdirect.dell.com, Warranty API): client id + client secret (OAuth2 client credentials)
#   Lenovo   Lenovo warranty API (ask your Lenovo account rep): client id, sent as the ClientID header
#   HP       HP Developer Portal (developers.hp.com, Warranty API): API key + secret (OAuth2 client credentials)
# The answers are cached for 7 days in %LOCALAPPDATA%\ImagingConsole\warranty-cache.json, so the Computers tab asks each
# maker at most once a week per PC. The makers' answers differ: Get-WarrantyEnd takes the latest end date anywhere in
# the answer, so a small change in their format does not break it.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

$script:CacheDays = 7
# A warranty that ends within this many days is flagged.
$script:SoonDays = 60

function Get-WarrantyFolder {
    $local = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::Combine($HOME, '.cache') }
    [IO.Path]::Combine($local, 'ImagingConsole')
}

function Get-WarrantyMaker {
    # 'Dell', 'HP' or 'Lenovo' from a PC's maker text, or ''.
    param([string]$Maker)
    switch -Regex ("$Maker") { 'Dell' { 'Dell' } '^HP|Hewlett' { 'HP' } 'Lenovo' { 'Lenovo' } default { '' } }
}

#region Keys

function Save-WarrantyKeys {
    # The makers' keys ({ dellId, dellSecret, lenovoId, hpKey, hpSecret }), encrypted for this Windows account.
    param([Parameter(Mandatory)]$Keys, [string]$Path = [IO.Path]::Combine((Get-WarrantyFolder), 'warranty-keys.dat'))
    $json = $Keys | ConvertTo-Json -Compress
    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $enc = ConvertTo-SecureString $json -AsPlainText -Force | ConvertFrom-SecureString
    [IO.File]::WriteAllText($Path, $enc, (New-Object Text.UTF8Encoding($false)))
}

function Read-WarrantyKeys {
    # The saved keys, or an empty set when there are none or they can't be decrypted (another account or PC).
    param([string]$Path = [IO.Path]::Combine((Get-WarrantyFolder), 'warranty-keys.dat'))
    $empty = [pscustomobject]@{ dellId = ''; dellSecret = ''; lenovoId = ''; hpKey = ''; hpSecret = '' }
    try {
        if (-not [IO.File]::Exists($Path)) { return $empty }
        $sec = ConvertTo-SecureString ([IO.File]::ReadAllText($Path).Trim()) -ErrorAction Stop
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $json = try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        $k = $json | ConvertFrom-Json
        foreach ($n in 'dellId', 'dellSecret', 'lenovoId', 'hpKey', 'hpSecret') { if (-not $k.PSObject.Properties[$n]) { $k | Add-Member -NotePropertyName $n -NotePropertyValue '' } }
        $k
    } catch { $empty }
}

function Get-WarrantyMakersReady {
    # The makers whose keys are all there: @('Dell', 'Lenovo') ...
    param($Keys)
    if (-not $Keys) { return @() }
    @(
        if ("$($Keys.dellId)" -and "$($Keys.dellSecret)") { 'Dell' }
        if ("$($Keys.hpKey)" -and "$($Keys.hpSecret)") { 'HP' }
        if ("$($Keys.lenovoId)") { 'Lenovo' }
    )
}

#endregion

#region Asking the makers

function Get-WarrantyRequests {
    <#
    .SYNOPSIS
        The web requests that ask -Maker about -Serials: @({ Method, Uri, Headers, Body, ContentType, Serials }).
        -Token is the OAuth2 token (Dell, HP; Get-WarrantyTokenRequest). Dell and HP take up to 100 / 50 serials at once,
        Lenovo one.
    #>
    param([Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)][string[]]$Serials, $Keys, [string]$Token)
    $Serials = @($Serials | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    switch ($Maker) {
        'Dell' {
            for ($i = 0; $i -lt $Serials.Count; $i += 100) {
                $part = @($Serials[$i..([Math]::Min($i + 99, $Serials.Count - 1))])
                [pscustomobject]@{ Method = 'Get'; Uri = 'https://apigtwb2c.us.dell.com/PROD/sbil/eapi/v5/asset-entitlements?servicetags=' + [uri]::EscapeDataString($part -join ',')
                    Headers = @{ Authorization = "Bearer $Token"; Accept = 'application/json' }; Body = $null; ContentType = $null; Serials = $part }
            }
        }
        'HP' {
            for ($i = 0; $i -lt $Serials.Count; $i += 50) {
                $part = @($Serials[$i..([Math]::Min($i + 49, $Serials.Count - 1))])
                [pscustomobject]@{ Method = 'Post'; Uri = 'https://warranty.api.hp.com/productwarranty/v2/queries'
                    Headers = @{ Authorization = "Bearer $Token"; Accept = 'application/json' }
                    Body = (ConvertTo-Json -InputObject @($part | ForEach-Object { [ordered]@{ sn = $_ } }) -Compress); ContentType = 'application/json'; Serials = $part }
            }
        }
        'Lenovo' {
            foreach ($s in $Serials) {
                [pscustomobject]@{ Method = 'Get'; Uri = 'https://supportapi.lenovo.com/v2.5/warranty?Serial=' + [uri]::EscapeDataString($s)
                    Headers = @{ ClientID = "$($Keys.lenovoId)"; Accept = 'application/json' }; Body = $null; ContentType = $null; Serials = @($s) }
            }
        }
    }
}

function Get-WarrantyTokenRequest {
    # The OAuth2 client-credentials request for Dell or HP: { Method, Uri, Headers, Body, ContentType }.
    param([Parameter(Mandatory)][string]$Maker, [Parameter(Mandatory)]$Keys)
    switch ($Maker) {
        'Dell' { [pscustomobject]@{ Method = 'Post'; Uri = 'https://apigtwb2c.us.dell.com/auth/oauth/v2/token'; Headers = @{}
                    Body = "client_id=$([uri]::EscapeDataString("$($Keys.dellId)"))&client_secret=$([uri]::EscapeDataString("$($Keys.dellSecret)"))&grant_type=client_credentials"
                    ContentType = 'application/x-www-form-urlencoded' } }
        'HP'   { $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($Keys.hpKey):$($Keys.hpSecret)"))
                 [pscustomobject]@{ Method = 'Post'; Uri = 'https://warranty.api.hp.com/oauth/v1/token'; Headers = @{ Authorization = "Basic $basic" }
                    Body = 'grant_type=client_credentials'; ContentType = 'application/x-www-form-urlencoded' } }
        default { $null }
    }
}

function Get-WarrantyEnd {
    <#
    .SYNOPSIS
        The latest warranty end date in one PC's part of a maker's answer, and the service it belongs to:
        { End (date), Service }, or $null. Any property named like EndDate, End or ...EndDate counts.
    #>
    param($Answer)
    $best = $null; $service = ''
    $stack = [Collections.Generic.Stack[object]]::new()
    if ($null -ne $Answer) { $stack.Push($Answer) }
    $seen = 0
    while ($stack.Count -and $seen -lt 5000) {
        $o = $stack.Pop(); $seen++
        if ($o -is [string] -or $o -is [ValueType]) { continue }
        if ($o -is [Collections.IEnumerable]) { foreach ($x in $o) { if ($null -ne $x) { $stack.Push($x) } }; continue }
        $desc = ''
        foreach ($p in $o.PSObject.Properties) { if ($p.Name -match '(?i)^(serviceLevelDescription|offerDescription|Name|description)$' -and $p.Value -is [string]) { $desc = $p.Value } }
        foreach ($p in $o.PSObject.Properties) {
            if ($p.Name -match '(?i)(^end$|enddate$|^end_date$)' -and $null -ne $p.Value) {
                $d = [datetime]::MinValue
                $ok = if ($p.Value -is [datetime]) { $d = $p.Value; $true } else { [datetime]::TryParse("$($p.Value)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$d) }
                if ($ok -and (-not $best -or $d -gt $best)) { $best = $d; $service = $desc }
            } elseif ($null -ne $p.Value -and -not ($p.Value -is [string]) -and -not ($p.Value -is [ValueType])) { $stack.Push($p.Value) }
        }
    }
    if ($best) { [pscustomobject]@{ End = $best.Date; Service = $service } } else { $null }
}

function Split-WarrantyAnswer {
    # A maker's answer for several serials, as @{ serial = that PC's part }. Lenovo answers one serial: it is all of it.
    param([Parameter(Mandatory)][string]$Maker, $Answer, [string[]]$Serials)
    $parts = @{}
    if ($Maker -eq 'Lenovo' -or @($Serials).Count -eq 1) { $parts[@($Serials)[0].ToUpperInvariant()] = $Answer; return $parts }
    foreach ($item in @($Answer)) {
        if ($null -eq $item) { continue }
        $sn = ''
        foreach ($n in 'serviceTag', 'serialNumber', 'sn', 'Serial') { if ($item.PSObject.Properties[$n] -and "$($item.$n)") { $sn = "$($item.$n)"; break } }
        if (-not $sn -and $item.PSObject.Properties['product'] -and $item.product -and $item.product.PSObject.Properties['serialNumber']) { $sn = "$($item.product.serialNumber)" }
        if ($sn) { $parts[$sn.Trim().ToUpperInvariant()] = $item }
    }
    $parts
}

function Update-WarrantyCache {
    <#
    .SYNOPSIS
        Asks the makers about the PCs whose cached answer is missing or older than 7 days and saves the cache.
        -Pcs: @({ serial, maker }). -Invoker { param($Request) } sends one request (Invoke-RestMethod by default).
        Returns { Checked, Errors }: a maker that fails is noted once and tried again next time.
    #>
    param([object[]]$Pcs, $Keys, [string]$Path = [IO.Path]::Combine((Get-WarrantyFolder), 'warranty-cache.json'),
        [scriptblock]$Invoker, [datetime]$Now = (Get-Date))
    if (-not $Invoker) {
        $Invoker = { param($r) $a = @{ Method = $r.Method; Uri = $r.Uri; Headers = $r.Headers; ErrorAction = 'Stop'; TimeoutSec = 60 }
            if ($r.Body) { $a.Body = $r.Body; $a.ContentType = $r.ContentType }
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Invoke-RestMethod @a }
    }
    $cache = Read-WarrantyCache -Path $Path
    $ready = @(Get-WarrantyMakersReady $Keys)
    $errors = @(); $checked = 0
    $due = @{}
    foreach ($pc in @($Pcs)) {
        $maker = Get-WarrantyMaker "$($pc.maker)"; $sn = "$($pc.serial)".Trim().ToUpperInvariant()
        if (-not $sn -or $ready -notcontains $maker) { continue }
        $old = Get-CachedWarranty -Cache $cache -Serial $sn
        if ($old -and $old.checkedAt -and ($Now - [datetime]$old.checkedAt).TotalDays -lt $script:CacheDays) { continue }
        if (-not $due[$maker]) { $due[$maker] = [Collections.Generic.List[string]]::new() }
        if (-not $due[$maker].Contains($sn)) { $due[$maker].Add($sn) }
    }
    foreach ($maker in @($due.Keys)) {
        try {
            $token = ''
            $tr = Get-WarrantyTokenRequest -Maker $maker -Keys $Keys
            if ($tr) { $t = & $Invoker $tr; $token = "$($t.access_token)"; if (-not $token) { throw 'no access token in the answer' } }
            foreach ($r in @(Get-WarrantyRequests -Maker $maker -Serials @($due[$maker]) -Keys $Keys -Token $token)) {
                $answer = & $Invoker $r
                $parts = Split-WarrantyAnswer -Maker $maker -Answer $answer -Serials $r.Serials
                foreach ($sn in $r.Serials) {
                    $end = if ($parts.ContainsKey($sn)) { Get-WarrantyEnd $parts[$sn] } else { $null }
                    $cache[$sn] = [pscustomobject][ordered]@{
                        maker = $maker; end = $(if ($end) { $end.End.ToString('yyyy-MM-dd') } else { '' })
                        service = $(if ($end) { "$($end.Service)" } else { '' }); checkedAt = $Now.ToString('o')
                    }
                    $checked++
                }
            }
        } catch { $errors += "${maker}: $($_.Exception.Message)" }
    }
    if ($checked) {
        $dir = [IO.Path]::GetDirectoryName($Path)
        if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        $o = [ordered]@{}; foreach ($k in @($cache.Keys | Sort-Object)) { $o[$k] = $cache[$k] }
        Save-JsonFile -Path $Path -InputObject ([pscustomobject]$o)
    }
    [pscustomobject]@{ Checked = $checked; Errors = @($errors) }
}

#endregion

#region Cache and the Computers tab

function Read-WarrantyCache {
    # @{ SERIAL = { maker, end, service, checkedAt } } from the cache file, or an empty table.
    param([string]$Path = [IO.Path]::Combine((Get-WarrantyFolder), 'warranty-cache.json'))
    $t = @{}
    try {
        if ([IO.File]::Exists($Path)) {
            $o = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $t[$p.Name.ToUpperInvariant()] = $p.Value }
        }
    } catch { }
    $t
}

function Get-CachedWarranty {
    param([hashtable]$Cache, [string]$Serial)
    if (-not $Cache -or -not "$Serial".Trim()) { return $null }
    $k = "$Serial".Trim().ToUpperInvariant()
    if ($Cache.ContainsKey($k)) { $Cache[$k] } else { $null }
}

function Format-Warranty {
    # Console, Computers tab: the Warranty column ("2027-05-14", "Ended 2025-03-01", "Ends in 25 days"), its tooltip
    # and Warn (ended or ending within 60 days).
    param($Entry, [string]$Maker, [switch]$Configured, [datetime]$Now = (Get-Date))
    $m = Get-WarrantyMaker $Maker
    if (-not $Entry) {
        $why = if (-not $m) { 'Warranty is looked up for Dell, HP and Lenovo PCs whose agent checks in.' }
               elseif (-not $Configured) { "Type your $m warranty API key on the Deploy Settings tab (6. Warranty) to see it here." }
               else { 'Not looked up yet: it is asked when the Computers tab opens, at most once a week per PC.' }
        return [pscustomobject]@{ Text = ''; Detail = $why; Warn = $false }
    }
    if (-not "$($Entry.end)") { return [pscustomobject]@{ Text = 'Unknown'; Detail = "$($Entry.maker) did not give a warranty end date for this serial."; Warn = $false } }
    $end = [datetime]::ParseExact("$($Entry.end)", 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $days = [int][Math]::Floor(($end - $Now.Date).TotalDays)
    $text = if ($days -lt 0) { "Ended $($Entry.end)" } elseif ($days -le $script:SoonDays) { "Ends in $days day$(if ($days -ne 1) { 's' })" } else { "$($Entry.end)" }
    $checked = try { ([datetime]$Entry.checkedAt).ToString('yyyy-MM-dd') } catch { '' }
    [pscustomobject]@{
        Text   = $text
        Detail = "$($Entry.maker) warranty ends $($Entry.end)$(if ($Entry.service) { " ($($Entry.service))" }). Checked $checked."
        Warn   = $days -le $script:SoonDays
    }
}

#endregion

Export-ModuleMember -Function Get-WarrantyMaker, Save-WarrantyKeys, Read-WarrantyKeys, Get-WarrantyMakersReady, Get-WarrantyRequests, Get-WarrantyTokenRequest,
    Get-WarrantyEnd, Split-WarrantyAnswer, Update-WarrantyCache, Read-WarrantyCache, Get-CachedWarranty, Format-Warranty
