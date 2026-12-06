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
    # The whole domain: no OU choice (Patrick, 2026-11-23). A PC typed by IP can still be found without Active Directory.
    # Active Directory (and the name of a PC typed by IP) is asked in its own runspace, so the tab shows at once and the
    # window stays free while it answers (Patrick, 2026-12-01: the Computers tab took long to load); Complete-AdSearch
    # shows the list, then the online check runs in the background (Start-AdOnlineCheck).
    # -Select: the PC to select once the list shows. -Quiet: a failure is one line in the status bar, not a message.
    param([string]$Select, [switch]$Quiet)
    Stop-AdSearch
    # The Name box takes a name or pattern, an IP address, or both (GWHZLG3 10.1.2.34). With an IP, the PC is
    # reached at that address, so an old DNS record doesn't matter.
    $find = ConvertFrom-AdSearchText $ui.TxtAdName.Text
    $cred = $null; $skipAd = $false
    $ad = Get-AdSettings
    $share = $null
    try { $cred = Get-AdCredential; $share = Get-ShareAccount }
    catch {
        # A PC typed by IP can still be reimaged without Active Directory (a laptop outside the domain).
        if (-not $find.Ip) { throw }
        $skipAd = $true
    }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($Module, $Name, $Ip, $SkipAd, $Server, $Account, $Saved, $Cred)
        try {
            Import-Module $Module -Force
            $note = ''
            if ($Ip -and -not $Name) { $Name = Resolve-AdComputerNameFromIp -Ip $Ip }
            $found = @()
            if (-not $SkipAd -and ($Name -or -not $Ip)) {
                try {
                    # This PC's own domain is only asked when the domain controller and the account don't name one:
                    # asking it can take long on a PC outside the domain.
                    $domain = Resolve-AdDomain -Server $Server -Account $Account -Saved $Saved -Default ''
                    if (-not $domain) { $domain = Get-AdDefaultDomain }
                    $found = @(Get-AdComputers -Domain $domain -Server $Server -Name $Name -Credential $Cred)
                } catch {
                    if (-not $Ip) { throw }
                    $found = @()
                }
            }
            if ($Ip) {
                $found = @($found | Where-Object { $Name -and $_.Name -eq $Name.ToUpperInvariant() })
                if (-not $found) {
                    # Not in Active Directory (or no name answered): a PC outside the domain. It has no agent, so it is
                    # reimaged from the USB stick.
                    $found = @(New-LocalComputerRow -Ip $Ip -Name $Name)
                    $note = " $Ip is not in Active Directory: reimage it from the USB stick."
                }
                foreach ($r in $found) { $r.Address = $Ip }
            }
            [pscustomobject]@{ Rows = $found; Note = $note; Error = '' }
        } catch { [pscustomobject]@{ Rows = @(); Note = ''; Error = $_.Exception.Message } }
    })
    $argList = @((Join-Path $srcDir 'ActiveDirectory.psm1'), "$($find.Name)", "$($find.Ip)", $skipAd, "$($ad.server)".Trim(),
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

function Start-NetworkBootBuild {
    # Builds the network boot image, then starts the reimage waiting in $script:pendingReimage. Reimage calls it when
    # the image is missing, maps another share or is older than the tool (there is no button for it).
    $adk = Update-AdkStatus
    if (-not $adk.Ready) { Show-Error ("Can't build the network boot image on this PC yet:`n`n" + ($adk.Problems -join "`n`n")); return $false }
    $out = Join-Path $script:root 'Boot'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    # No WinPE password: nobody is at the PCs to type it. The share password goes in encrypted with the answer file key.
    $buildArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (ConvertTo-Arg "$srcDir\New-DeploymentMedia.ps1"),
        '-SettingsPath', (ConvertTo-Arg (Join-Path $script:root 'config\deploy-settings.json')), '-Target', 'Wim', '-OutputPath', (ConvertTo-Arg $out))
    $job = Start-ConsoleJob -Name 'network-boot' -ArgumentList $buildArgs -Hidden
    $script:bootBuilding = $true
    Show-BuildProgress -Owner $window -ProgressFile $job.ProgressFile -LogPath $job.LogPath -Process $job.Process -Title 'Building the network boot image' -Hidden -OnFinished {
        $script:bootBuilding = $false
        Invoke-Safely { Start-PendingReimage }
    }
    Set-Status 'Building the network boot image first; the reimage starts when it is done.'
    $true
}

function Start-PendingReimage {
    # The reimage prepared by Reimage..., once the network boot image is ready and the agent installed on the PCs
    # that had none: both run at the same time, and whichever finishes last starts the reimage.
    $p = $script:pendingReimage
    if (-not $p) { return }
    if ($script:bootBuilding -or $p.WaitingAgent) { return }
    $script:pendingReimage = $null
    $why = Get-NetworkBootRebuild
    if ($why) { Show-Error "The reimage did not start: the network boot image build did not finish ($why). Its log is in the Progress window."; return }
    # Only the PCs whose agent checks in now (the ones that just got it included).
    $script:agentCache = $null
    $checkIns = @(Get-ConsoleAgentCheckIns)
    $rows = @($p.Rows | Where-Object { $a = Find-AgentCheckIn -CheckIns $checkIns -ComputerName $_.Name; $a -and $a.Online })
    $left = @($p.Rows | Where-Object { $rows -notcontains $_ } | ForEach-Object Name)
    if (-not $rows) { Show-Error "The reimage did not start: no agent checks in from $($left -join ', ') (see their Agent column)."; return }
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "reimage-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = $_.JoinOU } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Start-RemoteReimage.ps1"),
        '-ContentRoot', (ConvertTo-Arg $p.Share), '-BootWim', (ConvertTo-Arg (Get-NetworkBootImage -ContentRoot $script:root).Path),
        '-AnswerFile', (ConvertTo-Arg $p.Answer), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    # Each PC's agent takes the job: it checks in to the Dashboard's folder, and jobs are signed with this content
    # root's key.
    $statusFolder = Get-DashboardFolder
    if ($statusFolder) { $runArgs += @('-StatusFolder', (ConvertTo-Arg $statusFolder), '-KeyRoot', (ConvertTo-Arg $script:root)) }
    # Each PC is named by the answer file (e.g. its serial) and joins back into the OU it is in now (Patrick, 2026-11-30).
    $runArgs += @('-KeepOU')
    # A time picked in When: the agents keep the job until then (a time that passed while the agents were installed runs now).
    if ($p.StartAt -and $p.StartAt -gt (Get-Date)) { $runArgs += @('-StartAt', (ConvertTo-Arg $p.StartAt.ToString('o'))) }
    $job = Start-ConsoleJob -Name 'reimage' -ArgumentList $runArgs -Hidden
    # Each PC's Reimage column shows its part (RowProgress.ps1), not the Progress window (Patrick, 2026-11-27).
    $null = Start-RowJob -Job $job -Title "Reimaging $($rows.Count) PC(s) with $($p.Answer)$(if ($p.StartAt) { " at $(Format-ReimageStartTime $p.StartAt)" })" -Grid 'ad' -Column 'Reimage' -Keys @($rows | ForEach-Object Name) `
        -Noun 'reimage' -Owner $window -OnFinished { try { Show-AdRows } catch { } }
    Set-Status "Reimage of $($rows.Count) PC(s) started. Each deploy then shows on the Dashboard.$(if ($left) { " Not reimaged (no agent checking in): $($left -join ', ')." })"
}

function Start-AgentInstall {
    # Install agent on -Rows (Install-RemoteAgent.ps1, hidden, shown in each PC's Agent column). It waits for each
    # PC's first check-in. -OnFinished runs when it is done. $false when it can't start (the reason was shown).
    param([object[]]$Rows, [scriptblock]$OnFinished = { try { Show-AdRows } catch { } })
    $statusFolder = Get-DashboardFolder
    if (-not (Get-ReimageShare) -or -not $statusFolder -or $statusFolder -notlike '\\*') {
        Show-Error 'Set Network share on the Deploy Settings tab first: the agents check in to its Status folder.'; return $false
    }
    $local = @($Rows | Where-Object { $_.PSObject.Properties['NotInDomain'] -and $_.NotInDomain })
    if ($local) { Show-Error "$($local[0].Name) is not in the domain: the agent checks in as the computer account, so it only works on domain PCs. Reimage it from the USB stick."; return $false }
    # The key pair is made the first time: the PCs get the public key, the jobs are signed with the private one.
    $null = Get-AgentPublicKey -ContentRoot $script:root -Create
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $targetsFile = Join-Path $env:TEMP "agent-$stamp-$tag-targets.json"
    Save-JsonFile -Path $targetsFile -InputObject @($Rows | ForEach-Object { [ordered]@{ name = $_.Name; address = $_.Address; ou = ''; local = $false; credentialFile = '' } })
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (ConvertTo-Arg "$srcDir\Install-RemoteAgent.ps1"),
        '-ContentRoot', (ConvertTo-Arg $script:root), '-StatusFolder', (ConvertTo-Arg $statusFolder), '-TargetsFile', (ConvertTo-Arg $targetsFile))
    $cred = Get-AdCredential
    if ($cred) {
        $credFile = Join-Path $env:TEMP "agent-$stamp-$tag-cred.xml"
        $cred | Export-Clixml -Path $credFile
        $runArgs += @('-CredentialFile', (ConvertTo-Arg $credFile))
    }
    $job = Start-ConsoleJob -Name 'agent' -ArgumentList $runArgs -Hidden
    $null = Start-RowJob -Job $job -Title "Installing the agent on $($Rows.Count) PC(s)" -Grid 'ad' -Column 'Agent' -Keys @($Rows | ForEach-Object Name) `
        -Noun 'install' -Owner $window -OnFinished $OnFinished
    $true
}

# Right-click a PC: Reimage, Cancel reimage, Install agent, then two submenus (On the PC: jobs through its agent;
# Look up: history, installed apps and what Active Directory keeps for it), then Open the log and Clear the message.
# Right-click a column header: tick the columns to show (kept in console.json).
Add-ColumnChooser -DataGrid $ui.GridAd -Key 'ad'
$adHasAgent = { param($r) [bool]($r -and $r.HasAgent) }
$adInDirectory = { param($r) [bool]($r -and $r.DistinguishedName) }
Add-RowJobMenu -DataGrid $ui.GridAd -Grid 'ad' -Items @(
    @{ Header = 'Reimage...'; Click = { Start-AdReimage } }
    @{ Header = 'Cancel reimage'; Click = { Stop-AdReimage } }
    @{ Header = 'Install agent'; Click = { Install-AgentOnSelected }; ToolTip = 'Puts the agent on the selected PCs over PowerShell remoting or file sharing, for PCs imaged before the agent existed. From then on they check in by themselves and take reimage jobs through it. Newly deployed PCs get it at deploy.' }
    @{ Separator = $true }
    @{ Header = 'On the PC'; When = $adHasAgent; ToolTip = 'Jobs the PC''s agent runs without a reimage. Needs the agent checking in.'; Items = @(
        @{ Header = 'Install an app...'; Click = { Send-AdAgentJob -Action installapps }; When = $adHasAgent
           ToolTip = 'Installs an application pack on this PC through its agent, without reimaging. Whoever is signed in can keep working.' }
        @{ Header = 'Run a task...'; Click = { Send-AdAgentJob -Action runtask }; When = $adHasAgent
           ToolTip = 'Runs a script from the task library on this PC now, through its agent, as SYSTEM.' }
        @{ Header = 'Restart...'; Click = { Send-AdAgentJob -Action restart }; When = $adHasAgent
           ToolTip = 'Restarts this PC through its agent, after a 2-minute notice to whoever is signed in.' }
        @{ Header = 'Rename...'; Click = { Send-AdAgentJob -Action rename }; When = $adHasAgent
           ToolTip = 'Renames this PC through its agent, then restarts it. In a domain the PC renames its own computer account, which the domain may refuse: the Agent column then says why.' }
    ) }
    @{ Header = 'Look up'; Items = @(
        @{ Header = 'Deploy history'; Click = { Show-AdDeployHistory }; ToolTip = 'Every deployment of this PC: date, result, answer file, image and time.' }
        @{ Header = 'Installed apps'; Click = { Show-AdInstalledApps }; ToolTip = 'Every app installed on this PC, with a search box. Double-clicking the PC opens it too.' }
        @{ Header = 'BitLocker recovery key'; Click = { Show-AdBitLockerKey }; When = $adInDirectory
           ToolTip = 'The BitLocker recovery keys saved in Active Directory for this PC (needs the right to read them).' }
        @{ Header = 'LAPS password'; Click = { Show-AdLapsPassword }; When = $adInDirectory
           ToolTip = 'The local administrator password Windows LAPS (or legacy LAPS) saved in Active Directory for this PC.' }
    ) }
    @{ Header = 'Delete old AD account...'; Click = { Remove-AdRenamedAccount }; When = { param($r) [bool]($r -and $r.RenamedTo -and $r.DistinguishedName) }
       ToolTip = 'A reimage renamed this PC (the answer file names it), so this computer account is no longer used. Deletes it from Active Directory, with the Deploy Settings account.' }
)
function Show-PickList {
    # A small list to pick one item from (Install an app...); $null when cancelled.
    param([string]$Title, [string]$Prompt, [string[]]$Items)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 420; $w.Height = 460; $w.WindowStartupLocation = 'CenterOwner'; $w.ResizeMode = 'CanResizeWithGrip'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $dock = New-Object Windows.Controls.DockPanel; $dock.Margin = '14'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,8'
    [Windows.Controls.DockPanel]::SetDock($label, 'Top'); [void]$dock.Children.Add($label)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'OK'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [Windows.Controls.DockPanel]::SetDock($buttons, 'Bottom'); [void]$dock.Children.Add($buttons)
    $list = New-Object Windows.Controls.ListBox; $list.ItemsSource = @($Items); [void]$dock.Children.Add($list)
    $w.Content = $dock
    $pick = @{ Value = $null }
    $ok.Add_Click({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    $list.Add_MouseDoubleClick({ if ($list.SelectedItem) { $pick.Value = "$($list.SelectedItem)"; $w.DialogResult = $true } })
    [void]$w.ShowDialog()
    $pick.Value
}

function Show-NamePrompt {
    # A small box to type a new computer name (Rename...), checked as it is typed with the answer file's rules
    # (Test-UnattendComputerName): OK only for a valid name that differs from the current one; $null when cancelled.
    param([string]$Title, [string]$Prompt, [string]$Current, [string]$Suggested)
    $w = New-Object Windows.Window
    $w.Title = $Title; $w.Owner = $window; $w.Width = 440; $w.SizeToContent = 'Height'; $w.ResizeMode = 'NoResize'; $w.WindowStartupLocation = 'CenterOwner'
    try { $w.Resources.MergedDictionaries.Add($window.Resources) } catch { }
    $panel = New-Object Windows.Controls.StackPanel; $panel.Margin = '16'
    $label = New-Object Windows.Controls.TextBlock; $label.Text = $Prompt; $label.TextWrapping = 'Wrap'; $label.Margin = '0,0,0,10'
    [void]$panel.Children.Add($label)
    $box = New-Object Windows.Controls.TextBox; $box.MaxLength = 15; $box.CharacterCasing = 'Upper'; $box.Text = "$Suggested".ToUpperInvariant()
    [void]$panel.Children.Add($box)
    $why = New-Object Windows.Controls.TextBlock; $why.TextWrapping = 'Wrap'; $why.Margin = '0,6,0,0'; $why.MinHeight = 18
    try { $why.Foreground = $window.FindResource('WarningBrush') } catch { }
    [void]$panel.Children.Add($why)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'; $buttons.Margin = '0,10,0,0'
    $ok = New-Object Windows.Controls.Button; $ok.Content = 'Rename'; $ok.MinWidth = 90; $ok.IsDefault = $true; $ok.Margin = '0,0,8,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = 'Cancel'; $cancel.MinWidth = 90; $cancel.IsCancel = $true
    [void]$buttons.Children.Add($ok); [void]$buttons.Children.Add($cancel)
    [void]$panel.Children.Add($buttons)
    $w.Content = $panel
    $check = {
        $name = $box.Text.Trim()
        $problem = if (-not $name) { '' } elseif ($name -eq "$Current".ToUpperInvariant()) { 'That is its name now.' } else { "$(Test-UnattendComputerName $name)" }
        $why.Text = $problem
        $ok.IsEnabled = [bool]($name -and -not $problem)
    }
    $box.Add_TextChanged($check)
    & $check
    $pick = @{ Value = $null }
    $ok.Add_Click({ $pick.Value = $box.Text.Trim(); $w.DialogResult = $true })
    $w.Add_ContentRendered({ $box.Focus(); $box.SelectAll() })
    [void]$w.ShowDialog()
    $pick.Value
}

function Send-AdAgentJob {
    # Computers tab right-click: Install an app..., Run a task..., Restart..., Rename... through the PC's agent (Patrick, 2026-12-01).
    param([ValidateSet('installapps', 'runtask', 'restart', 'rename')][string]$Action)
    if (-not (Test-RootReady)) { return }
    $row = $ui.GridAd.SelectedItem
    if (-not $row) { return }
    $agent = Find-AgentCheckIn -CheckIns (Get-ConsoleAgentCheckIns) -ComputerName $row.Name
    if (-not $agent -or -not $agent.Online) { Show-Error "$($row.Name) has no agent checking in now: turn it on (and connect it to the network), or Install agent first."; return }
    if ($Action -ne 'installapps' -and -not (Test-AgentFeature -Agent $agent -Feature $Action)) { Show-Error "$($row.Name)'s agent is too old for this. It updates itself while this tab is open; try again in a few minutes."; return }
    $statusFolder = Get-DashboardFolder
    $key = Get-AgentSigningKey -ContentRoot $script:root
    if (-not $key) { Show-Error 'This content root has no agent key (config\secrets\agent-key.xml): the PCs would not trust the job.'; return }
    $who = if ($agent.userSignedIn) { " $($agent.userSignedIn) is signed in." } else { ' Nobody is signed in.' }
    switch ($Action) {
        'installapps' {
            $appRoot = Join-Path $script:root 'Applications'
            $apps = @(Get-AppPackNames -AppRoot $appRoot)
            if (-not $apps) { Show-Error "There is no application pack in $appRoot."; return }
            $app = Show-PickList -Title "Install an app on $($row.Name)" -Prompt 'Pick the application to install. The agent installs it in the background, as first boot does.' -Items $apps
            if (-not $app) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action installapps -Apps @($app) -AppRoot $appRoot -Message "IT is installing $app on this PC."
            Set-Status "Sent $($row.Name) a job to install $app (job $($job.id.Substring(0, 8))). Its Agent column shows how it goes."
        }
        'runtask' {
            $taskRoot = Join-Path $script:root 'Tasks'
            $tasks = @(Get-TaskPackNames -TaskRoot $taskRoot)
            if (-not $tasks) { Show-Error "There is no task in $taskRoot. Add one on the Applications and Tasks tab."; return }
            $task = Show-PickList -Title "Run a task on $($row.Name)" -Prompt 'Pick the task to run. The agent runs it now as SYSTEM, with its timeout and success codes, as first boot does (a FIRSTLOGON task too, so not as the user).' -Items $tasks
            if (-not $task) { return }
            $def = Read-TaskPack -TaskRoot $taskRoot -Name $task
            if ($def.phase -eq 'POSTIMAGE' -and -not (Confirm-Action "$task is a POSTIMAGE task: it was made to run in WinPE on the new Windows partition (W:). Run it on $($row.Name)'s Windows anyway?")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action runtask -Task $task -TaskRoot $taskRoot -Message "IT is running $task on this PC."
            Set-Status "Sent $($row.Name) a job to run $task (job $($job.id.Substring(0, 8))). Its Agent column shows the result."
        }
        'restart' {
            if (-not (Confirm-Action "Restart $($row.Name) in 2 minutes?$who They get a notice to save their work.")) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action restart -DelaySeconds 120 -Message 'IT is restarting this PC in 2 minutes. Save your work.'
            Set-Status "Sent $($row.Name) a restart (job $($job.id.Substring(0, 8)))."
        }
        'rename' {
            $new = Show-NamePrompt -Title "Rename $($row.Name)" -Current $row.Name -Suggested $(if ($agent.serial) { "$($agent.serial)" } else { $row.Name }) `
                -Prompt "New name for $($row.Name): letters, digits and dashes, 15 at most. The PC restarts 2 minutes later to take it.$who"
            if (-not $new) { return }
            $job = New-AgentJob -StatusFolder $statusFolder -PrivateKey $key -CheckIn $agent -Action rename -NewName $new -DelaySeconds 120 -Message "IT is renaming this PC $new. It restarts in 2 minutes: save your work."
            Set-Status "Sent $($row.Name) a rename to $new (job $($job.id.Substring(0, 8))). The new name shows after its restart; the old AD account, if any is left, gets Delete old AD account."
        }
    }
    $script:agentCache = $null
}

function Show-AdBitLockerKey {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.DistinguishedName) { return }
    $conn = Get-AdConnection
    $keys = @(Get-AdBitLockerKeys -DistinguishedName $row.DistinguishedName -Server $conn.Server -Credential (Get-AdCredential))
    if (-not $keys) { Set-Status "No BitLocker recovery key for $($row.Name) in Active Directory (or this account may not read them)."; return }
    $lines = @($keys | ForEach-Object { "Key ID $($_.KeyId.Substring(0, [Math]::Min(8, $_.KeyId.Length)))  saved $(if ($_.Date) { $_.Date.ToString('yyyy-MM-dd HH:mm') } else { '?' })`n$($_.Password)" })
    try { [Windows.Clipboard]::SetText("$($keys[0].Password)") } catch { }
    Show-DetailsWindow -Owner $window -Title 'BitLocker recovery key' -Heading "$($row.Name): match the Key ID the PC shows on its recovery screen" `
        -Lines @($lines -join "`n`n") -Note 'The newest key is copied to the clipboard.'
}

function Show-AdLapsPassword {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.DistinguishedName) { return }
    $conn = Get-AdConnection
    $p = Get-AdLapsPassword -DistinguishedName $row.DistinguishedName -Name $row.Name -Server $conn.Server -Credential (Get-AdCredential)
    if (-not $p) { Set-Status "No LAPS password for $($row.Name) in Active Directory (LAPS is not on, or this account may not read it)."; return }
    if ($p.Encrypted) { Show-Error "$($row.Name)'s LAPS password is encrypted. Install the LAPS PowerShell module on this PC (it comes with Windows 11 and Server 2019+ updates) so the console can decrypt it, or use Get-LapsADPassword."; return }
    try { [Windows.Clipboard]::SetText("$($p.Password)") } catch { }
    Show-DetailsWindow -Owner $window -Title 'LAPS password' -Heading "$($row.Name), $($p.Kind)" `
        -Lines @("Account:    $($p.Account)", "Password:   $($p.Password)", $(if ($p.Expires) { "Changes on: $($p.Expires.ToString('yyyy-MM-dd HH:mm'))" })) `
        -Note 'The password is copied to the clipboard.'
}

function Show-AdInstalledApps {
    # Every app installed on the selected PC (InstalledApps.ps1): its agent's list, else read from the PC now.
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.Name) { Set-Status 'Select a PC first.'; return }
    $folder = $(if (Test-ContentRoot $script:root) { Get-DashboardFolder })
    $cred = $null; $credProblem = ''
    try { if (Test-ContentRoot $script:root) { $cred = Get-AdCredential } } catch { $credProblem = $_.Exception.Message }
    # Its name first, then the address the tab reached (DNS can be old).
    $addresses = [string[]]@(@("$($row.Address)", "$($row.IpAddress)") | Where-Object { $_ })
    $next = Show-InstalledAppsDialog -Owner $window -ComputerName "$($row.Name)" -Address $addresses -Serial "$($row.Serial)" -StatusFolder "$folder" `
        -Credential $cred -CredentialProblem $credProblem -HasAgent:([bool]$row.HasAgent) -SrcDir $srcDir
    if ($next -eq 'installapps') { Send-AdAgentJob -Action installapps }
}
# Double-click a PC (or right-click > Look up > Installed apps): its installed apps (Patrick, 2026-12-01).
$ui.GridAd.Add_MouseDoubleClick({
    param($s, $e)
    Invoke-Safely {
        $hit = $e.OriginalSource -as [Windows.DependencyObject]
        while ($hit -and -not ($hit -is [Windows.Controls.DataGridRow])) { $hit = [Windows.Media.VisualTreeHelper]::GetParent($hit) }
        if ($hit) { Show-AdInstalledApps }
    }
})

function Show-PcDeployHistory {
    param([string]$Serial, [string]$Name)
    # One deploy history window for a PC (Patrick, 2026-12-06): every deployment on the Dashboard and in History,
    # opened from the Computers tab (Look up > Deploy history) and from the Dashboard (right-click > Deploy history).
    if (-not (Test-ContentRoot $script:root)) { return }
    $folder = Get-DashboardFolder
    $live = @(if ($folder) { Get-DeploymentStatus -Folder $folder })
    $history = @(Get-DeploymentHistoryRows -ContentRoot $script:root -DashboardLogFiles @($live | ForEach-Object LogFile))
    $lines = @(Get-PcDeployHistory -Rows (@($live) + @($history)) -Serial $Serial -ComputerName $Name)
    $who = if ($Name) { $Name } else { $Serial }
    if (-not $lines) { Set-Status "No deployment of $who on the Dashboard or in History.$(if (-not $Serial) { ' Its serial is not known (no agent), so only its name was looked for.' })"; return }
    Show-DetailsWindow -Owner $window -Title 'Deploy history' -Heading "${who}: $($lines.Count) deployment(s)" -Lines $lines
}

function Show-AdDeployHistory {
    $row = $ui.GridAd.SelectedItem
    if ($row) { Show-PcDeployHistory -Serial "$($row.Serial)" -Name "$($row.Name)" }
}

function Show-DashDeployHistory {
    $r = $ui.GridDash.SelectedItem
    if ($r) { Show-PcDeployHistory -Serial "$($r.Serial)" -Name "$($r.ComputerName)" }
}
function Remove-AdRenamedAccount {
    $row = $ui.GridAd.SelectedItem
    if (-not $row -or -not $row.RenamedTo -or -not $row.DistinguishedName) { return }
    if (-not (Confirm-Action "Delete the computer account $($row.Name) from Active Directory?`n`nA reimage renamed this PC $($row.RenamedTo), which has its own account now. Its BitLocker recovery keys saved under $($row.Name) go too (the new account has the new ones).`n`n$($row.DistinguishedName)")) { return }
    $conn = Get-AdConnection
    Remove-AdComputerAccount -DistinguishedName $row.DistinguishedName -Server $conn.Server -Credential (Get-AdCredential)
    $script:adRows = @($script:adRows | Where-Object { $_ -ne $row })
    Show-AdRows
    Set-Status "Deleted $($row.Name) from Active Directory (the PC is $($row.RenamedTo) now)."
}
function Start-AdReimage {
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select one or more PCs first (Ctrl+click or Shift+click for several).'; return }
    $answer = $ui.CmbAdAnswer.SelectedItem
    if (-not $answer) { Set-Status 'Choose the answer file to deploy.'; return }
    try { $startAt = Get-ReimageStartTime -At $ui.CmbAdWhen.Text } catch { Show-Error $_.Exception.Message; return }
    $self = @($rows | Where-Object { $_.Name -eq "$env:COMPUTERNAME".ToUpperInvariant() })
    if ($self) { Show-Error "$($self[0].Name) is this PC, the one running the console: reimage it from the USB stick."; return }
    $problems = @(Get-RemoteReimageProblems -Settings (Get-DeploySettings -ContentRoot $script:root))
    if ($problems) { Show-Error $problems[0]; return }
    if ($script:bootBuilding -or $script:pendingReimage) { Show-Error 'A reimage is already waiting (network boot image build or agent install). Try again when it has started.'; return }
    $rebuild = Get-NetworkBootRebuild
    $share = Get-ReimageShare
    if (-not (Test-Path -LiteralPath (Join-Path $share "AnswerFiles\$answer.xml"))) {
        Show-Error "Answer file $answer is not on $share, where the PCs read it. Use the share as the content root, or copy the answer file and its image there."; return
    }
    # Reimage goes through each PC's agent only: a PC without one gets it first (Install agent), then is reimaged
    # once it checks in. A PC outside the domain can't run the agent.
    $local = @($rows | Where-Object { -not $_.HasAgent -and $_.PSObject.Properties['NotInDomain'] -and $_.NotInDomain })
    if ($local) { Show-Error "$($local[0].Name) is not in the domain, so it can't have the agent: reimage it from the USB stick."; return }
    # A PC whose agent trusts another console key (TES: "Refused, it is not signed by the console") gets the agent
    # again too: Install agent gives it this console's key.
    $otherKey = @($rows | Where-Object { $_.HasAgent -and $_.PSObject.Properties['AgentOtherKey'] -and $_.AgentOtherKey })
    $noAgent = @($rows | Where-Object { -not $_.HasAgent }) + $otherKey
    $when = if ($startAt) { " at $(Format-ReimageStartTime $startAt) ($($startAt.ToString('yyyy-MM-dd HH:mm')))" } else { '' }
    $text = "ERASE and reinstall Windows on $($rows.Count) PC(s) with answer file ${answer}${when}?`n`n$(($rows | ForEach-Object Name) -join ', ')`n`n" +
        $(if ($startAt) { 'Each PC must stay on until then. At that time it restarts after a 60 second warning, and anyone logged on loses unsaved work.' }
          else { 'Each PC restarts after a 60 second warning, and anyone logged on loses unsaved work.' })
    if ($noAgent) {
        $names = (@($noAgent | Select-Object -First 5 | ForEach-Object Name) -join ', ') + $(if ($noAgent.Count -gt 5) { ', ...' })
        $text += "`n`nNo agent (or one with another console's key) on ${names}: it is installed first (PowerShell remoting or file sharing, your Deploy Settings account), and each one is reimaged once it checks in. One that can't get it is left as it is."
    }
    if ($rebuild) { $text += "`n`nThe network boot image is built first ($rebuild), which takes a few minutes." }
    # Files people keep only on these PCs (their agents count them about once an hour): nothing copies them.
    $userFiles = @(try { Get-UserFilesWarning -Rows $rows -CheckIns @(Get-ConsoleAgentCheckIns) } catch { })
    if ($userFiles) {
        $text += "`n`nFILES ONLY ON THESE PCS (Desktop, Documents, Downloads, not in OneDrive). They are erased; copy them first if they are needed:`n" +
            ((@($userFiles | Select-Object -First 8) + $(if ($userFiles.Count -gt 8) { "... and $($userFiles.Count - 8) more PC(s)" })) -join "`n")
    }
    if (-not (Confirm-Action $text)) { return }

    $script:pendingReimage = [pscustomobject]@{ Rows = $rows; Answer = "$answer"; Share = $share; WaitingAgent = [bool]$noAgent; StartAt = $startAt }
    if ($rebuild -and -not (Start-NetworkBootBuild)) { $script:pendingReimage = $null; return }
    if ($noAgent) {
        $started = Start-AgentInstall -Rows $noAgent -OnFinished {
            try { Show-AdRows } catch { }
            if ($script:pendingReimage) { $script:pendingReimage.WaitingAgent = $false }
            Invoke-Safely { Start-PendingReimage }
        }
        if (-not $started) { $script:pendingReimage = $null; return }
    }
    if ($noAgent -or $rebuild) {
        $what = if ($noAgent -and $rebuild) { "Installing the agent on $($noAgent.Count) PC(s) and building the network boot image" }
            elseif ($noAgent) { "Installing the agent on $($noAgent.Count) PC(s)" } else { 'Building the network boot image' }
        Set-Status "$what; the reimage starts when it is done."
        return
    }
    Start-PendingReimage
}
$ui.BtnAdReimage.Add_Click({ Invoke-Safely { Start-AdReimage } })
# When: now, or the evening and night hours (any other time can be typed).
foreach ($t in @('Now', '18:00', '19:00', '20:00', '21:00', '22:00', '23:00', '00:00', '02:00', '05:00', '06:00')) { [void]$ui.CmbAdWhen.Items.Add($t) }
$ui.CmbAdWhen.SelectedIndex = 0

function Stop-AdReimage {
    # Cancel reimage (the Computers tab's right-click menu): removes the waiting job of the selected PCs.
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs whose reimage to cancel.'; return }
    $share = Get-ReimageShare
    if (-not $share) { return }
    $n = 0
    foreach ($r in $rows) {
        $job = Find-ReimageJobByName -ContentRoot $share -ComputerName $r.Name
        if ($job) {
            Remove-ReimageJob -ContentRoot $share -Serial $job.serial; $n++
            $statusFolder = Get-DashboardFolder
            if ($statusFolder) { try { Remove-AgentJob -StatusFolder $statusFolder -Serial $job.serial } catch { } }
        }
    }
    Show-AdRows
    Set-Status "Cancelled $n waiting reimage(s). A PC already restarting into WinPE then waits for someone at its screen."
}

function Install-AgentOnSelected {
    # Install agent (the Computers tab's right-click menu).
    if (-not (Test-RootReady)) { return }
    $rows = @($ui.GridAd.SelectedItems)
    if (-not $rows) { Set-Status 'Select the PCs to put the agent on (Ctrl+click or Shift+click for several).'; return }
    if (Start-AgentInstall -Rows $rows) { Set-Status "Installing the agent on $($rows.Count) PC(s). Each one checks in within a few minutes." }
}
