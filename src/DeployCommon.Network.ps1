# Part of DeployCommon.psm1: reaching the content from WinPE: the stick or the share, the network and the join
# account. Dot-sourced into the module, so it shares its scope; its functions are exported there. Runs in WinPE
# (PowerShell 5.1).

function Get-NetworkStickRoot {
    # The WinPE-only stick Find-ContentRoot saw (its DEPLOY volume), or nothing when WinPE did not start from one (a
    # network boot from the console's Computers tab). Someone is at a PC that started from a stick.
    $script:NetworkStickRoot
}

function Find-ContentRoot {
    # USB first: any volume labelled DEPLOY that holds an Images folder. Otherwise map the share from settings.
    # Decrypt: turns the share password the console encrypted in the settings into text (Get-ShareCredential).
    param([string]$SettingsPath, [scriptblock]$Decrypt)
    $networkStick = $null; $script:NetworkStickRoot = $null
    $volumes = @(Get-Volume | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -eq 'DEPLOY' })
    if ($volumes.Count -gt 1) {
        # Two deployment sticks plugged in: which one holds the right templates can't be told, so none is guessed.
        $letters = @($volumes | ForEach-Object { "$($_.DriveLetter):" } | Sort-Object) -join ', '
        throw "Two or more deployment USB sticks are plugged in ($letters). Unplug all but one, then restart this PC."
    }
    foreach ($vol in $volumes) {
        $root = "$($vol.DriveLetter):\"
        if ([IO.File]::Exists([IO.Path]::Combine($root, 'media-build.incomplete'))) {
            throw "The USB build at $root did not finish. Rebuild or update the stick before deploying."
        }
        # .NET, not Test-Path/Join-Path: a volume PowerShell has no drive for makes those fail in WinPE.
        if ([IO.Directory]::Exists([IO.Path]::Combine($root, 'Images'))) { Write-DeployLog "Using USB content at $root"; return $root }
        # A WinPE-only stick (built with "Content from the share"): everything comes from the share below.
        if ([IO.File]::Exists([IO.Path]::Combine($root, 'network-stick.json'))) { $networkStick = $root }
    }
    $script:NetworkStickRoot = $networkStick
    if ($networkStick) { Write-DeployLog "The USB stick at $networkStick is WinPE only: loading the templates, images, drivers and apps from the network" }
    $used = Connect-ContentShare -SettingsPath $SettingsPath -Decrypt $Decrypt -NetworkStick $networkStick
    # Kept so Restore-ContentShare can sign in and map Z: again when the network drops during the deploy.
    $script:ContentShare = @{ SettingsPath = $SettingsPath; Decrypt = $Decrypt; NetworkStick = $networkStick }
    Write-DeployLog "Using network content at Z:\ ($used)"
    'Z:\'
}

function Restore-ContentShare {
    <#
    .SYNOPSIS
        After the share dropped in the middle of the deploy (DISM 53 at 91 % on an X1 Yoga, 2026-12-21): waits for the
        network, signs in to the wired network again when that is on, and maps Z: again. Returns whether Z: is back.
        $false when the content is not on the share.
    #>
    param([scriptblock]$Connect = { param($a) Connect-ContentShare @a })
    if (-not $script:ContentShare) { return $false }
    try {
        $used = & $Connect $script:ContentShare
        Write-DeployLog "Network content back at Z:\ ($used)"
        return $true
    } catch {
        Write-DeployLog "Could not reach the share again: $($_.Exception.Message)" -Level WARN
        return $false
    }
}

function Connect-ContentShare {
    # Find-ContentRoot's network half: waits for an address, signs in to the wired network (802.1X) when Deploy
    # Settings say so, and maps the share as Z:. Returns the path it mapped.
    param([string]$SettingsPath, [scriptblock]$Decrypt, [string]$NetworkStick)
    $networkStick = $NetworkStick
    if (-not $SettingsPath -or -not (Test-Path -LiteralPath $SettingsPath)) { throw 'No DEPLOY volume found and no settings file to locate a network share.' }
    $settings = Get-Content -Raw $SettingsPath | ConvertFrom-Json
    if (-not $settings.share.path) { throw 'No DEPLOY volume found and no share configured.' }

    Write-DeployLog "Waiting for network to reach $($settings.share.path)"
    Invoke-Native -FilePath 'wpeutil.exe' -ArgumentList @('WaitForNetwork')
    # WaitForNetwork returns at once even with no cable (a laptop on Wi-Fi in Windows: "System error 53" 20 s later).
    $net = Wait-DeployNetwork
    Write-DeployLog "Network: $($net.Text)"
    if (-not $net.Ok) { throw ($(if ($networkStick) { 'This stick loads the images from the network. ' }) + (Get-NoNetworkMessage -Adapters $net.Adapters)) }

    $cred = Get-ShareCredential -SettingsPath $SettingsPath -Decrypt $Decrypt
    # Networks where a switch port only lets a PC through once it signs in (802.1X): WinPE signs in with the share
    # account, as Windows does, then waits for the address the normal network gives it.
    if (Test-WiredSignInEnabled $settings) {
        if (-not $cred.User -or -not $cred.Password) {
            Write-DeployLog 'Network sign-in is on in Deploy Settings, but there is no share account and password to sign in with' -Level WARN
        } elseif (Connect-WiredSignIn -Account $cred.User -Password $cred.Password -WorkDir $env:TEMP `
            -ServerNames @($settings.network.serverNames) -TrustedRootThumbprint $settings.network.trustedRootThumbprint `
            -RootCertificatePath (Join-Path (Split-Path $SettingsPath -Parent) 'wired-root.cer')) {
            $net = Wait-DeployNetwork
            Write-DeployLog "Network after sign-in: $($net.Text)"
        }
    } else {
        Write-DeployLog 'Network sign-in (802.1X) is off in Deploy Settings'
    }
    # The server's full name and IP addresses, written when the boot image was built: WinPE may not resolve the short name.
    $hostsPath = [IO.Path]::Combine((Split-Path $SettingsPath -Parent), 'share-hosts.json')
    $hosts = @(try { if ([IO.File]::Exists($hostsPath)) { $h = [IO.File]::ReadAllText($hostsPath) | ConvertFrom-Json; @($h.fqdn) + @($h.ips) } }
        catch { Write-DeployLog "Could not read the server's other names in ${hostsPath}: $($_.Exception.Message)" -Level WARN })
    # The short name with the share account's domain (borealc.on.ca\image: imager.borealc.on.ca), for a boot image built
    # where the server's full name was not known.
    if ($settings.share.path) { $hosts += @(Get-ShareDomainHost -SharePath $settings.share.path -User $cred.User) }

    try {
        $used = Connect-DeployShare -LocalName 'Z:' -SharePath $settings.share.path -OtherHosts $hosts -User $cred.User -Password $cred.Password
    } catch {
        # A switch port that only lets signed-in PCs through gives WinPE an address and then drops everything: say
        # what fixes it when the sign-in is off.
        if (-not (Test-WiredSignInEnabled $settings) -and $_.Exception.Message -match 'System error 53') {
            throw "$($_.Exception.Message) If PCs reach the share in Windows but not in WinPE, tick 'Sign in to the wired network with this account (802.1X)' in Deploy Settings and rebuild the stick."
        }
        throw
    }
    # A site with its own copy of the content (Deploy Settings > Site copies): the big files come from there, not
    # over the WAN. Z: stays the main share for everything else (templates, status, jobs, logs). The share's own
    # settings first: a site added in the console works without rebuilding the stick.
    $siteSettings = try { [IO.File]::ReadAllText('Z:\config\deploy-settings.json') | ConvertFrom-Json } catch { $settings }
    $null = Connect-SiteShare -Settings $siteSettings -User $cred.User -Password $cred.Password -Addresses @($net.Adapters | ForEach-Object { $_.Ips })
    $used
}

#region Site copies
# Patrick, 2026-12-28: "copies of the content at each site, so remote sites don't pull the image over the WAN".
# deploy-settings.json sites: [{ path: \\SITE2-SRV\Deploy, subnets: [10.20.0.0/16] }]. The console copies Images,
# Drivers and Applications there (Sync-SiteContent.ps1, nightly and on Copy now). A PC whose address is in a site's
# networks maps that share as Y: and takes each big file from it when the copy is the same as the main share's;
# anything missing or out of date still comes from the main share, so a copy that is behind never breaks a deploy.

$script:SiteShare = $null
$script:SiteFingerprints = @{}

function Get-SiteCopyFolders {
    # What a site copy holds: the big files a deploy reads. Templates, config, Status, Logs and jobs stay on the main share.
    @('Images', 'Drivers', 'Applications')
}

function Test-AddressInSubnet {
    # Whether an IPv4 address is in a network written as 10.20.0.0/16 (a lone address = /32).
    param([string]$Address, [string]$Subnet)
    if ("$Subnet".Trim() -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})(?:/(\d{1,2}))?$') { return $false }
    $bits = if ($Matches[2]) { [int]$Matches[2] } else { 32 }
    if ($bits -gt 32) { return $false }
    $net = $null; $ip = $null
    if (-not [Net.IPAddress]::TryParse($Matches[1], [ref]$net) -or -not [Net.IPAddress]::TryParse("$Address".Trim(), [ref]$ip)) { return $false }
    if ("$($ip.AddressFamily)" -ne 'InterNetwork') { return $false }
    $toInt = { param($a) $b = $a.GetAddressBytes(); [uint64]$b[0] * 16777216 + [uint64]$b[1] * 65536 + [uint64]$b[2] * 256 + [uint64]$b[3] }
    $mask = [uint64]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $bits))
    ((& $toInt $ip) -band $mask) -eq ((& $toInt $net) -band $mask)
}

function Select-ContentSite {
    # The first site whose networks hold one of this PC's addresses; $null when none does (the main share's own site).
    param([object[]]$Sites, [string[]]$Addresses)
    foreach ($site in @($Sites | Where-Object { $_ -and "$($_.path)".Trim() })) {
        foreach ($subnet in @($site.subnets)) {
            foreach ($a in @($Addresses | Where-Object { $_ })) {
                if (Test-AddressInSubnet -Address $a -Subnet $subnet) { return $site }
            }
        }
    }
    $null
}

function Connect-SiteShare {
    <#
    .SYNOPSIS
        Maps this PC's site copy as Y: when Deploy Settings list one for its network. Returns the path mapped, or
        $null (no site for this network, or its server can't be reached: the main share then serves everything).
    #>
    param($Settings, [string]$User, [string]$Password, [string[]]$Addresses, [string]$LocalName = 'Y:', [int]$RetrySeconds = 15,
        [scriptblock]$Mount, [scriptblock]$Sleep = { Start-Sleep -Seconds 5 })
    $script:SiteShare = $null; $script:SiteFingerprints = @{}
    $sites = @(if ($Settings -and $Settings.PSObject.Properties['sites']) { $Settings.sites })
    if (-not $sites) { return $null }
    $site = Select-ContentSite -Sites $sites -Addresses $Addresses
    if (-not $site) { Write-DeployLog "No site copy for this PC's network ($(@($Addresses) -join ', ')): everything comes from the main share"; return $null }
    $path = "$($site.path)".Trim().TrimEnd('\')
    $hosts = @(Get-ShareDomainHost -SharePath $path -User $User)
    $connect = @{ LocalName = $LocalName; SharePath = $path; OtherHosts = $hosts; User = $User; Password = $Password; RetrySeconds = $RetrySeconds; Sleep = $Sleep }
    if ($Mount) { $connect.Mount = $Mount }
    try { $used = Connect-DeployShare @connect }
    catch {
        Write-DeployLog "Site copy $path not reachable, so everything comes from the main share: $($_.Exception.Message)" -Level WARN
        return $null
    }
    $script:SiteShare = @{ Root = "$LocalName\"; Path = $used; MainRoot = 'Z:\' }
    Write-DeployLog "Site copy at $LocalName\ ($used): the image, drivers and applications come from there when they match the main share"
    $used
}

function Get-ContentFingerprint {
    # What tells two copies of a file or folder apart without reading them: size and last write time (robocopy keeps
    # both); a folder adds up its files. $null when it is not there.
    param([string]$Path)
    if ([IO.File]::Exists($Path)) { $f = [IO.FileInfo]::new($Path); return "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)" }
    if (-not [IO.Directory]::Exists($Path)) { return $null }
    $count = 0; [int64]$bytes = 0; [int64]$newest = 0
    foreach ($f in [IO.DirectoryInfo]::new($Path).EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) {
        $count++; $bytes += $f.Length
        if ($f.LastWriteTimeUtc.Ticks -gt $newest) { $newest = $f.LastWriteTimeUtc.Ticks }
    }
    "$count|$bytes|$newest"
}

function Get-NearestCopy {
    <#
    .SYNOPSIS
        The site copy of a file or folder on the main share (Z:\Images\Win11.wim -> Y:\Images\Win11.wim) when this PC has
        a site copy and it is the same as the main one; otherwise the path as given. Anything not under Images, Drivers
        or Applications on the main share is never swapped.
    #>
    param([string]$Path, [scriptblock]$Fingerprint = { param($p) Get-ContentFingerprint $p })
    $site = $script:SiteShare
    if (-not $site -or -not $Path) { return $Path }
    $main = $site.MainRoot
    if (-not $Path.StartsWith($main, [StringComparison]::OrdinalIgnoreCase)) { return $Path }
    $rel = $Path.Substring($main.Length).TrimStart('\', '/')
    if (($rel -split '[\\/]')[0] -notin @(Get-SiteCopyFolders)) { return $Path }
    $copy = [IO.Path]::Combine($site.Root, $rel)
    try {
        $key = $Path.ToLowerInvariant()
        if (-not $script:SiteFingerprints.ContainsKey($key)) { $script:SiteFingerprints[$key] = @((& $Fingerprint $Path), (& $Fingerprint $copy)) }
        $mainPrint, $copyPrint = $script:SiteFingerprints[$key]
    } catch {
        Write-DeployLog "Could not compare the site copy of $rel ($($_.Exception.Message)): using the main share" -Level WARN
        return $Path
    }
    if ($mainPrint -and $copyPrint -eq $mainPrint) { Write-DeployLog "From the site copy: $rel"; return $copy }
    Write-DeployLog "The site copy of $rel is $(if ($copyPrint) { 'not up to date' } else { 'missing' }): it comes from the main share over the network" -Level WARN
    $Path
}
#endregion

function Get-ShareDomainHost {
    # The share's short server name plus the DNS domain of the share account (DOMAIN.TLD\user or user@domain.tld).
    # $null when the server is already a full name or an IP, or the account has no dotted domain.
    param([string]$SharePath, [string]$User)
    if ("$SharePath" -notmatch '^\\\\([^\\.]+)(\\|$)') { return $null }
    $server = $Matches[1]
    if ($server -match '^\d+$') { return $null }
    $domain = if ("$User" -match '^([^\\]+)\\') { $Matches[1] } elseif ("$User" -match '@([^@]+)$') { $Matches[1] } else { '' }
    if ($domain -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$') { return $null }
    "$server.$domain"
}

function Get-ShareHosts {
    <#
    .SYNOPSIS
        Build time: the share server's full DNS name and IPv4 addresses, for config\share-hosts.json in boot.wim. WinPE
        tries them when the short name in the share path does not resolve there (no DNS suffix). $null when unknown.
    #>
    param([string]$SharePath, [scriptblock]$Resolve = { param($n) [Net.Dns]::GetHostEntry($n) })
    if ("$SharePath" -notmatch '^\\\\([^\\]+)') { return $null }
    $server = $Matches[1]
    if ($server -match '^\d+(\.\d+){3}$') { return $null }
    try { $e = & $Resolve $server } catch { return $null }
    if (-not $e) { return $null }
    $ips = @($e.AddressList | Where-Object { "$($_.AddressFamily)" -eq 'InterNetwork' } | ForEach-Object { "$_" } |
        Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' } | Select-Object -Unique -First 3)
    [pscustomobject][ordered]@{ server = $server; fqdn = $(if ("$($e.HostName)" -match '\.') { "$($e.HostName)" } else { '' }); ips = @($ips) }
}

function Get-DeployNetworkState {
    # The adapters WinPE sees and their IPv4 addresses (not 169.254: no DHCP answer). .NET, since WinPE has no NetTCPIP cmdlets.
    @(foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ("$($n.NetworkInterfaceType)" -in 'Loopback', 'Tunnel') { continue }
        $ips = @($n.GetIPProperties().UnicastAddresses | Where-Object { "$($_.Address.AddressFamily)" -eq 'InterNetwork' } |
            ForEach-Object { "$($_.Address)" } | Where-Object { $_ -notlike '169.254.*' })
        [pscustomobject]@{ Name = "$($n.Description)"; Up = ("$($n.OperationalStatus)" -eq 'Up'); Ips = $ips }
    })
}

function Format-DeployNetwork($Adapters) {
    $a = @($Adapters | Where-Object { $_ })
    if (-not $a) { return 'no network adapter' }
    (@($a | ForEach-Object { "$($_.Name): $(if ($_.Ips) { $_.Ips -join ', ' } elseif ($_.Up) { 'no address' } else { 'no cable' })" })) -join '; '
}

function Wait-DeployNetwork {
    # Until an adapter has an IPv4 address (DHCP can take a while after the cable or the driver comes up), at most TimeoutSeconds.
    param([int]$TimeoutSeconds = 90, [scriptblock]$GetState = { Get-DeployNetworkState }, [scriptblock]$Sleep = { Start-Sleep -Seconds 3 })
    $start = Get-Date
    while ($true) {
        $state = @(& $GetState)
        if (@($state | Where-Object { $_.Ips }).Count) { return [pscustomobject]@{ Ok = $true; Adapters = $state; Text = (Format-DeployNetwork $state) } }
        if (((Get-Date) - $start).TotalSeconds -ge $TimeoutSeconds) { return [pscustomobject]@{ Ok = $false; Adapters = $state; Text = (Format-DeployNetwork $state) } }
        & $Sleep
    }
}

function Get-NoNetworkMessage($Adapters) {
    $a = @($Adapters | Where-Object { $_ })
    if (-not $a) { return 'WinPE found no network adapter it has a driver for. Connect a network cable to a port or dock WinPE knows (Drivers\_WinPE), then restart the PC.' }
    "WinPE has no network ($(Format-DeployNetwork $a)). WinPE has no Wi-Fi: connect a network cable or dock, then restart the PC."
}

function Get-ShareCandidates {
    # The share path, then the same share on each other name or address of its server (full name, IP addresses).
    param([Parameter(Mandatory)][string]$SharePath, [string[]]$OtherHosts)
    $out = [Collections.Generic.List[string]]::new()
    $out.Add($SharePath)
    if ($SharePath -match '^\\\\([^\\]+)(\\.*)?$') {
        $server = $Matches[1]; $rest = "$($Matches[2])"
        foreach ($h in @($OtherHosts | Where-Object { "$_".Trim() })) {
            $p = "\\$("$h".Trim())$rest"
            if ("$h".Trim() -ne $server -and -not $out.Contains($p)) { $out.Add($p) }
        }
    }
    @($out)
}

function Connect-DeployShare {
    <#
    .SYNOPSIS
        Maps the share, trying its other names and addresses (Get-ShareCandidates) and again for RetrySeconds while the
        error is a network one (53 network path not found, 64, 67, 121, 1231, 1232: the name does not resolve yet, or
        the network is still coming up). A sign-in error stops at once. Returns the path it mapped.
    #>
    param([Parameter(Mandatory)][string]$LocalName, [Parameter(Mandatory)][string]$SharePath, [string[]]$OtherHosts,
        [string]$User, [string]$Password, [int]$RetrySeconds = 60, [scriptblock]$Mount, [scriptblock]$Sleep = { Start-Sleep -Seconds 5 })
    if (-not $Mount) { $Mount = { param($Path) Mount-NetworkShare -LocalName $LocalName -RemoteName $Path -User $User -Password $Password } }
    $paths = Get-ShareCandidates -SharePath $SharePath -OtherHosts $OtherHosts
    $start = Get-Date
    $last = $null
    while ($true) {
        foreach ($p in $paths) {
            try { & $Mount $p | Out-Null; return $p }
            catch {
                $last = $_.Exception
                $code = if ($last.Data.Contains('NetUseCode')) { [int]$last.Data['NetUseCode'] }
                        elseif ("$($last.Message)" -match 'System error (\d+)') { [int]$Matches[1] } else { -1 }
                Write-DeployLog "Could not map ${p}: $($last.Message)" -Level WARN
                if ($code -notin 53, 64, 67, 121, 1231, 1232, 1222) { throw }
            }
        }
        if (((Get-Date) - $start).TotalSeconds -ge $RetrySeconds) { break }
        & $Sleep
    }
    throw "Could not reach $SharePath from WinPE ($($last.Message)). Network: $(Format-DeployNetwork (Get-DeployNetworkState)). Check that this PC's network reaches the server."
}

function ConvertTo-NetUsePassword {
    <#
    .SYNOPSIS
        The password as it must be written after & net.exe so net use receives it exactly. Windows PowerShell 5.1
        (WinPE) passes arguments as they are: a " in the password ended the argument early and a password with a
        space that ends in \ lost its closing quote. Here " becomes \" (backslashes before it doubled) and, when 5.1
        will put quotes around it, trailing backslashes are doubled. PowerShell 7.3 and later quote by themselves,
        so the password is left as it is there. A password starting with / is refused: net use reads it as an
        option whatever the quoting. -Legacy is for tests.
    #>
    param([Parameter(Mandatory)][string]$Password, $Legacy)
    if ($Password.StartsWith('/')) { throw 'The password starts with /, which net use reads as an option. Change the password so it does not start with /.' }
    if ($null -eq $Legacy) {
        $mode = Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue
        $Legacy = $PSVersionTable.PSVersion.Major -lt 7 -or -not $mode -or "$mode" -eq 'Legacy'
    }
    if (-not $Legacy) { return $Password }
    $out = [Text.StringBuilder]::new()
    $slashes = 0
    foreach ($c in $Password.ToCharArray()) {
        if ($c -eq '\') { $slashes++; continue }
        if ($c -eq '"') { [void]$out.Append('\', $slashes * 2 + 1).Append('"') }
        else { if ($slashes) { [void]$out.Append('\', $slashes) }; [void]$out.Append($c) }
        $slashes = 0
    }
    # 5.1 puts quotes around an argument with a space or tab in it; backslashes before that closing quote must be doubled.
    if ($slashes) { [void]$out.Append('\', $(if ($Password -match '\s') { $slashes * 2 } else { $slashes })) }
    $out.ToString()
}

function Mount-NetworkShare {
    # Maps a share with net use. A user with no password is refused: net use would wait for it on the console, which
    # is hidden behind the deploy windows in WinPE, so the PC would look stuck forever.
    param(
        [Parameter(Mandatory)][string]$LocalName,
        [Parameter(Mandatory)][string]$RemoteName,
        [string]$User,
        [string]$Password
    )
    if ($User -and -not $Password) {
        $e = New-Object Exception "Could not map $RemoteName as $($User): this media has no usable password for that account (the key that encrypted it in Deploy Settings is not in this boot image). Save the share password again in Deploy Settings and rebuild the stick or network boot image."
        $e.Data['NetUseCode'] = 1326
        throw $e
    }
    $netArgs = @('use', $LocalName, $RemoteName)
    if ($User) { $netArgs += @("/user:$User", (ConvertTo-NetUsePassword -Password $Password)) }
    # Log the command without the password.
    Write-DeployLog "Mapping $LocalName to $RemoteName$(if ($User) { " as $User" })"
    $out = @()
    # Continue, not the caller's Stop: with Stop, Windows PowerShell 5.1 turns net use's first stderr line ("System error
    # 53 has occurred.") into an exception of its own, without NetUseCode, so Connect-DeployShare gave up at once
    # instead of retrying and trying the server's full name and IP (seen on an HP Pavilion).
    $ErrorActionPreference = 'Continue'
    # A deploy started again from the command prompt after a failed or cancelled one finds its own mapping from the
    # first run still there: net use then fails with error 85 (letter in use) and the deploy could not start again.
    $driveType = try { "$([IO.DriveInfo]::new($LocalName).DriveType)" } catch { '' }
    if ($driveType -eq 'Network') {
        Write-DeployLog "$LocalName is still mapped from an earlier run: mapping it again"
        & net.exe use $LocalName /delete /y 2>&1 | Out-Null
    }
    $out = @(& net.exe @netArgs 2>&1)
    if ($LASTEXITCODE -ne 0) {
        # The Windows error (System error 53 ...) in the message and in Data, for Connect-DeployShare's retries.
        $code = Get-NetUseErrorCode -Output $out
        $text = (@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1)
        $e = New-Object Exception "Could not map $RemoteName$(if ($text) { ": $text" } else { " (net use exit code $LASTEXITCODE)" })"
        $e.Data['NetUseCode'] = $code
        throw $e
    }
}

# Join account checks already made while WinPE runs (Test-JoinAccount), by domain, account and password hash.
$script:JoinChecks = @{}

function Get-NetUseErrorCode {
    # The Windows error number in net use's output: "System error 1326 has occurred." In another language, the first number.
    param([object[]]$Output = @())
    $text = (@($Output) | ForEach-Object { "$_" }) -join "`n"
    if ($text -match 'System error (\d+)') { return [int]$Matches[1] }
    if ($text -match '\b(\d{1,5})\b') { return [int]$Matches[1] }
    -1
}

function Get-JoinCheckResult {
    # What signing in with the join account returned (Test-JoinAccount). Refused only when the domain answered and
    # turned the account down; anything else (no network, DNS, NTLM blocked from WinPE) is NotChecked.
    param([int]$Code)
    $refused = @{
        1326 = 'wrong user name or password'
        1327 = 'the account may not sign in (account restriction)'
        1330 = 'its password has expired'
        1331 = 'the account is disabled'
        1793 = 'the account has expired'
        1907 = 'its password must be changed first'
        1909 = 'the account is locked out'
    }
    if ($Code -eq 0) { return [pscustomobject]@{ Result = 'Passed'; Code = 0; Reason = 'signed in' } }
    if ($refused.ContainsKey($Code)) { return [pscustomobject]@{ Result = 'Refused'; Code = $Code; Reason = $refused[$Code] } }
    $reason = if ($Code -in 53, 64, 67, 121, 1231, 1232, 1311, 1355) { 'could not reach the domain from WinPE (network or DNS)' }
              elseif ($Code -eq 1219) { 'WinPE is already connected to that server as another account' }
              elseif ($Code -eq 1937) { 'the domain does not accept NTLM sign-ins from WinPE' }
              elseif ($Code -lt 0) { 'net use gave no error number' }
              else { "net use error $Code" }
    [pscustomobject]@{ Result = 'NotChecked'; Code = $Code; Reason = $reason }
}

function Test-JoinAccount {
    <#
    .SYNOPSIS
        Signs in to the domain with the join account (net use \\<domain>\IPC$), so a wrong password shows in WinPE
        before the disk is wiped, not after the restart, when Windows tries it for 15 minutes and the PC stays out of
        the domain.
    .DESCRIPTION
        One sign-in per account and password while WinPE runs: Passed and Refused are kept, so pressing Next again
        costs no more failed logons (a domain may lock the account). NotChecked is tried again after a minute, in case
        the network came up late. Cached says the answer is a kept one. Never throws.
    #>
    param([Parameter(Mandatory)][string]$Domain, [Parameter(Mandatory)][string]$Account, [string]$Password, [string]$NetExe = 'net.exe')
    # Without a password net use would ask for one on the console and the deploy would hang.
    if (-not $Password) { return [pscustomobject]@{ Result = 'NotChecked'; Code = -1; Reason = 'the password file is empty'; Cached = $false } }
    # net use's error text on stderr must not become a terminating error before its exit code is read.
    $ErrorActionPreference = 'Continue'
    $sha = [Security.Cryptography.SHA256]::Create()
    $key = "$Domain|$Account|" + [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$Password")))
    $kept = $script:JoinChecks[$key]
    if ($kept -and ($kept.Result -ne 'NotChecked' -or ((Get-Date) - $kept.Time).TotalSeconds -lt 60)) {
        return [pscustomobject]@{ Result = $kept.Result; Code = $kept.Code; Reason = $kept.Reason; Cached = $true }
    }
    $target = '\\' + $Domain + '\IPC$'
    $code = try {
        $out = @(& $NetExe use $target (ConvertTo-NetUsePassword -Password $Password) "/user:$Account" /persistent:no 2>&1)
        if ($LASTEXITCODE -eq 0) { & $NetExe use $target /delete /y 2>&1 | Out-Null; 0 } else { Get-NetUseErrorCode -Output $out }
    } catch { Get-NetUseErrorCode -Output @($_.Exception.Message) }
    $r = Get-JoinCheckResult -Code $code
    $script:JoinChecks[$key] = [pscustomobject]@{ Result = $r.Result; Code = $r.Code; Reason = $r.Reason; Time = Get-Date }
    [pscustomobject]@{ Result = $r.Result; Code = $r.Code; Reason = $r.Reason; Cached = $false }
}

function Get-ShareCredential {
    # The share account from deploy-settings.json. The console keeps its password encrypted in share.encryptedPassword
    # (AES-256 with the answer file key, which is in the boot image); Decrypt turns it into text.
    param([Parameter(Mandatory)][string]$SettingsPath, [scriptblock]$Decrypt)
    $settings = Get-Content -Raw $SettingsPath | ConvertFrom-Json
    $password = $null
    if ($settings.share.user) {
        if ($Decrypt -and $settings.share.PSObject.Properties['encryptedPassword'] -and $settings.share.encryptedPassword) {
            try { $password = & $Decrypt "$($settings.share.encryptedPassword)" }
            catch { Write-DeployLog "Share account password in the settings not usable: $($_.Exception.Message)" -Level WARN }
        }
    }
    [pscustomobject]@{ User = $settings.share.user; Password = $password }
}
