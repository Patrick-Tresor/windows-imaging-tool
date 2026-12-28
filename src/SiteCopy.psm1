# Site copies of the content (Patrick, 2026-12-28: "copies of the content at each site, so remote sites don't pull the
# image over the WAN"). Deploy Settings lists each site's share and the networks it serves; Sync-SiteContent.ps1
# copies Images, Drivers and Applications there (nightly task and Copy now), and WinPE on a PC in one of those networks
# takes the big files from it (Connect-SiteShare, Get-NearestCopy in DeployCommon). Console side only.
Set-StrictMode -Version 2.0

$script:TaskPath = '\ImagingTool\'
$script:TaskName = 'SiteCopy'
$script:StatusFile = 'Logs\SiteCopy\site-copy.json'

function ConvertFrom-SiteCopyText {
    <#
    .SYNOPSIS
        Deploy Settings' Site copies box, one site per line: its share, then the networks whose PCs use it.
            \\SITE2-SRV\Deploy  10.20.0.0/16, 10.21.4.0/24
        Returns Sites (path, subnets) and Problems (one short sentence each). MainShare: the content share, which can't
        also be a site copy.
    #>
    param([AllowEmptyString()][string]$Text, [string]$MainShare)
    $sites = @(); $problems = @()
    $seen = @{}
    foreach ($raw in @("$Text" -split "`r?`n")) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = @($line -split '[\s,;]+' | Where-Object { $_ })
        $path = $parts[0].TrimEnd('\')
        $subnets = @($parts | Select-Object -Skip 1)
        if ($path -notmatch '^\\\\[^\\\s]+\\[^\\\s]+(\\[^\\\s]+)*$') { $problems += "A site copy must start with its share, like \\SITE2-SRV\Deploy, not $($parts[0])."; continue }
        if ($MainShare -and $path -eq "$MainShare".Trim().TrimEnd('\')) { $problems += "$path is the content share itself. A site copy is another server's share."; continue }
        if (-not $subnets) { $problems += "Add the networks that use $path, like 10.20.0.0/16."; continue }
        $bad = @($subnets | Where-Object { -not (Test-SubnetText $_) })
        if ($bad) { $problems += "$($bad[0]) is not a network. Write it like 10.20.0.0/16."; continue }
        if ($seen.ContainsKey($path.ToLowerInvariant())) { $problems += "$path is listed twice."; continue }
        $seen[$path.ToLowerInvariant()] = $true
        $sites += [pscustomobject][ordered]@{ path = $path; subnets = @($subnets) }
    }
    [pscustomobject]@{ Sites = @($sites); Problems = @($problems) }
}

function ConvertTo-SiteCopyText {
    # The saved sites as the Site copies box shows them.
    param([object[]]$Sites)
    (@($Sites | Where-Object { $_ -and "$($_.path)".Trim() } | ForEach-Object { "$($_.path)  $(@($_.subnets) -join ', ')" })) -join "`r`n"
}

function Test-SubnetText([string]$Text) {
    # 10.20.0.0/16 or a lone address.
    if ("$Text".Trim() -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})(?:/(\d{1,2}))?$') { return $false }
    if ($Matches[2] -and [int]$Matches[2] -gt 32) { return $false }
    @($Matches[1] -split '\.' | Where-Object { [int]$_ -gt 255 }).Count -eq 0
}

function Get-DeploySites {
    # The sites saved in deploy-settings.json.
    param($Settings)
    @(if ($Settings -and $Settings.PSObject.Properties['sites']) { $Settings.sites | Where-Object { $_ -and "$($_.path)".Trim() } })
}

function Get-SiteCopyRobocopyArgs {
    <#
    .SYNOPSIS
        robocopy's arguments for one folder: a mirror (a file removed from the main share goes at the site too),
        restartable over a slow link, the earlier image versions (Images\Previous) and lock files left out.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [string]$LogPath)
    @($Source, $Destination, '/MIR', '/Z', '/MT:4', '/R:3', '/W:30', '/COPY:DAT', '/DCOPY:DAT', '/NP', '/NDL',
        '/XD', 'Previous', '/XF', '*.guard', 'media-build.incomplete'
        if ($LogPath) { "/LOG+:$LogPath" })
}

function Get-SiteCopyStatusPath([Parameter(Mandatory)][string]$ContentRoot) {
    [IO.Path]::Combine($ContentRoot, ($script:StatusFile -replace '\\', [IO.Path]::DirectorySeparatorChar))
}

function Get-SiteCopyStatus {
    # The last copy to each site (Logs\SiteCopy\site-copy.json): path, state (Copying, Done, Failed), when, message.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $p = Get-SiteCopyStatusPath $ContentRoot
    if (-not [IO.File]::Exists($p)) { return @() }
    try { @(([IO.File]::ReadAllText($p) | ConvertFrom-Json).sites) } catch { @() }
}

function Format-SiteCopyStatus {
    # One line per site for Deploy Settings, from Get-SiteCopyStatus, for the sites still listed.
    param([object[]]$Status, [object[]]$Sites)
    $byPath = @{}
    foreach ($s in @($Status | Where-Object { $_ })) { $byPath["$($s.path)".ToLowerInvariant()] = $s }
    (@(foreach ($site in @($Sites | Where-Object { $_ })) {
        $s = $byPath["$($site.path)".ToLowerInvariant()]
        $name = if ("$($site.path)" -match '^\\\\([^\\]+)') { $Matches[1] } else { "$($site.path)" }
        $when = if ($s -and $s.at) { try { ([datetime]$s.at).ToString('yyyy-MM-dd HH:mm') } catch { "$($s.at)" } } else { '' }
        if (-not $s) { "${name}: not copied yet." }
        elseif ($s.state -eq 'Copying') { "${name}: copying since $when." }
        elseif ($s.state -eq 'Done') { "${name}: up to date at $when." }
        else { "${name}: copy failed at $when. $($s.message)" }
    })) -join "`n"
}

function Save-SiteCopyStatus {
    param([Parameter(Mandatory)][string]$ContentRoot, [object[]]$Sites)
    $p = Get-SiteCopyStatusPath $ContentRoot
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($p))
    $json = [pscustomobject]@{ sites = @($Sites) } | ConvertTo-Json -Depth 4
    $tmp = "$p.tmp"
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Invoke-SiteCopy {
    <#
    .SYNOPSIS
        Copies Images, Drivers and Applications from the content root to every site in deploy-settings.json, one site
        after the other, and records each result for Deploy Settings. Connect: signs in to a share (the share
        account), Robocopy: runs robocopy and returns its exit code (0-7 = copied). Returns the results.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)]$Settings,
        [string[]]$Folders = @('Images', 'Drivers', 'Applications'),
        [scriptblock]$Connect = { param($Path) },
        [scriptblock]$Robocopy = { param([string[]]$Arguments) & robocopy.exe @Arguments | Out-Null; $LASTEXITCODE },
        [scriptblock]$Now = { Get-Date }
    )
    $sites = @(Get-DeploySites $Settings)
    $logDir = [IO.Path]::GetDirectoryName((Get-SiteCopyStatusPath $ContentRoot))
    $results = [ordered]@{}
    foreach ($s in @(Get-SiteCopyStatus $ContentRoot)) { if ($sites.path -contains $s.path) { $results["$($s.path)".ToLowerInvariant()] = $s } }
    $record = {
        param($path, $state, $message)
        $results["$path".ToLowerInvariant()] = [pscustomobject][ordered]@{ path = $path; state = $state; at = (& $Now).ToString('o'); message = $message }
        Save-SiteCopyStatus -ContentRoot $ContentRoot -Sites @($results.Values)
    }
    if ($ContentRoot -like '\\*') { & $Connect $ContentRoot }
    foreach ($site in $sites) {
        $path = "$($site.path)".TrimEnd('\')
        & $record $path 'Copying' ''
        $name = if ($path -match '^\\\\([^\\]+)') { $Matches[1] } else { 'site' }
        $log = [IO.Path]::Combine($logDir, "$name.log")
        try {
            & $Connect $path
            $failed = @()
            foreach ($f in $Folders) {
                $src = [IO.Path]::Combine($ContentRoot, $f)
                if (-not [IO.Directory]::Exists($src)) { continue }
                $code = & $Robocopy (Get-SiteCopyRobocopyArgs -Source $src -Destination "$path\$f" -LogPath $log)
                if ([int]$code -ge 8) { $failed += "$f (robocopy $code)" }
            }
            if ($failed) { & $record $path 'Failed' "Not copied: $($failed -join ', '). See Logs\SiteCopy\$name.log." }
            else { & $record $path 'Done' '' }
        } catch {
            & $record $path 'Failed' "$($_.Exception.Message)"
        }
    }
    @($results.Values)
}

function Get-SiteCopyTaskCommand {
    # What the nightly task runs: the copy script of this console's own folder, for this content root.
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$ContentRoot)
    [pscustomobject]@{
        Execute  = 'powershell.exe'
        Argument = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" -ContentRoot `"$($ContentRoot.TrimEnd('\'))`""
    }
}

function Set-SiteCopyTask {
    <#
    .SYNOPSIS
        The nightly copy (task \ImagingTool\SiteCopy, SYSTEM, 22:00) while sites are listed; removed when none are.
        -Start also runs it now (Copy now).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ScriptPath, [bool]$Enabled, [switch]$Start)
    $existing = Get-ScheduledTask -TaskPath $script:TaskPath -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if (-not $Enabled) {
        if ($existing) { Unregister-ScheduledTask -TaskPath $script:TaskPath -TaskName $script:TaskName -Confirm:$false }
        return
    }
    $cmd = Get-SiteCopyTaskCommand -ScriptPath $ScriptPath -ContentRoot $ContentRoot
    $same = $existing -and @($existing.Actions).Count -eq 1 -and $existing.Actions[0].Execute -eq $cmd.Execute -and $existing.Actions[0].Arguments -eq $cmd.Argument
    if (-not $same) {
        $action = New-ScheduledTaskAction -Execute $cmd.Execute -Argument $cmd.Argument
        $trigger = New-ScheduledTaskTrigger -Daily -At '22:00'
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 12)
        Register-ScheduledTask -TaskPath $script:TaskPath -TaskName $script:TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    }
    if ($Start) { Start-ScheduledTask -TaskPath $script:TaskPath -TaskName $script:TaskName }
}

Export-ModuleMember -Function ConvertFrom-SiteCopyText, ConvertTo-SiteCopyText, Test-SubnetText, Get-DeploySites, Get-SiteCopyRobocopyArgs,
    Get-SiteCopyStatusPath, Get-SiteCopyStatus, Format-SiteCopyStatus, Save-SiteCopyStatus, Invoke-SiteCopy, Get-SiteCopyTaskCommand, Set-SiteCopyTask
