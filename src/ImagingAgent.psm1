# The agent on every imaged PC, and what the console needs to talk to it. PowerShell 5.1 compatible.
#
# On the PC (ImagingAgent.ps1, a SYSTEM scheduled task ImagingTool\Agent that starts with Windows and keeps running):
#   - every 30 seconds by default it writes a check-in to <status folder>\Agents\<serial>.json on the deployment share: name,
#     serial, IP, model, image, deploy result, who is signed in, when it last checked in. As SYSTEM the share sees the
#     computer account, which already writes to the Status folder (Domain Computers, Modify) at first boot.
#   - every five seconds it looks for a job in <status folder>\Agents\Jobs\<serial>\job.json. A job only counts when the
#     console signed it (RSA, SHA-256) with its private key, it names this PC's serial, UUID and agent id, it has not
#     expired, and it never ran here before. Any domain PC can write in the Status folder, so the signature is what
#     makes a job the console's.
#   - a reimage job: it copies the network boot image the console put next to the job (that folder is readable by
#     this PC's computer account only: boot.wim holds the answer file key), checks its SHA-256 against the signed
#     job, and restarts into WinPE from its own disk (Invoke-LocalDiskBoot -Method Local). WinPE then takes
#     the usual Reimage\<serial>.json job on the share.
#
# On the console: the key pair (private in <content root>\config\secrets\agent-key.xml, never on a stick; public in
# config\agent-public-key.xml and in every boot.wim), reading the check-ins, and writing signed jobs.
#
# The share layout:
#   Status\Agents\<serial>.json               a PC's last check-in
#   Status\Agents\Jobs\<serial>\job.json      a signed job for that PC
#   Status\Agents\Jobs\<serial>\boot.wim      the network boot image for a reimage job (that PC's account only)

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'RemoteReimage.psm1')   # ConvertTo-SerialKey, Invoke-LocalDiskBoot
Import-Module (Join-Path $PSScriptRoot 'DeployStatus.psm1')     # Update-DeployAppResults, Update-DeployCheckResults, Update-LocalDeployResult
Import-Module (Join-Path $PSScriptRoot 'PostDeployChecks.psm1') # Start-PostDeployCheck (the checks run again daily)
Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')       # Test-UsableSerial, Join-ContentPath

$script:AgentDir = 'C:\ProgramData\ImagingTool\Agent'
# The files the agent runs from (copied into C:\ProgramData\ImagingTool\Agent, administrators and SYSTEM only).
$script:AgentFiles = @('ImagingAgent.ps1', 'ImagingAgent.psm1', 'RemoteReimage.psm1', 'JsonFile.psm1', 'AnswerFile.psm1', 'AppPack.psm1',
    'LibraryPack.psm1', 'ScriptLog.psm1', 'DeployStatus.psm1', 'PostDeployChecks.psm1')
# What a PC needs to install the agent by itself (Publish-AgentInstaller puts them in <share>\Agent).
$script:AgentInstallerFiles = @('Install-RemoteAgent.ps1', 'Install-Agent.cmd')
$script:KeyFile = 'config\secrets\agent-key.xml'
$script:PublicKeyFile = 'config\agent-public-key.xml'


#region Where things are

function Get-AgentFileNames { $script:AgentFiles }

function Restore-AgentFiles {
    # A failed or interrupted update leaves this journal until all the old files
    # are back. Repeating recovery is safe even after a second interruption.
    param([Parameter(Mandatory)][string]$Destination)
    $journal = [IO.Path]::Combine($Destination, 'update.pending.json')
    if (-not [IO.File]::Exists($journal)) { return $false }
    $pending = [IO.File]::ReadAllText($journal) | ConvertFrom-Json -ErrorAction Stop
    if (-not $pending.files) { throw 'The agent update journal is incomplete.' }
    foreach ($n in $pending.files) {
        if ($n -notmatch '^[\w.-]+\.ps(m)?1$') { throw "Unexpected file in agent update: $n" }
        $target = [IO.Path]::Combine($Destination, $n)
        if ($n -in $pending.added) { [IO.File]::Delete($target) }
        elseif ([IO.File]::Exists("$target.old")) {
            if ([IO.File]::Exists($target)) { [IO.File]::Replace("$target.old", $target, [NullString]::Value) }
            else { [IO.File]::Move("$target.old", $target) }
        }
        [IO.File]::Delete("$target.new")
    }
    [IO.File]::Delete($journal)
    $true
}

function Install-AgentFiles {
    # Stage every file, record which did not exist, then swap each file atomically.
    # In particular, the scheduled task must always have a runnable ImagingAgent.ps1.
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string[]]$Names)
    $journal = [IO.Path]::Combine($Destination, 'update.pending.json')
    if ([IO.File]::Exists($journal)) { throw 'Restart the agent to recover the interrupted update first.' }
    foreach ($n in $Names) {
        if ($n -notmatch '^[\w.-]+\.ps(m)?1$') { throw "Unexpected file in agent update: $n" }
    }
    $added = @()
    try {
        foreach ($n in $Names) {
            $target = [IO.Path]::Combine($Destination, $n)
            [IO.File]::Copy([IO.Path]::Combine($Source, $n), "$target.new", $true)
            if ([IO.File]::Exists("$target.old")) { [IO.File]::Delete("$target.old") }
            if (-not [IO.File]::Exists($target)) { $added += $n }
        }
        Save-JsonFile -Path $journal -Depth 6 -InputObject @{ files = $Names; added = $added } -ErrorAction Stop
        foreach ($n in $Names) {
            $target = [IO.Path]::Combine($Destination, $n)
            if ($n -in $added) { [IO.File]::Move("$target.new", $target) }
            else { [IO.File]::Replace("$target.new", $target, "$target.old") }
        }
        [IO.File]::Delete($journal)
    } catch {
        $failure = $_
        if (-not (Restore-AgentFiles -Destination $Destination)) {
            foreach ($n in $Names) { try { [IO.File]::Delete([IO.Path]::Combine($Destination, "$n.new")) } catch { } }
        }
        throw $failure
    }
    foreach ($n in $Names) { try { [IO.File]::Delete([IO.Path]::Combine($Destination, "$n.old")) } catch { } }
}

function Get-AgentFolder {
    # Where the PCs check in: <status folder>\Agents.
    param([Parameter(Mandatory)][string]$StatusFolder)
    Join-ContentPath $StatusFolder 'Agents'
}

function Get-AgentStatusFolder {
    <#
    .SYNOPSIS
        Deploy: the UNC status folder the agent on a newly deployed PC checks in to, or '' when there is none. The one
        WinPE reported to; else, for a USB deploy that could not reach the share, the share's Status folder from
        deploy-settings.json, which Windows reaches later as the computer account.
    #>
    param($StatusTarget, $Settings)
    if ($StatusTarget -and $StatusTarget.Unc) { return "$($StatusTarget.Unc)" }
    $share = if ($Settings -and $Settings.PSObject.Properties['share'] -and $Settings.share) { "$($Settings.share.path)".Trim().TrimEnd('\') } else { '' }
    # The shipped example (\\deploy-server\Deploy) points at no real server.
    if (-not $share -or $share -notlike '\\*' -or $share -match '^\\\\(deploy-server|server|yourserver)\\') { return '' }
    "$share\Status"
}

function Get-AgentJobFolder {
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Serial)
    Join-ContentPath (Get-AgentFolder $StatusFolder) "Jobs\$(ConvertTo-SerialKey $Serial)"
}

#endregion

#region Keys (console)

function New-AgentKeyPair {
    # RSA 3072: the console signs with the private key, every PC checks with the public one. XML, as .NET has it.
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 3072
    try {
        $rsa.PersistKeyInCsp = $false
        [pscustomobject]@{ Private = $rsa.ToXmlString($true); Public = $rsa.ToXmlString($false) }
    } finally { $rsa.Dispose() }
}

function Get-AgentSigningKey {
    <#
    .SYNOPSIS
        The console's private key (XML) from <content root>\config\secrets\agent-key.xml, or $null. -Create makes the
        pair the first time and writes the public key to config\agent-public-key.xml (it goes into every boot.wim
        and on the sticks; config\secrets never does).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [switch]$Create)
    $path = Join-ContentPath $ContentRoot $script:KeyFile
    $pub = Join-ContentPath $ContentRoot $script:PublicKeyFile
    if ([IO.File]::Exists($path)) {
        Protect-SecretFolder ([IO.Path]::GetDirectoryName($path))
        $key = [IO.File]::ReadAllText($path).Trim()
        # The public key file was deleted (or never copied), or belongs to another key pair (a config folder copied
        # from elsewhere): write it again from the private key, or every PC would trust a key no job is signed with.
        $want = ConvertTo-AgentPublicKey $key
        $have = if ([IO.File]::Exists($pub)) { [IO.File]::ReadAllText($pub).Trim() } else { '' }
        if ($have -ne $want) { [IO.File]::WriteAllText($pub, $want, [Text.Encoding]::ASCII) }
        return $key
    }
    if (-not $Create) { return $null }
    $pair = New-AgentKeyPair
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    Protect-SecretFolder ([IO.Path]::GetDirectoryName($path))   # before the private key goes in
    [IO.File]::WriteAllText($path, $pair.Private, [Text.Encoding]::ASCII)
    [IO.File]::WriteAllText($pub, $pair.Public, [Text.Encoding]::ASCII)
    $pair.Private
}

function ConvertTo-AgentPublicKey {
    param([Parameter(Mandatory)][string]$PrivateKey)
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
    try { $rsa.PersistKeyInCsp = $false; $rsa.FromXmlString($PrivateKey); $rsa.ToXmlString($false) } finally { $rsa.Dispose() }
}

function Get-AgentPublicKey {
    # The public key the PCs check jobs with: <content root>\config\agent-public-key.xml (made with the private key).
    param([Parameter(Mandatory)][string]$ContentRoot, [switch]$Create)
    $key = Get-AgentSigningKey -ContentRoot $ContentRoot -Create:$Create
    if (-not $key) { return $null }
    [IO.File]::ReadAllText((Join-ContentPath $ContentRoot $script:PublicKeyFile)).Trim()
}

function Get-AgentSha256([byte[]]$Bytes) {
    # SHA-256 through Windows' own provider: [SHA256]::Create() and SignData(..., 'SHA256') use SHA256Managed in
    # Windows PowerShell, which throws on a PC whose policy turns on FIPS mode (the job was then "not signed").
    $sha = New-Object Security.Cryptography.SHA256CryptoServiceProvider
    try { , $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
}

function Get-AgentKeyId {
    # A short name for a public key (first 12 hex of its SHA-256), for the logs: which console's key a PC trusts.
    param([Parameter(Mandatory)][string]$PublicKey)
    $hash = Get-AgentSha256 ([Text.Encoding]::UTF8.GetBytes($PublicKey.Trim()))
    (($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 12)
}

function Get-AgentKeyIds {
    # The ids of the console keys an agent trusts (agent.json publicKeys).
    param([string[]]$PublicKeys)
    @($PublicKeys | Where-Object { $_ } | ForEach-Object { Get-AgentKeyId $_ } | Select-Object -Unique)
}

function Test-AgentKeyMismatch {
    <#
    .SYNOPSIS
        Console: $true when a PC's agent does not trust this console's key (-KeyId, Get-AgentKeyId of the public key),
        so it refuses every job from it (reimage, update, apps). An agent reports the keys it trusts (keyIds); an older
        one that does not shows it by refusing a job as not signed. Reinstall agent puts this console's key on it.
    #>
    param($Agent, [string]$KeyId)
    if (-not $Agent -or -not $KeyId) { return $false }
    if ($Agent.PSObject.Properties['keyIds']) { return @(@($Agent.keyIds) | Where-Object { $_ } | ForEach-Object { "$_" }) -notcontains $KeyId }
    $job = if ($Agent.PSObject.Properties['job']) { $Agent.job } else { $null }
    [bool]($job -and "$($job.state)" -eq 'Refused' -and "$($job.message)" -match 'not signed by the console|another console key')
}

#endregion

#region Jobs

# The fields a signature covers, in this order. A job is signed as these lines (name=value), so nothing in it can be
# changed or added without breaking the signature.
$script:JobFields = @('version', 'id', 'action', 'serial', 'uuid', 'agentId', 'computerName', 'createdAt', 'expiresAt', 'bootWimSha256', 'delaySeconds', 'message', 'requestedBy')
# Fields added later: signed too, but only when the job has them, so a reimage job reads the same as before.
# payloadSha256: the agent files of an update job. startAt: a reimage scheduled for later; an agent from before it
# can't check the signature of such a job and refuses it, so the console only schedules on agents that report the
# 'startAt' feature.
$script:OptionalJobFields = @('payloadSha256', 'startAt')
# What this agent knows beyond the first version, in its check-in, so the console only asks for what it can do.
$script:AgentFeatures = @('startAt')

function Get-AgentJobText {
    param([Parameter(Mandatory)]$Job)
    $line = { param($n)
        $v = if ($Job.PSObject.Properties[$n]) { $Job.$n } else { '' }
        if ($v -is [datetime]) { $v = $v.ToUniversalTime().ToString('o') }
        "$n=$("$v" -replace "[`r`n]", ' ')"
    }
    $extra = @($script:OptionalJobFields | Where-Object { $Job.PSObject.Properties[$_] -and "$($Job.$_)" -ne '' })
    (@(@($script:JobFields) + $extra | ForEach-Object { & $line $_ })) -join "`n"
}

function Get-AgentPayloadHash {
    <#
    .SYNOPSIS
        One SHA-256 for every file under a folder (relative path and content), so the console can sign what it put
        next to a job and the PC can check it got exactly that.
    #>
    param([Parameter(Mandatory)][string]$Folder)
    $base = [IO.Path]::GetFullPath($Folder).TrimEnd('\', '/')
    $lines = foreach ($f in [IO.Directory]::GetFiles($base, '*', [IO.SearchOption]::AllDirectories)) {
        $rel = $f.Substring($base.Length + 1).Replace('/', '\').ToLowerInvariant()
        "$rel|$((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash)"
    }
    $text = (@($lines) | Sort-Object { $_ } -Culture ([Globalization.CultureInfo]::InvariantCulture)) -join "`n"
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))).Replace('-', '') } finally { $sha.Dispose() }
}

function Get-AgentCodeHash {
    <#
    .SYNOPSIS
        The agent's code version: one SHA-256 (first 12 hex digits) of its files (Get-AgentFileNames) in -Folder: the
        console's src folder, or C:\ProgramData\ImagingTool\Agent on a PC. '' when one of them is missing.
    #>
    param([Parameter(Mandatory)][string]$Folder)
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($f in $script:AgentFiles) {
        $p = Join-ContentPath $Folder $f
        if (-not [IO.File]::Exists($p)) { return '' }
        $lines.Add("$($f.ToLowerInvariant())|$((Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash)")
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))))).Replace('-', '').Substring(0, 12) } finally { $sha.Dispose() }
}

# RSA PKCS#1 v1.5 over the SHA-256 of Get-AgentJobText: the same signature SignData(..., 'SHA256') made before, so
# old consoles and old agents still agree with new ones. The hash comes from Get-AgentSha256 (FIPS-safe).
$script:Sha256Oid = '2.16.840.1.101.3.4.2.1'

function Set-AgentJobSignature {
    # Adds signature (base64 RSA SHA-256 over Get-AgentJobText) to the job.
    param([Parameter(Mandatory)]$Job, [Parameter(Mandatory)][string]$PrivateKey)
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString($PrivateKey)
        $sig = $rsa.SignHash((Get-AgentSha256 ([Text.Encoding]::UTF8.GetBytes((Get-AgentJobText $Job)))), $script:Sha256Oid)
    } finally { $rsa.Dispose() }
    $Job | Add-Member -NotePropertyName signature -NotePropertyValue ([Convert]::ToBase64String($sig)) -Force
    $Job
}

function Test-AgentJobSignature {
    # $true when one of -PublicKeys signed the job. -Problem gets why a check could not run (logged by the agent).
    param([Parameter(Mandatory)]$Job, [string[]]$PublicKeys, [ref]$Problem)
    if (-not $Job.PSObject.Properties['signature'] -or -not $Job.signature) { return $false }
    try { $sig = [Convert]::FromBase64String("$($Job.signature)") } catch { return $false }
    try { $hash = Get-AgentSha256 ([Text.Encoding]::UTF8.GetBytes((Get-AgentJobText $Job))) }
    catch { if ($Problem) { $Problem.Value = $_.Exception.Message }; return $false }
    foreach ($k in @($PublicKeys | Where-Object { $_ })) {
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        try {
            $rsa.PersistKeyInCsp = $false
            $rsa.FromXmlString($k)
            if ($rsa.VerifyHash($hash, $script:Sha256Oid, $sig)) { return $true }
        } catch { if ($Problem) { $Problem.Value = $_.Exception.Message } } finally { $rsa.Dispose() }
    }
    $false
}

function New-AgentJob {
    <#
    .SYNOPSIS
        Console: a signed job for one PC's agent, from its check-in (serial, UUID, agent id). For a reimage, -BootWim
        is copied next to the job and its SHA-256 goes into the signed job. The job's folder is made fresh and
        limited to administrators, the console's account and that PC's computer account (-SetFolderAccess; tests pass
        a stand-in), because boot.wim holds the answer file key.
    #>
    param(
        [Parameter(Mandatory)][string]$StatusFolder,
        [Parameter(Mandatory)][string]$PrivateKey,
        [Parameter(Mandatory)]$CheckIn,                  # the PC's check-in (Get-AgentCheckIns row or the raw record)
        [ValidateSet('reimage', 'update')][string]$Action = 'reimage',
        [string]$SourceDir,                              # update: the console's src folder (the agent's new files)
        [string]$BootWim,
        [string]$BootWimSha256,                          # when known already (several PCs, one image)
        [int]$DelaySeconds = 60,
        [string]$Message = 'IT is reinstalling Windows on this PC. Save your work: it restarts shortly.',
        [string]$RequestId = [guid]::NewGuid().ToString('N'),
        [int]$ExpiresMinutes = 60,
        # A reimage at a later time: the agent keeps the job (state Scheduled) until then. It expires ExpiresMinutes after it.
        [Nullable[datetime]]$StartAt,
        [datetime]$Now = (Get-Date),
        [scriptblock]$SetFolderAccess = { param($Folder, $Account, $CheckIn) Set-AgentJobFolderAccess -Folder $Folder -Account (Resolve-AgentJobAccount -CheckIn $CheckIn) }
    )
    $serial = "$($CheckIn.serial)"
    if (-not $CheckIn.agentId) { throw "The agent on $($CheckIn.computerName) has no id: it can't take jobs." }
    $target = Get-AgentJobFolder -StatusFolder $StatusFolder -Serial $serial
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
    # Build and sign a complete, private payload before publishing the folder.
    $dir = "$target.$([guid]::NewGuid().ToString('N')).new"
    New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null
    try {
        $account = if ($CheckIn.PSObject.Properties['accountSid'] -and $CheckIn.accountSid) { "*$($CheckIn.accountSid)" } else { "$($CheckIn.account)" }
        & $SetFolderAccess $dir $account $CheckIn
        if (@([IO.Directory]::GetFileSystemEntries($dir)).Count) { throw "Something wrote into $dir while it was made. Aborted." }
        $hash = ''
        $payload = ''
        if ($Action -eq 'reimage') {
            if (-not $BootWim -or -not [IO.File]::Exists($BootWim)) { throw "No network boot image at $BootWim." }
            $hash = if ($BootWimSha256) { $BootWimSha256 } else { (Get-FileHash -LiteralPath $BootWim -Algorithm SHA256).Hash }
            [IO.File]::Copy($BootWim, (Join-ContentPath $dir 'boot.wim'), $true)
        } elseif ($Action -eq 'update') {
            # The agent's files go next to the job, and one hash of them all into the signed job.
            if (-not $SourceDir) { throw 'No folder with the agent files.' }
            $agentDir = Join-ContentPath $dir 'Agent'
            [void][IO.Directory]::CreateDirectory($agentDir)
            foreach ($f in $script:AgentFiles) { [IO.File]::Copy((Join-ContentPath $SourceDir $f), (Join-ContentPath $agentDir $f), $true) }
            $payload = Get-AgentPayloadHash $agentDir
        }
        $job = [pscustomobject][ordered]@{
            version       = 1
            id            = $RequestId
            action        = $Action
            serial        = $serial.Trim()
            uuid          = "$($CheckIn.uuid)".Trim()
            agentId       = "$($CheckIn.agentId)"
            computerName  = "$($CheckIn.computerName)".ToUpperInvariant()
            createdAt     = $Now.ToUniversalTime().ToString('o')
            expiresAt     = $Now.ToUniversalTime().AddMinutes($ExpiresMinutes).ToString('o')
            bootWimSha256 = "$hash".ToUpperInvariant()
            delaySeconds  = $DelaySeconds
            message       = $Message
            requestedBy   = "$env:USERDOMAIN\$env:USERNAME".Trim('\')
        }
        if ($Action -eq 'update') { $job | Add-Member -NotePropertyName payloadSha256 -NotePropertyValue $payload }
        if ($StartAt -and $Action -eq 'reimage' -and ([datetime]$StartAt) -gt $Now) {
            $at = ([datetime]$StartAt).ToUniversalTime()
            $job | Add-Member -NotePropertyName startAt -NotePropertyValue $at.ToString('o')
            $job.expiresAt = $at.AddMinutes($ExpiresMinutes).ToString('o')
        }
        $job = Set-AgentJobSignature -Job $job -PrivateKey $PrivateKey
        # Which console key signed it (outside the signature, only for the PC's refusal message).
        $job | Add-Member -NotePropertyName keyId -NotePropertyValue (Get-AgentKeyId (ConvertTo-AgentPublicKey $PrivateKey)) -Force
        Save-JsonFile -Path (Join-ContentPath $dir 'job.json') -InputObject $job
        $guard = Open-GuardFile "$target.guard"
        try {
            if ([IO.File]::Exists((Join-ContentPath $target 'job.json'))) {
                throw "Another job is pending or running for $serial."
            }
            if ([IO.Directory]::Exists($target)) { [IO.Directory]::Delete($target, $true) }
            [IO.Directory]::Move($dir, $target)
        } finally { $guard.Dispose() }
        $job
    } catch {
        try { [IO.Directory]::Delete($dir, $true) } catch { }
        throw
    }
}

function Copy-AgentFolder {
    # A folder and everything in it (.NET: the share is a UNC path).
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)
    $base = [IO.Path]::GetFullPath($Source).TrimEnd('\', '/')
    [void][IO.Directory]::CreateDirectory($Destination)
    foreach ($d in [IO.Directory]::GetDirectories($base, '*', [IO.SearchOption]::AllDirectories)) {
        [void][IO.Directory]::CreateDirectory((Join-ContentPath $Destination $d.Substring($base.Length + 1)))
    }
    foreach ($f in [IO.Directory]::GetFiles($base, '*', [IO.SearchOption]::AllDirectories)) {
        [IO.File]::Copy($f, (Join-ContentPath $Destination $f.Substring($base.Length + 1)), $true)
    }
}

function Resolve-AgentJobAccount {
    <#
    .SYNOPSIS
        The computer account (*SID) a PC's job folder is opened to, looked up by the console in the domain from the
        check-in's computer name. Every domain PC can write in Status, so a check-in's own account and SID are not
        trusted: a forged check-in could name another PC's account, which could then read the boot.wim (and its
        answer file key) put there for this PC. Throws when the name is not a computer account of the domain, or
        when the check-in reports another SID for it. -Translate: tests pass their own lookup (account -> SID).
    #>
    param([Parameter(Mandatory)]$CheckIn,
        [scriptblock]$Translate = { param($Account) ([Security.Principal.NTAccount]$Account).Translate([Security.Principal.SecurityIdentifier]).Value })
    $name = "$($CheckIn.computerName)".Trim()
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$') { throw "The check-in's computer name '$name' is not a computer name: no job folder made." }
    # The domain: the check-in's own DOMAIN\NAME$ when it names this computer, else the console's.
    $domain = $env:USERDOMAIN
    if ("$($CheckIn.account)" -match '^([^\\]+)\\([^\\]+)\$$' -and $Matches[2] -eq $name) { $domain = $Matches[1] }
    $account = "$domain\$name`$"
    $sid = try { & $Translate $account } catch { $null }
    if (-not $sid) { throw "No computer account $account found in the domain: no job folder made for $name." }
    $reported = if ($CheckIn.PSObject.Properties['accountSid']) { "$($CheckIn.accountSid)".Trim() } else { '' }
    if ($reported -and $reported -ne $sid) {
        throw "The check-in of $name reports account SID $reported, but the domain's $account is ${sid}: not used (another PC may have written its check-in)."
    }
    "*$sid"
}

function Set-AgentJobFolderAccess {
    # Administrators, SYSTEM and the console's own account full control, the PC's computer account modify (it
    # deletes the job and boot.wim once taken), nothing inherited: the other domain PCs that write in Status get
    # nothing. Account: *SID or DOMAIN\PC$.
    param([Parameter(Mandatory)][string]$Folder, [string]$Account)
    if (-not $Account) { throw 'The PC did not report its computer account: its job folder could not be limited to it.' }
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $out = & icacls.exe $Folder /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' "*${me}:(OI)(CI)F" "${Account}:(OI)(CI)M" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not limit $Folder to $Account (icacls exit $LASTEXITCODE): $(@($out) -join ' ')" }
}

function Get-AgentJob {
    # The job waiting for this PC, or $null. .NET calls: the share is a UNC path.
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Serial)
    if (-not (Test-UsableSerial $Serial)) { return $null }
    $path = Join-ContentPath (Get-AgentJobFolder -StatusFolder $StatusFolder -Serial $Serial) 'job.json'
    if (-not [IO.File]::Exists($path)) { return $null }
    $text = [IO.File]::ReadAllText($path)
    try { $text | ConvertFrom-Json } catch { [pscustomobject]@{ id = ''; unreadable = $_.Exception.Message } }
}

function Remove-AgentJob {
    # A running agent keeps job.json visible until its final boot or update decision.
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Serial,
          [switch]$JobFileOnly, [string]$RequestId)
    $dir = Get-AgentJobFolder -StatusFolder $StatusFolder -Serial $Serial
    if (-not [IO.Directory]::Exists($dir)) { return }
    $guard = Open-GuardFile "$dir.guard"
    try {
        $current = Get-AgentJob -StatusFolder $StatusFolder -Serial $Serial
        if ($current -and $current.serial -and $current.serial -ne $Serial.Trim()) { return }
        if ($RequestId -and $current.id -ne $RequestId) { return }
        if ($JobFileOnly) { [IO.File]::Delete((Join-ContentPath $dir 'job.json')) }
        elseif ([IO.Directory]::Exists($dir)) {
            # Revoke authorization before attempting payload cleanup (a copy may still be open).
            [IO.File]::Delete((Join-ContentPath $dir 'job.json'))
            try { [IO.Directory]::Delete($dir, $true) } catch { Write-Warning "Payload still in use for $Serial." }
        }
    } finally { $guard.Dispose() }
}

function Test-AgentJob {
    <#
    .SYNOPSIS
        PC: why a job must not run here, or $null when it may. Identity: this PC's serial, uuid and agentId. DoneIds:
        the jobs that ran here already. ClockSkewMinutes: how far this PC's clock may be from the console's.
    #>
    param(
        [Parameter(Mandatory)]$Job,
        [string[]]$PublicKeys,
        [Parameter(Mandatory)]$Identity,
        [string[]]$DoneIds = @(),
        [datetime]$Now = (Get-Date),
        [int]$ClockSkewMinutes = 10
    )
    if ($Job.PSObject.Properties['unreadable']) { return "the job file can't be read ($($Job.unreadable))" }
    if (-not @($PublicKeys | Where-Object { $_ })) { return 'this PC has no console key, so it takes no jobs' }
    $problem = ''
    if (-not (Test-AgentJobSignature -Job $Job -PublicKeys $PublicKeys -Problem ([ref]$problem))) {
        # TES: the PC trusted another console key (agent put there by another console or content root).
        $mine = @(Get-AgentKeyIds $PublicKeys)
        $by = if ($Job.PSObject.Properties['keyId'] -and $Job.keyId) { "$($Job.keyId)" } else { '' }
        if ($by -and $mine -notcontains $by) { return "it is signed with another console key ($by, this PC trusts $($mine -join ', ')): click Reinstall agent on it" }
        return "it is not signed by the console (this PC trusts key $($mine -join ', ')$(if ($problem) { "; check failed: $problem" }))"
    }
    if ("$($Job.version)" -ne '1') { return "job version $($Job.version) is not known to this agent" }
    if ($Job.action -notin 'reimage', 'update') { return "action '$($Job.action)' is not known to this agent" }
    if ("$($Job.serial)".Trim().ToUpperInvariant() -ne "$($Identity.serial)".Trim().ToUpperInvariant()) { return "it is for serial $($Job.serial)" }
    if ($Job.uuid -and $Identity.uuid -and "$($Job.uuid)".Trim() -ne "$($Identity.uuid)".Trim()) { return "it is for UUID $($Job.uuid)" }
    # The agent id is new after each deploy, so a job signed for this PC before it was reimaged never runs again.
    if ("$($Job.agentId)" -ne "$($Identity.agentId)") { return 'it was made for an earlier install of this PC' }
    if (@($DoneIds) -contains "$($Job.id)") { return 'it ran here already' }
    $created = ConvertFrom-IsoTime $Job.createdAt
    $expires = ConvertFrom-IsoTime $Job.expiresAt
    if (-not $created -or -not $expires) { return 'its times can''t be read' }
    $utc = $Now.ToUniversalTime()
    if ($expires.ToUniversalTime() -lt $utc.AddMinutes(-$ClockSkewMinutes)) { return "it expired at $($expires.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))" }
    if ($created.ToUniversalTime() -gt $utc.AddMinutes($ClockSkewMinutes)) { return 'it was made in the future (is this PC''s clock right?)' }
    if ($Job.action -eq 'reimage' -and "$($Job.bootWimSha256)" -notmatch '^[0-9A-Fa-f]{64}$') { return 'it has no boot image checksum' }
    if ($Job.PSObject.Properties['startAt'] -and "$($Job.startAt)" -and -not (ConvertFrom-IsoTime $Job.startAt)) { return 'its start time can''t be read' }
    if ($Job.action -eq 'update' -and "$(if ($Job.PSObject.Properties['payloadSha256']) { $Job.payloadSha256 })" -notmatch '^[0-9A-Fa-f]{64}$') { return 'it has no checksum for the agent files' }
    $null
}

function Get-AgentJobStartTime {
    # PC: when a scheduled job starts (local time), while that is still to come; $null when it runs now.
    param([Parameter(Mandatory)]$Job, [datetime]$Now = (Get-Date))
    if (-not $Job.PSObject.Properties['startAt'] -or -not "$($Job.startAt)") { return $null }
    $at = ConvertFrom-IsoTime $Job.startAt
    if ($at -and $at.ToUniversalTime() -gt $Now.ToUniversalTime()) { return $at.ToLocalTime() }
    $null
}

function Test-AgentFeature {
    # Console: does this agent (its check-in) know -Feature (such as 'startAt')?
    param($Agent, [Parameter(Mandatory)][string]$Feature)
    [bool]($Agent -and $Agent.PSObject.Properties['features'] -and @($Agent.features) -contains $Feature)
}

function Save-AgentCheckResults {
    # Commit to the Dashboard first. If the share is unavailable the old local
    # result remains eligible for the next daily check.
    param([string]$StatusFolder, [string]$Serial, [object[]]$Results, [datetime]$Now, [string]$DataPath, [string]$ResultPath)
    if ($StatusFolder -and $Serial) {
        $current = Read-LocalDeployResult -Path $DataPath
        $id = if ($current.status.id) { $current.status.id } else { Get-StatusId -Serial $Serial }
        $null = Update-DeployCheckResults -Deploy $current.deploy -StatusFolder $StatusFolder -Id $id -Results $Results -By 'the agent' -Now $Now `
            -CheckWarning { param($all) ConvertTo-CheckWarning (Get-PostDeployCheckSummary -Results @($all)) }
    }
    $null = Update-LocalDeployResult -Results $Results -DataPath $DataPath -ResultPath $ResultPath
}

function Sync-AgentFirstBootReport {
    <#
    .SYNOPSIS
        PC: sends first boot's result to this PC's Dashboard row when first boot could not. A PC that has just joined
        the domain often can't write to the share until it restarts ("Status folder ...
        unreachable; not reporting"), so first boot finished but the row stayed on 'Waiting for first boot in
        Windows'. While the row is still Running and deploy-result.json says first boot finished after the row
        started, the row gets first boot's checks, warnings and finish time, and its live log gets Deploy.log and
        FirstBoot.log. Returns 'Sent', 'Done' (nothing to send) or 'NoRow'; throws when the share can't be read.
    #>
    param(
        [string]$ToolDir = "$env:ProgramData\ImagingTool",
        [Parameter(Mandatory)][string]$StatusFolder,
        [Parameter(Mandatory)][string]$Serial,
        [string[]]$LogPath = @("$env:WINDIR\Temp\Deploy.log", "$env:WINDIR\Temp\FirstBoot.log"),
        [datetime]$Now = (Get-Date)
    )
    $data = Read-LocalDeployResult -Path ([IO.Path]::Combine($ToolDir, 'deploy-result.json'))
    $deploy = if ($data -and $data.PSObject.Properties['deploy']) { $data.deploy }
    $finished = if ($deploy -and $deploy.PSObject.Properties['finished']) { ConvertFrom-IsoTime $deploy.finished }
    if (-not $finished) { return 'Done' }
    $status = if ($data.PSObject.Properties['status'] -and $data.status) { $data.status }
    $folder = if ($status -and $status.folder) { "$($status.folder)" } else { $StatusFolder }
    $id = if ($status -and $status.id) { "$($status.id)" } else { Get-StatusId -Serial $Serial }
    # The row: Status\<id>.log (an older stick's <id>.json is read too).
    try { $r = (Read-DeployStatusRecord -Folder $folder -Id $id).Record }
    catch [IO.FileNotFoundException] {
        if (-not [IO.Directory]::Exists($folder)) { throw "$folder can't be reached" }
        return 'NoRow'
    }
    catch [IO.DirectoryNotFoundException] { throw "$folder can't be reached" }
    if ("$($r.state)" -ne 'Running') { return 'Done' }
    # A row started after first boot finished is a new deploy of this PC: not this result.
    $started = if ($r.PSObject.Properties['started']) { ConvertFrom-IsoTime $r.started }
    $expected = ConvertFrom-IsoTime $deploy.started
    if ($expected -and $started) {
        if ($started.ToUniversalTime() -ne $expected.ToUniversalTime()) { return 'Done' }
    } elseif ($started -and $started.ToUniversalTime() -gt $finished.ToUniversalTime()) { return 'Done' }

    $checks = @(@(if ($data.PSObject.Properties['checks']) { $data.checks }) | Where-Object { $_ })
    $summary = Get-PostDeployCheckSummary -Results $checks
    # The warnings first boot would have added: each failed app and task, then the checks' one line.
    $warnings = @(@(if ($r.PSObject.Properties['warnings']) { @($r.warnings) }) | Where-Object { $_ -and "$_" -notlike 'Post-deploy checks:*' })
    foreach ($a in @(if ($data.PSObject.Properties['appResults']) { @($data.appResults) })) { if ($a -and -not $a.ok) { $warnings += "$($a.name) failed ($($a.status))" } }
    foreach ($t in @(if ($data.PSObject.Properties['taskResults']) { @($data.taskResults) })) { if ($t -and -not $t.ok) { $warnings += "Task $($t.name) failed ($($t.status))" } }
    $w = ConvertTo-CheckWarning $summary
    if ($w) { $warnings += $w }
    $warnings = @($warnings | Select-Object -Unique)
    $set = { param($n, $v) $r | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
    & $set 'phase' 'FirstBoot'
    & $set 'step' 'Deployment complete'
    & $set 'percent' 100
    if ($deploy.PSObject.Properties['computerName'] -and $deploy.computerName) { & $set 'computerName' "$($deploy.computerName)" }
    if ($checks) {
        & $set 'checks' $checks
        & $set 'checkResult' $summary.Result
        & $set 'checkSummary' $summary.Text
        & $set 'checked' $finished.ToString('o')
    }
    & $set 'warnings' @($warnings)
    & $set 'state' $(if ($warnings) { 'Warning' } else { 'Succeeded' })
    & $set 'finished' $finished.ToString('o')
    & $set 'updated' $Now.ToString('o')
    $text = @(foreach ($l in $LogPath) { try { if ([IO.File]::Exists($l)) { [IO.File]::ReadAllText($l) } } catch { } })
    $text += '{0:yyyy-MM-dd HH:mm:ss} [INFO] Agent: first boot could not reach the share; its result was sent by the agent' -f $Now
    $null = Save-DeployStatusFile -Folder $folder -Id $id -Record $r -Log (($text -join "`r`n") + "`r`n") -NoBom
    'Sent'
}

function Get-AgentRecheckHours {
    # Hours until the agent runs the post-deploy checks again: 1 while BitLocker has not passed (a FIRSTLOGON task
    # or Windows turns it on, and encryption ends, within hours, not a day later), else 24. Hourly only for the first
    # day after the deploy: on a PC where BitLocker can't pass (no TPM), not every hour for ever.
    param([string]$ToolDir = "$env:ProgramData\ImagingTool", [datetime]$Now = (Get-Date))
    $data = Read-LocalDeployResult -Path ([IO.Path]::Combine($ToolDir, 'deploy-result.json'))
    $checks = @(if ($data -and $data.PSObject.Properties['checks']) { @($data.checks) | Where-Object { $_ } })
    if (-not @($checks | Where-Object { "$($_.name)" -eq 'BitLocker' -and "$($_.result)" -ne 'Passed' }).Count) { return 24 }
    $started = try { [datetime]::Parse("$($data.deploy.started)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) } catch { $null }
    if ($started -and ($Now.ToUniversalTime() - $started.ToUniversalTime()).TotalHours -lt 24) { 1 } else { 24 }
}

function Sync-AgentDeployChecks {
    <#
    .SYNOPSIS
        PC: once a day, while a check in the deploy result did not pass, runs every post-deploy check again (instead
        of running Test-Deployment.ps1 by hand). A driver added later, a domain join fixed, an app installed by hand
        or BitLocker turned on by a FIRSTLOGON task then shows on the Dashboard without anyone on the PC. Only checks whose result
        changed are written: deploy-result.json, C:\Windows\Temp\DeployResult.txt and this PC's Dashboard row.
        Returns those checks (empty when nothing changed or nothing is left to check). -Run: Start-PostDeployCheck's
        answer, read from the PC when not given (tests give it).
    #>
    param(
        [string]$ToolDir = "$env:ProgramData\ImagingTool",
        [string]$ResultPath = "$env:WINDIR\Temp\DeployResult.txt",
        [string]$StatusFolder,
        [string]$Serial,
        $Run,
        [datetime]$Now = (Get-Date)
    )
    $dataPath = [IO.Path]::Combine($ToolDir, 'deploy-result.json')
    $data = Read-LocalDeployResult -Path $dataPath
    if ($data.pendingAppResults -and $StatusFolder) {
        $id = if ($data.status.id) { $data.status.id } else { Get-StatusId -Serial $Serial }
        $sent = Update-DeployAppResults -StatusFolder $StatusFolder -Id $id -Results @($data.pendingAppResults) -By 'the agent' -Deploy $data.deploy
        if ($sent) { Save-LocalDeployResult -Path $dataPath -Fields @{ pendingAppResults = @() } }
    }
    if (-not $data -or -not $data.PSObject.Properties['plan'] -or -not $data.plan) { return @() }
    $old = @(if ($data.PSObject.Properties['checks']) { @($data.checks) | Where-Object { $_ } })
    # Results only first boot writes (the recovery key backup, the local Administrator, the restart limit, its task
    # runs) come out the same from every run here: alone, they kept the agent running every check once a day for ever.
    $firstBootOnly = { param($c) "$($c.name)" -in 'BitLocker backup', 'Enable local Administrator', 'First boot' -or "$($c.name)" -like 'Task: *' }
    if (-not @($old | Where-Object { "$($_.result)" -in 'Failed', 'Warning' -and -not (& $firstBootOnly $_) })) { return @() }
    if (-not $PSBoundParameters.ContainsKey('Run')) {
        $Run = Start-PostDeployCheck -Plan $data.plan -AppResults @(if ($data.PSObject.Properties['appResults']) { $data.appResults }) `
            -TaskResults @(if ($data.PSObject.Properties['taskResults']) { $data.taskResults })
    }
    $changed = @(foreach ($r in @($Run.Results | Where-Object { $_ })) {
        $was = @($old | Where-Object { "$($_.name)" -eq "$($r.name)" }) | Select-Object -First 1
        if (-not $was -or "$($was.result)" -ne "$($r.result)") { $r }
    })
    if ($Run.Results -and @($old | Where-Object { $_.name -eq 'Deployment verification' -and $_.result -eq 'Failed' })) {
        $changed += [pscustomobject]@{ name = 'Deployment verification'; result = 'Passed'; detail = 'Checks completed on retry' }
    }
    if (-not $changed) { return @() }
    Save-AgentCheckResults -StatusFolder $StatusFolder -Serial $Serial -Results $changed -Now $Now -DataPath $dataPath -ResultPath $ResultPath
    $changed
}

#endregion

#region Check-ins

function New-AgentCheckIn {
    <#
    .SYNOPSIS
        The record a PC writes to Status\Agents\<serial>.json. Identity: serial, uuid, maker, model, firmware.
        Network: ipAddresses, macAddress. Deploy: from agent.json (answer file, image, tool version, deployed).
        Job: the last job's { id, state, message, at }.
    #>
    param(
        [Parameter(Mandatory)]$Identity,
        $Network,
        $Deploy,
        [Parameter(Mandatory)][string]$AgentId,
        [string]$AgentVersion,
        [string]$AgentCode,
        [string[]]$KeyIds,
        [string]$InstallId,
        [int]$CheckInSeconds = 30,
        [string]$ComputerName = $env:COMPUTERNAME,
        [string]$Account,
        [string]$AccountSid,
        [string]$OU,
        [string]$Os,
        [string]$UserSignedIn,
        [Nullable[datetime]]$BootTime,
        [Nullable[int64]]$FreeC,
        [string]$Result,
        $Job,
        [datetime]$Now = (Get-Date)
    )
    $get = { param($o, $n) if ($o -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $ips = @(& $get $Network 'ipAddresses' | Where-Object { $_ })
    [pscustomobject][ordered]@{
        computerName   = "$ComputerName".ToUpperInvariant()
        serial         = "$($Identity.serial)".Trim()
        uuid           = "$($Identity.uuid)".Trim()
        maker          = "$(& $get $Identity 'maker')"
        model          = "$(& $get $Identity 'model')"
        firmware       = "$(& $get $Identity 'firmware')"
        account        = $Account
        accountSid     = $AccountSid
        # The OU the PC's computer account is in (Get-AgentComputerOU): a reimage joins it back there.
        ou             = $OU
        ipAddress      = $(if ($ips) { "$($ips[0])" } else { '' })
        ipAddresses    = @($ips)
        macAddress     = "$(& $get $Network 'macAddress')"
        wired          = $(& $get $Network 'wired')
        os             = $Os
        userSignedIn   = $UserSignedIn
        # A [Nullable[datetime]] parameter holds a plain date in PowerShell (no .Value): that gave
        # "cannot call a method on a null-valued expression" at every start.
        bootTime       = $(if ($BootTime) { ([datetime]$BootTime).ToString('o') } else { '' })
        freeC          = $FreeC
        answerFile     = "$(& $get $Deploy 'answerFile')"
        image          = "$(& $get $Deploy 'image')"
        toolVersion    = "$(& $get $Deploy 'toolVersion')"
        deployedAt     = "$(& $get $Deploy 'deployedAt')"
        result         = $Result
        agentId        = $AgentId
        agentVersion   = $AgentVersion
        agentCode      = $AgentCode
        # The console keys it takes jobs from (Get-AgentKeyId): the console sees a PC that would refuse its jobs.
        keyIds         = @($KeyIds | Where-Object { $_ })
        installId      = $InstallId
        checkInSeconds = $CheckInSeconds
        lastSeen       = $Now.ToUniversalTime().ToString('o')
        job            = $Job
        features       = @($script:AgentFeatures)
    }
}

function Save-AgentCheckIn {
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)]$Record)
    $dir = Get-AgentFolder $StatusFolder
    [void][IO.Directory]::CreateDirectory($dir)
    Save-JsonFile -Path (Join-ContentPath $dir "$(ConvertTo-SerialKey $Record.serial).json") -InputObject $Record -Depth 4
}

function ConvertTo-ComputerOU {
    # CN=PC01,OU=Laptops,DC=corp,DC=local -> OU=Laptops,DC=corp,DC=local (the OU the computer account is in); '' when
    # the parent is not an OU (the default Computers container) or the name is empty.
    param([AllowEmptyString()][string]$DistinguishedName)
    $parts = @([regex]::Split("$DistinguishedName", '(?<!\\),') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($parts.Count -lt 2) { return '' }
    $parent = ($parts[1..($parts.Count - 1)]) -join ','
    if ($parent -match '(?i)^OU=') { $parent } else { '' }
}

function Get-AgentComputerOU {
    # On the PC: its computer account's OU, from what Group Policy last read (no directory query); '' outside a domain.
    try {
        $dn = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine' -Name 'Distinguished-Name' -ErrorAction Stop).'Distinguished-Name'
        ConvertTo-ComputerOU "$dn"
    } catch { '' }
}

function Get-AgentCheckIns {
    <#
    .SYNOPSIS
        Console: every PC's last check-in, with LastSeen (local time), Online (checked in within 3 check-in intervals,
        plus 30 s for a slow share: about 2 minutes at the 30-second default)
        and LastSeenText. One per computer name: the newest when a PC got a new serial (board swap).
        -Cache (a hashtable the caller keeps): a file whose size and time did not change since the last call is not
        read again, so a console with hundreds of agents only reads the few that checked in.
    #>
    param([Parameter(Mandatory)][string]$StatusFolder, [datetime]$Now = (Get-Date), [hashtable]$Cache)
    $dir = Get-AgentFolder $StatusFolder
    # Temporary files check-ins left when a PC slept or lost the share mid-write (at most once an hour).
    [void](Remove-StaleTempFiles -Folder $dir -Now $Now)
    $rows = @(foreach ($entry in Get-JsonFileSnapshot -Folder $dir -Cache $Cache) {
        $r = $entry.Record.PSObject.Copy()
        if (-not $r) { continue }
        if (-not $r.serial -or -not $r.lastSeen) { continue }
        $seen = ConvertFrom-IsoTime $r.lastSeen
        if (-not $seen) { continue }
        $seen = $seen.ToLocalTime()
        $received = $entry.File.LastWriteTimeUtc.ToLocalTime()
        # Prefer receipt time for either direction of client clock skew.
        if ($received -le $Now.AddSeconds(30)) { $seen = $received }
        elseif ($seen -gt $Now) { continue }
        if ($seen -gt $Now.AddSeconds(30)) { continue }
        # A check-in with a missing or broken interval is skipped, so it can't hide every other PC's row.
        $interval = 0
        if (-not [int]::TryParse("$($r.checkInSeconds)", [ref]$interval)) { continue }
        $every = [Math]::Max(10, $interval)
        # Update only the copied record. Avoid a separate cmdlet pipeline for
        # every display field on every computer at each three-second poll.
        $props = $r.PSObject.Properties
        $props.Add([Management.Automation.PSNoteProperty]::new('LastSeen', $seen))
        $props.Add([Management.Automation.PSNoteProperty]::new('ReceivedAt', $entry.File.LastWriteTimeUtc))
        $props.Add([Management.Automation.PSNoteProperty]::new('CheckInSeconds', $every))
        $props.Add([Management.Automation.PSNoteProperty]::new('Online', (($Now - $seen).TotalSeconds -le (3 * $every + 30))))
        $props.Add([Management.Automation.PSNoteProperty]::new('LastSeenText', (Format-AgentLastSeen -LastSeen $seen -Now $Now)))
        $r
    })
    $names = @{}
    foreach ($r in @($rows | Sort-Object LastSeen, ReceivedAt -Descending)) {
        $n = "$($r.computerName)".Trim().ToUpperInvariant()
        if ($names.ContainsKey($n)) {
            if ($r.Online -and $names[$n].Online -and $r.serial -ne $names[$n].serial) {
                $names[$n].AmbiguousName = $true
            }
            continue
        }
        $r.PSObject.Properties.Add([Management.Automation.PSNoteProperty]::new('AmbiguousName', $false))
        $names[$n] = $r
    }
    $names.Values | Sort-Object LastSeen -Descending
}

function Test-AgentCopyTimeout {
    # A repeated poll of the same check-in never buys more time. Even a live copy has a deadline.
    param([datetime]$QueuedAt, [datetime]$ReceivedAt, [int]$IdleMinutes, [int]$TimeoutMinutes, [datetime]$Now = (Get-Date))
    $received = $ReceivedAt.ToLocalTime()
    if ($received -lt $QueuedAt -or $received -gt $Now) { $received = $QueuedAt }
    $Now -ge $received.AddMinutes($IdleMinutes) -or $Now -ge $QueuedAt.AddMinutes($TimeoutMinutes)
}

function Get-AgentCheckInIndex {
    param([object[]]$CheckIns)
    $byName = @{}
    $bySerial = @{}
    foreach ($row in $CheckIns) {
        $name = "$($row.computerName)".Trim()
        $serial = "$($row.serial)".Trim()
        if ($name -and -not $byName.ContainsKey($name)) { $byName[$name] = $row }
        if ($serial -and -not $bySerial.ContainsKey($serial)) { $bySerial[$serial] = $row }
    }
    [pscustomobject]@{ ByName = $byName; BySerial = $bySerial }
}

function Find-AgentCheckIn {
    # A computer's check-in by name (or by serial), or $null.
    param([object[]]$CheckIns, [string]$ComputerName, [string]$Serial, $Index)
    if (-not $Index) { $Index = Get-AgentCheckInIndex -CheckIns $CheckIns }
    if ($Serial -and $Index.BySerial.ContainsKey($Serial.Trim())) { return $Index.BySerial[$Serial.Trim()] }
    if ($ComputerName) { return $Index.ByName[$ComputerName.Trim()] }
}

function Test-AgentInstallCheckIn {
    # A report must come from this installation attempt as well as carry the current console key.
    param($Agent, [Parameter(Mandatory)][datetime]$Since, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$KeyIds,
          [Parameter(Mandatory)][string]$InstallId, [datetime]$ReceivedAt)
    if (-not $Agent -or -not $Agent.agentId -or $Agent.installId -ne $InstallId -or -not $KeyIds.Count) { return $false }
    # Keep the clock tolerance for the installed PC and file server. The unique installation ID rules out older attempts.
    $earliest = $Since.ToUniversalTime().AddMinutes(-1)
    if ($PSBoundParameters.ContainsKey('ReceivedAt') -and $ReceivedAt.ToUniversalTime() -lt $earliest) { return $false }
    $seen = ConvertFrom-IsoTime $Agent.lastSeen
    if (-not $seen -or $seen.ToUniversalTime() -lt $earliest) { return $false }
    foreach ($key in $KeyIds) { if ($key -notin @($Agent.keyIds)) { return $false } }
    $true
}

function Get-LocalAgentCheckIn {
    # Local installation can confirm a published check-in even if the operator cannot read the status share.
    $state = Read-JsonFile -Path (Join-ContentPath $script:AgentDir 'state.json')
    if ($state) { $state.lastCheckIn }
}

function Format-AgentLastSeen {
    # 'Just now', '7 min ago', '3 h ago', 'Yesterday 14:05', '2026-11-20 09:12'.
    param([Parameter(Mandatory)][datetime]$LastSeen, [datetime]$Now = (Get-Date))
    $ago = $Now - $LastSeen
    if ($ago.TotalMinutes -lt 1) { return 'Just now' }
    if ($ago.TotalMinutes -lt 60) { return "$([int][Math]::Floor($ago.TotalMinutes)) min ago" }
    if ($ago.TotalHours -lt 12) { return "$([int][Math]::Floor($ago.TotalHours)) h ago" }
    if ($LastSeen.Date -eq $Now.Date.AddDays(-1)) { return "Yesterday $($LastSeen.ToString('HH:mm'))" }
    if ($LastSeen.Date -eq $Now.Date) { return "Today $($LastSeen.ToString('HH:mm'))" }
    $LastSeen.ToString('yyyy-MM-dd HH:mm')
}

function ConvertTo-AgentTargetInfo {
    # A check-in as the preflight record Test-RemoteTarget checks before reimaging.
    param([Parameter(Mandatory)]$CheckIn)
    $fw = if ("$($CheckIn.firmware)") { "$($CheckIn.firmware)" } else { 'Unknown' }
    [pscustomobject]@{
        ComputerName = "$($CheckIn.computerName)"; Firmware = $fw; Serial = "$($CheckIn.serial)"
        FreeC = if ($CheckIn.freeC) { [int64]$CheckIn.freeC } else { $null }
    }
}

function ConvertTo-ShortOsName {
    # Console, Computers tab: the Operating system column in a few words; the agent's full text is its tooltip.
    # "Microsoft Windows 11 Enterprise 10.0.26100" -> "Win 11 Enterprise". Other systems (Windows Server) keep their
    # name, without the version number.
    param([string]$Os)
    $t = ("$Os".Trim() -replace '^Microsoft\s+', '') -replace '\s+\d+(\.\d+){2,3}$', ''
    $t -replace '^Windows\s+(?=\d)', 'Win '
}

function Get-AgentRowView {
    <#
    .SYNOPSIS
        Console, Computers tab: what the one Agent column shows for a PC, from its agent's check-in (the tab lists only
        PCs whose agent checks in). A reimage goes through the agent, so the column leads with it: "v1.35",
        "v1.30 updating", "v1.35, off". When it last checked in is in the
        Last seen column and in the tooltip.
    #>
    param($Agent, [string]$CurrentCode, [string]$KeyId)
    $version = Get-AgentVersionText -Agent $Agent -CurrentCode $CurrentCode
    $wrongKey = Test-AgentKeyMismatch -Agent $Agent -KeyId $KeyId
    $detail = @()
    if ($Agent) {
        $v = if ($Agent.PSObject.Properties['agentVersion'] -and $Agent.agentVersion) { "$($Agent.agentVersion)" -replace '\s*\(.*\)$' } else { 'Agent' }
        if ($wrongKey) { $v += ' other key' } elseif ($version.Text -eq 'Updating') { $v += ' updating' }
        $seen = "$($Agent.LastSeenText)"
        if ($seen -notmatch '^\d') { $seen = $seen.Substring(0, 1).ToLowerInvariant() + $seen.Substring(1) }
        $text = if ($Agent.Online) { $v } else { "$v, off" }
        $detail += $(if ($Agent.Online) { "Its agent checked in ${seen}: Reimage goes through it." } else { "Its agent has not checked in since ${seen}: turn the PC on (and connect it to the network) before Reimage." })
        $detail += "Last check-in $($Agent.LastSeen.ToString('yyyy-MM-dd HH:mm')) from $(if ($Agent.ipAddress) { $Agent.ipAddress } else { 'no IPv4 address' })"
        if ($Agent.answerFile -or $Agent.image) { $detail += "Deployed with $((@("$($Agent.answerFile)", "$($Agent.image)") | Where-Object { $_ }) -join ', ')$(if ($Agent.deployedAt) { " on $("$($Agent.deployedAt)".Substring(0, [Math]::Min(10, "$($Agent.deployedAt)".Length)))" })" }
        if ($Agent.result) { $detail += "$($Agent.result)" }
        if ($Agent.userSignedIn) { $detail += "Signed in: $($Agent.userSignedIn)" }
        if ($Agent.job -and $Agent.job.state) { $detail += "Last job: $($Agent.job.action) $($Agent.job.state)$(if ($Agent.job.message) { " ($($Agent.job.message))" })" }
        if ($wrongKey) { $detail += 'Its agent trusts another console key, so it refuses this console''s jobs. Reimage installs the agent again first; or right-click the PC and pick Reinstall agent.' }
        elseif ($version.Detail) { $detail += $version.Detail }
    } else {
        $text = 'None'
        $detail += 'No agent check-in for this PC.'
    }
    [pscustomobject]@{ Agent = $text; AgentDetail = ($detail -join "`n") }
}

function Get-AgentVersionText {
    <#
    .SYNOPSIS
        Console, Computers tab's Agent column: is a PC's agent the console's (agentCode = Get-AgentCodeHash of
        the console's src folder)? { Text, Detail }. Another agent gets the console's by itself (Select-AgentsToUpdate).
    #>
    param($Agent, [string]$CurrentCode)
    if (-not $Agent) { return [pscustomobject]@{ Text = ''; Detail = $null } }
    $code = if ($Agent.PSObject.Properties['agentCode']) { "$($Agent.agentCode)" } else { '' }
    $from = if ($Agent.PSObject.Properties['agentVersion'] -and $Agent.agentVersion) { " (tool version $($Agent.agentVersion))" } else { '' }
    if (-not $CurrentCode -or $code -eq $CurrentCode) { return [pscustomobject]@{ Text = 'Up to date'; Detail = "Agent $code$from" } }
    $job = if ($Agent.PSObject.Properties['job'] -and $Agent.job -and "$($Agent.job.action)" -eq 'update') { " Last update: $($Agent.job.state)$(if ($Agent.job.message) { " ($($Agent.job.message))" })." } else { '' }
    [pscustomobject]@{ Text = 'Updating'; Detail = "Agent $(if ($code) { $code } else { 'without a code' }), the console has $CurrentCode. The console sends it the new agent while it is on.$job" }
}

function Select-AgentsToUpdate {
    <#
    .SYNOPSIS
        Console: the online agents whose code is not the console's, not sent the console's code yet (-Sent: serial ->
        code, kept by the console while it runs).
    #>
    param([object[]]$CheckIns = @(), [Parameter(Mandatory)][string]$CurrentCode, [hashtable]$Sent = @{})
    @($CheckIns | Where-Object {
        $_ -and $_.Online -and "$($_.agentCode)" -ne $CurrentCode -and
        $_.agentId -and -not $_.AmbiguousName -and $_.job.state -notin 'Scheduled','Running','Restarting' -and
        ($Sent["$($_.serial)"] -ne $CurrentCode -or ($_.job.action -eq 'update' -and $_.job.state -in 'Failed','Refused'))
    })
}

function Get-SilentAgents {
    <#
    .SYNOPSIS
        Console, Dashboard: agents that have not checked in for more than -Days (1) but fewer than -MaxDays (14: a PC
        gone longer was most likely retired). The PC is off, or its agent stopped: a reimage would not reach it.
    #>
    param([object[]]$CheckIns = @(), [double]$Days = 1, [double]$MaxDays = 14, [datetime]$Now = (Get-Date))
    @($CheckIns | Where-Object { $_ -and $_.LastSeen -and ($Now - $_.LastSeen).TotalDays -gt $Days -and ($Now - $_.LastSeen).TotalDays -le $MaxDays } |
        Sort-Object LastSeen)
}

#endregion

#region The share's rights

function Get-DomainComputersSid {
    # Domain Computers (RID 515) from any account SID of the domain (the console PC's computer account): by SID, so a
    # French domain's "Ordinateurs du domaine" works the same.
    param([Parameter(Mandatory)][string]$DomainAccountSid)
    if ($DomainAccountSid -notmatch '^(S-1-5-21-\d+-\d+-\d+)-\d+$') { throw "Not a domain account SID: $DomainAccountSid" }
    "$($Matches[1])-515"
}

function Resolve-LocalSharePath {
    <#
    .SYNOPSIS
        \\server\Deploy\Status -> D:\Deploy\Status when the share is on this PC (its name, full name, localhost or
        127.0.0.1), else $null. Shares: name -> local path (Get-SmbShare on Windows; tests pass a hashtable).
    #>
    param([Parameter(Mandatory)][string]$Unc, [hashtable]$Shares, [string[]]$ThisPC = @($env:COMPUTERNAME))
    if ($Unc -notmatch '^\\\\([^\\]+)\\([^\\]+)(\\.*)?$') { return $null }
    $hostName = $Matches[1]; $share = $Matches[2]; $rest = "$($Matches[3])".TrimStart('\')
    $names = @($ThisPC | Where-Object { $_ } | ForEach-Object { "$_".ToUpperInvariant() }) + 'LOCALHOST', '127.0.0.1'
    if ($names -notcontains ($hostName.Split('.')[0].ToUpperInvariant()) -and $names -notcontains $hostName.ToUpperInvariant()) { return $null }
    $key = @($Shares.Keys | Where-Object { "$_" -eq $share })[0]
    if (-not $key) { return $null }
    $local = "$($Shares[$key])".TrimEnd('\')
    [pscustomobject]@{ Share = $key; Path = $(if ($rest) { "$local\$rest" } else { $local }) }
}

function Grant-StatusFolderAccess {
    <#
    .SYNOPSIS
        Lets the agents (and first boot) write their status: Domain Computers modify rights on the Status folder, and
        Change on its share, when that share is on this PC. Only adds, never takes anything away. Returns
        { Changed, Lines }: what it found or did, for the log. Needs admin rights (the console runs with them).
    #>
    param([Parameter(Mandatory)][string]$StatusFolder)
    $lines = [Collections.Generic.List[string]]::new()
    $changed = $false
    $shares = @{}
    try { foreach ($s in @(Get-SmbShare -ErrorAction Stop)) { $shares[$s.Name] = $s.Path } } catch { Write-Verbose "Cannot enumerate local shares. $($_.Exception.Message)" }
    $local = Resolve-LocalSharePath -Unc $StatusFolder -Shares $shares -ThisPC @($env:COMPUTERNAME)
    if (-not $local) {
        $lines.Add("$StatusFolder is not a share on this PC: on its server, give Domain Computers modify rights on that folder and Change on the share.")
        return [pscustomobject]@{ Changed = $false; Lines = @($lines) }
    }
    $me = ([Security.Principal.NTAccount]"$env:USERDOMAIN\$env:COMPUTERNAME`$").Translate([Security.Principal.SecurityIdentifier]).Value
    $dc = Get-DomainComputersSid $me
    $dcName = try { ([Security.Principal.SecurityIdentifier]$dc).Translate([Security.Principal.NTAccount]).Value } catch { $dc }
    [void][IO.Directory]::CreateDirectory($local.Path)
    # The folder: an allow rule for Domain Computers with at least Modify, passed on to what is in it.
    $modify = [Security.AccessControl.FileSystemRights]::Modify
    $folderRules = @((Get-Acl -LiteralPath $local.Path -ErrorAction Stop).Access)
    $shareRules = @(Get-SmbShareAccess -Name $local.Share -ErrorAction Stop)
    if (@(($folderRules + $shareRules) | Where-Object AccessControlType -eq 'Deny').Count) {
        throw 'Status permissions include deny rules. Review effective access before granting permissions.'
    }
    $hasNtfs = @($folderRules | Where-Object {
        ([int]$_.InheritanceFlags -band 3) -eq 3 -and ([int]$_.PropagationFlags -eq 0) -and
        $_.AccessControlType -eq 'Allow' -and (($_.FileSystemRights -band $modify) -eq $modify) -and
        $(try { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -in $dc, 'S-1-1-0', 'S-1-5-11' } catch { $false })
    }).Count -gt 0
    if ($hasNtfs) { $lines.Add("$($local.Path): Domain Computers can already write there.") }
    else {
        $o = & icacls.exe $local.Path /grant "*${dc}:(OI)(CI)M" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not give $dcName modify rights on $($local.Path): $(@($o) -join ' ')" }
        $lines.Add("$($local.Path): gave $dcName modify rights."); $changed = $true
    }
    # The share: Change or Full for Domain Computers, Everyone or Authenticated Users.
    $hasShare = @($shareRules | Where-Object {
        $_.AccessControlType -eq 'Allow' -and "$($_.AccessRight)" -in 'Change', 'Full' -and
        $(try { ([Security.Principal.NTAccount]"$($_.AccountName)").Translate([Security.Principal.SecurityIdentifier]).Value -in $dc, 'S-1-1-0', 'S-1-5-11' } catch { $false })
    }).Count -gt 0
    if ($hasShare) { $lines.Add("Share $($local.Share): Domain Computers can already change files there.") }
    else {
        Grant-SmbShareAccess -Name $local.Share -AccountName $dcName -AccessRight Change -Force -ErrorAction Stop | Out-Null
        $lines.Add("Share $($local.Share): gave $dcName Change."); $changed = $true
    }
    [pscustomobject]@{ Changed = $changed; Lines = @($lines) }
}

# Runs on the PC (here, or sent over a remote channel, so it uses nothing from this module): the last -Tail lines of
# the agent's log and its task's state and last result.
$script:AgentStateScript = {
    param([int]$Tail = 15)
    $log = "$env:WINDIR\Temp\ImagingAgent.log"
    $lines = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log -Tail $Tail -Encoding UTF8) } else { @() }
    $task = Get-ScheduledTask -TaskPath '\ImagingTool\' -TaskName 'Agent' -ErrorAction SilentlyContinue
    $info = if ($task) { $task | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue }
    [pscustomobject]@{ Lines = $lines; State = $(if ($task) { "$($task.State)" } else { '' }); Result = $(if ($info) { '0x{0:X}' -f [int64]$info.LastTaskResult } else { '' }) }
}

function Get-AgentStateScript { $script:AgentStateScript }

function Get-AgentLocalState {
    # This PC's agent: { Lines; State; Result } with the log's last 15 lines (Install-RemoteAgent.ps1 -Here). Over the
    # network: Get-AgentStateScript.
    & $script:AgentStateScript 15
}

function Get-AgentLogProblem {
    <#
    .SYNOPSIS
        One line saying why an agent did not check in, from the end of its log (C:\Windows\Temp\ImagingAgent.log) and its
        task's state. Lines: the log's last lines ($null: no log, it never started). TaskState / TaskResult: from
        Get-ScheduledTask / Get-ScheduledTaskInfo.
    #>
    param([string[]]$Lines, [string]$TaskState, [string]$TaskResult,
          $State)   # or what Get-AgentLocalState / Get-AgentStateScript returned
    if ($State) { $Lines = @($State.Lines); $TaskState = "$($State.State)"; $TaskResult = "$($State.Result)" }
    $Lines = @($Lines | Where-Object { "$_".Trim() })
    if (-not $Lines) {
        $t = if ($TaskState) { "task $TaskState$(if ($TaskResult) { ", last result $TaskResult" })" } else { 'no task ImagingTool\Agent' }
        return "The agent never started ($t)"
    }
    $text = { param($l) ($l -replace '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d ', '').Trim() }
    $bad = @($Lines | Where-Object { $_ -match 'Could not check in|stops|stopped|Could not read' }) | Select-Object -Last 1
    if ($bad) {
        $t = & $text $bad
        if ($t -match '(?i)Could not check in' -and $t -match '(?i)denied|refus') { return "The PC's computer account may not write to the share: $t" }
        return $t
    }
    "Last agent log line: $(& $text $Lines[-1])"
}

#endregion

#region Installing it


function New-AgentConfig {
    # agent.json next to the agent: where to check in, the console keys it trusts, and what this deploy was.
    param(
        [Parameter(Mandatory)][string]$StatusFolder,
        [string[]]$PublicKeys,
        [int]$CheckInSeconds = 30,
        $Deploy
    )
    [pscustomobject][ordered]@{
        statusFolder   = $StatusFolder
        checkInSeconds = [Math]::Max(10, $CheckInSeconds)
        publicKeys     = @($PublicKeys | Where-Object { $_ } | ForEach-Object { "$_".Trim() })
        deploy         = $Deploy
    }
}

function Get-AgentTaskXml {
    <#
    .SYNOPSIS
        Task Scheduler XML for ImagingTool\Agent: SYSTEM, at startup, and every 15 minutes in case it stopped (a second
        start while it runs is ignored). No time limit: it keeps running and checks in on its own.
    #>
    $scriptPath = "$script:AgentDir\ImagingAgent.ps1"
    New-TaskXml -Description 'Imaging tool agent: tells the imaging console this PC is on, and takes the jobs the console signed (reimage).' `
        -Triggers ("<BootTrigger><Enabled>true</Enabled><Delay>PT1M</Delay></BootTrigger>`r`n    " +
                   '<TimeTrigger><StartBoundary>2020-01-01T00:00:00</StartBoundary><Repetition><Interval>PT15M</Interval></Repetition><Enabled>true</Enabled></TimeTrigger>') `
        -TimeLimit 'PT0S' -Settings '<StartWhenAvailable>true</StartWhenAvailable>', '<RestartOnFailure><Interval>PT5M</Interval><Count>3</Count></RestartOnFailure>', '<Priority>7</Priority>' `
        -Command 'powershell.exe' -Arguments "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
}

function Install-AgentOnRemotePC {
    <#
    .SYNOPSIS
        Console: puts the agent on a running PC over a remote channel (Open-RemoteChannel: WinRM, or the admin share and
        a one-time service), and starts it. For PCs imaged before the agent existed; newly deployed PCs get it at deploy.
    #>
    param(
        [Parameter(Mandatory)]$Channel,
        [Parameter(Mandatory)][string]$SourceDir,     # the console's src folder
        [Parameter(Mandatory)]$Config                 # New-AgentConfig
    )
    $dir = $script:AgentDir
    $acl = @($dir, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')
    Invoke-RemoteChannel -Channel $Channel -ArgumentList $dir, $acl -ScriptBlock {
        param($Dir, $AclArgs)
        # An agent already running keeps its old code (one at a time): stop it, -Register starts the new one.
        # try: with no task yet schtasks writes "file not found" to stderr, and under ErrorAction Stop (the Local and
        # Smb channels) PowerShell 5.1 makes that a terminating error (French Windows: "Le fichier specifie est introuvable").
        try { & schtasks.exe /End /TN 'ImagingTool\Agent' 2>&1 | Out-Null } catch { }
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        # Administrators and SYSTEM only, before the scripts that run as SYSTEM go in.
        $o = & icacls.exe ([string[]]$AclArgs) 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not limit $Dir to administrators: $o" }
    } | Out-Null
    foreach ($f in $script:AgentFiles) { Copy-ToRemoteChannel -Channel $Channel -Path (Join-ContentPath $SourceDir $f) -Destination "$dir\$f" }
    $json = ConvertTo-Json -InputObject $Config -Depth 6
    Invoke-RemoteChannel -Channel $Channel -ArgumentList $dir, $json, (Get-AgentTaskXml) -ScriptBlock {
        param($Dir, $Json, $TaskXml)
        [IO.File]::WriteAllText("$Dir\agent.json", $Json, (New-Object Text.UTF8Encoding $true))
        [IO.File]::WriteAllText("$Dir\agent-task.xml", $TaskXml, [Text.Encoding]::Unicode)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Dir\ImagingAgent.ps1" -Register
        if ($LASTEXITCODE -ne 0) { throw "The agent's task could not be made (exit $LASTEXITCODE): see C:\Windows\Temp\ImagingAgent.log on the PC." }
    } | Out-Null
}

function Publish-AgentInstaller {
    <#
    .SYNOPSIS
        Console: puts what a PC needs to install the agent by itself in a folder on the share (<share>\Agent): the agent
        files, agent.json (the status folder and the console's public key, nothing secret) and Install-Agent.cmd.
        For a PC the console cannot reach: on that PC, run \\server\share\Agent\Install-Agent.cmd as administrator.
    #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$SourceDir,     # the console's src folder
        [Parameter(Mandatory)]$Config                 # New-AgentConfig
    )
    [void][IO.Directory]::CreateDirectory($Folder)
    foreach ($f in @($script:AgentFiles + $script:AgentInstallerFiles)) {
        $src = Join-ContentPath $SourceDir $f
        $dst = Join-ContentPath $Folder $f
        $si = New-Object IO.FileInfo $src
        $di = New-Object IO.FileInfo $dst
        if ($di.Exists -and $di.Length -eq $si.Length -and $di.LastWriteTimeUtc -eq $si.LastWriteTimeUtc) { continue }
        [IO.File]::Copy($src, $dst, $true)
    }
    $json = ConvertTo-Json -InputObject $Config -Depth 6
    $cfg = Join-ContentPath $Folder 'agent.json'
    $old = try { [IO.File]::ReadAllText($cfg) } catch { $null }
    if ($old -ne $json) { Save-AtomicTextFile -Path $cfg -Text $json }
    $Folder
}

#endregion

Export-ModuleMember -Function Get-AgentStateScript, Get-AgentLocalState, Get-AgentFileNames, Install-AgentFiles, Restore-AgentFiles, Get-AgentFolder, Get-AgentStatusFolder, Get-AgentJobFolder,
    New-AgentKeyPair, Get-AgentSigningKey, ConvertTo-AgentPublicKey, Get-AgentPublicKey, Get-AgentKeyId, Get-AgentKeyIds, Test-AgentKeyMismatch,
    Get-AgentJobText, Get-AgentPayloadHash, Get-AgentCodeHash, Get-AgentVersionText, Select-AgentsToUpdate, Get-SilentAgents, Copy-AgentFolder, Sync-AgentFirstBootReport, Sync-AgentDeployChecks, Get-AgentRecheckHours, Set-AgentJobSignature, Test-AgentJobSignature, New-AgentJob, Resolve-AgentJobAccount, Set-AgentJobFolderAccess, Get-AgentJob, Remove-AgentJob, Test-AgentJob, Get-AgentJobStartTime, Test-AgentFeature,
    New-AgentCheckIn, Save-AgentCheckIn, Get-AgentCheckIns, Test-AgentCopyTimeout, Get-AgentCheckInIndex, Find-AgentCheckIn, ConvertTo-ComputerOU, Get-AgentComputerOU, Test-AgentInstallCheckIn, Get-LocalAgentCheckIn, Format-AgentLastSeen, ConvertTo-AgentTargetInfo, ConvertTo-ShortOsName, Get-AgentRowView,
    New-AgentConfig, Get-AgentTaskXml, Install-AgentOnRemotePC, Publish-AgentInstaller, Get-DomainComputersSid, Resolve-LocalSharePath, Grant-StatusFolderAccess, Get-AgentLogProblem
