# Computers tab of the admin console: the PCs whose agent checks in to the share's Status folder (no
# Active Directory). Dot-sourced by ImagingConsole.ps1 at script scope, after the shared helpers and
# loaders, so it uses $ui, $window, $script:root and every function defined there.

$script:computerRows = @()

function Get-ShareAccount {
    # The account on the Deploy Settings tab, or $null when none is set there.
    if (-not (Test-ContentRoot $script:root)) { return $null }
    $v = Get-DeploySettingsView -ContentRoot $script:root
    if (-not $v.ShareUser) { return $null }
    $v
}

function Get-ConsoleShareCredential {
    # The Deploy Settings account with the password saved there, never asked; $null (the account the console runs
    # as) when Deploy Settings has no account. Reinstall agent uses it. (Get-ShareCredential in DeployCommon is the
    # deploy's own: it reads the password from the media.)
    $share = Get-ShareAccount
    if (-not $share) { return $null }
    $pw = Get-SharePassword -ContentRoot $script:root
    if (-not $pw) {
        if ($share.PasswordOtherKey) { throw "The password of $($share.ShareUser) was saved with the old content root's key. Type it again on Deploy Settings and Save." }
        throw "No password saved for $($share.ShareUser) on the Deploy Settings tab. Save it there first."
    }
    [pscredential]::new($share.ShareUser, (ConvertTo-SecureString $pw -AsPlainText -Force))
}

function Get-NetworkBootRebuild {
    # Why Reimage must build the network boot image first, or $null when it is ready (Get-NetworkBootRebuildReason).
    $stale = try { Get-StaleBootImageMessage -Console $script:toolVersion -ContentRoot $script:root } catch { $null }
    $boot = Get-NetworkBootImage -ContentRoot $script:root
    $settings = Get-DeploySettings -ContentRoot $script:root
    $newer = $boot.Exists -and (Test-WinPESettingsStale -CurrentChange "$($settings.winpeChangedAt)" -AppliedChange $boot.WinpeSettingsChangedAt -Built $boot.Built)
    Get-NetworkBootRebuildReason -Settings $settings -Boot $boot -Stale "$stale" -SettingsNewer:$newer
}

function ConvertTo-OUFriendlyPath([string]$DN) {
    # OU=Laptops,OU=Sales,DC=corp,DC=local -> Sales/Laptops (top first); the domain part is left out.
    $names = @([regex]::Split("$DN", '(?<!\\),') | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '(?i)^DC=' } |
        ForEach-Object { ($_ -replace '^[A-Za-z]+=', '') -replace '\\(.)', '$1' })
    if (-not $names) { return '' }
    [array]::Reverse($names)
    $names -join '/'
}

function Get-AgentComputerRows($CheckIns) {
    # One row per PC whose agent has checked in. A PC already listed keeps its row object, so the sort, selection
    # and scroll position stay when the list is refreshed.
    $old = @{}
    foreach ($r in @($script:computerRows)) { if ($r.Name) { $old["$($r.Name)"] = $r } }
    @(foreach ($a in @($CheckIns | Where-Object { $_ -and $_.computerName } | Sort-Object computerName)) {
        $name = "$($a.computerName)".ToUpperInvariant()
        $row = if ($old.ContainsKey($name)) { $old[$name] } else {
            [pscustomobject]@{ Name = $name; Address = ''; OUPath = ''; JoinOU = ''; OperatingSystem = ''; OperatingSystemDetail = ''; Model = ''; LastSeenText = '' }
        }
        $ou = if ($a.PSObject.Properties['ou']) { "$($a.ou)" } else { '' }
        # Reached by its name (DNS, Kerberos), never by the IP its check-in reports: any domain PC can write a
        # check-in, and Reinstall agent signs in with the share account wherever Address points.
        $row.Address = $name
        if (-not $ou) { $row.OUPath = '' }
        elseif ($row.JoinOU -cne $ou -or -not $row.OUPath) { $row.OUPath = ConvertTo-OUFriendlyPath $ou }
        # A reimage joins the PC back into the OU it is in now (its agent reads it on the PC); the default Computers
        # container is not an OU, so there the answer file's OU is used.
        $row.JoinOU = $(if ($ou -match '(?i)^OU=') { $ou } else { '' })
        if ($row.OperatingSystemDetail -cne "$($a.os)") {
            $row.OperatingSystem = ConvertTo-ShortOsName "$($a.os)"
            $row.OperatingSystemDetail = "$($a.os)"
        }
        $maker = ConvertTo-MakerName "$($a.maker)"
        $row.Model = "$maker $($a.model)".Trim()
        $row.LastSeenText = "$($a.LastSeenText)"
        $row
    })
}

function Show-ComputerRows {
    Start-ConsoleAgentRefresh
    $checkIns = @($script:agentCache.Rows | Where-Object { $_ })
    $picked = @($ui.GridComputers.SelectedItems | ForEach-Object Name)
    $script:computerRows = @(Get-AgentComputerRows $checkIns)
    $script:rowsComputers = @(Set-ComputerRowValues -CheckIns $checkIns)
    Set-ListFilter -Grid $ui.GridComputers -Rows $script:rowsComputers -Box $ui.TxtFilterComputers
    if ($picked) { foreach ($row in @($ui.GridComputers.ItemsSource | Where-Object { $picked -contains $_.Name })) { [void]$ui.GridComputers.SelectedItems.Add($row) } }
    Update-ComputerRowJobs
}

function Update-ComputerRowsLive {
    # Refresh the same rows so the sort, selection and scroll position stay; a PC whose agent checked in for the
    # first time (or whose check-in is gone) redraws the list.
    $checkIns = @($script:agentCache.Rows | Where-Object { $_ })
    # Check membership once. Sorting both sides before rebuilding the same
    # sorted rows made every agent poll pay for three sorts.
    $names = @{}
    foreach ($agent in $checkIns) { if ($agent.computerName) { $names["$($agent.computerName)"] = $true } }
    if (-not $ui.GridComputers.ItemsSource -or $names.Count -ne $script:computerRows.Count) { Show-ComputerRows; return }
    foreach ($row in $script:computerRows) {
        if (-not $names.ContainsKey($row.Name)) { Show-ComputerRows; return }
    }
    if ($ui.TxtFilterComputers.Text) { Show-ComputerRows; return }
    $script:computerRows = @(Get-AgentComputerRows $checkIns)
    $null = Set-ComputerRowValues -CheckIns $checkIns
    Update-ComputerRowJobs
    try { $ui.GridComputers.Items.Refresh() } catch { }
}

# The columns Set-ComputerRowValues writes on each Computers row. They are added once per row, then only set: Add-Member
# for each value of each row made the tab slow with hundreds of PCs.
$script:computerRowColumns = @('IpAddress', 'Agent', 'AgentDetail', 'HasAgent',
    'Serial', 'Uuid', 'AgentOtherKey', 'Reimage', 'ReimagePending')

function Set-ComputerRowValues($CheckIns) {
    if (-not $script:computerRows) { return }
    $keyId = $script:computerSnapshot.KeyId
    $states = if ($script:computerSnapshot.States) { $script:computerSnapshot.States } else { @{} }
    $pending = if ($script:computerSnapshot.Pending) { $script:computerSnapshot.Pending } else { @{} }
    $byName = (Get-AgentCheckInIndex -CheckIns @($CheckIns)).ByName
    @(foreach ($row in @($script:computerRows)) {
        $props = $row.PSObject.Properties
        if (-not $props['Reimage']) { foreach ($col in $script:computerRowColumns) { if (-not $props[$col]) { $props.Add([Management.Automation.PSNoteProperty]::new($col, $null)) } } }
        $agent = if ($row.Name -and $byName.ContainsKey("$($row.Name)")) { $byName["$($row.Name)"] } else { $null }
        $view = Get-AgentRowView -Agent $agent -CurrentCode $script:agentCode -KeyId $keyId
        $row.IpAddress = $(if ($agent -and $agent.ipAddress) { "$($agent.ipAddress)" } else { '' })
        $row.Agent = $view.Agent
        $row.AgentDetail = $view.AgentDetail
        $row.HasAgent = [bool]($agent -and $agent.Online)
        $row.Uuid = "$($agent.uuid)"
        $row.Serial = $(if ($agent) { "$($agent.serial)" } else { '' })
        # An agent that trusts another console key refuses this console's jobs: Reimage installs it again first.
        $row.AgentOtherKey = [bool]($agent -and $agent.Online -and (Test-AgentKeyMismatch -Agent $agent -KeyId $keyId))
        $row.ReimagePending = $pending.ContainsKey($row.Name)
        $row.Reimage = $(if ($states.ContainsKey($row.Name)) { $states[$row.Name] } else { '' })
        $row
    })
}

function Update-Computers {
    Update-AgentInstaller
    Show-ComputerRows
}

function Update-AgentInstaller {
    # <share>\Agent\Install-Agent.cmd: for a PC the console cannot reach, run on it as administrator. Never fails the tab.
    try {
        $share = Get-ConfiguredShare
        $statusFolder = Get-DashboardFolder
        if (-not $share -or $share -notlike '\\*' -or -not $statusFolder -or $statusFolder -notlike '\\*') { return }
        $key = Get-AgentPublicKey -ContentRoot $script:root -Create
        $config = New-AgentConfig -StatusFolder $statusFolder -PublicKeys @($key) `
            -Deploy ([pscustomobject]@{ answerFile = ''; image = ''; toolVersion = ''; deployedAt = '' })
        $folder = Publish-AgentInstaller -Folder "$($share.TrimEnd('\'))\Agent" -SourceDir $srcDir -Config $config
        $agentItem = @($ui.GridComputers.ContextMenu.Items | Where-Object { $_ -is [Windows.Controls.MenuItem] -and "$($_.Header)" -eq 'Reinstall agent' })[0]
        if ($agentItem) {
            $agentItem.ToolTip = "Puts the agent on the selected PCs over PowerShell remoting or file sharing, for PCs imaged before the agent existed. " +
                "For a PC the console cannot reach: on that PC, right-click $folder\Install-Agent.cmd and pick Run as administrator."
        }
    } catch { Write-ConsoleNote $_ }
}

function Select-ComputerRow([string]$Name) {
    # Reimage... from the Dashboard: the PC selected on the Computers tab.
    $ui.TxtFilterComputers.Text = ''   # so the PC is visible even when the list was filtered
    $row = @($script:rowsComputers | Where-Object { "$($_.Name)" -eq $Name })[0]
    if ($row) {
        $ui.GridComputers.SelectedItems.Clear(); $ui.GridComputers.SelectedItem = $row; $ui.GridComputers.ScrollIntoView($row)
    } else { Show-Error "$Name has no agent checking in, so it is not on the Computers tab." }
}

# The search box: narrows the grid as you type (the full list stays in $script:rowsComputers); Esc clears it, as on every tab.
$ui.TxtFilterComputers.Add_TextChanged({
    Request-ListFilter $ui.TxtFilterComputers $script:rowsComputers.Count { Set-ListFilter -Grid $ui.GridComputers -Rows $script:rowsComputers -Box $ui.TxtFilterComputers }
})
Add-FilterBoxEscape $ui.TxtFilterComputers
