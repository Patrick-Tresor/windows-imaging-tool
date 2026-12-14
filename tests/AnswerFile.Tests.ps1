# Plain-PowerShell tests for answer files: parsing, validation, naming and unattend generation.
# Run: pwsh -File tests/AnswerFile.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("answer-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    # The shipped sample is valid as is.
    $default = Read-AnswerFile -Path (Join-Path $repo 'config/answer-files/Default.xml')
    Assert-Equal "$($default.Mode)|$($default.ImageFile)|$($default.Membership)|$($default.NamingMode)" 'Interactive|Images\Win11-Enterprise.wim|Workgroup|WMI' 'sample answer file parses'
    Assert-Equal $default.Applications.Count 0 'commented-out applications are ignored'
    $promptXml = Join-Path $tmp 'Prompt.xml'
    (Get-Content -Raw (Join-Path $repo 'config/answer-files/Default.xml')) -replace '<naming mode="WMI">', '<naming mode="Prompt">' | Set-Content -LiteralPath $promptXml
    Assert-Equal (Read-AnswerFile -Path $promptXml).NamingMode 'Prompt' 'an answer file that asks the technician keeps Prompt'
    $p = [pscustomobject]@{ NamingMode = 'Prompt'; Prefix = ''; CustomScheme = '' }
    Assert-Equal (Resolve-ComputerName -Answer $p -WmiValue 'SER1' -Typed 'kiosk 01') 'KIOSK01' 'typed name wins in prompt mode'
    Assert-Equal (Resolve-ComputerName -Answer $p -WmiValue 'SER1') 'SER1' 'prompt mode without a typed name uses the WMI value'
    # The editor's example and its notes.
    $ex = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'WMI'; Prefix = 'LAB-'; CustomScheme = '' }) -WmiValue '5CG1234XYZ' -Serial '5CG1234XYZ'
    Assert-Equal "$($ex.Name)|$($ex.Notes.Count)" 'LAB-5CG1234XYZ|0' 'example: prefix + WMI value, no notes'
    $ex = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'WMI'; Prefix = 'LABORATORY-'; CustomScheme = '' }) -WmiValue '5CG1234XYZ'
    Assert-Equal ($ex.Name.Length -le 15 -and ($ex.Notes -join ' ') -match 'Cut to 15') $true "example: a long name is cut and says so ($($ex.Name))"
    $ex = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'WMI'; Prefix = ''; CustomScheme = '' }) -WmiValue ''
    Assert-Equal (($ex.Notes -join ' ') -match 'returned nothing') $true 'example: an empty WMI value is explained'
    $ex = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'Custom'; Prefix = ''; CustomScheme = 'LAB-####' }) -Serial 'X'
    $again = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'Custom'; Prefix = ''; CustomScheme = 'LAB-####' }) -Serial 'X'
    Assert-Equal ($ex.Name -match '^LAB-\d{4}$' -and $ex.Name -eq $again.Name -and ($ex.Notes -join ' ') -match 'random') $true "example: random digits stay put while typing ($($ex.Name))"
    $ex = Get-ComputerNameExample -Answer ([pscustomobject]@{ NamingMode = 'Prompt'; Prefix = ''; CustomScheme = '' }) -WmiValue '12345'
    Assert-Equal "$($ex.Name)|$((($ex.Notes -join ' ') -match 'only digits') -and (($ex.Notes -join ' ') -match 'technician'))" 'PC-12345|True' 'example: digits-only and ask the technician notes'

    # Validation.
    $bad = $default.PSObject.Copy()
    $bad.Membership = 'Domain'; $bad.JoinPasswordFile = $null
    $bad.Tasks = @([pscustomobject]@{ Phase = 'LATER'; Script = 'X'; Command = '' })
    $problems = @(Test-AnswerFile $bad)
    Assert-Equal $problems.Count 2 'validation lists every problem (join creds, phase)'
    # Extra network shares were removed: an older answer file's <shares> is ignored.
    $sharesXml = Join-Path $tmp 'Shares.xml'
    (Get-Content -Raw (Join-Path $repo 'config/answer-files/Default.xml')) -replace '</deployment>', '<shares><share><localName>Y:</localName><remoteName>\\srv\apps</remoteName></share></shares></deployment>' | Set-Content -LiteralPath $sharesXml
    $withShares = Read-AnswerFile -Path $sharesXml
    Assert-Equal "$($null -eq $withShares.PSObject.Properties['Shares'])" 'True' 'an older answer file with shares still reads, without them'
    $bad.Tasks = @(); $bad.JoinPasswordFile = 'x'; $bad.DiskOption = 'KeepUserData'
    Assert-Equal (@(Test-AnswerFile $bad) -join '') "disk/option 'KeepUserData' is not supported yet; only Recreate (wipe the disk and recreate partitions)." 'unsupported disk option is rejected'

    # Naming.
    $n = $default.PSObject.Copy()
    $n.Prefix = 'lab-'
    Assert-Equal (Resolve-ComputerName -Answer $n -WmiValue 'pf3x 9k!' -Serial 'S1') 'LAB-PF3X9K' 'WMI name is prefixed and cleaned'
    Assert-Equal (Resolve-ComputerName -Answer $n -WmiValue 'ABCDEFGHIJKLMNOPQRS') 'LAB-ABCDEFGHIJK' 'name is cut to 15 characters'
    $n.NamingMode = 'Custom'; $n.Prefix = ''; $n.CustomScheme = 'A####-{SERIAL}'
    $name = Resolve-ComputerName -Answer $n -Serial 'XY9' -Random ([Random]::new(1))
    Assert-Equal ($name -match '^A\d{4}-XY9$') $true "custom scheme fills # with digits and {SERIAL} ($name)"
    # Names Windows Setup rejects in the specialize pass are never built.
    $n.NamingMode = 'WMI'; $n.Prefix = ''
    Assert-Equal (Resolve-ComputerName -Answer $n -WmiValue '1.25.0') 'PC-1250' 'an all-digit name gets a PC- prefix'
    Assert-Equal (Resolve-ComputerName -Answer $n -WmiValue '-AB12-') 'AB12' 'leading and trailing dashes are dropped'
    # A maker's placeholder (HP Pavilion: Win32_SystemEnclosure gives 'Chassis Serial Number') is not a name: the BIOS serial is.
    $w = [pscustomobject]@{ NamingMode = 'WMI'; Prefix = ''; CustomScheme = '' }
    Assert-Equal (Resolve-ComputerName -Answer $w -WmiValue 'Chassis Serial Number' -Serial '5CD5486G4X') '5CD5486G4X' 'a placeholder WMI value falls back to the BIOS serial'
    Assert-Equal ((Resolve-ComputerName -Answer $w -WmiValue 'To Be Filled By O.E.M.' -Serial ' ') -match '^PC-\d{6}$') $true 'placeholder value and no serial give a PC- name'
    Assert-Equal (Resolve-ComputerName -Answer $w -WmiValue '' -Serial '5CD5486G4X') '5CD5486G4X' 'an empty WMI value falls back to the BIOS serial'
    Assert-Equal ((Resolve-ComputerName -Answer $w -WmiValue 'Default string' -Serial 'Default string') -match '^PC-\d{6}$') $true 'a placeholder serial is not used either'
    # The serial is found by itself: the first real one from the BIOS, case, product, motherboard.
    Assert-Equal (Select-UsableSerial -Candidates @('Chassis Serial Number', ' 5CD5486G4X ', 'OTHER')) '5CD5486G4X' 'the first real serial wins, placeholders skipped'
    Assert-Equal (Select-UsableSerial -Candidates @('', 'Default string', '0000000')) '' 'no real serial gives empty'
    Assert-Equal (Select-UsableSerial -Candidates @()) '' 'no places gives empty'
    Assert-Equal ((Get-PcSerial) -is [string]) $true 'Get-PcSerial always returns text, even without WMI'
    $p2 = [pscustomobject]@{ NamingMode = 'Prompt'; Prefix = ''; CustomScheme = '' }
    Assert-Equal (Resolve-ComputerName -Answer $p2 -WmiValue 'Chassis Serial Number' -Serial 'ABC123') 'ABC123' 'prompt mode suggests the serial, not the placeholder'
    $ex = Get-ComputerNameExample -Answer $w -WmiValue 'Chassis Serial Number' -Serial '5CD5486G4X'
    Assert-Equal "$($ex.Name)|$(($ex.Notes -join ' ') -match 'placeholder')" '5CD5486G4X|True' 'example: a placeholder WMI value is explained and the serial shown'
    $ex = Get-ComputerNameExample -Answer $w -WmiValue '' -Serial '5CD5486G4X'
    Assert-Equal "$($ex.Name)|$(($ex.Notes -join ' ') -match 'serial found')" '5CD5486G4X|True' 'example: an empty WMI value uses the serial and says so'
    $n.Prefix = 'ABCDEFGHIJKLMN'
    Assert-Equal (Resolve-ComputerName -Answer $n -WmiValue '-X') 'ABCDEFGHIJKLMN' 'a name cut at 15 characters does not end with a dash'
    foreach ($bad in '', '1234567', 'PC_01', 'ABCDEFGHIJKLMNOP', '-PC', 'PC-') {
        Assert-Equal ([bool](Test-UnattendComputerName $bad)) $true "computer name '$bad' is rejected"
    }
    Assert-Equal "$(Test-UnattendComputerName 'GWHZLG3')" '' 'a Dell service tag is a valid computer name'

    # Unattend generation.
    $d = $default.PSObject.Copy()
    $d.Membership = 'Domain'; $d.Domain = 'corp.example.com'; $d.OrganizationalUnit = 'OU=Labs,DC=corp,DC=example,DC=com'
    $d.Organization = 'R&D <Labs>'; $d.InputLocale = 'fr-CA'
    $d.Tasks = @([pscustomobject]@{ Phase = 'FIRSTLOGON'; Script = 'A'; Command = '' }, [pscustomobject]@{ Phase = 'FIRSTBOOT'; Script = 'B'; Command = '' },
                 [pscustomobject]@{ Phase = 'FIRSTLOGON'; Script = 'C'; Command = '' })
    [xml]$u = New-UnattendXml -Answer $d -ComputerName 'PC-01' -JoinPassword 'p&ss' -LogonCommands @('a.cmd', 'c.cmd')
    $ns = [Xml.XmlNamespaceManager]::new($u.NameTable); $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
    Assert-Equal $u.SelectSingleNode('//u:ComputerName', $ns).InnerText 'PC-01' 'unattend sets the computer name'
    Assert-Equal $u.SelectSingleNode('//u:JoinDomain', $ns).InnerText 'corp.example.com' 'unattend joins the domain'
    Assert-Equal $u.SelectSingleNode('//u:MachineObjectOU', $ns).InnerText 'OU=Labs,DC=corp,DC=example,DC=com' 'unattend sets the OU'
    Assert-Equal $u.SelectSingleNode('//u:Credentials/u:Password', $ns).InnerText 'p&ss' 'join password is escaped correctly'
    Assert-Equal $u.SelectSingleNode('//u:RegisteredOrganization', $ns).InnerText 'R&D <Labs>' 'special characters survive'
    Assert-Equal $u.SelectSingleNode('//u:InputLocale', $ns).InnerText 'fr-CA' 'unattend sets the input locale'
    # New answer files start with Dell Image Assist's language settings.
    Assert-Equal "$($default.InputLocale)|$($default.SystemLocale)|$($default.UILanguage)|$($default.UILanguageFallback)|$($default.UserLocale)" '0c0c:00001009; 0409:00000409|fr-CA|fr-CA|en-US|en-US' 'sample answer file has the French display with the US English keyboard second'
    # The fallback language's own keyboard, as Windows Setup writes it.
    Assert-Equal "$(Get-DefaultKeyboardId 'en-US')|$(Get-DefaultKeyboardId 'fr-FR')|$(Get-DefaultKeyboardId '')|$(Get-DefaultKeyboardId 'zz-ZZ-nope')" '0409:00000409|040c:0000040c||' 'a language gives its own keyboard ID; nothing for an empty or unknown tag'
    # The editor's two languages give all five International-Core settings, as in Dell Image Assist's answer file.
    $r = Get-RegionalSettings 'fr-CA' 'en-US'
    Assert-Equal "$($r.InputLocale)|$($r.SystemLocale)|$($r.UILanguage)|$($r.UILanguageFallback)|$($r.UserLocale)" '0c0c:00001009; 0409:00000409|fr-CA|fr-CA|en-US|en-US' 'French system with English fallback gives both keyboards and English formats'
    $r = Get-RegionalSettings 'fr-CA' ''
    Assert-Equal "$($r.InputLocale)|$($r.UILanguageFallback)|$($r.UserLocale)" '0c0c:00001009||fr-CA' 'no fallback: one keyboard, formats of the system language'
    $r = Get-RegionalSettings 'en-US' 'en-US'
    Assert-Equal $r.InputLocale '0409:00000409' 'the same language does not add a second keyboard'
    # Two keyboard boxes in the editor, one inputLocale list in the answer file.
    Assert-Equal (Join-InputLocale 'fr-CA' 'en-US') 'fr-CA; en-US' 'second keyboard goes after the main one'
    Assert-Equal (Join-InputLocale ' fr-CA ' '') 'fr-CA' 'no second keyboard leaves one'
    Assert-Equal (Join-InputLocale 'fr-CA' 'fr-CA') 'fr-CA' 'the same keyboard is not added twice'
    # Language settings, as Patrick's college image uses them: two keyboards, French display with English fallback.
    $l = $default.PSObject.Copy()
    $l.InputLocale = '0c0c:00001009; 0409:00000409'; $l.SystemLocale = 'fr-CA'; $l.UILanguage = 'fr-CA'
    $l.UILanguageFallback = 'en-US'; $l.UserLocale = 'en-US'
    [xml]$lu = New-UnattendXml -Answer $l -ComputerName 'PC-03'
    $intl = $lu.SelectSingleNode("//u:settings[@pass='oobeSystem']/u:component[@name='Microsoft-Windows-International-Core']", $ns)
    Assert-Equal (($intl.ChildNodes | ForEach-Object { "$($_.LocalName)=$($_.InnerText)" }) -join '|') 'InputLocale=0c0c:00001009; 0409:00000409|SystemLocale=fr-CA|UILanguage=fr-CA|UILanguageFallback=en-US|UserLocale=en-US' 'unattend writes every language setting in schema order'
    $nf = $default.PSObject.Copy(); $nf.UILanguageFallback = $null
    [xml]$noFallback = New-UnattendXml -Answer $nf -ComputerName 'PC-04'
    Assert-Equal $noFallback.SelectSingleNode('//u:UILanguageFallback', $ns) $null 'an empty fallback language is left out of the unattend'
    Assert-Equal (($u.SelectNodes('//u:FirstLogonCommands/u:SynchronousCommand/u:CommandLine', $ns) | ForEach-Object InnerText) -join ',') 'a.cmd,c.cmd' 'the FIRSTLOGON task lines go to FirstLogonCommands, in order'
    [xml]$wg = New-UnattendXml -Answer $default -ComputerName 'PC-02'
    Assert-Equal $wg.SelectSingleNode('//u:JoinWorkgroup', $ns).InnerText 'WORKGROUP' 'workgroup answer file joins the workgroup'
    # Local account page. A domain PC deployed with no built-in Administrator (the Dell 5521, French OOBE) stopped
    # at "Qui utilisera cet appareil?" because the page was only hidden when the Administrator had a password.
    $hide = { param($doc) $doc.SelectSingleNode('//u:OOBE/u:HideLocalAccountScreen', $ns).InnerText }
    Assert-Equal "$($d.EnableAdministrator)|$(& $hide $u)" 'False|true' 'a domain PC skips the local account page without the built-in Administrator'
    Assert-Equal "$($default.EnableAdministrator)|$(& $hide $wg)" 'False|false' 'a workgroup PC with no Administrator still asks for a local account'
    # Windows 11 ignores HideLocalAccountScreen; the UnattendCreatedUser flag set in specialize is what skips the page.
    $flag = { param($doc) @($doc.SelectNodes('//u:settings[@pass="specialize"]//u:RunSynchronousCommand/u:Path', $ns) | Where-Object { $_.InnerText -like '*UnattendCreatedUser*/d 1*' }).Count }
    Assert-Equal "$(& $flag $u)|$(& $flag $wg)" '1|0' 'a domain PC sets UnattendCreatedUser, a workgroup PC with no Administrator does not'
    $wa = $default.PSObject.Copy(); $wa.EnableAdministrator = $true; $wa.AdminPasswordFile = 'config\secrets\admin.txt'
    [xml]$uwa = New-UnattendXml -Answer $wa -ComputerName 'PC-02' -AdminPassword 'a'
    Assert-Equal "$(& $hide $uwa)|$($uwa.SelectSingleNode('//u:AdministratorPassword/u:Value', $ns).InnerText)" 'true|a' 'a workgroup PC with the Administrator skips the page and sets its password'
    Assert-Equal (& $flag $uwa) 1 'a workgroup PC with the Administrator sets UnattendCreatedUser'

    # Join account. Windows signs in as Credentials Domain\Username: CORP\svc typed as the user name with svc as the
    # account's domain came out as svc\CORP\svc, and every join attempt failed with 0x89a (bad user name).
    $j = $d.PSObject.Copy(); $j.JoinUser = 'CORP\svc'; $j.JoinDomain = 'svc'
    [xml]$uj = New-UnattendXml -Answer $j -ComputerName 'PC-03' -JoinPassword 'x'
    Assert-Equal "$($uj.SelectSingleNode('//u:Credentials/u:Domain', $ns).InnerText)|$($uj.SelectSingleNode('//u:Credentials/u:Username', $ns).InnerText)" 'CORP|svc' 'DOMAIN\user in the user name wins over a different account domain'
    Assert-Equal (Resolve-JoinAccount -Answer $j).Note "Join account: used CORP\svc from the user name; the account's domain 'svc' was ignored." 'the ignored account domain is noted for the deploy log'
    $j.JoinUser = 'svc'; $j.JoinDomain = ''
    Assert-Equal (Resolve-JoinAccount -Answer $j).Account 'corp.example.com\svc' 'a plain user name signs in to the domain being joined'
    $j.JoinDomain = 'CORP'
    Assert-Equal "$((Resolve-JoinAccount -Answer $j).Account)|$((Resolve-JoinAccount -Answer $j).Note)" 'CORP\svc|' 'a plain user name signs in to the account domain'
    $j.JoinUser = 'svc@corp.example.com'
    [xml]$uj = New-UnattendXml -Answer $j -ComputerName 'PC-03' -JoinPassword 'x'
    Assert-Equal "$($null -eq $uj.SelectSingleNode('//u:Credentials/u:Domain', $ns))|$($uj.SelectSingleNode('//u:Credentials/u:Username', $ns).InnerText)" 'True|svc@corp.example.com' 'a UPN goes in as it is, with no domain in front'
    Assert-Equal @(Test-AnswerFile $j).Count 0 'a UPN join account is valid'
    $j.JoinUser = 'CORP\svc\x'
    Assert-Equal @(@(Test-AnswerFile $j) -like '*must be user, DOMAIN\user or user@domain*').Count 1 'a user name with two backslashes is caught before the disk is wiped'
    Assert-Throws { New-UnattendXml -Answer $j -ComputerName 'PC-03' -JoinPassword 'x' } '*must be user, DOMAIN\user or user@domain*' 'no unattend is written with a bad join account'
    # The generated unattend is checked the way Windows Setup reads it, before the disk is erased. A Dell stopped at
    # Getting ready with "could not parse or process the unattend answer file for pass [specialize]" for component
    # Microsoft-Windows-Shell-Setup: a value there that Setup rejects.
    $full = $d.PSObject.Copy()
    $full.EnableAdministrator = $true; $full.AdminPasswordFile = 'config\secrets\admin.txt'
    $full.ProductKey = 'NPPR9-FWDCX-D2C8J-H872K-2YT43'; $full.FullName = 'IT & Co'
    $good = New-UnattendXml -Answer $full -ComputerName 'GWHZLG3' -JoinPassword 'p&ss<1>' -AdminPassword 'a"b' -LogonCommands @('a.cmd')
    Assert-Equal (@(Test-UnattendXml -Xml $good) -join ' | ') '' 'every generated setting is in a pass and component that takes it'
    [xml]$gx = $good
    $specialShell = $gx.SelectSingleNode("//u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-Shell-Setup']", $ns)
    Assert-Equal (($specialShell.ChildNodes | Where-Object { $_.NodeType -eq 'Element' } | ForEach-Object LocalName) -join ',') 'ComputerName,TimeZone,RegisteredOwner,RegisteredOrganization,ProductKey' 'specialize Shell-Setup holds only the name, time zone, owner and key'
    Assert-Equal $gx.SelectNodes("//u:settings[@pass='specialize']//u:OOBE | //u:settings[@pass='specialize']//u:UserAccounts | //u:settings[@pass='specialize']//u:FirstLogonCommands", $ns).Count 0 'no oobeSystem setting is in specialize'
    Assert-Equal (@(Test-UnattendXml -Xml (New-UnattendXml -Answer $default -ComputerName 'PC-02')) -join ' | ') '' 'the workgroup unattend checks out too'
    # Everything New-UnattendXml writes must be on the allow-list, or every deploy would stop: domain join, built-in
    # Administrator, fallback display language (UILanguageFallback) and the specialize RunSynchronous commands
    # (UnattendCreatedUser, FirstBoot startup task).
    $all = $full.PSObject.Copy(); $all.UILanguage = 'fr-CA'; $all.UILanguageFallback = 'en-US'
    $allXml = New-UnattendXml -Answer $all -ComputerName 'GWHZLG3' -JoinPassword 'x' -AdminPassword 'y' -LogonCommands @('a.cmd')
    [xml]$allDoc = $allXml
    $hasFallback = [bool]$allDoc.SelectSingleNode('//u:UILanguageFallback', $ns)
    $hasSync = [bool]$allDoc.SelectSingleNode("//u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-Deployment']/u:RunSynchronous", $ns)
    Assert-Equal "$hasFallback|$hasSync" 'True|True' 'the full unattend has the fallback language and the specialize commands'
    Assert-Equal (@(Test-UnattendXml -Xml $allXml) -join ' | ') '' 'domain join, Administrator, fallback language and specialize commands pass the check'
    # Passwords are now kept encrypted in the answer file and decrypted in WinPE: the decrypted text goes in as it is.
    Import-Module (Join-Path $repo 'src/SecretVault.psm1') -Force
    $key = New-AnswerKey
    $plain = Unprotect-AnswerPassword -Value (Protect-AnswerPassword -Password 'J&in<Pa$$>' -Key $key) -Key $key
    [xml]$ex = New-UnattendXml -Answer $d -ComputerName 'PC-04' -JoinPassword $plain
    Assert-Equal "$($ex.SelectSingleNode('//u:Credentials/u:Password', $ns).InnerText)|$(@(Test-UnattendXml -Xml $ex.OuterXml).Count)" 'J&in<Pa$$>|0' 'a decrypted answer file password gives a valid unattend'

    $broken = $good -replace '<RegisteredOwner>', '<CopyProfile>true</CopyProfile><RegisteredOwner>'
    Assert-Equal @(@(Test-UnattendXml -Xml $broken) -like '*CopyProfile*').Count 1 'a setting the generator does not write in specialize is caught'
    $broken = $good -replace '(?s)(<settings pass="oobeSystem">.*?)(<component name="Microsoft-Windows-Shell-Setup")', '$1<component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"><ComputerName>X</ComputerName></component>$2'
    Assert-Equal @(@(Test-UnattendXml -Xml $broken) -like '*twice*').Count 1 'a component twice in one pass is caught'
    $broken = $good -replace 'NPPR9-FWDCX-D2C8J-H872K-2YT43', 'NPPR9FWDCX'
    Assert-Equal @(@(Test-UnattendXml -Xml $broken) -like '*product key must be five groups*').Count 1 'a malformed product key is caught'
    # The Dell's failure: a password in the product key box (Shell Unattend: ProductKey installation failed 0x80070057).
    $pwKey = $good -replace 'NPPR9-FWDCX-D2C8J-H872K-2YT43', 'S3cret$ 2021'
    $pwProblems = @(Test-UnattendXml -Xml $pwKey)
    Assert-Equal "$(@($pwProblems -like '*product key must be five groups*').Count)|$(@($pwProblems -like '*S3cret*').Count)" '1|0' 'a password in the product key is caught and not repeated in the message'
    $broken = $good -replace '<ComputerName>GWHZLG3</ComputerName>', '<ComputerName>1234567</ComputerName>'
    Assert-Equal @(@(Test-UnattendXml -Xml $broken) -like '*only digits*').Count 1 'an all-digit computer name is caught'
    Assert-Equal @(@(Test-UnattendXml -Xml ($good -replace '</unattend>', '')) -like '*not valid XML*').Count 1 'unattend XML that does not parse is caught'
    Assert-Throws { New-UnattendXml -Answer $default -ComputerName 'PC_01' } '*letters, digits and dashes*' 'no unattend is built with a bad computer name'

    # The answer file catches a bad product key or time zone, so the console and WinPE stop before the erase.
    $v = $default.PSObject.Copy(); $v.ProductKey = 'ABCDE-12345'
    Assert-Equal @(@(Test-AnswerFile $v) -like '*five groups of five*').Count 1 'a malformed product key is an answer file problem'
    $v.ProductKey = 'nppr9-fwdcx-d2c8j-h872k-2yt43'
    Assert-Equal @(Test-AnswerFile $v).Count 0 'a lower-case product key is fine'
    if ($env:OS -eq 'Windows_NT') {
        $v.TimeZone = '(UTC-05:00) Eastern Time (US & Canada)'
        Assert-Equal @(@(Test-AnswerFile $v) -like '*not a Windows time zone ID*').Count 1 'a time zone display name is an answer file problem'
        $v.TimeZone = 'America/Toronto'
        Assert-Equal @(@(Test-AnswerFile $v) -like '*not a Windows time zone ID*').Count 1 'an IANA time zone is an answer file problem'
        $v.TimeZone = 'Eastern Standard Time'
        Assert-Equal @(Test-AnswerFile $v).Count 0 'a Windows time zone ID is fine'
    }

    $deploy = Get-DeployImageCode
    $checkAt = $deploy.IndexOf('Test-UnattendXml -Xml $unattendXml')
    $contentFn = $deploy.IndexOf('function Get-DeployContent(')
    Assert-Equal ($checkAt -gt $contentFn -and $contentFn -gt 0 -and $checkAt -lt $deploy.IndexOf('function', $contentFn + 10)) $true 'Get-DeployContent checks the unattend'
    $mainContent = $deploy.IndexOf('$content = Get-DeployContent -Root $root')
    Assert-Equal ($mainContent -gt 0 -and $mainContent -lt $deploy.IndexOf('Install-DeployImage -Answer $answer')) $true 'Deploy-Image checks the unattend before the disk is partitioned'

    $j.JoinUser = 'svc'; $j.JoinDomain = 'svc\CORP'
    Assert-Equal @(@(Test-AnswerFile $j) -like "*account's domain 'svc\CORP'*").Count 1 'an account domain with a backslash is caught before the disk is wiped'

    # OOBE reads the oobeSystem settings after SetupComplete.cmd: FirstBoot.ps1 deleting unattend.xml made the Dell
    # 5521 ask for a local account even with the page hidden, so it stays in place.
    $fbText = Get-Content -Raw (Join-Path $repo 'src/FirstBoot.ps1')
    Assert-Equal ($fbText -match 'Remove-Item[^\r\n]*Panther') $false 'first boot leaves unattend.xml in place for OOBE'
    Assert-Equal ($fbText -match 'net\.exe user Administrator ') $false 'first boot finds the built-in Administrator by SID, not by its English name'
    $plan = New-FirstBootPlan -Answer $d -AppDefinitions @() -Tasks @([pscustomobject]@{ Phase = 'FIRSTLOGON'; Name = 'A'; Definition = $null; Arguments = '' },
        [pscustomobject]@{ Phase = 'FIRSTBOOT'; Name = 'B'; Definition = $null; Arguments = '-X' })
    Assert-Equal (($plan.tasks | ForEach-Object { "$($_.name) $($_.arguments)" }) -join ',') 'B -X' 'first boot plan holds the FIRSTBOOT tasks'
    $plain = $default.PSObject.Copy(); $plain.Tasks = @([pscustomobject]@{ Phase = 'FIRSTBOOT'; Script = ''; Command = 'echo hi' })
    Assert-Equal (@(Test-AnswerFile $plain | Where-Object { $_ -like "*'echo hi' is a plain command*" }).Count) 1 'a plain command in an older answer file is refused, with what to do'
    # Windows skips SetupComplete.cmd with an OEM product key (the Dell 5521's firmware key): no app or FIRSTBOOT task ran.
    # Specialize creates the same task that SetupComplete.cmd requests.
    $task = { param($doc) @($doc.SelectNodes('//u:settings[@pass="specialize"]//u:RunSynchronousCommand/u:Path', $ns) | Where-Object { $_.InnerText -like 'schtasks.exe /Create*' }) }
    $tu = @(& $task $u); $tw = @(& $task $wg)
    Assert-Equal "$($tu.Count)|$($tw.Count)" '1|1' 'every unattend creates the first boot startup task'
    Assert-Equal ($tu[0].InnerText -like "*/TN `"ImagingTool\FirstBoot`"*/RU SYSTEM*C:\Temp\FirstBoot.ps1 -FromTask*") $true 'the task runs FirstBoot.ps1 -FromTask as SYSTEM'
    Assert-Equal (Get-FirstBootTaskCommand -Run) 'schtasks.exe /Run /TN "ImagingTool\FirstBoot"' 'SetupComplete requests the task created in specialize'
    $orders = @($u.SelectNodes('//u:settings[@pass="specialize"]//u:RunSynchronousCommand/u:Order', $ns) | ForEach-Object InnerText) -join ','
    Assert-Equal $orders '1,2' 'specialize commands are numbered in order'
    Assert-Equal ($fbText.Contains("`$taskName = 'ImagingTool\FirstBoot'")) $true 'FirstBoot.ps1 deletes the same task the unattend creates'
    Assert-Equal ($fbText -match "Get-FirstBootLock") $true 'FirstBoot.ps1 takes a lock so overlapping starts never install twice'
    # Staging is in C:\Temp (Patrick, 2026-11-04), which can hold other files: first boot removes only what it staged.
    Assert-Equal ($fbText.Contains('rd /s /q `"$deployDir`"')) $false 'first boot does not delete the whole C:\Temp folder'
    $dpText = Get-DeployImageCode
    Assert-Equal "$($dpText -match 'W:\\Deploy\\')|$($tu[0].InnerText -match '-File C:\\Temp\\FirstBoot\.ps1')" 'False|True' 'deploy stages first boot in C:\Temp'

    # Applications.
    $apps = Join-Path $tmp 'Applications'
    New-Item -ItemType Directory -Path (Join-Path $apps 'Zoom') -Force | Out-Null
    '{ "command": "msiexec /i zoom.msi /qn" }' | Set-Content (Join-Path $apps 'Zoom/app.json')
    $def = Get-AppDefinition -AppRoot $apps -Name 'Zoom'
    Assert-Equal "$($def.command)|$($def.successCodes -join ',')" 'msiexec /i zoom.msi /qn|0,3010,1641' 'app.json is read with default success codes'
    Assert-Throws { Get-AppDefinition -AppRoot $apps -Name 'Missing' } '*no app.json*' 'missing application is reported before the disk is wiped'

    # Round trip.
    $rt = Join-Path $tmp 'RoundTrip.xml'
    $d.JoinUser = 'svc'; $d.JoinPasswordFile = 'config\secrets\join.txt'; $d.Applications = @('Zoom', 'Teams')
    Export-AnswerFile -Answer $d -Path $rt
    $back = Read-AnswerFile -Path $rt
    Assert-Equal "$($back.Domain)|$($back.Organization)|$($back.Applications -join ',')|$($back.Tasks.Count)|$($back.OrganizationalUnit)" 'corp.example.com|R&D <Labs>|Zoom,Teams|3|OU=Labs,DC=corp,DC=example,DC=com' 'export then read gives the same answer file'
    $lrt = Join-Path $tmp 'Languages.xml'
    $l.JoinUser = $null; $l.Membership = 'Workgroup'
    Export-AnswerFile -Answer $l -Path $lrt
    $lback = Read-AnswerFile -Path $lrt
    Assert-Equal "$($lback.InputLocale)|$($lback.SystemLocale)|$($lback.UILanguage)|$($lback.UILanguageFallback)|$($lback.UserLocale)" '0c0c:00001009; 0409:00000409|fr-CA|fr-CA|en-US|en-US' 'language settings survive export then read'

    # BitLocker.
    Assert-Equal "$($default.BitLocker.Enabled)" 'False' 'sample has BitLocker off'
    $sec = $d.PSObject.Copy()
    $sec.BitLocker = $default.BitLocker.PSObject.Copy()
    $sec.BitLocker.Enabled = $true; $sec.BitLocker.RecoveryKeyFolder = 'keys'
    Assert-Equal @(Test-AnswerFile $sec).Count 1 'validation catches the key folder'
    $ws = $default.PSObject.Copy(); $ws.BitLocker = $default.BitLocker.PSObject.Copy(); $ws.BitLocker.Enabled = $true
    Assert-Equal (@(Test-AnswerFile $ws) -join '|') 'bitlocker/backupToAD needs domain membership; use recoveryKeyFolder for workgroup PCs.' 'AD key backup needs a domain'
    $ws.BitLocker.BackupToAD = $false
    Assert-Equal (@(Test-AnswerFile $ws) -join '|') 'bitlocker/requireBackup needs backupToAD or recoveryKeyFolder.' 'required backup needs somewhere to go'

    $sec.BitLocker.RecoveryKeyFolder = '\\srv\Keys$'
    Assert-Equal @(Test-AnswerFile $sec).Count 0 'valid BitLocker settings pass'
    $secPath = Join-Path $tmp 'Secure.xml'
    Export-AnswerFile -Answer $sec -Path $secPath
    $sb = Read-AnswerFile -Path $secPath
    Assert-Equal "$($sb.BitLocker.Enabled)|$($sb.BitLocker.RecoveryKeyFolder)" 'True|\\srv\Keys$' 'BitLocker settings survive export and read'
    $bp = New-FirstBootPlan -Answer $sb
    Assert-Equal "$($bp.bitlocker.backupToAD)|$([bool]$bp.bitlocker.PSObject.Properties['pin'])" 'True|False' 'first boot plan: no PIN (FirstBoot always uses TPM only, XTS-AES 256)'
    Assert-Equal ((Get-Content -Raw (Join-Path $repo 'src/FirstBoot.ps1')) -match 'Enable-BitLocker [^\n]*-EncryptionMethod XtsAes256[^\n]*-TpmProtector') $true 'FirstBoot turns BitLocker on with TPM only, XTS-AES 256'
    # An older answer file with a startup PIN and another method deploys as TPM only, XTS-AES 256.
    [xml]$pinXml = '<deployment><mode>Interactive</mode><image><file>a.wim</file></image><bitlocker><enabled>true</enabled><encryptionMethod>Aes128</encryptionMethod><protector>TpmPin</protector><pinFile>config\secrets\pin.txt</pinFile><backupToAD>false</backupToAD><recoveryKeyFolder>\\srv\Keys$</recoveryKeyFolder></bitlocker></deployment>'
    $pinPath = Join-Path $tmp 'OldPin.xml'; $pinXml.Save($pinPath)
    $op = Read-AnswerFile -Path $pinPath -SkipValidation
    Assert-Equal "$($op.BitLocker.Enabled)|$([bool]$op.BitLocker.PSObject.Properties['PinFile'])" 'True|False' 'old answer file: PIN and method ignored'
    Assert-Equal ($null -eq (New-FirstBootPlan -Answer $default).bitlocker) $true 'no BitLocker in the plan when it is off'
    [xml]$old = '<deployment><mode>Interactive</mode><image><file>a.wim</file></image></deployment>'
    $oldPath = Join-Path $tmp 'Old.xml'; $old.Save($oldPath)
    $o = Read-AnswerFile -Path $oldPath
    Assert-Equal "$($o.BitLocker.Enabled)" 'False' 'answer files without the bitlocker section still read, with it off'

}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

$conflictRoot = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    foreach ($dir in 'AnswerFiles','Templates') {
        [void][IO.Directory]::CreateDirectory((Join-Path $conflictRoot $dir))
        Set-Content (Join-Path $conflictRoot "$dir/Office.xml") $dir
    }
    Assert-Throws { Move-LegacyTemplateFolder -Root $conflictRoot } '*Office.xml*' 'migration identifies a template conflict'
    foreach ($dir in 'AnswerFiles','Templates') {
        Assert-Equal (Get-Content (Join-Path $conflictRoot "$dir/Office.xml")) $dir "preserves $dir copy"
    }
} finally { Remove-Item -LiteralPath $conflictRoot -Recurse -Force }
Complete-Tests 'All tests passed'
