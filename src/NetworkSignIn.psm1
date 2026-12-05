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

function Get-WiredSignInProfileXml {
    <#
    .SYNOPSIS
        The wired profile: 802.1X, PEAP with MS-CHAP v2, user sign-in with the name and password set by
        Get-WiredSignInUserDataXml (not the Windows logon), no server certificate check (like the network's
        Group Policy profile, so WinPE needs no certificate).
    #>
    @'
<?xml version="1.0"?>
<LANProfile xmlns="http://www.microsoft.com/networking/LAN/profile/v1">
  <MSM>
    <security>
      <OneXEnforced>false</OneXEnforced>
      <OneXEnabled>true</OneXEnabled>
      <OneX xmlns="http://www.microsoft.com/networking/OneX/v1">
        <cacheUserData>true</cacheUserData>
        <authMode>user</authMode>
        <EAPConfig><EapHostConfig xmlns="http://www.microsoft.com/provisioning/EapHostConfig"><EapMethod><Type xmlns="http://www.microsoft.com/provisioning/EapCommon">25</Type><VendorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorId><VendorType xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorType><AuthorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</AuthorId></EapMethod><Config xmlns="http://www.microsoft.com/provisioning/EapHostConfig"><Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>25</Type><EapType xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV1"><ServerValidation><DisableUserPromptForServerValidation>true</DisableUserPromptForServerValidation><ServerNames></ServerNames></ServerValidation><FastReconnect>true</FastReconnect><InnerEapOptional>false</InnerEapOptional><Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>26</Type><EapType xmlns="http://www.microsoft.com/provisioning/MsChapV2ConnectionPropertiesV1"><UseWinLogonCredentials>false</UseWinLogonCredentials></EapType></Eap><EnableQuarantineChecks>false</EnableQuarantineChecks><RequireCryptoBinding>false</RequireCryptoBinding><PeapExtensions><PerformServerValidation xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">false</PerformServerValidation><AcceptServerName xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">false</AcceptServerName></PeapExtensions></EapType></Eap></Config></EapHostConfig></EAPConfig>
      </OneX>
    </security>
  </MSM>
</LANProfile>
'@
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
        [int]$WaitSeconds = 30
    )
    $ErrorActionPreference = 'Continue'
    $names = @(& $Interfaces)
    if (-not $names) { Write-DeployLog 'Network sign-in: no wired adapter' -Level WARN; return $false }
    $svc = & $Run 'net.exe' @('start', 'dot3svc')
    if ($svc.Code -ne 0 -and $svc.Text -notmatch '2182|already been started') {
        Write-DeployLog "Network sign-in: the Wired AutoConfig service did not start ($($svc.Text.Trim())). Rebuild the stick: the boot image needs WinPE-Dot3Svc." -Level WARN
        return $false
    }
    $profilePath = [IO.Path]::Combine($WorkDir, 'wired-profile.xml')
    $userPath = [IO.Path]::Combine($WorkDir, 'wired-user.xml')
    [IO.File]::WriteAllText($profilePath, (Get-WiredSignInProfileXml))
    try {
        [IO.File]::WriteAllText($userPath, (Get-WiredSignInUserDataXml -Account $Account -Password $Password))
        foreach ($n in $names) {
            $add = & $Run 'netsh.exe' @('lan', 'add', 'profile', "filename=$profilePath", "interface=$n")
            $user = & $Run 'netsh.exe' @('lan', 'set', 'eapuserdata', "filename=$userPath", 'allusers=yes', "interface=$n")
            [void](& $Run 'netsh.exe' @('lan', 'reconnect', "interface=$n"))
            Write-DeployLog "Network sign-in on ${n} as ${Account}: profile $(if ($add.Code -eq 0) { 'added' } else { "not added ($($add.Text.Trim()))" }), account $(if ($user.Code -eq 0) { 'set' } else { "not set ($($user.Text.Trim()))" })"
        }
    } finally {
        # The account file holds the password in clear text.
        try { [IO.File]::Delete($userPath) } catch { }
    }
    # The switch answers in a few seconds; then DHCP again for the address on the normal network.
    $ok = $false
    for ($t = 0; $t -lt $WaitSeconds -and -not $ok; $t += 3) {
        & $Sleep 3
        $state = (& $Run 'netsh.exe' @('lan', 'show', 'interfaces')).Text
        $ok = $state -match 'Authentication succeeded|Authenticated'
        # A refused account, or a port that does not ask for a sign-in at all: no use waiting.
        if (-not $ok -and $state -match 'Authentication failed|does not support authentication') { break }
    }
    Write-DeployLog "Network sign-in state: $((& $Run 'netsh.exe' @('lan', 'show', 'interfaces')).Text -replace '\s*\r?\n\s*', ' | ')"
    [void](& $Run 'ipconfig.exe' @('/renew'))
    if ($ok) { Write-DeployLog 'Network sign-in succeeded' } else { Write-DeployLog "Network sign-in did not succeed for ${Account}: check that this account may sign in to the wired network" -Level WARN }
    $ok
}

Export-ModuleMember -Function Split-NetworkAccount, Get-WiredSignInProfileXml, Get-WiredSignInUserDataXml, Test-WiredSignInEnabled,
    Get-WiredInterfaceNames, Connect-WiredSignIn
