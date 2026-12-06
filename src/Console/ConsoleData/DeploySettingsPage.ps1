# Part of ConsoleData.psm1 (split 2026-12-06, Patrick's list): the Deploy Settings page and the message when a deploy ends.
# Dot-sourced by ConsoleData.psm1 into its own scope, so its functions are exported with the rest and use its imports.

#region Deploy settings page

function Get-UncRoot([string]$Path) {
    # \\server\share\Status -> \\server\share; $null for anything that is not a UNC path.
    if ("$Path".Trim() -match '^(\\\\[^\\/]+\\[^\\/]+)') { $Matches[1] } else { $null }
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
    param([Parameter(Mandatory)][string]$ContentRoot)
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    $share = if ($s.PSObject.Properties['share'] -and $s.share) { $s.share } else { [pscustomobject]@{} }
    $get = { param($o, $n) if ($o.PSObject.Properties[$n]) { "$($o.$n)".Trim() } else { '' } }
    $path = & $get $share 'path'
    [pscustomobject]@{
        Mode           = if ($path) { 'Share' } else { 'Usb' }
        SharePath      = $path
        ShareUser      = & $get $share 'user'
        PasswordSaved  = [bool](Test-AnswerPasswordText (& $get $share 'encryptedPassword'))
    }
}

function Get-SharePassword {
    # The share account's password as text, for the console's connection test: decrypted from deploy-settings.json.
    # $null when none is saved.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    if (-not ($s.PSObject.Properties['share'] -and $s.share)) { return $null }
    $enc = if ($s.share.PSObject.Properties['encryptedPassword']) { "$($s.share.encryptedPassword)" } else { '' }
    if (Test-AnswerPasswordText $enc) {
        $key = Get-AnswerKey -ContentRoot $ContentRoot
        if ($key) { return Unprotect-AnswerPassword -Value $enc -Key $key }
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
        }
    }
    $out
}

function Save-DeploySettingsPage {
    <#
    .SYNOPSIS
        Saves the share and account parts of the Deploy Settings page. An empty share means USB only.
        Every deploy reports to <share>\Status, so an old setup's separate reporting.path is dropped. The share password is kept
        encrypted in deploy-settings.json (share.encryptedPassword, AES-256 with the answer file key, like the answer
        files' passwords): no password file. An older setup's passwordFile entry is dropped (its file is not read).
        Returns whether anything WinPE reads changed, so the page can say the stick needs
        updating.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$SharePath,
        [string]$ShareUser,
        [string]$NewPassword
    )
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    $before = ($s | ConvertTo-Json -Depth 5 -Compress)
    $SharePath = "$SharePath".Trim().TrimEnd('\')
    if (-not $s.PSObject.Properties['share'] -or -not $s.share) { $s | Add-Member -NotePropertyName share -NotePropertyValue ([pscustomobject]@{}) -Force }
    $set = { param($o, $n, $v) if ($o.PSObject.Properties[$n]) { $o.$n = $v } else { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v } }

    # The password typed now, encrypted into the settings. An old passwordFile entry is dropped below: password
    # files are not read any more, so its password has to be typed once.
    if ($NewPassword) {
        $key = Get-AnswerKey -ContentRoot $ContentRoot -Create
        & $set $s.share 'encryptedPassword' (Protect-AnswerPassword -Password $NewPassword -Key $key)
    }

    & $set $s.share 'path' $SharePath
    & $set $s.share 'user' $(if ($SharePath) { "$ShareUser".Trim() } else { '' })
    if ($s.share.PSObject.Properties['passwordFile']) { $s.share.PSObject.Properties.Remove('passwordFile') }
    if ($s.PSObject.Properties['reporting']) { $s.PSObject.Properties.Remove('reporting') }
    $winpe = { param($o) "$($o.share.path)|$($o.share.user)|$(if ($o.share.PSObject.Properties['encryptedPassword']) { $o.share.encryptedPassword })|$(if ($o.PSObject.Properties['reporting'] -and $o.reporting) { $o.reporting.path })" }
    $old = $before | ConvertFrom-Json
    $oldWinpe = if ($old.PSObject.Properties['share'] -and $old.share) { & $winpe $old } else { '' }
    $outOfDate = [bool]$NewPassword -or ((& $winpe $s) -replace '\|aes256:[^|]*', '|') -ne ($oldWinpe -replace '\|aes256:[^|]*', '|')
    # When it changed something WinPE reads: a stick built before then turns the Media tab's Check / Update the stick button blue.
    if ($outOfDate) { & $set $s 'winpeChangedAt' (Get-Date).ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
    Save-DeploySettings -ContentRoot $ContentRoot -Settings $s
    [pscustomobject]@{ MediaOutOfDate = $outOfDate }
}

function Get-ShareErrorText([int]$Code) {
    # net use's error number, as one short sentence for the admin console.
    switch ($Code) {
        5    { 'access denied: the account may not open this share' }
        53   { 'the server was not found (check the name and the network)' }
        67   { 'the share was not found on that server' }
        86   { 'wrong password' }
        1219 { 'this PC is already connected to that server with another account; disconnect it (net use) or test from another PC' }
        1326 { 'wrong user name or password' }
        1327 { 'the account may not sign in (account restriction)' }
        1330 { 'the password has expired' }
        1331 { 'the account is disabled' }
        1909 { 'the account is locked out' }
        default { if ($Code -lt 0) { 'net use gave no error number' } else { "net use error $Code" } }
    }
}

function Test-ShareConnection {
    <#
    .SYNOPSIS
        Signs in to the share with the account (net use), checks it has an Images folder and that the Dashboard's
        Status folder can be written, then disconnects. A connection this PC already had is used as it is and left open.
        Ok is false on the first problem; Message is one line for the page. Never throws.
    #>
    param(
        [Parameter(Mandatory)][string]$SharePath,
        [string]$User,
        [string]$Password,
        [string]$NetExe = 'net.exe'
    )
    $ErrorActionPreference = 'Continue'
    $SharePath = $SharePath.Trim().TrimEnd('\')
    $status = $SharePath + '\Status'
    $opened = @()
    $fail = { param($m) [pscustomobject]@{ Ok = $false; Message = $m } }
    try {
        foreach ($root in @(@(Get-UncRoot $SharePath) | Where-Object { $_ })) {
            if (-not $User) { continue }
            $listed = @(& $NetExe use 2>&1 | ForEach-Object { "$_" }) -match [regex]::Escape($root)
            if ($listed) { continue }
            if (-not $Password) { return & $fail "No password for $User. Type it first." }
            $out = @(& $NetExe use $root $Password "/user:$User" /persistent:no 2>&1)
            if ($LASTEXITCODE -ne 0) {
                $text = (@($out) | ForEach-Object { "$_" }) -join "`n"
                $code = if ($text -match 'System error (\d+)') { [int]$Matches[1] } elseif ($text -match '\b(\d{1,5})\b') { [int]$Matches[1] } else { -1 }
                return & $fail "Could not connect to ${root}: $(Get-ShareErrorText $code)."
            }
            $opened += $root
        }
        if (-not [IO.Directory]::Exists($SharePath)) { return & $fail "Connected, but $SharePath does not exist or the account can't open it." }
        $notes = @()
        if (-not [IO.Directory]::Exists([IO.Path]::Combine($SharePath, 'Images'))) { $notes += 'no Images folder there yet (is this the content root?)' }
        try {
            [void][IO.Directory]::CreateDirectory($status)
            $probe = [IO.Path]::Combine($status, ".write-test-$([guid]::NewGuid().ToString('N')).tmp")
            [IO.File]::WriteAllText($probe, 'test')
            [IO.File]::Delete($probe)
        } catch { return & $fail "Connected, but the account can't write to $status, so the Dashboard gets no progress: $($_.Exception.Message)" }
        $msg = "Connected$(if ($User) { " as $User" }). The Dashboard folder $status can be written."
        if ($notes) { $msg += " Note: $($notes -join '; ')." }
        [pscustomobject]@{ Ok = $true; Message = $msg }
    } catch { & $fail "Test failed: $($_.Exception.Message)" }
    finally { foreach ($r in $opened) { & $NetExe use $r /delete /y 2>&1 | Out-Null } }
}

#endregion

#region Message when a deploy ends

$script:WeeklyTaskPath = '\ImagingTool\'
$script:WeeklyTaskName = 'WeeklySummary'

function Get-WeeklySummaryAction {
    # The scheduled task's program and arguments: Send-WeeklySummary.ps1 for this content root, in a hidden window.
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$ContentRoot)
    [pscustomobject]@{
        Execute   = 'powershell.exe'
        Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" -ContentRoot `"$($ContentRoot.TrimEnd('\'))`""
    }
}

function Test-WeeklySummaryTask {
    # Is the weekly summary task there (for the Deploy Settings tick box)?
    try { [bool](Get-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -ErrorAction Stop) } catch { $false }
}

function Set-WeeklySummaryTask {
    <#
    .SYNOPSIS
        Creates (-Enable) or removes the scheduled task ImagingTool\WeeklySummary on this PC: Mondays at 8:00, as the
        signed-in user (who can read the share), run at the next sign-in when the PC was off or nobody was signed in.
    #>
    param([switch]$Enable, [string]$ScriptPath, [string]$ContentRoot)
    if (-not $Enable) {
        if (Test-WeeklySummaryTask) { Unregister-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -Confirm:$false -ErrorAction Stop }
        return
    }
    $a = Get-WeeklySummaryAction -ScriptPath $ScriptPath -ContentRoot $ContentRoot
    $action = New-ScheduledTaskAction -Execute $a.Execute -Argument $a.Arguments
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At ([datetime]::Today.AddHours(8))
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([timespan]::FromMinutes(10))
    $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited
    $null = Register-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -Action $action -Trigger $trigger -Settings $set -Principal $principal -Force -ErrorAction Stop
}

function ConvertTo-NotifySettings {
    <#
    .SYNOPSIS
        deploy-settings.json "notify" from the Deploy Settings page's boxes (Get-DeployNotifySettings in
        DeployStatus.psm1 reads it on the PCs). "server:587" in the mail server box gives the port. Problems: what
        stops it from saving, one short sentence each. Settings is $null when every box is empty.
    #>
    param([string]$Only, [string]$TeamsUrl, [string]$To, [string]$SmtpServer, [string]$From)
    $TeamsUrl = "$TeamsUrl".Trim(); $To = "$To".Trim(); $SmtpServer = "$SmtpServer".Trim(); $From = "$From".Trim()
    $problems = @()
    $port = 25
    if ($SmtpServer -match '^(?<h>[^:\s]+):(?<p>\d{1,5})$') { $SmtpServer = $Matches.h; $port = [int]$Matches.p }
    $addresses = @($To -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($TeamsUrl -and $TeamsUrl -notmatch '^https://\S+$') { $problems += 'The Teams webhook must be the https:// link Teams gave you.' }
    foreach ($a in @($addresses) + @($(if ($From) { $From }))) {
        if ($a -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { $problems += "$a is not a mail address." }
    }
    if ($addresses -and -not $SmtpServer) { $problems += 'Type the mail server that sends the mail.' }
    if ($SmtpServer -and -not $addresses) { $problems += 'Type who gets the mail (Mail to).' }
    if ($SmtpServer -and $SmtpServer -notmatch '^[A-Za-z0-9.-]+$') { $problems += "The mail server must be a name like smtp.boreal.local, not $SmtpServer." }
    $settings = $null
    if ($TeamsUrl -or $addresses -or $SmtpServer -or $From) {
        $settings = [pscustomobject][ordered]@{
            only = $(if ($Only -eq 'all') { 'all' } else { 'problems' })
            teamsWebhook = $TeamsUrl; to = ($addresses -join '; '); smtpServer = $SmtpServer; smtpPort = $port; from = $From
        }
    }
    [pscustomobject]@{ Settings = $settings; Problems = @($problems) }
}

#endregion
