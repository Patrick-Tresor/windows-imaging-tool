# Deploy-Image.ps1, part: what goes onto the new Windows for its first start (dot-sourced into Deploy-Image.ps1,
# so it shares its scope): unattend.xml, the applications and tasks, the first boot plan and scripts, the agent,
# sysprep at first start, and the POSTIMAGE tasks run here in WinPE.

function Protect-StagedItem([string]$Path, [switch]$Folder, [switch]$UsersRead) {
    # Administrators and SYSTEM only (Get-AdminOnlyAclArgs): C:\Temp lets every signed-in user change what is in it,
    # and first boot runs the installers there as SYSTEM. -UsersRead: Users may also read and run what is in it (the
    # FIRSTLOGON tasks run as the user who logs on) but not change it. A failure only warns.
    $aclArgs = @(Get-AdminOnlyAclArgs -Path $Path -Folder:$Folder)
    if ($UsersRead) { $aclArgs += "*S-1-5-32-545:$(if ($Folder) { '(OI)(CI)RX' } else { 'RX' })" }
    # Continue: Deploy-Image runs with Stop, and Windows PowerShell 5.1 turns icacls' error line into an exception
    # that would stop the deploy after the wipe, instead of the warning below.
    $ErrorActionPreference = 'Continue'
    $out = & icacls.exe @aclArgs 2>&1
    if ($LASTEXITCODE -ne 0) { Write-DeployLog "Could not limit $Path to administrators (icacls exit $LASTEXITCODE): $(@($out) -join ' ')" -Level WARN }
}

function Copy-AgentToImage([string]$StatusFolder, [string]$Root, $Deploy) {
    # ImagingAgent.ps1 and what it needs into C:\ProgramData\ImagingTool\Agent (administrators and SYSTEM only: it
    # runs as SYSTEM), with agent.json and its task's XML.
    # The console's public key: baked into boot.wim by the build, or on the content root.
    $keys = @(foreach ($p in [IO.Path]::Combine($PSScriptRoot, 'config', 'agent-public-key.xml'), [IO.Path]::Combine($Root, 'config', 'agent-public-key.xml')) {
        if ([IO.File]::Exists($p)) { [IO.File]::ReadAllText($p).Trim() }
    }) | Select-Object -Unique
    $dir = 'W:\ProgramData\ImagingTool\Agent'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Protect-StagedItem -Path $dir -Folder
    foreach ($f in Get-AgentFileNames) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination $dir -Force -ErrorAction Stop }
    $info = [pscustomobject]@{ answerFile = "$($Deploy.answerFile)"; image = "$($Deploy.image)"; toolVersion = "$($Deploy.toolVersion)"; deployedAt = (Get-Date).ToString('o') }
    Save-JsonFile -Path "$dir\agent.json" -InputObject (New-AgentConfig -StatusFolder $StatusFolder -PublicKeys $keys -Deploy $info) -Depth 4
    [IO.File]::WriteAllText("$dir\agent-task.xml", (Get-AgentTaskXml), [Text.Encoding]::Unicode)
    Write-DeployLog ("Agent staged: checks in to $StatusFolder every 30 s; " +
        $(if ($keys) { "takes jobs signed by console key $(@($keys | ForEach-Object { Get-AgentKeyId $_ }) -join ', ')" } else { 'no console key found (config\agent-public-key.xml), so it takes no jobs' }))
}

function Set-SysprepAtDeploy([string]$UnattendXml) {
    # The image was captured without sysprep: copy the first-start sysprep script to the new Windows and make it run
    # once at its next start (src\SysprepAtDeploy.psm1). Its offline registry is loaded with reg.exe, as WinPE has
    # no other way to write it; it is always unloaded again, or bcdboot and the restart would find it in use.
    $ErrorActionPreference = 'Continue'   # reg.exe query writes to stderr for a missing value; failures still throw
    $folder = 'W:\ProgramData\ImagingTool\Sysprep'
    New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null
    # Its unattend.xml holds the passwords, and its scripts run as SYSTEM: ProgramData lets Users read and add files.
    Protect-StagedItem -Path $folder -Folder
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-SysprepAtDeploy.ps1'), (Join-Path $PSScriptRoot 'SysprepAtDeploy.psm1'), (Join-Path $PSScriptRoot 'ScriptLog.psm1'),
        (Join-Path $PSScriptRoot 'Prepare-Reference.ps1') $folder -Force -ErrorAction Stop
    # sysprep /unattend caches its own copy in Windows\Panther; the script deletes this one as soon as sysprep returns.
    $UnattendXml | Set-Content -LiteralPath (Join-Path $folder 'unattend.xml') -Encoding utf8 -ErrorAction Stop
    $hive = 'HKLM\ImagingToolTarget'
    # reg.exe output goes to the log only: the deploy screen shows nothing about sysprep.
    $quietReg = {
        param([string[]]$RegArgs)
        Add-Content -Path 'X:\Windows\Temp\Deploy.log' -Value ("  > reg.exe $($RegArgs -join ' ')") -ErrorAction SilentlyContinue
        $out = & reg.exe @RegArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "reg.exe $($RegArgs[0]) failed (exit $LASTEXITCODE): $out" }
    }
    & $quietReg @('load', $hive, 'W:\Windows\System32\config\SYSTEM')
    try {
        $controlSet = Get-ControlSetName -Lines @(& reg.exe query "$hive\Select" /v Current 2>$null)
        $hasPrevent = Test-RegQueryHasValue -Name 'PreventDeviceEncryption' -Lines @(& reg.exe query "$hive\$controlSet\Control\BitLocker" /v PreventDeviceEncryption 2>$null)
        foreach ($regArgs in (Get-SysprepHookRegArgs -HiveKey $hive -Command (Get-SysprepHookCommand) -ControlSet $controlSet -PreventDeviceEncryption:(-not $hasPrevent))) {
            & $quietReg $regArgs
        }
    }
    finally {
        [GC]::Collect()
        for ($i = 0; $i -lt 5; $i++) {
            & reg.exe unload $hive 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Seconds 1
        }
        if ($LASTEXITCODE -ne 0) { Write-DeployLog "Could not unload the new Windows' registry ($hive)." -Level WARN }
    }
    Save-JsonFile -Path (Join-Path $folder 'sysprep.json') -Depth 6 -InputObject ([pscustomobject]@{ preventDeviceEncryptionSet = (-not $hasPrevent); controlSet = $controlSet })
    Add-Content -Path 'X:\Windows\Temp\Deploy.log' -Value ('{0:yyyy-MM-dd HH:mm:ss} [INFO] Sysprep set up for the first start of this PC.' -f (Get-Date)) -ErrorAction SilentlyContinue
}

function Invoke-Phase([string]$Phase, [object[]]$Tasks, [string]$Root) {
    # POSTIMAGE tasks run here in WinPE with the new Windows at %OSDRIVE% (W:) and content at %DEPLOYROOT%.
    # A task stops the deployment when it fails only when it is set to (stopOnFailure).
    $env:OSDRIVE = 'W:'
    $env:DEPLOYROOT = $Root.TrimEnd('\')
    foreach ($t in @($Tasks | Where-Object Phase -eq $Phase)) {
        Write-DeployLog "Running task $($t.Name)"
        Set-DeployStatus -Step "Running task $($t.Name)"
        # The log stays on the new Windows, next to Deploy.log.
        $logName = Get-TaskLogName $t.Name
        $r = try { Invoke-TaskPack -Definition $t.Definition -Folder $t.Folder -ExtraArguments $t.Arguments -LogPath "W:\Windows\Temp\$logName" -Log { param($m) Write-DeployLog $m } }
             catch { [pscustomobject]@{ Status = 'Failed'; ExitCode = $null; Message = $_.Exception.Message } }
        if ($r.Status -eq 'Succeeded') { Write-DeployLog "  task $($t.Name) OK ($($r.Message))"; continue }
        if ($t.Definition.stopOnFailure) { throw "Task $($t.Name) $($r.Status.ToLowerInvariant()): $($r.Message). See C:\Windows\Temp\$logName." }
        Write-DeployLog "  task $($t.Name) $($r.Status): $($r.Message)" -Level WARN
        Set-DeployStatus -Warning "Task $($t.Name) $($r.Status.ToLowerInvariant())"
    }
}

function Write-DeployUnattend($Answer, [string]$ComputerName, [string]$UnattendXml) {
    # 4. Unattend generated from the answer file. Setup blanks the passwords in it after use.
    Set-DeployStatus -Step 'Writing Windows settings' -Percent 80
    New-Item -ItemType Directory -Path 'W:\Windows\Panther' -Force | Out-Null
    $unattendXml | Set-Content -Path 'W:\Windows\Panther\unattend.xml' -Encoding utf8
    $joinText = if ($answer.Membership -eq 'Domain') { "joins $($answer.Domain) as $((Resolve-JoinAccount -Answer $answer).Account)" } else { "workgroup $($answer.Workgroup)" }
    Write-DeployLog "Unattend written: name $ComputerName, $joinText"
}

function Copy-FirstBootContent([string]$Root, $Answer, [string]$ComputerName, $DeployPlan, $Content, $Hardware, $Settings, $StatusTarget, [string]$StatusId, [string]$ToolVersionText, [datetime]$Started) {
    # 5. Applications and FIRSTBOOT tasks run as SYSTEM from SetupComplete.cmd, before the logon screen.
    # Returns the first boot plan (C:\Temp\firstboot.json).
    $apps = $Content.Apps; $deployTasks = $Content.Tasks; $driverPackName = $Content.DriverPackName
    $logonPlan = @(New-LogonTaskPlan -Tasks $deployTasks)
    Set-DeployStatus -Step 'Staging applications' -Percent 82
    # Both folders are limited to administrators before anything goes in, so what is copied (or downloaded at first
    # boot) in them gets the same rights.
    foreach ($f in 'W:\Temp\Apps', 'W:\Temp\Tasks') {
        New-Item -ItemType Directory -Path $f -Force | Out-Null
        Protect-StagedItem -Path $f -Folder
    }
    foreach ($app in $apps) {
        Write-DeployLog "Staging application $($app.name)"
        $appSource = Get-NearestCopy (Join-Path $DeployPlan.AppRoot $app.name)
        Copy-Item -LiteralPath $appSource -Destination 'W:\Temp\Apps\' -Recurse -Force
    }
    # Library tasks: FIRSTBOOT ones next to the applications, FIRSTLOGON ones where the first user's logon finds them.
    foreach ($t in @($deployTasks | Where-Object Phase -in 'FIRSTBOOT', 'FIRSTLOGON')) {
        $dest = if ($t.Phase -eq 'FIRSTBOOT') { 'W:\Temp\Tasks' } else { 'W:\ProgramData\ImagingTool\Tasks' }
        Write-DeployLog "Staging task $($t.Name) ($($t.Phase))"
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        # FIRSTLOGON tasks run as the user who logs on, maybe an administrator: Users read them but can't change them
        # or add files (ProgramData lets them). Set before the copy, so what goes in gets the same rights.
        if ($t.Phase -eq 'FIRSTLOGON') { Protect-StagedItem -Path $dest -Folder -UsersRead }
        Copy-Item -LiteralPath $t.Folder -Destination $dest -Recurse -Force
    }
    if ($logonPlan) {
        $logonDir = 'W:\ProgramData\ImagingTool\Tasks'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Run-LogonTask.ps1'), (Join-Path $PSScriptRoot 'TaskPack.psm1'), (Join-Path $PSScriptRoot 'LibraryPack.psm1') $logonDir -Force
        Save-JsonFile -Path (Join-Path $logonDir 'logon-tasks.json') -InputObject $logonPlan -Depth 8
        New-Item -Path (Join-Path $logonDir 'firstboot.pending') -ItemType File -Force | Out-Null
    }
    Copy-Item -LiteralPath (Get-FirstBootFileNames -Scripts | ForEach-Object { Join-Path $PSScriptRoot $_ }) 'W:\Temp\'
    # Removes the passwords from unattend.xml once OOBE is over (FirstBoot.ps1 sets up the logon task that runs it).
    # It runs as SYSTEM, so only Administrators and SYSTEM may change it.
    New-Item -ItemType Directory -Path 'W:\ProgramData\ImagingTool' -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Clear-UnattendPasswords.ps1'), (Join-Path $PSScriptRoot 'ScriptLog.psm1') 'W:\ProgramData\ImagingTool\' -Force
    Protect-StagedItem -Path 'W:\ProgramData\ImagingTool\Clear-UnattendPasswords.ps1'
    Protect-StagedItem -Path 'W:\ProgramData\ImagingTool\ScriptLog.psm1'
    $plan = New-FirstBootPlan -Answer $answer -AppDefinitions $apps -Tasks $deployTasks
    # What the post-deploy checks expect at the end of first boot (deploy-settings "checks" turns them off or tunes them).
    $checks = New-PostDeployCheckPlan -Answer $answer -ComputerName $ComputerName -AppDefinitions $apps -Settings $settings
    if ($checks) { $plan | Add-Member -NotePropertyName checks -NotePropertyValue $checks }
    # No driver pack made for this model (any maker the library has no pack for): first boot gets its drivers from
    # Windows Update.
    if (Test-WindowsUpdateDriversNeeded -DriverMatch $DeployPlan.DriverMatch) {
        $plan | Add-Member -NotePropertyName windowsUpdateDrivers -NotePropertyValue $true
        Write-DeployLog 'No driver pack for this model: first boot adds the drivers from Windows Update'
    }
    # What WinPE did, for the end-of-deploy summary first boot writes (also without a status folder).
    $plan | Add-Member -NotePropertyName deploy -NotePropertyValue ([pscustomobject]@{
        started = $Started.ToString('o'); toolVersion = $ToolVersionText; answerFile = $answer.Name; image = (Get-DeployImageName $answer)
        maker = $Hardware.Maker; model = $Hardware.Model; serial = $Hardware.Serial; computerName = $ComputerName
        driverPack = $driverPackName; driversAdded = $script:DriversInjected })
    # The new Windows can keep reporting only to a UNC path (as the computer account), not to WinPE's drive letters.
    if ($statusTarget -and $statusTarget.Unc) {
        $plan | Add-Member -NotePropertyName status -NotePropertyValue ([pscustomobject]@{ folder = $statusTarget.Unc; id = $StatusId })
    }
    # The agent: checks in with the console from Windows and takes the jobs the console signs (reimage). It reports
    # to the same UNC status folder as first boot; FirstBoot.ps1 makes its task. A failure here never stops the deploy.
    # USB deploys get it too: when WinPE could not reach the share (status kept on the stick), the agent still gets
    # the share's Status folder from the settings and checks in once Windows reaches it.
    $agentStatus = Get-AgentStatusFolder -StatusTarget $statusTarget -Settings $settings
    if ($agentStatus) {
        try { Copy-AgentToImage -StatusFolder $agentStatus -Root $root -Deploy $plan.deploy }
        catch { Write-DeployLog "The agent was not put on this PC: $($_.Exception.Message)" -Level WARN }
    } else { Write-DeployLog 'No network share in the settings: the agent is not put on this PC (it would have nowhere to check in)' }
    Save-JsonFile -Path 'W:\Temp\firstboot.json' -InputObject $plan -Depth 8
    # Made here so they get the same rights: first boot only writes into them (its progress, and the file it holds
    # open so only one run goes at a time).
    $checkpointPath = 'W:\Temp\.firstboot-state'
    # A reference PC that was itself deployed by this tool can carry one (its first boot never finished). The disk is
    # already wiped and the image applied here, so stopping would leave the PC with no Windows: start it again instead.
    if (Test-Path -LiteralPath $checkpointPath) {
        Write-DeployLog 'The image already had a first-boot staging folder (C:\Temp\.firstboot-state) from an earlier deploy: replaced with a new one. Recapture the reference to drop it.' -Level WARN
        Remove-Item -LiteralPath $checkpointPath -Recurse -Force -ErrorAction Stop
    }
    $checkpointStage = New-Item -Path $checkpointPath -ItemType Directory -ErrorAction Stop
    $checkpointAcl = Get-AdminOnlyAclArgs -Path $checkpointStage.FullName -Folder
    $null = & icacls.exe @checkpointAcl 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'Could not protect the first-boot staging directory.' }
    Set-Content -Path 'W:\Temp\firstboot-progress.json' -Value '{}' -Encoding ascii
    Set-Content -Path 'W:\Temp\firstboot.lock' -Value '' -Encoding ascii
    foreach ($f in Get-FirstBootFileNames) { Protect-StagedItem -Path "W:\Temp\$f" }
    New-Item -ItemType Directory -Path 'W:\Windows\Setup\Scripts' -Force | Out-Null
    # First boot runs here, before the logon screen: whoever signs in finds the applications installed. A restart
    # in the middle is picked up by the startup task, which carries on after the last finished step.
    @('@echo off', (Get-FirstBootTaskCommand -SetupComplete)) |
        Set-Content -Path 'W:\Windows\Setup\Scripts\SetupComplete.cmd' -Encoding ascii
    $plan
}
