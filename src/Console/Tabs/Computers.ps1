# Computers (Active Directory) tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

$script:adRows = @()
$script:adOnline = @{}

function Get-AdSettings {
    # The Computers tab's domain controller (set on Deploy Settings), kept in console.json (never a password).
    # domain is only what an older console saved.
    $c = Get-ConsoleConfig
    if ($c.PSObject.Properties['activeDirectory'] -and $c.activeDirectory) { return $c.activeDirectory }
    [pscustomobject]@{ domain = ''; server = '' }
}

function Save-AdSettings {
    param([string]$Server)
    $c = Get-ConsoleConfig
    $old = Get-AdSettings
    $ad = [pscustomobject]@{
        domain     = "$($old.domain)"
        server     = $(if ($PSBoundParameters.ContainsKey('Server')) { $Server.Trim() } else { "$($old.server)" })
    }
    $c | Add-Member -NotePropertyName activeDirectory -NotePropertyValue $ad -Force
    Save-ConsoleConfig $c
}

function Get-ShareAccount {
    # The account on the Deploy Settings tab, or $null when none is set there.
    if (-not (Test-ContentRoot $script:root)) { return $null }
    $v = Get-DeploySettingsView -ContentRoot $script:root
    if (-not $v.ShareUser) { return $null }
    $v
}

function Get-AdConnection {
    # Where the Computers tab reads Active Directory: the domain controller from Deploy Settings and its domain.
    $ad = Get-AdSettings
    $share = Get-ShareAccount
    $server = "$($ad.server)".Trim()
    [pscustomobject]@{
        Server = $server
        Domain = Resolve-AdDomain -Server $server -Account $(if ($share) { $share.ShareUser }) -Saved "$($ad.domain)" -Default (Get-AdDefaultDomain)
    }
}

function Get-AdCredential {
    # The Deploy Settings account with the password saved there, never asked; $null (the account the console runs
    # as) when Deploy Settings has no account.
    $share = Get-ShareAccount
    if (-not $share) { return $null }
    $pw = Get-SharePassword -ContentRoot $script:root
    if (-not $pw) { throw "No password saved for $($share.ShareUser) on the Deploy Settings tab. Save it there first." }
    [pscredential]::new($share.ShareUser, (ConvertTo-SecureString $pw -AsPlainText -Force))
}

function Get-ReimageShare {
    # Reimage jobs go on the deployment share, where WinPE looks for them. None before a content root is chosen (first
    # start on a new PC), which stopped the console at start (found by tests/ConsoleStartup.Tests.ps1).
    if (-not (Test-ContentRoot $script:root)) { return '' }
    "$((Get-DeploySettings -ContentRoot $script:root).share.path)".Trim()
}

function Get-NetworkBootRebuild {
    # Why Reimage must build the network boot image first, or $null when it is ready (Get-NetworkBootRebuildReason).
    $stale = try { Get-StaleBootImageMessage -Console $script:toolVersion -ContentRoot $script:root } catch { $null }
    $boot = Get-NetworkBootImage -ContentRoot $script:root
    $settingsFile = Join-Path $script:root 'config\deploy-settings.json'
    $newer = $boot.Exists -and (Test-Path -LiteralPath $settingsFile) -and
        (Get-Item -LiteralPath $settingsFile).LastWriteTime -gt (Get-Item -LiteralPath $boot.Path).LastWriteTime
    Get-NetworkBootRebuildReason -Settings (Get-DeploySettings -ContentRoot $script:root) -Boot $boot -Stale "$stale" -SettingsNewer:$newer
}

function Show-AdRows {
    $states = @{}
    if ($script:adRows -and (Test-ContentRoot $script:root)) {
        $share = Get-ReimageShare
        if ($share) { try { $states = Get-ReimageStates -ContentRoot $share } catch { } }
    }
    $checkIns = @(if ($script:adRows) { Get-ConsoleAgentCheckIns })
    Send-AgentUpdates $checkIns
    # Keep the selected PCs selected when the Agent column fills in.
    $picked = @($ui.GridAd.SelectedItems | ForEach-Object Name)
    $script:rowsAd = @(Set-AdRowValues -States $states -CheckIns $checkIns)
    Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd
    if ($picked) { foreach ($row in @($ui.GridAd.ItemsSource | Where-Object { $picked -contains $_.Name })) { [void]$ui.GridAd.SelectedItems.Add($row) } }
    # Install agent and Reimage running now: in each PC's Agent and Reimage columns.
    Update-AdRowJobs
}

function Update-AdRowsLive {
    # While the Computers tab is open, each time an agent checks in (and every 30 s, for PCs that went offline): the
    # Agent, IP and Reimage columns from the latest check-ins, on the
    # same rows (no new list: the scroll position, sort and selection stay). The network check is not run again.
    if (-not $script:adRows -or $script:adCheck -or -not $ui.GridAd.ItemsSource) { return }
    $states = @{}
    $share = Get-ReimageShare
    if ($share) { try { $states = Get-ReimageStates -ContentRoot $share } catch { } }
    $checkIns = @(Get-ConsoleAgentCheckIns)
    Send-AgentUpdates $checkIns
    $null = Set-AdRowValues -States $states -CheckIns $checkIns
    Update-AdRowJobs
    try { $ui.GridAd.Items.Refresh() } catch { }
}

# The columns Set-AdRowValues writes on each Computers row. They are added once per row, then only set: Add-Member
# for each value of each row made the tab slow with hundreds of PCs (Patrick, 2026-12-01).
$script:adRowColumns = @('IpAddress', 'Agent', 'AgentDetail', 'HasAgent', 'Health', 'HealthDetail', 'HealthWarn',
    'Serial', 'AgentOtherKey', 'RenamedTo', 'Reimage')

function Set-AdRowValues($States, $CheckIns) {
    $checkIns = @($CheckIns)
    $states = if ($States) { $States } else { @{} }
    $keyId = Get-ConsoleKeyId
    # PCs a reimage renamed (the answer file names them): their old computer account is still in Active Directory.
    $share = Get-ReimageShare
    $renames = @{}
    if ($share) { try { $renames = Get-ReimageRenames -ContentRoot $share -CheckIns $checkIns } catch { } }
    # Each PC's check-in by name from one table (the first one for a name, in any case), not a search through every
    # check-in for every PC.
    $byName = @{}
    foreach ($c in $checkIns) { $n = "$($c.computerName)"; if ($n -and -not $byName.ContainsKey($n)) { $byName[$n] = $c } }
    $checking = [bool]$script:adCheck
    @(foreach ($row in @($script:adRows)) {
        $props = $row.PSObject.Properties
        if (-not $props['Reimage']) { foreach ($col in $script:adRowColumns) { if (-not $props[$col]) { $props.Add([Management.Automation.PSNoteProperty]::new($col, $null)) } } }
        $check = if ($script:adOnline.ContainsKey($row.Address)) { $script:adOnline[$row.Address] }
        $agent = if ($row.Name -and $byName.ContainsKey("$($row.Name)")) { $byName["$($row.Name)"] } else { $null }
        $view = Get-AgentRowView -Check $check -Agent $agent -Name $row.Name -CurrentCode $script:agentCode -KeyId $keyId -Checking:$checking
        # The address the online check reached; when the network check got no way in, the one the PC's agent reported
        # lately (the PC's own word, DNS can be old); a PC found by IP shows that IP.
        $agentIp = if ($agent -and $agent.Online -and $agent.ipAddress) { "$($agent.ipAddress)" } else { '' }
        $ip = if ($check -and $check.Ip -and ($check.Online -or -not $agentIp)) { $check.Ip } elseif ($agentIp) { $agentIp } elseif ($check -and $check.Ip) { $check.Ip } elseif ($row.Address -match '^\d+(\.\d+){3}$') { $row.Address } else { '' }
        $row.IpAddress = $ip
        $row.Agent = $view.Agent
        $row.AgentDetail = $view.AgentDetail
        $row.HasAgent = [bool]($agent -and $agent.Online)
        # Health column: disk, battery, C: space and updates from the agent's check-in, worst first (Patrick, 2026-12-06).
        $h = Format-PcHealth $(if ($agent -and $agent.PSObject.Properties['health']) { $agent.health }) -FreeC $(if ($agent -and $agent.PSObject.Properties['freeC']) { $agent.freeC })
        $u = Format-PatchLevel $(if ($agent -and $agent.PSObject.Properties['patch']) { $agent.patch })
        $hv = Join-PcHealthView -Health $h -Patch $u
        $row.Health = $hv.Text; $row.HealthDetail = $hv.Detail; $row.HealthWarn = $hv.Warn
        $row.Serial = $(if ($agent) { "$($agent.serial)" } else { '' })
        # An agent that trusts another console key refuses this console's jobs: Reimage installs it again first.
        $row.AgentOtherKey = [bool]($agent -and $agent.Online -and (Test-AgentKeyMismatch -Agent $agent -KeyId $keyId))
        $renamedTo = if ($renames.ContainsKey($row.Name) -and -not $agent) { $renames[$row.Name] } else { '' }
        $row.RenamedTo = $renamedTo
        $row.Reimage = $(if ($states.ContainsKey($row.Name)) { $states[$row.Name] } elseif ($renamedTo) { "Renamed to ${renamedTo}: old account" } else { '' })
        $row
    })
}

function Update-Computers {
    $answers = @(if (Test-ContentRoot $script:root) { Get-ChildItem (Join-Path $script:root 'AnswerFiles') -Filter *.xml -File -ErrorAction SilentlyContinue | ForEach-Object BaseName })
    $picked = $ui.CmbAdAnswer.SelectedItem
    $ui.CmbAdAnswer.ItemsSource = $answers
    # No default answer file: keep the one picked, or the only one there is.
    $ui.CmbAdAnswer.SelectedItem = if ($picked -and $answers -contains $picked) { $picked } elseif ($answers.Count -eq 1) { $answers[0] } else { $null }
    Update-AgentInstaller
    Show-AdRows
}

function Update-AgentInstaller {
    # <share>\Agent\Install-Agent.cmd: for a PC the console cannot reach, run on it as administrator. Never fails the tab.
    try {
        $share = Get-ReimageShare
        $statusFolder = Get-DashboardFolder
        if (-not $share -or $share -notlike '\\*' -or -not $statusFolder -or $statusFolder -notlike '\\*') { return }
        $settings = Get-DeploySettings -ContentRoot $script:root
        $cfg = if ($settings -and $settings.PSObject.Properties['agent']) { $settings.agent } else { $null }
        if ($cfg -and $cfg.PSObject.Properties['enabled'] -and -not $cfg.enabled) { return }
        $key = Get-AgentPublicKey -ContentRoot $script:root -Create
        $config = New-AgentConfig -StatusFolder $statusFolder -PublicKeys @($key) -CheckInSeconds (Get-AgentCheckInSeconds $settings) `
            -Deploy ([pscustomobject]@{ answerFile = ''; image = ''; toolVersion = ''; deployedAt = '' })
        $folder = Publish-AgentInstaller -Folder "$($share.TrimEnd('\'))\Agent" -SourceDir $srcDir -Config $config
        $agentItem = @($ui.GridAd.ContextMenu.Items | Where-Object { $_ -is [Windows.Controls.MenuItem] -and "$($_.Header)" -eq 'Install agent' })[0]
        if ($agentItem) {
            $agentItem.ToolTip = "Puts the agent on the selected PCs over PowerShell remoting or file sharing, for PCs imaged before the agent existed. " +
                "For a PC the console cannot reach: on that PC, right-click $folder\Install-Agent.cmd and pick Run as administrator."
        }
    } catch { }
}

function Search-AdComputers {
    # The whole domain: no OU choice (Patrick, 2026-11-23). Only PCs in Active Directory are listed: the agent checks in
    # as the computer account (a PC outside the domain is reimaged from the USB stick).
    # Active Directory (and the name of a PC typed by IP) is asked in its own runspace, so the tab shows at once and the
    # window stays free while it answers (Patrick, 2026-12-01: the Computers tab took long to load); Complete-AdSearch
    # shows the list, then the online check runs in the background (Start-AdOnlineCheck).
    # -Select: the PC to select once the list shows. -Quiet: a failure is one line in the status bar, not a message.
    param([string]$Select, [switch]$Quiet)
    Stop-AdSearch
    # The Name box takes a name or pattern, an IP address, or both (GWHZLG3 10.1.2.34). With an IP, the PC is
    # reached at that address, so an old DNS record doesn't matter.
    $find = ConvertFrom-AdSearchText $ui.TxtAdName.Text
    $ad = Get-AdSettings
    $cred = Get-AdCredential; $share = Get-ShareAccount
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Name, $Ip, $Server, $Account, $Saved, $Cred)
        try {
            Import-Module $Module -Force
            $note = ''
            if ($Ip -and -not $Name) { $Name = Resolve-AdComputerNameFromIp -Ip $Ip }
            $found = @()
            if ($Name -or -not $Ip) {
                # This PC's own domain is only asked when the domain controller and the account don't name one:
                # asking it can take long on a PC outside the domain.
                $domain = Resolve-AdDomain -Server $Server -Account $Account -Saved $Saved -Default ''
                if (-not $domain) { $domain = Get-AdDefaultDomain }
                $found = @(Get-AdComputers -Domain $domain -Server $Server -Name $Name -Credential $Cred)
            }
            if ($Ip) {
                $found = @($found | Where-Object { $Name -and $_.Name -eq $Name.ToUpperInvariant() })
                # Not in Active Directory (or no name answered): a PC outside the domain can't have the agent.
                if (-not $found) { $note = " $Ip is not a computer in Active Directory: reimage it from the USB stick." }
                foreach ($r in $found) { $r.Address = $Ip }
            }
            [pscustomobject]@{ Rows = $found; Note = $note; Error = '' }
        } catch { [pscustomobject]@{ Rows = @(); Note = ''; Error = $_.Exception.Message } }
    })
    $argList = @((Join-Path $srcDir 'ActiveDirectory.psm1'), "$($find.Name)", "$($find.Ip)", "$($ad.server)".Trim(),
        $(if ($share) { "$($share.ShareUser)" } else { '' }), "$($ad.domain)", $cred)
    foreach ($a in $argList) { [void]$ps.AddArgument($a) }
    $script:adSearch = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Select = $Select; Quiet = [bool]$Quiet }
    $window.Cursor = 'AppStarting'
    Set-Status $(if ($find.Ip -and -not $find.Name) { "Asking $($find.Ip) for its name..." } else { 'Searching Active Directory...' })
    $script:adSearchTimer.Start()
}

$script:adSearch = $null
$script:adSearchTimer = [Windows.Threading.DispatcherTimer]::new()
$script:adSearchTimer.Interval = [timespan]::FromMilliseconds(150)
$script:adSearchTimer.Add_Tick({ try { Complete-AdSearch } catch { Stop-AdSearch; Set-Status "Search failed: $($_.Exception.Message)" } })

function Stop-AdSearch {
    # A new search replaces the one still running: its answer is dropped.
    $s = $script:adSearch
    $script:adSearch = $null
    $script:adSearchTimer.Stop()
    $window.Cursor = $null
    if ($s) { try { [void]$s.PS.BeginStop($null, $null) } catch { } }
}

function Complete-AdSearch {
    # Timer tick: when Active Directory answered, the list shows; the PCs with no agent are then checked in the background.
    $s = $script:adSearch
    if (-not $s) { $script:adSearchTimer.Stop(); return }
    if (-not $s.Handle.IsCompleted) { return }
    $script:adSearchTimer.Stop()
    $script:adSearch = $null
    $window.Cursor = $null
    $r = try { @($s.PS.EndInvoke($s.Handle))[0] } catch { [pscustomobject]@{ Rows = @(); Note = ''; Error = $_.Exception.Message } } finally { try { $s.PS.Dispose() } catch { } }
    if (-not $r) { $r = [pscustomobject]@{ Rows = @(); Note = ''; Error = 'Active Directory gave no answer.' } }
    if ("$($r.Error)") {
        if ($s.Quiet) { Set-Status "Could not connect to Active Directory by itself: $($r.Error)" } else { Show-Error "$($r.Error)" }
        return
    }
    $localNote = "$($r.Note)"
    $script:adRows = @($r.Rows | Where-Object { $_ })
    # The list shows now; the Agent column of PCs with no agent fills in when the check in the background is done (Patrick, 2026-11-25: the
    # tab waited for every PC's network check before it showed anything).
    Start-AdOnlineCheck -Note $localNote
    Show-AdRows
    Set-Status "$($script:adRows.Count) computer(s) found.$(if ($script:adCheck) { ' Checking the PCs with no agent...' } elseif ($script:adRows) { " $(Get-AdOnlineSummary)" })$localNote"
    if ($s.Select) { Select-AdRow $s.Select }
}

function Select-AdRow([string]$Name) {
    # Reimage... from the Dashboard: the PC selected on the Computers tab.
    $ui.TxtFilterAd.Text = ''   # so the PC is visible even when the list was filtered
    $row = @($script:rowsAd | Where-Object { "$($_.Name)" -eq $Name })[0]
    if ($row) {
        $ui.GridAd.SelectedItems.Clear(); $ui.GridAd.SelectedItem = $row; $ui.GridAd.ScrollIntoView($row)
        Set-Status "$Name is selected: choose the answer file and click Reimage."
    } else { Set-Status "$Name is not in the domain list: search for it by name or IP on this tab." }
}

$script:adCheck = $null
$script:adCheckTimer = [Windows.Threading.DispatcherTimer]::new()
$script:adCheckTimer.Interval = [timespan]::FromMilliseconds(250)
$script:adCheckTimer.Add_Tick({ try { Complete-AdOnlineCheck } catch { $script:adCheckTimer.Stop(); $script:adCheck = $null; Set-Status "Online check failed: $($_.Exception.Message)" } })

function Stop-AdOnlineCheck {
    # A new search replaces the check still running: it is told to stop and its answer is dropped.
    $c = $script:adCheck
    $script:adCheck = $null
    $script:adCheckTimer.Stop()
    if ($c) { try { [void]$c.PS.BeginStop($null, $null) } catch { } }
}

function Start-AdOnlineCheck {
    # Get-RemoteOnlineState in its own runspace, so the window stays free while it runs; Complete-AdOnlineCheck
    # takes its answer. Only PCs with no agent checking in are checked: the others are reached through their agent.
    # The addresses an agent that stopped checking in last reported are knocked on first: DNS can be old or give a
    # second adapter's address.
    param([string]$Note = '')
    Stop-AdOnlineCheck
    $script:adOnline = @{}
    if (-not $script:adRows) { return }
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $targets = @(Select-RowsWithoutAgent -Rows $script:adRows -CheckIns $checkIns)
    if (-not $targets) { return }
    $known = Get-AgentKnownAddresses -CheckIns $checkIns -Targets $targets
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Names, $Known)
        Import-Module $Module -Force
        Get-RemoteOnlineState -ComputerName $Names -KnownAddress $Known
    }).AddArgument((Join-Path $srcDir 'RemoteReimage.psm1')).AddArgument([string[]]@($targets | ForEach-Object Address)).AddArgument($known)
    $script:adCheck = [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Note = $Note }
    $script:adCheckTimer.Start()
}

function Complete-AdOnlineCheck {
    # Timer tick: when the background check is done, its answer fills the Agent column (PCs with no agent) and IP address.
    $c = $script:adCheck
    if (-not $c) { $script:adCheckTimer.Stop(); return }
    if (-not $c.Handle.IsCompleted) { return }
    $script:adCheckTimer.Stop()
    $script:adCheck = $null
    try {
        $out = @($c.PS.EndInvoke($c.Handle))
        $h = if ($out) { $out[0] } else { $null }
        # Every object is -is [psobject], and .BaseObject on a hashtable is a key lookup: unwrap through .PSObject.
        if ($null -ne $h) { $h = $h.PSObject.BaseObject }
        $script:adOnline = if ($h -is [hashtable]) { $h } else { @{} }
        if (-not ($h -is [hashtable]) -and $c.PS.Streams.Error.Count) { throw $c.PS.Streams.Error[0].Exception }
    } catch {
        $script:adOnline = @{}
        Show-AdRows
        Set-Status "$($script:adRows.Count) computer(s) found. Online check failed: $($_.Exception.Message)$($c.Note)"
        return
    } finally { try { $c.PS.Dispose() } catch { } }
    Show-AdRows
    Set-Status "$($script:adRows.Count) computer(s) found. $(Get-AdOnlineSummary)$($c.Note)"
}

function Get-AdOnlineSummary {
    # One line: how many can be reimaged (their agent checks in), and what to do about the first one that can't.
    Get-OnlineSummaryText -Rows @($script:adRows | Where-Object { $script:adOnline[$_.Address] -or $_.HasAgent } | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; State = $(if ($script:adOnline[$_.Address]) { $script:adOnline[$_.Address].State } else { '' }); HasAgent = [bool]$_.HasAgent } })
}

function Invoke-AdAutoConnect {
    # The first time the Computers tab opens: list the computers by itself, unless the Deploy
    # Settings account has no saved password yet. A failure is one line in the status bar; Search tries again.
    if (-not (Test-ContentRoot $script:root)) { return }
    # A search already running (Reimage... from the Dashboard) is not replaced.
    if ($script:adSearch) { return }
    if ((Get-ShareAccount) -and -not (Get-SharePassword -ContentRoot $script:root)) { return }
    try { Search-AdComputers -Quiet }
    catch {
        $window.Cursor = $null
        Set-Status "Could not connect to Active Directory by itself: $($_.Exception.Message)"
    }
}

$ui.BtnAdSearch.Add_Click({ Invoke-Safely { Search-AdComputers } })
$ui.TxtAdName.Add_KeyDown({ param($sender, $e) if ($e.Key -eq 'Return') { Invoke-Safely { Search-AdComputers } } })
