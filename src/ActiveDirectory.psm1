# Reads the computers in Active Directory for the console's Computers tab, so they can be reimaged from there.
# Plain LDAP through System.DirectoryServices (ADSI): no RSAT or ActiveDirectory module needed on the console PC.
# The console PC can be joined to the domain (the signed-in account is used) or not (a domain controller and an
# account are given). Only reads: nothing in Active Directory is changed.
# PowerShell 5.1 compatible. Everything but Get-AdComputers and Get-AdDefaultDomain
# works without a domain, for the tests.

function ConvertTo-DomainDN {
    # corp.example.com -> DC=corp,DC=example,DC=com. A DN that is given stays as it is.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Domain)
    $d = $Domain.Trim().TrimEnd('.')
    if (-not $d) { return '' }
    if ($d -match '(?i)^DC=') { return $d }
    (@($d -split '\.' | Where-Object { $_ } | ForEach-Object { "DC=$_" })) -join ','
}

function Split-AdDN {
    # The parts of a distinguished name, without splitting on escaped commas (OU=Smith\, John).
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DN)
    if (-not $DN) { return @() }
    @([regex]::Split($DN, '(?<!\\),') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-AdParentDN {
    # CN=PC01,OU=Laptops,DC=corp,DC=local -> OU=Laptops,DC=corp,DC=local
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DN)
    $parts = @(Split-AdDN $DN)
    if ($parts.Count -lt 2) { return '' }
    ($parts[1..($parts.Count - 1)]) -join ','
}

function ConvertTo-AdFriendlyPath {
    # OU=Laptops,OU=Sales,DC=corp,DC=local -> Sales/Laptops (top first, as Active Directory Users and Computers
    # shows it). The domain part is left out; a DN that is only the domain is '(domain root)'.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DN)
    $names = @(Split-AdDN $DN | Where-Object { $_ -notmatch '(?i)^DC=' } | ForEach-Object { ($_ -replace '^[A-Za-z]+=', '') -replace '\\(.)', '$1' })
    if (-not $names) { return $(if ($DN) { '(domain root)' } else { '' }) }
    [array]::Reverse($names)
    $names -join '/'
}

function Get-AdJoinOU {
    # The OU to join a reimaged PC back into: its current parent. The default Computers container (CN=Computers) and
    # other CN= containers are not OUs; there the join is left to put it in the domain's default place ('').
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DN)
    $parent = Get-AdParentDN $DN
    if ($parent -match '(?i)^OU=') { $parent } else { '' }
}

function ConvertTo-LdapFilterValue {
    # Escapes a value for an LDAP filter (RFC 4515). With -AllowWildcard a * stays a wildcard.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value, [switch]$AllowWildcard)
    $sb = [Text.StringBuilder]::new()
    foreach ($c in $Value.ToCharArray()) {
        switch ($c) {
            '\' { [void]$sb.Append('\5c') }
            '(' { [void]$sb.Append('\28') }
            ')' { [void]$sb.Append('\29') }
            '*' { if ($AllowWildcard) { [void]$sb.Append('*') } else { [void]$sb.Append('\2a') } }
            ([char]0) { [void]$sb.Append('\00') }
            default { [void]$sb.Append($c) }
        }
    }
    $sb.ToString()
}

function Get-AdComputerFilter {
    # The LDAP filter for the computer search. Name: part of a name (LAB matches LAB-01 and XLAB) or a pattern
    # with * (LAB-*). Disabled accounts and servers (domain controllers among them) are left out unless asked for.
    param([string]$Name, [switch]$IncludeDisabled, [switch]$IncludeServers)
    $f = '(objectCategory=computer)(objectClass=computer)'
    $n = "$Name".Trim()
    if ($n) {
        if ($n -notmatch '\*') { $n = "*$n*" }
        $f += "(name=$(ConvertTo-LdapFilterValue $n -AllowWildcard))"
    }
    # 1.2.840.113556.1.4.803 = bitwise AND; userAccountControl bit 2 = account disabled.
    if (-not $IncludeDisabled) { $f += '(!(userAccountControl:1.2.840.113556.1.4.803:=2))' }
    # 8192 = SERVER_TRUST_ACCOUNT (domain controllers).
    if (-not $IncludeServers) { $f += '(!(operatingSystem=*Server*))(!(userAccountControl:1.2.840.113556.1.4.803:=8192))' }
    "(&$f)"
}

function Get-AdLdapPath {
    # LDAP://dc01.corp.local/OU=Laptops,DC=corp,DC=local. Without a server the domain is found through DNS
    # (serverless binding), which works on a PC joined to it. A / in a DN must be escaped in an ADsPath.
    param([string]$Server, [Parameter(Mandatory)][string]$DN)
    $escaped = $DN -replace '(?<!\\)/', '\/'
    if ("$Server".Trim()) { "LDAP://$($Server.Trim())/$escaped" } else { "LDAP://$escaped" }
}

function ConvertFrom-AdFileTime {
    # lastLogonTimestamp is a Windows FILETIME (100 ns since 1601, UTC). 0 or missing = never.
    param($Value)
    if ($null -eq $Value) { return $null }
    try { $v = [int64]$Value } catch { return $null }
    if ($v -le 0 -or $v -ge [DateTime]::MaxValue.ToFileTimeUtc()) { return $null }
    [DateTime]::FromFileTimeUtc($v).ToLocalTime()
}

function Get-AdValue($Properties, [string]$Name) {
    # First value of a property from a SearchResult's Properties (keys are lower case), or a hashtable in tests.
    $v = $Properties[$Name.ToLowerInvariant()]
    if ($null -eq $v) { return $null }
    if ($v -is [string]) { return $v }
    if ($v -is [Collections.IEnumerable]) { foreach ($x in $v) { return $x }; return $null }
    $v
}

function ConvertFrom-AdComputerProperties {
    # One grid row from one search result's properties.
    param([Parameter(Mandatory)]$Properties)
    $dn = "$(Get-AdValue $Properties 'distinguishedName')"
    $name = "$(Get-AdValue $Properties 'name')"
    if (-not $name) { $name = "$(Get-AdValue $Properties 'cn')" }
    $dns = "$(Get-AdValue $Properties 'dNSHostName')"
    $uac = Get-AdValue $Properties 'userAccountControl'
    $last = ConvertFrom-AdFileTime (Get-AdValue $Properties 'lastLogonTimestamp')
    [pscustomobject]@{
        Name              = $name.ToUpperInvariant()
        DnsName           = $dns
        Address           = if ($dns) { $dns } else { $name }
        OperatingSystem   = "$(Get-AdValue $Properties 'operatingSystem')"
        OSVersion         = "$(Get-AdValue $Properties 'operatingSystemVersion')"
        LastLogon         = $last
        LastLogonText     = if ($last) { $last.ToString('yyyy-MM-dd') } else { 'never' }
        OUPath            = ConvertTo-AdFriendlyPath (Get-AdParentDN $dn)
        JoinOU            = Get-AdJoinOU $dn
        Enabled           = -not ($uac -and (([int64]$uac -band 2) -ne 0))
        Description       = "$(Get-AdValue $Properties 'description')"
        DistinguishedName = $dn
        NotInDomain       = $false
    }
}

function New-LocalComputerRow {
    # A grid row for a PC found by IP that is not in Active Directory (a workgroup laptop on the same network). It is
    # has no agent, so it is reimaged from the USB stick; it has no OU to join back into.
    param([Parameter(Mandatory)][string]$Ip, [string]$Name)
    $shown = if ("$Name".Trim()) { "$Name".Trim().ToUpperInvariant() } else { $Ip }
    [pscustomobject]@{
        Name              = $shown
        DnsName           = ''
        Address           = $Ip
        OperatingSystem   = ''
        OSVersion         = ''
        LastLogon         = $null
        LastLogonText     = ''
        OUPath            = '(not in the domain)'
        JoinOU            = ''
        Enabled           = $true
        Description       = 'Not in Active Directory: reimage it from the USB stick'
        DistinguishedName = ''
        NotInDomain       = $true
    }
}

function Get-AdDomainFromAccount {
    # The DNS domain in an account written user@corp.local. CORP\user names only the short (NetBIOS) domain, which
    # LDAP cannot find by itself: ''.
    param([AllowEmptyString()][AllowNull()][string]$Account)
    if ("$Account".Trim() -match '^[^@\\\s]+@([A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)$') { return $Matches[1].ToLowerInvariant() }
    ''
}

function Resolve-AdDomain {
    # The domain the Computers tab reads: from the domain controller's full name (dc01.corp.local), else from the
    # Deploy Settings account (user@corp.local), else the one an older console saved, else this PC's own.
    param([string]$Server, [string]$Account, [string]$Saved, [string]$Default)
    if ("$Server".Trim() -notmatch '^[\d.]+$' -and "$Server".Trim() -match '^[A-Za-z0-9-]+\.([A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)$') { return $Matches[1].ToLowerInvariant() }
    $d = Get-AdDomainFromAccount $Account
    if ($d) { return $d }
    if ("$Saved".Trim()) { return "$Saved".Trim() }
    "$Default"
}

function Get-AdDefaultDomain {
    # The domain the console PC (or else the signed-in user) belongs to, or '' when it is in a workgroup.
    try { return [DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain().Name } catch { }
    if ($env:USERDNSDOMAIN) { return $env:USERDNSDOMAIN.ToLowerInvariant() }
    ''
}

function New-AdDirectoryEntry {
    param([Parameter(Mandatory)][string]$Path, [pscredential]$Credential)
    if ($Credential) {
        New-Object DirectoryServices.DirectoryEntry($Path, $Credential.UserName, $Credential.GetNetworkCredential().Password)
    } else {
        New-Object DirectoryServices.DirectoryEntry($Path)
    }
}

function Invoke-AdSearch {
    # Paged search (Active Directory returns at most 1000 results per page otherwise). Returns each result's Properties.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Filter, [string[]]$Properties, [pscredential]$Credential)
    $entry = New-AdDirectoryEntry -Path $Path -Credential $Credential
    $searcher = New-Object DirectoryServices.DirectorySearcher($entry)
    try {
        $searcher.Filter = $Filter
        $searcher.PageSize = 500
        $searcher.SearchScope = 'Subtree'
        foreach ($p in $Properties) { [void]$searcher.PropertiesToLoad.Add($p) }
        $results = $searcher.FindAll()
        try { foreach ($r in $results) { , $r.Properties } } finally { $results.Dispose() }
    } catch [Runtime.InteropServices.COMException] {
        # 0x8007203A: the server is not operational; 0x8007052E: wrong user name or password.
        throw "Active Directory did not answer at $Path`: $($_.Exception.Message.Trim())"
    } finally { $searcher.Dispose(); $entry.Dispose() }
}

function Get-AdComputers {
    <#
    .SYNOPSIS
        The computer accounts in a domain, or in one OU and the OUs under it, as grid rows.
    .EXAMPLE
        Get-AdComputers -Domain corp.local -SearchBase 'OU=Laptops,DC=corp,DC=local' -Name 'LAB-*'
    #>
    param(
        [string]$Domain,          # corp.local; empty = the console PC's domain
        [string]$Server,          # a domain controller, needed when the console PC is not in the domain
        [string]$SearchBase,      # an OU's DN; empty = the whole domain
        [string]$Name,
        [switch]$IncludeDisabled,
        [switch]$IncludeServers,
        [pscredential]$Credential
    )
    if (-not $Domain) { $Domain = Get-AdDefaultDomain }
    $base = if ($SearchBase) { $SearchBase } else { ConvertTo-DomainDN $Domain }
    if (-not $base) { throw 'Type the domain name (for example corp.local): this PC is not joined to a domain.' }
    $filter = Get-AdComputerFilter -Name $Name -IncludeDisabled:$IncludeDisabled -IncludeServers:$IncludeServers
    $props = 'name', 'cn', 'dNSHostName', 'operatingSystem', 'operatingSystemVersion', 'lastLogonTimestamp', 'userAccountControl', 'description', 'distinguishedName'
    @(Invoke-AdSearch -Path (Get-AdLdapPath -Server $Server -DN $base) -Filter $filter -Properties $props -Credential $Credential |
        ForEach-Object { ConvertFrom-AdComputerProperties $_ } | Sort-Object OUPath, Name)
}

function ConvertFrom-BitLockerKeyProperties {
    <#
    .SYNOPSIS
        One BitLocker recovery key from an msFVE-RecoveryInformation object's properties: { Date, KeyId, Password }.
        Its name is "2026-11-30T14:02:11-05:00{8F1C...}": the date it was saved and the key protector id (the id
        Windows shows on the recovery screen, first 8 characters).
    #>
    param([Parameter(Mandatory)]$Properties)
    $name = "$(Get-AdValue $Properties 'name')"
    if (-not $name) { $name = "$(Get-AdValue $Properties 'cn')" }
    $date = $null; $id = ''
    if ($name -match '^(?<d>[^{]+)\{(?<id>[0-9A-Fa-f-]+)\}') {
        $id = $Matches.id.ToUpperInvariant()
        $d = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($Matches.d, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { $date = $d.LocalDateTime }
    }
    [pscustomobject]@{ Date = $date; KeyId = $id; Password = "$(Get-AdValue $Properties 'msFVE-RecoveryPassword')" }
}

function Get-AdBitLockerKeys {
    # The BitLocker recovery keys saved under a computer account, newest first. Reading them needs the right to read
    # msFVE-RecoveryPassword (Domain Admins by default, or delegated to the IT team).
    param([Parameter(Mandatory)][string]$DistinguishedName, [string]$Server, [pscredential]$Credential)
    @(Invoke-AdSearch -Path (Get-AdLdapPath -Server $Server -DN $DistinguishedName) -Filter '(objectClass=msFVE-RecoveryInformation)' `
        -Properties @('name', 'cn', 'msFVE-RecoveryPassword') -Credential $Credential |
        ForEach-Object { ConvertFrom-BitLockerKeyProperties $_ } | Sort-Object { if ($_.Date) { $_.Date } else { [datetime]::MinValue } } -Descending)
}

function ConvertFrom-LapsProperties {
    <#
    .SYNOPSIS
        The local administrator password Windows LAPS (msLAPS-Password: {"n":"Administrator","t":"...","p":"..."}) or
        legacy LAPS (ms-Mcs-AdmPwd) saved on a computer account: { Account, Password, Expires, Encrypted, Kind }.
        Encrypted: Windows LAPS keeps it in msLAPS-EncryptedPassword, which only Get-LapsADPassword can read.
    #>
    param([Parameter(Mandatory)]$Properties)
    $fromFileTime = { param($v) $n = [int64]0; if ([int64]::TryParse("$v", [ref]$n) -and $n -gt 0) { [datetime]::FromFileTimeUtc($n).ToLocalTime() } else { $null } }
    $json = "$(Get-AdValue $Properties 'msLAPS-Password')"
    if ($json) {
        try { $o = $json | ConvertFrom-Json } catch { $o = $null }
        if ($o) { return [pscustomobject]@{ Account = "$($o.n)"; Password = "$($o.p)"; Expires = (& $fromFileTime (Get-AdValue $Properties 'msLAPS-PasswordExpirationTime')); Encrypted = $false; Kind = 'Windows LAPS' } }
    }
    $enc = Get-AdValue $Properties 'msLAPS-EncryptedPassword'
    if ($enc) { return [pscustomobject]@{ Account = ''; Password = ''; Expires = (& $fromFileTime (Get-AdValue $Properties 'msLAPS-PasswordExpirationTime')); Encrypted = $true; Kind = 'Windows LAPS (encrypted)' } }
    $legacy = "$(Get-AdValue $Properties 'ms-Mcs-AdmPwd')"
    if ($legacy) { return [pscustomobject]@{ Account = 'Administrator'; Password = $legacy; Expires = (& $fromFileTime (Get-AdValue $Properties 'ms-Mcs-AdmPwdExpirationTime')); Encrypted = $false; Kind = 'Legacy LAPS' } }
    $null
}

function Get-AdLapsPassword {
    <#
    .SYNOPSIS
        A computer's LAPS password: Get-LapsADPassword (the LAPS module, which also decrypts) when this PC has it, else
        the attributes (ConvertFrom-LapsProperties). $null when none is saved or the account can't read it.
    #>
    param([Parameter(Mandatory)][string]$DistinguishedName, [Parameter(Mandatory)][string]$Name, [string]$Server, [pscredential]$Credential)
    if (Get-Command Get-LapsADPassword -ErrorAction SilentlyContinue) {
        try {
            $a = @{ Identity = $Name; AsPlainText = $true; ErrorAction = 'Stop' }
            if ($Server) { $a.DomainController = $Server }
            if ($Credential) { $a.Credential = $Credential }
            $r = Get-LapsADPassword @a
            if ($r -and $r.Password) {
                return [pscustomobject]@{ Account = "$($r.Account)"; Password = "$($r.Password)"; Expires = $(if ($r.ExpirationTimestamp) { [datetime]$r.ExpirationTimestamp } else { $null }); Encrypted = $false; Kind = "Windows LAPS ($($r.Source))" }
            }
        } catch { }
    }
    $props = @(Invoke-AdSearch -Path (Get-AdLdapPath -Server $Server -DN $DistinguishedName) -Filter '(objectClass=computer)' `
        -Properties @('msLAPS-Password', 'msLAPS-EncryptedPassword', 'msLAPS-PasswordExpirationTime', 'ms-Mcs-AdmPwd', 'ms-Mcs-AdmPwdExpirationTime') -Credential $Credential)
    if ($props) { ConvertFrom-LapsProperties $props[0] } else { $null }
}

function Remove-AdComputerAccount {
    <#
    .SYNOPSIS
        Deletes one computer account (and what is under it, such as BitLocker recovery keys) from Active Directory, with
        the Deploy Settings account or this user's sign-in. The account needs the right to delete computer objects in
        that OU. Only CN=...,OU=... paths of computer accounts are taken.
    #>
    param([Parameter(Mandatory)][string]$DistinguishedName, [string]$Server, [pscredential]$Credential)
    if ($DistinguishedName -notmatch '^CN=[^,]+,.+DC=') { throw "Not a computer account path: $DistinguishedName" }
    $entry = New-AdDirectoryEntry -Path (Get-AdLdapPath -Server $Server -DN $DistinguishedName) -Credential $Credential
    try {
        if (@($entry.Properties['objectClass']) -notcontains 'computer') { throw "$DistinguishedName is not a computer account." }
        $entry.DeleteTree()
    } catch [Runtime.InteropServices.COMException] {
        throw "Active Directory refused to delete $DistinguishedName`: $($_.Exception.Message.Trim())"
    } finally { $entry.Dispose() }
}

function ConvertFrom-AdSearchText {
    <#
    .SYNOPSIS
        What the Computers tab's Name box asks for: a name or pattern (LAB, LAB-*), an IP address (10.1.2.34), or a
        name and an IP together (GWHZLG3 10.1.2.34). Returns Name (may be empty) and Ip (empty unless one was typed).
    #>
    param([string]$Text)
    $name = ''; $ip = ''
    foreach ($part in @("$Text".Trim() -split '[\s,;]+' | Where-Object { $_ })) {
        $a = $null
        if (-not $ip -and $part -match '^\d{1,3}(\.\d{1,3}){3}$' -and [Net.IPAddress]::TryParse($part, [ref]$a)) { $ip = $a.ToString() }
        elseif (-not $name) { $name = $part }
    }
    [pscustomobject]@{ Name = $name; Ip = $ip }
}

function ConvertFrom-NbtstatOutput {
    # The computer name in `nbtstat -A <ip>` output: the first <00> entry (the workstation name; a <00> GROUP entry
    # for the domain comes after it). Empty when the PC did not answer.
    param([string[]]$Lines)
    foreach ($l in @($Lines)) {
        if ("$l" -match '^\s*([^\s<]{1,15})\s*<00>') { return $Matches[1].ToUpperInvariant() }
    }
    ''
}

function Resolve-AdComputerNameFromIp {
    # The name of the PC at an IP address, asked from the PC itself (NetBIOS), else from reverse DNS. A reverse DNS
    # record can be as old as the forward one, so the reimage still checks that the PC answers with that name.
    param([Parameter(Mandatory)][string]$Ip)
    try {
        $name = ConvertFrom-NbtstatOutput -Lines @(& nbtstat.exe -A $Ip 2>$null)
        if ($name) { return $name }
    } catch { }
    try { return ([Net.Dns]::GetHostEntry($Ip).HostName -split '\.')[0].ToUpperInvariant() } catch { }
    ''
}

Export-ModuleMember -Function ConvertTo-DomainDN, Split-AdDN, Get-AdParentDN, ConvertTo-AdFriendlyPath, Get-AdJoinOU,
    ConvertTo-LdapFilterValue, Get-AdComputerFilter, Get-AdLdapPath, ConvertFrom-AdFileTime, ConvertFrom-AdComputerProperties,
    Get-AdDomainFromAccount, Resolve-AdDomain, Get-AdDefaultDomain, Get-AdComputers,
    ConvertFrom-AdSearchText, Remove-AdComputerAccount, ConvertFrom-BitLockerKeyProperties, Get-AdBitLockerKeys, ConvertFrom-LapsProperties, Get-AdLapsPassword, ConvertFrom-NbtstatOutput, Resolve-AdComputerNameFromIp, New-LocalComputerRow
