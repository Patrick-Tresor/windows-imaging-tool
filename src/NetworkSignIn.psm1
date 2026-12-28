# Wired network sign-in (802.1X) for WinPE: on networks where a switch port only lets a PC through after it signs
# in, WinPE signs in with the share account (PEAP with MS-CHAP v2, a user name and password), as Windows does with
# its Group Policy wired profile. Needs the WinPE-Dot3Svc component in the boot image. PowerShell 5.1 compatible.

function Split-NetworkAccount {
    <#
    .SYNOPSIS
        DOMAIN\user, user@domain.tld or user: the user name and the domain the sign-in sends.
    #>
    param([Parameter(Mandatory)][string]$Account)
    $a = $Account.Trim()
    if ($a -match '^([^\\]+)\\(.+)$') { return [pscustomobject]@{ User = $Matches[2]; Domain = $Matches[1] } }
    if ($a -match '^([^@]+)@(.+)$') { return [pscustomobject]@{ User = $Matches[1]; Domain = $Matches[2] } }
    [pscustomobject]@{ User = $a; Domain = '' }
}

function Get-WiredSignInTrust {
    # Both blank: $null, the profile then signs in without checking the server, like the network's own Group Policy
    # profile. Both filled: the server is checked. One without the other is refused.
    param([string[]]$ServerNames, [string]$TrustedRootThumbprint)
    $names = @($ServerNames | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    if (-not $names -and -not "$TrustedRootThumbprint".Trim()) { return $null }
    $dnsName = '^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$'
    if (-not $names -or @($names | Where-Object { $_ -notmatch $dnsName -or [Uri]::CheckHostName($_) -ne [UriHostNameType]::Dns }).Count) {
        throw 'Wired network sign-in requires the exact DNS names of the RADIUS servers in Deploy Settings.'
    }
    $thumbprint = ($TrustedRootThumbprint -replace '[\s:-]', '').ToUpperInvariant()
    if ($thumbprint -notmatch '^[A-F0-9]{40}$') {
        throw 'Wired network sign-in requires a 40-digit trusted root certificate thumbprint in Deploy Settings.'
    }
    [pscustomobject]@{ ServerNames = $names; TrustedRootThumbprint = $thumbprint }
}

function Get-WiredRootCertificate {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Thumbprint)
    if ([Security.Cryptography.X509Certificates.X509Certificate2]::GetCertContentType($Path) -ne 'Cert') {
        throw 'wired-root.cer must contain one public CA certificate.'
    }
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($Path)
    try {
        if (-not (Test-WiredRootCertificate -Certificate $certificate -Thumbprint $Thumbprint)) {
            throw 'wired-root.cer must be a CA certificate that matches the configured thumbprint.'
        }
        $certificate
    } catch {
        $certificate.Dispose()
        throw
    }
}

function Test-WiredRootCertificate {
    # A CA certificate (basic constraints CA=true) with this SHA-1 thumbprint.
    param([Parameter(Mandatory)]$Certificate, [Parameter(Mandatory)][string]$Thumbprint)
    $constraints = $Certificate.Extensions['2.5.29.19']
    $isCa = $constraints -and ([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($constraints, $constraints.Critical)).CertificateAuthority
    [bool]($Certificate.Thumbprint -eq $Thumbprint -and $isCa)
}

function Resolve-WiredRootCertificate {
    <#
    .SYNOPSIS
        The RADIUS root CA to put in the boot image, as raw bytes: config\wired-root.cer when it is there, else the
        certificate with that thumbprint in this PC's Trusted Root store (a domain PC already has the enterprise CA).
        WinPE's own root store is nearly empty, so without it the RADIUS server can never be trusted and the sign-in
        fails on the switch port. Throws when neither has it.
    #>
    param(
        [Parameter(Mandatory)][string]$Thumbprint,
        [string]$Path,
        [scriptblock]$FindInStore = {
            param($t)
            foreach ($location in 'LocalMachine', 'CurrentUser') {
                $store = [Security.Cryptography.X509Certificates.X509Store]::new('Root', $location)
                try {
                    $store.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
                    foreach ($c in $store.Certificates) { if ($c.Thumbprint -eq $t) { return [byte[]]$c.RawData } }
                } catch { } finally { $store.Close() }
            }
        }
    )
    if ($Path -and [IO.File]::Exists($Path)) {
        $certificate = Get-WiredRootCertificate -Path $Path -Thumbprint $Thumbprint
        try { return , [byte[]]$certificate.RawData } finally { $certificate.Dispose() }
    }
    $raw = & $FindInStore $Thumbprint
    if ($raw) {
        $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new([byte[]]$raw)
        try {
            if (Test-WiredRootCertificate -Certificate $certificate -Thumbprint $Thumbprint) { return , [byte[]]$certificate.RawData }
        } finally { $certificate.Dispose() }
    }
    throw "The RADIUS root CA $Thumbprint is not in this PC's Trusted Root certificates and there is no config\wired-root.cer. WinPE needs it to trust the network's sign-in server: export that CA certificate (.cer) and save it as config\wired-root.cer in the content root, then build again."
}

function Get-LocalWiredSignInTrust {
    <#
    .SYNOPSIS
        The RADIUS server names and root CA that this PC's own wired 802.1X profile checks (the network's Group
        Policy profile, read with netsh lan export profile), so nobody types them in Deploy Settings. Returns
        Trust (Get-WiredSignInTrust's object, or $null) and Problem (why none was found, one line).
    #>
    param(
        # The exported profiles' XML text. The default asks netsh for every wired profile on this PC.
        [scriptblock]$Export = {
            $dir = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'imaging-lan-' + [guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($dir)
            try {
                $null = & netsh.exe lan export profile "folder=$dir" 2>&1
                foreach ($f in [IO.Directory]::GetFiles($dir, '*.xml')) { [IO.File]::ReadAllText($f) }
            } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        },
        # True when this thumbprint is a CA in this PC's Trusted Root certificates.
        [scriptblock]$IsTrustedRoot = {
            param($t)
            try { [bool](Resolve-WiredRootCertificate -Thumbprint $t) } catch { $false }
        }
    )
    $profiles = @(try { & $Export } catch { })
    $problem = 'This PC has no wired 802.1X profile that checks the RADIUS server (netsh lan export profile found none).'
    $choices = @{}
    foreach ($text in $profiles) {
        try { $doc = [xml]"$text" } catch { continue }
        foreach ($sv in @($doc.SelectNodes("//*[local-name()='ServerValidation']"))) {
            $names = @("$(@($sv.SelectNodes("*[local-name()='ServerNames']"))[0].InnerText)" -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $roots = @($sv.SelectNodes("*[local-name()='TrustedRootCA']") | ForEach-Object { ($_.InnerText -replace '[\s:-]', '').ToUpperInvariant() } | Where-Object { $_ -match '^[A-F0-9]{40}$' })
            if (-not $names -or -not $roots) { continue }
            foreach ($root in $roots) {
                if (-not (& $IsTrustedRoot $root)) { $problem = "This PC's wired profile trusts a root CA that is not in its Trusted Root certificates."; continue }
                try {
                    $trust = Get-WiredSignInTrust -ServerNames ($names | Sort-Object -Unique) -TrustedRootThumbprint $root
                    $choices["$root|$($trust.ServerNames -join ';')"] = $trust
                } catch { $problem = "This PC's wired profile lists RADIUS names WinPE cannot use ($($names -join '; ')): exact DNS names only." }
            }
        }
    }
    if ($choices.Count -eq 1) { return [pscustomobject]@{ Trust = @($choices.Values)[0]; Problem = '' } }
    if ($choices.Count -gt 1) {
        return [pscustomobject]@{ Trust = $null; Ambiguous = $true; Problem = 'Multiple wired profiles have different RADIUS settings. Resolve the conflicting profiles before saving.' }
    }
    [pscustomobject]@{ Trust = $null; Problem = $problem }
}

function Get-WiredSignInProfileXml {
    <#
    .SYNOPSIS
        The wired profile: 802.1X, PEAP with MS-CHAP v2, user sign-in with the name and password set by
        Get-WiredSignInUserDataXml. With RADIUS names and a root CA thumbprint, the server is checked before the
        credentials are sent; with both blank, it is not (the same as the network's Group Policy profile).
    #>
    param([string[]]$ServerNames, [string]$TrustedRootThumbprint)
    $trust = Get-WiredSignInTrust -ServerNames $ServerNames -TrustedRootThumbprint $TrustedRootThumbprint
    $profileXml = @'
<?xml version="1.0"?>
<LANProfile xmlns="http://www.microsoft.com/networking/LAN/profile/v1">
  <MSM>
    <security>
      <OneXEnforced>false</OneXEnforced>
      <OneXEnabled>true</OneXEnabled>
      <OneX xmlns="http://www.microsoft.com/networking/OneX/v1">
        <cacheUserData>true</cacheUserData>
        <authMode>user</authMode>
        <EAPConfig><EapHostConfig xmlns="http://www.microsoft.com/provisioning/EapHostConfig"><EapMethod><Type xmlns="http://www.microsoft.com/provisioning/EapCommon">25</Type><VendorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorId><VendorType xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorType><AuthorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</AuthorId></EapMethod><Config xmlns="http://www.microsoft.com/provisioning/EapHostConfig"><Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>25</Type><EapType xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV1"><ServerValidation><DisableUserPromptForServerValidation>true</DisableUserPromptForServerValidation><ServerNames>__RADIUS_SERVER_NAMES__</ServerNames><TrustedRootCA>__RADIUS_ROOT_THUMBPRINT__</TrustedRootCA></ServerValidation><FastReconnect>true</FastReconnect><InnerEapOptional>false</InnerEapOptional><Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>26</Type><EapType xmlns="http://www.microsoft.com/provisioning/MsChapV2ConnectionPropertiesV1"><UseWinLogonCredentials>false</UseWinLogonCredentials></EapType></Eap><EnableQuarantineChecks>false</EnableQuarantineChecks><RequireCryptoBinding>false</RequireCryptoBinding><PeapExtensions><PerformServerValidation xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">true</PerformServerValidation><AcceptServerName xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">true</AcceptServerName></PeapExtensions></EapType></Eap></Config></EapHostConfig></EAPConfig>
      </OneX>
    </security>
  </MSM>
</LANProfile>
'@
    if (-not $trust) {
        return $profileXml.Replace('<TrustedRootCA>__RADIUS_ROOT_THUMBPRINT__</TrustedRootCA>', '').Replace('__RADIUS_SERVER_NAMES__', '').
            Replace('MsPeapConnectionPropertiesV2">true</PerformServerValidation>', 'MsPeapConnectionPropertiesV2">false</PerformServerValidation>').
            Replace('MsPeapConnectionPropertiesV2">true</AcceptServerName>', 'MsPeapConnectionPropertiesV2">false</AcceptServerName>')
    }
    $profileXml.Replace('__RADIUS_SERVER_NAMES__', ($trust.ServerNames -join ';')).Replace('__RADIUS_ROOT_THUMBPRINT__', $trust.TrustedRootThumbprint)
}

function Get-WiredSignInUserDataXml {
    <#
    .SYNOPSIS
        The user name and password for the profile (netsh lan set eapuserdata). Holds the password in clear text:
        written to a file only for the netsh call, then deleted.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Password)
    $a = Split-NetworkAccount $Account
    $esc = { param($t) [Security.SecurityElement]::Escape("$t") }
    @"
<?xml version="1.0"?>
<EapHostUserCredentials xmlns="http://www.microsoft.com/provisioning/EapHostUserCredentials" xmlns:eapCommon="http://www.microsoft.com/provisioning/EapCommon" xmlns:baseEap="http://www.microsoft.com/provisioning/BaseEapMethodUserCredentials">
  <EapMethod><eapCommon:Type>25</eapCommon:Type><eapCommon:AuthorId>0</eapCommon:AuthorId></EapMethod>
  <Credentials xmlns:eapUser="http://www.microsoft.com/provisioning/EapUserPropertiesV1" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:baseEap="http://www.microsoft.com/provisioning/BaseEapUserPropertiesV1" xmlns:MsPeap="http://www.microsoft.com/provisioning/MsPeapUserPropertiesV1" xmlns:MsChapV2="http://www.microsoft.com/provisioning/MsChapV2UserPropertiesV1">
    <baseEap:Eap>
      <baseEap:Type>25</baseEap:Type>
      <MsPeap:EapType>
        <baseEap:Eap>
          <baseEap:Type>26</baseEap:Type>
          <MsChapV2:EapType>
            <MsChapV2:Username>$(& $esc $a.User)</MsChapV2:Username>
            <MsChapV2:Password>$(& $esc $Password)</MsChapV2:Password>
            <MsChapV2:LogonDomain>$(& $esc $a.Domain)</MsChapV2:LogonDomain>
          </MsChapV2:EapType>
        </baseEap:Eap>
      </MsPeap:EapType>
    </baseEap:Eap>
  </Credentials>
</EapHostUserCredentials>
"@
}

function Test-WiredSignInEnabled {
    # deploy-settings.json network.signIn: WinPE signs in to the wired network (802.1X) with the share account.
    param($Settings)
    [bool]($Settings -and $Settings.PSObject.Properties['network'] -and $Settings.network -and
        $Settings.network.PSObject.Properties['signIn'] -and $Settings.network.signIn)
}

function Get-WiredInterfaceNames {
    # Wired adapters by connection name ("Ethernet"), the name netsh lan takes.
    @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object { "$($_.NetworkInterfaceType)" -like '*Ethernet*' } | ForEach-Object { "$($_.Name)" })
}

function Connect-WiredSignIn {
    <#
    .SYNOPSIS
        WinPE: signs every wired adapter in to the network (802.1X) with this account, then asks DHCP again, since the
        switch moves a signed-in port to the normal network. Writes what it did and netsh's state to the deploy log.
        Returns whether the sign-in went through on at least one adapter.
    #>
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Password,
        [string]$WorkDir = $env:TEMP,
        [scriptblock]$Run = { param($file, [string[]]$arguments) $out = & $file @arguments 2>&1; [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($out) -join "`n") } },
        [scriptblock]$Interfaces = { Get-WiredInterfaceNames },
        [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s },
        [int]$WaitSeconds = 30,
        [string[]]$ServerNames,
        [string]$TrustedRootThumbprint,
        [string]$RootCertificatePath
    )
    $ErrorActionPreference = 'Continue'
    $names = @(& $Interfaces)
    if (-not $names) { Write-DeployLog 'Network sign-in: no wired adapter' -Level WARN; return $false }
    try {
        $profileXml = Get-WiredSignInProfileXml -ServerNames $ServerNames -TrustedRootThumbprint $TrustedRootThumbprint
        $trust = Get-WiredSignInTrust -ServerNames $ServerNames -TrustedRootThumbprint $TrustedRootThumbprint
        if (-not $trust) { Write-DeployLog 'Network sign-in: no RADIUS server names in Deploy Settings, so the server is not checked' }
        if ($trust -and $RootCertificatePath -and [IO.File]::Exists($RootCertificatePath)) {
            if (-not (Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT')) {
                throw 'The media CA can only be installed inside WinPE.'
            }
            $certificate = Get-WiredRootCertificate -Path $RootCertificatePath -Thumbprint $trust.TrustedRootThumbprint
            $store = [Security.Cryptography.X509Certificates.X509Store]::new('Root', 'LocalMachine')
            try {
                $store.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
                $store.Add($certificate)
            } finally {
                $store.Close()
                $certificate.Dispose()
            }
        }
    } catch {
        Write-DeployLog "Network sign-in: $($_.Exception.Message) Rebuild the media after saving Deploy Settings." -Level WARN
        return $false
    }
    $svc = & $Run 'net.exe' @('start', 'dot3svc')
    if ($svc.Code -ne 0 -and $svc.Text -notmatch '2182|already been started') {
        Write-DeployLog "Network sign-in: the Wired AutoConfig service did not start ($($svc.Text.Trim())). Rebuild the stick: the boot image needs WinPE-Dot3Svc." -Level WARN
        return $false
    }
    $profilePath = [IO.Path]::Combine($WorkDir, 'wired-profile.xml')
    $userPath = [IO.Path]::Combine($WorkDir, 'wired-user.xml')
    $configured = $false
    try {
        [IO.File]::WriteAllText($profilePath, $profileXml)
        [IO.File]::WriteAllText($userPath, (Get-WiredSignInUserDataXml -Account $Account -Password $Password))
        foreach ($n in $names) {
            $add = & $Run 'netsh.exe' @('lan', 'add', 'profile', "filename=$profilePath", "interface=$n")
            if ($add.Code -ne 0) {
                Write-DeployLog "Network sign-in on $($n): trusted profile not added ($($add.Text.Trim())); skipping account setup." -Level WARN
                continue
            }
            $user = & $Run 'netsh.exe' @('lan', 'set', 'eapuserdata', "filename=$userPath", 'allusers=yes', "interface=$n")
            if ($user.Code -ne 0) {
                Write-DeployLog "Network sign-in on $($n): account not set ($($user.Text.Trim()))." -Level WARN
                continue
            }
            $configured = $true
            [void](& $Run 'netsh.exe' @('lan', 'reconnect', "interface=$n"))
            Write-DeployLog "Network sign-in on ${n} as ${Account}: trusted profile added, account set"
        }
    } finally {
        # The account file holds the password in clear text.
        try { [IO.File]::Delete($userPath) } catch { }
        try { [IO.File]::Delete($profilePath) } catch { }
    }
    if (-not $configured) { return $false }
    # The switch answers in a few seconds; then DHCP again for the address on the normal network.
    $ok = $false
    $state = ''
    for ($t = 0; $t -lt $WaitSeconds -and -not $ok; $t += 3) {
        & $Sleep 3
        $state = (& $Run 'netsh.exe' @('lan', 'show', 'interfaces')).Text
        $ok = $state -match 'Authentication succeeded|Authenticated'
        # A refused account, or a port that does not ask for a sign-in at all: no use waiting.
        if (-not $ok -and $state -match 'Authentication failed|does not support authentication') { break }
    }
    Write-DeployLog "Network sign-in state: $((& $Run 'netsh.exe' @('lan', 'show', 'interfaces')).Text -replace '\s*\r?\n\s*', ' | ')"
    [void](& $Run 'ipconfig.exe' @('/renew'))
    if ($ok) { Write-DeployLog 'Network sign-in succeeded' }
    elseif ($state -match 'does not support authentication' -and $state -notmatch 'Authentication failed') {
        # A bench port or switch with no 802.1X (X1 Yoga on a USB adapter, 2026-12-21): nothing to sign in to, and the
        # network works as it is. Not a warning: the What happened window listed it as a problem next to the real one.
        Write-DeployLog 'Network sign-in not needed: this network port does not ask for one'
    } else { Write-DeployLog "Network sign-in did not succeed for ${Account}: check that this account may sign in to the wired network" -Level WARN }
    $ok
}

Export-ModuleMember -Function Split-NetworkAccount, Get-WiredSignInTrust, Get-LocalWiredSignInTrust, Get-WiredRootCertificate, Test-WiredRootCertificate, Resolve-WiredRootCertificate, Get-WiredSignInProfileXml, Get-WiredSignInUserDataXml, Test-WiredSignInEnabled,
    Get-WiredInterfaceNames, Connect-WiredSignIn
