# Tests for the content service (src/ContentService.psm1): WinPE loading the deployment over HTTP from the server when
# file sharing (TCP 445) is dropped on the way (HP Pavilion 5CD5486G4X and a Dell on the bench, 2026-12-04: ping to
# the server worked, port 445 timed out, the server's firewall logged nothing).
# Runs a real HttpListener on localhost with the real handler, and the WinPE side against it.
# Run: powershell -File tests/ContentService.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/ContentService.psm1') -Force
Import-Module (Join-Path $repo 'src/RemoteReimage.psm1') -Force

# Paths the service shares, and never.
Assert-Equal (ConvertTo-ContentRelativePath 'Images/W11.wim') 'Images\W11.wim' 'slashes become backslashes'
Assert-Throws { ConvertTo-ContentRelativePath 'Images\..\config\secrets\answer-key.txt' } '*Not a content path*' '.. is refused'
Assert-Throws { ConvertTo-ContentRelativePath 'C:\Windows\win.ini' } '*Not a content path*' 'a drive is refused'
Assert-Throws { ConvertTo-ContentRelativePath 'Images\nul.wim' } '*Not a content path*' 'a device name is refused'
Assert-Equal (Test-ContentServicePath 'Images\W11.wim') $true 'images are shared'
Assert-Equal (Test-ContentServicePath 'Drivers\Dell\Latitude 5521.wim') $true 'drivers are shared'
Assert-Equal (Test-ContentServicePath 'config\deploy-settings.json') $true 'the deploy settings are shared'
Assert-Equal (Test-ContentServicePath 'config\secrets\answer-key.txt') $false 'config\secrets never is'
Assert-Equal (Test-ContentServicePath 'config\console.json') $false 'other config files are not'
Assert-Equal (Test-ContentServicePath 'Reimage\ABC.json') $false 'reimage jobs only through claim'
Assert-Equal (Test-ContentServicePath 'Images\W11.wim' -Write) $false 'images are read only'
Assert-Equal (Test-ContentServicePath 'Status\5CD5486G4X.json' -Write) $true 'status may be written'
Assert-Equal (Test-ContentServicePath 'Logs\Erase\x.txt' -Write) $true 'logs may be written'
Assert-Equal (Test-ContentServicePath 'Status\Agents\Jobs\X\job.json' -Write) $false 'agent jobs may not'

# The address in Deploy Settings.
Assert-Equal (Get-ContentServiceUrlProblem '') '' 'no address: no service'
Assert-Equal (Get-ContentServiceUrlProblem 'http://imager:8080') '' 'http://server:port is fine'
Assert-Equal ((Get-ContentServiceUrlProblem 'imager:8080') -like '*http://SERVER01:8080*') $true 'no http:// is refused'
Assert-Equal ((Get-ContentServiceUrlProblem 'http://imager:8080/Deploy') -like '*no folder*') $true 'a folder after it is refused'
Assert-Equal (Get-ContentServicePort 'http://imager:8080') 8080 'the port is read'
Assert-Equal (Get-ContentServicePort 'http://imager') 80 'no port is 80'

# Signatures with the answer file key.
$key = [Convert]::ToBase64String([byte[]](1..64))
$other = [Convert]::ToBase64String([byte[]](65..128))
$now = [datetime]::new(2026, 12, 4, 17, 0, 0, [DateTimeKind]::Utc)
$auth = New-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\W11.wim' -Now $now
Assert-Equal (Test-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\W11.wim' -Header $auth -Now $now) $true 'a signed request passes'
Assert-Equal (Test-ContentServiceAuth -Key $other -Method GET -Op file -Path 'Images\W11.wim' -Header $auth -Now $now) $false 'another key fails'
Assert-Equal (Test-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\Other.wim' -Header $auth -Now $now) $false 'another path fails'
Assert-Equal (Test-ContentServiceAuth -Key $key -Method PUT -Op file -Path 'Images\W11.wim' -Header $auth -Now $now) $false 'another method fails'
Assert-Equal (Test-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\W11.wim' -Header $auth -Now $now.AddHours(20)) $true 'a WinPE clock hours off still passes'
Assert-Equal (Test-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\W11.wim' -Header $auth -Now $now.AddDays(2)) $false 'an old signature fails'
Assert-Equal (Test-ContentServiceAuth -Key $key -Method GET -Op file -Path 'Images\W11.wim' -Header 'nonsense' -Now $now) $false 'no signature fails'

# What goes to X: right away.
Assert-Equal (Test-ContentServiceEager -RelativePath 'Applications\Zoom\app.json' -Size 900) $true 'app.json is copied'
Assert-Equal (Test-ContentServiceEager -RelativePath 'Applications\Zoom\ZoomInstaller.exe' -Size 900) $false 'an installer waits'
Assert-Equal (Test-ContentServiceEager -RelativePath 'Images\W11.wim' -Size 20GB) $false 'the image waits'
Assert-Equal (Test-ContentServiceEager -RelativePath 'AnswerFiles\Staff.xml' -Size 9000) $true 'answer files are copied'
Assert-Equal (Test-ContentServiceEager -RelativePath 'Drivers\Dell\x.json' -Size 10) $false 'nothing under Drivers is'

# A content root on the "server".
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("contentsvc-" + [guid]::NewGuid().ToString('N'))
$root = Join-Path $tmp 'Deploy'
$sep = [IO.Path]::DirectorySeparatorChar
function New-TestFile([string]$Rel, [byte[]]$Bytes) {
    $p = Join-Path $root ($Rel -replace '\\', $sep)
    New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
    [IO.File]::WriteAllBytes($p, $Bytes)
}
$big = [byte[]](1..255) * 12000    # ~3 MB, several 1 MB blocks
New-TestFile 'config\secrets\answer-key.txt' ([Text.Encoding]::ASCII.GetBytes($key))
New-TestFile 'config\deploy-settings.json' ([Text.Encoding]::UTF8.GetBytes('{"share":{"path":"\\\\imager\\imager"}}'))
New-TestFile 'config\console.json' ([Text.Encoding]::UTF8.GetBytes('{}'))
New-TestFile 'AnswerFiles\Staff.xml' ([Text.Encoding]::UTF8.GetBytes('<deployment/>'))
New-TestFile 'Images\W11.wim' $big
New-TestFile 'Drivers\Dell\Latitude 5521.wim' ([byte[]](1..100))
New-TestFile 'Drivers\HP\Pavilion\a.inf' ([byte[]](1..10))
New-TestFile 'Drivers\HP\Pavilion\a.sys' ([byte[]](1..20))
New-TestFile 'Drivers\HP\Pavilion\b.inf' ([byte[]](1..30))
New-TestFile 'Applications\Zoom\app.json' ([Text.Encoding]::UTF8.GetBytes('{"command":"x"}'))
New-TestFile 'Applications\Zoom\ZoomInstaller.exe' ([byte[]](1..200))
New-TestFile 'Reimage\5CD5486G4X.json' ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject ([pscustomobject]@{
    serial = '5CD5486G4X'; uuid = ''; answerFile = 'Staff'; computerName = ''; keepName = $false; ou = ''
    requestedBy = 'test'; requestedAt = (Get-Date).ToString('o'); expiresAt = (Get-Date).AddHours(2).ToString('o') }))))

$rows = @(Get-ContentTree -Root $root -Path 'Drivers')
$names = @($rows | Where-Object { -not $_.d } | ForEach-Object { $_.p }) -join '|'
Assert-Equal ($names -match 'Latitude 5521\.wim' -and $names -notmatch 'a\.sys' -and ([regex]::Matches($names, '\.inf')).Count -eq 1) $true 'the driver tree lists packs and one .inf per folder'
Assert-Equal (@(Get-ContentTree -Root $root -Path 'Drivers\HP\Pavilion' -Full | Where-Object { -not $_.d }).Count) 3 'a full tree lists every file of a pack'

# The service on localhost, handled by the real handler in a runspace of its own.
$port = Get-Random -Minimum 20000 -Maximum 40000
$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://localhost:$port/")
$listener.Start()
$server = [PowerShell]::Create()
[void]$server.AddScript({
    param($Listener, $Root, $Modules)
    foreach ($m in $Modules) { Import-Module $m -Force }
    while ($Listener.IsListening) {
        try { $ctx = $Listener.GetContext() } catch { break }
        [void](Invoke-ContentServiceHandler -Context $ctx -Root $Root -ImageSize { param($f, $i) 4242 })
    }
}).AddArgument($listener).AddArgument($root).AddArgument(@((Join-Path $repo 'src/ContentService.psm1'), (Join-Path $repo 'src/RemoteReimage.psm1')))
$handle = $server.BeginInvoke()
$url = "http://localhost:$port"
try {
    $bad = Connect-ContentService -Url $url -Key $other -MirrorRoot (Join-Path $tmp 'X')
    Assert-Equal "$($bad.Ok)|$($bad.Message -match '401')" 'False|True' 'a stick made with another key is turned away'
    $nobody = Connect-ContentService -Url "http://localhost:$($port + 1)" -Key $key -MirrorRoot (Join-Path $tmp 'X') -TimeoutSec 2
    Assert-Equal "$($nobody.Ok)|$($nobody.Message -like '*not reached*')" 'False|True' 'no service: WinPE goes on to the share'

    $c = Connect-ContentService -Url $url -Key $key -MirrorRoot (Join-Path $tmp 'X')
    Assert-Equal $c.Ok $true 'the service answers with the right key'
    Assert-Equal (Test-ContentServiceMode) $true 'WinPE is in content service mode'
    $mirror = Sync-ContentServiceMirror
    $mroot = $mirror.TrimEnd('\')
    $m = { param($rel) Join-Path $mroot ($rel -replace '\\', $sep) }
    Assert-Equal ([IO.File]::ReadAllText((& $m 'AnswerFiles\Staff.xml'))) '<deployment/>' 'answer files are in the mirror'
    Assert-Equal ([IO.File]::Exists((& $m 'config\deploy-settings.json'))) $true 'the deploy settings are in the mirror'
    Assert-Equal ([IO.File]::Exists((& $m 'config\console.json'))) $false 'other config files are not'
    Assert-Equal ([IO.Directory]::Exists((& $m 'Reimage'))) $false 'reimage jobs are not'
    Assert-Equal "$((New-Object IO.FileInfo (& $m 'Images\W11.wim')).Length)|$(Test-ContentServiceLazy (& $m 'Images\W11.wim'))" '0|True' 'the image is an empty stand-in'
    Assert-Equal ([IO.File]::ReadAllText((& $m 'Applications\Zoom\app.json'))) '{"command":"x"}' 'app.json is there to read'
    Assert-Equal (Test-Path -LiteralPath (& $m 'Drivers\Dell\Latitude 5521.wim')) $true 'driver packs show as they are on the server'

    Assert-Equal (Get-ContentServiceImageSize -Path (& $m 'Images\W11.wim') -Index 1) 4242 'the server reads the image size'

    $stage = Join-Path $tmp 'W'
    $seen = 0
    $img = Get-ContentServiceItem -Path (& $m 'Images\W11.wim') -StageRoot $stage -OnProgress { param($d, $t) $script:seen = $d }
    Assert-Equal "$((New-Object IO.FileInfo $img).Length)|$seen" "$($big.Length)|$($big.Length)" 'the image downloads onto the new disk, with progress'
    Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($img)) -eq [Convert]::ToBase64String($big)) $true 'byte for byte'
    Assert-Equal (Get-ContentServiceItem -Path (& $m 'Images\W11.wim') -StageRoot $stage) $img 'a second ask does not download again'

    # A download cut short is resumed from where it stopped.
    $part = Join-Path $tmp 'part.bin'
    [IO.File]::WriteAllBytes($part, [byte[]]($big[0..999999]))
    $code = Invoke-ContentServiceRequest -Url $url -Key $key -Op file -Path 'Images\W11.wim' -OutFile $part -Offset 1000000
    Assert-Equal "$code|$((New-Object IO.FileInfo $part).Length)" "206|$($big.Length)" 'a Range request appends the rest'
    Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($part)) -eq [Convert]::ToBase64String($big)) $true 'the resumed file is whole'

    $pack = Get-ContentServiceItem -Path (& $m 'Drivers\HP\Pavilion') -StageRoot $stage
    Assert-Equal (@(Get-ChildItem -LiteralPath $pack -File).Count) 3 'a driver folder downloads whole'
    $app = Get-ContentServiceItem -Path (& $m 'Applications\Zoom') -StageRoot $stage
    Assert-Equal ((New-Object IO.FileInfo (Join-Path $app 'ZoomInstaller.exe')).Length) 200 'an application downloads whole'
    Assert-Equal (Get-ContentServiceItem -Path (Join-Path $tmp 'elsewhere.txt') -StageRoot $stage) (Join-Path $tmp 'elsewhere.txt') 'a path outside the mirror is left as is'

    $status = & $m 'Status\5CD5486G4X.json'
    New-Item -ItemType Directory -Path (Split-Path $status -Parent) -Force | Out-Null
    [IO.File]::WriteAllText($status, '{"state":"Running"}')
    Assert-Equal (Send-ContentServiceFile -Path $status) $true 'the status goes back to the server'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $root "Status${sep}5CD5486G4X.json"))) '{"state":"Running"}' 'and lands in Status for the dashboard'
    $err = try { Invoke-ContentServiceRequest -Url $url -Key $key -Method PUT -Op file -Path 'Images\W11.wim' -Body ([byte[]](1, 2)); '' } catch { $_.Exception.Message }
    Assert-Equal ($err -match '403') $true 'nothing else can be written'
    $err = try { Invoke-ContentServiceRequest -Url $url -Key $key -Op file -Path 'config\secrets\answer-key.txt'; '' } catch { $_.Exception.Message }
    Assert-Equal ($err -match '403') $true 'the key itself is never served'

    $notes = [Collections.Generic.List[string]]::new()
    Assert-Equal (Receive-ContentServiceReimageJob -Serial 'NOJOB1' -Uuid '' -OnNote { param($n) $notes.Add($n) }) $null 'no job for another PC'
    $job = Receive-ContentServiceReimageJob -Serial '5CD5486G4X' -Uuid ''
    Assert-Equal "$($job.answerFile)" 'Staff' 'the reimage job is taken through the service'
    Assert-Equal ([IO.File]::Exists((Join-Path $root "Reimage${sep}5CD5486G4X.json"))) $false 'and moved to Started, so it runs once'
    Assert-Equal (Receive-ContentServiceReimageJob -Serial '5CD5486G4X' -Uuid '') $null 'a second WinPE start finds no job'
} finally {
    Disconnect-ContentService
    $listener.Stop()
    try { [void]$server.EndInvoke($handle) } catch { }
    $server.Dispose()
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# Deploy-Image uses it.
$deploy = [IO.File]::ReadAllText((Join-Path $repo 'src/Deploy-Image.ps1'))
$common = [IO.File]::ReadAllText((Join-Path $repo 'src/DeployCommon.psm1'))
Assert-Equal ($common -match 'Get-ContentServiceCandidates' -and $common -match '& \$ContentService \$urls' -and $deploy -match 'Connect-ContentService' -and $deploy -match 'Sync-ContentServiceMirror') $true 'Find-ContentRoot can use the content service'
Assert-Equal ($common.IndexOf("Connect-DeployShare -LocalName 'Z:'") -lt $common.IndexOf('& $ContentService $urls')) $true 'the share comes first, the service is the backup'
Assert-Equal ($common.IndexOf('Test-SmbReachable -Hosts') -lt $common.IndexOf("Connect-DeployShare -LocalName 'Z:'")) $true 'a blocked port 445 skips straight to the service'


# Its addresses: the one in Deploy Settings, then the server's other names when it is the share's server.
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force
$c = Get-ContentServiceCandidates -Url 'http://imager:8080' -ShareServer 'imager' -OtherHosts @('imager.borealc.on.ca', '10.10.9.72') -User 'Borealc.on.ca\image'
Assert-Equal ($c -join '|') 'http://imager:8080|http://imager.borealc.on.ca:8080|http://10.10.9.72:8080|http://imager.Borealc.on.ca:8080' 'short name, full name, IP, name with the account domain'
Assert-Equal ((Get-ContentServiceCandidates -Url 'http://other.example.com:9000' -ShareServer 'imager' -OtherHosts @('10.10.9.72')) -join '|') 'http://other.example.com:9000' 'another server: only its address'
Assert-Equal (Get-ContentServiceUrl ([pscustomobject]@{ contentService = [pscustomobject]@{ url = 'http://imager:8080/' } })) 'http://imager:8080' 'the address from the settings'
Assert-Equal (Get-ContentServiceUrl ([pscustomobject]@{ share = $null })) '' 'no content service in the settings'
Assert-Equal ($deploy -match 'Get-ContentServiceItem' -and $deploy -match 'Receive-ContentServiceReimageJob' -and $deploy -match 'Get-ContentServiceImageSize') $true 'the deploy downloads what it uses and takes jobs through it'

# Windows PowerShell 5.1 leaves $PSScriptRoot empty in a script's param defaults (the service's first start on the
# server failed on it), so no script in src may use it there.
foreach ($f in Get-ChildItem (Join-Path $repo 'src') -Recurse -Filter *.ps1) {
    $ast = [Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
    $inParam = @(if ($ast.ParamBlock) { $ast.ParamBlock.Parameters | Where-Object { $_.DefaultValue -and $_.DefaultValue.Extent.Text -match 'PSScriptRoot' } })
    Assert-Equal $inParam.Count 0 "$($f.Name): no `$PSScriptRoot in param defaults"
}

Complete-Tests 'All content service tests passed.'
