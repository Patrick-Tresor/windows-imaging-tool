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
    $identity = [pscustomobject]@{ serial = 'abc123'; uuid = '4C4C4544-0001'; maker = 'Dell Inc.'; model = 'Latitude 5521'; firmware = 'UEFI'; firmwareFrom = 'bcdedit' }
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
    Assert-Equal "$($fast.checkInSeconds)|$($fast.checkInMinutes)" '30|1' 'an agent checks in every 30 s (1 min for a console from before)'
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
    $older.PSObject.Properties.Remove('checkInSeconds'); $older.checkInMinutes = 5
    Save-AgentCheckIn -StatusFolder $status -Record $older
    Assert-Equal ((Get-AgentCheckIns -StatusFolder $status -Now $now.AddMinutes(15)) | Where-Object computerName -eq 'PC04').Online $true 'an agent from before (every 5 min): still online after 15 min'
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
    Assert-Equal ($consoleScript -match 'Test-AgentFolderChanged' -and $consoleScript -match 'GridAd\.Items\.Refresh\(\)') $true 'the console refreshes the Computers tab when an agent checks in'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddSeconds(30)) 'Just now' 'just now'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddSeconds(90)) '1 min ago' 'a minute ago'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddHours(3)) '3 h ago' 'hours'
    Assert-Equal (Format-AgentLastSeen -LastSeen $now -Now $now.AddDays(1).AddHours(-1)) "Yesterday 15:00" 'yesterday'

    # The Computers tab's one Agent column: a PC whose WinRM and file sharing are blocked is reimaged through its agent.
    $view = Get-AgentRowView -Check ([pscustomobject]@{ Online = $false; State = 'No access'; Detail = 'blocks WinRM' }) -Agent $pc1 -Name 'PC01'
    Assert-Equal $view.Agent 'Agent old, seen 4 min ago' 'an agent from before updates: old (Install agent once), and when it last checked in'
    Assert-Equal ($view.AgentDetail -match 'Staff-W11' -and $view.AgentDetail -match 'Result: Ready' -and $view.AgentDetail -match 'blocks WinRM') $true 'the tooltip has the image, the deploy result and the network check'
    $pc1v = $pc1.PSObject.Copy(); $pc1v.agentVersion = 'v1.35'; $pc1v | Add-Member -NotePropertyName agentCode -NotePropertyValue 'c1' -Force
    Assert-Equal (Get-AgentRowView -Check $null -Agent $pc1v -Name 'PC01' -CurrentCode 'c1').Agent 'v1.35, seen 4 min ago' 'the Agent column: its version (v1.x) and when it last checked in'
    Assert-Equal (Get-AgentRowView -Check $null -Agent $pc1v -Name 'PC01' -CurrentCode 'c2').Agent 'v1.35 updating, seen 4 min ago' 'an agent the console is updating'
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
    $view = Get-AgentRowView -Check $null -Agent $pcKey -Name 'PC01' -CurrentCode 'c2' -KeyId 'bbbbbbbbbbbb'
    Assert-Equal $view.Agent 'v1.35 other key, seen 4 min ago' 'the Agent column says the agent has another console key'
    Assert-Equal ($view.AgentDetail -match 'another console key') $true 'and the tooltip says what to do'
    Assert-Equal (Get-AgentRowView -Check $null -Agent $pcKey -Name 'PC01' -CurrentCode 'c1' -KeyId 'aaaaaaaaaaaa').Agent 'v1.35, seen 4 min ago' 'an agent with this console key'
    $consoleText = (Get-ConsoleCode)
    Assert-Equal ($consoleText -match '\$noAgent = @\(\$rows \| Where-Object \{ -not \$_.HasAgent \}\) \+ \$otherKey') $true 'Reimage installs the agent again first on a PC with another console key'
    Assert-Equal ($console -match 'Test-AgentKeyMismatch -Agent \$agent') $true 'the reimage stops with a clear reason on a PC with another console key'
    $pc1v.agentVersion = 'abc1234 (2026-11-26 10:00)'
    Assert-Equal (Get-AgentRowView -Check $null -Agent $pc1v -Name 'PC01' -CurrentCode 'c1').Agent 'abc1234, seen 4 min ago' 'a commit shows without its date'
    $view = Get-AgentRowView -Check ([pscustomobject]@{ Online = $true; State = 'Yes'; Detail = 'WinRM answers' }) -Agent $null -Name 'PC03'
    Assert-Equal "$($view.Agent)|$($view.AgentDetail -match 'Install agent')" 'None, PC online|True' 'no agent, PC on: Install agent can reach it'
    Assert-Equal (Get-AgentRowView -Check $null -Agent $null -Name 'PC04' -Checking).Agent 'None, checking...' 'no agent while the network check runs'
    Assert-Equal (Get-AgentRowView -Check ([pscustomobject]@{ Online = $false; State = 'No answer'; Detail = 'x' }) -Agent $null -Name 'PC05').Agent 'None, PC off' 'no agent, PC off'
    $view = Get-AgentRowView -Check $null -Agent (Find-AgentCheckIn -CheckIns $rows -ComputerName 'PC02') -Name 'PC02'
    Assert-Equal ($view.Agent -like '*, off (seen *)') $true 'an agent that stopped checking in shows as off'
    $info = ConvertTo-AgentTargetInfo $pc1
    Assert-Equal "$($info.Firmware)|$($info.Serial)|$($info.FreeC)" "UEFI|abc123|$(50GB)" 'a check-in reads like the network check of a PC'
    Import-Module (Join-Path $repo 'src/RemoteReimage.psm1') -Force
    Assert-Equal (@(Test-RemoteTarget -Info $info -ExpectedName 'PC01').Count) 0 'so the same checks run before a reimage'
    # GWHZLG3: DNS gave 10.10.64.51, its agent reported 10.10.2.1. The network fallback tries the agent's first.
    $known = Get-AgentKnownAddresses -CheckIns $rows -Targets @([pscustomobject]@{ Name = 'PC01'; Address = 'pc01.corp.local' }, [pscustomobject]@{ Name = 'PC09'; Address = 'PC09' })
    Assert-Equal "$($known.Keys -join ',')|$($known['pc01.corp.local'] -join ',')" 'pc01.corp.local|10.1.2.34,192.168.56.1' 'the addresses its agent reported, by the address the console uses'
    Assert-Equal ($((Get-ConsoleCode)) -match 'Get-RemoteOnlineState[^\r\n]*-KnownAddress') $true 'the Computers tab checks the network with them'
    # Only PCs without an agent checking in get the network check: PC01 checks in, PC02's agent stopped, PC09 has none.
    $toCheck = @(Select-RowsWithoutAgent -Rows @([pscustomobject]@{ Name = 'PC01'; Address = 'pc01' }, [pscustomobject]@{ Name = 'PC02'; Address = 'pc02' }, [pscustomobject]@{ Name = 'PC09'; Address = 'pc09' }) -CheckIns $rows)
    Assert-Equal ($toCheck.Name -join ',') 'PC02,PC09' 'the network check skips PCs whose agent checks in'
    Assert-Equal (@(Select-RowsWithoutAgent -Rows @() -CheckIns $rows).Count) 0 'no rows, nothing to check'
    Assert-Equal ($((Get-ConsoleCode)) -match 'Select-RowsWithoutAgent -Rows \$script:adRows') $true 'the Computers tab checks only those'

    # A PC the console can't reach installs the agent itself from <share>\Agent.
    $pub = Join-Path $root 'share/Agent'
    $cfg = New-AgentConfig -StatusFolder '\\srv\Deploy\Status' -PublicKeys @($public) -CheckInSeconds 30
    Assert-Equal (Publish-AgentInstaller -Folder $pub -SourceDir (Join-Path $repo 'src') -Config $cfg) $pub 'the installer folder is made'
    foreach ($f in @(Get-AgentFileNames) + 'Install-RemoteAgent.ps1', 'Install-Agent.cmd', 'agent.json') { Assert-Equal (Test-Path (Join-Path $pub $f)) $true "$f is in it" }
    Assert-Equal (([IO.File]::ReadAllText((Join-Path $pub 'agent.json')) | ConvertFrom-Json).statusFolder) '\\srv\Deploy\Status' 'agent.json says where to check in'
    Assert-Equal ((Get-ChildItem $pub -Recurse | Where-Object Name -match 'agent-key') -eq $null) $true 'never the private key'
    Assert-Equal (Publish-AgentInstaller -Folder $pub -SourceDir (Join-Path $repo 'src') -Config $cfg) $pub 'publishing again changes nothing and does not fail'

    # GWHZLG3: an agent from before the fix read PEFirmwareType (WinPE only) and said Legacy on a UEFI PC.
    $oldAgent = [pscustomobject]@{ computerName = 'PC01'; firmware = 'Legacy'; serial = 'abc123'; uuid = 'U1'; freeC = 50GB }
    $info = ConvertTo-AgentTargetInfo $oldAgent
    Assert-Equal $info.Firmware 'Unknown' 'an old agent firmware value is not trusted'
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
    $job = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess { param($f, $a) }

    Remove-AgentJob -StatusFolder $status -Serial 'ABC123' -JobFileOnly
    Assert-Equal "$(Test-Path (Join-Path $jobDir 'job.json'))|$(Test-Path (Join-Path $jobDir 'boot.wim'))" 'False|True' 'the PC deletes the job file once taken'
    # A folder another PC made beforehand is never reused: the console makes it fresh.
    Set-Content -Path (Join-Path $jobDir 'planted.txt') -Value 'x'
    $job2 = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal (Test-Path (Join-Path $jobDir 'planted.txt')) $false 'the job folder is made fresh'
    Assert-Equal ($job2.id -ne $job.id) $true 'each job has its own id'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim $wim -SetFolderAccess { param($f, $a) Set-Content (Join-Path $f 'x') 'y' } } '*while it was made*' 'a file written into the folder while it was made stops the job'
    Assert-Equal (Test-Path $jobDir) $false 'and the folder is removed'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -BootWim (Join-Path $root 'none.wim') -SetFolderAccess { param($f, $a) } } '*No network boot image*' 'no boot image, no job'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn ([pscustomobject]@{ serial = 'S1'; computerName = 'X' }) -BootWim $wim } '*no id*' 'an agent with no id gets no job'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal (Test-Path $jobDir) $false 'the console removes the job and its boot image'
    Assert-Equal ($null -eq (Get-AgentJob -StatusFolder $status -Serial 'To be filled by O.E.M.')) $true 'a shared serial never has a job'

    # Install an app (Computers tab): an install apps job with the packs next to it and one signed hash of them.
    $appRoot = Join-Path $root 'Applications'
    New-Item -ItemType Directory -Path (Join-Path $appRoot 'Google Chrome/files') -Force | Out-Null
    Set-Content (Join-Path $appRoot 'Google Chrome/app.json') '{ "command": "msiexec /i chrome.msi /qn" }'
    Set-Content (Join-Path $appRoot 'Google Chrome/files/chrome.msi') 'msi bytes'
    $appsJob = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action installapps -Apps @('Google Chrome') -AppRoot $appRoot -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal (Test-Path (Join-Path $jobDir 'Apps/Google Chrome/files/chrome.msi')) $true 'the app pack is copied next to the job'
    Assert-Equal (Test-Path (Join-Path $jobDir 'boot.wim')) $false 'no boot image for an install apps job'
    Assert-Equal $appsJob.payloadSha256 (Get-AgentPayloadHash (Join-Path $jobDir 'Apps')) 'the packs'' hash is in the job'
    Assert-Equal (Get-AgentPayloadHash $appRoot) (Get-AgentPayloadHash (Join-Path $jobDir 'Apps')) 'the same files give the same hash'
    $readApps = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readApps -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes an install apps job the console signed'
    Assert-Equal ((Get-AgentJobApps $readApps) -join '|') 'Google Chrome' 'the job names the apps'
    foreach ($f in 'apps', 'payloadSha256') { Assert-Equal ((Get-AgentJobText $readApps) -match "(?m)^$f=") $true "the signature covers $f" }
    Assert-Equal ((Get-AgentJobText $read) -match '(?m)^(apps|payloadSha256)=') $false 'a reimage job is signed as before (agents from before still take it)'
    $j = $readApps | ConvertTo-Json -Depth 4 | ConvertFrom-Json; $j.apps = 'Google Chrome, Evil'
    Assert-Equal ((Test-AgentJob -Job $j -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1)) -like '*not signed*') $true 'an app added after signing is refused'
    Set-Content (Join-Path $jobDir 'Apps/Google Chrome/files/chrome.msi') 'other bytes'
    Assert-Equal ((Get-AgentPayloadHash (Join-Path $jobDir 'Apps')) -ne $appsJob.payloadSha256) $true 'a changed pack file changes the hash (the PC refuses it)'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action installapps -Apps @('Nope') -AppRoot $appRoot -SetFolderAccess { param($f, $a) } } '*not in*' 'a missing app pack, no job'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'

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
    # Restart and rename (Computers tab right-click): signed jobs with no payload; the new name is signed too.
    $rs = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action restart -DelaySeconds 120 -Message 'IT restarts this PC.' -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal "$($rs.action)|$($rs.delaySeconds)" 'restart|120' 'a restart job'
    $readRs = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readRs -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes a restart job the console signed'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    $rn = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action rename -NewName 'lab-pc07' -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal $rn.newName 'LAB-PC07' 'a rename job carries the new name in capitals'
    $readRn = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readRn -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes a rename job the console signed'
    Assert-Equal ((Get-AgentJobText $readRn) -match '(?m)^newName=LAB-PC07$') $true 'the signature covers the new name'
    $j = $readRn | ConvertTo-Json -Depth 4 | ConvertFrom-Json; $j.newName = 'EVIL01'
    Assert-Equal ((Test-AgentJob -Job $j -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1)) -like '*not signed*') $true 'a new name changed after signing is refused'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action rename -NewName 'BAD NAME' -SetFolderAccess { param($f, $a) } } '*letters, digits and dashes*' 'a name Windows refuses, no job'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action rename -NewName '' -SetFolderAccess { param($f, $a) } } '*empty*' 'no name, no rename job'
    # Run a task (Computers tab right-click): the task's folder goes next to the job, its hash and name are signed.
    $taskRoot = Join-Path $root 'Tasks'
    New-Item -ItemType Directory -Path (Join-Path $taskRoot 'Set-Wallpaper') -Force | Out-Null
    Set-Content (Join-Path $taskRoot 'Set-Wallpaper/task.json') '{ "script": "Set-Wallpaper.ps1", "phase": "FIRSTBOOT" }'
    Set-Content (Join-Path $taskRoot 'Set-Wallpaper/Set-Wallpaper.ps1') 'exit 0'
    $tj = New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action runtask -Task 'Set-Wallpaper' -TaskRoot $taskRoot -Now $now -SetFolderAccess { param($f, $a) }
    Assert-Equal (Test-Path (Join-Path $jobDir 'Task/Set-Wallpaper.ps1')) $true 'the task folder is copied next to the job'
    Assert-Equal "$($tj.task)|$($tj.payloadSha256)" "Set-Wallpaper|$(Get-AgentPayloadHash (Join-Path $jobDir 'Task'))" 'the job names the task and carries its hash'
    $readTj = Get-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Equal ($null -eq (Test-AgentJob -Job $readTj -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1))) $true 'the PC takes a run task job the console signed'
    $j = $readTj | ConvertTo-Json -Depth 4 | ConvertFrom-Json; $j.task = 'Other'
    Assert-Equal ((Test-AgentJob -Job $j -PublicKeys @($public) -Identity $mine -Now $now.AddMinutes(1)) -like '*not signed*') $true 'another task name after signing is refused'
    Remove-AgentJob -StatusFolder $status -Serial 'ABC123'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action runtask -Task 'Nope' -TaskRoot $taskRoot -SetFolderAccess { param($f, $a) } } '*not in*' 'a missing task, no job'
    Assert-Throws { New-AgentJob -StatusFolder $status -PrivateKey $private -CheckIn $pc1 -Action runtask -Task '..\x' -TaskRoot $taskRoot -SetFolderAccess { param($f, $a) } } '*not a task folder name*' 'a path as task name, no job'

    $agentText = Get-Content -Raw (Join-Path $repo 'src/ImagingAgent.ps1')
    Assert-Equal ($agentText -match "(?s)function Invoke-RestartJob.*?Rename-Computer.*?shutdown\.exe") $true 'the agent renames, then restarts'
    Assert-Equal ($agentText -match "Save-AgentPrograms") $true 'the agent sends its program list'
    Assert-Equal ($agentText -match "(?s)function Invoke-TaskJob.*?Copy-JobPayload.*?Invoke-TaskPack") $true 'the agent checks the task against the signed hash before it runs it'

    $mk = { param($c, $online = $true) [pscustomobject]@{ serial = "S-$c"; computerName = "PC-$c"; agentId = 'a'; Online = $online; agentCode = $c } }
    $preUpdate = [pscustomobject]@{ serial = 'S-OLD'; computerName = 'PC-OLD'; agentId = 'a'; Online = $true }
    $sent = @{ 'S-111111111111' = $code }
    $pick = @(Select-AgentsToUpdate -CheckIns @((& $mk $code), (& $mk '111111111111'), (& $mk '222222222222'), (& $mk '333333333333' $false), $preUpdate) -CurrentCode $code -Sent $sent)
    Assert-Equal (($pick | ForEach-Object computerName) -join ',') 'PC-222222222222' 'only online agents with other code, not sent yet, that know updates'
    Assert-Equal "$((Get-AgentVersionText -Agent (& $mk $code) -CurrentCode $code).Text)|$((Get-AgentVersionText -Agent (& $mk '222222222222') -CurrentCode $code).Text)|$((Get-AgentVersionText -Agent $preUpdate -CurrentCode $code).Text)" 'Up to date|Updating|Old' 'the Agent version column'
    Assert-Equal ((Get-AgentVersionText -Agent $preUpdate -CurrentCode $code).Detail -match 'Install agent') $true 'an agent from before updates needs Install agent once'
    $agentPs1Text = Get-Content -Raw (Join-Path $repo 'src/ImagingAgent.ps1')
    Assert-Equal ($agentPs1Text -match "(?s)function Invoke-UpdateJob.*?Copy-JobPayload.*?Get-AgentFileNames.*?schtasks /Run") $true 'the agent checks the new files, puts them in place and starts again'
    # Agents gone quiet for over a day (up to two weeks) show on the Dashboard.
    $seen = { param($n, $h) [pscustomobject]@{ computerName = $n; LastSeen = $now.AddHours(-$h) } }
    Assert-Equal ((Get-SilentAgents -CheckIns @((& $seen 'A' 2), (& $seen 'B' 30), (& $seen 'C' 400), (& $seen 'D' 50)) -Now $now | ForEach-Object computerName) -join ',') 'D,B' 'silent for over a day, oldest first; gone over two weeks is left out'

    # The agent puts the new results on the Dashboard row.
    $rec = [ordered]@{ id = 'ABC123'; serial = 'ABC123'; state = 'Warning'; percent = 100; warnings = @('Google Chrome failed (Failed)', 'Post-deploy checks: 1 failed')
        checks = @(@{ name = 'App: Google Chrome'; result = 'Failed'; detail = 'Failed: exit 1603' }, @{ name = 'App: Zoom'; result = 'Passed'; detail = 'Installed' }) }
    $rec | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $status 'ABC123.json')
    $up = Update-AgentDeployStatus -StatusFolder $status -Serial 'abc123' -Results @([pscustomobject]@{ name = 'Google Chrome'; ok = $true; status = 'Installed'; message = 'exit 0' }) -Now $now
    $saved = Get-Content -Raw (Join-Path $status 'ABC123.json') | ConvertFrom-Json
    Assert-Equal (@($saved.checks | Where-Object name -eq 'App: Google Chrome')[0].result) 'Passed' 'the app''s check passes now'
    Assert-Equal "$($saved.state)|$(@($saved.warnings).Count)" 'Succeeded|0' 'its warnings go, and the deployment is Succeeded again'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'ABC123.log')) -match 'Agent: Google Chrome installed') $true 'the live log says so'
    $null = Update-AgentDeployStatus -StatusFolder $status -Serial 'ABC123' -Results @([pscustomobject]@{ name = 'Zoom'; ok = $false; status = 'Failed'; message = 'exit 1603' }) -Now $now
    $saved = Get-Content -Raw (Join-Path $status 'ABC123.json') | ConvertFrom-Json
    Assert-Equal "$(@($saved.checks | Where-Object name -eq 'App: Zoom')[0].result)|$($saved.state)" 'Failed|Succeeded' 'a failed retry marks the app failed (the Dashboard shows Not ready from it)'
    Assert-Equal ($null -eq (Update-AgentDeployStatus -StatusFolder $status -Serial 'NOPE' -Results @())) $true 'no status for the PC, nothing to update'

    # BitLocker turned on by a FIRSTLOGON task after first boot's checks (GWHZLG3): the agent checks again and the
    # result, the Dashboard row and deploy-result.json say it is on.
    $tool = Join-Path $root 'ToolDir'; New-Item -ItemType Directory -Path $tool -Force | Out-Null
    $resultTxt = Join-Path $root 'DeployResult.txt'
    $blChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' })
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    $dep1 = [pscustomobject]@{ computerName = 'GWHZLG3'; maker = 'Dell Inc.'; model = 'Latitude 5521'; driverPack = 'Dell\Latitude 5521'; state = 'Succeeded' }
    Save-LocalDeployResult -Deploy $dep1 -Checks $blChecks -Fields @{ plan = @{ bitLocker = 'Report' } } -Path (Join-Path $tool 'deploy-result.json')
    [ordered]@{ id = 'GWHZLG3'; serial = 'GWHZLG3'; driverPack = 'Dell\Latitude 5521'; state = 'Warning'; warnings = @('Post-deploy checks: Warning 1/2: BitLocker'); checks = $blChecks } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $status 'GWHZLG3.json')
    Set-Content $resultTxt ("GWHZLG3 (Dell Inc. Latitude 5521) - Ready, with warnings: BitLocker`r`n" + ('  {0,-8} {1,-13} {2}' -f 'OK', 'Domain join', 'Joined') + "`r`n" + ('  {0,-8} {1,-13} {2}' -f 'WARNING', 'BitLocker', 'Off (FullyDecrypted)'))
    $off = [pscustomobject]@{ VolumeStatus = 'FullyDecrypted'; ProtectionStatus = 'Off'; EncryptionPercentage = 0; Protectors = @() }
    $on = [pscustomobject]@{ VolumeStatus = 'EncryptionInProgress'; ProtectionStatus = 'Off'; EncryptionPercentage = 5; Protectors = @('Tpm', 'RecoveryPassword') }
    $sync = @{ ToolDir = $tool; ResultPath = $resultTxt; StatusFolder = $status; Serial = 'GWHZLG3'; Now = $now }
    Assert-Equal ($null -eq (Sync-AgentBitLockerCheck @sync -BitLocker $off)) $true 'still off: nothing changes'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'GWHZLG3.json') | ConvertFrom-Json).state) 'Warning' 'the row still warns while it is off'
    $bl = Sync-AgentBitLockerCheck @sync -BitLocker $on
    Assert-Equal "$($bl.result)|$($bl.detail)" 'Passed|Encrypting, 5 % done (Tpm, RecoveryPassword)' 'turned on by the task: the check passes'
    $saved = Get-Content -Raw (Join-Path $status 'GWHZLG3.json') | ConvertFrom-Json
    Assert-Equal "$(@($saved.checks | Where-Object name -eq 'BitLocker')[0].result)|$($saved.state)|$(@($saved.warnings).Count)" 'Passed|Succeeded|0' 'the Dashboard row is Ready again'
    Import-Module (Join-Path $repo 'src/DeployStatus.psm1')
    $rows = @(Get-DeploymentStatus -Folder $status -Now $now | Where-Object Id -eq 'GWHZLG3')
    Assert-Equal $rows[0].Result 'Ready' 'the Dashboard result says Ready'
    $txt = Get-Content -Raw $resultTxt
    Assert-Equal ($txt -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'DeployResult.txt says Ready (the agent''s check-in result)'
    Assert-Equal (@((Get-Content -Raw (Join-Path $tool 'deploy-result.json') | ConvertFrom-Json).checks | Where-Object name -eq 'BitLocker')[0].result) 'Passed' 'deploy-result.json passes'
    Assert-Equal ($null -eq (Sync-AgentBitLockerCheck -ToolDir (Join-Path $root 'NoResult') -ResultPath $resultTxt -BitLocker $on)) $true 'no deploy-result.json (a PC deployed before 2026-11-27): nothing to update'
    Assert-Equal ($null -eq (Sync-AgentBitLockerCheck @sync -BitLocker $on)) $true 'once it passed, it is not checked again'

    # First boot could not reach the share (GWHZLG3, 2026-12-07: just joined to the domain, rights only after a
    # restart): the row stayed 'Waiting for first boot in Windows'. The agent sends first boot's result.
    $tool3 = Join-Path $root 'ToolDir3'; New-Item -ItemType Directory -Path $tool3 -Force | Out-Null
    $fbLog = Join-Path $root 'FirstBoot.log'; Set-Content $fbLog '2026-12-07 10:26:32 First boot finished'
    $fbChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'BitLocker'; result = 'Warning'; detail = 'Off (FullyDecrypted)' }, @{ name = 'App: Zoom'; result = 'Passed'; detail = 'exit 0' })
    $dep3 = [pscustomobject]@{ computerName = 'GWHZLG3'; state = 'Succeeded'; finished = $now.AddMinutes(-20).ToString('o') }
    Save-LocalDeployResult -Deploy $dep3 -Checks $fbChecks -Fields @{ status = [pscustomobject]@{ folder = $status; id = 'FB1' }; appResults = @([pscustomobject]@{ name = 'Zoom'; ok = $true; status = 'Installed' }) } -Path (Join-Path $tool3 'deploy-result.json')
    [ordered]@{ id = 'FB1'; serial = 'FB1'; state = 'Running'; phase = 'FirstBoot'; step = 'Waiting for first boot in Windows'; percent = 90; warnings = @(); started = $now.AddMinutes(-60).ToString('o') } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $status 'FB1.json')
    $fb = @{ ToolDir = $tool3; StatusFolder = $status; Serial = 'FB1'; LogPath = @($fbLog); Now = $now }
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Sent' 'first boot''s result is sent'
    $saved = Get-Content -Raw (Join-Path $status 'FB1.json') | ConvertFrom-Json
    Assert-Equal "$($saved.state)|$($saved.percent)|$($saved.step)|$(@($saved.checks).Count)" 'Warning|100|Deployment complete|3' 'the row is finished, with first boot''s checks'
    Assert-Equal (@($saved.warnings) -join ';') 'Post-deploy checks: Warning 2/3: BitLocker' 'and its warning'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'FB1.log')) -match 'First boot finished') $true 'the live log gets FirstBoot.log'
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Done' 'sent once: a finished row is left alone'
    [ordered]@{ id = 'FB1'; serial = 'FB1'; state = 'Running'; phase = 'WinPE'; started = $now.AddMinutes(-5).ToString('o') } | ConvertTo-Json | Set-Content (Join-Path $status 'FB1.json')
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'Done' 'a new deploy started after first boot finished: not touched'
    Assert-Equal ((Get-Content -Raw (Join-Path $status 'FB1.json') | ConvertFrom-Json).phase) 'WinPE' 'the new deploy''s row is unchanged'
    Remove-Item (Join-Path $status 'FB1.json')
    Assert-Equal (Sync-AgentFirstBootReport @fb) 'NoRow' 'no row for this PC: nothing to send'
    Assert-Equal (Sync-AgentFirstBootReport -ToolDir (Join-Path $root 'NoResult') -StatusFolder $status -Serial 'FB1') 'Done' 'no deploy-result.json: nothing to send'
    $agentScript = [IO.File]::ReadAllText((Join-Path $repo 'src/ImagingAgent.ps1'))
    Assert-Equal ($agentScript -match 'Send-FirstBootReport\s*\r?\n\s*Invoke-SlowRound' -or $agentScript -match '\{ Send-FirstBootReport \}') $true 'the agent sends it once it has checked in'

    # The same with this version's one result file (deploy-result.json): no last-check.json, the whole result made again.
    $tool2 = Join-Path $root 'ToolDir2'; New-Item -ItemType Directory -Path $tool2 -Force | Out-Null
    $txt2 = Join-Path $root 'DeployResult2.txt'
    $dep2 = [pscustomobject]@{ computerName = 'GWHZLG3'; maker = 'Dell Inc.'; model = 'Latitude 5521'; driverPack = 'Dell\Latitude 5521'; state = 'Succeeded' }
    Save-LocalDeployResult -Deploy $dep2 -Checks $blChecks -Fields @{ plan = @{ bitLocker = 'Report' } } -Path (Join-Path $tool2 'deploy-result.json')
    $bl = Sync-AgentBitLockerCheck -ToolDir $tool2 -ResultPath $txt2 -BitLocker $on -Now $now
    Assert-Equal "$($bl.result)|$(Test-Path (Join-Path $tool2 'last-check.json'))" 'Passed|False' 'deploy-result.json is the one file: no last-check.json'
    Assert-Equal ((Get-Content -Raw $txt2) -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'DeployResult.txt made again: Ready'
    Assert-Equal ($null -eq (Sync-AgentBitLockerCheck -ToolDir $tool2 -ResultPath $txt2 -BitLocker $on -Now $now)) $true 'passed in deploy-result.json: not checked again'

    # Every check again once a day while one did not pass (Test-Deployment.ps1 by hand before 2026-12-06).
    $tool3 = Join-Path $root 'ToolDir3'; New-Item -ItemType Directory -Path $tool3 -Force | Out-Null
    $txt3 = Join-Path $root 'DeployResult3.txt'
    $drvChecks = @(@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, @{ name = 'Device drivers'; result = 'Warning'; detail = '1 device without a driver' })
    Save-LocalDeployResult -Deploy $dep2 -Checks $drvChecks -Fields @{ plan = @{ drivers = $true } } -Path (Join-Path $tool3 'deploy-result.json')
    [ordered]@{ id = 'GWHZLG3'; serial = 'GWHZLG3'; state = 'Warning'; warnings = @('Post-deploy checks: Warning 1/2: Device drivers'); checks = $drvChecks } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $status 'GWHZLG3.json')
    $same = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, [pscustomobject]@{ name = 'Device drivers'; result = 'Warning'; detail = '1 device without a driver' }) }
    $fixed = [pscustomobject]@{ Results = @([pscustomobject]@{ name = 'Domain join'; result = 'Passed'; detail = 'Joined' }, [pscustomobject]@{ name = 'Device drivers'; result = 'Passed'; detail = 'Every device has a driver' }) }
    $re = @{ ToolDir = $tool3; ResultPath = $txt3; StatusFolder = $status; Serial = 'GWHZLG3'; Now = $now }
    Assert-Equal @(Sync-AgentDeployChecks @re -Run $same).Count 0 'nothing changed: nothing written'
    $ch = @(Sync-AgentDeployChecks @re -Run $fixed)
    Assert-Equal "$($ch.Count)|$($ch[0].name)|$($ch[0].result)" '1|Device drivers|Passed' 'only the check that changed'
    $saved = Get-Content -Raw (Join-Path $status 'GWHZLG3.json') | ConvertFrom-Json
    Assert-Equal "$($saved.state)|$(@($saved.warnings).Count)" 'Succeeded|0' 'the Dashboard row is Ready again'
    Assert-Equal ((Get-Content -Raw $txt3) -like 'GWHZLG3 (Dell Inc. Latitude 5521) - Ready*') $true 'DeployResult.txt says Ready'
    Assert-Equal @(Sync-AgentDeployChecks @re -Run $fixed).Count 0 'everything passes: not run again'
    $agentScript = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/ImagingAgent.ps1')
    Assert-Equal ($agentScript -match '(?s)nextRecheck = \(Get-Date\)\.AddHours\(24\).{0,80}Sync-AgentDeployChecks') $true 'the agent runs them once a day'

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
Assert-Equal ($agentPs1 -match '(?s)function Invoke-AppsJob.*?Copy-JobPayload.*?Enter-AppInstallLock.*?Invoke-AppReinstall.*?Update-AgentDeployStatus.*?Update-LocalDeployResult.*?Remove-AppRetry') $true 'an install apps job checks the packs, waits for the logon retry, installs, updates the Dashboard and DeployResult.txt, and takes them out of the logon retry'
Assert-Equal ($agentPs1 -match '(?s)function Copy-JobPayload.*?Get-AgentPayloadHash.*?payloadSha256.*?throw') $true 'the files of an apps, task or update job are checked against the signed hash'
Assert-Equal ($agentPs1 -match 'Global\\ImagingToolAgent') $true 'one agent at a time'
$deploy = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Deploy-Image.ps1')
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
Assert-Equal ($console -match 'Start-AgentInstall -Rows \$noAgent') $true 'Reimage installs the agent first on a PC without one'
Assert-Equal ($console -match 'if \(\$script:bootBuilding -or \$p\.WaitingAgent\) \{ return \}') $true 'and starts the reimage only once the agent install and the boot image build are both done'
Assert-Equal ($console -match 'Find-AgentCheckIn -(?:CheckIns|Index) \$\w+ -ComputerName \$_\.Name; \$a -and \$a\.Online') $true 'only the PCs whose agent checks in then are reimaged'
Assert-Equal ($console -match "is not a computer in Active Directory: reimage it from the USB stick") $true 'a PC outside the domain is not listed (USB stick)'
Assert-Equal ($console -match "'-StatusFolder'.*'-KeyRoot'") $true 'the console tells the reimage where the agents check in and which key signs'
Assert-Equal ($console -match 'Install-RemoteAgent\.ps1') $true 'Install agent puts it on PCs imaged before'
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
foreach ($s in @(@{ File = 'src/ImagingAgent.ps1'; Modules = @('ScriptLog.psm1', 'JsonFile.psm1', 'RemoteReimage.psm1', 'DeployStatus.psm1', 'ImagingAgent.psm1', 'AppPack.psm1', 'PcHealth.psm1', 'TaskPack.psm1') },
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

# Files kept only on the PC, for the Reimage warning.
$users = Join-Path ([IO.Path]::GetTempPath()) ("users-" + [guid]::NewGuid())
try {
    foreach ($f in 'jdoe/Desktop/a.txt', 'jdoe/Documents/Sub/b.docx', 'jdoe/Desktop/Chrome.lnk', 'jdoe/Desktop/desktop.ini', 'Public/Desktop/c.txt', 'asmith/Downloads/setup.exe') {
        $path = Join-Path $users $f
        New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
        [IO.File]::WriteAllBytes($path, [byte[]](1..10))
    }
    New-Item -ItemType Directory -Path (Join-Path $users 'empty/Desktop') -Force | Out-Null
    $uf = Get-UserFilesSummary -UsersRoot $users
    Assert-Equal "$($uf.files)|$((@($uf.users) | Sort-Object) -join ';')" '3|asmith: 1 file(s), 0 MB;jdoe: 2 file(s), 0 MB' 'user files: Desktop, Documents and Downloads, no shortcuts, no Public'
    $ci = @([pscustomobject]@{ computerName = 'PC1'; serial = 'S1'; userFiles = $uf }, [pscustomobject]@{ computerName = 'PC2'; serial = 'S2'; userFiles = [pscustomobject]@{ files = 0 } })
    $warn = @(Get-UserFilesWarning -Rows @([pscustomobject]@{ Name = 'PC1' }, [pscustomobject]@{ Name = 'PC2' }) -CheckIns $ci)
    Assert-Equal "$($warn.Count)|$($warn[0] -like 'PC1: *jdoe: 2 file(s)*')" '1|True' 'user files: only PCs with files are named'
} finally { Remove-Item $users -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All agent tests passed.'
