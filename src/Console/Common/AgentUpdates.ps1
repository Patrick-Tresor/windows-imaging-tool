# Admin console, the agents on imaged PCs (dot-sourced into ImagingConsole.ps1, so it shares its scope): their
# check-ins read in the background for the Computers tab and the Dashboard, and new agent code sent to them as a
# signed update job.

$script:agentCache = $null
$script:agentFiles = $null
$script:pendingAgentRefresh = $null
$script:agentRetryAt = [datetime]::MinValue

function Save-ConsoleAgentSnapshot($Folder, $Files, $Rows) {
    $script:agentFiles = [pscustomobject]@{ Folder = $Folder; Cache = $Files }
    $script:agentCache = [pscustomobject]@{ Folder = $Folder; At = Get-Date; Rows = @($Rows) }
}

function Get-ConsoleAgentCheckIns {
    $folder = Get-DashboardFolder
    if (-not $folder) { return @() }
    $current = $script:agentCache
    if ($current -and $current.Folder -eq $folder -and
        ($script:pendingAgentRefresh -or (Get-Date) -lt $script:agentRetryAt -or ((Get-Date) - $current.At).TotalSeconds -lt 10)) {
        return $current.Rows
    }
    # An explicit action still works on the first visit, before the background snapshot exists.
    $files = if ($script:agentFiles.Folder -eq $folder) { $script:agentFiles.Cache.Clone() } else { @{} }
    $rows = try { @(Get-AgentCheckIns -StatusFolder $folder -Cache $files) } catch { @() }
    Save-ConsoleAgentSnapshot $folder $files $rows
    $rows
}

function Test-AgentFolderChanged($Before, $After) {
    if (@($Before).Count -ne @($After).Count) { return $true }
    $old = (Get-AgentCheckInIndex -CheckIns @($Before)).BySerial
    foreach ($row in $After) {
        $p = $old["$($row.serial)"]
        if (-not $p -or $p.ReceivedAt -ne $row.ReceivedAt -or $p.Online -ne $row.Online) { return $true }
    }
    $false
}

function Start-ConsoleAgentRefresh {
    $folder = Get-DashboardFolder
    if (-not $folder -or $script:pendingAgentRefresh -or (Get-Date) -lt $script:agentRetryAt) { return }
    $files = if ($script:agentFiles.Folder -eq $folder) { $script:agentFiles.Cache.Clone() } else { @{} }
    # Every 3 s on the Computers tab and the Dashboard: in a runspace kept open, so the module is imported once.
    $script:pendingAgentRefresh = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'agents') -Arguments @((Join-Path $srcDir 'ImagingAgent.psm1'), $folder, $files) -Context $folder -Work {
        param($module, $folder, $files)
        if (-not (Get-Module ImagingAgent)) { Import-Module $module -DisableNameChecking -ErrorAction Stop }
        [pscustomobject]@{ Files = $files; Rows = @(Get-AgentCheckIns -StatusFolder $folder -Cache $files) }
    } -Done {
        param($result, $folder)
        $script:pendingAgentRefresh = $null
        if ((Get-DashboardFolder) -ne $folder) { return }
        if ($result.Error) { $script:agentRetryAt = (Get-Date).AddSeconds(15); return }
        $snapshot = $result.Output | Select-Object -Last 1
        if (-not $snapshot) { return }
        $changed = Test-AgentFolderChanged $script:agentCache.Rows $snapshot.Rows
        Save-ConsoleAgentSnapshot $folder $snapshot.Files $snapshot.Rows
        if (-not $changed) { return }
        if ($ui.Tabs.SelectedItem -eq $ui.TabComputers) { Update-ComputerRowsLive }
        elseif ($ui.Tabs.SelectedItem -eq $ui.TabDashboard) { Update-DashboardAgentRows @($snapshot.Rows) }
    }
}

# The agent the console has (Get-AgentCodeHash of src): an online agent with other code gets it as a signed update
# job, once per PC while the console runs (Send-AgentUpdates, from the Computers tab and the Dashboard).
$script:agentCode = try { Get-AgentCodeHash -Folder $srcDir } catch { '' }
$script:agentUpdatesSent = @{}
$script:agentUpdateRetryAt = @{}
$script:agentUpdateRoot = ''
function Get-ConsoleKeyId {
    # The id of this content root's agent key (Get-AgentKeyId), '' when it has none yet. Kept per content root.
    $c = $script:consoleKeyId
    if ($c -and $c.Root -eq $script:root -and ((Get-Date) - $c.At).TotalSeconds -lt 30) { return $c.Id }
    $id = try { $k = Get-AgentPublicKey -ContentRoot $script:root; if ($k) { Get-AgentKeyId $k } else { '' } } catch { '' }
    $script:consoleKeyId = [pscustomobject]@{ Root = $script:root; Id = $id; At = Get-Date }
    $id
}
function Send-AgentUpdates([object[]]$CheckIns) {
    # Never fails the page: an update that can't go now is tried at the next refresh (or the next console start).
    try {
        if (-not $script:agentCode -or -not (Test-ContentRoot $script:root)) { return }
        if ($script:agentUpdateRoot -ne $script:root) {
            $script:agentUpdateRoot = $script:root
            $script:agentUpdatesSent.Clear()
            $script:agentUpdateRetryAt.Clear()
        }
        # An agent that trusts another console key would refuse the update: Reinstall agent fixes both.
        $keyId = Get-ConsoleKeyId
        $todo = @(Select-AgentsToUpdate -CheckIns @($CheckIns) -CurrentCode $script:agentCode -Sent $script:agentUpdatesSent | Where-Object { -not (Test-AgentKeyMismatch -Agent $_ -KeyId $keyId) })
        if (-not $todo) { return }
        $folder = Get-DashboardFolder
        $key = Get-AgentSigningKey -ContentRoot $script:root
        if (-not $folder -or -not $key) { return }
        foreach ($a in $todo) {
            # A job already waiting for this PC (a reimage, apps) is left alone: the update goes after it.
            if ([IO.File]::Exists([IO.Path]::Combine((Get-AgentJobFolder -StatusFolder $folder -Serial "$($a.serial)"), 'job.json'))) { continue }
            $serial = "$($a.serial)"
            if ($script:agentUpdateRetryAt[$serial] -gt (Get-Date)) { continue }
            try {
                $null = New-AgentJob -StatusFolder $folder -PrivateKey $key -CheckIn $a -Action update -SourceDir $srcDir -Message 'Agent update'
                $script:agentUpdatesSent[$serial] = $script:agentCode
                $script:agentUpdateRetryAt.Remove($serial)
                Set-Status "Sent $($a.computerName) the new agent ($script:agentCode)."
            } catch {
                $script:agentUpdateRetryAt[$serial] = (Get-Date).AddSeconds(30)
                Set-Status "Could not send $($a.computerName) the new agent: $($_.Exception.Message)"
            }
        }
    } catch { }
}
