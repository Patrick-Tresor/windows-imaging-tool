# Tests for the wired network sign-in (802.1X) in WinPE (src/NetworkSignIn.psm1). 2026-12-05: on the imaging bench,
# PCs in WinPE got a restricted address (only DNS answered) while Windows, which signs in to the switch with PEAP,
# worked on the same port. WinPE now signs in with the share account.
# Run: powershell -File tests/NetworkSignIn.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force
Import-Module (Join-Path $repo 'src/NetworkSignIn.psm1') -Force
$signInLog = Join-Path ([IO.Path]::GetTempPath()) "NetworkSignIn-$([guid]::NewGuid().ToString('N')).log"
Set-DeployLogPath -Path $signInLog

# Account names.
$a = Split-NetworkAccount 'Borealc.on.ca\image'
Assert-Equal "$($a.User)|$($a.Domain)" 'image|Borealc.on.ca' 'DOMAIN\user'
$a = Split-NetworkAccount 'image@borealc.on.ca'
Assert-Equal "$($a.User)|$($a.Domain)" 'image|borealc.on.ca' 'user@domain'
$a = Split-NetworkAccount 'image'
Assert-Equal "$($a.User)|$($a.Domain)" 'image|' 'user alone'

# The profile: PEAP (25) with MS-CHAP v2 (26), pinned RADIUS names and CA.
$trustArgs = @{ ServerNames = @('radius1.example.org', 'radius2.example.org'); TrustedRootThumbprint = 'A' * 40 }
$p = [xml](Get-WiredSignInProfileXml @trustArgs)
$text = $p.OuterXml
Assert-Equal ($p.LANProfile.MSM.security.OneXEnabled) 'true' '802.1X on'
Assert-Equal ($p.LANProfile.MSM.security.OneX.authMode) 'user' 'user sign-in'
Assert-Equal ($text -match '<UseWinLogonCredentials>false</UseWinLogonCredentials>') $true 'not the Windows logon (WinPE has none)'
Assert-Equal ($text -match 'PerformServerValidation[^>]*>true<' -and $text -match 'AcceptServerName[^>]*>true<') $true 'server name and certificate checks are enabled'
Assert-Equal ($text.Contains('<ServerNames>radius1.example.org;radius2.example.org</ServerNames>') -and
    $text.Contains("<TrustedRootCA>$($trustArgs.TrustedRootThumbprint)</TrustedRootCA>")) $true 'the RADIUS names and CA are included'
Assert-Throws { Get-WiredSignInProfileXml -ServerNames '*.example.org' -TrustedRootThumbprint ('A' * 40) } '*exact DNS names*' 'a broad RADIUS wildcard is rejected'
Assert-Throws { Get-WiredSignInProfileXml -ServerNames '192.0.2.1' -TrustedRootThumbprint ('A' * 40) } '*exact DNS names*' 'an IP address cannot replace the RADIUS name'
Assert-Throws { Get-WiredSignInProfileXml -ServerNames 'radius1.example.org' } '*trusted root certificate*' 'a missing CA thumbprint is rejected'
Assert-Equal ($text -match '<Type>25</Type>' -and $text -match '<Type>26</Type>') $true 'PEAP with MS-CHAP v2'
# Both blank: the profile that worked on the bench 2026-12-07, like the network's Group Policy profile.
Assert-Equal (Get-WiredSignInTrust -ServerNames @() -TrustedRootThumbprint '') $null 'both blank: no server check'
$open = ([xml](Get-WiredSignInProfileXml)).OuterXml
Assert-Equal ($open -match 'PerformServerValidation[^>]*>false<' -and $open -match 'AcceptServerName[^>]*>false<' -and $open -notmatch 'TrustedRootCA' -and $open -match '<ServerNames></ServerNames>') $true 'both blank: the profile does not check the server'
Assert-Throws { Get-WiredSignInProfileXml -TrustedRootThumbprint ('A' * 40) } '*exact DNS names*' 'a CA thumbprint without RADIUS names is refused'

# The RADIUS root CA for the boot image: the file in config when there, else this PC's Trusted Root store. WinPE's
# root store lacks the network's CA, so a build without one must stop instead of making a stick that never signs in.
$newCert = {
    param([bool]$Ca)
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $req = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Test Root', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($Ca, $false, 0, $true))
    $req.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddYears(1))
}
$ca = & $newCert $true
$leaf = & $newCert $false
$caBytes = [byte[]]$ca.RawData
$fromStore = Resolve-WiredRootCertificate -Thumbprint $ca.Thumbprint -Path (Join-Path ([IO.Path]::GetTempPath()) "none-$([guid]::NewGuid().ToString('N')).cer") -FindInStore { param($t) if ($t -eq $ca.Thumbprint) { $caBytes } }
Assert-Equal ([Convert]::ToBase64String([byte[]]$fromStore)) ([Convert]::ToBase64String($caBytes)) 'no wired-root.cer: the CA comes from the build PC''s Trusted Root store'
Assert-Throws { Resolve-WiredRootCertificate -Thumbprint $ca.Thumbprint -FindInStore { param($t) } } '*wired-root.cer*' 'neither file nor store: the build stops and says what to do'
$leafBytes = [byte[]]$leaf.RawData
Assert-Throws { Resolve-WiredRootCertificate -Thumbprint $leaf.Thumbprint -FindInStore { param($t) $leafBytes } } '*wired-root.cer*' 'a certificate that is not a CA is not used'
$cerFile = Join-Path ([IO.Path]::GetTempPath()) "wired-root-$([guid]::NewGuid().ToString('N')).cer"
[IO.File]::WriteAllBytes($cerFile, $caBytes)
try {
    $fromFile = Resolve-WiredRootCertificate -Thumbprint $ca.Thumbprint -Path $cerFile -FindInStore { throw 'store not read when the file is there' }
    Assert-Equal ([Convert]::ToBase64String([byte[]]$fromFile)) ([Convert]::ToBase64String($caBytes)) 'wired-root.cer wins over the store'
    Assert-Throws { Resolve-WiredRootCertificate -Thumbprint ('B' * 40) -Path $cerFile } '*matches the configured thumbprint*' 'a wired-root.cer for another CA is refused'
} finally { Remove-Item -LiteralPath $cerFile -Force -ErrorAction SilentlyContinue; $ca.Dispose(); $leaf.Dispose() }
$build = [IO.File]::ReadAllText((Join-Path $repo 'src/New-DeploymentMedia.ps1'))
Assert-Equal ($build -match 'Resolve-WiredRootCertificate') $true 'the media build always stages the RADIUS root CA'

# The account data: escaped, so a password with < & " still makes valid XML.
$u = [xml](Get-WiredSignInUserDataXml -Account 'Borealc.on.ca\image' -Password 'p<a&s"s')
$ns = New-Object Xml.XmlNamespaceManager $u.NameTable
$ns.AddNamespace('m', 'http://www.microsoft.com/provisioning/MsChapV2UserPropertiesV1')
Assert-Equal $u.SelectSingleNode('//m:Username', $ns).InnerText 'image' 'user name'
Assert-Equal $u.SelectSingleNode('//m:Password', $ns).InnerText 'p<a&s"s' 'password'
Assert-Equal $u.SelectSingleNode('//m:LogonDomain', $ns).InnerText 'Borealc.on.ca' 'domain'

# The setting.
Assert-Equal (Test-WiredSignInEnabled ([pscustomobject]@{ network = [pscustomobject]@{ signIn = $true } })) $true 'network.signIn on'
Assert-Equal (Test-WiredSignInEnabled ([pscustomobject]@{ share = $null })) $false 'off by default'
Assert-Equal (Test-WiredSignInEnabled $null) $false 'no settings'

# Deploy Settings reads the RADIUS check from this PC's own wired profile (netsh lan export, faked here).
$gp = '<LANProfile xmlns="http://www.microsoft.com/networking/LAN/profile/v1"><x><ServerValidation xmlns="urn:peap"><ServerNames>radius1.example.org;radius2.example.org</ServerNames><TrustedRootCA>11 22 33 44 55 66 77 88 99 00 aa bb cc dd ee ff 11 22 33 44 </TrustedRootCA><TrustedRootCA>' + ('B' * 40) + '</TrustedRootCA></ServerValidation></x></LANProfile>'
$local = Get-LocalWiredSignInTrust -Export { 'not xml', $gp } -IsTrustedRoot { param($t) $t -eq ('B' * 40) }
Assert-Equal "$($local.Trust.ServerNames -join ';')|$($local.Trust.TrustedRootThumbprint)" "radius1.example.org;radius2.example.org|$('B' * 40)" 'local profile: names and the root CA this PC trusts'
$other = $gp.Replace('radius1.', 'other.')
foreach ($first in $true, $false) {
    $choice = Get-LocalWiredSignInTrust -Export { if ($first) { $gp, $other } else { $other, $gp } } -IsTrustedRoot { param($t) $t -eq ('B' * 40) }
    Assert-Equal ($choice.Ambiguous -and -not $choice.Trust) $true 'conflicting wired profiles never depend on enumeration order'
}
$local = Get-LocalWiredSignInTrust -Export { } -IsTrustedRoot { $true }
Assert-Equal "$($null -eq $local.Trust)|$($local.Problem -like '*no wired 802.1X profile*')" 'True|True' 'no profile: no trust, says why'
$local = Get-LocalWiredSignInTrust -Export { $gp } -IsTrustedRoot { $false }
Assert-Equal ($local.Problem -like '*not in its Trusted Root*') $true 'root CA missing from this PC: says why'
$wild = $gp.Replace('radius1.example.org;radius2.example.org', 'radius.*\.example\.org')
Assert-Equal ((Get-LocalWiredSignInTrust -Export { $wild } -IsTrustedRoot { $true }).Problem -like '*exact DNS names*') $true 'pattern server names: says why'

# Connect-WiredSignIn with netsh faked: the calls it makes, the account file deleted, success read from netsh.
$work = Join-Path ([IO.Path]::GetTempPath()) "signin-$([guid]::NewGuid().ToString('N'))"
[void](New-Item -ItemType Directory -Path $work)
try {
    $calls = [Collections.Generic.List[string]]::new()
    $seen = @{ UserFile = $false }
    $run = {
        param($file, [string[]]$arguments)
        $line = "$file $($arguments -join ' ')"
        $calls.Add($line)
        if ($line -like '*set eapuserdata*') { $seen.UserFile = Test-Path (Join-Path $work 'wired-user.xml') }
        $text = if ($line -like '*show interfaces*') { "    Name : Ethernet`n    State : Connected. Authentication succeeded." } else { 'ok' }
        [pscustomobject]@{ Code = 0; Text = $text }
    }.GetNewClosure()
    $ok = Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $run -Interfaces { 'Ethernet' } -Sleep { }
    Assert-Equal $ok $true 'a signed-in port: success'
    Assert-Equal ($calls[0]) 'net.exe start dot3svc' 'starts Wired AutoConfig first'
    Assert-Equal (@($calls | Where-Object { $_ -like 'netsh.exe lan add profile filename=*wired-profile.xml interface=Ethernet' }).Count) 1 'adds the profile to the adapter'
    Assert-Equal (@($calls | Where-Object { $_ -like 'netsh.exe lan set eapuserdata filename=*wired-user.xml allusers=yes interface=Ethernet' }).Count) 1 'sets the account'
    Assert-Equal $seen.UserFile $true 'the account file is there for netsh'
    Assert-Equal (Test-Path (Join-Path $work 'wired-user.xml')) $false 'and deleted after (it holds the password)'
    Assert-Equal (@($calls | Where-Object { $_ -eq 'ipconfig.exe /renew' }).Count) 1 'asks DHCP again for the normal network'

    $refused = { param($file, [string[]]$arguments) [pscustomobject]@{ Code = 0; Text = $(if ("$arguments" -like '*show interfaces*') { 'State : Connected. Authentication failed.' } else { '' }) } }
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $refused -Interfaces { 'Ethernet' } -Sleep { }) $false 'a refused account: no success'

    # X1 Yoga on a USB adapter, 2026-12-21: a port with no 802.1X. Not a sign-in failure, so no warning in What happened.
    $openPort = { param($file, [string[]]$arguments) [pscustomobject]@{ Code = 0; Text = $(if ("$arguments" -like '*show interfaces*') { "Name : Ethernet`nState : Network cable unplugged`nName : Ethernet 2`nState : Connected. Network does not support authentication." } else { '' }) } }
    $before = @(Get-Content -LiteralPath $signInLog).Count
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $openPort -Interfaces { 'Ethernet'; 'Ethernet 2' } -Sleep { }) $false 'a port with no sign-in: nothing signed in'
    $added = @(Get-Content -LiteralPath $signInLog | Select-Object -Skip $before)
    Assert-Equal "$(@($added | Where-Object { $_ -like '*sign-in not needed*' }).Count)|$(@($added | Where-Object { $_ -like '*WARN*did not succeed*' }).Count)" '1|0' 'a port with no sign-in is logged as not needed, not as a warning'

    $noService = { param($file, [string[]]$arguments) [pscustomobject]@{ Code = 2; Text = 'The service name is invalid.' } }
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $noService -Interfaces { 'Ethernet' } -Sleep { }) $false 'an old boot image without Dot3Svc: no success'
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $run -Interfaces { } -Sleep { }) $false 'no wired adapter: no success'
    $calls.Clear()
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work -ServerNames 'radius1.example.org' -Run $run -Interfaces { 'Ethernet' } -Sleep { }) $false 'RADIUS names without a CA thumbprint: no sign-in'
    Assert-Equal $calls.Count 0 'half-filled trust settings never start network sign-in'
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work -Run $run -Interfaces { 'Ethernet' } -Sleep { }) $true 'both blank (Patrick, 2026-12-09): signs in without the server check'
    $calls.Clear()
    $rejectProfile = {
        param($file, [string[]]$arguments)
        $calls.Add("$file $($arguments -join ' ')")
        [pscustomobject]@{ Code = [int]("$arguments" -like '*add profile*'); Text = 'profile install failed' }
    }.GetNewClosure()
    Assert-Equal (Connect-WiredSignIn -Account 'CORP\image' -Password 'pw' -WorkDir $work @trustArgs -Run $rejectProfile -Interfaces { 'Ethernet' } -Sleep { }) $false 'failed trusted profile install stops sign-in'
    Assert-Equal (@($calls | Where-Object { $_ -like '*eapuserdata*' })).Count 0 'credentials are never set on a stale profile'
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

# Wiring: the boot image gets Dot3Svc, Find-ContentRoot signs in before it looks for the share.
Import-Module (Join-Path $repo 'src/AdkCheck.psm1') -Force
Assert-Equal ((Get-WinPEComponentNames) -contains 'WinPE-Dot3Svc') $true 'boot image has Wired AutoConfig'
$common = [IO.File]::ReadAllText((Join-Path $repo 'src/DeployCommon.Network.ps1'))
$find = $common.Substring($common.IndexOf('function Find-ContentRoot'))
Assert-Equal ($find -match "Network sign-in \(802\.1X\) is off in Deploy Settings") $true 'the log says when the sign-in is off'
Assert-Equal ($find -match "tick 'Sign in to the wired network with this account \(802\.1X\)'") $true 'error 53 with the sign-in off points to the tick box'
Assert-Equal ($find.IndexOf('Connect-WiredSignIn') -gt 0 -and $find.IndexOf('Connect-WiredSignIn') -lt $find.IndexOf('Connect-DeployShare -LocalName')) $true 'signs in before mapping the share'

Complete-Tests 'All network sign-in tests passed.'
