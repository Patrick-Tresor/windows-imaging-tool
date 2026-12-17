# Tests for the Deploy Settings page's data side (ConsoleData.psm1): USB only or network share, the share account's
# password file, the checks before saving, and the share connection test. Run: pwsh -File tests/DeploySettings.Tests.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$data = Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force -PassThru
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
Import-Module (Join-Path $repo 'src/SecretVault.psm1') -Force
$common = Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force -PassThru

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$onWindows = $env:OS -eq 'Windows_NT'

Assert-Equal (Get-UncRoot '\\srv01\Deploy\Status') '\\srv01\Deploy' 'UNC root of a sub folder'
Assert-Equal (Get-UncRoot 'D:\Deploy') '' 'a local path has no UNC root'
Assert-Equal (Get-UncRoot '\\?\C:\Deploy') '' 'a local device path cannot stand in for a share'
Assert-Equal (Get-UncRoot '\\srv01\Deploy\..\other') '' 'no parent segments after the tested share'
Assert-Equal (Get-UncRoot '\\srv01\Deploy share\Site 1') '\\srv01\Deploy share' 'spaces are valid in share and folder names'
Assert-Equal (Test-ExampleShare '\\deploy-server\Deploy') $true 'the repo example share is spotted'
Assert-Equal (Test-ExampleShare '\\SRV01\Deploy') $false 'a real server is not an example'
Assert-Equal (Get-ShareErrorText 1326) 'wrong user name or password' 'net use 1326 in words'

# Checks before saving: one short sentence per problem.
$p = @(Get-DeploySettingsProblems)
Assert-Equal $p.Count 0 'no share (USB only) with nothing else: nothing to fix'
$p = @(Get-DeploySettingsProblems -SharePath '\\deploy-server\Deploy' -ShareUser 'DOMAIN\svc-deploy' -PasswordSaved $true)
Assert-Equal $p.Count 2 'the example share and account are both refused'
Assert-Equal ($p[0] -like '*example value*') $true 'and called the example value'
$p = @(Get-DeploySettingsProblems -SharePath 'SRV01\Deploy')
Assert-Equal ($p[0] -like '*must look like \\SERVER01\Deploy*') $true 'a share without \\ is refused'
$p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -ShareUser 'svc-deploy')
Assert-Equal ($p[0] -like '*DOMAIN\user or user@domain.com*') $true 'an account without a domain is refused'
$p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy')
Assert-Equal ($p[0]) 'Type the password of CORP\svc-deploy.' 'an account with no password saved needs one'
$p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -ShareUser 'svc-deploy@corp.example.com' -NewPassword 'x')
Assert-Equal $p.Count 0 'a UPN account with a typed password is fine'
$p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -NewPassword 'test')
Assert-Equal ($p[0] -like '*guest access*') $true 'a password alone cannot silently test the current session'
$p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy' -NewPassword '/x')
Assert-Equal ($p[0] -like '*starts with /*') $true 'reject passwords that WinPE cannot use before saving'
$p = @(Get-DeploySettingsProblems -ShareUser 'DOMAIN\x')
Assert-Equal $p.Count 0 'no share ignores the account'

$root = Join-Path ([IO.Path]::GetTempPath()) ("imaging-settings-" + [guid]::NewGuid())
try {
    Initialize-ContentRoot -Path $root
    $settingsFile = Join-ContentPath $root 'config\deploy-settings.json'
    $v = Get-DeploySettingsView -ContentRoot $root
    Assert-Equal $v.Mode 'Share' 'the example settings read as a network share'
    Assert-Equal $v.PasswordSaved $false 'no password file yet'

    # The old default named a plain password file (config\share.cred). It is not read any more: the password is
    # typed once on the page and saved encrypted.
    $s = Get-DeploySettings -ContentRoot $root
    $s.share | Add-Member -NotePropertyName passwordFile -NotePropertyValue 'config\share.cred' -Force
    Save-DeploySettings -ContentRoot $root -Settings $s
    Set-Content -LiteralPath (Join-ContentPath $root 'config\share.cred') -Value 'Plain-Pass' -NoNewline
    Assert-Equal (Get-DeploySettingsView -ContentRoot $root).PasswordSaved $false 'a password in an old plain file does not count as saved'
    Assert-Equal ($null -eq (Get-SharePassword -ContentRoot $root)) $true 'and is not read'
    $r = Save-DeploySettingsPage -ContentRoot $root -SharePath '\\SRV01\Deploy\' -ShareUser 'CORP\svc-deploy' -NewPassword 'Old-Pass1'
    $s = Get-DeploySettings -ContentRoot $root
    Assert-Equal $s.share.path '\\SRV01\Deploy' 'share saved without the trailing backslash'
    Assert-Equal (@(Get-ChildItem -LiteralPath (Join-ContentPath $root 'config\secrets') -File | Where-Object Name -ne 'answer-key.txt').Count) 0 'and no new password file is made'
    Assert-Equal ($s.share.encryptedPassword -like 'aes256:*') $true 'the password is in the settings, encrypted'
    Assert-Equal ((Get-Content -Raw $settingsFile) -like '*Old-Pass1*') $false 'never as plain text'
    Assert-Equal (Get-SharePassword -ContentRoot $root) 'Old-Pass1' 'and decrypts to the same password'
    Assert-Equal (Get-SharePassword $root '\\SRV01\Deploy\' 'CORP\svc-deploy') 'Old-Pass1' 'same target and account can reuse the secret'
    Assert-Equal (Get-SharePassword $root '\\SRV02\Deploy' 'CORP\svc-deploy') '' 'never send saved credentials to a different share'
    Assert-Equal (Get-SharePassword $root '\\SRV01\Deploy' 'CORP\other') '' 'never try an old password with a different user'
    Assert-Equal (Get-DeploySettingsView -ContentRoot $root).PasswordSaved $true 'the page shows it as saved'
    Assert-Equal $r.MediaOutOfDate $true 'a new share means the stick needs updating'

    $r = Save-DeploySettingsPage -ContentRoot $root -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy'
    Assert-Equal $r.MediaOutOfDate $false 'nothing WinPE reads changed: the stick is still up to date'
    Assert-Equal (Get-SharePassword -ContentRoot $root) 'Old-Pass1' 'saving again keeps the password'
    $r = Save-DeploySettingsPage -ContentRoot $root -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy' -NewPassword 'N3w-Pass!'
    Assert-Equal $r.MediaOutOfDate $true 'a new password means the stick needs updating'
    Assert-Equal ("$((Get-DeploySettings -ContentRoot $root).winpeChangedAt)" -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{7}$') $true 'the setting change time has enough precision to distinguish saves within a minute'
    Assert-Equal (Get-SharePassword -ContentRoot $root) 'N3w-Pass!' 'the typed password is saved'

    # deploy-settings.json copied to a new content root (new key, Patrick 2026-12-07): the old password can't be read,
    # so it does not count as saved and the page asks for it again.
    $keyFile = Join-ContentPath $root 'config\secrets\answer-key.txt'
    $realKey = [IO.File]::ReadAllText($keyFile)
    [IO.File]::WriteAllText($keyFile, (New-AnswerKey))
    $v = Get-DeploySettingsView -ContentRoot $root
    Assert-Equal "$($v.PasswordSaved) $($v.PasswordOtherKey)" 'False True' 'a password saved with another key is not saved, and says why'
    Assert-Equal ($null -eq (Get-SharePassword -ContentRoot $root)) $true 'and is not read (no error)'
    $p = @(Get-DeploySettingsProblems -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy' -PasswordSaved $v.PasswordSaved)
    Assert-Equal ($p[0]) 'Type the password of CORP\svc-deploy.' 'so Save asks for it again'
    [IO.File]::WriteAllText($keyFile, $realKey)
    Assert-Equal (Get-SharePassword -ContentRoot $root) 'N3w-Pass!' 'back with the right key, it reads again'

    # WinPE reads it from the boot image's copy of the settings with the answer file key, no passwordFile needed.
    Set-DeployLogPath -Path (Join-Path $root 'test.log')
    $key = Get-AnswerKey -ContentRoot $root
    $cred = Get-ShareCredential -SettingsPath $settingsFile -Decrypt { param($v) Unprotect-AnswerPassword -Value $v -Key $key }
    Assert-Equal "$($cred.User)|$($cred.Password)" 'CORP\svc-deploy|N3w-Pass!' 'WinPE decrypts the share password from the settings'

    # USB only (share emptied): no account; the encrypted password stays so typing the share again finds it.
    $null = Save-DeploySettingsPage -ContentRoot $root -SharePath '' -ShareUser 'CORP\svc-deploy' -NewPassword 'hidden'
    Assert-Equal (Get-SharePassword $root) 'N3w-Pass!' 'a disabled password field cannot overwrite the saved secret'
    $s = Get-DeploySettings -ContentRoot $root
    Assert-Equal "$($s.share.path)|$($s.share.user)" '|' 'USB only clears the share and account'
    $v = Get-DeploySettingsView -ContentRoot $root
    Assert-Equal "$($v.Mode) $($v.PasswordSaved)" 'Usb True' 'and reads back as USB only, password still there'

    # Back to a share: WinPE reads it, so the stick needs updating.
    $r = Save-DeploySettingsPage -ContentRoot $root -SharePath '\\SRV01\Deploy' -ShareUser 'CORP\svc-deploy'
    $s = Get-DeploySettings -ContentRoot $root
    Assert-Equal "$($s.share.path)|$($s.share.user)" '\\SRV01\Deploy|CORP\svc-deploy' 'the share is saved'
    Assert-Equal $r.MediaOutOfDate $true 'which WinPE reads, so the stick needs updating'

    $share = @{ ContentRoot = $root; SharePath = '\\SRV01\Deploy'; ShareUser = 'CORP\svc-deploy' }
    $options = @{
        Network = [pscustomobject]@{ signIn = $true; serverNames = @('radius.corp.example.com'); trustedRootThumbprint = 'A' * 40 }
    }
    $r = Save-DeploySettingsPage @share -Options $options
    $s = Get-DeploySettings -ContentRoot $root
    Assert-Equal $r.MediaOutOfDate $true 'changes read by WinPE mark the media outdated'
    Assert-Equal $s.network.serverNames[0] 'radius.corp.example.com' 'the wired network server name is saved'

    $knownWriteTime = [datetime]::new(2024, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc($settingsFile, $knownWriteTime)
    $r = Save-DeploySettingsPage @share -Options $options
    Assert-Equal $r.MediaOutOfDate $false 'resubmitting identical settings keeps the media current'
    Assert-Equal ([IO.File]::GetLastWriteTimeUtc($settingsFile)) $knownWriteTime 'resubmitting identical settings does not rewrite the site file'

    if ($onWindows) {
        # The connection test on a local folder (no account): the Status folder is created and written.
        $content = Join-Path $root 'share'
        New-Item -ItemType Directory -Path (Join-Path $content 'Images') -Force | Out-Null
        $t = Test-ShareConnection -SharePath $content
        Assert-Equal $t.Ok $true 'connection test passes on a writable folder'
        Assert-Equal (Test-Path (Join-Path $content 'Status')) $true 'and creates the Status folder'
        Assert-Equal (@(Get-ChildItem (Join-Path $content 'Status') -Force).Count) 0 'leaving no test file behind'
        $t = Test-ShareConnection -SharePath (Join-Path $root 'missing')
        Assert-Equal $t.Ok $false 'a missing folder fails'

        Assert-Equal $t.AccountTested $null 'a missing folder cannot report a verified account'
        $t = Test-ShareConnection -SharePath $content
        Assert-Equal $t.AccountTested $false 'a writable local path is not an account test'
        $native = & $data { param($path) Invoke-ShareProbe -Path $path } $content
        Assert-Equal ($native.FolderSecurity.Length -gt 0) $true 'the native read obtains the real Status folder security descriptor'

        # Native ACL reads require Windows. These are synthetic ACLs, never applied to a folder.
        $dc = 'S-1-5-21-123-456-789-515'
        function Get-TestDescriptor([string]$Rules) {
            $sd = [Security.AccessControl.RawSecurityDescriptor]::new("D:$Rules")
            $bytes = [byte[]]::new($sd.BinaryLength)
            $sd.GetBinaryForm($bytes, 0)
            return ,$bytes
        }
        $rules = @{ ShareSecurity = Get-TestDescriptor '(A;;0x1301bf;;;AU)'
                    FolderSecurity = Get-TestDescriptor "(A;OICI;0x1301bf;;;$dc)" }
        $review = { param($probe, $sid) Get-ComputerAccessNote $probe $sid }
        Assert-Equal (& $data $review $rules $dc) '' 'share Change and inheritable Modify for Domain Computers'
        Assert-Equal ((& $data $review $rules '') -like '*Could not verify*') $true 'unknown machine domain is not a pass'
        $rules.FolderSecurity = Get-TestDescriptor "(A;;FA;;;$dc)"
        Assert-Equal ((& $data $review $rules $dc) -like '*Status folder*') $true 'folder-only access misses inheritance'
        foreach ($flags in 'OICIIO', 'OICINP') {
            $rules.FolderSecurity = Get-TestDescriptor "(A;$flags;FA;;;$dc)"
            Assert-Equal ((& $data $review $rules $dc) -like '*Status folder*') $true "partial inheritance ($flags) needs review"
        }
        $rules.FolderSecurity = Get-TestDescriptor '(A;OICI;FA;;;WD)'
        $rules.ShareSecurity = Get-TestDescriptor "(D;;FW;;;$dc)(A;;FA;;;WD)"
        Assert-Equal ((& $data $review $rules $dc) -like '*Change on the share*') $true 'deny entries require a review even with a broad allow'
        $rules.ShareSecurity = Get-TestDescriptor '(A;;FR;;;AU)'
        Assert-Equal ((& $data $review $rules $dc) -like '*Change on the share*') $true 'share read alone is insufficient'
    }

    # Inject only inside the private module scope. No test sends credentials to a server.
    $t = & $data {
        function Invoke-ShareProbe { throw [ComponentModel.Win32Exception]::new(1326) }
        Test-ShareConnection -SharePath '\\SRV01\Deploy' -User 'CORP\svc-deploy' -Password 'bad'
    }
    Assert-Equal $t.Ok $false 'a refused network sign-in fails'
    Assert-Equal $t.Message 'Connection to \\SRV01\Deploy failed (wrong user name or password).' 'a refused sign-in is one line'
    $t = & $data {
        function Invoke-ShareProbe { throw [ComponentModel.Win32Exception]::new(1219) }
        Test-ShareConnection -SharePath '\\SRV01\Deploy' -User 'CORP\svc-deploy' -Password 'different'
    }
    Assert-Equal "$($t.Ok)|$($t.Message -like '*session conflict*')" 'False|True' 'no fallback to an existing session after a conflict'
    $t = & $data {
        function Invoke-ShareProbe { [pscustomobject]@{ HasImages=$false; FolderSecurity=$null; ShareSecurity=$null } }
        function Get-ConsoleComputersSid { return }
        Test-ShareConnection -SharePath '\\SRV01\Deploy' -User 'svc@example.org' -Password 'test'
    }
    Assert-Equal $t.AccountTested $true 'explicit UPN sign-in is distinguished from current access'
    Assert-Equal ($t.Warning -like '*Images*Could not verify*Change on the share*Status folder*Domain Computers*') $true 'an account write cannot hide missing images or unverified computer access'
    $t = Test-ShareConnection -SharePath '\\SRV01\Deploy' -User 'CORP\svc-deploy'
    Assert-Equal ($t.Message -like 'No password for*') $true 'no password: not even tried'
    $t = Test-ShareConnection -SharePath '\\SRV01\Deploy' -User 'CORP\svc-deploy' -Password '/x'
    Assert-Equal ($t.Message -like '*starts with /*') $true 'a password net use would read as an option: says so'
    $t = Test-ShareConnection -SharePath $root -User 'CORP\svc-deploy' -Password 'example'
    Assert-Equal $t.Ok $false 'a local folder cannot verify a network account'
} finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }

# Every control the console script uses is in MainWindow.xaml (a renamed box would be $null at startup).
$xamlText = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/MainWindow.xaml')
$names = @([regex]::Matches($xamlText, 'x:Name="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
$consoleText = (Get-ConsoleCode)
$used = @([regex]::Matches($consoleText, '\$ui\.([A-Za-z0-9_]+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Assert-Equal (@($used | Where-Object { $_ -notin $names }) -join ', ') '' 'every $ui control exists in MainWindow.xaml'
foreach ($n in 'TxtSharePath', 'PwdShare', 'BtnShareTest') {
    Assert-Equal ($n -in $names) $true "Deploy Settings has $n"
}
Assert-Equal ($names -contains 'TxtSharePwFile') $false 'no password file box any more'
Assert-Equal (@('RbSettingsUsb', 'RbSettingsShare', 'RbReportShare', 'TxtReportPath') | Where-Object { $_ -in $names }).Count 0 'no USB/share or Dashboard folder choice any more'

Complete-Tests 'All tests passed'
