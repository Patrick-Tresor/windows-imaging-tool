# Plain-PowerShell tests for the agent on imaged PCs (src/ImagingAgent.psm1, ImagingAgent.ps1): the console's key,
# signed jobs and what a PC refuses, check-ins and how the Computers tab shows them, the task, and how deploy,
# first boot, the media build and the console use it.
# Run: pwsh -File tests/ImagingAgent.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/ImagingAgent.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("agent-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path (Join-Path $root 'config') -Force | Out-Null
$status = Join-Path $root 'Status'
try {
    # The console's key pair: made once, the private part in config\secrets, the public part next to it.
    Assert-Equal ($null -eq (Get-AgentSigningKey -ContentRoot $root)) $true 'no key until one is made'
    $private = Get-AgentSigningKey -ContentRoot $root -Create
    Assert-Equal ($private -match '<P>') $true 'the private key has its private parts'
    Assert-Equal (Test-Path (Join-Path $root 'config/secrets/agent-key.xml')) $true 'the private key is in config\secrets (never on a stick)'
    $public = Get-AgentPublicKey -ContentRoot $root
    Assert-Equal ($public -match '<Modulus>' -and $public -notmatch '<P>') $true 'the public key has no private parts'
    Assert-Equal (Get-AgentSigningKey -ContentRoot $root -Create) $private 'the key is made only once'
    Remove-Item (Join-Path $root 'config/agent-public-key.xml')
    Assert-Equal (Get-AgentPublicKey -ContentRoot $root) $public 'a deleted public key file is written again from the private key'
    Assert-Equal ((Get-AgentKeyId $public).Length) 12 'a key has a short id for the logs'
    [IO.File]::WriteAllText((Join-Path $root 'config/agent-public-key.xml'), (New-AgentKeyPair).Public)
    Assert-Equal (Get-AgentPublicKey -ContentRoot $root) $public 'a public key file from another key pair is written again from the private key'

    # A PC's check-in.
    $now = [datetime]::new(2026, 11, 23, 15, 0, 0, [DateTimeKind]::Local)
    $identity = [pscustomobject]@{ serial = 'abc123'; uuid = '4C4C4544-0001'; maker = 'Dell Inc.'; model = 'Latitude 5521'; firmware = 'UEFI' }
    $timing = @{ QueuedAt = $now; IdleMinutes = 10; TimeoutMinutes = 20 }
    Assert-Equal (Test-AgentCopyTimeout @timing -ReceivedAt $now -Now $now.AddMinutes(11)) $true 'repeated stale Running status expires'
    Assert-Equal (Test-AgentCopyTimeout @timing -ReceivedAt $now.AddMinutes(9) -Now $now.AddMinutes(11)) $false 'a recent update keeps copying alive'
    Assert-Equal (Test-AgentCopyTimeout @timing -ReceivedAt $now.AddMinutes(19) -Now $now.AddMinutes(21)) $true 'the copy deadline bounds even a live agent'
    $clocks = Join-Path $status 'clock-test'
    foreach ($id in 'OLD11', 'NEW11') {
        $time = if ($id -eq 'OLD11') { $now.AddMinutes(7) } else { $now }
        $pc = New-AgentCheckIn -Identity ([pscustomobject]@{serial=$id; uuid=$id}) -AgentId $id -ComputerName 'DUPLICATE' -Now $time
        Save-AgentCheckIn -StatusFolder $clocks -Record $pc
        $received = if ($id -eq 'OLD11') { $now.AddHours(-1) } else { $now }
        [IO.File]::SetLastWriteTime((Join-Path $clocks "Agents/$id.json"), $received)
    }
    $current = @(Get-AgentCheckIns -StatusFolder $clocks -Now $now)[0]
    Assert-Equal "$($current.serial)|$($current.AmbiguousName)" 'NEW11|False' 'a fast clock cannot hide a replacement PC'
    [IO.File]::SetLastWriteTime((Join-Path $clocks 'Agents/OLD11.json'), $now.AddSeconds(-1))
    Assert-Equal (@(Get-AgentCheckIns -StatusFolder $clocks -Now $now)[0].AmbiguousName) $true 'two live agents sharing a name block reimaging'
    $slow = New-AgentCheckIn -Identity ([pscustomobject]@{serial='NEW11';uuid='NEW11'}) -AgentId NEW11 -ComputerName DUPLICATE -Now $now.AddHours(-2)
    Save-AgentCheckIn -StatusFolder $clocks -Record $slow
    [IO.File]::SetLastWriteTime((Join-Path $clocks 'Agents/NEW11.json'), $now)
    Assert-Equal (@(Get-AgentCheckIns -StatusFolder $clocks -Now $now)[0].AmbiguousName) $true 'a slow clock cannot hide a second live PC'
    $record = New-AgentCheckIn -Identity $identity -Network ([pscustomobject]@{ ipAddresses = @('10.1.2.34', '192.168.56.1'); macAddress = 'AA-BB' }) `
        -Deploy ([pscustomobject]@{ answerFile = 'Staff-W11'; image = 'Win11.wim'; toolVersion = 'abc1234'; deployedAt = '2026-11-20T10:00:00' }) `
        -AgentId 'agent-1' -ComputerName 'pc01' -Account 'CORP\PC01$' -AccountSid 'S-1-5-21-1-2-3-1104' -FreeC 50GB -Result 'Result: Ready' -CheckInSeconds 120 -Now $now
    Assert-Equal $record.computerName 'PC01' 'the name is upper case'
    $wifi = New-AgentCheckIn -Identity $identity -Network ([pscustomobject]@{ ipAddresses = @('10.10.2.1'); wired = $false }) -AgentId 'agent-1' -Now $now
    Assert-Equal "$($wifi.wired)|$($record.wired)" 'False|' 'a check-in says when the PC has no cable (unknown when not said)'
    $console = [IO.File]::ReadAllText((Join-Path $repo 'src/Start-RemoteReimage.ps1'))
    Assert-Equal ($console -match "wired -eq \`$false" -and $console -match 'Wi-Fi only') $true 'a reimage of a PC on Wi-Fi only stops before it restarts into WinPE'
    # As on GWHZLG3: Windows gives the boot time as a date. A [Nullable[datetime]] parameter holds a plain date.
    $booted = New-AgentCheckIn -Identity $identity -AgentId 'agent-1' -BootTime $now.AddHours(-2) -FreeC $null -Now $now
    Assert-Equal $booted.bootTime $now.AddHours(-2).ToString('o') 'a check-in with the boot time is made (no null-valued expression)'
    Assert-Equal $record.ipAddress '10.1.2.34' 'the first address (the adapter with a gateway) is the IP'
    Save-AgentCheckIn -StatusFolder $status -Record $record
    Assert-Equal (Test-Path (Join-Path $status 'Agents/ABC123.json')) $true 'it is saved by serial in Status\Agents'
    $old = New-AgentCheckIn -Identity ([pscustomobject]@{ serial = 'OLD1'; uuid = 'U2' }) -AgentId 'agent-2' -ComputerName 'PC02' -Now $now.AddHours(-30)
    Save-AgentCheckIn -StatusFolder $status -Record $old
    $rows = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(4))
    Assert-Equal $rows.Count 2 'the console reads every check-in'
    $pc1 = Find-AgentCheckIn -CheckIns $rows -ComputerName 'pc01'
    Assert-Equal $pc1.Online $true 'checked in 4 minutes ago: online'
    Assert-Equal $pc1.LastSeenText '4 min ago' 'when it last checked in'
    Assert-Equal (Find-AgentCheckIn -CheckIns $rows -ComputerName 'PC02').Online $false 'checked in 30 hours ago: not online'
    Assert-Equal (Find-AgentCheckIn -CheckIns $rows -Serial 'ABC123').computerName 'PC01' 'found by serial too (Dashboard)'
    $index = Get-AgentCheckInIndex -CheckIns $rows
    Assert-Equal (Find-AgentCheckIn -Index $index -Serial 'abc123').computerName 'PC01' 'a shared index also matches serials'
    Assert-Equal (Find-AgentCheckIn -Index $index -ComputerName 'pc02').serial 'OLD1' 'a shared index also matches names'
    $installReport = [pscustomobject]@{ agentId = 'new'; installId = 'attempt'; lastSeen = $now.AddSeconds(1); keyIds = @('expected') }
    Assert-Equal (Test-AgentInstallCheckIn -Agent $installReport -Since $now -InstallId 'attempt' -KeyIds 'expected' -ReceivedAt $now.AddSeconds(2)) $true 'fresh install check-in reports the expected key'
    Assert-Equal (Test-AgentInstallCheckIn -Agent $installReport -Since $now -InstallId 'attempt' -KeyIds 'another') $false 'a fresh report with the old key is refused'
    Assert-Equal (Test-AgentInstallCheckIn -Agent $installReport -Since $now -InstallId 'previous' -KeyIds 'expected') $false 'a previous install that checked in with the current key is refused'
    Assert-Equal (Test-AgentInstallCheckIn -Agent $installReport -Since $now.AddSeconds(62) -InstallId 'attempt' -KeyIds 'expected') $false 'an earlier report with the right key is still stale'
    Assert-Equal (Test-AgentInstallCheckIn -Agent $installReport -Since $now -InstallId 'attempt' -KeyIds 'expected' -ReceivedAt $now.AddSeconds(-61)) $false 'an older file is stale even if its client clock was ahead'
    Assert-Equal ((Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(17)) | Where-Object computerName -eq 'PC01').Online $false 'three missed check-ins: not online'
    # Close to real time: every 30 s by default, offline after 3 missed check-ins (+30 s for a slow share).
    $fast = New-AgentCheckIn -Identity ([pscustomobject]@{ serial = 'FAST1'; uuid = 'U3' }) -AgentId 'agent-3' -ComputerName 'PC03' -Now $now
    Assert-Equal "$($fast.checkInSeconds)" '30' 'an agent checks in every 30 s'
    Save-AgentCheckIn -StatusFolder $status -Record $fast
    Assert-Equal ((Get-AgentCheckIns -StatusFolder $status -Now $now.AddSeconds(110)) | Where-Object computerName -eq 'PC03').Online $true 'checked in 110 s ago: online'
    Assert-Equal ((Get-AgentCheckIns -StatusFolder $status -Now $now.AddSeconds(130)) | Where-Object computerName -eq 'PC03').Online $false 'off for about 2 minutes: offline'
    $broken = New-AgentCheckIn -Identity ([pscustomobject]@{ serial = 'BROKEN1'; uuid = 'U9' }) -AgentId 'agent-9' -ComputerName 'PC09' -Now $now
    $broken.checkInSeconds = 'soon'
    Save-AgentCheckIn -StatusFolder $status -Record $broken
    $withBroken = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddSeconds(30))
    Assert-Equal "$(@($withBroken | Where-Object computerName -eq 'PC09').Count)|$(@($withBroken | Where-Object computerName -eq 'PC03').Count)" '0|1' 'a check-in with a broken interval is skipped, the others still list'
    Remove-Item -LiteralPath (Join-Path $status 'Agents/BROKEN1.json') -ErrorAction SilentlyContinue
    $older = New-AgentCheckIn -Identity ([pscustomobject]@{ serial = 'SLOW1'; uuid = 'U4' }) -AgentId 'agent-4' -ComputerName 'PC04' -Now $now
    Save-AgentCheckIn -StatusFolder $status -Record $older
    # -Cache: a check-in file that did not change is not read again; a changed one is, a removed one is dropped.
    $cache = @{}
    $first = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(1) -Cache $cache)
    Assert-Equal $cache.Count $first.Count 'every check-in file is kept in the cache'
    $pc4File = Join-Path $status 'Agents/SLOW1.json'
    $cache[@($cache.Keys | Where-Object { $_ -like '*SLOW1.json' })[0]].Record | Add-Member -NotePropertyName marker -NotePropertyValue 'cached' -Force
    $again = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(1) -Cache $cache)
    Assert-Equal "$(($again | Where-Object computerName -eq 'PC04').marker)" 'cached' 'an unchanged file is not read again'
    Assert-Equal (($again | Where-Object computerName -eq 'PC04').LastSeenText) '1 min ago' 'its Online and Last seen are worked out again'
    $older.agentVersion = 'v9.9'
    Save-AgentCheckIn -StatusFolder $status -Record $older
    (Get-Item -LiteralPath $pc4File).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(5)
    $changed = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(1) -Cache $cache) | Where-Object computerName -eq 'PC04'
    Assert-Equal "$($changed.agentVersion)|$($changed.marker)" 'v9.9|' 'a file that changed is read again'
    Remove-Item -LiteralPath $pc4File
    $gone = @(Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(1) -Cache $cache)
    Assert-Equal "$(@($gone | Where-Object computerName -eq 'PC04').Count)|$($cache.Count)" "0|$($gone.Count)" 'a removed file leaves the list and the cache'
    $agentScript = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.ps1'))
    Assert-Equal ($agentScript -match 'Start-Sleep -Seconds 5\b' -and $agentScript -notmatch "config\.checkInMinutes") $true 'the agent looks for a job every 5 s and ignores the old 5-minute setting'
    $consoleScript = (Get-ConsoleCode)
    Assert-Equal ($consoleScript -match 'Test-AgentFolderChanged' -and $consoleScript -match 'GridComputers\.Items\.Refresh\(\)') $true 'the console refreshes the Computers tab when an agent checks in'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddSeconds(30)) 'Just now' 'just now'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddSeconds(90)) '1 min ago' 'a minute ago'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddHours(3)) '3 h ago' 'hours'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddDays(1).AddHours(-1)) "Yesterday 15:00" 'yesterday'

    # The Computers tab's one Agent column (the tab lists only PCs whose agent checks in).
    $view = Get-AgentRowView -Agent $pc1
    Assert-Equal $view.Agent 'Agent' 'an agent that reports no version: Agent'
    Assert-Equal ($view.AgentDetail -match 'Staff-W11' -and $view.AgentDetail -match 'Result: Ready') $true 'the tooltip has the image and the deploy result'
    $pc1v = $pc1.PSObject.Copy(); $pc1v.agentVersion = 'v1.35'; $pc1v | Add-Member -NotePropertyName agentCode -NotePropertyValue 'c1' -Force
    Assert-Equal (Get-AgentRowView -Agent $pc1v -CurrentCode 'c1').Agent 'v1.35' 'the Agent column: its version (v1.x) only'
    Assert-Equal (Get-AgentRowView -Agent $pc1v -CurrentCode 'c2').Agent 'v1.35 updating' 'an agent the console is updating'
    # The Operating system column in a few words (the tooltip has the agent's full text).
    Assert-Equal (ConvertTo-ShortOsName 'Microsoft Windows 11 Enterprise 10.0.26100') 'Win 11 Enterprise' 'short OS name: Windows 11'
    Assert-Equal (ConvertTo-ShortOsName 'Microsoft Windows 10 Pro 10.0.19045') 'Win 10 Pro' 'short OS name: Windows 10'
    Assert-Equal (ConvertTo-ShortOsName 'Microsoft Windows Server 2022 Standard 10.0.20348') 'Windows Server 2022 Standard' 'short OS name: a server keeps its name'
    # TES: an agent that trusts another console key refuses every job from this one.
    $keyed = New-AgentCheckIn -Identity $identity -AgentId 'agent-1' -KeyIds @('aaaaaaaaaaaa') -Now $now
    Assert-Equal (@($keyed.keyIds) -join ',') 'aaaaaaaaaaaa' 'a check-in says which console keys the agent trusts'
    Assert-Equal (@(($keyed | ConvertTo-Json -Depth 4 | ConvertFrom-Json).keyIds).Count) 1 'one key stays a list in the check-in file'
    Assert-Equal (Test-AgentKeyMismatch -Agent $keyed -KeyId 'aaaaaaaaaaaa') $false 'an agent with this console key'
    Assert-Equal (Test-AgentKeyMismatch -Agent $keyed -KeyId 'bbbbbbbbbbbb') $true 'an agent with another console key'
    Assert-Equal (Test-AgentKeyMismatch -Agent $keyed -KeyId '') $false 'no console key yet: nothing to compare'
    $oldRefused = [pscustomobject]@{ computerName = 'TES'; job = [pscustomobject]@{ action = 'reimage'; state = 'Refused'; message = 'it is not signed by the console' } }
    Assert-Equal (Test-AgentKeyMismatch -Agent $oldRefused -KeyId 'bbbbbbbbbbbb') $true 'an agent from before keyIds that refused a job as not signed'
    $oldRefused.job.message = 'it expired'
    Assert-Equal (Test-AgentKeyMismatch -Agent $oldRefused -KeyId 'bbbbbbbbbbbb') $false 'an old agent that refused a job for another reason'
    $pcKey = $pc1v.PSObject.Copy(); $pcKey | Add-Member -NotePropertyName keyIds -NotePropertyValue @('aaaaaaaaaaaa') -Force
    $view = Get-AgentRowView -Agent $pcKey -CurrentCode 'c2' -KeyId 'bbbbbbbbbbbb'
    Assert-Equal $view.Agent 'v1.35 other key' 'the Agent column says the agent has another console key'
    Assert-Equal ($view.AgentDetail -match 'another console key') $true 'and the tooltip says what to do'
    Assert-Equal (Get-AgentRowView -Agent $pcKey -CurrentCode 'c1' -KeyId 'aaaaaaaaaaaa').Agent 'v1.35' 'an agent with this console key'
    $consoleText = (Get-ConsoleCode)
    Assert-Equal ($consoleText -match '\$noAgent = \$otherKey') $true 'Reimage installs the agent again first on a PC with another console key'
    Assert-Equal ($console -match 'Test-AgentKeyMismatch -Agent \$agent') $true 'the reimage stops with a clear reason on a PC with another console key'
    $pc1v.agentVersion = 'abc1234 (2026-11-26 10:00)'
    Assert-Equal (Get-AgentRowView -Agent $pc1v -CurrentCode 'c1').Agent 'abc1234' 'a commit shows without its date'
    Assert-Equal (Get-AgentRowView -Agent $null).Agent 'None' 'no check-in: None'
    $view = Get-AgentRowView -Agent (Find-AgentCheckIn -CheckIns $rows -ComputerName 'PC02')
    Assert-Equal ($view.Agent -like '*, off') $true 'an agent that stopped checking in shows as off'
    $info = ConvertTo-AgentTargetInfo $pc1
    Assert-Equal "$($info.Firmware)|$($info.Serial)|$($info.FreeC)" "UEFI|abc123|$(50GB)" 'a check-in reads like the network check of a PC'
    Import-Module (Join-Path $repo 'src/RemoteReimage.psm1') -Force
    Assert-Equal (@(Test-RemoteTarget -Info $info -ExpectedName 'PC01').Count) 0 'so the same checks run before a reimage'

    # A PC the console can't reach installs the agent itself from <share>\Agent.
    $pub = Join-Path $root 'share/Agent'
    $cfg = New-AgentConfig -StatusFolder '\\srv\Deploy\Status' -PublicKeys @($public) -CheckInSeconds 30
    Assert-Equal (Publish-AgentInstaller -Folder $pub -SourceDir (Join-Path $repo 'src') -Config $cfg) $pub 'the installer folder is made'
    foreach ($f in @(Get-AgentFileNames) + 'Install-RemoteAgent.ps1', 'Install-Agent.cmd', 'agent.json') { Assert-Equal (Test-Path (Join-Path $pub $f)) $true "$f is in it" }
    Assert-Equal (([IO.File]::ReadAllText((Join-Path $pub 'agent.json')) | ConvertFrom-Json).statusFolder) '\\srv\Deploy\Status' 'agent.json says where to check in'
    Assert-Equal ((Get-ChildItem $pub -Recurse | Where-Object Name -match 'agent-key') -eq $null) $true 'never the private key'
    Assert-Equal (Publish-AgentInstaller -Folder $pub -SourceDir (Join-Path $repo 'src') -Config $cfg) $pub 'publishing again changes nothing and does not fail'

    # The firmware the agent read (bcdedit, else Secure Boot); none read is Unknown, which WinPE checks again.
    Assert-Equal (ConvertTo-AgentTargetInfo ([pscustomobject]@{ computerName = 'PC01'; firmware = 'UEFI'; serial = 'abc123' })).Firmware 'UEFI' 'the firmware the agent reported'
    $info = ConvertTo-AgentTargetInfo ([pscustomobject]@{ computerName = 'PC01'; firmware = ''; serial = 'abc123'; freeC = 50GB })
    Assert-Equal $info.Firmware 'Unknown' 'no firmware reported: Unknown'
    Assert-Equal (@(Test-RemoteTarget -Info $info -ExpectedName 'PC01').Count) 0 'so it does not stop the reimage (WinPE checks again)'

    # A signed reimage job, with the network boot image next to it.
    $wim = Join-Path $root 'boot.wim'
    [IO.File]::WriteAllBytes($wim, [byte[]](1..200))
    $access = [Collections.Generic.List[string]]::new()
    $job = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess { param($f, $a) $access.Add($a) }
    $jobDir = Join-Path $status 'Agents/Jobs/ABC123'
    Assert-Equal (Test-Path (Join-Path $jobDir 'job.json')) $true 'the job is in Status\Agents\Jobs\<serial>'
    Assert-Equal (Test-Path (Join-Path $jobDir 'boot.wim')) $true 'the boot image is next to it'
    Assert-Equal $access[0] '*S-1-5-21-1-2-3-1104' 'the folder is limited to the PC''s computer account (by SID)'
    Assert-Equal $job.bootWimSha256 (Get-FileHash -LiteralPath $wim -Algorithm SHA256).Hash 'the boot image checksum is in the signed job'
    # The job folder's account: looked up by the console from the computer name, not taken from the check-in.
    $lookup = { param($a) if ($a -like '*\PC01$') { 'S-1-5-21-1-2-3-1104' } elseif ($a -like '*\EVIL$') { 'S-1-5-21-1-2-3-2000' } else { throw 'not found' } }
    $real = [pscustomobject]@{ computerName = 'PC01'; account = 'CORP\PC01$'; accountSid = 'S-1-5-21-1-2-3-1104' }
    Assert-Equal (Resolve-AgentJobAccount -CheckIn $real -Translate $lookup) '*S-1-5-21-1-2-3-1104' 'job folder account: the domain''s SID for the PC''s name'
    $forged = [pscustomobject]@{ computerName = 'PC01'; account = 'CORP\PC01$'; accountSid = 'S-1-5-21-1-2-3-2000' }
    Assert-Throws { Resolve-AgentJobAccount -CheckIn $forged -Translate $lookup } '*another PC may have written*' 'job folder account: a check-in naming another PC''s SID is refused'
    $otherName = [pscustomobject]@{ computerName = 'PC01'; account = 'CORP\EVIL$'; accountSid = '' }
    Assert-Equal (Resolve-AgentJobAccount -CheckIn $otherName -Translate $lookup) '*S-1-5-21-1-2-3-1104' 'job folder account: an account that is not the PC''s own name is ignored'
    Assert-Throws { Resolve-AgentJobAccount -CheckIn ([pscustomobject]@{ computerName = 'PC01'; account = 'CORP\PC01$' }) -Translate { param($a) throw 'none' } } '*No computer account*' 'job folder account: a name the domain does not know gets no folder'
    Assert-Throws { Resolve-AgentJobAccount -CheckIn ([pscustomobject]@{ computerName = 'PC01$ /grant x'; account = '' }) -Translate $lookup } '*not a computer name*' 'job folder account: only a plain computer name is looked up'
    $mine = [pscustomobject]@{ serial = 'ABC123'; uuid = '4C4C4544-0001'; agentId = 'agent-1' }
    $read = Get-AgentJob -StatusFolder $status -Serial 'abc123'
    Assert-Equal $read.id $job.id 'the PC reads its job'
    Assert-Equal ($null -eq (Test-AgentJob -Job $read -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes a job the console signed for it'

    $refuse = {
        param($Name, $Change, [string]$Like, $Now = $now.AddMinutes(1), $Identity = $mine, $Keys = @($public), $Done = @())
        $j = $read | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        & $Change $j
        $why = Test-AgentJob -Job $j -PublicKeys $Keys -Identity $Identity -DoneIds $Done -Now $Now
        Assert-Equal ([bool]($why -and $why -like $Like)) $true "$Name ($why)"
    }
    & $refuse 'a job changed after signing is refused' { param($j) $j.delaySeconds = 0 } '*not signed*'
    & $refuse 'a job for another serial is refused' { param($j) $j.serial = 'OTHER' } '*not signed*'
    & $refuse 'a job without signature is refused' { param($j) $j.signature = '' } '*not signed*'
    $other = (New-AgentKeyPair)
    & $refuse 'a job signed with another key is refused' { param($j) $null = Set-AgentJobSignature -Job $j -PrivateKey $other.Private } '*not signed*'
    # TES: the PC trusts another console's key; the refusal names both keys.
    Assert-Equal $read.keyId (Get-AgentKeyId $public) 'a job says which console key signed it'
    & $refuse 'a PC that trusts another console key says so' { param($j) } "*another console key ($(Get-AgentKeyId $public), this PC trusts $(Get-AgentKeyId $other.Public))*Install agent*" -Keys @($other.Public)
    & $refuse 'a PC that trusts the console key among others takes it' { param($j) $j.delaySeconds = 0 } '*not signed by the console*' -Keys @($other.Public, $public)
    Assert-Equal ($null -eq (Test-AgentJob -Job $read -PublicKeys @($other.Public, $public) -Identity $mine -Now $now.AddMinutes(1))) $true 'a PC that trusts several keys takes a job signed with one of them'
    # Old consoles signed with SignData(..., 'SHA256'): the same signature as SignHash over SHA256CryptoServiceProvider.
    $old = $read | ConvertTo-Json -Depth 4 | ConvertFrom-Json
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
    try { $rsa.PersistKeyInCsp = $false; $rsa.FromXmlString($private); $old.signature = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-AgentJobText $old)), 'SHA256')) } finally { $rsa.Dispose() }
    Assert-Equal $old.signature $read.signature 'the signature is the same as old consoles made'
    Assert-Equal (Test-AgentJobSignature -Job $old -PublicKeys @($public)) $true 'a job signed by an old console is taken'
    & $refuse 'a PC with no console key takes no job' { param($j) } '*no console key*' -Keys @()
    & $refuse 'another PC refuses it' { param($j) } '*serial*' -Identity ([pscustomobject]@{ serial = 'XYZ'; uuid = '4C4C4544-0001'; agentId = 'agent-1' })
    & $refuse 'a PC with the same serial but another UUID refuses it' { param($j) } '*UUID*' -Identity ([pscustomobject]@{ serial = 'ABC123'; uuid = 'OTHER'; agentId = 'agent-1' })
    & $refuse 'the same PC after a reimage (new agent id) refuses it' { param($j) } '*earlier install*' -Identity ([pscustomobject]@{ serial = 'ABC123'; uuid = '4C4C4544-0001'; agentId = 'agent-new' })
    & $refuse 'a job that ran already is refused' { param($j) } '*ran here already*' -Done @($read.id)
    & $refuse 'an expired job is refused' { param($j) } '*expired*' -Now $now.AddHours(2)
    & $refuse 'a job from the future is refused' { param($j) } '*future*' -Now $now.AddHours(-1)
    & $refuse 'an unreadable job file is refused' { param($j) $j | Add-Member -NotePropertyName unreadable -NotePropertyValue 'bad json' } '*can''t be read*'
    # Signed fields cover all of what the agent acts on.
    foreach ($f in 'id', 'action', 'serial', 'uuid', 'agentId', 'expiresAt', 'bootWimSha256', 'delaySeconds', 'message') {
        Assert-Equal ((Get-AgentJobText $read) -match "(?m)^$f=") $true "the signature covers $f"
    }

    Assert-Equal (Get-AgentJobStartTime -Job $read -Now $now) $null 'a job without a time runs now'

    # A reimage scheduled for later: signed with its time, kept by the agent until then, and expires an hour after it.
    $at = $now.AddHours(5)
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess {} } '*pending or running*' 'never overwrite an unclaimed payload'
    Remove-AgentJob -StatusFolder $status -Serial ABC123 -RequestId wrong
    Assert-Equal (Get-AgentJob -StatusFolder $status -Serial ABC123).id $job.id 'stale cancellation preserves a newer job'
    Remove-AgentJob -StatusFolder $status -Serial ABC123 -RequestId $job.id
    $later = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -StartAt $at -SetFolderAccess { param($f, $a) }
    $readLater = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ((Get-AgentJobText $readLater) -match '(?m)^startAt=') $true 'the signature covers startAt'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readLater -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'a scheduled job is valid before its time'
    Assert-Equal ((Get-AgentJobStartTime -Job $readLater -Now $now.AddMinutes(1)) -ne $null) $true 'the agent keeps it until its time'
    Assert-Equal (Get-AgentJobStartTime -Job $readLater -Now $at.AddMinutes(1)) $null 'at its time it runs'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readLater -PublicKeys @($public) -Identity $mine -Now $at.AddMinutes(30))) $true 'it can still run half an hour after its time'
    $moved = $readLater | ConvertTo-Json -Depth 4 | ConvertFrom-Json
    $moved.startAt = $now.AddMinutes(2).ToUniversalTime().ToString('o')
    Assert-Equal ((Test-AgentJob -Job $moved -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1)) -like '*not signed*') $true 'a changed start time is refused'
    Assert-Equal "$(Test-AgentFeature -Agent ([pscustomobject]@{ features = @('startAt') }) -Feature 'startAt')|$(Test-AgentFeature -Agent ([pscustomobject]@{ serial = 'x' }) -Feature 'startAt')" 'True|False' 'old agents do not report scheduled jobs'
    Remove-AgentJob -StatusFolder $status -Serial ABC123 -RequestId $later.id
    $job = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess { param($f, $a) }

    Remove-AgentJob -StatusFolder $status -Serial 'ABC123' -JobFileOnly
    Assert-Equal "$(Test-Path (Join-Path $jobDir 'job.json'))|$(Test-Path (Join-Path $jobDir 'boot.wim'))" 'False|True' 'the PC deletes the job file once taken'
    # A folder another PC made beforehand is never reused: the console makes it fresh.
    Set-Content -Path (Join-Path $jobDir 'planted.txt') -Value 'x'
    $job2 = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal (Test-Path (Join-Path $jobDir 'planted.txt')) $false 'the job folder is made fresh'
    Assert-Equal ($job2.id -ne $job.id) $true 'each job has its own id'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -SetFolderAccess { param($f, $a) Set-Content (Join-Path $f 'x') 'y' } } '*while it was made*' 'a file written into the folder while it was made stops the job'
    Assert-Equal (Get-AgentJob -StatusFolder $status -Serial ABC123).id $job2.id 'a failed staging attempt preserves the pending job'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim (Join-Path $root 'none.wim') -SetFolderAccess { param($f, $a) } } '*No network boot image*' 'no boot image, no job'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn ([pscustomobject]@{ serial = 'S1'; computerName = 'X' }) -BootWim $wim } '*no id*' 'an agent with no id gets no job'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal (Test-Path $jobDir) $false 'the console removes the job and its boot image'
    Assert-Equal ($null -eq (Get-AgentJob -StatusFolder $status -Serial 'To be filled by O.E.M.')) $true 'a shared serial never has a job'

    # Agent updates: the console's agent code (Get-AgentCodeHash of src) goes to an old agent as a signed update job.
    $code = Get-AgentCodeHash -Folder (Join-Path $repo 'src')
    Assert-Equal ($code -match '^[0-9A-F]{12}$') $true 'the agent code version is 12 hex digits'
    Assert-Equal (Get-AgentCodeHash -Folder (Join-Path $repo 'src')) $code 'the same files give the same version'
    Assert-Equal (Get-AgentCodeHash -Folder $root) '' 'a folder without the agent files has no version'
    $updJob = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action update -SourceDir (Join-Path $repo 'src') -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal (Get-AgentCodeHash -Folder (Join-Path $jobDir 'Agent')) $code 'the job carries the console''s agent'
    Assert-Equal $updJob.payloadSha256 (Get-AgentPayloadHash (Join-Path $jobDir 'Agent')) 'the agent files'' hash is signed'
    $readUpd = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readUpd -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes an update job the console signed'
    $j = $readUpd | ConvertTo-Json -Depth 4 | ConvertFrom-Json; $j.payloadSha256 = 'A' * 64
    Assert-Equal ((Test-AgentJob -Job $j -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1)) -like '*not signed*') $true 'other agent files than the console signed are refused'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    $agentText = Get-Content -Raw (Join-Path $repo 'src/ImagingAgent.ps1')

    $mk = { param($c, $online = $true) [pscustomobject]@{ serial = "S-$c"; computerName = "PC-$c"; agentId = 'a'; Online = $online; agentCode = $c } }
    $preUpdate = [pscustomobject]@{ serial = 'S-OLD'; computerName = 'PC-OLD'; agentId = 'a'; Online = $true }
    $sent = @{ 'S-111111111111' = $code }
    $pick = @(Select-AgentsToUpdate -CheckIns @((& $mk $code), (& $mk '111111111111'), (& $mk '222222222222'), (& $mk '333333333333' $false), $preUpdate) -CurrentCode $code -Sent $sent)
    Assert-Equal (($pick | ForEach-Object computerName) -join ',') 'PC-222222222222,PC-OLD' 'only online agents with other code, not sent yet'
    $busy = & $mk '444444444444'
    $busy | Add-Member -NotePropertyName job -NotePropertyValue @{ action = 'reimage'; state = 'Running' }
    $failedUpdate = & $mk '111111111111'
    $failedUpdate | Add-Member -NotePropertyName job -NotePropertyValue @{ action = 'update'; state = 'Failed' }
    $eligible = @(Select-AgentsToUpdate -CheckIns @($busy, $failedUpdate) -CurrentCode $code -Sent $sent)
    Assert-Equal ($eligible.serial -join ',') $failedUpdate.serial 'retry a failed agent update but leave an active reimage alone'
    Assert-Equal "$((Get-AgentVersionText -Agent (& $mk $code) -CurrentCode $code).Text)|$((Get-AgentVersionText -Agent (& $mk '222222222222') -CurrentCode $code).Text)|$((Get-AgentVersionText -Agent $preUpdate -CurrentCode $code).Text)" 'Up to date|Updating|Updating' 'the Agent version column: an agent without a code is updated too'
    $agentPs1Text = Get-Content -Raw (Join-Path $repo 'src/ImagingAgent.ps1')
    Assert-Equal ($agentPs1Text -match "(?s)function Invoke-UpdateJob.*?Copy-JobPayload.*?Get-AgentFileNames.*?schtasks /Run") $true 'the agent checks the new files, puts them in place and starts again'
    # Agents gone quiet for over a day (up to two weeks) show on the Dashboard.
    $seen = { param($n, $h) [pscustomobject]@{ computerName = $n; LastSeen = $now.AddHours(-$h) } }
    Assert-Equal ((Get-SilentAgents -CheckIns @((& $seen 'A' 2), (& $seen 'B' 30), (& $seen 'C' 400), (& $seen 'D' 50)) -Now $now | ForEach-Object computerName) -join ',') 'D,B' 'silent for over a day, oldest first; gone over two weeks is left out'

    # The agent puts the new results of a retried app on the Dashboard row (Publish-AppRetryResults).
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    $rec = [ordered]@{ id = 'ABC123'; serial = 'ABC123'; state = 'Warning'; percent = 100; warnings = @('Google Chrome failed (Failed)', 'Post-deploy checks: 1 failed')
        checks = @(@{ name = 'App: Google Chrome'; result = 'Failed'; detail = 'Failed: exit 1603' }, @{ name = 'App: Zoom'; result = 'Passed'; detail = 'Installed' }) }
    Set-StatusFixture (Join-Path $status 'ABC123.log') ($rec | ConvertTo-Json -Depth 5)
    $up = Update-DeployAppResults -StatusFolder $status -Id 'ABC123' -By 'the agent' -Results @([pscustomobject]@{ name = 'Google Chrome'; ok = $true; status = 'Installed'; message = 'exit 0' }) -Now $now
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'ABC123').Record
    Assert-Equal (@($saved.checks | Where-Object name -eq 'App: Google Chrome')[0].result) 'Passed' 'the app''s check passes now'
    Assert-Equal "$($saved.state)|$(@($saved.warnings).Count)" 'Succeeded|0' 'its warnings go, and the deployment is Succeeded again'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'ABC123.log')) -match 'Agent: Google Chrome installed') $true 'the live log says so'
    $null = Update-DeployAppResults -StatusFolder $status -Id 'ABC123' -By 'the agent' -Results @([pscustomobject]@{ name = 'Zoom'; ok = $false; status = 'Failed'; message = 'exit 1603' }) -Now $now
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'ABC123').Record
    Assert-Equal "$(@($saved.checks | Where-Object name -eq 'App: Zoom')[0].result)|$($saved.state)" 'Failed|Succeeded' 'a failed retry marks the app failed (the Dashboard shows Not ready from it)'
    Assert-Equal ($null -eq (Update-DeployAppResults -StatusFolder $status -Id 'NOPE' -By 'the agent' -Results @())) $true 'no status for the PC, nothing to update'

    # BitLocker turned on by a FIRSTLOGON task after first boot's checks (GWHZLG3): the agent's daily checks see it
    # and the result, the Dashboard row and deploy-result.json say it is on.
    $tool = Join-Path $root 'ToolDir'; New-Item -ItemType Directory -Path $tool -Force | Out-Null
    $resultTxt = Join-Path $root 'DeployResult.txt'
    $blChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' })
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    Import-Module (Join-Path $repo 'src/PostDeployChecks.psm1')
    $dep1 = [pscustomobject]@{ computerName = 'GWHZLG3'; maker = 'Dell Inc.'; model = 'Latitude 5521'; driverPack = 'Dell\Latitude 5521'; state = 'Succeeded' }
    Save-LocalDeployResult -Deploy $dep1 -Checks $blChecks -Fields @{ plan = @{ bitLocker = 'Report' } } -Path (Join-Path $tool 'deploy-result.json')
    [ordered]@{ id = 'GWHZLG3'; serial = 'GWHZLG3'; driverPack = 'Dell\Latitude 5521'; state = 'Warning'; warnings = @('Post-deploy checks: Warning 1/2: BitLocker'); checks = $blChecks } |
        ConvertTo-Json -Depth 5 | ForEach-Object { Set-StatusFixture (Join-Path $status 'GWHZLG3.log') $_ }
    Set-Content $resultTxt ("GWHZLG3 (Dell Inc. Latitude 5521) - Ready, with warnings: BitLocker`r`n" + ('  {0,-8} {1,-13} {2}' -f 'OK', 'Domain join', 'Joined') + "`r`n" + ('  {0,-8} {1,-13} {2}' -f 'WARNING', 'BitLocker', 'Off (FullyDecrypted)'))
    $off = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, (Get-BitLockerCheck -BitLocker ([pscustomobject]@{ VolumeStatus = 'FullyDecrypted'; ProtectionStatus = 'Off'; EncryptionPercentage = 0; Protectors = @() }))) }
    $on = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, (Get-BitLockerCheck -BitLocker ([pscustomobject]@{ VolumeStatus = 'FullyEncrypted'; ProtectionStatus = 'On'; EncryptionPercentage = 100; Protectors = @('Tpm', 'RecoveryPassword') }))) }
    $sync = @{ ToolDir = $tool; ResultPath = $resultTxt; StatusFolder = $status; Serial = 'GWHZLG3'; Now = $now }
    Assert-Equal @(Sync-AgentDeployChecks @sync -Run $off).Count 0 'still off: nothing changes'
    Assert-Equal (((Read-DeployStatusRecord -Folder $status -Id 'GWHZLG3').Record).state) 'Warning' 'the row still warns while it is off'
    $sync.StatusFolder = Join-Path $root 'unavailable'
    Assert-Throws { Sync-AgentDeployChecks @sync -Run $on } 'an unreachable share must leave the check pending'
    $sync.StatusFolder = $status
    $bl = @(Sync-AgentDeployChecks @sync -Run $on)[0]
    Assert-Equal "$($bl.result)|$($bl.detail)" 'Passed|On (Tpm, RecoveryPassword)' 'turned on by the task: the check passes'
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'GWHZLG3').Record
    Assert-Equal "$(@($saved.checks | Where-Object name -eq 'BitLocker')[0].result)|$($saved.state)|$(@($saved.warnings).Count)" 'Passed|Succeeded|0' 'the Dashboard row is Ready again'
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    $rows = @(Get-DeploymentStatus -Folder $status -Now $now | Where-Object Id -eq 'GWHZLG3')
    Assert-Equal $rows[0].Result 'Ready' 'the Dashboard result says Ready'
    $txt = Get-Content -Raw $resultTxt
    Assert-Equal ($txt -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'DeployResult.txt says Ready (the agent''s check-in result)'
    Assert-Equal (@((Get-Content -Raw (Join-Path $tool 'deploy-result.json') | ConvertFrom-Json).checks | Where-Object name -eq 'BitLocker')[0].result) 'Passed' 'deploy-result.json passes'
    Assert-Equal @(Sync-AgentDeployChecks -ToolDir (Join-Path $root 'NoResult') -ResultPath $resultTxt -Run $on).Count 0 'no deploy-result.json (a PC deployed before 2026-11-27): nothing to update'
    Assert-Equal @(Sync-AgentDeployChecks @sync -Run $on).Count 0 'once it passed, it is not checked again'

    # First boot could not reach the share (GWHZLG3, 2026-12-07: just joined to the domain, rights only after a
    # restart): the row stayed 'Waiting for first boot in Windows'. The agent sends first boot's result.
    $tool3 = Join-Path $root 'ToolDir3'; New-Item -ItemType Directory -Path $tool3 -Force | Out-Null
    $fbLog = Join-Path $root 'FirstBoot.log'; Set-Content $fbLog '2026-12-07 10:26:32 First boot finished'
    $fbChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' }, @{ name = 'App: Zoom'; result = 'Passed'; detail = 'exit 0' })
    $dep3 = [pscustomobject]@{ computerName = 'GWHZLG3'; state = 'Succeeded'; finished = $now.AddMinutes(-20).ToString('o') }
    Save-LocalDeployResult -Deploy $dep3 -Checks $fbChecks -Fields @{ status = [pscustomobject]@{ folder = $status; id = 'FB1' }; appResults = @([pscustomobject]@{ name = 'Zoom'; ok = $true; status = 'Installed' }) } -Path (Join-Path $tool3 'deploy-result.json')
    [ordered]@{ id = 'FB1'; serial = 'FB1'; state = 'Running'; phase = 'FirstBoot'; step = 'Waiting for first boot in Windows'; percent = 90; warnings = @(); started = $now.AddMinutes(-60).ToString('o') } |
        ConvertTo-Json -Depth 5 | ForEach-Object { Set-StatusFixture (Join-Path $status 'FB1.log') $_ }
    $fb = @{ ToolDir = $tool3; StatusFolder = $status; Serial = 'FB1'; LogPath = @($fbLog); Now = $now }
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Sent' 'first boot''s result is sent'
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'FB1').Record
    Assert-Equal "$($saved.state)|$($saved.percent)|$($saved.step)|$(@($saved.checks).Count)" 'Warning|100|Deployment complete|3' 'the row is finished, with first boot''s checks'
    Assert-Equal (@($saved.warnings) -join ';') 'Post-deploy checks: Warning 2/3: BitLocker' 'and its warning'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'FB1.log')) -match 'First boot finished') $true 'the live log gets FirstBoot.log'
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Done' 'sent once: a finished row is left alone'
    [ordered]@{ id = 'FB1'; serial = 'FB1'; state = 'Running'; phase = 'WinPE'; started = $now.AddMinutes(-5).ToString('o') } | ConvertTo-Json | ForEach-Object { Set-StatusFixture (Join-Path $status 'FB1.log') $_ }
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Done' 'a new deploy started after first boot finished: not touched'
    Assert-Equal (((Read-DeployStatusRecord -Folder $status -Id 'FB1').Record).phase) 'WinPE' 'the new deploy''s row is unchanged'
    Remove-Item (Join-Path $status 'FB1.log')
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'NoRow' 'no row for this PC: nothing to send'
    Assert-Equal (Sync-AgentFirstBootReport -ToolDir (Join-Path $root 'NoResult') -StatusFolder $status -Serial 'FB1') 'Done' 'no deploy-result.json: nothing to send'
    $agentScript = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.ps1'))
    Assert-Equal ($agentScript -match 'Send-FirstBootReport\s*\r?\n\s*Invoke-SlowRound' -or $agentScript -match '\{ Send-FirstBootReport \}') $true 'the agent sends it once it has checked in'

    # Every check again once a day while one did not pass (Test-Deployment.ps1 by hand before 2026-12-06).
    $tool3 = Join-Path $root 'ToolDir3'; New-Item -ItemType Directory -Path $tool3 -Force | Out-Null
    $txt3 = Join-Path $root 'DeployResult3.txt'
    $dep2 = [pscustomobject]@{ computerName = 'GWHZLG3'; maker = 'Dell Inc.'; model = 'Latitude 5521'; driverPack = 'Dell\Latitude 5521'; state = 'Succeeded' }
    $drvChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'Device drivers'; result = 'Warning'; detail = '1 device without a driver' })
    Save-LocalDeployResult -Deploy $dep2 -Checks $drvChecks -Fields @{ plan = @{ drivers = $true } } -Path (Join-Path $tool3 'deploy-result.json')
    [ordered]@{ id = 'GWHZLG3'; serial = 'GWHZLG3'; state = 'Warning'; warnings = @('Post-deploy checks: Warning 1/2: Device drivers'); checks = $drvChecks } |
        ConvertTo-Json -Depth 5 | ForEach-Object { Set-StatusFixture (Join-Path $status 'GWHZLG3.log') $_ }
    $same = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, [pscustomobject]@{ name = 'Device drivers'; result = 'Warning'; detail = '1 device without a driver' }) }
    $fixed = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, [pscustomobject]@{ name = 'Device drivers'; result = 'Passed'; detail = 'Every device has a driver' }) }
    $re = @{ ToolDir = $tool3; ResultPath = $txt3; StatusFolder = $status; Serial = 'GWHZLG3'; Now = $now }
    Assert-Equal @(Sync-AgentDeployChecks @re -Run $same).Count 0 'nothing changed: nothing written'
    $ch = @(Sync-AgentDeployChecks @re -Run $fixed)
    Assert-Equal "$($ch.Count)|$($ch[0].name)|$($ch[0].result)" '1|Device drivers|Passed' 'only the check that changed'
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'GWHZLG3').Record
    Assert-Equal "$($saved.state)|$(@($saved.warnings).Count)" 'Succeeded|0' 'the Dashboard row is Ready again'
    Assert-Equal ((Get-Content -Raw $txt3) -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'DeployResult.txt says Ready'
    Assert-Equal @(Sync-AgentDeployChecks @re -Run $fixed).Count 0 'everything passes: not run again'
    # Results only first boot writes never change here: alone, they don't make the agent run the checks again.
    $fbOnly = @($drvChecks[0], @{ name = 'BitLocker backup'; result = 'Failed'; detail = 'Required recovery key backup failed' },
        @{ name = 'Enable local Administrator'; result = 'Failed'; detail = 'net user failed' }, @{ name = 'Task: Rename'; result = 'Failed'; detail = 'exit 1' })
    Save-LocalDeployResult -Checks $fbOnly -Path (Join-Path $tool3 'deploy-result.json')
    Assert-Equal @(Sync-AgentDeployChecks @re -Run ([pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Failed'; detail = 'should not run' }) })).Count 0 'only first-boot results failed: the checks are not run again'
    Save-LocalDeployResult -Checks @($drvChecks) -Path (Join-Path $tool3 'deploy-result.json')
    $incomplete = [pscustomobject]@{ name = 'Deployment verification'; result = 'Failed'; detail = 'Incomplete' }
    Assert-Equal (Get-DeployResultSummary -Deploy $dep2 -Checks @($incomplete)).Result 'NotReady' 'failed verification alone prevents Ready'
    $saved.checks = @($incomplete)
    $saved | Add-Member -NotePropertyName driverPack -NotePropertyValue $dep2.driverPack -Force
    $saved | ConvertTo-Json -Depth 5 | ForEach-Object { Set-StatusFixture (Join-Path $status 'GWHZLG3.log') $_ }
    $dashboard = { Get-DeploymentStatus -Folder $status -Now $now | Where-Object Serial -eq 'GWHZLG3' }
    Assert-Equal (& $dashboard).ResultState 'NotReady' 'incomplete verification with a driver pack blocks Ready on the Dashboard'
    Save-LocalDeployResult -Checks @($incomplete) -Path (Join-Path $tool3 'deploy-result.json')
    Assert-Equal @(Sync-AgentDeployChecks @re -Run ([pscustomobject]@{ Results = @() })).Count 0 'empty retry cannot clear incomplete verification'
    $changed = @(Sync-AgentDeployChecks @re -Run $fixed)
    Assert-Equal ($changed | Where-Object name -eq 'Deployment verification').result 'Passed' 'a completed retry resolves verification'
    Assert-Equal (& $dashboard).ResultState 'Ready' 'a successful verification retry also updates the Dashboard'
    Assert-Equal ((Get-Content -Raw $txt3) -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'verified result is Ready again'
    $agentScript = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/ImagingAgent.ps1')
    Assert-Equal ($agentScript -match '(?s)nextRecheck = \(Get-Date\)\.AddHours\(24\).{0,80}Sync-AgentDeployChecks.{0,300}Get-AgentRecheckHours.{0,200}AddMinutes\(10\).{0,40}AddHours\(\$hours\)') $true 'the agent runs them once a day, or every 10 minutes while BitLocker has not passed'
    $tool4 = Join-Path $root 'Recheck'; New-Item -ItemType Directory -Path $tool4 -Force | Out-Null
    $deployed = [pscustomobject]@{ computerName = 'PC1'; started = (Get-Date).AddHours(-2).ToString('o') }
    Save-LocalDeployResult -Deploy $deployed -Checks @([pscustomobject]@{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' }) -Path (Join-Path $tool4 'deploy-result.json')
    Assert-Equal (Get-AgentRecheckHours -ToolDir $tool4) 1 'BitLocker not passed yet: the short re-check (every 10 minutes)'
    Assert-Equal (Get-AgentRecheckHours -ToolDir $tool4 -Now (Get-Date).AddHours(23)) 24 'BitLocker still not passed a day after the deploy (no TPM): once a day again'
    Assert-Equal ($agentScript -match 'nextRecheck = if \(.{0,30}Get-AgentRecheckHours.{0,30}\) -eq 1\) \{ \(Get-Date\)\.AddMinutes\(10\) \}') $true 'BitLocker not passed yet: the first re-check is 10 minutes after the agent starts, not an hour'
    Save-LocalDeployResult -Checks @([pscustomobject]@{ name = 'BitLocker'; result = 'Passed'; detail = 'On' }, [pscustomobject]@{ name = 'Device drivers'; result = 'Warning'; detail = 'x' }) -Path (Join-Path $tool4 'deploy-result.json')
    Assert-Equal (Get-AgentRecheckHours -ToolDir $tool4) 24 'other warnings: once a day'

    # A successful app retry with a disconnected share must outlive the local failure it cleared.
    $runA = [pscustomobject]@{ started = $now.AddHours(-1).ToString('o'); computerName = 'PC1'; state = 'Succeeded' }
    $failedApp = [pscustomobject]@{ name = 'App: Zoom'; result = 'Failed'; detail = 'Installer failed' }
    $okApp = [pscustomobject]@{ name = 'Zoom'; ok = $true; status = 'Installed'; message = 'OK' }
    $retryData = Join-Path $tool3 'deploy-result.json'
    $retryRow = Join-Path $status 'APP1.log'
    $retryPlan = [pscustomobject]@{ deploy = $runA; status = @{ id = 'APP1'; folder = (Join-Path $root 'offline') } }
    Save-LocalDeployResult -Deploy $runA -Checks @($failedApp) -Fields @{ status = $retryPlan.status } -Path $retryData
    [ordered]@{ id = 'APP1'; started = $runA.started; state = 'Warning'; checks = @($failedApp); warnings = @('Zoom failed'); checkResult = 'Failed' } |
        ConvertTo-Json -Depth 5 | ForEach-Object { Set-StatusFixture $retryRow $_ }
    Publish-AppRetryResults -Plan $retryPlan -Results @($okApp) -DataPath $retryData -ResultPath $txt3
    Assert-Equal (Read-LocalDeployResult -Path $retryData).pendingAppResults[0].name 'Zoom' 'the successful retry waits for a share acknowledgement'
    $null = Sync-AgentDeployChecks -ToolDir $tool3 -StatusFolder $status -Serial APP1 -ResultPath $txt3
    $saved = (Read-DeployStatusRecord -Folder $status -Id 'APP1').Record
    Assert-Equal "$($saved.state)|$($saved.checkResult)|$($saved.checkSummary)" 'Succeeded|Passed|Passed 1/1' 'the retry reaches the share even when all local checks pass'
    Assert-Equal @((Read-LocalDeployResult -Path $retryData).pendingAppResults).Count 0 'acknowledged retries leave the queue'
    $runB = [pscustomobject]@{ started = $now.ToString('o'); computerName = 'PC1'; state = 'Running' }
    $runB | ConvertTo-Json | ForEach-Object { Set-StatusFixture $retryRow $_ }
    $oldText = Get-Content -Raw $retryRow
    $null = Update-DeployAppResults -StatusFolder $status -Id APP1 -Results @($okApp) -Deploy $runA
    Assert-Equal (Get-Content -Raw $retryRow) $oldText 'a delayed result cannot modify a later deployment'
    Save-LocalDeployResult -Deploy $runB -Checks @($failedApp) -Path $retryData
    Publish-AppRetryResults -Plan $retryPlan -Results @($okApp) -DataPath $retryData -ResultPath $txt3
    $local = Read-LocalDeployResult -Path $retryData
    Assert-Equal "$($local.checks[0].result)|$($local.status.id)" 'Failed|' 'a new local deployment rejects the previous retry and its status destination'

    # Where a new PC's agent checks in: the folder WinPE reported to, or for a USB deploy that could not reach the
    # share (status kept on the stick), the share's Status folder from the settings.
    $shareSettings = [pscustomobject]@{ share = [pscustomobject]@{ path = '\\srv\Deploy\' } }
    Assert-Equal (Get-AgentStatusFolder -StatusTarget ([pscustomobject]@{ Unc = '\\srv\Deploy\Status'; Local = 'R:\' }) -Settings $shareSettings) '\\srv\Deploy\Status' 'the folder WinPE reported to'
    Assert-Equal (Get-AgentStatusFolder -StatusTarget ([pscustomobject]@{ Unc = $null; Local = 'E:\Status' }) -Settings $shareSettings) '\\srv\Deploy\Status' 'a USB deploy that could not reach the share still gets the agent'
    Assert-Equal (Get-AgentStatusFolder -StatusTarget $null -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = '\\deploy-server\Deploy' } })) '' 'the shipped example share is no share'
    Assert-Equal (Get-AgentStatusFolder -StatusTarget $null -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = '' } })) '' 'USB only, no share: no agent'

    # agent.json and the task.
    $cfg = New-AgentConfig -StatusFolder '\\server\Deploy\Status' -PublicKeys @($public, '') -CheckInSeconds 0
    Assert-Equal "$($cfg.checkInSeconds)|$(@($cfg.publicKeys).Count)" '10|1' 'agent.json: at least 10 seconds, empty keys left out'

    $agentScript = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.ps1'))
    $consoleText = (Get-ConsoleCode)
    Assert-Equal ($consoleText -notmatch 'mstsc|RemoteSupport|MeshCentral|BtnAdSupport|BtnDashSupport') $true 'no remote access code in the console'
    $module = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.psm1'))
    Assert-Equal ($module -match 'fDenyTSConnections -Value 0|-Name Shadow -Value') $false 'the agent never turns Remote Desktop on'
    $xml = [xml](Get-AgentTaskXml)
    Assert-Equal $xml.Task.Principals.Principal.UserId 'S-1-5-18' 'the task runs as SYSTEM'
    Assert-Equal $xml.Task.Settings.MultipleInstancesPolicy 'IgnoreNew' 'a second start while it runs is ignored'
    Assert-Equal $xml.Task.Settings.ExecutionTimeLimit 'PT0S' 'it keeps running'
    Assert-Equal ($null -ne $xml.Task.Triggers.BootTrigger) $true 'it starts with Windows'
    Assert-Equal $xml.Task.Triggers.TimeTrigger.Repetition.Interval 'PT15M' 'and is started again every 15 minutes if it stopped'
    Assert-Equal ($xml.Task.Actions.Exec.Arguments -match 'C:\\ProgramData\\ImagingTool\\Agent\\ImagingAgent\.ps1') $true 'it runs the agent from ProgramData'
    foreach ($f in Get-AgentFileNames) { Assert-Equal (Test-Path (Join-Path $repo "src/$f")) $true "the agent file $f exists" }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

# The share's rights: the agents write as their computer accounts (Domain Computers).
Assert-Equal (Get-DomainComputersSid 'S-1-5-21-111-222-333-1104') 'S-1-5-21-111-222-333-515' 'Domain Computers by SID, from any account of the domain'
Assert-Throws { Get-DomainComputersSid 'S-1-5-18' } 'a local account gives no domain'
$shares = @{ imager = 'C:\imager'; 'ADMIN$' = 'C:\Windows' }
$r = Resolve-LocalSharePath -Unc '\\IMAGER\imager\Status' -Shares $shares -ThisPC 'IMAGER'
Assert-Equal "$($r.Share)|$($r.Path)" 'imager|C:\imager\Status' 'a share on this PC gives its local folder'
Assert-Equal (Resolve-LocalSharePath -Unc '\\imager.boreal.local\imager\Status' -Shares $shares -ThisPC 'IMAGER').Path 'C:\imager\Status' 'by full name too'
Assert-Equal ($null -eq (Resolve-LocalSharePath -Unc '\\FILES01\imager\Status' -Shares $shares -ThisPC 'IMAGER')) $true 'a share on another server is left alone'
Assert-Equal ($null -eq (Resolve-LocalSharePath -Unc '\\IMAGER\other\Status' -Shares $shares -ThisPC 'IMAGER')) $true 'an unknown share is left alone'

# Why an agent did not check in, from its log.
Assert-Equal (Get-AgentLogProblem -Lines @() -TaskState 'Ready' -TaskResult '0x1') 'The agent never started (task Ready, last result 0x1)' 'no log: it never started'
Assert-Equal (Get-AgentLogProblem -Lines @() ) 'The agent never started (no task ImagingTool\Agent)' 'no log and no task'
$denied = @('2026-11-25 13:30:01 Agent started: GWHZLG3, serial GWHZLG3', '2026-11-25 13:30:02 Could not check in to \\IMAGER\imager\Status: Access to the path is denied.')
Assert-Equal ((Get-AgentLogProblem -Lines $denied) -like "The PC's computer account may not write to the share: Could not check in*") $true 'access denied: the share''s rights'
Assert-Equal (Get-AgentLogProblem -Lines @('2026-11-25 13:30:01 The BIOS serial ''0'' is not unique to this PC: the agent can''t check in. It stops.')) "The BIOS serial '0' is not unique to this PC: the agent can't check in. It stops." 'the line that says why it stopped'
Assert-Equal (Get-AgentLogProblem -Lines @('2026-11-25 13:30:01 Agent started: X')) 'Last agent log line: Agent started: X' 'otherwise its last line'
$install = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Install-RemoteAgent.ps1')
Assert-Equal ($install -match 'Grant-StatusFolderAccess -StatusFolder \$StatusFolder') $true 'Install agent gives Domain Computers their rights on the Status folder first'
Assert-Equal ($install -match 'Get-RemoteAgentProblem') $true 'and reads the agent''s log when it does not check in'
Assert-Equal (Get-AgentLogProblem -State ([pscustomobject]@{ Lines = @(); State = 'Ready'; Result = '0x1' })) 'The agent never started (task Ready, last result 0x1)' 'the state read on the PC gives the same reason'
Assert-Equal "$($install -match '-ScriptBlock \(Get-AgentStateScript\)')|$($install -match 'Get-AgentLocalState')" 'True|True' 'both installs (over the network and -Here) read the agent''s log and task the same way'
$cmd = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Install-Agent.cmd')
Assert-Equal ($cmd -match 'Install-RemoteAgent\.ps1" -Here') $true 'Install-Agent.cmd runs the one installer with -Here'
Assert-Equal ((Get-AgentStateScript).ToString() -match 'ImagingAgent\.log' -and (Get-AgentStateScript).ToString() -notmatch 'Get-Agent') $true 'the state script uses nothing from the module (it runs on the PC)'

# The local channel: the agent restarts its own PC into WinPE with the console's steps.
Import-Module (Join-Path $repo 'src/RemoteReimage.psm1') -Force
$ch = Open-RemoteChannel -ComputerName 'PC01' -Method Local
Assert-Equal (@(Invoke-RemoteChannel -Channel $ch -ArgumentList 2, @('a', 'b') -ScriptBlock { param($n, $list) "$n $($list.Count)" })[0]) '2 2' 'the local channel runs the script block here with its arguments'
$tmp = [IO.Path]::GetTempFileName()
Copy-ToRemoteChannel -Channel $ch -Path $tmp -Destination "$tmp.copy"
Assert-Equal (Test-Path "$tmp.copy") $true 'and copies files here'
Remove-Item $tmp, "$tmp.copy" -Force

# How the rest of the tool uses it.
$agentPs1 = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/ImagingAgent.ps1')
Assert-Equal ($agentPs1 -match '(?s)while \(\$true\) \{\s*#[^\n]*\n\s*try \{') $true 'an error in one round never stops the agent'
Assert-Equal ($agentPs1 -match 'Test-AgentJob') $true 'the agent checks every job before running it'
Assert-Equal ($agentPs1 -match "Invoke-LocalDiskBoot[^\r\n]+-Method Local") $true 'a reimage job restarts the PC into WinPE through the local channel'
Assert-Equal ($agentPs1 -match 'bootWimSha256') $true 'the boot image is checked against the signed checksum'
Assert-Equal ($agentPs1 -match '(?s)function Copy-JobPayload.*?Get-AgentPayloadHash.*?payloadSha256.*?throw') $true 'the files of an update job are checked against the signed hash'
Assert-Equal ($agentPs1 -match 'Global\\ImagingToolAgent') $true 'one agent at a time'
$deploy = Get-DeployImageCode
Assert-Equal ($deploy -match '(?s)Get-AgentStatusFolder -StatusTarget \$statusTarget.{0,80}Copy-AgentToImage -StatusFolder \$agentStatus') $true 'deploy puts the agent on every PC when a share is set, USB deploys too'
Assert-Equal ($deploy -match "(?s)function Copy-AgentToImage.*?Protect-StagedItem -Path \`$dir -Folder.*?Get-AgentFileNames") $true 'its folder is limited to administrators before the files go in'
$firstBoot = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/FirstBoot.ps1')
Assert-Equal ($firstBoot -match '(?s)Agent\\ImagingAgent\.ps1.{0,200}-File \$agentScript -Register') $true 'first boot makes the agent''s task'
$media = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($media -match 'agent-public-key\.xml') $true 'the build puts the console''s public key in boot.wim'
$start = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Start-RemoteReimage.ps1')
Assert-Equal ($start -match 'New-AgentJob' -and $start -notmatch 'Invoke-LocalDiskBoot|Get-RemoteComputerInfo|Start-PcOverNetwork') $true 'reimage goes through the agent only, never over WinRM or the admin share'
Assert-Equal ($start -match "Not reimaged: it has no agent") $true 'a PC without an agent is skipped, with nothing changed on it'
$console = (Get-ConsoleCode)
Assert-Equal ($console -match 'Start-AgentInstall -Rows \$noAgent') $true 'Reimage installs the agent again first on a PC whose agent has another key'
Assert-Equal ($console -match '\$rows = @\(\$rows \| Where-Object \{ \$_\.HasAgent \}\)') $true 'Reimage leaves out a PC whose agent is not checking in now'
Assert-Equal ($console -match 'if \(\$script:bootBuilding -or \$p\.WaitingAgent\) \{ return \}') $true 'and starts the reimage only once the agent install and the boot image build are both done'
Assert-Equal ($console -match 'Find-AgentCheckIn -(?:CheckIns|Index) \$\w+ -ComputerName \$_\.Name; \$a -and \$a\.Online') $true 'only the PCs whose agent checks in then are reimaged'
Assert-Equal ($console -match '\$row\.Address = \$name' -and $console -notmatch '\$row\.Address = [^\r\n]*ipAddress') $true 'Computers rows are reached by name, never by the IP a check-in reports (credentials never go to it)'
Assert-Equal ($console -match 'function Get-AgentComputerRows' -and $console -match '\$script:computerRows = @\(Get-AgentComputerRows \$checkIns\)') $true 'the Computers tab lists the PCs whose agent checks in'
Assert-Equal ($console -match 'ActiveDirectory|Get-AdComputers|Search-AdComputers|TxtAdServer') $false 'and nothing reads Active Directory (Patrick, 2026-12-11)'
Assert-Equal (Test-Path -LiteralPath (Join-Path $repo 'src/ActiveDirectory.psm1')) $false 'the Active Directory module is gone'
Assert-Equal "$(ConvertTo-ComputerOU 'CN=PC01,OU=Laptops,OU=Sales,DC=corp,DC=local')|$(ConvertTo-ComputerOU 'CN=PC02,CN=Computers,DC=corp,DC=local')|$(ConvertTo-ComputerOU '')" 'OU=Laptops,OU=Sales,DC=corp,DC=local||' 'the agent reports the OU its PC is in (not the Computers container)'
Assert-Equal "$(ConvertTo-ComputerOU 'CN=PC\,3,OU=Smith\, John,DC=corp,DC=local')" 'OU=Smith\, John,DC=corp,DC=local' 'an escaped comma stays in its part'
Assert-Equal ((New-AgentCheckIn -Identity ([pscustomobject]@{ serial = 'OU1' }) -AgentId 'a' -OU 'OU=Lab,DC=corp,DC=local').ou) 'OU=Lab,DC=corp,DC=local' 'the check-in carries it'
Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $repo 'src/ImagingAgent.ps1')) -match '-OU \(Get-AgentComputerOU\)') $true 'the agent sends it with every check-in'
Assert-Equal ($console -match 'ou = \$_\.JoinOU') $true 'Reimage joins the PC back into that OU'
Assert-Equal ($console -match "'-StatusFolder'.*'-KeyRoot'") $true 'the console tells the reimage where the agents check in and which key signs'
Assert-Equal ($console -match 'Install-RemoteAgent\.ps1') $true 'Reinstall agent puts it on a PC again'
$xaml = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/MainWindow.xaml')
Assert-Equal ($xaml -match 'Header="Agent" Binding="\{Binding Agent\}"') $true 'the Computers grid has an Agent column'
Assert-Equal ($xaml -match 'Header="(Online|Agent version)"') $false 'and no Online or Agent version column: the Agent column says it all'
Assert-Equal ($xaml -match 'Header="Last seen" Binding="\{Binding LastSeenText\}"') $true 'the Dashboard has a Last seen column'

# Every tool function the agent scripts call is there after the modules they import: a module's own imports stay
# inside it (GWHZLG3's reimage job: "Invoke-LocalDiskBoot is not recognized").
$toolFunctions = @{}
foreach ($m in Get-ChildItem (Join-Path $repo 'src') -Filter *.psm1) {
    foreach ($x in [regex]::Matches([IO.File]::ReadAllText($m.FullName), '(?m)^function\s+([\w-]+)')) { $toolFunctions[$x.Groups[1].Value] = $m.Name }
}
foreach ($s in @(@{ File = 'src/ImagingAgent.ps1'; Modules = @('ScriptLog.psm1', 'JsonFile.psm1', 'RemoteReimage.psm1', 'DeployStatus.psm1', 'ImagingAgent.psm1', 'AppPack.psm1') },
                 @{ File = 'src/Install-RemoteAgent.ps1'; Modules = @('JsonFile.psm1', 'RemoteReimage.psm1', 'ImagingAgent.psm1', 'BuildSteps.psm1') })) {
    $text = [IO.File]::ReadAllText((Join-Path $repo $s.File))
    foreach ($m in $s.Modules) { Assert-Equal ($text -match [regex]::Escape("'$m'")) $true "$($s.File) imports $m" }
    $ast = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
    $own = @($ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object Name)
    $called = @($ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } |
        Where-Object { $_ -and $toolFunctions.ContainsKey($_) -and $own -notcontains $_ } | Select-Object -Unique)
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Paths, $Names)
        foreach ($p in $Paths) { Import-Module $p -Force }
        @($Names | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
    }).AddArgument(@($s.Modules | ForEach-Object { Join-Path $repo "src/$_" })).AddArgument($called)
    $missing = @($ps.Invoke()); $ps.Dispose()
    Assert-Equal ($missing -join ', ') '' "$($s.File) can call every tool function it uses ($($called.Count))"
}

# Deleting or stopping something that may not be there, in a script block the Local and Smb channels run under
# ErrorAction Stop: PowerShell 5.1 turns the tool's error text into a terminating error, so each one sits in a try
# (D2J14HL3, Install-Agent.cmd on a PC with no agent task yet: "Le fichier specifie est introuvable").
foreach ($f in 'src/ImagingAgent.psm1', 'src/RemoteReimage.psm1') {
    $bad = @([IO.File]::ReadAllLines((Join-Path $repo $f)) | Where-Object {
        $_ -match '&\s*(schtasks|bcdedit)\.exe' -and $_ -match '/(Delete|delete|End)\b' -and $_ -match 'Out-Null' -and $_ -notmatch 'try \{' })
    Assert-Equal ($bad -join ' / ') '' "$f ignores a missing task or boot entry without stopping"
}

# WinPE and Windows PowerShell 5.1 read these files: ASCII only.
foreach ($f in 'src/ImagingAgent.psm1', 'src/ImagingAgent.ps1', 'src/Install-RemoteAgent.ps1', 'src/Install-Agent.cmd') {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $repo $f))
    Assert-Equal (@($bytes | Where-Object { $_ -gt 127 }).Count) 0 "$f is ASCII"
}

# Agent update, all files or none (2026-12-15 list, item 14).
$upd = Join-Path ([IO.Path]::GetTempPath()) "AgentUpdate-$([guid]::NewGuid().ToString('N'))"
try {
    $newDir = New-Item -ItemType Directory -Path (Join-Path $upd 'new') -Force
    $liveDir = New-Item -ItemType Directory -Path (Join-Path $upd 'live') -Force
    foreach ($n in 'a.ps1', 'b.psm1') { Set-Content -LiteralPath (Join-Path $newDir $n) -Value "new $n"; Set-Content -LiteralPath (Join-Path $liveDir $n) -Value "old $n" }
    Install-AgentFiles -Source $newDir -Destination $liveDir -Names 'a.ps1', 'b.psm1'
    Assert-Equal "$((Get-Content -LiteralPath (Join-Path $liveDir 'a.ps1')))|$((Get-Content -LiteralPath (Join-Path $liveDir 'b.psm1')))|$(@(Get-ChildItem -LiteralPath $liveDir).Count)" 'new a.ps1|new b.psm1|2' 'agent update: every file replaced, nothing left over'
    foreach ($n in 'a.ps1', 'b.psm1') { Set-Content -LiteralPath (Join-Path $liveDir $n) -Value "old $n" }
    Remove-Item -LiteralPath (Join-Path $newDir 'b.psm1')
    Assert-Throws { Install-AgentFiles -Source $newDir -Destination $liveDir -Names 'a.ps1', 'b.psm1' } '*' 'agent update: a missing new file fails'
    Assert-Equal "$((Get-Content -LiteralPath (Join-Path $liveDir 'a.ps1')))|$(@(Get-ChildItem -LiteralPath $liveDir).Count)" 'old a.ps1|2' 'agent update: and leaves the old agent whole'
    Set-Content -LiteralPath (Join-Path $newDir 'b.psm1') -Value 'new b.psm1'
    New-Item -ItemType Directory -Path (Join-Path $liveDir 'b.psm1.old') -Force | Out-Null   # b.psm1 can't be set aside: a.ps1 is already swapped
    Assert-Throws { Install-AgentFiles -Source $newDir -Destination $liveDir -Names 'a.ps1', 'b.psm1' } '*' 'agent update: a file that cannot be swapped fails'
    Assert-Equal "$((Get-Content -LiteralPath (Join-Path $liveDir 'a.ps1')))|$((Get-Content -LiteralPath (Join-Path $liveDir 'b.psm1')))" 'old a.ps1|old b.psm1' 'agent update: every file is the old one again'
    Set-Content -LiteralPath (Join-Path $newDir 'added.psm1') -Value 'added in the new release'
    Assert-Throws { Install-AgentFiles -Source $newDir -Destination $liveDir -Names 'added.psm1', 'a.ps1', 'b.psm1' } '*' 'fail after adding a new file and swapping an existing one'
    Assert-Equal (Test-Path (Join-Path $liveDir 'added.psm1')) $false 'rollback removes files the old release did not contain'
    # Simulate a process exit between two replacements, before the catch block could run.
    Copy-Item (Join-Path $liveDir 'a.ps1') (Join-Path $liveDir 'a.ps1.old')
    Copy-Item (Join-Path $newDir 'a.ps1') (Join-Path $liveDir 'a.ps1') -Force
    Copy-Item (Join-Path $newDir 'added.psm1') (Join-Path $liveDir 'added.psm1')
    @{ files = @('added.psm1', 'a.ps1', 'b.psm1'); added = @('added.psm1') } | ConvertTo-Json | Set-Content (Join-Path $liveDir 'update.pending.json')
    Assert-Equal (Restore-AgentFiles -Destination $liveDir) $true 'the next start recovers the unfinished agent update'
    Assert-Equal "$((Get-Content (Join-Path $liveDir 'a.ps1')))|$(Test-Path (Join-Path $liveDir 'added.psm1'))" 'old a.ps1|False' 'recovery restores the previous file set'
    Assert-Equal (Restore-AgentFiles -Destination $liveDir) $false 'a completed recovery is not repeated'
} finally { Remove-Item -LiteralPath $upd -Recurse -Force -ErrorAction SilentlyContinue }

# Check-ins every 30 s read the Windows name and start time once an hour, not every time (Get-OsInfo in ImagingAgent.ps1).
$agentText = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.ps1'))
$at = $agentText.IndexOf('$script:osInfo = $null'); $end = $agentText.IndexOf('function Send-CheckIn', $at)
$script:osReads = 0
function Get-CimInstance { param([string]$ClassName) $script:osReads++; [pscustomobject]@{ Caption = 'Windows 11 Pro'; Version = '10.0.26200'; LastBootUpTime = [datetime]'2026-12-18 08:00' } }
. ([scriptblock]::Create($agentText.Substring($at, $end - $at)))
$first = Get-OsInfo; $null = Get-OsInfo; $null = Get-OsInfo
Assert-Equal "$($first.Name)|$script:osReads" 'Windows 11 Pro 10.0.26200|1' 'agent: Windows info read once for several check-ins'
$script:osInfoRead = (Get-Date).AddMinutes(-61)
$null = Get-OsInfo
Assert-Equal $script:osReads 2 'agent: read again after an hour'
Remove-Item Function:\Get-CimInstance
$send = $agentText.Substring($end, $agentText.IndexOf("`n}", $end) - $end)
Assert-Equal ($send -match 'Win32_OperatingSystem|Win32_LogicalDisk') $false 'agent: no OS or disk WMI query at each check-in'

Complete-Tests 'All agent tests passed.'
