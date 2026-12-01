# Plain-PowerShell tests for the Computers tab's Warranty column (Warranty.psm1): the makers' requests, reading their
# answers, the weekly cache and the column text. Nothing is sent: a stand-in answers.
# Run: pwsh -File tests/Warranty.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Warranty.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Assert-Equal "$(Get-WarrantyMaker 'Dell Inc.')|$(Get-WarrantyMaker 'HP')|$(Get-WarrantyMaker 'Hewlett-Packard')|$(Get-WarrantyMaker 'LENOVO')|$(Get-WarrantyMaker 'Acer')" 'Dell|HP|HP|Lenovo|' 'makers'
$keys = [pscustomobject]@{ dellId = 'id'; dellSecret = 's'; lenovoId = 'L1'; hpKey = ''; hpSecret = '' }
Assert-Equal (@(Get-WarrantyMakersReady $keys) -join ',') 'Dell,Lenovo' 'only makers with every key'

$r = @(Get-WarrantyRequests -Maker 'Dell' -Serials @('GWHZLG3', 'ABC1234') -Token 'T')
Assert-Equal "$($r.Count)|$($r[0].Uri -match 'servicetags=GWHZLG3%2CABC1234')|$($r[0].Headers.Authorization)" '1|True|Bearer T' 'Dell: one request for several service tags'
$l = @(Get-WarrantyRequests -Maker 'Lenovo' -Serials @('PF5VT945') -Keys $keys)
Assert-Equal "$($l[0].Uri)|$($l[0].Headers.ClientID)" 'https://supportapi.lenovo.com/v2.5/warranty?Serial=PF5VT945|L1' 'Lenovo: the serial and the client id'
Assert-Equal ((Get-WarrantyTokenRequest -Maker 'Dell' -Keys $keys).Body) 'client_id=id&client_secret=s&grant_type=client_credentials' 'Dell token request'

$dell = '[{"serviceTag":"GWHZLG3","entitlements":[{"serviceLevelDescription":"ProSupport","endDate":"2025-03-01T23:59:59Z"},{"serviceLevelDescription":"ProSupport Plus","endDate":"2027-05-14T23:59:59Z"}]},{"serviceTag":"ABC1234","entitlements":[]}]' | ConvertFrom-Json
$parts = Split-WarrantyAnswer -Maker 'Dell' -Answer $dell -Serials @('GWHZLG3', 'ABC1234')
$end = Get-WarrantyEnd $parts['GWHZLG3']
Assert-Equal "$($end.End.ToString('yyyy-MM-dd'))|$($end.Service)" '2027-05-14|ProSupport Plus' 'Dell: the latest end date and its service'
Assert-Equal "[$(Get-WarrantyEnd $parts['ABC1234'])]" '[]' 'no entitlement: no date'
$len = '{"Serial":"PF5VT945","Warranty":[{"Name":"Base","Start":"2025-01-10","End":"2028-01-09"}]}' | ConvertFrom-Json
Assert-Equal (Get-WarrantyEnd $len).End.ToString('yyyy-MM-dd') '2028-01-09' 'Lenovo: End'

$dir = Join-Path ([IO.Path]::GetTempPath()) ("warranty-" + [guid]::NewGuid())
try {
    $cache = Join-Path $dir 'warranty-cache.json'
    $sent = [Collections.Generic.List[string]]::new()
    $invoker = { param($req) $sent.Add($req.Uri); if ($req.Uri -match 'token') { [pscustomobject]@{ access_token = 'T' } } elseif ($req.Uri -match 'dell') { $dell } else { $len } }
    $pcs = @([pscustomobject]@{ serial = 'GWHZLG3'; maker = 'Dell Inc.' }, [pscustomobject]@{ serial = 'PF5VT945'; maker = 'LENOVO' }, [pscustomobject]@{ serial = 'X1'; maker = 'HP' })
    $now = [datetime]'2026-12-01'
    $res = Update-WarrantyCache -Pcs $pcs -Keys $keys -Path $cache -Invoker $invoker -Now $now
    Assert-Equal "$($res.Checked)|$($sent.Count)|$(@($res.Errors).Count)" '2|3|0' 'cache: Dell (token + one request) and Lenovo asked, HP without keys skipped'
    $c = Read-WarrantyCache -Path $cache
    Assert-Equal "$($c['GWHZLG3'].end)|$($c['PF5VT945'].end)" '2027-05-14|2028-01-09' 'cache: saved by serial'
    $sent.Clear()
    $null = Update-WarrantyCache -Pcs $pcs -Keys $keys -Path $cache -Invoker $invoker -Now $now.AddDays(3)
    Assert-Equal $sent.Count 0 'cache: not asked again within a week'
    $fail = Update-WarrantyCache -Pcs $pcs -Keys $keys -Path $cache -Invoker { throw 'HTTP 401' } -Now $now.AddDays(8)
    Assert-Equal "$($fail.Checked)|$(@($fail.Errors) -contains 'Dell: HTTP 401')|$((Read-WarrantyCache -Path $cache)['GWHZLG3'].end)" '0|True|2027-05-14' 'cache: a refused key is reported, the old dates stay'

    $f = Format-Warranty -Entry $c['GWHZLG3'] -Maker 'Dell Inc.' -Now $now
    Assert-Equal "$($f.Text)|$($f.Warn)" '2027-05-14|False' 'column: the end date'
    $soon = Format-Warranty -Entry ([pscustomobject]@{ maker = 'Dell'; end = '2026-12-26'; service = ''; checkedAt = $now.ToString('o') }) -Now $now
    Assert-Equal "$($soon.Text)|$($soon.Warn)" 'Ends in 25 days|True' 'column: ending soon'
    $gone = Format-Warranty -Entry ([pscustomobject]@{ maker = 'Dell'; end = '2025-03-01'; service = ''; checkedAt = $now.ToString('o') }) -Now $now
    Assert-Equal "$($gone.Text)|$($gone.Warn)" 'Ended 2025-03-01|True' 'column: ended'
    Assert-Equal ((Format-Warranty -Entry $null -Maker 'HP').Detail -match 'Deploy Settings') $true 'column: says where to type the key'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All warranty tests passed'
