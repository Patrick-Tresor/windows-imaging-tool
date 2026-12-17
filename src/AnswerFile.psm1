# Answer files: one XML per deployment profile (image, apps, disk, regional settings, naming,
# domain join, tasks).
# Used by Deploy-Image.ps1 in WinPE and by the admin console. PowerShell 5.1 compatible.

$script:Phases = 'POSTIMAGE', 'FIRSTBOOT', 'FIRSTLOGON'
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'AppPack.psm1')

function Get-XmlText {
    # Inner text of the first node matching an XPath, trimmed; $Default when missing or empty.
    param($Node, [string]$XPath, $Default = $null)
    $n = $Node.SelectSingleNode($XPath)
    if (-not $n) { return $Default }
    # PowerShell's XML adapter hides InnerText on attributes, so read .Value for those.
    $v = if ($n -is [Xml.XmlAttribute]) { $n.Value } else { $n.InnerText }
    if ("$v".Trim()) { "$v".Trim() } else { $Default }
}

function ConvertTo-Bool([string]$Value, [bool]$Default) {
    if (-not $Value) { return $Default }
    $Value -in 'true', '1', 'yes'
}

function Read-BitLockerNode($d) {
    # <bitlocker>: encrypt the OS drive at first boot. Defaults when the element is missing (BitLocker off).
    # Always TPM only and XTS-AES 256: an older file's encryptionMethod, protector (TpmPin) and PIN are ignored.
    [pscustomobject]@{
        Enabled           = ConvertTo-Bool (Get-XmlText $d 'bitlocker/enabled') $false
        UsedSpaceOnly     = ConvertTo-Bool (Get-XmlText $d 'bitlocker/usedSpaceOnly') $true
        BackupToAD        = ConvertTo-Bool (Get-XmlText $d 'bitlocker/backupToAD') $true
        RecoveryKeyFolder = Get-XmlText $d 'bitlocker/recoveryKeyFolder'
        RequireBackup     = ConvertTo-Bool (Get-XmlText $d 'bitlocker/requireBackup') $true
    }
}

function ConvertTo-LanguageList {
    # 'fr-CA; en-us' -> @('fr-CA', 'en-US'): language tags separated by ; or , or spaces, each once.
    param([string]$Text)
    $seen = @{}
    @(foreach ($t in @("$Text" -split '[;,\s]+' | Where-Object { $_ })) {
        $parts = $t.Split('-')
        $tag = (@($parts[0].ToLowerInvariant()) + @($parts | Select-Object -Skip 1 | ForEach-Object { if ($_.Length -eq 2) { $_.ToUpperInvariant() } else { $_ } })) -join '-'
        if (-not $seen.ContainsKey($tag.ToLowerInvariant())) { $seen[$tag.ToLowerInvariant()] = $true; $tag }
    })
}

function Get-LanguagePackPlan {
    <#
    .SYNOPSIS
        WinPE: the .cab files to add to the applied Windows for each language the answer file asks for, from
        <content root>\LanguagePacks\<tag>\ (the language pack first, then its Features on Demand: basic, fonts,
        handwriting, OCR, speech, text-to-speech), as { Packs = @({ Language, Cabs = @(paths) }), Missing }: Missing
        are the languages with no folder or no .cab in it. Language packs and their features must match the image's
        Windows build.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [string[]]$Languages)
    $plan = @(); $missing = @()
    foreach ($lang in @($Languages | Where-Object { $_ })) {
        $dir = [IO.Path]::Combine($ContentRoot, 'LanguagePacks', $lang)
        $cabs = @(if ([IO.Directory]::Exists($dir)) { [IO.Directory]::GetFiles($dir, '*.cab', [IO.SearchOption]::AllDirectories) })
        if (-not $cabs) { $missing += $lang; continue }
        # The language pack itself before its features: they need it.
        $order = { param($p) $n = [IO.Path]::GetFileName($p); if ($n -match '(?i)Client-Language-Pack|LanguagePack|_lp\.cab$|^lp\.cab$') { 0 } elseif ($n -match '(?i)LanguageFeatures-Basic') { 1 } else { 2 } }
        $plan += [pscustomobject]@{ Language = $lang; Cabs = @($cabs | Sort-Object { & $order $_ }, { [IO.Path]::GetFileName($_) }) }
    }
    [pscustomobject]@{ Packs = @($plan); Missing = @($missing) }
}

function Read-AnswerFile {
    <#
    .SYNOPSIS
        Parses an answer file into a flat object and validates it. Throws one error listing every problem.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$SkipValidation)

    [xml]$xml = Get-Content -Raw -Path $Path
    $d = $xml.SelectSingleNode('/deployment')
    if (-not $d) { throw "$Path is not a template (no <deployment> root)." }

    $a = [pscustomobject]@{
        Name                 = [IO.Path]::GetFileNameWithoutExtension($Path)
        Path                 = $Path
        Mode                 = Get-XmlText $d 'mode' 'Interactive'
        ImageFile            = Get-XmlText $d 'image/file'
        ImageIndex           = [int](Get-XmlText $d 'image/index' '1')
        ImageVersion         = Get-XmlText $d 'image/version'
        # -1: the first internal disk, picked at deploy (Resolve-TargetDisk). An old file's disk/number is ignored.
        DiskNumber           = -1
        DiskOption           = Get-XmlText $d 'disk/option' 'Recreate'
        DriverRoot           = Get-XmlText $d 'drivers/root' 'Drivers'
        AppLocation          = Get-XmlText $d 'applications/@location' 'Applications'
        Applications         = @()
        ProductKey           = Get-XmlText $d 'productKey'
        FullName             = Get-XmlText $d 'userInformation/fullName'
        Organization         = Get-XmlText $d 'userInformation/organization'
        TimeZone             = Get-XmlText $d 'regional/timeZone'
        InputLocale          = Get-XmlText $d 'regional/inputLocale'
        SystemLocale         = Get-XmlText $d 'regional/systemLocale'
        UILanguage           = Get-XmlText $d 'regional/uiLanguage'
        UILanguageFallback   = Get-XmlText $d 'regional/uiLanguageFallback'
        UserLocale           = Get-XmlText $d 'regional/userLocale'
        # Languages added to Windows at deploy from LanguagePacks\<tag> (Get-LanguagePackPlan).
        LanguagePacks        = @(ConvertTo-LanguageList (Get-XmlText $d 'regional/languagePacks'))
        NamingMode           = $(switch (Get-XmlText $d 'identification/naming/@mode' 'WMI') { 'Custom' { 'Custom' } 'Prompt' { 'Prompt' } default { 'WMI' } })
        WmiQuery             = Get-XmlText $d 'identification/naming/wmiQuery' 'SELECT SerialNumber FROM Win32_BIOS'
        CustomScheme         = Get-XmlText $d 'identification/naming/customScheme'
        Prefix               = Get-XmlText $d 'identification/naming/prefix' ''
        Membership           = Get-XmlText $d 'network/membership' 'Workgroup'
        Domain               = Get-XmlText $d 'network/domain'
        OrganizationalUnit   = Get-XmlText $d 'network/organizationalUnit'
        Workgroup            = Get-XmlText $d 'network/workgroup' 'WORKGROUP'
        JoinUser             = Get-XmlText $d 'network/joinCredentials/username'
        JoinDomain           = Get-XmlText $d 'network/joinCredentials/domain'
        JoinPasswordFile     = Get-XmlText $d 'network/joinCredentials/passwordFile'
        JoinPasswordEncrypted = Get-XmlText $d 'network/joinCredentials/encryptedPassword' ''
        EnableAdministrator  = ConvertTo-Bool (Get-XmlText $d 'options/enableAdministrator') $false
        AdminPasswordFile    = Get-XmlText $d 'options/administratorPasswordFile'
        AdminPasswordEncrypted = Get-XmlText $d 'options/administratorEncryptedPassword' ''
        TaskLocation         = Get-XmlText $d 'tasks/@location' 'Tasks'
        Tasks                = @()
        Reboot               = ConvertTo-Bool (Get-XmlText $d 'completion/reboot') $true
        Shutdown             = ConvertTo-Bool (Get-XmlText $d 'completion/shutdown') $false
        BitLocker            = Read-BitLockerNode $d
    }

    $a.Applications = @($d.SelectNodes('applications/application') |
        Sort-Object { [int]$_.GetAttribute('order') } |
        ForEach-Object { "$($_.InnerText)".Trim() } | Where-Object { $_ })
    # A task is a script from the task library (script="name"); its text is extra arguments. (A plain command, with
    # no script, is refused by Test-AnswerFile.)
    $a.Tasks = @($d.SelectNodes('tasks/task') | ForEach-Object {
        [pscustomobject]@{ Phase = $_.GetAttribute('phase').ToUpperInvariant(); Script = $_.GetAttribute('script').Trim(); Command = "$($_.InnerText)".Trim() }
    })
    # Extra network shares (<shares>) were removed: everything comes from the content share. An older answer file's
    # <shares> section is ignored, and dropped the next time it is saved.

    if ($SkipValidation) { return $a }
    $problems = @(Test-AnswerFile $a)
    if ($problems) { throw "Template $($a.Name) has problems:`n - " + ($problems -join "`n - ") }
    $a
}

function Test-AnswerFile {
    # Returns a list of problems; empty when the answer file can be deployed.
    param([Parameter(Mandatory)]$Answer)
    $a = $Answer
    if ($a.Mode -notin 'Interactive', 'Unattended') { "mode must be Interactive or Unattended, not '$($a.Mode)'." }
    if (-not $a.ImageFile) { 'image/file is required.' }
    if ($a.ImageIndex -lt 1) { 'image/index must be 1 or more.' }
    if ($a.ImageVersion -and $a.ImageVersion -notmatch '^\d{8}-\d{4}(-\d+)?$') { "image/version '$($a.ImageVersion)' must be a version time stamp such as 20261022-1530, or empty for the current image." }
    if ($a.DiskOption -ne 'Recreate') { "disk/option '$($a.DiskOption)' is not supported yet; only Recreate (wipe the disk and recreate partitions)." }
    if ($a.NamingMode -notin 'WMI', 'Custom', 'Prompt') { "identification/naming mode must be WMI, Custom or Prompt, not '$($a.NamingMode)'." }
    if ($a.NamingMode -eq 'Custom' -and -not $a.CustomScheme) { 'Custom naming needs identification/naming/customScheme.' }
    if ($a.Membership -notin 'Domain', 'Workgroup') { "network/membership must be Domain or Workgroup, not '$($a.Membership)'." }
    if ($a.Membership -eq 'Domain') {
        if (-not $a.Domain) { 'Domain membership needs network/domain.' }
        if (-not $a.JoinUser) { 'Domain membership needs the join account user name (network/joinCredentials/username).' }
        if (-not $a.JoinPasswordFile) { 'Domain membership needs the join account password file (network/joinCredentials/passwordFile).' }
        $account = Resolve-JoinAccount -Answer $a
        if ($account.Problem) { $account.Problem }
    }
    if ($a.EnableAdministrator -and -not $a.AdminPasswordFile) { 'options/enableAdministrator needs options/administratorPasswordFile.' }
    foreach ($t in $a.Tasks) {
        if ($t.Phase -notin $script:Phases) { "Task phase '$($t.Phase)' must be one of $($script:Phases -join ', ')." }
        $taskScript = if ($t.PSObject.Properties['Script']) { "$($t.Script)" } else { '' }
        if ($taskScript -and $taskScript -notmatch '^[A-Za-z0-9._-]+$') { "Task '$taskScript' isn't a task library name (letters, digits, dot, dash and underscore)." }
        elseif (-not $taskScript) { "The $($t.Phase) task '$($t.Command)' is a plain command, which no longer runs: make it a task on Apps and Tasks (New..., A task) and pick that task instead." }
    }
    foreach ($lp in @($(if ($a.PSObject.Properties['LanguagePacks']) { $a.LanguagePacks }))) {
        if ("$lp" -notmatch '^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8}){0,2}$') { "Language pack '$lp' must be a language tag such as fr-CA or en-US." }
    }
    if ($a.Prefix -and $a.Prefix.Length -gt 14) { 'identification/naming/prefix is longer than a computer name allows.' }
    # Windows Setup reads these in the specialize pass; a bad one stops it at "Getting ready" with
    # "could not parse or process the unattend answer file for pass [specialize]" (Microsoft-Windows-Shell-Setup).
    $keyProblem = Test-ProductKeyValue $a.ProductKey
    if ($keyProblem) { $keyProblem }
    $tzProblem = Test-TimeZoneId $a.TimeZone
    if ($tzProblem) { $tzProblem }
    foreach ($pair in @(@('userInformation/fullName', $a.FullName), @('userInformation/organization', $a.Organization))) {
        if ("$($pair[1])".Length -gt 256) { "$($pair[0]) is longer than the 256 characters Windows allows." }
    }
    $bl = $a.BitLocker
    if ($bl -and $bl.Enabled) {
        if ($bl.BackupToAD -and $a.Membership -ne 'Domain') { 'bitlocker/backupToAD needs domain membership; use recoveryKeyFolder for workgroup PCs.' }
        if ($bl.RecoveryKeyFolder -and $bl.RecoveryKeyFolder -notmatch '^\\\\[^\\]+\\.+') { "bitlocker/recoveryKeyFolder '$($bl.RecoveryKeyFolder)' must be a \\server\share path." }
        if ($bl.RequireBackup -and -not $bl.BackupToAD -and -not $bl.RecoveryKeyFolder) { 'bitlocker/requireBackup needs backupToAD or recoveryKeyFolder.' }
    }
}

function Test-UsableSerial {
    param([AllowEmptyString()][AllowNull()][string]$Serial)
    Test-HardwareSerial $Serial
}

function Select-UsableSerial {
    # The first value that is a real serial (not empty, not a maker's placeholder), or ''.
    param([AllowEmptyCollection()][AllowNull()][string[]]$Candidates = @())
    foreach ($c in $Candidates) { if ("$c".Trim() -and (Test-UsableSerial $c)) { return "$c".Trim() } }
    ''
}

function Get-PcSerial {
    # This PC's serial for naming, found by itself: the BIOS first, then the case (Win32_SystemEnclosure), the
    # product (Win32_ComputerSystemProduct) and the motherboard. Makers leave filler text in some of these places
    # (HP Pavilion: 'Chassis Serial Number' on the case), so the first real one wins. '' when none is real.
    $places = @(
        @('Win32_BIOS', 'SerialNumber'), @('Win32_SystemEnclosure', 'SerialNumber'),
        @('Win32_ComputerSystemProduct', 'IdentifyingNumber'), @('Win32_BaseBoard', 'SerialNumber'))
    $values = foreach ($pl in $places) {
        try { foreach ($i in @(Get-CimInstance -ClassName $pl[0] -ErrorAction Stop)) { "$($i.($pl[1]))" } } catch { }
    }
    Select-UsableSerial -Candidates @($values)
}

function Get-NamingWmiBody {
    # The WMI value a name is made from, or the BIOS serial when the query gave nothing or a maker's placeholder
    # such as 'Chassis Serial Number' (it would name every PC CHASSISSERIALNU). Empty when neither is usable.
    param([string]$WmiValue, [string]$Serial)
    if ("$WmiValue".Trim() -and (Test-UsableSerial $WmiValue)) { return "$WmiValue".Trim() }
    if ("$Serial".Trim() -and (Test-UsableSerial $Serial)) { return "$Serial".Trim() }
    ''
}

function Resolve-ComputerName {
    <#
    .SYNOPSIS
        Builds the computer name: prefix + WMI value (WMI), or prefix + scheme (Custom) where # is a random
        digit and {SERIAL} the BIOS serial. Cleaned to letters, digits and dashes, cut to 15 characters.
    #>
    param(
        [Parameter(Mandatory)]$Answer,
        [string]$WmiValue,          # result of the answer file's WMI query (Get-WmiNamingValue)
        [string]$Serial,
        [string]$Typed,             # operator's answer when NamingMode is Prompt
        [Random]$Random = [Random]::new()
    )
    $wmiBody = Get-NamingWmiBody -WmiValue $WmiValue -Serial $Serial
    $body = switch ($Answer.NamingMode) {
        'WMI'    { $wmiBody }
        'Prompt' { if ($Typed) { $Typed } else { $wmiBody } }
        'Custom' {
            $s = $Answer.CustomScheme -replace '\{SERIAL\}', $Serial
            -join ($s.ToCharArray() | ForEach-Object { if ($_ -eq '#') { $Random.Next(0, 10) } else { $_ } })
        }
    }
    $name = ("$($Answer.Prefix)$body" -replace '[^A-Za-z0-9-]', '').ToUpperInvariant().Trim('-')
    if (-not $name) { $name = "PC-$($Random.Next(100000, 999999))" }
    # Windows rejects a name that is only digits (a numeric serial or asset tag), so it gets a PC- prefix.
    if ($name -match '^[0-9]+$') { $name = "PC-$name" }
    $name.Substring(0, [Math]::Min(15, $name.Length)).TrimEnd('-')
}

function Get-ComputerNameExample {
    <#
    .SYNOPSIS
        The answer file editor's example on the Computer name page: the name Resolve-ComputerName builds on this PC
        (random digits fixed so it does not jump while typing) and short notes on what changed it.
    #>
    param(
        [Parameter(Mandatory)]$Answer,
        [string]$WmiValue,
        [string]$Serial
    )
    $notes = [Collections.Generic.List[string]]::new()
    $usesWmi = $Answer.NamingMode -in 'WMI', 'Prompt'
    if ($usesWmi) {
        $fallback = Get-NamingWmiBody -Serial $Serial
        $then = if ($fallback) { "the serial found in another place ($fallback) is used instead" } else { 'a made-up PC-###### name would be used' }
        if (-not "$WmiValue".Trim()) { $notes.Add("The WMI query returned nothing on this PC, so $then.") }
        elseif (-not (Test-UsableSerial $WmiValue)) { $notes.Add("The WMI query gives '$("$WmiValue".Trim())' on this PC, a placeholder the maker left in the BIOS, so the serial found in another place ($(if ($fallback) { $fallback } else { 'none' })) is used.") }
    }
    if ($Answer.NamingMode -eq 'Custom' -and "$($Answer.CustomScheme)" -match '\{SERIAL\}' -and -not "$Serial".Trim()) { $notes.Add('This PC has no serial number.') }
    $body = switch ($Answer.NamingMode) {
        'Custom' { ("$($Answer.CustomScheme)" -replace '\{SERIAL\}', $Serial) -replace '#', '0' }
        default  { Get-NamingWmiBody -WmiValue $WmiValue -Serial $Serial }
    }
    $raw = "$($Answer.Prefix)$body"
    $clean = ($raw -replace '[^A-Za-z0-9-]', '').Trim('-')
    if ($raw -match '[^A-Za-z0-9-]') { $notes.Add('Spaces and other characters are removed.') }
    if ($clean -match '^[0-9]+$') { $notes.Add('PC- is added: a name cannot be only digits.') }
    elseif ($clean.Length -gt 15) { $notes.Add("Cut to 15 characters ($($clean.ToUpperInvariant())).") }
    if ($Answer.NamingMode -eq 'Custom' -and "$($Answer.CustomScheme)" -match '#') { $notes.Add('Each # is a different random digit on every PC.') }
    if ($Answer.NamingMode -eq 'Prompt') { $notes.Add('The deploy wizard suggests this name and the technician types the real one.') }
    [pscustomobject]@{
        Name  = Resolve-ComputerName -Answer $Answer -WmiValue $WmiValue -Serial $Serial -Random ([Random]::new(7))
        Notes = @($notes)
    }
}

function Test-UnattendComputerName {
    # Why Windows Setup would reject a computer name in the specialize pass, or nothing when it is valid. Also the
    # WinPE wizard's check of the name the operator types, so both use the same rules.
    param([string]$Name)
    if (-not $Name) { return 'The computer name is empty.' }
    if ($Name.Length -gt 15) { return "Computer name '$Name' is longer than 15 characters." }
    if ($Name -notmatch '^[A-Za-z0-9-]+$') { return "Computer name '$Name' may only contain letters, digits and dashes." }
    if ($Name -match '^[0-9]+$') { return "Computer name '$Name' cannot be only digits." }
    if ($Name.StartsWith('-') -or $Name.EndsWith('-')) { return "Computer name '$Name' cannot start or end with a dash." }
}

function Test-ProductKeyValue {
    # A product key must be five groups of five; empty keeps the image's activation. A key for another edition
    # passes this check but still fails in Windows Setup, so the message says so.
    param([string]$Key)
    if (-not $Key) { return }
    if ($Key -notmatch '^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$') {
        # The value isn't repeated: it is sometimes a password typed in the wrong box.
        "The product key must be five groups of five letters or digits (XXXXX-XXXXX-XXXXX-XXXXX-XXXXX), or empty to keep the image's activation."
    }
}

$script:TimeZoneIds = $null
function Get-WindowsTimeZoneIds {
    # Windows time zone IDs (tzutil /l) from the registry; empty where there is no list to check against.
    if ($null -eq $script:TimeZoneIds) {
        $script:TimeZoneIds = @(try {
            $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\Time Zones')
            if ($k) { try { $k.GetSubKeyNames() } finally { $k.Close() } }
        } catch { })
    }
    $script:TimeZoneIds
}

function Test-TimeZoneId {
    # Unattend takes a Windows time zone ID such as Eastern Standard Time, not a display name or an IANA name.
    param([string]$Id)
    if (-not $Id) { return }
    $known = @(Get-WindowsTimeZoneIds)
    if ($known.Count -lt 10) { return }   # no list here (WinPE without the key, or not Windows): nothing to check
    if ($known -notcontains $Id) { "regional/timeZone '$Id' is not a Windows time zone ID (tzutil /l lists them, for example Eastern Standard Time)." }
}

function Get-WmiNamingValue {
    # Runs the answer file's WMI query and returns the first property of the first result.
    param([Parameter(Mandatory)][string]$Query)
    $r = Get-CimInstance -Query $Query | Select-Object -First 1
    if (-not $r) { return $null }
    # WMI can also return the class's key properties (Win32_BIOS Name is the BIOS version, 1.25.0), so the
    # property the query names comes first.
    $prop = $null
    if ($Query -match '(?i)^\s*SELECT\s+([A-Za-z0-9_]+)\s') {
        $selected = $Matches[1]
        $prop = $r.CimInstanceProperties | Where-Object { $_.Name -eq $selected -and $_.Value } | Select-Object -First 1
    }
    if (-not $prop) { $prop = $r.CimInstanceProperties | Where-Object { $_.Value -and $_.Name -notlike 'PS*' } | Select-Object -First 1 }
    if ($prop) { "$($prop.Value)".Trim() }
}

function ConvertFrom-SecretBytes {
    # A password file's text, whatever saved it: the console writes UTF-8 with a BOM, Notepad on Windows 11 UTF-8
    # without one, older Notepad ANSI. Windows PowerShell 5.1 (WinPE) reads a file without a BOM as ANSI, so an
    # accented password (e with an acute accent) from a BOM-less UTF-8 file came out as two other characters.
    param([byte[]]$Bytes = @())
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { return [Text.Encoding]::UTF8.GetString($Bytes, 3, $Bytes.Length - 3) }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { return [Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2) }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) { return [Text.Encoding]::BigEndianUnicode.GetString($Bytes, 2, $Bytes.Length - 2) }
    # No BOM: UTF-8 when the bytes are valid UTF-8 (plain ASCII is too), otherwise ANSI.
    try { return [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) } catch { }
    $ansi = try { [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage) } catch { [Text.Encoding]::GetEncoding(28591) }
    $ansi.GetString($Bytes)
}

function ConvertTo-XmlText([string]$Value) { [Security.SecurityElement]::Escape($Value) }

function Resolve-JoinAccount {
    <#
    .SYNOPSIS
        The account that joins the PC to the domain, split the way unattend.xml needs it (Credentials Domain and Username).
    .DESCRIPTION
        Windows signs in as Domain\Username, so a user name that already names its domain must not get a second one:
          svc                  -> the account's domain, or the domain being joined when that is empty
          CORP\svc             -> CORP and svc; a different account's domain is ignored (Note says so)
          svc@corp.example.com -> no domain, the UPN as it is
        Anything else (two backslashes, a domain with \ or @) is a Problem, which Test-AnswerFile reports
        before anything is erased. Account is what Windows will sign in as, for the logs.
    #>
    param([Parameter(Mandatory)]$Answer)
    $user = "$($Answer.JoinUser)".Trim()
    $accountDomain = "$($Answer.JoinDomain)".Trim()
    $r = [pscustomobject]@{ Domain = ''; User = $user; Account = ''; Problem = $null; ProblemField = $null; Note = $null }
    if ($accountDomain -match '[\\/@]') {
        $r.ProblemField = 'Domain'
        $r.Problem = "The join account's domain '$accountDomain' must be a domain name such as CORP, without \ or @ (network/joinCredentials/domain). Type DOMAIN\user in the user name instead."
        return $r
    }
    if (-not $user) { return $r }
    if ($user -match '^([^\\@/]+)\\([^\\@/]+)$') {
        $r.Domain = $Matches[1].Trim(); $r.User = $Matches[2].Trim()
        if ($accountDomain -and $accountDomain -ne $r.Domain) {
            $r.Note = "Join account: used $($r.Domain)\$($r.User) from the user name; the account's domain '$accountDomain' was ignored."
        }
    }
    elseif ($user -match '^[^\\@/]+@[^\\@/]+$') {
        # A UPN is complete on its own: Windows takes it with no domain in front.
        if ($accountDomain) { $r.Note = "Join account: used $user as typed; the account's domain '$accountDomain' was ignored." }
    }
    elseif ($user -match '[\\@/]') {
        $r.ProblemField = 'User'
        $r.Problem = "The join account user name '$user' must be user, DOMAIN\user or user@domain (network/joinCredentials/username)."
        return $r
    }
    else {
        $r.Domain = if ($accountDomain) { $accountDomain } else { "$($Answer.Domain)".Trim() }
    }
    $r.Account = if ($r.Domain) { "$($r.Domain)\$($r.User)" } else { $r.User }
    $r
}

# FirstBoot.ps1's backup start: a SYSTEM task at startup, created in specialize (New-UnattendXml).
$script:FirstBootTaskName = 'ImagingTool\FirstBoot'
function Get-FirstBootTaskCommand {
    param([switch]$Run)
    if ($Run) { return "schtasks.exe /Run /TN `"$script:FirstBootTaskName`"" }
    # Delayed startup also covers recovery and Windows editions that skip SetupComplete.cmd.
    "schtasks.exe /Create /F /TN `"$script:FirstBootTaskName`" /SC ONSTART /DELAY 0005:00 /RU SYSTEM /RL HIGHEST /TR `"powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\FirstBoot.ps1 -FromTask`""
}

function New-UnattendXml {
    <#
    .SYNOPSIS
        Builds unattend.xml (specialize + oobeSystem) from an answer file. Passwords are passed in, already read.
    #>
    param(
        [Parameter(Mandatory)]$Answer,
        [Parameter(Mandatory)][string]$ComputerName,
        [string]$JoinPassword,
        [string]$AdminPassword,
        # FIRSTLOGON command lines in order, with library tasks already turned into commands (Deploy-Image.ps1).
        # Not passed: the answer file's plain FIRSTLOGON commands.
        [string[]]$LogonCommands
    )
    $a = $Answer
    $nameProblem = Test-UnattendComputerName $ComputerName
    if ($nameProblem) { throw $nameProblem }
    $x = { param($v) ConvertTo-XmlText $v }
    $comp = 'processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"'

    $shell = @("      <ComputerName>$(& $x $ComputerName)</ComputerName>")
    if ($a.TimeZone)     { $shell += "      <TimeZone>$(& $x $a.TimeZone)</TimeZone>" }
    if ($a.FullName)     { $shell += "      <RegisteredOwner>$(& $x $a.FullName)</RegisteredOwner>" }
    if ($a.Organization) { $shell += "      <RegisteredOrganization>$(& $x $a.Organization)</RegisteredOrganization>" }
    if ($a.ProductKey)   { $shell += "      <ProductKey>$(& $x $a.ProductKey)</ProductKey>" }

    $join = if ($a.Membership -eq 'Domain') {
        $ou = if ($a.OrganizationalUnit) { "`n        <MachineObjectOU>$(& $x $a.OrganizationalUnit)</MachineObjectOU>" } else { '' }
        # Windows signs in as Domain\Username: see Resolve-JoinAccount. A UPN goes in with no Domain.
        $account = Resolve-JoinAccount -Answer $a
        if ($account.Problem) { throw $account.Problem }
        $credDomain = if ($account.Domain) { "`n          <Domain>$(& $x $account.Domain)</Domain>" } else { '' }
        @"
    <component name="Microsoft-Windows-UnattendedJoin" $comp>
      <Identification>
        <Credentials>$credDomain
          <Username>$(& $x $account.User)</Username>
          <Password>$(& $x $JoinPassword)</Password>
        </Credentials>
        <JoinDomain>$(& $x $a.Domain)</JoinDomain>$ou
      </Identification>
    </component>
"@
    } else {
        @"
    <component name="Microsoft-Windows-UnattendedJoin" $comp>
      <Identification>
        <JoinWorkgroup>$(& $x $a.Workgroup)</JoinWorkgroup>
      </Identification>
    </component>
"@
    }

    $intl = @()
    foreach ($pair in @(@('InputLocale', $a.InputLocale), @('SystemLocale', $a.SystemLocale), @('UILanguage', $a.UILanguage), @('UILanguageFallback', $a.UILanguageFallback), @('UserLocale', $a.UserLocale))) {
        if ($pair[1]) { $intl += "      <$($pair[0])>$(& $x $pair[1])</$($pair[0])>" }
    }
    $intlBlock = if ($intl) { "    <component name=`"Microsoft-Windows-International-Core`" $comp>`n$($intl -join "`n")`n    </component>`n" } else { '' }

    $accounts = ''
    if ($a.EnableAdministrator) {
        $accounts = @"
      <UserAccounts>
        <AdministratorPassword>
          <Value>$(& $x $AdminPassword)</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
"@
    }

    $logon = @($LogonCommands | Where-Object { $_ })
    $logonBlock = ''
    if ($logon) {
        $i = 0
        $cmds = foreach ($c in $logon) {
            $i++
            "        <SynchronousCommand wcm:action=`"add`">`n          <Order>$i</Order>`n          <CommandLine>$(& $x $c)</CommandLine>`n        </SynchronousCommand>"
        }
        $logonBlock = "      <FirstLogonCommands>`n$($cmds -join "`n")`n      </FirstLogonCommands>`n"
    }
    # HideLocalAccountScreen is documented for Windows Server only. Windows 11 (the Dell 5521, 26200) still showed
    # "Who's going to use this device?" with it, the domain join and the Administrator password all applied. What OOBE
    # checks is the UnattendCreatedUser flag, so specialize sets it whenever someone can sign in without a new account:
    # the built-in Administrator has a password, or the PC joins a domain.
    $skipAccount = $a.EnableAdministrator -or $a.Membership -eq 'Domain'
    $hideLocal = if ($skipAccount) { 'true' } else { 'false' }
    # Specialize creates the task that SetupComplete.cmd requests. Its startup trigger also covers deployments
    # that skip SetupComplete.cmd with an OEM product key and restarts that interrupt first boot.
    $sync = @()
    if ($skipAccount) { $sync += 'reg.exe add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\OOBE /v UnattendCreatedUser /t REG_DWORD /d 1 /f' }
    $sync += Get-FirstBootTaskCommand
    $j = 0
    $syncCmds = foreach ($c in $sync) {
        $j++
        "        <RunSynchronousCommand wcm:action=`"add`">`n          <Order>$j</Order>`n          <Path>$(& $x $c)</Path>`n        </RunSynchronousCommand>"
    }
    $deployBlock = "    <component name=`"Microsoft-Windows-Deployment`" $comp>`n      <RunSynchronous>`n$($syncCmds -join "`n")`n      </RunSynchronous>`n    </component>`n`n"

    @"
<?xml version="1.0" encoding="utf-8"?>
<!-- Generated by Deploy-Image.ps1 from template $(& $x $a.Name). -->
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" $comp>
$($shell -join "`n")
    </component>
$join$deployBlock  </settings>
  <settings pass="oobeSystem">
$intlBlock    <component name="Microsoft-Windows-Shell-Setup" $comp>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <HideLocalAccountScreen>$hideLocal</HideLocalAccountScreen>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
$accounts$logonBlock    </component>
  </settings>
</unattend>
"@
}

# What each pass and component of the generated unattend.xml may hold. Windows Setup stops with "could not parse or
# process the unattend answer file for pass [...]" on a setting in a pass that doesn't take it.
$script:UnattendSettings = @{
    'specialize|Microsoft-Windows-Shell-Setup'          = 'ComputerName', 'TimeZone', 'RegisteredOwner', 'RegisteredOrganization', 'ProductKey'
    'specialize|Microsoft-Windows-UnattendedJoin'       = @('Identification')
    'specialize|Microsoft-Windows-Deployment'           = @('RunSynchronous')
    'oobeSystem|Microsoft-Windows-International-Core'   = 'InputLocale', 'SystemLocale', 'UILanguage', 'UILanguageFallback', 'UserLocale'
    'oobeSystem|Microsoft-Windows-Shell-Setup'          = 'OOBE', 'UserAccounts', 'FirstLogonCommands'
}

function Test-UnattendXml {
    <#
    .SYNOPSIS
        Problems Windows Setup would stop on, checked in WinPE before the disk is erased: XML that doesn't parse,
        a component twice or in the wrong pass, a setting its pass doesn't take, and the specialize values Setup
        rejects (computer name, product key, time zone). Empty when the unattend is good.
    #>
    param([Parameter(Mandatory)][string]$Xml)
    $doc = $null
    try { $doc = [xml]$Xml } catch { return "unattend.xml is not valid XML: $($_.Exception.Message)" }
    $ns = 'urn:schemas-microsoft-com:unattend'
    $root = $doc.DocumentElement
    if ($root.LocalName -ne 'unattend' -or $root.NamespaceURI -ne $ns) { return "unattend.xml's root must be <unattend xmlns=`"$ns`">." }
    $seen = @{}
    foreach ($settings in @($root.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })) {
        $pass = $settings.GetAttribute('pass')
        foreach ($c in @($settings.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })) {
            $name = $c.GetAttribute('name')
            $key = "$pass|$name"
            if ($seen[$key]) { "Component $name is in the $pass pass twice."; continue }
            $seen[$key] = $true
            $allowed = $script:UnattendSettings[$key]
            if (-not $allowed) { "Component $name doesn't belong in the $pass pass."; continue }
            if ($c.GetAttribute('processorArchitecture') -ne 'amd64' -or $c.GetAttribute('publicKeyToken') -ne '31bf3856ad364e35') {
                "Component $name in the $pass pass needs processorArchitecture amd64 and publicKeyToken 31bf3856ad364e35."
            }
            foreach ($s in @($c.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })) {
                if ($s.NamespaceURI -ne $ns) { "$name setting $($s.Name) in the $pass pass is outside the unattend namespace." }
                elseif ($allowed -cnotcontains $s.LocalName) { "$name setting $($s.LocalName) doesn't belong in the $pass pass." }
            }
        }
    }
    $nsm = [Xml.XmlNamespaceManager]::new($doc.NameTable)
    $nsm.AddNamespace('u', $ns)
    $shell = $doc.SelectSingleNode("/u:unattend/u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-Shell-Setup']", $nsm)
    if (-not $shell) { return 'unattend.xml has no specialize Microsoft-Windows-Shell-Setup component (the computer name goes there).' }
    $value = { param($n) $node = $shell.SelectSingleNode("u:$n", $nsm); if ($node) { $node.InnerText } }
    $nameProblem = Test-UnattendComputerName (& $value 'ComputerName')
    if ($nameProblem) { $nameProblem }
    if ($shell.SelectSingleNode('u:ProductKey', $nsm)) {
        $keyProblem = Test-ProductKeyValue (& $value 'ProductKey')
        if ($keyProblem) { $keyProblem } elseif (-not (& $value 'ProductKey')) { 'ProductKey is empty; leave it out instead.' }
    }
    $tzProblem = Test-TimeZoneId (& $value 'TimeZone')
    if ($tzProblem) { $tzProblem }
    foreach ($n in 'TimeZone', 'RegisteredOwner', 'RegisteredOrganization') {
        $node = $shell.SelectSingleNode("u:$n", $nsm)
        if ($node -and -not $node.InnerText.Trim()) { "$n is empty; leave it out instead." }
        elseif ($node -and $node.InnerText.Length -gt 256) { "$n is longer than 256 characters." }
    }
}

function New-FirstBootPlan {
    # What the first-boot task runs as SYSTEM on the deployed PC: apps in order, then tasks.
    # BitLocker runs last, after the FIRSTBOOT tasks (TPM only, XTS-AES 256).
    # -Tasks: Resolve-DeployTasks rows (library tasks read, other PCs' tasks left out).
    param([Parameter(Mandatory)]$Answer, [object[]]$AppDefinitions = @(), [object[]]$Tasks = @())
    $bl = $Answer.BitLocker
    $rows = @($Tasks)
    # Each first boot task is a library task staged in C:\Temp\Tasks\<name>; FirstBoot.ps1 runs it through Invoke-TaskPack.
    [pscustomobject]@{
        answerFile           = $Answer.Name
        enableAdministrator  = $Answer.EnableAdministrator
        applications         = @($AppDefinitions)
        tasks                = @($rows | Where-Object Phase -eq 'FIRSTBOOT' | ForEach-Object {
            [pscustomobject]@{ name = $_.Name; task = $_.Definition; arguments = $_.Arguments }
        })
        bitlocker            = if ($bl -and $bl.Enabled) {
            [pscustomobject]@{
                usedSpaceOnly     = $bl.UsedSpaceOnly
                backupToAD        = $bl.BackupToAD
                recoveryKeyFolder = $bl.RecoveryKeyFolder
                requireBackup     = $bl.RequireBackup
            }
        } else { $null }
    }
}

function Get-AppDefinition {
    # Applications\<name>\app.json, normalized by AppPack.psm1 (silent command, codes, requirements, detection).
    param([Parameter(Mandatory)][string]$AppRoot, [Parameter(Mandatory)][string]$Name)
    Read-AppPack -AppRoot $AppRoot -Name $Name
}

function Export-AnswerFile {
    <#
    .SYNOPSIS
        Writes an answer object (as returned by Read-AnswerFile) back to XML.
    #>
    param([Parameter(Mandatory)]$Answer, [Parameter(Mandatory)][string]$Path)
    $a = $Answer
    $x = { param($v) ConvertTo-XmlText "$v" }
    $b = { param([bool]$v) if ($v) { 'true' } else { 'false' } }
    # An encrypted password (SecretVault's Protect-AnswerPassword) goes next to its passwordFile; no line without one.
    $e = { param($o, [string]$prop, [string]$tag, [string]$indent)
        if ($o -and $o.PSObject.Properties[$prop] -and "$($o.$prop)") { "$indent<$tag>$(ConvertTo-XmlText "$($o.$prop)")</$tag>" } else { '' } }
    $i = 0
    $apps = foreach ($n in $a.Applications) { $i++; "    <application order=`"$i`">$(& $x $n)</application>" }
    $tasks = foreach ($t in $a.Tasks) {
        $scriptAttr = if ($t.PSObject.Properties['Script'] -and $t.Script) { " script=`"$(& $x $t.Script)`"" } else { '' }
        "    <task phase=`"$($t.Phase)`"$scriptAttr>$(& $x $t.Command)</task>"
    }
    $taskLocation = if ($a.PSObject.Properties['TaskLocation'] -and $a.TaskLocation) { $a.TaskLocation } else { 'Tasks' }
    $bl = if ($a.BitLocker) { $a.BitLocker } else { Read-BitLockerNode ([xml]'<deployment/>').DocumentElement }
    $text = @"
<?xml version="1.0" encoding="utf-8"?>
<!-- Template. See config\templates\Default.xml in the repo for what each setting does. -->
<deployment version="1.0">
  <mode>$(& $x $a.Mode)</mode>
  <image>
    <file>$(& $x $a.ImageFile)</file>
    <index>$($a.ImageIndex)</index>
    <version>$(& $x $a.ImageVersion)</version>
  </image>
  <disk>
    <option>$(& $x $a.DiskOption)</option>
  </disk>
  <drivers>
    <root>$(& $x $a.DriverRoot)</root>
  </drivers>
  <applications location="$(& $x $a.AppLocation)">
$($apps -join "`n")
  </applications>
  <productKey>$(& $x $a.ProductKey)</productKey>
  <userInformation>
    <fullName>$(& $x $a.FullName)</fullName>
    <organization>$(& $x $a.Organization)</organization>
  </userInformation>
  <regional>
    <timeZone>$(& $x $a.TimeZone)</timeZone>
    <inputLocale>$(& $x $a.InputLocale)</inputLocale>
    <systemLocale>$(& $x $a.SystemLocale)</systemLocale>
    <uiLanguage>$(& $x $a.UILanguage)</uiLanguage>
    <uiLanguageFallback>$(& $x $a.UILanguageFallback)</uiLanguageFallback>
    <userLocale>$(& $x $a.UserLocale)</userLocale>
    <languagePacks>$(& $x (@($(if ($a.PSObject.Properties['LanguagePacks']) { $a.LanguagePacks }) | Where-Object { $_ }) -join '; '))</languagePacks>
  </regional>
  <identification>
    <naming mode="$(& $x $a.NamingMode)">
      <wmiQuery>$(& $x $a.WmiQuery)</wmiQuery>
      <customScheme>$(& $x $a.CustomScheme)</customScheme>
      <prefix>$(& $x $a.Prefix)</prefix>
    </naming>
  </identification>
  <network>
    <membership>$(& $x $a.Membership)</membership>
    <workgroup>$(& $x $a.Workgroup)</workgroup>
    <domain>$(& $x $a.Domain)</domain>
    <organizationalUnit>$(& $x $a.OrganizationalUnit)</organizationalUnit>
    <joinCredentials>
      <username>$(& $x $a.JoinUser)</username>
      <domain>$(& $x $a.JoinDomain)</domain>
      <passwordFile>$(& $x $a.JoinPasswordFile)</passwordFile>
$(& $e $a 'JoinPasswordEncrypted' 'encryptedPassword' '      ')
    </joinCredentials>
  </network>
  <options>
    <enableAdministrator>$(& $b $a.EnableAdministrator)</enableAdministrator>
    <administratorPasswordFile>$(& $x $a.AdminPasswordFile)</administratorPasswordFile>
$(& $e $a 'AdminPasswordEncrypted' 'administratorEncryptedPassword' '    ')
  </options>
  <tasks location="$(& $x $taskLocation)">
$($tasks -join "`n")
  </tasks>
  <bitlocker>
    <enabled>$(& $b $bl.Enabled)</enabled>
    <usedSpaceOnly>$(& $b $bl.UsedSpaceOnly)</usedSpaceOnly>
    <backupToAD>$(& $b $bl.BackupToAD)</backupToAD>
    <recoveryKeyFolder>$(& $x $bl.RecoveryKeyFolder)</recoveryKeyFolder>
    <requireBackup>$(& $b $bl.RequireBackup)</requireBackup>
  </bitlocker>
  <completion>
    <reboot>$(& $b $a.Reboot)</reboot>
    <shutdown>$(& $b $a.Shutdown)</shutdown>
  </completion>
</deployment>
"@
    # Drop the blank lines left by empty lists.
    ($text -split "`r?`n" | Where-Object { $_.Trim() }) -join "`r`n" | Set-Content -Path $Path -Encoding utf8
}

function Get-DefaultKeyboardId([string]$Language) {
    # language:keyboard ID for a language's own keyboard, as Windows Setup writes it (en-US -> 0409:00000409).
    # Used to give the fallback language its keyboard. $null for a tag .NET doesn't know.
    if (-not $Language) { return $null }
    try { $c = [Globalization.CultureInfo]::GetCultureInfo($Language.Trim()) } catch { return $null }
    # 4096 (0x1000) is LOCALE_CUSTOM_UNSPECIFIED: Windows makes up a culture for a tag it doesn't know.
    if (-not $c.KeyboardLayoutId -or $c.KeyboardLayoutId -eq 4096 -or $c.LCID -eq 4096) { return $null }
    $lang = '{0:x4}' -f $c.LCID
    # .NET gives fr-CA the old Canadian French layout (00000c0c); Windows Setup and Dell use Canadian French 00001009.
    $windowsLayout = @{ 'fr-CA' = 0x1009 }
    $layout = if ($windowsLayout.ContainsKey($c.Name)) { $windowsLayout[$c.Name] } else { $c.KeyboardLayoutId }
    $kbd = '{0:x8}' -f $layout
    "$($lang):$kbd"
}

function Get-RegionalSettings([string]$Language, [string]$Fallback) {
    # The editor asks for two languages only, the way Dell Image Assist sets International-Core:
    # the system language is the display language, system locale and first keyboard; the fallback language covers
    # untranslated text, gives the second keyboard and the formats (dates, numbers). fr-CA + en-US gives
    # 0c0c:00001009; 0409:00000409 / fr-CA / fr-CA / en-US / en-US.
    $Language = "$Language".Trim(); $Fallback = "$Fallback".Trim()
    $first = if ($Language) { $k = Get-DefaultKeyboardId $Language; if ($k) { $k } else { $Language } } else { '' }
    $second = if ($Fallback) { $k = Get-DefaultKeyboardId $Fallback; if ($k) { $k } else { $Fallback } } else { '' }
    [pscustomobject]@{
        InputLocale        = Join-InputLocale $first $second
        SystemLocale       = $Language
        UILanguage         = $Language
        UILanguageFallback = $Fallback
        UserLocale         = if ($Fallback) { $Fallback } else { $Language }
    }
}

function Join-InputLocale([string]$Main, [string]$Second) {
    # Second keyboard after the main one, without repeating it. Windows takes up to five, the first is the default.
    $parts = [Collections.Generic.List[string]]::new()
    foreach ($p in ("$Main;$Second" -split ';')) {
        $p = $p.Trim()
        if ($p -and -not ($parts -contains $p)) { $parts.Add($p) }
    }
    $parts -join '; '
}

$script:ProtectedSecretFolders = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

function Protect-SecretFolder {
    <#
    .SYNOPSIS
        Limits <content root>\config\secrets (the answer file key and the agent signing key) to Administrators, SYSTEM
        and the account running this, with nothing inherited. The content root is usually the deploy share, and a
        folder there inherits the drive's rights (often Users or Authenticated Users): anyone who could read the keys
        could decrypt every template password or sign jobs for every agent. Once per folder per session, also when it
        fails: a failure only warns, once (on a share that refuses icacls, every template check ran it again, twice
        per template, each time a tab opened). Off Windows (tests) it does nothing.
    #>
    param([Parameter(Mandatory)][string]$Path, [scriptblock]$Icacls = { param([string[]]$IcaclsArgs) $o = & icacls.exe @IcaclsArgs 2>&1; [pscustomobject]@{ Code = $LASTEXITCODE; Output = (@($o) -join ' ') } })
    if (-not $PSBoundParameters.ContainsKey('Icacls') -and [Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    if (-not [IO.Directory]::Exists($Path) -or $script:ProtectedSecretFolders.Contains($Path)) { return }
    $me = try { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { '' }
    $r = & $Icacls (@($Path, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F') + @(if ($me) { "*${me}:(OI)(CI)F" }))
    [void]$script:ProtectedSecretFolders.Add($Path)
    if ($r.Code -ne 0) { Write-Warning "Could not limit $Path to administrators (icacls exit $($r.Code)): $($r.Output)" }
}

function Join-ContentPath {
    # The one path join for content root paths (console, media build, reimage jobs, WinPE). They use backslashes;
    # normalized so the modules also run in tests off Windows. [IO.Path]::Combine, not Join-Path: in WinPE a volume
    # with no PowerShell drive makes Join-Path fail ("drive does not exist"). No child: the root itself.
    param([string]$Root, [string]$Child)
    if (-not $Child) { return $Root }
    [IO.Path]::Combine($Root, ($Child -replace '[\\/]', [IO.Path]::DirectorySeparatorChar))
}

function Get-TemplateFolder {
    # The folder of a content root, stick or share that holds the templates (<name>.xml): Templates, or AnswerFiles
    # on content made before the folder was renamed and not moved yet: an old stick, a share or
    # content root the console has not opened since. Templates when neither is there.
    param([Parameter(Mandatory)][string]$Root)
    $dir = [IO.Path]::Combine($Root, 'Templates')
    if (-not [IO.Directory]::Exists($dir)) {
        $old = [IO.Path]::Combine($Root, 'AnswerFiles')
        if ([IO.Directory]::Exists($old)) { return $old }
    }
    $dir
}

function Get-TemplateFolderName {
    # Get-TemplateFolder's folder name alone (Templates or AnswerFiles), for paths relative to the root.
    param([Parameter(Mandatory)][string]$Root)
    [IO.Path]::GetFileName((Get-TemplateFolder -Root $Root))
}

function Move-LegacyTemplateFolder {
    # Renames <root>\AnswerFiles (the templates' folder before 2026-12-13) to Templates. With both folders, moves the
    # files Templates doesn't have and deletes AnswerFiles once it is empty (a file Templates has too stays). True
    # when something moved. Throws when the folder can't be moved (a file open in another program): callers say so
    # and go on, since Get-TemplateFolder still finds AnswerFiles.
    param([Parameter(Mandatory)][string]$Root)
    $old = [IO.Path]::Combine($Root, 'AnswerFiles')
    if (-not [IO.Directory]::Exists($old)) { return $false }
    $new = [IO.Path]::Combine($Root, 'Templates')
    if (-not [IO.Directory]::Exists($new)) { [IO.Directory]::Move($old, $new); return $true }
    $moved = $false
    $conflicts = @()
    foreach ($f in [IO.Directory]::GetFiles($old)) {
        $to = [IO.Path]::Combine($new, [IO.Path]::GetFileName($f))
        if (-not [IO.File]::Exists($to)) { [IO.File]::Move($f, $to); $moved = $true }
        elseif ($f -like '*.xml' -and [IO.File]::ReadAllText($f) -cne [IO.File]::ReadAllText($to)) {
            $conflicts += [IO.Path]::GetFileName($f)
        }
    }
    if ($conflicts) {
        throw "Different templates share a name in $old and $new. Both copies were kept. Templates is active. Rename the older copies to import them on next open. Affected files: $($conflicts -join ', ')"
    }
    if (-not [IO.Directory]::GetFileSystemEntries($old).Count) { [IO.Directory]::Delete($old); $moved = $true }
    $moved
}

function Get-AnswerFileNames {
    # The templates in <content root>\Templates (Get-TemplateFolder), by name without .xml, sorted: the console's
    # lists, the media build and the deploy in WinPE. Callers wrap the call in @(): a lone name then stays a one-item
    # array, and its [0] is the whole name, not its first letter ("Answer file W not found"). Not ,$names:
    # @() around that gives ONE item holding every name, so with two templates the deploy took both as one name.
    # -Required (the deploy): none is an error that says how to fix it, instead of PowerShell's "Cannot find path"
    # (old USB sticks were built without the folder).
    param([Parameter(Mandatory)][string]$ContentRoot, [switch]$Required)
    $dir = Get-TemplateFolder -Root $ContentRoot
    $names = @(Get-ChildItem -LiteralPath $dir -Filter *.xml -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object BaseName)
    if ($Required -and -not $names) {
        throw ("No templates in $dir, so this media doesn't know which image to deploy. " +
            'Rebuild the USB stick from the console (Media tab, with the templates checked), ' +
            'or copy Templates\<name>.xml and the image it names from the content root to the stick.')
    }
    $names
}

$script:AnswerReadCache = @{}
function Read-AnswerFileCached {
    # Read-AnswerFile -SkipValidation for the lists that only look at templates (the Templates, Images and Apps and
    # Tasks tabs, the Media tab's list, Get-AnswerFileUsage): kept while the file has the same size and time, so a
    # tab that opens reads only the templates that changed. Each list used to parse every template again, several
    # times per refresh. The object is shared: callers must not change it (the editor reads with Read-AnswerFile).
    param([Parameter(Mandatory)][string]$Path)
    $f = [IO.FileInfo]::new($Path)
    if (-not $f.Exists) { return (Read-AnswerFile -Path $Path -SkipValidation) }
    $stamp = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
    $hit = $script:AnswerReadCache[$f.FullName]
    if ($hit -and $hit.Stamp -eq $stamp -and $hit.Path -ceq $Path) { return $hit.Answer }
    $a = Read-AnswerFile -Path $Path -SkipValidation
    $script:AnswerReadCache[$f.FullName] = @{ Stamp = $stamp; Path = $Path; Answer = $a }
    $a
}

function Get-AnswerFileUsage {
    # Key -> names of the templates in <content root>\Templates that use it. -Keys gets each template
    # (Read-AnswerFile) and returns what it uses; -Label says how the file is named in the list (default: its name).
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][scriptblock]$Keys,
        [scriptblock]$Label = { param($Answer, $File) $File.BaseName },
        [switch]$RequireComplete
    )
    $usage = @{}
    $onError = if ($RequireComplete) { 'Stop' } else { 'SilentlyContinue' }
    foreach ($f in Get-ChildItem -LiteralPath (Get-TemplateFolder -Root $ContentRoot) -Filter *.xml -File -Force -ErrorAction $onError) {
        try { $a = Read-AnswerFileCached -Path $f.FullName -ErrorAction Stop }
        catch {
            if ($RequireComplete) { throw "Could not check template $($f.Name). No versions deleted. $($_.Exception.Message)" }
            continue
        }
        $text = & $Label $a $f
        foreach ($k in @(& $Keys $a)) {
            if (-not $usage.ContainsKey($k)) { $usage[$k] = @() }
            $usage[$k] += $text
        }
    }
    $usage
}

function Get-DeployShareProblems {
    <#
    .SYNOPSIS
        What stops WinPE from loading from the network share in deploy-settings.json, one short line each: no share
        (-Why says what needs it), not a \\SERVER\Share path, or a share account with no saved password. Used before a
        WinPE-only stick is built and before a reimage, so neither fails later on the PC.
    #>
    param([Parameter(Mandatory)]$Settings, [string]$Why = 'WinPE loads everything from there.')
    $share = "$($Settings.share.path)".Trim()
    if (-not $share) { "No network share: set it on the Deploy Settings tab. $Why".Trim(); return }
    if ($share -notmatch '^\\\\[^\\]+\\[^\\]+') { "The share $share is not a \\SERVER\Share path: set it on the Deploy Settings tab."; return }
    $user = "$($Settings.share.user)".Trim()
    if ($user -and -not ($Settings.share.PSObject.Properties['encryptedPassword'] -and "$($Settings.share.encryptedPassword)")) {
        "The share account $user has no saved password: type it on the Deploy Settings tab and click Save."
    }
}

Export-ModuleMember -Function ConvertTo-LanguageList, Get-LanguagePackPlan, Get-DeployShareProblems, Read-AnswerFile, Read-AnswerFileCached, Get-ComputerNameExample, Get-TemplateFolder, Get-TemplateFolderName, Move-LegacyTemplateFolder, Get-AnswerFileNames, Get-AnswerFileUsage, Join-ContentPath, Test-AnswerFile, Resolve-ComputerName, Get-WmiNamingValue, Test-UsableSerial, Select-UsableSerial, Get-PcSerial,
    ConvertFrom-SecretBytes, Protect-SecretFolder, Resolve-JoinAccount, New-UnattendXml, Test-UnattendXml, Test-UnattendComputerName,
    Test-ProductKeyValue, Test-TimeZoneId, Get-FirstBootTaskCommand, New-FirstBootPlan, Get-AppDefinition, Export-AnswerFile,
    Join-InputLocale, Get-DefaultKeyboardId, Get-RegionalSettings
