# Deploy-Image.ps1, part: the passwords a deployment needs (dot-sourced into Deploy-Image.ps1, so it shares its
# scope). Encrypted in the answer file and decrypted with the answer file key in boot.wim or the vault, else typed on
# the wizard's Passwords page and kept in memory only. Plain password files are never read.
# Tests: tests/DeploySteps.Tests.ps1 dot-sources this file on its own.

$script:Vault = @{}
$script:AnswerKeys = $null   # every template key in the boot image (Find-AnswerKey -All), read once
$script:TypedSecrets = @{}
$script:CanAskSecrets = $false
# The share account's password the build encrypted in X:\Deploy\config\deploy-settings.json, decrypted with the
# answer file key in the boot image (or in the vault).
$script:DecryptShare = {
    param([string]$Value)
    if (-not $script:AnswerKeys) { $script:AnswerKeys = @(Find-AnswerKey -All -Vault $script:Vault -ScriptRoot $PSScriptRoot) }
    if (-not $script:AnswerKeys) { throw 'this boot image has no template key' }
    Unprotect-AnswerPassword -Value $Value -Key (Select-AnswerKey -Value $Value -Keys $script:AnswerKeys)
}

function Add-AnswerPasswords([string]$Root, $Answer) {
    # The passwords encrypted in the answer file, decrypted now (key = normalized password file path), as
    # $Answer.Passwords. One that can't be decrypted is logged and left out: the wizard's Passwords page or
    # Get-DeploySecret then deals with it as a password that is not on the media.
    $map = @{}
    $Answer | Add-Member -NotePropertyName Passwords -NotePropertyValue $map -Force
    $encrypted = @(Get-AnswerSecrets -Answer $Answer | Where-Object Encrypted)
    if (-not $encrypted) { return }
    if (-not $script:AnswerKeys) { $script:AnswerKeys = @(Find-AnswerKey -All -Vault $script:Vault -ScriptRoot $PSScriptRoot -ContentRoot $Root) }
    if (-not $script:AnswerKeys) {
        Write-DeployLog "Template $($Answer.Name) has encrypted passwords but this media has no template key: rebuild the stick or boot image from the console" -Level WARN
        return
    }
    foreach ($s in $encrypted) {
        try { $map[$s.Key] = Unprotect-AnswerPassword -Value $s.Encrypted -Key (Select-AnswerKey -Value $s.Encrypted -Keys $script:AnswerKeys) }
        catch { Write-DeployLog "$($s.Label) in template $($Answer.Name) not usable: $($_.Exception.Message)" -Level WARN }
    }
    if ($map.Count) { Write-DeployLog "Template $($Answer.Name): $($map.Count) encrypted password(s) decrypted" }
}

function Unlock-DeployMedia {
    # Media built with a WinPE password carry config\vault.json: nothing runs until the operator types it.
    # Five wrong tries or Shut down turn the PC off (exit code 3 tells startnet.cmd to shut down too).
    $path = Join-Path $PSScriptRoot 'config\vault.json'
    if (-not (Test-Path -LiteralPath $path)) { return }
    $vault = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $problem = $null
    for ($try = 1; $try -le 5; $try++) {
        $pw = Show-PasswordPrompt -Message 'This deployment media is locked. Type the WinPE password to continue.' -Problem $problem -CancelText 'Shut down'
        if ($null -eq $pw) { break }
        $secrets = Unlock-SecretVault -Vault $vault -Password $pw
        if ($null -ne $secrets) {
            $script:Vault = $secrets
            Write-DeployLog "WinPE unlocked; $($secrets.Count) item(s) in the vault"
            return
        }
        Write-DeployLog "Wrong WinPE password (try $try of 5)" -Level WARN
        $problem = "Wrong password. $(5 - $try) tries left."
    }
    Write-DeployLog 'WinPE password not given: shutting down' -Level ERROR
    & wpeutil.exe shutdown
    exit 3
}

function Get-DeploySecret([string]$RelativePath, $Answer, [string]$Label) {
    # A password the answer file needs (named by its passwordFile path): decrypted from the answer file, or typed on
    # the wizard's Passwords page. Throws when it is neither, before anything is erased.
    if (-not $RelativePath) { throw "No password file is set for $Label in the template." }
    $key = ConvertTo-SecretKey $RelativePath
    if ($Answer -and $Answer.PSObject.Properties['Passwords'] -and $Answer.Passwords.ContainsKey($key)) { return $Answer.Passwords[$key] }
    if ($script:Vault.ContainsKey($key)) { return $script:Vault[$key] }
    if ($script:TypedSecrets.ContainsKey($key)) { return $script:TypedSecrets[$key] }
    # The wizard's Passwords page asks for every password Get-AnswerSecrets lists, so this is a password nobody was
    # asked for (no wizard: -NoPrompt or a reimage job), or one the answer file names in a way it does not know.
    throw "The $Label ($RelativePath) is not on this media. Type it in the template editor and rebuild the stick (it is saved encrypted in the template)."
}

function Test-DeploySecretKnown([string]$RelativePath, $Answer) {
    # True when Get-DeploySecret can return this password without asking anyone.
    $key = ConvertTo-SecretKey $RelativePath
    $inAnswer = $Answer -and $Answer.PSObject.Properties['Passwords'] -and $Answer.Passwords.ContainsKey($key)
    $inAnswer -or $script:Vault.ContainsKey($key) -or $script:TypedSecrets.ContainsKey($key)
}

function Get-MissingDeploySecrets($Answer) {
    # The passwords this answer file needs that are not on the media, in the vault or typed already: the wizard's
    # Passwords page asks for exactly these, all at once, so nothing pops up once Windows starts installing.
    # Nothing when nobody is at the PC to type them (Get-DeploySecret then says what is missing).
    if (-not $script:CanAskSecrets) { return @() }
    @(Get-AnswerSecrets -Answer $Answer | Where-Object {
        -not (Test-DeploySecretKnown -RelativePath $_.RelativePath -Answer $Answer)
    })
}

function Save-TypedSecrets([hashtable]$Values, [object[]]$Secrets) {
    # Keeps what the operator typed (key -> text) in memory for this deployment only; never written anywhere.
    foreach ($s in $Secrets) {
        if (-not $Values.ContainsKey($s.Key) -or -not $Values[$s.Key]) { continue }
        $script:TypedSecrets[$s.Key] = $Values[$s.Key]
        Write-DeployLog "$($s.Label) typed by the operator ($($s.RelativePath) is not on the media)"
    }
}

function Clear-TypedSecret([string]$RelativePath) {
    # Forgets a typed password (a refused one), so the wizard's next try asks for it again instead of reusing it.
    if ($RelativePath) { $script:TypedSecrets.Remove((ConvertTo-SecretKey $RelativePath)) }
}
