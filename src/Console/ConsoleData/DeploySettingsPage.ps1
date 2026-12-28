# Part of ConsoleData.psm1: the Deploy Settings page and the message when a deploy ends.
# Dot-sourced by ConsoleData.psm1 into its own scope, so its functions are exported with the rest and use its imports.

#region Deploy settings page

function Get-UncRoot([string]$Path) {
    # \\server\share\Status -> \\server\share; $null for anything that is not a UNC path.
    $unc = "$Path".Trim().TrimEnd('\')
    if ($unc -match '(?:^|\\)\.{1,2}(?:\\|$)' -or $unc -match '[/:*?"<>|\x00-\x1f]') { return $null }
    if ($unc -match '^(\\\\[^\\\s]+\\[^\\]+)(?:\\[^\\]+)*$') { $Matches[1] } else { $null }
}

function Test-ExampleShare([string]$Path) {
    # The example values from the repo's deploy-settings.json and the docs, which point at no real server.
    $h = if ("$Path" -match '^\\\\([^\\/]+)') { $Matches[1] } else { '' }
    $h -in @('deploy-server', 'server', 'yourserver')
}

function Get-DeploySettingsView {
    <#
    .SYNOPSIS
        The Deploy Settings page's view of config\deploy-settings.json: the network share (empty = USB only), the
        account and whether its password is saved (never the password itself).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, $Settings)
    $s = if ($Settings) { $Settings } else { Get-DeploySettings -ContentRoot $ContentRoot }
    $share = if ($s.PSObject.Properties['share'] -and $s.share) { $s.share } else { [pscustomobject]@{} }
    $get = { param($o, $n) if ($o.PSObject.Properties[$n]) { "$($o.$n)".Trim() } else { '' } }
    $path = & $get $share 'path'
    $pwState = Get-SharePasswordState -ContentRoot $ContentRoot -Encrypted (& $get $share 'encryptedPassword')
    [pscustomobject]@{
        Mode              = if ($path) { 'Share' } else { 'Usb' }
        SharePath         = $path
        ShareUser         = & $get $share 'user'
        # A password saved with another content root's key (after the content root moved) can't be read here or
        # in WinPE, so it does not count as saved: the page asks for it again.
        PasswordSaved     = $pwState -eq 'Saved'
        PasswordOtherKey  = $pwState -eq 'OtherKey'
    }
}

function Get-SharePasswordState {
    # 'Saved' when the share password can be read with this content root's key, 'OtherKey' when it was encrypted with
    # another key (deploy-settings.json copied from an older content root), else 'None'.
    param([Parameter(Mandatory)][string]$ContentRoot, [AllowEmptyString()][string]$Encrypted)
    if (-not (Test-AnswerPasswordText $Encrypted)) { return 'None' }
    $key = Get-AnswerKey -ContentRoot $ContentRoot
    if ($key -and ($Encrypted -split ':')[1] -eq (Get-AnswerKeyId $key)) {
        try { if (Unprotect-AnswerPassword -Value $Encrypted -Key $key) { return 'Saved' } }
        catch { return 'None' }
        return 'None'
    }
    'OtherKey'
}

function Get-SharePassword {
    # The share account's password as text, for the console's connection test and the Computers tab: decrypted from
    # deploy-settings.json. $null when none is saved, or when it was saved with another content root's key (it can't
    # be read: Get-DeploySettingsView says PasswordOtherKey and the page asks for it again).
    param([Parameter(Mandatory)][string]$ContentRoot, [string]$ExpectedShare, [string]$ExpectedUser)
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    if (-not ($s.PSObject.Properties['share'] -and $s.share)) { return $null }
    # A background test must never send the saved secret to an edited destination or user.
    if ($ExpectedShare -and $ExpectedShare.TrimEnd('\') -ne "$($s.share.path)".Trim().TrimEnd('\')) { return $null }
    if ($ExpectedUser -and $ExpectedUser -ne "$($s.share.user)".Trim()) { return $null }
    $enc = if ($s.share.PSObject.Properties['encryptedPassword']) { "$($s.share.encryptedPassword)" } else { '' }
    if ((Get-SharePasswordState -ContentRoot $ContentRoot -Encrypted $enc) -eq 'Saved') {
        return Unprotect-AnswerPassword -Value $enc -Key (Get-AnswerKey -ContentRoot $ContentRoot)
    }
    $null
}

function Get-DeploySettingsProblems {
    <#
    .SYNOPSIS
        What stops the Deploy Settings page from saving, one short sentence each; empty when it can save.
        An empty share means USB only.
    #>
    param(
        [string]$SharePath,
        [string]$ShareUser,
        [bool]$PasswordSaved,
        [string]$NewPassword
    )
    $out = @()
    $SharePath = "$SharePath".Trim(); $ShareUser = "$ShareUser".Trim()
    if ($SharePath) {
        if (-not (Get-UncRoot $SharePath)) { $out += "The network share must look like \\SERVER01\Deploy, not $SharePath." }
        elseif (Test-ExampleShare $SharePath) { $out += "$SharePath is the example value. Type your own server and share." }
        if ($ShareUser) {
            if ($ShareUser -notmatch '^[^\\@\s]+\\[^\\@\s]+$' -and $ShareUser -notmatch '^[^\\@\s]+@[^\\@\s]+\.[^\\@\s]+$') {
                $out += "The account must look like DOMAIN\user or user@domain.com, not $ShareUser."
            } elseif ($ShareUser -match '^DOMAIN\\') { $out += "$ShareUser is the example value. Type your own domain and account." }
            elseif (-not $PasswordSaved -and -not $NewPassword) { $out += "Type the password of $ShareUser." }
            elseif ($NewPassword) {
                try { $null = ConvertTo-NetUsePassword -Password $NewPassword }
                catch { $out += $_.Exception.Message }
            }
        } elseif ($NewPassword) {
            $out += 'Enter a user name or clear the password for guest access.'
        }
    }
    $out
}

function Save-DeploySettingsPage {
    <#
    .SYNOPSIS
        Saves the share and account parts of the Deploy Settings page. An empty share means USB only.
        Every deploy reports to <share>\Status. The share password is kept encrypted in deploy-settings.json
        (share.encryptedPassword, AES-256 with the answer file key, like the answer files' passwords): no password file.
        Returns whether anything WinPE reads changed, so the page can say the stick needs
        updating.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$SharePath,
        [string]$ShareUser,
        [string]$NewPassword,
        [hashtable]$Options = @{}
    )
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    $before = $s | ConvertTo-Json -Depth 5 -Compress
    $winpe = {
        param($o)
        [ordered]@{
            SharePath = "$($o.share.path)"
            ShareUser = "$($o.share.user)"
            Network = $o.network
            ChecksEnabled = if ($o.checks -and $o.checks.PSObject.Properties['enabled']) { [bool]$o.checks.enabled } else { $true }
            IgnoreDevices = @($o.checks.ignoreDevices | Where-Object { $_ })
        } | ConvertTo-Json -Depth 5 -Compress
    }
    $oldWinpe = & $winpe $s
    $SharePath = "$SharePath".Trim().TrimEnd('\')
    if (-not $s.PSObject.Properties['share'] -or -not $s.share) { $s | Add-Member -NotePropertyName share -NotePropertyValue ([pscustomobject]@{}) -Force }
    $set = { param($o, $n, $v) if ($o.PSObject.Properties[$n]) { $o.$n = $v } else { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v } }

    # Disabled password fields in USB-only mode must not replace the saved password.
    if (-not $SharePath) { $NewPassword = '' }
    if ($NewPassword) {
        $key = Get-AnswerKey -ContentRoot $ContentRoot -Create
        & $set $s.share 'encryptedPassword' (Protect-AnswerPassword -Password $NewPassword -Key $key)
    }

    & $set $s.share 'path' $SharePath
    & $set $s.share 'user' $(if ($SharePath) { "$ShareUser".Trim() } else { '' })
    if ($Options.ContainsKey('Sites')) {
        # WinPE reads them from the share itself (Connect-ContentShare): no stick update for a site change.
        if (@($Options.Sites).Count) { & $set $s 'sites' @($Options.Sites) }
        else { $s.PSObject.Properties.Remove('sites') }
    }
    if ($Options.ContainsKey('Network')) {
        if ($Options.Network) { & $set $s 'network' $Options.Network }
        else { $s.PSObject.Properties.Remove('network') }
    }
    $outOfDate = [bool]$NewPassword -or (& $winpe $s) -ne $oldWinpe
    # When it changed something WinPE reads: the Media tab names a stick built before then.
    if ($outOfDate) { & $set $s 'winpeChangedAt' (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fffffff', [Globalization.CultureInfo]::InvariantCulture) }
    if ($before -ne ($s | ConvertTo-Json -Depth 5 -Compress)) { Save-DeploySettings -ContentRoot $ContentRoot -Settings $s }
    [pscustomobject]@{ MediaOutOfDate = $outOfDate }
}

function Get-ShareErrorText([int]$Code) {
    # Windows network error, as one short sentence for the admin console.
    switch ($Code) {
        5    { 'access denied: the account may not open this share' }
        53   { 'the server was not found (check the name and the network)' }
        67   { 'the share was not found on that server' }
        86   { 'wrong password' }
        1219 { 'Windows reported a session conflict. The account could not be verified' }
        1326 { 'wrong user name or password' }
        1327 { 'the account may not sign in (account restriction)' }
        1330 { 'the password has expired' }
        1331 { 'the account is disabled' }
        1909 { 'the account is locked out' }
        default { "Windows error $Code" }
    }
}

#endregion


