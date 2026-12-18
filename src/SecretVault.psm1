# Keeps passwords off the USB stick in plain text: encrypted in the answer files (below), with the key that decrypts
# them in boot.wim. With a WinPE password that key goes into a vault baked into boot.wim
# (X:\Deploy\config\vault.json) for password-protected command-line builds. Treat unattended
# media and boot images as credentials because they include the decryption key.
# Plain password files are not used: the editor and Deploy Settings type each password once and save it encrypted.
#
# PBKDF2-SHA256 turns the password into two keys: AES-256-CBC encrypts the secrets, HMAC-SHA256 over the IV and the
# encrypted bytes tells a wrong password (or a changed file) apart from a right one. PowerShell 5.1 compatible.

Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')

$script:VaultIterations = 200000

function ConvertTo-SecretKey {
    # Normalizes a password file path so the build and WinPE agree: config\secrets\Staff-join.txt -> config\secrets\staff-join.txt
    param([string]$RelativePath)
    if (-not $RelativePath) { return '' }
    ($RelativePath -replace '/', '\').Trim().TrimStart('.', '\').ToLowerInvariant()
}

function Get-VaultKeys([string]$Password, [byte[]]$Salt, [int]$Iterations) {
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $Salt, $Iterations, [Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        $bytes = $kdf.GetBytes(64)
        [pscustomobject]@{ Enc = [byte[]]($bytes[0..31]); Mac = [byte[]]($bytes[32..63]) }
    } finally { $kdf.Dispose() }
}

function Get-VaultMac([byte[]]$Key, [byte[]]$Iv, [byte[]]$Data) {
    $h = New-Object Security.Cryptography.HMACSHA256 (, $Key)
    try { $h.ComputeHash([byte[]]($Iv + $Data)) } finally { $h.Dispose() }
}

function Test-BytesEqual([byte[]]$A, [byte[]]$B) {
    # Same time whichever byte differs.
    if ($A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) { $diff = $diff -bor ($A[$i] -bxor $B[$i]) }
    $diff -eq 0
}

function New-SecretVault {
    <#
    .SYNOPSIS
        Encrypts Secrets (relative password file path -> password) with Password. Returns the object to save as JSON.
    #>
    param(
        [Parameter(Mandatory)][string]$Password,
        [hashtable]$Secrets = @{},
        [int]$Iterations = $script:VaultIterations
    )
    if ($Password.Length -lt 8) { throw 'The WinPE password needs at least 8 characters.' }
    $map = [ordered]@{}
    foreach ($k in @($Secrets.Keys | Sort-Object)) { $map[(ConvertTo-SecretKey $k)] = "$($Secrets[$k])" }
    $plain = [Text.Encoding]::UTF8.GetBytes(($map | ConvertTo-Json -Compress -Depth 2))
    if (-not $map.Count) { $plain = [Text.Encoding]::UTF8.GetBytes('{}') }

    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16; $rng.GetBytes($salt)
    $keys = Get-VaultKeys $Password $salt $Iterations
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = $keys.Enc; $aes.GenerateIV()
        $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $enc = $aes.CreateEncryptor()
        $data = $enc.TransformFinalBlock($plain, 0, $plain.Length)
        $iv = $aes.IV
    } finally { $aes.Dispose(); $rng.Dispose() }
    [ordered]@{
        version    = 1
        kdf        = 'PBKDF2-SHA256'
        iterations = $Iterations
        salt       = [Convert]::ToBase64String($salt)
        iv         = [Convert]::ToBase64String($iv)
        data       = [Convert]::ToBase64String($data)
        mac        = [Convert]::ToBase64String((Get-VaultMac $keys.Mac $iv $data))
        count      = $map.Count
    }
}

function Unlock-SecretVault {
    <#
    .SYNOPSIS
        The vault's secrets as a hashtable (normalized path -> password), or $null when the password is wrong
        or the file was changed.
    #>
    param([Parameter(Mandatory)]$Vault, [Parameter(Mandatory)][AllowEmptyString()][string]$Password)
    if (-not $Password) { return $null }
    $salt = [Convert]::FromBase64String($Vault.salt)
    $iv = [Convert]::FromBase64String($Vault.iv)
    $data = [Convert]::FromBase64String($Vault.data)
    $keys = Get-VaultKeys $Password $salt ([int]$Vault.iterations)
    if (-not (Test-BytesEqual (Get-VaultMac $keys.Mac $iv $data) ([Convert]::FromBase64String($Vault.mac)))) { return $null }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = $keys.Enc; $aes.IV = $iv; $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $plain = $aes.CreateDecryptor().TransformFinalBlock($data, 0, $data.Length)
    } finally { $aes.Dispose() }
    $out = @{}
    $obj = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
    foreach ($p in @($obj.PSObject.Properties)) { $out[$p.Name] = "$($p.Value)" }
    $out
}

function Get-AnswerSecrets {
    <#
    .SYNOPSIS
        Every password file an answer file needs during a deployment, once each (two settings naming the same file
        give one entry), in the order the deploy wizard shows them; wrap the call in @(). Key is ConvertTo-SecretKey of the path, the
        same key the vault and the typed passwords use.
    #>
    param([Parameter(Mandatory)]$Answer)
    $seen = @{}
    $list = New-Object Collections.Generic.List[object]
    $add = {
        param([string]$Path, [string]$Label, [string]$Encrypted)
        if (-not $Path) { return }
        $key = ConvertTo-SecretKey $Path
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        $list.Add([pscustomobject]@{ Key = $key; RelativePath = $Path; Label = $Label; Encrypted = $Encrypted })
    }
    $enc = { param($o, $p) if ($o -and $o.PSObject.Properties[$p]) { "$($o.$p)" } else { '' } }
    if ($Answer.EnableAdministrator) { & $add $Answer.AdminPasswordFile 'Local Administrator password' (& $enc $Answer 'AdminPasswordEncrypted') }
    if ($Answer.Membership -eq 'Domain') {
        $account = try { (Resolve-JoinAccount -Answer $Answer).Account } catch { $null }
        & $add $Answer.JoinPasswordFile $(if ($account) { "Join account password ($account)" } else { 'Join account password' }) (& $enc $Answer 'JoinPasswordEncrypted')
    }
    $list.ToArray()
}

# ---------------------------------------------------------------------------------------------------------------
# Passwords inside the answer file, encrypted. The answer file carries each password as
#   aes256:<key id>:<base64 of IV + AES-256-CBC bytes + HMAC-SHA256>
# next to its passwordFile, so a stick deploys hands-free with no password files on it. The key is random (64 bytes:
# 32 to encrypt, 32 for the HMAC), made once in <content root>\config\secrets\answer-key.txt, which never goes on the
# stick. Each build puts it in boot.wim: inside the WinPE password vault when there is one, else as
# X:\Deploy\config\answer-key.txt. So the XML alone (copied off the stick, mailed, shown on screen) gives nothing,
# but whoever has the whole stick and no WinPE password can take the key out of boot.wim: set a WinPE password
# for that. Unlike unattend.xml's PlainText=false, which is only base64, this is real encryption.

$script:AnswerKeyFile = 'config\secrets\answer-key.txt'

function New-AnswerKey {
    # 64 random bytes, base64: the text of answer-key.txt.
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $b = New-Object byte[] 64; $rng.GetBytes($b); [Convert]::ToBase64String($b) } finally { $rng.Dispose() }
}

function ConvertFrom-AnswerKey([string]$Key) {
    $b = try { [Convert]::FromBase64String("$Key".Trim()) } catch { $null }
    if (-not $b -or $b.Length -ne 64) { throw 'The template key is not valid (answer-key.txt must hold 64 bytes in base64).' }
    [pscustomobject]@{ Enc = [byte[]]($b[0..31]); Mac = [byte[]]($b[32..63]); Id = Get-AnswerKeyId $Key }
}

function Get-AnswerKeyId([string]$Key) {
    # 8 hex characters that name the key, so WinPE can say "made with another key" instead of "changed".
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes("$Key".Trim())) } finally { $sha.Dispose() }
    (($h[0..3] | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Test-AnswerPasswordText([string]$Value) {
    # True for a value Protect-AnswerPassword wrote.
    "$Value" -match '^aes256:[0-9a-f]{8}:[A-Za-z0-9+/=]+$'
}

function Protect-AnswerPassword {
    <#
    .SYNOPSIS
        Encrypts one password for the answer file with the answer file key. Same password twice gives different text.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Password, [Parameter(Mandatory)][string]$Key)
    $k = ConvertFrom-AnswerKey $Key
    $plain = [Text.Encoding]::UTF8.GetBytes($Password)
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = $k.Enc; $aes.GenerateIV(); $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $data = $aes.CreateEncryptor().TransformFinalBlock($plain, 0, $plain.Length)
        $iv = $aes.IV
    } finally { $aes.Dispose() }
    $mac = Get-VaultMac $k.Mac $iv $data
    "aes256:$($k.Id):$([Convert]::ToBase64String([byte[]]($iv + $data + $mac)))"
}

function Unprotect-AnswerPassword {
    <#
    .SYNOPSIS
        The password Protect-AnswerPassword encrypted. Throws a short reason when the key is another one or the
        text was changed.
    #>
    param([Parameter(Mandatory)][string]$Value, [Parameter(Mandatory)][string]$Key)
    if (-not (Test-AnswerPasswordText $Value)) { throw 'not an encrypted password' }
    $k = ConvertFrom-AnswerKey $Key
    $parts = $Value -split ':'
    if ($parts[1] -ne $k.Id) { throw "encrypted with another template key ($($parts[1]), this media has $($k.Id))" }
    $all = [Convert]::FromBase64String($parts[2])
    if ($all.Length -lt 16 + 16 + 32) { throw 'the encrypted password is cut short' }
    $iv = [byte[]]($all[0..15]); $data = [byte[]]($all[16..($all.Length - 33)]); $mac = [byte[]]($all[($all.Length - 32)..($all.Length - 1)])
    if (-not (Test-BytesEqual (Get-VaultMac $k.Mac $iv $data) $mac)) { throw 'the encrypted password was changed' }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = $k.Enc; $aes.IV = $iv; $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        [Text.Encoding]::UTF8.GetString($aes.CreateDecryptor().TransformFinalBlock($data, 0, $data.Length))
    } finally { $aes.Dispose() }
}

function Get-AnswerKeyMismatch {
    <#
    .SYNOPSIS
        The passwords in an answer file that this key cannot decrypt: saved with another answer file key (an answer
        file copied from another content root or console) or with no key here at all. WinPE would ask for each one on
        its Passwords page, so the deploy no longer runs on its own. Wrap the call in @().
    #>
    param([Parameter(Mandatory)]$Answer, [string]$Key)
    $id = if ($Key) { Get-AnswerKeyId $Key } else { '' }
    foreach ($s in @(Get-AnswerSecrets -Answer $Answer | Where-Object { Test-AnswerPasswordText $_.Encrypted })) {
        $made = ($s.Encrypted -split ':')[1]
        if ($made -ne $id) { [pscustomobject]@{ Label = $s.Label; KeyId = $made; ThisKeyId = $id } }
    }
}

function Get-AnswerKey {
    <#
    .SYNOPSIS
        The content root's answer file key (config\secrets\answer-key.txt); -Create makes it the first time.
        Nothing when there is none and -Create is not given.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [switch]$Create)
    $path = [IO.Path]::Combine($ContentRoot, ($script:AnswerKeyFile -replace '\\', [IO.Path]::DirectorySeparatorChar))
    if ([IO.File]::Exists($path)) { Protect-SecretFolder ([IO.Path]::GetDirectoryName($path)); return ([IO.File]::ReadAllText($path)).Trim() }
    if (-not $Create) { return }
    $key = New-AnswerKey
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    # Locked before the key goes in, so it is never readable by others.
    Protect-SecretFolder ([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $key, [Text.Encoding]::ASCII)
    $key
}

function Get-ShareAnswerKey {
    # The share's own template key (<share>\config\secrets\answer-key.txt), when the share is a content root another
    # console saved its templates on. Read only, nothing changed there; '' when there is none or it can't be read.
    param([string]$SharePath)
    if (-not "$SharePath".Trim()) { return '' }
    try {
        $p = [IO.Path]::Combine("$SharePath".Trim(), 'config', 'secrets', 'answer-key.txt')
        if ([IO.File]::Exists($p)) { $k = ([IO.File]::ReadAllText($p)).Trim(); try { $null = Get-AnswerKeyId $k; return $k } catch { Write-Verbose "The share template key is invalid." } }
    } catch { Write-Verbose "The share template key could not be read." }
    ''
}

function Find-AnswerKey {
    <#
    .SYNOPSIS
        The answer file key WinPE has: from the vault the WinPE password unlocked, from boot.wim (ScriptRoot\config),
        or from the content root (network share). .NET calls only: in WinPE, volumes found through DriveInfo have no
        PowerShell drive, so Join-Path and Test-Path fail on them.
    #>
    # -All: every key found, first one first, each once (boot.wim also carries the share's own key, answer-key-share.txt,
    # for a WinPE-only stick whose share templates were saved with it). Pick one per password with Select-AnswerKey.
    param([hashtable]$Vault = @{}, [string]$ScriptRoot, [string]$ContentRoot, [switch]$All)
    $found = New-Object Collections.Generic.List[string]
    $vk = ConvertTo-SecretKey $script:AnswerKeyFile
    if ($Vault -and $Vault.ContainsKey($vk) -and $Vault[$vk]) { $found.Add("$($Vault[$vk])".Trim()) }
    $sk = ConvertTo-SecretKey 'config\secrets\answer-key-share.txt'
    if ($All -and $Vault -and $Vault.ContainsKey($sk) -and $Vault[$sk]) { $found.Add("$($Vault[$sk])".Trim()) }
    $paths = @()
    if ($ScriptRoot) { $paths += [IO.Path]::Combine($ScriptRoot, 'config', 'answer-key.txt'), [IO.Path]::Combine($ScriptRoot, 'config', 'answer-key-share.txt') }
    if ($ContentRoot) { $paths += [IO.Path]::Combine($ContentRoot, 'config', 'secrets', 'answer-key.txt') }
    foreach ($p in $paths) {
        if ($found.Count -and -not $All) { break }
        try { if ([IO.File]::Exists($p)) { $k = ([IO.File]::ReadAllText($p)).Trim(); if ($k -and -not $found.Contains($k)) { $found.Add($k) } } } catch { Write-Verbose "A candidate template key could not be read." }
    }
    if ($All) { return $found.ToArray() }
    if ($found.Count) { $found[0] }
}

function Select-AnswerKey {
    # The key, of several, that an encrypted password (aes256:<key id>:...) was saved with; the first when none matches
    # (Unprotect-AnswerPassword then says which key it needs).
    param([string]$Value, [string[]]$Keys)
    $keys = @($Keys | Where-Object { $_ })
    if (-not $keys) { return }
    $id = ("$Value" -split ':')[1]
    foreach ($k in $keys) { if ((Get-AnswerKeyId $k) -eq $id) { return $k } }
    $keys[0]
}

Export-ModuleMember -Function ConvertTo-SecretKey, New-SecretVault, Unlock-SecretVault, Get-AnswerSecrets,
    New-AnswerKey, Get-AnswerKeyId, Test-AnswerPasswordText, Protect-AnswerPassword,
    Unprotect-AnswerPassword, Get-AnswerKey, Find-AnswerKey, Select-AnswerKey, Get-ShareAnswerKey, Get-AnswerKeyMismatch
