# Plain-PowerShell tests for reading computers from Active Directory (src/ActiveDirectory.psm1): distinguished
# names, OU paths, LDAP filters and turning search results into grid rows. No domain needed.
# Run: pwsh -File tests/ActiveDirectory.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/ActiveDirectory.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Domains and distinguished names
Assert-Equal (ConvertTo-DomainDN 'corp.example.com') 'DC=corp,DC=example,DC=com' 'a DNS domain becomes its DN'
Assert-Equal (ConvertTo-DomainDN 'corp.local.') 'DC=corp,DC=local' 'a trailing dot is ignored'
Assert-Equal (ConvertTo-DomainDN 'DC=corp,DC=local') 'DC=corp,DC=local' 'a DN stays as it is'
Assert-Equal (ConvertTo-DomainDN '') '' 'no domain gives no DN'

$dn = 'CN=PC01,OU=Laptops,OU=Sales,DC=corp,DC=local'
Assert-Equal (Get-AdParentDN $dn) 'OU=Laptops,OU=Sales,DC=corp,DC=local' 'parent of a computer is its OU'
Assert-Equal (Get-AdParentDN 'CN=PC\, old,OU=Lab,DC=corp,DC=local') 'OU=Lab,DC=corp,DC=local' 'an escaped comma in a name does not split it'
Assert-Equal (ConvertTo-AdFriendlyPath 'OU=Laptops,OU=Sales,DC=corp,DC=local') 'Sales/Laptops' 'OU path reads top first'
Assert-Equal (ConvertTo-AdFriendlyPath 'CN=Computers,DC=corp,DC=local') 'Computers' 'the default container has a short path'
Assert-Equal (ConvertTo-AdFriendlyPath 'DC=corp,DC=local') '(domain root)' 'the domain itself'
Assert-Equal (ConvertTo-AdFriendlyPath 'OU=R\&D\, Lab,DC=corp,DC=local') 'R&D, Lab' 'escapes are removed from the path'

Assert-Equal (Get-AdJoinOU $dn) 'OU=Laptops,OU=Sales,DC=corp,DC=local' 'a PC in an OU joins back into it'
Assert-Equal (Get-AdJoinOU 'CN=PC02,CN=Computers,DC=corp,DC=local') '' 'a PC in the Computers container gets no OU (the domain default)'

# LDAP paths and filters
Assert-Equal (Get-AdLdapPath -DN 'DC=corp,DC=local') 'LDAP://DC=corp,DC=local' 'serverless LDAP path'
Assert-Equal (Get-AdLdapPath -Server 'dc01.corp.local' -DN 'OU=A/B,DC=corp,DC=local') 'LDAP://dc01.corp.local/OU=A\/B,DC=corp,DC=local' 'LDAP path with a server escapes a slash in the DN'

Assert-Equal (ConvertTo-LdapFilterValue 'a(b)*c\d') 'a\28b\29\2ac\5cd' 'filter values are escaped'
Assert-Equal (ConvertTo-LdapFilterValue 'LAB-*' -AllowWildcard) 'LAB-*' 'a wildcard can stay'
$f = Get-AdComputerFilter
Assert-Equal ($f.StartsWith('(&(objectCategory=computer)(objectClass=computer)')) $true 'the filter finds computer accounts'
Assert-Equal ($f -match 'userAccountControl:1\.2\.840\.113556\.1\.4\.803:=2\)') $true 'disabled accounts are left out by default'
Assert-Equal ($f -match 'operatingSystem=\*Server\*') $true 'servers are left out by default'
Assert-Equal ($f -match ':=8192') $true 'domain controllers are left out by default'
$all = Get-AdComputerFilter -IncludeDisabled -IncludeServers
Assert-Equal $all '(&(objectCategory=computer)(objectClass=computer))' 'with disabled and servers the filter is only computers'
Assert-Equal ((Get-AdComputerFilter -Name 'LAB' -IncludeDisabled -IncludeServers)) '(&(objectCategory=computer)(objectClass=computer)(name=*LAB*))' 'a name without * matches part of a name'
Assert-Equal ((Get-AdComputerFilter -Name 'LAB-*' -IncludeDisabled -IncludeServers)) '(&(objectCategory=computer)(objectClass=computer)(name=LAB-*))' 'a pattern is used as it is'
Assert-Equal ((Get-AdComputerFilter -Name 'x)(name=*' -IncludeDisabled -IncludeServers)) '(&(objectCategory=computer)(objectClass=computer)(name=x\29\28name=*))' 'a name cannot change the filter'

# The domain of the Deploy Settings account
Assert-Equal (Get-AdDomainFromAccount 'svc-deploy@Corp.Local') 'corp.local' 'a user@domain account gives its DNS domain'
Assert-Equal (Get-AdDomainFromAccount 'CORP\svc-deploy') '' 'a DOMAIN\user account gives no DNS domain (the PC''s own is used)'
Assert-Equal (Get-AdDomainFromAccount '') '' 'no account gives no domain'
Assert-Equal (Resolve-AdDomain -Server 'DC01.Corp.Local' -Account 'x@other.com' -Default 'pc.local') 'corp.local' 'the domain controller''s full name gives the domain'
Assert-Equal (Resolve-AdDomain -Server 'dc01' -Account 'svc@corp.local' -Default 'pc.local') 'corp.local' 'a short DC name: the account''s domain'
Assert-Equal (Resolve-AdDomain -Server '10.0.0.5' -Account 'CORP\svc' -Default 'pc.local') 'pc.local' 'an IP and DOMAIN\user: this PC''s domain'
Assert-Equal (Resolve-AdDomain -Server '' -Account '' -Default 'pc.local') 'pc.local' 'nothing set: this PC''s domain'

# Last logon (FILETIME)
$when = [DateTime]::new(2026, 11, 2, 15, 30, 0, [DateTimeKind]::Utc)
Assert-Equal (ConvertFrom-AdFileTime $when.ToFileTimeUtc()).ToUniversalTime().ToString('o') $when.ToString('o') 'lastLogonTimestamp is read as a date'
Assert-Equal ($null -eq (ConvertFrom-AdFileTime 0)) $true 'a last logon of 0 is never'
Assert-Equal ($null -eq (ConvertFrom-AdFileTime ([int64]::MaxValue))) $true 'a last logon of the max value is never'
Assert-Equal ($null -eq (ConvertFrom-AdFileTime $null)) $true 'no last logon is never'

# Search results to rows: SearchResult.Properties has lower case keys and a list per property.
$props = @{
    name = @('pc01'); dnshostname = @('PC01.corp.local'); operatingsystem = @('Windows 11 Pro'); operatingsystemversion = @('10.0 (26100)')
    lastlogontimestamp = @($when.ToFileTimeUtc()); useraccountcontrol = @(4096); description = @('Reception'); distinguishedname = @($dn)
}
$row = ConvertFrom-AdComputerProperties $props
Assert-Equal $row.Name 'PC01' 'row name is upper case'
Assert-Equal $row.Address 'PC01.corp.local' 'the PC is reached by its DNS name'
Assert-Equal $row.OperatingSystem 'Windows 11 Pro' 'row operating system'
Assert-Equal $row.OUPath 'Sales/Laptops' 'row OU path'
Assert-Equal $row.JoinOU 'OU=Laptops,OU=Sales,DC=corp,DC=local' 'row join OU'
Assert-Equal $row.Enabled $true 'an enabled account'
Assert-Equal $row.LastLogonText ($when.ToLocalTime().ToString('yyyy-MM-dd')) 'last logon date text'
Assert-Equal $row.Description 'Reception' 'row description'

$bare = ConvertFrom-AdComputerProperties @{ cn = @('LAB-07'); useraccountcontrol = @(4098); distinguishedname = @('CN=LAB-07,CN=Computers,DC=corp,DC=local') }
Assert-Equal $bare.Name 'LAB-07' 'the cn is used when name is missing'
Assert-Equal $bare.Address 'LAB-07' 'without a DNS name the PC is reached by its name'
Assert-Equal $bare.Enabled $false 'a disabled account (userAccountControl bit 2)'
Assert-Equal $bare.LastLogonText 'never' 'a PC that never logged on'
Assert-Equal $bare.JoinOU '' 'a PC in the Computers container'

# The module stays ASCII (Windows PowerShell 5.1 reads a file without a BOM as ANSI).
$bytes = [IO.File]::ReadAllBytes((Join-Path $repo 'src/ActiveDirectory.psm1'))
Assert-Equal (@($bytes | Where-Object { $_ -gt 127 }).Count) 0 'ActiveDirectory.psm1 is ASCII'

# The Name box: a name, an IP address, or both
$q = ConvertFrom-AdSearchText '10.1.2.34'
Assert-Equal "$($q.Name)|$($q.Ip)" '|10.1.2.34' 'search: an IP address alone'
$q = ConvertFrom-AdSearchText ' GWHZLG3  10.1.2.34 '
Assert-Equal "$($q.Name)|$($q.Ip)" 'GWHZLG3|10.1.2.34' 'search: a name and its IP'
$q = ConvertFrom-AdSearchText '10.1.2.34, GWHZLG3'
Assert-Equal "$($q.Name)|$($q.Ip)" 'GWHZLG3|10.1.2.34' 'search: IP first, comma between'
$q = ConvertFrom-AdSearchText 'LAB-*'
Assert-Equal "$($q.Name)|$($q.Ip)" 'LAB-*|' 'search: a pattern stays a name'
$q = ConvertFrom-AdSearchText '10.1.2.999'
Assert-Equal "$($q.Name)|$($q.Ip)" '10.1.2.999|' 'search: a number that is not an IP is a name'
$nbt = @('', 'Ethernet:', 'Node IpAddress: [10.1.2.5] Scope Id: []', '', '           NetBIOS Remote Machine Name Table', '',
    '       Name               Type         Status', '    ---------------------------------------------',
    '    GWHZLG3        <00>  UNIQUE      Registered', '    BOREALC        <00>  GROUP       Registered', '    GWHZLG3        <20>  UNIQUE      Registered')
Assert-Equal (ConvertFrom-NbtstatOutput -Lines $nbt) 'GWHZLG3' 'nbtstat: the first <00> name is the PC'
Assert-Equal (ConvertFrom-NbtstatOutput -Lines @('Host not found.')) '' 'nbtstat: no answer gives no name'

# BitLocker recovery keys and LAPS passwords (Computers tab right-click)
$bk = ConvertFrom-BitLockerKeyProperties @{ name = '2026-11-30T14:02:11-05:00{8f1c2d3e-0000-1111-2222-333344445555}'; 'msfve-recoverypassword' = '111111-222222-333333-444444-555555-666666-777777-888888' }
Assert-Equal $bk.KeyId '8F1C2D3E-0000-1111-2222-333344445555' 'BitLocker: key id from the object name, upper case'
Assert-Equal $bk.Password '111111-222222-333333-444444-555555-666666-777777-888888' 'BitLocker: the recovery password'
Assert-Equal ($bk.Date -is [datetime]) $true 'BitLocker: the date the key was saved'
$bk2 = ConvertFrom-BitLockerKeyProperties @{ cn = 'not a key name'; 'msfve-recoverypassword' = 'x' }
Assert-Equal $bk2.KeyId '' 'BitLocker: an odd name gives no key id'
Assert-Equal $bk2.Date $null 'BitLocker: and no date'

$ft = [datetime]::new(2026, 12, 31, 12, 0, 0, [DateTimeKind]::Utc).ToFileTimeUtc()
$lp = ConvertFrom-LapsProperties @{ 'mslaps-password' = '{"n":"Administrator","t":"1d9","p":"S3cret!x"}'; 'mslaps-passwordexpirationtime' = "$ft" }
Assert-Equal $lp.Account 'Administrator' 'LAPS: Windows LAPS account'
Assert-Equal $lp.Password 'S3cret!x' 'LAPS: Windows LAPS password'
Assert-Equal $lp.Expires.ToUniversalTime().Date ([datetime]'2026-12-31') 'LAPS: expiry from the FILETIME'
Assert-Equal $lp.Encrypted $false 'LAPS: plain text is not encrypted'
$le = ConvertFrom-LapsProperties @{ 'mslaps-encryptedpassword' = [byte[]](1, 2, 3) }
Assert-Equal $le.Encrypted $true 'LAPS: an encrypted password is reported, not read'
$ll = ConvertFrom-LapsProperties @{ 'ms-mcs-admpwd' = 'OldLaps1' }
Assert-Equal $ll.Password 'OldLaps1' 'LAPS: legacy LAPS password'
Assert-Equal $ll.Kind 'Legacy LAPS' 'LAPS: legacy kind'
Assert-Equal (ConvertFrom-LapsProperties @{ cn = 'PC01' }) $null 'LAPS: none saved'

# With a domain controller set, the search base is that DC's own domain (RootDSE), not one guessed from the account or
# this PC: a wrong guess made the DC answer 'A referral was returned from the server' (Patrick, 2026-12-07).
$adSrc = Get-Content -Raw ([IO.Path]::Combine($PSScriptRoot, '..', 'src', 'ActiveDirectory.psm1'))
$getComputers = [regex]::Match($adSrc, '(?s)function Get-AdComputers \{.*?\r?\n\}').Value
Assert-Equal ($getComputers -match 'Get-AdNamingContext -Server') $true 'Get-AdComputers reads the domain from the domain controller'
Assert-Equal ($adSrc -match "RootDSE") $true 'from its RootDSE'

Complete-Tests 'All Active Directory tests passed.'
