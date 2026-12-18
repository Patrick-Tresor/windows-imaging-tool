# Admin console, the agents on imaged PCs (dot-sourced into ImagingConsole.ps1, so it shares its scope): their
# check-ins read in the background for the Computers tab and the Dashboard, and new agent code sent to them as a
# signed update job.

$script:computerHelp = $ui.TxtComputerInfo.ToolTip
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

$script:agentCode = try { Get-AgentCodeHash -Folder $srcDir } catch { '' }

# Executed in the reusable agent runspace. Keep file reads and job publication off the dispatcher.
$script:agentQuery = {
    param($srcDir, $location, $files, $code)
    $ErrorActionPreference = 'Stop'
    if (-not (Get-Module ImagingAgent)) { Import-Module (Join-Path $srcDir 'ImagingAgent.psm1') -DisableNameChecking }
    if (-not (Get-Module RemoteReimage)) { Import-Module (Join-Path $srcDir 'RemoteReimage.psm1') -DisableNameChecking }
    $folder = $location.Folder
    if ($script:lastLocation -ne $location.Key) {
        $script:lastLocation = $location.Key
        $script:agentUpdatesSent = @{}
        $script:agentUpdateRetryAt = @{}
        $script:reimageFileCache = @{}
        $script:nextLookup = [datetime]::MinValue
    }
    $script:root = $location.Root
    $script:agentCode = $code
    $checkIns = @(Get-AgentCheckIns -StatusFolder $folder -Cache $files)
    $refresh = (Get-Date) -ge $script:nextLookup
    if ($refresh) {
        $script:nextLookup = (Get-Date).AddSeconds(30)
        $script:states = @{}
        $script:pending = @{}
        $script:keyId = ''
        $k = Get-AgentPublicKey -ContentRoot $script:root
        if ($k) { $script:keyId = Get-AgentKeyId $k }
        if ($location.Share) {
            $index = Get-ReimageJobIndex -ContentRoot $location.Share -Cache $script:reimageFileCache
            $script:states = Get-ReimageStates -ContentRoot $location.Share -Index $index
            $script:pending = $index.PendingByName
        }
    }
    $keyId = $script:keyId
    $problems = @(& {
        if (-not $code -or -not $keyId) { return }
        # An agent can restart before its acknowledgement reaches the share.
        # After the cooldown the reported code and pending job decide whether to resend.
        foreach ($serial in @($script:agentUpdatesSent.Keys)) {
            if ($script:agentUpdateRetryAt[$serial] -le (Get-Date)) { $script:agentUpdatesSent.Remove($serial) }
        }
        $todo = @(Select-AgentsToUpdate -CheckIns @($CheckIns) -CurrentCode $script:agentCode -Sent $script:agentUpdatesSent | Where-Object { -not (Test-AgentKeyMismatch -Agent $_ -KeyId $keyId) })
        if (-not $todo) { return }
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
                # Allow time for a check-in before attempting another failed install.
                $script:agentUpdateRetryAt[$serial] = (Get-Date).AddMinutes(5)
            } catch {
                $script:agentUpdateRetryAt[$serial] = (Get-Date).AddSeconds(30)
                "Could not send $($a.computerName) the new agent: $($_.Exception.Message)"
            }
        }
    })
    [pscustomobject]@{ Files = $files; Rows = $checkIns; KeyId = $keyId; States = $script:states
        Pending = $script:pending; Refresh = $refresh; Problems = $problems }
}

function Set-AgentRefreshProblem([string]$Text) {
    if ($Text) {
        Show-RefreshProblem $Text
        $ui.TxtComputerInfo.Text = [char]0xE7BA
        $ui.TxtComputerInfo.ToolTip = $Text
        $ui.TxtComputerInfo.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty,'ErrorBrush')
    } else {
        $ui.TxtComputerInfo.ClearValue([Windows.Controls.TextBlock]::TextProperty)
        $ui.TxtComputerInfo.ClearValue([Windows.Controls.TextBlock]::ForegroundProperty)
        $ui.TxtComputerInfo.ToolTip = $script:computerHelp
    }
}

function Start-ConsoleAgentRefresh {
    $location = $script:dashLocation
    if (-not $location -or $script:pendingAgentRefresh -or (Get-Date) -lt $script:agentRetryAt) { return }
    $files = if ($script:agentFiles.Folder -eq $location.Folder) { $script:agentFiles.Cache.Clone() } else { @{} }
    $script:pendingAgentRefresh = Start-ConsoleCall -Runspace (Get-ConsoleRunspace 'agents') -Context $location -Work $script:agentQuery -Arguments @($srcDir, $location, $files, $script:agentCode) -Done {
        param($result, $location)
        $script:pendingAgentRefresh = $null
        if ($script:dashLocation.Key -ne $location.Key) { return }
        if ($result.Error) {
            $script:agentRetryAt = (Get-Date).AddSeconds(15)
            Set-AgentRefreshProblem $result.Error
            return
        }
        $snapshot = $result.Output | Select-Object -Last 1
        if (-not $snapshot) { return }
        if ($snapshot.Problems) { Set-AgentRefreshProblem ($snapshot.Problems -join [Environment]::NewLine) }
        elseif ($snapshot.Refresh) { Set-AgentRefreshProblem '' }
        $changed = $snapshot.Refresh -or (Test-AgentFolderChanged $script:agentCache.Rows $snapshot.Rows)
        Save-ConsoleAgentSnapshot $location.Folder $snapshot.Files $snapshot.Rows
        $script:computerSnapshot = $snapshot
        if (-not $changed) { return }
        if ($ui.Tabs.SelectedItem -eq $ui.TabComputers) { Update-ComputerRowsLive }
        elseif ($ui.Tabs.SelectedItem -eq $ui.TabDashboard) { Update-DashboardAgentRows @($snapshot.Rows) }
    }
}
