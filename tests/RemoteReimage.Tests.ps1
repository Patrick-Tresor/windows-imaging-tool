# Plain-PowerShell tests for reimaging PCs from the Computers tab (src/RemoteReimage.psm1): serial numbers, reimage
# jobs on the share, the one-time boot entry, the checks before a PC is touched, and how Deploy-Image takes a job.
# Run: pwsh -File tests/RemoteReimage.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/RemoteReimage.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Serial numbers
Assert-Equal (ConvertTo-SerialKey ' 5cg1234xyz ') '5CG1234XYZ' 'a serial is trimmed and upper case'
Assert-Equal (ConvertTo-SerialKey 'VMware-56 4d 12, ab') 'VMWARE-56_4D_12__AB' 'spaces and commas become _'
foreach ($bad in '', 'To be filled by O.E.M.', 'Default string', '0000000000', 'System Serial Number', 'N/A') {
    Assert-Equal (Test-UsableSerial $bad) $false "serial '$bad' is not unique to one PC"
}
Assert-Throws { ConvertTo-SerialKey 'To be filled by O.E.M.' } 'a job cannot be keyed by a shared serial'

$root = Join-Path ([IO.Path]::GetTempPath()) ("reimage-test-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path (Join-Path $root 'AnswerFiles') -Force | Out-Null
Set-Content -Path (Join-Path $root 'AnswerFiles/Staff-W11.xml') -Value '<answer/>'
try {
    $now = [datetime]::new(2026, 11, 11, 14, 0, 0, [DateTimeKind]::Local)
    Assert-Throws { New-ReimageJob -ContentRoot $root -Serial 'ABC123' -AnswerFile 'Missing' -Now $now } 'a job needs an answer file that is on the share'

    $job = New-ReimageJob -ContentRoot $root -Serial 'abc123' -Uuid '4C4C4544-0001' -AnswerFile 'Staff-W11' -ComputerName 'pc01' -OU 'OU=Laptops,DC=corp,DC=local' -ExpiresHours 2 -Now $now
    Assert-Equal $job.computerName 'PC01' 'the job keeps the name in upper case'
    Assert-Equal "[$(Get-ReimageKeptName $job)]" '[]' 'without -KeepName the answer file names the PC'
    $kept = New-ReimageJob -ContentRoot $root -Serial 'KEEP01' -AnswerFile 'Staff-W11' -ComputerName 'pc02' -KeepName -Now $now
    Assert-Equal (Get-ReimageKeptName $kept) 'PC02' 'with -KeepName WinPE keeps the name'
    Assert-Equal (Get-ReimageKeptName ([pscustomobject]@{ computerName = 'OLD01' })) 'OLD01' 'an older job without keepName kept the name'
    Remove-Item -LiteralPath (Join-Path $root 'Reimage/KEEP01.json') -Force
    Assert-Equal (Test-Path (Join-Path $root 'Reimage/ABC123.json')) $true 'the job is written by serial'
    Assert-Equal (Get-ReimageJob -ContentRoot $root -Serial 'ABC123').ou 'OU=Laptops,DC=corp,DC=local' 'the job keeps the OU'

    $states = Get-ReimageStates -ContentRoot $root -Now $now.AddMinutes(1)
    Assert-Equal $states['PC01'] 'Waiting: Staff-W11' 'the console shows the waiting job by computer name'
    Assert-Equal (Find-ReimageJobByName -ContentRoot $root -ComputerName 'pc01').serial 'abc123' 'the console finds the job by name to cancel it'

    $notes = [Collections.Generic.List[string]]::new()
    $note = { param($m) $notes.Add($m) }
    Assert-Equal ($null -eq (Receive-ReimageJob -ContentRoot $root -Serial 'OTHER1' -Now $now)) $true 'another PC finds no job'
    Assert-Equal ($null -eq (Receive-ReimageJob -ContentRoot $root -Serial 'ABC123' -Uuid '4C4C4544-9999' -Now $now -OnNote $note)) $true 'a PC with the same serial but another UUID does not take it'
    Assert-Equal ($notes.Count) 1 'that is logged'
    Assert-Equal ($null -eq (Receive-ReimageJob -ContentRoot $root -Serial 'ABC123' -Now $now.AddHours(17) -OnNote $note)) $true 'an expired job is not taken'
    Assert-Equal ($null -eq (Receive-ReimageJob -ContentRoot $root -Serial 'To be filled by O.E.M.' -Now $now)) $true 'a shared serial never takes a job'

    # WinPE's clock hours ahead (an older stick reads the PC's Toronto clock as Pacific time): the job is still taken.
    $taken = Receive-ReimageJob -ContentRoot $root -Serial 'ABC123' -Uuid '4C4C4544-0001' -Now $now.AddHours(3)
    Assert-Equal $taken.answerFile 'Staff-W11' 'WinPE takes the job for its serial'
    Assert-Equal (Test-Path (Join-Path $root 'Reimage/ABC123.json')) $false 'taking a job removes it, so it runs once'
    Assert-Equal ($null -eq (Receive-ReimageJob -ContentRoot $root -Serial 'ABC123' -Now $now.AddMinutes(3))) $true 'a second start of WinPE finds no job'
    Assert-Equal ($null -ne (Get-StartedJob -ContentRoot $root -Serial 'ABC123' -RequestedAt $job.requestedAt)) $true 'the console finds the job it queued, whatever WinPE''s clock said'
    Assert-Equal ($null -eq (Get-StartedJob -ContentRoot $root -Serial 'ABC123' -RequestedAt $now.AddHours(-5).ToString('o'))) $true 'an older job does not count for a new reimage'
    Assert-Equal ($null -ne (Get-StartedJob -ContentRoot $root -Serial 'ABC123' -Since $now)) $true 'by time: a start after the request'
    Assert-Equal ($null -eq (Get-StartedJob -ContentRoot $root -Serial 'ABC123' -Since $now.AddHours(4))) $true 'by time: an older start does not count'
    $states = Get-ReimageStates -ContentRoot $root -Now $now.AddHours(3).AddMinutes(1)
    Assert-Equal $states['PC01'] "Started $($now.AddHours(3).ToString('HH:mm'))" 'the console shows when it started'
    # The answer file renamed it: its old computer account can go (Get-ReimageRenames).
    $renames = Get-ReimageRenames -ContentRoot $root -CheckIns @([pscustomobject]@{ serial = 'abc123'; computerName = 'ABC123' }) -Now $now.AddDays(1)
    Assert-Equal "$($renames.Count)|$($renames['PC01'])" '1|ABC123' 'a reimage that renamed the PC is found'
    $same = Get-ReimageRenames -ContentRoot $root -CheckIns @([pscustomobject]@{ serial = 'ABC123'; computerName = 'PC01' }) -Now $now.AddDays(1)
    Assert-Equal $same.Count 0 'a PC that kept its name is not'
    Assert-Equal (Get-ReimageRenames -ContentRoot $root -CheckIns @([pscustomobject]@{ serial = 'abc123'; computerName = 'ABC123' }) -Now $now.AddDays(90)).Count 0 'old reimages are not listed'

    # A job with no UUID (the PC did not report one) is taken by serial alone.
    [void](New-ReimageJob -ContentRoot $root -Serial 'XYZ9' -AnswerFile 'Staff-W11' -Now $now)
    Assert-Equal ($null -ne (Receive-ReimageJob -ContentRoot $root -Serial 'XYZ9' -Uuid 'ANY' -Now $now)) $true 'a job without UUID is taken by serial'
    [void](New-ReimageJob -ContentRoot $root -Serial 'CANCEL1' -AnswerFile 'Staff-W11' -ComputerName 'PC09' -Now $now)
    Remove-ReimageJob -ContentRoot $root -Serial 'cancel1'
    Assert-Equal ($null -eq (Get-ReimageJob -ContentRoot $root -Serial 'CANCEL1')) $true 'a cancelled job is gone'

    # Network boot image and the checks before a reimage
    $settings = [pscustomobject]@{ share = [pscustomobject]@{ path = '\\srv\Deploy' } }
    $boot = Get-NetworkBootImage -ContentRoot $root
    Assert-Equal $boot.Exists $false 'no network boot image yet'
    Assert-Equal @(Get-RemoteReimageProblems -Settings $settings -Boot $boot).Count 0 'a missing boot image does not stop the reimage (it is built first)'
    Assert-Equal (Get-NetworkBootRebuildReason -Settings $settings -Boot $boot) 'there is none yet' 'a missing boot image is built first'
    Assert-Equal (@(Get-RemoteReimageProblems -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = '' } }) -Boot $boot)[0] -like 'No network share*') $true 'no share stops the reimage'
    Assert-Equal (@(Get-RemoteReimageProblems -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = 'Z:\Deploy' } }) -Boot $boot)[0] -like '*not a \\SERVER\Share path*') $true 'a drive letter stops the reimage too (same check as the WinPE-only stick)'
    Assert-Equal (@(Get-RemoteReimageProblems -Settings ([pscustomobject]@{ share = [pscustomobject]@{ path = '\\IMAGER\Imager'; user = 'DOM\svc' } }) -Boot $boot)[0] -like '*no saved password*') $true 'a share account without its password stops the reimage'
    New-Item -ItemType Directory -Path (Join-Path $root 'Boot') -Force | Out-Null
    Set-Content -Path (Join-Path $root 'Boot/boot.wim') -Value 'x'
    '{ "built": "2026-11-11 10:00", "share": "\\\\old\\Deploy" }' | Set-Content -Path (Join-Path $root 'Boot/boot.json')
    $boot = Get-NetworkBootImage -ContentRoot $root
    Assert-Equal $boot.Built '2026-11-11 10:00' 'the boot image build time is read'
    Assert-Equal ((Get-NetworkBootRebuildReason -Settings $settings -Boot $boot) -like '*maps \\old\Deploy*') $true 'a boot image for another share is rebuilt first'
    '{ "built": "2026-11-11 10:00", "share": "\\\\srv\\Deploy" }' | Set-Content -Path (Join-Path $root 'Boot/boot.json')
    Assert-Equal (Get-NetworkBootRebuildReason -Settings $settings -Boot (Get-NetworkBootImage -ContentRoot $root)) $null 'a boot image for the current share is ready'
    Assert-Equal (Get-NetworkBootRebuildReason -Settings $settings -Boot (Get-NetworkBootImage -ContentRoot $root) -Stale 'older') 'it was built with an older version of the tool' 'an older boot image is rebuilt first'
    Assert-Equal (Get-NetworkBootRebuildReason -Settings $settings -Boot (Get-NetworkBootImage -ContentRoot $root) -SettingsNewer) 'the deploy settings changed since it was built' 'settings saved after the build: rebuilt first'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

# The PCs handed over by the console. PowerShell 5.1 returned the JSON list as one object, and the first real
# reimage tried to reach a PC whose address was the array's Address() method.
$tf = [IO.Path]::Combine([IO.Path]::GetTempPath(), "targets-$([guid]::NewGuid()).json")
try {
    ConvertTo-Json -InputObject @([ordered]@{ name = 'dgwhzlg3'; address = 'DGWHZLG3.corp.local'; ou = 'OU=Staff,DC=corp,DC=local' }) | Set-Content -Path $tf
    $one = @(Read-ReimageTargets -Path $tf)
    Assert-Equal $one.Count 1 'one PC from the console is one target'
    Assert-Equal ($one[0].address -is [string]) $true 'its address is text'
    Assert-Equal $one[0].address 'DGWHZLG3.corp.local' 'its address is the DNS name'
    Assert-Equal $one[0].name 'DGWHZLG3' 'its name'
    Assert-Equal $one[0].ou 'OU=Staff,DC=corp,DC=local' 'its OU'
    # What 5.1 handed over: the whole list as one item.
    $nested = @(, @([pscustomobject]@{ name = 'PC1'; address = 'pc1.corp.local' }))
    Assert-Equal ("$($nested[0].address)" -like '*Address(int*') $true 'the 5.1 bug is reproduced: an array in an array shows its Address() method'
    ConvertTo-Json -InputObject @([ordered]@{ name = 'PC1'; address = 'pc1.corp.local' }, [ordered]@{ name = 'PC2'; address = '' }) | Set-Content -Path $tf
    $two = @(Read-ReimageTargets -Path $tf)
    Assert-Equal $two.Count 2 'two PCs are two targets'
    Assert-Equal $two[1].address 'PC2' 'a PC with no DNS name is reached by its name'
    Assert-Equal $two[0].local $false 'a PC from Active Directory is not local'
    # A PC outside the domain, found by IP: its own account file, and no OU to join back into.
    ConvertTo-Json -InputObject @([ordered]@{ name = '10.1.2.40'; address = '10.1.2.40'; ou = 'OU=X,DC=corp,DC=local'; local = $true; credentialFile = 'C:\Temp\c.xml' }) | Set-Content -Path $tf
    $loc = @(Read-ReimageTargets -Path $tf)
    Assert-Equal $loc[0].local $true 'a PC outside the domain is local'
    Assert-Equal $loc[0].credentialFile 'C:\Temp\c.xml' 'it keeps its own account file'
    Assert-Equal $loc[0].ou '' 'it has no OU to join back into'
    # Both runs (Install agent, Reimage): the console's file, deleted once read, plus names typed as one string.
    ConvertTo-Json -InputObject @([ordered]@{ name = 'PC1'; address = 'pc1.corp.local' }) | Set-Content -Path $tf
    $list = @(Get-ReimageTargetList -TargetsFile $tf -Computers 'pc2.corp.local, PC3')
    Assert-Equal (($list | ForEach-Object name) -join ',') 'PC1,PC2,PC3' 'targets from the file and the typed names'
    Assert-Equal "$($list[1].address)|$($list[1].ou)" 'pc2.corp.local|' 'a typed name keeps its full address and has no OU'
    Assert-Equal (Test-Path -LiteralPath $tf) $false 'the targets file is deleted once read'
    Assert-Equal @(Get-ReimageTargetList).Count 0 'nothing given, no targets'
} finally { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
foreach ($f in 'src/Install-RemoteAgent.ps1', 'src/Start-RemoteReimage.ps1') {
    $text = Get-Content -Raw -LiteralPath (Join-Path $repo $f)
    Assert-Equal "$($text -match 'Get-ReimageTargetList')|$($text -match 'Complete-PcRun')|$($text -match 'function Stop-Pc')" 'True|True|False' "$f uses the shared targets, PC failure and end-of-run code"
}

# Remoting errors become one line saying what to do
Assert-Equal ((Get-RemotingProblemText -Message 'Access is denied to \\10.1.2.40\ADMIN$' -Account '10.1.2.40\Pat' -Local) -like '*built-in Administrator*') $true 'a local account refused admin rights points to the built-in Administrator'
Assert-Equal ((Get-RemotingProblemText -Message 'Connecting to remote server PC1 failed: The WinRM client cannot process the request. ... add the destination computer to the TrustedHosts configuration setting.' -Account 'CORP\svc') -like '*not in the domain*') $true 'a TrustedHosts error says the console PC is not in the domain'
Assert-Equal ((Get-RemotingProblemText -Message 'Connecting to remote server PC1 failed with the following error message : Access is denied.' -Account 'CORP\svc') -like 'CORP\svc is not an administrator*') $true 'access denied names the account'
Assert-Equal ((Get-RemotingProblemText -Message "first line`nsecond line" -Account 'x')) 'first line' 'another error keeps its first line'

# The PC as it answers over remoting
$ok = [pscustomobject]@{ ComputerName = 'PC01'; Firmware = 'UEFI'; Serial = 'ABC123'; FreeC = 50GB }
Assert-Equal @(Test-RemoteTarget -Info $ok -ExpectedName 'PC01').Count 0 'a UEFI PC with its own name and serial can be reimaged'
Assert-Equal (@(Test-RemoteTarget -Info ([pscustomobject]@{ ComputerName = 'PC77'; Firmware = 'UEFI'; Serial = 'ABC123'; FreeC = 50GB }) -ExpectedName 'PC01')[0] -like '*answers as PC77*') $true 'an address that answers as another PC is refused'
Assert-Equal (@(Test-RemoteTarget -Info ([pscustomobject]@{ ComputerName = 'PC01'; Firmware = 'Legacy'; Serial = 'ABC123'; FreeC = 50GB }) -ExpectedName 'PC01')[0] -like '*legacy BIOS*') $true 'a legacy BIOS PC is refused'
Assert-Equal (@(Test-RemoteTarget -Info ([pscustomobject]@{ ComputerName = 'PC01'; Firmware = 'Unknown'; Serial = 'ABC123'; FreeC = 50GB }) -ExpectedName 'PC01').Count) 0 'a firmware that could not be read is not refused (WinPE checks again)'
Assert-Equal (@(Test-RemoteTarget -Info ([pscustomobject]@{ ComputerName = 'PC01'; Firmware = 'UEFI'; Serial = 'Default string'; FreeC = 50GB }) -ExpectedName 'PC01')[0] -like '*not unique*') $true 'a shared serial is refused'
Assert-Equal (@(Test-RemoteTarget -Info ([pscustomobject]@{ ComputerName = 'PC01'; Firmware = 'UEFI'; Serial = 'ABC123'; FreeC = 500MB }) -ExpectedName 'PC01')[0] -like '*free on C:*') $true 'a full C: is refused'

# The one-time boot entry
Assert-Equal (Get-BcdGuid 'The entry {0a1b2c3d-1111-2222-3333-444455556666} was successfully created.') '{0a1b2c3d-1111-2222-3333-444455556666}' 'GUID from bcdedit /create (English)'
Assert-Equal (Get-BcdGuid "L'entr$([char]0xE9)e {0a1b2c3d-1111-2222-3333-444455556666} a $([char]0xE9)t$([char]0xE9) cr$([char]0xE9)$([char]0xE9)e.") '{0a1b2c3d-1111-2222-3333-444455556666}' 'GUID from bcdedit /create (French)'
Assert-Equal ($null -eq (Get-BcdGuid 'Access is denied.')) $true 'no GUID when bcdedit failed'
$cmds = @(Get-LocalBootCommands -RamdiskId '{r}' -LoaderId '{l}')
$text = ($cmds | ForEach-Object { $_ -join ' ' }) -join "`n"
Assert-Equal ($text -match [regex]::Escape('/set {l} osdevice ramdisk=[C:]\_ImagingBoot\boot.wim,{r}')) $true 'WinPE starts from boot.wim on C: as a RAM disk'
Assert-Equal ($text -match [regex]::Escape('/set {r} ramdisksdipath \_ImagingBoot\boot.sdi')) $true 'the RAM disk uses boot.sdi next to it'
Assert-Equal ($text -match 'winload\.efi') $true 'UEFI loader'
Assert-Equal ($cmds[-1] -join ' ') '/bootsequence {l}' 'the entry is used for the next start only, last'

# The copy on the PC: admins only (boot.wim holds the answer file key), and gone if the PC starts Windows again.
Assert-Equal ((Get-LocalBootFolderAclArgs) -join ' ') 'C:\_ImagingBoot /inheritance:r /grant:r *S-1-5-32-544:(OI)(CI)F *S-1-5-18:(OI)(CI)F' 'C:\_ImagingBoot: no inherited access, Administrators and SYSTEM only'
$clean = Get-LocalBootCleanupCommand -BootEntry '{l}'
Assert-Equal $clean 'cmd.exe /c rd /s /q C:\_ImagingBoot & bcdedit /delete {l} /f & schtasks /Delete /TN ImagingTool\RemoveImagingBoot /F' 'the startup task removes WinPE, its boot entry and itself'
Assert-Equal ($clean.Length -le 261) $true 'the task command fits schtasks /TR'
$reimage = Get-Content -Raw (Join-Path $repo 'src/RemoteReimage.psm1')

# The restart notice: our own window with Reboot now and Close (Windows' shutdown /t notice has only Close).
$restartXml = [xml]((Get-ReimageRestartTaskXml).Replace('{START}', '2026-11-22T20:00:00').Replace('{END}', '2026-11-22T21:00:00'))
Assert-Equal $restartXml.Task.Principals.Principal.UserId 'S-1-5-18' 'the restart task runs as SYSTEM'
Assert-Equal $restartXml.Task.Triggers.TimeTrigger.StartBoundary '2026-11-22T20:00:00' 'the restart task runs at the time filled on the PC'
Assert-Equal $restartXml.Task.Settings.DeleteExpiredTaskAfter 'PT0S' 'the restart task deletes itself if Windows comes back'
Assert-Equal $restartXml.Task.Actions.Exec.Arguments (Get-ReimageRestartCommand) 'the restart task runs the restart command'
Assert-Equal ((Get-ReimageRestartCommand) -match 'shutdown\.exe /r /t 0 /f') $true 'the restart task restarts at once'
Assert-Equal ((Get-ReimageRestartCommand) -match 'schtasks /Delete /TN ImagingTool\\ReimageNotice /F') $true 'the restart task closes the notice task'
$noticeXml = [xml](Get-ReimageNoticeTaskXml)
Assert-Equal $noticeXml.Task.Principals.Principal.GroupId 'S-1-5-32-545' 'the notice runs in the session of each user signed in'
Assert-Equal $noticeXml.Task.Principals.Principal.RunLevel 'LeastPrivilege' 'the notice runs with the user''s own rights'
Assert-Equal ($noticeXml.Task.Actions.Exec.Arguments -match [regex]::Escape('-File C:\_ImagingBoot\Notice\ReimageNotice.ps1')) $true 'the notice task runs the notice script'
Assert-Equal ((Get-ReimageNoticeFolderAclArgs) -join ' ') 'C:\_ImagingBoot\Notice /grant *S-1-5-32-545:(OI)(CI)RX' 'users can read the notice folder only'
$noticeScript = Get-ReimageNoticeScript -Message "IT is reinstalling Windows. Don't lose your work."
$parseErrors = $null
[void][Management.Automation.Language.Parser]::ParseInput($noticeScript.Replace('{DEADLINE}', '0'), [ref]$null, [ref]$parseErrors)
Assert-Equal @($parseErrors).Count 0 'the notice script parses (a quote in the message is escaped)'
Assert-Equal ($noticeScript -match "\.Text = 'Reboot now'") $true 'the notice has Reboot now'
Assert-Equal ($noticeScript -match "\.Text = 'Close'") $true 'the notice keeps Close'
Assert-Equal ($noticeScript -match [regex]::Escape("schtasks.exe /Run /TN 'ImagingTool\ReimageRestart'")) $true 'Reboot now runs the restart task'
Assert-Equal ($noticeScript -match "Don''t lose your work") $true 'the message is in the window'
Assert-Equal ($reimage -match 'RegisterTask\(''ReimageRestart'', \$xml, 6, \$null, \$null, 5, \$Notice\.RestartSddl\)') $true 'signed-in users may run the restart task'
Assert-Equal ($reimage -match "if \(-not \`$scheduled\) \{\s+# /d p:4:1") $true 'shutdown /t is only the fallback when the task cannot be made'
$aclAt = $reimage.IndexOf('& icacls.exe ([string[]]$AclArgs)'); $copyAt = $reimage.IndexOf("Copy-ToRemoteChannel -Channel `$ch -Path `$BootWim")
Assert-Equal ($aclAt -gt 0 -and $aclAt -lt $copyAt) $true 'the folder is locked before boot.wim is copied in'
Assert-Equal ($reimage -match "schtasks\.exe /Create /TN 'ImagingTool\\RemoveImagingBoot'") $true 'the cleanup task is created with the boot entry'
$start = Get-Content -Raw (Join-Path $repo 'src/Start-RemoteReimage.ps1')
Assert-Equal ($start -match '(?s)did not start the deploy within.{0,300}|Remove-AgentJob[^\r\n]*\r?\n[^\r\n]*did not start the deploy') $true 'a time-out removes the agent job (its startup task takes WinPE off the disk)'
Assert-Equal ($start -match 'Get-StartedJob -ContentRoot \$ContentRoot -Serial \$p\.Serial -RequestedAt') $true 'the console matches the started job by its own time stamp'

# The build gives WinPE this PC's time zone.
$media = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($media -match '/Set-TimeZone:\$tz') $true 'the build sets the WinPE time zone'

# Deploy-Image takes the job before the wizard, and keeps the name and OU.
$deploy = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.ps1')
Assert-Equal ($deploy -match "Import-Module \(Join-Path \`$PSScriptRoot 'RemoteReimage.psm1'\)") $true 'Deploy-Image loads RemoteReimage.psm1'
$find = $deploy.IndexOf('$root = Find-ContentRoot'); $take = $deploy.IndexOf('Receive-ReimageJob'); $naming = $deploy.IndexOf('$jobOU = '); $wizard = $deploy.IndexOf('Show-DeployWizard -Hardware')
Assert-Equal ($find -lt $take -and $take -lt $naming -and $naming -lt $wizard) $true 'the job is taken once the share is mapped, before the wizard'
Assert-Equal ($deploy -match '\$script:CanAskSecrets = -not \$NoPrompt -and -not \$job') $true 'a reimaged PC never waits for a typed password'
Assert-Equal ($deploy -match "-or \`$job\) \{") $true 'a job starts without the wizard'
Assert-Equal ($deploy -match '\$jobOU = if \(\$job\) \{ "\$\(\$job\.ou\)" \}' -and $deploy -match '-JobOU \$jobOU') $true 'the job OU replaces the answer file OU'
Assert-Equal ($deploy -match '\$job -and -not \$answer\.Shutdown -and -not \$answer\.Reboot\) \{ \$answer\.Reboot = \$true') $true 'a reimaged PC restarts into Windows by itself'

# Check online: says why a PC can't be reached, with local listeners standing in for the PC's ports.
$winrm = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $winrm.Start()
$smb = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $smb.Start()
$closed = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $closed.Start(); $closedPort = $closed.LocalEndpoint.Port; $closed.Stop()
try {
    $wp = $winrm.LocalEndpoint.Port; $sp = $smb.LocalEndpoint.Port
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1', 'pc-that-does-not-exist.invalid' -Port $wp -SmbPort $sp -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].State 'Yes' 'a PC that answers on the WinRM port is online'
    Assert-Equal $s['127.0.0.1'].Method 'WinRM' 'WinRM first when it answers'
    Assert-Equal $s['pc-that-does-not-exist.invalid'].State 'Not found' 'a name that does not resolve says Not found'
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1' -Port $closedPort -SmbPort $sp -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].State 'Yes (SMB)' 'remoting off but file sharing on: reimaged through the admin share'
    Assert-Equal $s['127.0.0.1'].Method 'Smb' 'the admin share is the fallback'
    Assert-Equal $s['127.0.0.1'].Online $true 'the admin share counts as online'
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1' -Port $closedPort -SmbPort $closedPort -OtherPorts $sp -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].State 'No access' 'a PC that answers on another port only is on, with both ways blocked'
    Assert-Equal $s['127.0.0.1'].Online $false 'no way in is not online'
    # DPF5VT945 (Patrick, 2026-11-27): only the RPC port 135 answers, so the agent goes in over WMI.
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1' -Port $closedPort -SmbPort $closedPort -OtherPorts $sp -RpcPort $sp -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].State 'Yes (WMI)' 'a PC that answers on the RPC port only is reached over WMI'
    Assert-Equal $s['127.0.0.1'].Method 'Wmi' 'WMI is the last way in'
    Assert-Equal $s['127.0.0.1'].Online $true 'WMI counts as online'
    Assert-Equal $s['127.0.0.1'].Rpc $true 'the check says the RPC port answered'
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1' -Port $closedPort -SmbPort $sp -OtherPorts $sp -RpcPort $sp -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].Method 'Smb' 'the admin share before WMI when both answer'
    $s = Get-RemoteOnlineState -ComputerName '127.0.0.1' -Port $closedPort -SmbPort $closedPort -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['127.0.0.1'].State 'No answer' 'a PC that answers on no port says No answer'
    $s = Get-RemoteOnlineState -ComputerName 'localhost.pc-that-does-not-exist.invalid' -Port $wp -SmbPort $sp -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['localhost.pc-that-does-not-exist.invalid'].Address 'localhost' 'a full name that does not resolve is tried by its short name'
    # A name with several addresses (a second adapter, a VPN): DNS hands them out in turn, and the same PC showed
    # 10.10.64.51 Yes (SMB), then 10.10.2.1 No access (Patrick, 2026-11-25). Every address is knocked on, the best wins.
    # 192.0.2.1 (a documentation address nobody answers on) stands in for the address the console can't reach.
    $s = Get-RemoteOnlineState -ComputerName 'localhost' -KnownAddress @{ 'localhost' = @('192.0.2.1') } -Port $closedPort -SmbPort $sp -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['localhost'].Ip '127.0.0.1' 'the address that answers wins over the one tried first'
    Assert-Equal $s['localhost'].State 'Yes (SMB)' 'the state is the one at the address that answers'
    Assert-Equal $s['localhost'].Address 'localhost' 'the name is kept when it leads to the address that answers'
    Assert-Equal ($s['localhost'].Detail -match '192\.0\.2\.1 No answer') $true 'the detail says what the other address answered'
    Assert-Equal (@($s['localhost'].Addresses) -join ',') '192.0.2.1,127.0.0.1' 'the agent-reported address is tried first, then DNS'
    $s = Get-RemoteOnlineState -ComputerName 'localhost' -KnownAddress @{ 'localhost' = @('192.0.2.1') } -Port $closedPort -SmbPort $closedPort -OtherPorts $closedPort -TimeoutMs 2000
    Assert-Equal $s['localhost'].Ip '192.0.2.1' 'nothing answers: the address the PC reported itself is shown'
    Assert-Equal $s['localhost'].Address '192.0.2.1' 'an address DNS does not give first is used by IP, not by the name'
    # The console's background check: the same call in its own runspace hands back the hashtable.
    $bg = [powershell]::Create()
    try {
        [void]$bg.AddScript({ param($Module, $Names, $P) Import-Module $Module -Force; Get-RemoteOnlineState -ComputerName $Names -Port $P -SmbPort $P -OtherPorts $P -TimeoutMs 2000 }).AddArgument((Join-Path $repo 'src/RemoteReimage.psm1')).AddArgument([string[]]@('127.0.0.1')).AddArgument($wp)
        $handle = $bg.BeginInvoke()
        Assert-Equal $handle.AsyncWaitHandle.WaitOne(20000) $true 'the background check finishes'
        $h = @($bg.EndInvoke($handle))[0]
        # Every object is -is [psobject], and .BaseObject on a hashtable is a key lookup: unwrap through .PSObject.
        if ($null -ne $h) { $h = $h.PSObject.BaseObject }
        Assert-Equal ($h -is [hashtable]) $true 'the background check hands back the hashtable'
        Assert-Equal $h['127.0.0.1'].State 'Yes' 'the background check gives the same answer'
    } finally { $bg.Dispose() }
} finally { $winrm.Stop(); $smb.Stop() }
# PCs that are off don't hold everyone up: the wait ends once no attempt has finished for QuietMs.
$never = [Threading.Tasks.TaskCompletionSource[bool]]::new()
$quick = [Threading.Tasks.Task]::FromResult($true)
$clock = [Diagnostics.Stopwatch]::StartNew()
Wait-PortProbes -Task @($quick, $never.Task) -TimeoutMs 10000 -QuietMs 300
Assert-Equal ($clock.ElapsedMilliseconds -lt 3000) $true "the wait ends after the quiet time, not the timeout ($($clock.ElapsedMilliseconds) ms)"
$clock.Restart()
Wait-PortProbes -Task @($quick, $never.Task) -TimeoutMs 600 -QuietMs 0
Assert-Equal ($clock.ElapsedMilliseconds -ge 500) $true 'QuietMs 0 waits the whole timeout'
$clock.Restart()
Wait-PortProbes -Task @($quick) -TimeoutMs 10000 -QuietMs 5000
Assert-Equal ($clock.ElapsedMilliseconds -lt 1000) $true 'all done: no waiting at all'
# Name and IP agree: DNS can give an old address where another PC answers now (Patrick, 2026-11-23).
function New-TestNbstatAnswer([string]$Name) {
    $b = [Collections.Generic.List[byte]]::new()
    $b.AddRange([byte[]]@(0x49, 0x54, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0, 0x20))
    $b.AddRange([byte[]](@(0x43, 0x4B) + @(0x41) * 30)); $b.Add(0)
    $b.AddRange([byte[]]@(0, 0x21, 0, 1, 0, 0, 0, 0, 0, 37, 2))
    foreach ($e in @(@('CORP', 0x84), @($Name, 0x04))) {
        $b.AddRange([Text.Encoding]::ASCII.GetBytes($e[0].PadRight(15))); $b.Add(0); $b.Add([byte]$e[1]); $b.Add(0)
    }
    , $b.ToArray()
}
$req = New-NbstatRequest
Assert-Equal $req.Length 50 'the node status request is 50 bytes'
Assert-Equal ([Text.Encoding]::ASCII.GetString($req, 13, 4)) 'CKAA' 'the request asks for the * name'
Assert-Equal (ConvertFrom-NbstatResponse (New-TestNbstatAnswer 'GWHZLG3')) 'GWHZLG3' 'the computer name is the unique <00> name, not the domain group'
Assert-Equal (ConvertFrom-NbstatResponse ([byte[]]@(1, 2, 3))) '' 'a short answer names nobody'
$pick = Select-ComputerAddress -Name 'gwhzlg3.corp.local' -Candidates '10.1.2.33', '10.1.2.34' -Names @{ '10.1.2.33' = 'LAB-07'; '10.1.2.34' = 'GWHZLG3' }
Assert-Equal $pick.Ip '10.1.2.34' 'the address that answers with the name wins over the first DNS address'
Assert-Equal "$($pick.OldIp) $($pick.OtherName)" '10.1.2.33 LAB-07' 'the old address and who has it now are kept for the detail'
$pick = Select-ComputerAddress -Name 'GWHZLG3' -Candidates '10.1.2.33' -Names @{ '10.1.2.33' = 'LAB-07' }
Assert-Equal "$($pick.Ip)" '' 'an address where another PC answers is never used'
$pick = Select-ComputerAddress -Name 'GWHZLG3' -Candidates '10.1.2.33', '10.1.2.40' -Names @{ '10.1.2.33' = 'LAB-07' }
Assert-Equal $pick.Ip '10.1.2.40' 'an address that does not say its name is kept when the other is someone else'
$pick = Select-ComputerAddress -Name 'GWHZLG3' -Candidates '10.1.2.33' -Names @{}
Assert-Equal $pick.Ip '10.1.2.33' 'no NetBIOS answer (firewall): the DNS address is kept'
Assert-Equal (Select-ComputerAddress -Name 'A-VERY-LONG-PC-NAME' -Candidates '10.0.0.1' -Names @{ '10.0.0.1' = 'A-VERY-LONG-PC-' }).OtherName '' 'NetBIOS names are compared on 15 characters'
# A local UDP listener stands in for the PC's port 137.
$nbUdp = [Net.Sockets.UdpClient]::new([Net.IPEndPoint]::new([Net.IPAddress]::Loopback, 0))
try {
    $nbPort = $nbUdp.Client.LocalEndPoint.Port
    $recv = $nbUdp.ReceiveAsync()
    $ask = [powershell]::Create().AddScript({ param($m, $p) Import-Module $m; (Get-NetBiosComputerNames -Address '127.0.0.1' -Port $p -TimeoutMs 3000)['127.0.0.1'] }).AddArgument((Join-Path $repo 'src/RemoteReimage.psm1')).AddArgument($nbPort)
    $run = $ask.BeginInvoke()
    Assert-Equal ($recv.Wait(3000)) $true 'the node status request reaches the PC'
    $answer = New-TestNbstatAnswer 'PC-42'
    [void]$nbUdp.Send($answer, $answer.Length, $recv.Result.RemoteEndPoint)
    $got = @($ask.EndInvoke($run))[0]
    Assert-Equal $got 'PC-42' 'each address is asked for its name over UDP'
    $ask.Dispose()
} finally { $nbUdp.Close() }
Assert-Equal (Get-OnlineSummaryText -Rows @([pscustomobject]@{ Name = 'GWHZLG3'; State = 'Old DNS'; HasAgent = $false })) '0 of 1 can be reimaged now. GWHZLG3: DNS gives an old address, where another PC answers now. Search it by its IP address.' 'the status line says the DNS address is old'

$t = Get-OnlineSummaryText -Rows @([pscustomobject]@{ Name = 'PC1'; State = 'Yes'; HasAgent = $true }, [pscustomobject]@{ Name = '2J14HL3'; State = ''; HasAgent = $true }, [pscustomobject]@{ Name = 'PC3'; State = 'No access'; HasAgent = $false })
Assert-Equal ($t -like '2 of 3 can be reimaged now. PC3: on, but its firewall blocks*Install agent*') $true 'the status line counts PCs whose agent checks in and names a blocked PC'
$t = Get-OnlineSummaryText -Rows @([pscustomobject]@{ Name = 'PC1'; State = 'Yes (SMB)'; HasAgent = $false })
Assert-Equal $t '0 of 1 can be reimaged now. PC1: no agent yet. Select and click Install agent.' 'a PC on without an agent: Install agent'
$t = Get-OnlineSummaryText -Rows @([pscustomobject]@{ Name = 'PC1'; State = 'Not found' }, [pscustomobject]@{ Name = 'PC2'; State = 'Not found' })
Assert-Equal ($t -like '*PC1 and 1 more: name not found*DNS*') $true 'the status line says names were not found in DNS'
Assert-Equal (Get-OnlineSummaryText -Rows @()) '0 of 0 can be reimaged now.' 'no rows, no hint'

# Without WinRM: the admin share and a one-time service.
Assert-Equal (ConvertTo-AdminSharePath -ComputerName 'PC01' -Path 'C:\_ImagingBoot\boot.wim') '\\PC01\C$\_ImagingBoot\boot.wim' 'a local path maps to the admin share'
Assert-Throws { ConvertTo-AdminSharePath -ComputerName 'PC01' -Path '\\server\x' } 'only local paths map to the admin share'
$sc = Get-RemoteServiceArgs -ComputerName 'PC01' -Name 'ImagingToolRunab12' -Script 'C:\Windows\Temp\ImagingTool-ab12\run.ps1'
Assert-Equal ($sc.Create[0..2] -join ' ') '\\PC01 create ImagingToolRunab12' 'the service is created on the PC'
Assert-Equal ($sc.Create -contains 'LocalSystem') $true 'the service runs as SYSTEM'
Assert-Equal ($sc.Create[4] -like 'C:\Windows\System32\cmd.exe /c start /b *powershell.exe* -File C:\Windows\Temp\ImagingTool-ab12\run.ps1') $true 'cmd start lets PowerShell outlive the service start'
Assert-Equal ($sc.Create[4] -notmatch '"') $true 'the service command has no quotes (sc.exe and Windows PowerShell mangle them)'
Assert-Equal ($sc.Delete -join ' ') '\\PC01 delete ImagingToolRunab12' 'the service is deleted after'
# The runner script, run here as the service would run it on the PC.
$run = Join-Path ([IO.Path]::GetTempPath()) ("runner-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $run | Out-Null
try {
    $pwshExe = (Get-Process -Id $PID).Path
    Export-Clixml -LiteralPath (Join-Path $run 'args.xml') -InputObject @('a b', 3, @('x', 'y')) -Depth 4
    Set-Content -LiteralPath (Join-Path $run 'run.ps1') -Value (Get-RemoteRunnerScript -Folder $run -ScriptBlock { param($Text, $N, $List) "$Text|$($N * 2)|$($List -join '+')"; 'second' })
    & $pwshExe -NoProfile -File (Join-Path $run 'run.ps1')
    Assert-Equal (Test-Path (Join-Path $run 'done.txt')) $true 'the runner says when it is done'
    $raw = Import-Clixml (Join-Path $run 'out.xml'); $out = @($raw)   # as Invoke-RemoteChannel reads it
    Assert-Equal ($out -join ',') 'a b|6|x+y,second' 'the runner passes the arguments and returns every output'
    Remove-Item (Join-Path $run '*') -Force
    Export-Clixml -LiteralPath (Join-Path $run 'args.xml') -InputObject @() -Depth 4
    Set-Content -LiteralPath (Join-Path $run 'run.ps1') -Value (Get-RemoteRunnerScript -Folder $run -ScriptBlock { throw "bcdedit failed: it's broken" })
    & $pwshExe -NoProfile -File (Join-Path $run 'run.ps1')
    Assert-Equal ((Get-Content -Raw (Join-Path $run 'error.txt')).Trim()) "bcdedit failed: it's broken" 'the runner writes the error for the console to throw'
    Assert-Equal (Test-Path (Join-Path $run 'out.xml')) $false 'no output after an error'
    Remove-Item (Join-Path $run '*') -Force
    $steps = Get-LocalBootCommands -RamdiskId '{r}' -LoaderId '{l}'
    Export-Clixml -LiteralPath (Join-Path $run 'args.xml') -InputObject @($steps, 60) -Depth 4
    Set-Content -LiteralPath (Join-Path $run 'run.ps1') -Value (Get-RemoteRunnerScript -Folder $run -ScriptBlock { param($Steps, $Delay) foreach ($a in $Steps) { "$(([string[]]$a).Count):$(([string[]]$a) -join ' ')" }; $Delay })
    & $pwshExe -NoProfile -File (Join-Path $run 'run.ps1')
    $raw = Import-Clixml (Join-Path $run 'out.xml'); $out = @($raw)
    Assert-Equal $out[0] '4:/set {r} ramdisksdidevice partition=C:' 'each bcdedit step keeps its own arguments over the admin share'
    Assert-Equal $out[-1] '60' 'the arguments after the steps arrive too'
} finally { Remove-Item $run -Recurse -Force -ErrorAction SilentlyContinue }
# Without WinRM and file sharing: WMI, the files carried in a registry key.
Assert-Equal (@(Split-WmiText -Text ('x' * 10) -Size 4) -join '|') 'xxxx|xxxx|xx' 'long text is cut for registry values'
Assert-Equal @(Split-WmiText -Text '').Count 0 'no text, no value'
$boot = Get-WmiBootstrapScript -Key 'SOFTWARE\ImagingTool\Remote\ab12' -Folder 'C:\Windows\Temp\ImagingTool-ab12'
$errors = $null; [void][Management.Automation.Language.Parser]::ParseInput($boot, [ref]$null, [ref]$errors)
Assert-Equal @($errors).Count 0 'the WMI bootstrap script parses'
Assert-Equal ($boot -match "'Registry::HKEY_LOCAL_MACHINE\\SOFTWARE\\ImagingTool\\Remote\\ab12'") $true 'the bootstrap reads its own key'
Assert-Equal ($boot -match '(?s)finally \{\s*Set-ItemProperty -LiteralPath \$k -Name ''done''') $true 'the bootstrap always says when it is done'
Assert-Equal ([Text.Encoding]::Unicode.GetBytes($boot).Length * 4 / 3 -lt 8000) $true 'the bootstrap fits on a command line'
Assert-Equal ((Get-WmiProblemText -Message 'WMI on 10.10.2.115: The RPC server is unavailable. (Exception from HRESULT: 0x800706BA)') -like '*WMI-In*') $true 'blocked WMI ports say which firewall rule to allow'
Assert-Equal ((Get-WmiProblemText -Message 'Access is denied.') -like '*not an administrator*') $true 'access denied over WMI says the account is not an admin'
$isAdmin = $false
if ([Environment]::OSVersion.Platform -eq 'Win32NT') { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
if ($isAdmin) {
    # The whole WMI way, on this PC: DCOM to itself, the registry key, Win32_Process, the result back.
    $ch = Open-RemoteChannel -ComputerName 'localhost' -Method Wmi
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("wmi-" + [guid]::NewGuid())
    try {
        $out = @(Invoke-RemoteChannel -Channel $ch -ArgumentList 'a b', 3, @('x', 'y') -ScriptBlock { param($Text, $N, $List) "$Text|$($N * 2)|$($List -join '+')"; 'second' } -TimeoutSeconds 120)
        Assert-Equal ($out -join ',') 'a b|6|x+y,second' 'over WMI the arguments arrive and every output comes back'
        Assert-Throws { Invoke-RemoteChannel -Channel $ch -ScriptBlock { throw 'it broke' } -TimeoutSeconds 120 } 'an error on the PC is thrown over WMI'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $src = Join-Path $dir 'src.bin'; $bytes = [byte[]](0..255) * 2000; [IO.File]::WriteAllBytes($src, $bytes)
        Copy-ToRemoteChannel -Channel $ch -Path $src -Destination (Join-Path $dir 'dst.bin')
        Assert-Equal ((Get-FileHash (Join-Path $dir 'dst.bin')).Hash) ((Get-FileHash $src).Hash) 'a file copied over WMI arrives whole'
        Assert-Equal (Test-Path 'HKLM:\SOFTWARE\ImagingTool\Remote\*') $false 'the registry key is removed after each run'
    } finally { Close-RemoteChannel $ch; Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
} else { Write-Host 'Skipped the WMI channel run: needs Windows and an administrator' }
$mod = Get-Content -Raw (Join-Path $repo 'src/RemoteReimage.psm1')
Assert-Equal ($mod -match 'GetNetworkCredential\(\)\.Password, \$Credential\.UserName') $true 'the share password goes to WNetAddConnection2, never on a command line'
foreach ($f in 'Invoke-LocalDiskBoot') {
    Assert-Equal ($mod -match "(?s)function $f \{.*?Open-RemoteChannel.*?Close-RemoteChannel") $true "$f works over WinRM or the admin share"
}
# A console PC outside the domain (2026-11-16, 2J14HL3): WinRM answers but asks for TrustedHosts.
$trusted = 'Connecting to remote server 2J14HL3.borealc.on.ca failed with the following error message : The WinRM client cannot process the request. If the authentication scheme is different from Kerberos, or if the client computer is not joined to a domain, then HTTPS transport must be used or the destination machine must be added to the TrustedHosts configuration setting.'
Assert-Equal (Test-WinRMSignInError $trusted) $true 'the TrustedHosts error is a sign-in error'
Assert-Equal (Test-WinRMSignInError 'Access is denied.') $false 'access denied is not (the account is wrong, not the console PC)'
Assert-Equal ($mod -match '(?s)Test-WinRMSignInError.*?-Authentication Kerberos') $true 'WinRM tries Kerberos with the account given before giving up'

# WinPE and Windows PowerShell 5.1 read these files: ASCII only.
foreach ($f in 'src/RemoteReimage.psm1', 'src/Start-RemoteReimage.ps1') {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $repo $f))
    Assert-Equal (@($bytes | Where-Object { $_ -gt 127 }).Count) 0 "$f is ASCII"
}

# The Computers tab shows each PC's IP address: the one the online check reached, or the IP a PC was found by.
$mainXaml = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../src/Console/MainWindow.xaml')
Assert-Equal ($mainXaml -match 'Header="IP address" Binding="\{Binding IpAddress\}"') $true 'the Computers grid has an IP address column'
$consoleText = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../src/Console/ImagingConsole.ps1')
Assert-Equal ($consoleText -match '\$row\.IpAddress = \$ip') $true 'each Computers row gets its IP address'
Assert-Equal ($consoleText -match 'Get-RemoteOnlineState -ComputerName \$Names -KnownAddress \$Known') $true 'the online check tries the addresses the agents reported'
# The list shows before the online check is done: the check runs in its own runspace (Patrick, 2026-11-25).
$search = $consoleText.Substring($consoleText.IndexOf('function Search-AdComputers'))
$search = $search.Substring(0, $search.IndexOf("`nfunction "))
Assert-Equal ($search -match 'Get-RemoteOnlineState') $false 'Search does not wait for the online check'
Assert-Equal ($search -match '\$ps\.BeginInvoke\(\)' -and $search -match 'Get-AdComputers') $true 'Active Directory is asked in the background: the tab shows at once (Patrick, 2026-12-01)'
$completeSearch = $consoleText.Substring($consoleText.IndexOf('function Complete-AdSearch'))
$completeSearch = $completeSearch.Substring(0, $completeSearch.IndexOf("`nfunction "))
Assert-Equal ($completeSearch -match 'Start-AdOnlineCheck') $true 'the list shows, then the online check starts in the background'
$rowValues = $consoleText.Substring($consoleText.IndexOf('function Set-AdRowValues'))
$rowValues = $rowValues.Substring(0, $rowValues.IndexOf("`nfunction "))
Assert-Equal ($rowValues -match 'Add-Member' -or $rowValues -match 'Find-AgentCheckIn') $false 'the rows are filled from one check-in table, without Add-Member for each value'
Assert-Equal ($consoleText -match '\$ps\.BeginInvoke\(\)') $true 'the online check runs asynchronously'
Assert-Equal ($consoleText -match 'Get-AgentRowView[^\r\n]*-Checking:') $true 'the Agent column says None, checking... until the check is done'
Assert-Equal ($consoleText -match 'Stop-AdOnlineCheck; Stop-AdSearch \}\)') $true 'closing the console stops a check or search still running'
Assert-Equal ($consoleText -match '\$check\.Ip -and \(\$check\.Online -or -not \$agentIp\)') $true 'a PC the network check could not get into shows the address its agent reported'

# When: the next time the clock shows that time.
$base = [datetime]'2026-11-30T15:00:00'
Assert-Equal (Get-ReimageStartTime -At 'Now' -Now $base) $null 'When Now: no time'
Assert-Equal (Get-ReimageStartTime -At '20:00' -Now $base) ([datetime]'2026-11-30T20:00:00') 'a time later today'
Assert-Equal (Get-ReimageStartTime -At '06:00' -Now $base) ([datetime]'2026-12-01T06:00:00') 'a time that passed: tomorrow'
Assert-Throws { Get-ReimageStartTime -At 'tonight' -Now $base } '*20:00*' 'a time that is not a time'
Assert-Equal "$(Format-ReimageStartTime ([datetime]'2026-11-30T20:00:00') -Now $base)|$(Format-ReimageStartTime ([datetime]'2026-12-01T06:00:00') -Now $base)" '20:00|tomorrow 06:00' 'start time text'

Complete-Tests 'All remote reimage tests passed.'
