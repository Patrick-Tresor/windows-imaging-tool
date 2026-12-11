# Computers (Active Directory) tab of the admin console. Dot-sourced by ImagingConsole.ps1 at script scope, after the shared
# helpers and loaders, so it uses $ui, $window, $script:root and every function defined there.

$script:adRows = @()
$script:adOnline = @{}

function Get-AdSettings {
    # The Computers tab's domain controller (set on Deploy Settings), kept in console.json (never a password).
    $c = Get-ConsoleConfig
    if ($c.PSObject.Properties['activeDirectory'] -and $c.activeDirectory) { return $c.activeDirectory }
    [pscustomobject]@{ server = '' }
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
        Domain = Resolve-AdDomain -Server $server -Account $(if ($share) { $share.ShareUser }) -Default (Get-AdDefaultDomain)
    }
}

function Get-AdCredential {
    # The Deploy Settings account with the password saved there, never asked; $null (the account the console runs
    # as) when Deploy Settings has no account.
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

$script:reimageFileCache = @{}
function Get-ConsoleReimageIndex {
    if (-not (Test-ContentRoot $script:root)) { return $null }
    $share = Get-ConfiguredShare
    if ($share) {
        [pscustomobject]@{ Share = $share; Index = (Get-ReimageJobIndex -ContentRoot $share -Cache $script:reimageFileCache) }
    }
}

function Show-AdRows {
    $checkIns = @(if ($script:adRows) { Get-ConsoleAgentCheckIns })
    Send-AgentUpdates $checkIns
    $picked = @($ui.GridAd.SelectedItems | ForEach-Object Name)
    $script:rowsAd = @(Set-AdRowValues -CheckIns $checkIns)
    Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd
    if ($picked) { foreach ($row in @($ui.GridAd.ItemsSource | Where-Object { $picked -contains $_.Name })) { [void]$ui.GridAd.SelectedItems.Add($row) } }
    Update-AdRowJobs
}

function Update-AdRowsLive {
    # Refresh the same rows so the sort, selection and scroll position stay.
    if (-not $script:adRows -or $script:adCheck -or -not $ui.GridAd.ItemsSource) { return }
    $checkIns = @(Get-ConsoleAgentCheckIns)
    Send-AgentUpdates $checkIns
    $null = Set-AdRowValues -CheckIns $checkIns
    Update-AdRowJobs
    try { $ui.GridAd.Items.Refresh() } catch { }
}

# The columns Set-AdRowValues writes on each Computers row. They are added once per row, then only set: Add-Member
# for each value of each row made the tab slow with hundreds of PCs (Patrick, 2026-12-01).
$script:adRowColumns = @('IpAddress', 'Agent', 'AgentDetail', 'HasAgent', 'Health', 'HealthDetail', 'HealthWarn',
    'Serial', 'AgentOtherKey', 'RenamedTo', 'Reimage', 'ReimagePending')

function Set-AdRowValues($CheckIns) {
    if (-not $script:adRows) { return }
    $keyId = Get-ConsoleKeyId
    $states = @{}
    $renames = @{}
    $pending = @{}
    try {
        $jobs = Get-ConsoleReimageIndex
        if ($jobs) {
            $states = Get-ReimageStates -ContentRoot $jobs.Share -Index $jobs.Index
            $renames = Get-ReimageRenames -ContentRoot $jobs.Share -CheckIns @($CheckIns) -Index $jobs.Index
            $pending = $jobs.Index.PendingByName
        }
    } catch { }
    $byName = (Get-AgentCheckInIndex -CheckIns @($CheckIns)).ByName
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
        $row.ReimagePending = $pending.ContainsKey($row.Name)
        $row.Reimage = $(if ($states.ContainsKey($row.Name)) { $states[$row.Name] } elseif ($renamedTo) { "Renamed to ${renamedTo}: old account" } else { '' })
        $row
    })
}

function Update-Computers {
    Update-AgentInstaller
    Show-AdRows
}

function Update-AgentInstaller {
    # <share>\Agent\Install-Agent.cmd: for a PC the console cannot reach, run on it as administrator. Never fails the tab.
    try {
        $share = Get-ConfiguredShare
        $statusFolder = Get-DashboardFolder
        if (-not $share -or $share -notlike '\\*' -or -not $statusFolder -or $statusFolder -notlike '\\*') { return }
        $key = Get-AgentPublicKey -ContentRoot $script:root -Create
        $script:consoleKeyId = $null
        $config = New-AgentConfig -StatusFolder $statusFolder -PublicKeys @($key) `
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
    # -Text: what to search for (the search box over the list; empty = the whole domain).
    param([string]$Text, [string]$Select, [switch]$Quiet)
    Stop-AdSearch
    Stop-AdOnlineCheck
    # The search box takes a name or pattern, an IP address, or both (GWHZLG3 10.1.2.34). With an IP, the PC is
    # reached at that address, so an old DNS record doesn't matter.
    $find = ConvertFrom-AdSearchText $Text
    $ad = Get-AdSettings
    $cred = Get-AdCredential; $share = Get-ShareAccount
    $context = @{ Root = $script:root; Select = $Select; Quiet = [bool]$Quiet; Text = "$Text".Trim() }
    $argList = @((Join-Path $srcDir 'ActiveDirectory.psm1'), "$($find.Name)", "$($find.Ip)", "$($ad.server)".Trim(),
        $(if ($share) { "$($share.ShareUser)" } else { '' }), $cred)
    $script:adSearch = Start-ConsoleCall -Context $context -Arguments $argList -Work {
        param($Module, $Name, $Ip, $Server, $Account, $Cred)
        try {
            Import-Module $Module -Force
            $note = ''
            if ($Ip -and -not $Name) { $Name = Resolve-AdComputerNameFromIp -Ip $Ip }
            $found = @()
            if ($Name -or -not $Ip) {
                # This PC's own domain is only asked when the domain controller and the account don't name one:
                # asking it can take long on a PC outside the domain.
                $domain = Resolve-AdDomain -Server $Server -Account $Account -Default ''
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
    } -Done { param($result, $context) Complete-AdSearch $result $context }
    $window.Cursor = 'AppStarting'
    Set-Status $(if ($find.Ip -and -not $find.Name) { "Asking $($find.Ip) for its name..." } else { 'Searching Active Directory...' })
}

$script:adSearch = $null
function Stop-AdSearch {
    Stop-ConsoleCall $script:adSearch
    $script:adSearch = $null
    $window.Cursor = $null
}

function Complete-AdSearch($Result, $Context) {
    $script:adSearch = $null
    $window.Cursor = $null
    if ($Context.Root -ne $script:root) { return }
    $s = $Context
    $r = $Result.Output | Select-Object -Last 1
    if ($Result.Error) { $r = [pscustomobject]@{ Error = $Result.Error } }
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
    $script:adSearchedText = "$($s.Text)"
    Show-AdRows
    # The box both filters and searches: if what it holds now hides every PC found (an IP the list doesn't show),
    # it is emptied so the result shows.
    if ($script:adRows -and -not @($ui.GridAd.ItemsSource).Count) { Clear-AdFilterBox }
    Set-Status "$($script:adRows.Count) computer(s) found$(if ($s.Text) { " for '$($s.Text)'" }).$(if ($script:adCheck) { ' Checking the PCs with no agent...' } elseif ($script:adRows) { " $(Get-AdOnlineSummary)" })$localNote"
    if ($s.Select) { Select-AdRow $s.Select }
}

function Select-AdRow([string]$Name) {
    # Reimage... from the Dashboard: the PC selected on the Computers tab.
    Clear-AdFilterBox   # so the PC is visible even when the list was filtered
    $row = @($script:rowsAd | Where-Object { "$($_.Name)" -eq $Name })[0]
    if ($row) {
        $ui.GridAd.SelectedItems.Clear(); $ui.GridAd.SelectedItem = $row; $ui.GridAd.ScrollIntoView($row)
        Set-Status "$Name is selected: right-click it and choose Reimage...."
    } else { Set-Status "$Name is not in the domain list: type its name or IP in the search box and press Enter." }
}

$script:adCheck = $null
function Stop-AdOnlineCheck {
    Stop-ConsoleCall $script:adCheck
    $script:adCheck = $null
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
    $context = @{ Root = $script:root; Note = $Note }
    $script:adCheck = Start-ConsoleCall -Context $context -Arguments @((Join-Path $srcDir 'RemoteReimage.psm1'), @($targets | ForEach-Object Address), $known) -Work {
        param($Module, $Names, $Known)
        Import-Module $Module -DisableNameChecking -ErrorAction Stop
        Get-RemoteOnlineState -ComputerName $Names -KnownAddress $Known
    } -Done { param($result, $context) Complete-AdOnlineCheck $result $context }
}

function Complete-AdOnlineCheck($Result, $Context) {
    $script:adCheck = $null
    if ($Context.Root -ne $script:root) { return }
    $h = $Result.Output | Select-Object -First 1
    if ($null -ne $h) { $h = $h.PSObject.BaseObject }
    $script:adOnline = if ($h -is [hashtable]) { $h } else { @{} }
    Show-AdRows
    if ($Result.Error) {
        Set-Status "$($script:adRows.Count) computer(s) found. Online check failed: $($Result.Error)$($Context.Note)"
        return
    }
    Set-Status "$($script:adRows.Count) computer(s) found. $(Get-AdOnlineSummary)$($Context.Note)"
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

# One search box over the list (Patrick, 2026-12-11: no second Name or IP box and Search button). Typing filters the
# PCs already listed; Enter searches Active Directory for the text; emptying the box after a search lists the whole
# domain again.
$script:adSearchedText = ''
$script:adFilterByCode = $false
function Clear-AdFilterBox {
    # Empties the box without listing the domain again (the code wants the rows it has on screen).
    $script:adFilterByCode = $true
    try { $ui.TxtFilterAd.Text = '' } finally { $script:adFilterByCode = $false }
}

function Update-AdFilter {
    Set-ListFilter -Grid $ui.GridAd -Rows $script:rowsAd -Box $ui.TxtFilterAd
    if ($script:adFilterByCode) { return }
    $text = "$($ui.TxtFilterAd.Text)".Trim()
    if (-not $text) {
        if ($script:adSearchedText -and -not $script:adSearch) { Search-AdComputers -Quiet }
        return
    }
    if ($script:rowsAd -and -not @($ui.GridAd.ItemsSource).Count) { Set-Status "No PC in the list matches '$text': press Enter to search Active Directory." }
}

$ui.TxtFilterAd.Add_TextChanged({ Invoke-Safely { Update-AdFilter } })
$ui.TxtFilterAd.Add_KeyDown({ param($sender, $e) if ($e.Key -eq 'Return') { $e.Handled = $true; Invoke-Safely { Search-AdComputers -Text $ui.TxtFilterAd.Text } } })
