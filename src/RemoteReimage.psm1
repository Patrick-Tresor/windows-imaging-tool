# Reimaging running PCs from the console (Computers tab): a job on the deployment share, and WinPE started from the
# PC's own disk. Used by Start-RemoteReimage.ps1 on the console PC and, in WinPE, by Deploy-Image.ps1 (to take a job).
#
# How a reimage goes:
#   1. The console reads the PC over PowerShell remoting (WinRM), or when that is off over its admin share and a
#      one-time SYSTEM service: its name, BIOS serial, UUID and firmware.
#   2. It writes Reimage\<serial>.json on the share: answer file, computer name and OU to keep, expiry.
#   3. It copies the network boot image (Boot\boot.wim on the content root) to C:\_ImagingBoot on the PC, adds a
#      one-time RAM disk boot entry for it (as WDS does over the network, but from the PC's disk, so no PXE),
#      suspends BitLocker for that one restart, and restarts the PC.
#   4. WinPE maps the share from its deploy-settings.json, finds the job for its serial, moves it to
#      Reimage\Started (so it can't run twice) and deploys with that answer file without asking.
#
# The share layout:
#   Reimage\<serial>.json                     a pending job
#   Reimage\Started\<serial>_<time>.json      jobs WinPE took
# PowerShell 5.1 compatible. The job and boot entry functions work off Windows, for the tests.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')   # Join-ContentPath

#region Serial numbers

# Serials some makers leave in the BIOS of boards they did not fill in: many PCs share them, so a job keyed by one
# could be taken by the wrong PC.
$script:GenericSerials = @('', '0', '00000000', '0123456789', '1234567890', 'NONE', 'N/A', 'NA', 'DEFAULT STRING', 'DEFAULT',
    'TO BE FILLED BY O.E.M.', 'TO BE FILLED BY OEM', 'SYSTEM SERIAL NUMBER', 'SERIAL NUMBER', 'INVALID', 'NOT APPLICABLE',
    'NOT SPECIFIED', 'CHASSIS SERIAL NUMBER', 'XXXXXXXX')

function Test-UsableSerial {
    param([AllowEmptyString()][AllowNull()][string]$Serial)
    $s = "$Serial".Trim().ToUpperInvariant()
    -not ($s -in $script:GenericSerials -or $s -match '^(.)\1+$')
}

function ConvertTo-SerialKey {
    # A file name for a serial: upper case, anything but letters, digits and dashes becomes _ (VMware serials have
    # spaces and commas). Refuses serials many PCs share.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Serial)
    if (-not (Test-UsableSerial $Serial)) { throw "BIOS serial '$Serial' is not unique to one PC, so it can't be reimaged remotely. Reimage it from the USB stick." }
    ($Serial.Trim().ToUpperInvariant() -replace '[^A-Z0-9-]', '_')
}

#endregion

#region Reimage jobs

function Get-JobFolder { param([string]$ContentRoot) Join-ContentPath $ContentRoot 'Reimage' }

function ConvertFrom-JobTime([string]$Value) {
    [datetime]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
}

function New-ReimageJob {
    # Queues a reimage for one PC. WinPE takes it by BIOS serial (and checks the UUID), uses its answer file without
    # asking, and moves it to Started, so a later boot of WinPE does not reimage the PC again. Jobs expire.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$Serial,
        [string]$Uuid,
        [Parameter(Mandatory)][string]$AnswerFile,
        [string]$ComputerName,          # the PC's name now: the console shows and cancels the job by it
        [switch]$KeepName,              # WinPE keeps that name; otherwise the answer file names the PC (e.g. its serial)
        [string]$OU,                    # the OU to join it to; empty = the answer file's OU
        [int]$ExpiresHours = 4,
        [Nullable[datetime]]$StartAt,   # a scheduled reimage: its agent restarts the PC then (the job is only shown here)
        [datetime]$Now = (Get-Date)
    )
    if (-not (Test-Path -LiteralPath (Join-ContentPath $ContentRoot "AnswerFiles\$AnswerFile.xml"))) { throw "No answer file named $AnswerFile on $ContentRoot." }
    $key = ConvertTo-SerialKey $Serial
    $dir = Get-JobFolder $ContentRoot
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $job = [pscustomobject][ordered]@{
        serial       = $Serial.Trim()
        uuid         = "$Uuid".Trim()
        answerFile   = $AnswerFile
        computerName = "$ComputerName".Trim().ToUpperInvariant()
        keepName     = [bool]$KeepName
        ou           = "$OU".Trim()
        requestedBy  = "$env:USERDOMAIN\$env:USERNAME".Trim('\')
        requestedAt  = $Now.ToString('o')
        expiresAt    = $Now.AddHours($ExpiresHours).ToString('o')
    }
    if ($StartAt -and ([datetime]$StartAt) -gt $Now) {
        $job | Add-Member -NotePropertyName startAt -NotePropertyValue ([datetime]$StartAt).ToString('o')
        $job.expiresAt = ([datetime]$StartAt).AddHours($ExpiresHours).ToString('o')
    }
    Save-JsonFile -Path (Join-ContentPath $dir "$key.json") -InputObject $job
    $job
}

function Get-ReimageKeptName {
    # The name WinPE gives the PC for a reimage job: the job's name only when it asked to keep it, else empty (the
    # answer file names the PC). Jobs from before keepName existed kept the name.
    param([Parameter(Mandatory)]$Job)
    $keep = if ($Job.PSObject.Properties['keepName']) { [bool]$Job.keepName } else { $true }
    if ($keep -and "$($Job.computerName)".Trim()) { "$($Job.computerName)".Trim() } else { '' }
}

function Test-JobExpired {
    param([Parameter(Mandatory)]$Job, [datetime]$Now = (Get-Date))
    (ConvertFrom-JobTime $Job.expiresAt) -lt $Now
}

function Get-ReimageJob {
    # The pending job for a PC, or $null.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Serial)
    $path = Join-ContentPath (Get-JobFolder $ContentRoot) "$(ConvertTo-SerialKey $Serial).json"
    if (Test-Path -LiteralPath $path) { Get-Content -Raw -LiteralPath $path | ConvertFrom-Json }
}

function Remove-ReimageJob {
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Serial)
    Remove-Item -LiteralPath (Join-ContentPath (Get-JobFolder $ContentRoot) "$(ConvertTo-SerialKey $Serial).json") -ErrorAction SilentlyContinue
}

function Receive-ReimageJob {
    <#
    .SYNOPSIS
        In WinPE: takes the job for this PC's serial, if one is waiting and has not expired. A job that names a UUID is
        only taken by the PC with that UUID. Returns the job, or $null. OnNote gets a line for the log when a job is
        there but not taken.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Serial,
        [string]$Uuid,
        [datetime]$Now = (Get-Date),
        [scriptblock]$OnNote = { },
        # WinPE's clock can be hours off (a stick built before WinPE got the console's time zone reads the PC's local
        # clock as Pacific time), so expiry allows this much. The console removes a job that was not taken in time.
        [int]$ClockSkewHours = 14
    )
    if (-not (Test-UsableSerial $Serial)) { return $null }
    $key = ConvertTo-SerialKey $Serial
    $dir = Get-JobFolder $ContentRoot
    $path = Join-ContentPath $dir "$key.json"
    # .NET, not Test-Path: WinPE maps the share as Z: through net use, which PowerShell may have no drive for.
    if (-not [IO.File]::Exists($path)) { return $null }
    $job = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    if (Test-JobExpired -Job $job -Now $Now.AddHours(-$ClockSkewHours)) { & $OnNote "A reimage job for this PC expired at $($job.expiresAt); not used."; return $null }
    if ($job.uuid -and $Uuid -and $job.uuid.Trim() -ne $Uuid.Trim()) {
        & $OnNote "A reimage job for serial $Serial is for another PC (UUID $($job.uuid), this PC has $Uuid); not used."
        return $null
    }
    $job | Add-Member -NotePropertyName startedAt -NotePropertyValue $Now.ToString('o') -Force
    $started = Join-ContentPath $dir 'Started'
    [void][IO.Directory]::CreateDirectory($started)
    Save-JsonFile -Path (Join-ContentPath $started ("{0}_{1:yyyyMMdd-HHmmss}.json" -f $key, $Now)) -InputObject $job
    [IO.File]::Delete($path)
    $job
}

function Get-StartedJob {
    <#
    .SYNOPSIS
        The job WinPE took for a PC, or $null. -RequestedAt (the requestedAt of the job the console queued) finds that
        very job whatever WinPE's clock says; -Since takes the most recent one WinPE started after a given time.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Serial, [datetime]$Since = [datetime]::MinValue, [string]$RequestedAt)
    $key = ConvertTo-SerialKey $Serial
    $files = @(Get-ChildItem -LiteralPath (Join-ContentPath (Get-JobFolder $ContentRoot) 'Started') -Filter "${key}_*.json" -File -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending)
    foreach ($f in $files) {
        try { $job = Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json } catch { continue }
        if ($RequestedAt) {
            # ConvertFrom-Json may turn the text into a date: compare as round-trip text either way.
            $r = if ($job.requestedAt -is [datetime]) { $job.requestedAt.ToString('o') } else { "$($job.requestedAt)" }
            if ($r -eq $RequestedAt -or ((ConvertFrom-JobTime $r) -eq (ConvertFrom-JobTime $RequestedAt))) { return $job }
            continue
        }
        if ((ConvertFrom-JobTime $job.startedAt) -ge $Since) { return $job }
        return $null
    }
    $null
}

function Get-ReimageStates {
    # What the Computers tab shows in its Reimage column, by computer name: a waiting job, or one WinPE took in
    # the last day.
    param([Parameter(Mandatory)][string]$ContentRoot, [datetime]$Now = (Get-Date))
    $states = @{}
    $dir = Get-JobFolder $ContentRoot
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-ContentPath $dir 'Started') -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        try { $j = Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json } catch { continue }
        if (-not $j.computerName -or -not $j.startedAt) { continue }
        $at = (ConvertFrom-JobTime $j.startedAt).ToLocalTime()
        if ($at -lt $Now.AddDays(-1)) { continue }
        $states[$j.computerName] = "Started $($at.ToString('HH:mm'))"
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter *.json -File -ErrorAction SilentlyContinue)) {
        try { $j = Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json } catch { continue }
        if (-not $j.computerName) { continue }
        $at = if ($j.PSObject.Properties['startAt'] -and $j.startAt) { ConvertFrom-JobTime $j.startAt } else { $null }
        $states[$j.computerName] = if (Test-JobExpired -Job $j -Now $Now) { 'Expired' }
            elseif ($at -and $at -gt $Now) { "Scheduled $(Format-ReimageStartTime $at -Now $Now): $($j.answerFile)" }
            else { "Waiting: $($j.answerFile)" }
    }
    $states
}

function Get-ReimageStartTime {
    <#
    .SYNOPSIS
        The Computers tab's When box: 'Now' (or empty) gives $null; a time of day ('20:00') gives the next time the
        clock shows it (today, or tomorrow when it has passed), so a reimage runs at night, after people have left.
    #>
    param([string]$At, [datetime]$Now = (Get-Date))
    $At = "$At".Trim()
    if (-not $At -or $At -eq 'Now') { return $null }
    if ($At -notmatch '^(?<h>\d{1,2}):(?<m>\d\d)') { throw "The time must look like 20:00, not $At." }
    $h = [int]$Matches.h; $m = [int]$Matches.m
    if ($h -gt 23 -or $m -gt 59) { throw "The time must look like 20:00, not $At." }
    $t = $Now.Date.AddHours($h).AddMinutes($m)
    if ($t -le $Now.AddMinutes(1)) { $t = $t.AddDays(1) }
    $t
}

function Format-ReimageStartTime {
    # "20:00" today, "tomorrow 06:00", else "Tue 06:00".
    param([Parameter(Mandatory)][datetime]$At, [datetime]$Now = (Get-Date))
    $hm = $At.ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    if ($At.Date -eq $Now.Date) { $hm } elseif ($At.Date -eq $Now.Date.AddDays(1)) { "tomorrow $hm" } else { "$($At.ToString('ddd', [Globalization.CultureInfo]::InvariantCulture)) $hm" }
}

function Get-ReimageRenames {
    <#
    .SYNOPSIS
        Console, Computers tab: the PCs a reimage renamed (the answer file names them, Patrick 2026-11-30), as
        @{ OLDNAME = 'NEWNAME' }: a job WinPE took in the last -Days days under one name, whose PC (same serial) now
        checks in under another. The old computer account is left in Active Directory; the console offers to delete it.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [object[]]$CheckIns, [int]$Days = 60, [datetime]$Now = (Get-Date))
    $renames = @{}
    $bySerial = @{}
    foreach ($c in @($CheckIns)) { if ($c -and "$($c.serial)".Trim()) { $bySerial["$($c.serial)".Trim().ToUpperInvariant()] = "$($c.computerName)".ToUpperInvariant() } }
    if (-not $bySerial.Count) { return $renames }
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-ContentPath (Get-JobFolder $ContentRoot) 'Started') -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        try { $j = Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json } catch { continue }
        $old = "$($j.computerName)".Trim().ToUpperInvariant()
        if (-not $old -or -not $j.startedAt) { continue }
        try { if ((ConvertFrom-JobTime $j.startedAt) -lt $Now.AddDays(-$Days)) { continue } } catch { continue }
        $current = $bySerial["$($j.serial)".Trim().ToUpperInvariant()]
        if ($current -and $current -ne $old) { $renames[$old] = $current } elseif ($current -eq $old) { $renames.Remove($old) }
    }
    $renames
}

function Find-ReimageJobByName {
    # The pending job for a computer name (to cancel it from the console), or $null.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ComputerName)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-JobFolder $ContentRoot) -Filter *.json -File -ErrorAction SilentlyContinue)) {
        try { $j = Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json } catch { continue }
        if ($j.computerName -eq $ComputerName.ToUpperInvariant()) { return $j }
    }
    $null
}

#endregion

#region Reaching the PCs

function New-NbstatRequest {
    # A NetBIOS node status request, what `nbtstat -A <ip>` sends to UDP port 137: asks a PC for its own names.
    param([int]$Id = 0x4954)
    $b = [Collections.Generic.List[byte]]::new()
    $b.AddRange([byte[]]@((($Id -shr 8) -band 0xFF), ($Id -band 0xFF), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x20))
    foreach ($c in [byte[]](@(0x2A) + @(0) * 15)) { $b.Add([byte](0x41 + ($c -shr 4))); $b.Add([byte](0x41 + ($c -band 0x0F))) }
    $b.AddRange([byte[]]@(0, 0, 0x21, 0, 1))
    , $b.ToArray()
}

function ConvertFrom-NbstatResponse {
    # The computer name in a node status answer: its first unique <00> name (a <00> GROUP name is the domain).
    # Empty when the answer holds none.
    param([byte[]]$Bytes)
    try {
        if (-not $Bytes -or $Bytes.Length -lt 57) { return '' }
        $i = 12
        if (($Bytes[$i] -band 0xC0) -eq 0xC0) { $i += 2 }
        else { while ($i -lt $Bytes.Length -and $Bytes[$i] -ne 0) { $i += $Bytes[$i] + 1 }; $i++ }
        $i += 10   # type, class, TTL, data length
        $count = [int]$Bytes[$i]; $i++
        for ($n = 0; $n -lt $count -and $i + 18 -le $Bytes.Length; $n++) {
            if ($Bytes[$i + 15] -eq 0 -and -not ($Bytes[$i + 16] -band 0x80)) {
                return [Text.Encoding]::ASCII.GetString($Bytes, $i, 15).Trim([char[]]@([char]' ', [char]0)).ToUpperInvariant()
            }
            $i += 18
        }
    } catch { }
    ''
}

function Get-NetBiosComputerNames {
    # Asks each IPv4 address for its computer name (NetBIOS node status, UDP 137), all at once. Hashtable
    # ip -> NAME for those that answered; a PC whose firewall blocks file and printer sharing names itself to nobody.
    param([AllowEmptyCollection()][string[]]$Address, [int]$TimeoutMs = 1500, [int]$Port = 137)
    $names = @{}
    $ips = @($Address | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -Unique)
    if (-not $ips) { return $names }
    $udp = $null
    try {
        $udp = [Net.Sockets.UdpClient]::new(0)
        # Windows: an ICMP 'port unreachable' from one PC would otherwise fail every receive after it.
        try { [void]$udp.Client.IOControl(-1744830452, [byte[]]@(0, 0, 0, 0), $null) } catch { }
        $req = New-NbstatRequest
        foreach ($ip in $ips) { try { [void]$udp.Send($req, $req.Length, $ip, $Port) } catch { } }
        $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
        while ($names.Count -lt $ips.Count) {
            $left = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
            if ($left -le 0) { break }
            try {
                $t = $udp.ReceiveAsync()
                if (-not $t.Wait($left)) { break }
                $from = $t.Result.RemoteEndPoint.Address
                if ($from.IsIPv4MappedToIPv6) { $from = $from.MapToIPv4() }
                $from = "$from"
                if ($ips -contains $from -and -not $names.ContainsKey($from)) {
                    $n = ConvertFrom-NbstatResponse $t.Result.Buffer
                    if ($n) { $names[$from] = $n }
                }
            } catch { }
        }
    } catch { } finally { if ($udp) { $udp.Close() } }
    $names
}

function Select-ComputerAddress {
    # Which of a name's DNS addresses is really that PC: the first that answers with that name. One that answers
    # with another name is an old address (OldIp, OtherName); one that does not answer is kept, in DNS order.
    # Ip is empty when every address named another PC.
    param([string]$Name, [AllowEmptyCollection()][string[]]$Candidates, [hashtable]$Names)
    $want = ("$Name" -split '\.')[0].ToUpperInvariant()
    if ($want.Length -gt 15) { $want = $want.Substring(0, 15) }   # NetBIOS names are 15 characters at most
    $oldIp = ''; $other = ''; $quiet = ''
    foreach ($c in @($Candidates)) {
        $n = if ($Names) { "$($Names[$c])" } else { '' }
        if ($n -eq $want) { return [pscustomobject]@{ Ip = $c; OldIp = $oldIp; OtherName = $other; Want = $want } }
        if ($n -and -not $other) { $oldIp = $c; $other = $n }
        if (-not $n -and -not $quiet) { $quiet = $c }
    }
    [pscustomobject]@{ Ip = $quiet; OldIp = $oldIp; OtherName = $other; Want = $want }
}

function Find-ComputerOnLocalNetwork {
    # A PC's IPv4 addresses as the PC itself gives them on the local network (LLMNR, then NetBIOS), skipping DNS.
    # Empty when it does not answer (another subnet, off) or this is not Windows.
    param([Parameter(Mandatory)][string]$Name)
    if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) { return @() }
    try {
        @(Resolve-DnsName -Name $Name -Type A -LlmnrNetbiosOnly -QuickTimeout -ErrorAction Stop |
            Where-Object { $_.PSObject.Properties['IPAddress'] -and "$($_.IPAddress)" -match '^\d{1,3}(\.\d{1,3}){3}$' } |
            ForEach-Object { "$($_.IPAddress)" } | Select-Object -Unique)
    } catch { @() }
}

function Wait-PortProbes {
    # Waits for connection attempts until all are done, TimeoutMs passed, or (QuietMs > 0) none has finished for
    # QuietMs, counted from the start or the last one that finished. A PC that is off drops the attempt and it
    # never finishes, so without this one PC that is off made everyone wait TimeoutMs.
    param([Parameter(Mandatory)][Threading.Tasks.Task[]]$Task, [int]$TimeoutMs = 3000, [int]$QuietMs = 1000)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $done = 0; $lastChange = 0
    while ($clock.ElapsedMilliseconds -lt $TimeoutMs) {
        $left = @($Task | Where-Object { -not $_.IsCompleted })
        if (-not $left) { return }
        $now = $Task.Count - $left.Count
        if ($now -ne $done) { $done = $now; $lastChange = $clock.ElapsedMilliseconds }
        if ($QuietMs -gt 0 -and ($clock.ElapsedMilliseconds - $lastChange) -ge $QuietMs) { return }
        $slice = [int][Math]::Max(1, [Math]::Min(50, $TimeoutMs - $clock.ElapsedMilliseconds))
        try { [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$left, $slice) } catch { }
    }
}

function Get-RemoteOnlineState {
    <#
    .SYNOPSIS
        For each host, whether the console can reimage it now and how, and if not why: checked in parallel, 1000 at
        a time. Ping is often blocked by Windows Firewall, so a PC that is on is told apart by its other ports.
    .OUTPUTS
        Hashtable: name as given -> { Online, Method, State, Address (the name that resolved), Ip, Detail }
        Method: 'WinRM' (PowerShell remoting answers), 'Smb' (remoting is off but the admin share answers: the
        console copies its files there and runs them with a one-time service), 'Wmi' (both are blocked but the RPC
        port 135 answers: WMI over DCOM, files carried in its registry), or '' when none answers.
        State: 'Yes', 'Yes (SMB)', 'Yes (WMI)', 'No access' (on, but no way in answers), 'Not found' (the
        name does not resolve from this PC), 'Old DNS' (DNS gives an address where another PC answers now, and the
        PC was not found on the local network by its name) or 'No answer' (off, asleep, or a firewall drops everything).
        Ip is the address where the PC answers with its own name (NetBIOS) when it says it; Address is that IP when
        the name would lead to another, old address.
        A name can have several addresses in DNS (a second network adapter, Wi-Fi and cable, a VPN), and a DNS server
        hands them out in turn: each is knocked on, and the one that answers best is shown and used (Patrick,
        2026-11-25: the same PC showed 10.10.64.51 Yes (SMB), then 10.10.2.1 No access). KnownAddress: name ->
        addresses the PC itself reported (its agent's last check-in), tried before DNS's.
        QuietMs: the port check stops once no new port has answered for that long (and QuietMs has passed): a PC that
        is on answers in milliseconds, so the PCs that are off don't hold everyone up to TimeoutMs. 0 waits TimeoutMs.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ComputerName, [int]$TimeoutMs = 3000, [int]$Port = 5985,
        [int]$SmbPort = 445, [int[]]$OtherPorts = @(135, 3389), [int]$RpcPort = 135, [switch]$NoNameCheck, [hashtable]$KnownAddress = @{}, [int]$QuietMs = 1000)
    $result = @{}
    $names = @($ComputerName | Where-Object { $_ } | Select-Object -Unique)
    $allPorts = @(@($Port, $SmbPort) + $OtherPorts | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    for ($i = 0; $i -lt $names.Count; $i += 1000) {
        $batch = @($names[$i..([Math]::Min($i + 999, $names.Count - 1))])

        # 1. Names to addresses. A full name that does not resolve (this PC uses another DNS server) is tried short.
        $lookups = foreach ($c in $batch) {
            $alt = if ($c -match '^[^.]+\.' -and $c -notmatch '^\d+(\.\d+){3}$') { ($c -split '\.')[0] } else { '' }
            [pscustomobject]@{ Name = $c; Alt = $alt; Task = $(try { [Net.Dns]::GetHostAddressesAsync($c) } catch { $null })
                AltTask = $(if ($alt) { try { [Net.Dns]::GetHostAddressesAsync($alt) } catch { $null } }) }
        }
        $tasks = @($lookups | ForEach-Object { $_.Task; $_.AltTask } | Where-Object { $_ })
        if ($tasks) { try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$tasks, $TimeoutMs) } catch { } }
        $resolved = foreach ($l in $lookups) {
            $cands = [Collections.Generic.List[Net.IPAddress]]::new(); $used = $l.Name
            foreach ($pair in @(@($l.Task, $l.Name), @($l.AltTask, $l.Alt))) {
                $t = $pair[0]
                if (-not $t -or $t.Status -ne 'RanToCompletion') { continue }
                # IPv4 first: a .NET Framework TcpClient connects over the address's own family.
                $a = @($t.Result | Sort-Object { if ($_.AddressFamily -eq 'InterNetwork') { 0 } else { 1 } } | Where-Object { -not [Net.IPAddress]::IsLoopback($_) -or $pair[1] -match '(?i)^localhost$|^127\.' })
                if ($a -and -not $cands.Count) { $used = $pair[1] }
                # Every address DNS gives, not only the first: one of them may be old.
                foreach ($x in $a) { if (-not $cands.Contains($x)) { $cands.Add($x) } }
            }
            $dnsFirst = if ($cands.Count) { "$($cands[0])" } else { '' }
            # Addresses the PC reported itself (its agent) go first: DNS may be old, the PC's own report is not.
            $known = @(if ($KnownAddress -and $KnownAddress.ContainsKey($l.Name)) { $KnownAddress[$l.Name] })
            $own = [Net.IPAddress]::None
            for ($k = $known.Count - 1; $k -ge 0; $k--) {
                if ([Net.IPAddress]::TryParse("$($known[$k])", [ref]$own) -and $own.AddressFamily -eq 'InterNetwork') {
                    if ($cands.Contains($own)) { [void]$cands.Remove($own) }
                    $cands.Insert(0, $own)
                }
            }
            [pscustomobject]@{ Name = $l.Name; Ip = $(if ($cands.Count) { $cands[0] } else { $null }); Used = $used; Candidates = @($cands); Moved = ''; OldDns = $null
                DnsFirst = $dnsFirst; Confirmed = $false; Want = ''; Try = @() }
        }

        # 2. Which address is really that PC. DNS can still hold an old address (DHCP gave the PC a new one and its
        # record was not updated yet), and another PC may have that address now: searching by name then showed the
        # wrong IP while searching by IP found the right PC (Patrick, 2026-11-23). Each address is asked for its
        # computer name (NetBIOS, as nbtstat -A does). One that names another PC is dropped, and the PC is looked
        # for on the local network by its name (LLMNR/NetBIOS, answered by the PC itself).
        $byName = @($resolved | Where-Object { $_.Candidates.Count -and $_.Name -notmatch '^\d+(\.\d+){3}$' })
        $nb = @{}
        if (-not $NoNameCheck -and $byName) {
            $v4 = @($byName | ForEach-Object { $_.Candidates } | Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not [Net.IPAddress]::IsLoopback($_) } | ForEach-Object { "$_" })
            $nb = Get-NetBiosComputerNames -Address $v4 -TimeoutMs ([Math]::Min($TimeoutMs, 1500))
            foreach ($r in $byName) {
                $more = $null
                $pick = Select-ComputerAddress -Name $r.Used -Candidates @($r.Candidates | ForEach-Object { "$_" }) -Names $nb
                if ($pick.OtherName) {
                    $local = @(Find-ComputerOnLocalNetwork -Name $pick.Want | Where-Object { $_ -ne $pick.OldIp })
                    if ($local) {
                        $more = Get-NetBiosComputerNames -Address $local -TimeoutMs ([Math]::Min($TimeoutMs, 1500))
                        $ok = @($local | Where-Object { -not $more[$_] -or $more[$_] -eq $pick.Want })
                        if ($ok) { $pick = [pscustomobject]@{ Ip = $ok[0]; OldIp = $pick.OldIp; OtherName = $pick.OtherName; Want = $pick.Want } }
                    }
                }
                if (-not $pick.Ip) { $r.Ip = $null; $r.OldDns = $pick; continue }
                if ($pick.OtherName) { $r.Moved = "DNS still gives the old address $($pick.OldIp), where $($pick.OtherName) answers now" }
                $r.Want = $pick.Want
                $r.Confirmed = ("$($nb[$pick.Ip])" -eq $pick.Want) -or ($more -and "$($more[$pick.Ip])" -eq $pick.Want)
                # The name would lead to the old address: the PC is reached by its real one.
                if ($pick.Ip -ne "$($r.Ip)") { $r.Ip = [Net.IPAddress]::Parse($pick.Ip) }
            }
        }

        # 3. Which addresses to knock on. One that said the PC's name is the PC: only that one. Otherwise every IPv4
        # address the name has, except those where another PC answers: the first one may be a second adapter (a
        # VPN, a docking station, a virtual switch) the console can't reach while the PC answers on another.
        foreach ($r in @($resolved | Where-Object Ip)) {
            $try = @("$($r.Ip)")
            if (-not $r.Confirmed) {
                $try += @($r.Candidates | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { "$_" } |
                    Where-Object { -not ($nb[$_] -and $r.Want -and $nb[$_] -ne $r.Want) })
            }
            $r.Try = @($try | Select-Object -Unique | Select-Object -First 4)
        }

        # 4. WinRM, file sharing, and the ports any Windows PC that is on answers on, at each of those addresses.
        $probes = foreach ($r in @($resolved | Where-Object Ip)) {
            foreach ($ip in $r.Try) {
                $addr = [Net.IPAddress]::Parse($ip)
                foreach ($p in $allPorts) {
                    $tcp = [Net.Sockets.TcpClient]::new($addr.AddressFamily)
                    [pscustomobject]@{ Key = "$($r.Name)|$ip|$p"; Client = $tcp; Task = $(try { $tcp.ConnectAsync($addr, $p) } catch { $null }) }
                }
            }
        }
        $tasks = @($probes | Where-Object Task | ForEach-Object Task)
        if ($tasks) { Wait-PortProbes -Task $tasks -TimeoutMs $TimeoutMs -QuietMs $QuietMs }
        $open = @{}
        foreach ($p in @($probes)) {
            if ($p.Task -and $p.Task.Status -eq 'RanToCompletion' -and $p.Client.Connected) { $open[$p.Key] = $true }
            try { $p.Client.Close() } catch { }
        }

        foreach ($r in $resolved) {
            # The address that answers best: WinRM, then file sharing, then WMI (RPC, one of the other ports), then any
            # port, then none; DNS order breaks ties. Patrick, 2026-11-27: DPF5VT945 answered on 135 only.
            $seen = @(foreach ($ip in @($r.Try)) {
                $w = [bool]$open["$($r.Name)|$ip|$Port"]; $f = [bool]$open["$($r.Name)|$ip|$SmbPort"]
                $o = @($OtherPorts | Where-Object { $open["$($r.Name)|$ip|$_"] })
                $rpc = [bool]($RpcPort -gt 0 -and $o -contains $RpcPort)
                $rank = if ($w) { 0 } elseif ($f) { 1 } elseif ($rpc) { 2 } elseif ($o) { 3 } else { 4 }
                [pscustomobject]@{ Ip = $ip; WinRM = $w; Smb = $f; Rpc = $rpc; Other = $o; Rank = $rank
                    State = @('Yes', 'Yes (SMB)', 'Yes (WMI)', 'No access', 'No answer')[$rank] }
            })
            $best = $null
            foreach ($x in $seen) { if (-not $best -or $x.Rank -lt $best.Rank) { $best = $x } }
            if ($best -and $best.Ip -ne "$($r.Ip)") { $r.Ip = [Net.IPAddress]::Parse($best.Ip) }
            # The name leads to another address than the one used: the PC is reached by this one.
            if ($r.Ip -and "$($r.Ip)" -ne $r.DnsFirst) { $r.Used = "$($r.Ip)" }
            $winrm = [bool]($best -and $best.WinRM)
            $smb = [bool]($best -and $best.Smb)
            $rpc = [bool]($best -and $best.Rpc)
            $other = @(if ($best) { $best.Other })
            $method = if ($winrm) { 'WinRM' } elseif ($smb) { 'Smb' } elseif ($rpc) { 'Wmi' } else { '' }
            $state = if ($r.OldDns) { 'Old DNS' } elseif (-not $r.Ip) { 'Not found' } elseif ($winrm) { 'Yes' } elseif ($smb) { 'Yes (SMB)' } elseif ($rpc) { 'Yes (WMI)' } elseif ($other) { 'No access' } else { 'No answer' }
            $detail = switch ($state) {
                'Old DNS'   { "is not at $($r.OldDns.OldIp), the address DNS gives for it: $($r.OldDns.OtherName) answers there now, so the DNS record is old, and $($r.Name) did not answer by name on this network. Search it by its IP address, or wait for DNS to update" }
                'Not found' { "$($r.Name) does not resolve from this PC: it is not in the DNS this PC uses (this PC on another network, or the PC's DNS record is old)" }
                'Yes'       { "answers on PowerShell remoting (WinRM, port $Port) at $($r.Ip)" }
                'Yes (SMB)' { "is on at $($r.Ip): PowerShell remoting is off, so Install agent goes through its admin share (C$, port $SmbPort) and a one-time service" }
                'Yes (WMI)' { "is on at $($r.Ip): its firewall blocks PowerShell remoting (port $Port) and file sharing (port $SmbPort), but port $RpcPort answers, so Install agent goes through WMI. If WMI is blocked too, allow 'Windows Management Instrumentation (WMI-In)' or PowerShell remoting in its firewall" }
                'No access' { "is on at $($r.Ip) (port $($other -join ', ') answers) but neither PowerShell remoting (port $Port), file sharing (port $SmbPort) nor WMI (port $RpcPort) answers: turn one on, or allow it in its firewall" }
                default     { "resolves to $($r.Ip) but answers on none of ports $($allPorts -join ', '): it is off or asleep, the address is old, or a firewall drops everything" }
            }
            if ($r.Moved -and $state -ne 'Old DNS') { $detail = "$detail ($($r.Moved))" }
            $rest = @($seen | Where-Object { $_.Ip -ne "$($r.Ip)" })
            if ($rest) { $detail = "$detail. Its other address$(if ($rest.Count -gt 1) { 'es' }): $(($rest | ForEach-Object { "$($_.Ip) $($_.State)" }) -join ', ')" }
            $result[$r.Name] = [pscustomobject]@{ Online = [bool]$method; Method = $method; Smb = $smb; Rpc = $rpc; State = $state; Address = $r.Used; Ip = "$($r.Ip)"; Detail = $detail
                Addresses = @($seen | ForEach-Object Ip) }
        }
    }
    $result
}

function Get-OnlineSummaryText {
    # One line for the console's status bar: how many can be reimaged now (their agent checks in), and what to do
    # about the first ones that can't.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)   # { Name, State, HasAgent }
    $rows = @($Rows)
    $on = @($rows | Where-Object { $_.PSObject.Properties['HasAgent'] -and $_.HasAgent }).Count
    $text = "$on of $($rows.Count) can be reimaged now."
    $names = { param($list) "$($list[0].Name)$(if ($list.Count -gt 1) { " and $($list.Count - 1) more" })" }
    $rest = @($rows | Where-Object { -not ($_.PSObject.Properties['HasAgent'] -and $_.HasAgent) })
    $ready = @($rest | Where-Object { "$($_.State)" -like 'Yes*' })
    $blocked = @($rest | Where-Object State -eq 'No access')
    $lost = @($rest | Where-Object State -eq 'Not found')
    $old = @($rest | Where-Object State -eq 'Old DNS')
    if ($ready) { $text += " $(& $names $ready): no agent yet. Select and click Install agent." }
    elseif ($old) { $text += " $(& $names $old): DNS gives an old address, where another PC answers now. Search it by its IP address." }
    elseif ($blocked) { $text += " $(& $names $blocked): on, but its firewall blocks PowerShell remoting, file sharing and WMI, so Install agent can't reach it. Allow one of them, or run Agent\Install-Agent.cmd on it (README)." }
    elseif ($lost) { $text += " $(& $names $lost): name not found in this PC's DNS. Use a domain controller as this PC's DNS server." }
    elseif ($rest) { $text += ' No answer: off, asleep, or a firewall drops everything. Point at Agent for details.' }
    $text
}

#endregion

#region Running commands on a PC: PowerShell remoting, the admin share and a one-time service, or WMI

# Without WinRM: the console connects to \\PC\IPC$ and \\PC\ADMIN$ (as the account given), writes a script and its
# arguments to \\PC\ADMIN$\Temp\ImagingTool-<id>, creates a one-time SYSTEM service that starts it (sc.exe over
# the service manager's named pipe, port 445 only, as Windows admin tools do), reads the result file it writes,
# and deletes the service and the folder.

$script:WNetSource = @'
using System;
using System.Runtime.InteropServices;
public static class ImagingToolWNet {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public class NetResource { public int Scope; public int Type; public int DisplayType; public int Usage;
        public string LocalName; public string RemoteName; public string Comment; public string Provider; }
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetAddConnection2(NetResource res, string password, string user, int flags);
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetCancelConnection2(string name, int flags, bool force);
}
'@

function Connect-AdminShare {
    # Signs in to \\PC\<share> as the account, without the password on a command line. 1219 = this PC already has
    # a connection to it as another account: that one is used.
    param([Parameter(Mandatory)][string]$Unc, [pscredential]$Credential)
    if (-not $Credential) { return $false }
    if (-not ('ImagingToolWNet' -as [type])) { Add-Type -TypeDefinition $script:WNetSource }
    $res = New-Object ImagingToolWNet+NetResource
    $res.Type = 0; $res.RemoteName = $Unc
    $code = [ImagingToolWNet]::WNetAddConnection2($res, $Credential.GetNetworkCredential().Password, $Credential.UserName, 0)
    if ($code -eq 1219) { return $false }
    if ($code -ne 0) { throw "Could not connect to ${Unc} as $($Credential.UserName): $((New-Object ComponentModel.Win32Exception $code).Message) (error $code)" }
    $true
}

function Disconnect-AdminShare {
    param([string]$Unc)
    if ('ImagingToolWNet' -as [type]) { try { [void][ImagingToolWNet]::WNetCancelConnection2($Unc, 0, $true) } catch { } }
}

function ConvertTo-AdminSharePath {
    # C:\_ImagingBoot\boot.wim on PC01 -> \\PC01\C$\_ImagingBoot\boot.wim
    param([Parameter(Mandatory)][string]$ComputerName, [Parameter(Mandatory)][string]$Path)
    if ($Path -notmatch '^([A-Za-z]):\\(.*)$') { throw "Not a local path: $Path" }
    "\\$ComputerName\$($Matches[1].ToUpperInvariant())`$\$($Matches[2])"
}

function Get-RemoteRunnerScript {
    # The script the one-time service runs (as SYSTEM): the command, with its arguments from args.xml, writes its
    # output to out.xml or its error to error.txt, then done.txt. Folder: where the files are, on the PC.
    param([Parameter(Mandatory)][scriptblock]$ScriptBlock, [Parameter(Mandatory)][string]$Folder)
    $code = $ScriptBlock.ToString()
    @"
`$ErrorActionPreference = 'Stop'
`$dir = '$($Folder -replace "'", "''")'
try {
    # The list comes back as one ArrayList: @() of the variable makes it the argument list, nested lists kept.
    `$raw = Import-Clixml -LiteralPath (Join-Path `$dir 'args.xml')
    `$a = @(`$raw)
    `$out = @(& {
$code
    } @a)
    Export-Clixml -LiteralPath (Join-Path `$dir 'out.xml') -InputObject `$out -Depth 4
} catch {
    Set-Content -LiteralPath (Join-Path `$dir 'error.txt') -Value "`$(`$_.Exception.Message)" -Encoding UTF8
} finally {
    Set-Content -LiteralPath (Join-Path `$dir 'done.txt') -Value 'done'
}
"@
}

function Get-RemoteServiceArgs {
    # sc.exe argument lists that create, start and delete the one-time service. cmd's start lets PowerShell run on
    # after the service manager gives up on it (it is not a real service: error 1053 is expected).
    param([Parameter(Mandatory)][string]$ComputerName, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Script)
    $ps = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    [pscustomobject]@{
        Create = @("\\$ComputerName", 'create', $Name, 'binPath=', "C:\Windows\System32\cmd.exe /c start /b $ps -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $Script", 'type=', 'own', 'start=', 'demand', 'obj=', 'LocalSystem')
        Start  = @("\\$ComputerName", 'start', $Name)
        Delete = @("\\$ComputerName", 'delete', $Name)
    }
}

# Without WinRM and file sharing (a firewall that lets only the RPC port 135 in, Patrick 2026-11-27): WMI over DCOM,
# as Windows admin tools do. WMI has no file copy, so the script, its arguments and its result go through a
# registry key on the PC (StdRegProv, HKLM\SOFTWARE\ImagingTool\Remote\<id>), and Win32_Process starts a
# PowerShell that writes them to C:\Windows\Temp\ImagingTool-<id>, runs the same runner script as the admin share
# way, and puts the result back in the key. It runs as the account that signed in, with its admin rights.

$script:HKLM = [uint32]2147483650
$script:WmiChunk = 262144            # characters per registry value
$script:WmiMaxCopy = 32MB            # files carried in the registry: the agent, not boot.wim

function Invoke-WmiRegistry {
    # One StdRegProv call on the PC; throws when it fails.
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][hashtable]$Arguments)
    $a = @{ hDefKey = $script:HKLM } + $Arguments
    $r = Invoke-CimMethod -CimSession $Session -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName $Method -Arguments $a -ErrorAction Stop
    if ($r.ReturnValue -ne 0) { throw "WMI registry $Method on $($Arguments.sSubKeyName) failed (error $($r.ReturnValue))" }
    $r
}

function Split-WmiText {
    # Text cut in pieces small enough for one registry value each.
    param([AllowEmptyString()][string]$Text, [int]$Size = $script:WmiChunk)
    if (-not $Text) { return }
    for ($i = 0; $i -lt $Text.Length; $i += $Size) { $Text.Substring($i, [Math]::Min($Size, $Text.Length - $i)) }
}

function Get-WmiBootstrapScript {
    # What Win32_Process starts on the PC: the files from the registry key, the runner, the result back in the key.
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Folder)
    @"
`$k = 'Registry::HKEY_LOCAL_MACHINE\$($Key -replace "'", "''")'
`$dir = '$($Folder -replace "'", "''")'
function Get-Text(`$n) { `$p = Get-ItemProperty -LiteralPath `$k; `$c = [int]`$p."`$n.count"; -join @(for (`$i = 0; `$i -lt `$c; `$i++) { `$p."`$n.`$i" }) }
try {
    [void][IO.Directory]::CreateDirectory(`$dir)
    [IO.File]::WriteAllText("`$dir\args.xml", (Get-Text 'args'), [Text.Encoding]::Unicode)
    [IO.File]::WriteAllText("`$dir\run.ps1", (Get-Text 'run'), [Text.Encoding]::UTF8)
    & "`$dir\run.ps1"
    if ([IO.File]::Exists("`$dir\out.xml")) { Set-ItemProperty -LiteralPath `$k -Name 'out' -Value ([IO.File]::ReadAllText("`$dir\out.xml")) }
    if ([IO.File]::Exists("`$dir\error.txt")) { Set-ItemProperty -LiteralPath `$k -Name 'error' -Value ([IO.File]::ReadAllText("`$dir\error.txt")) }
} catch {
    Set-ItemProperty -LiteralPath `$k -Name 'error' -Value "`$(`$_.Exception.Message)"
} finally {
    Set-ItemProperty -LiteralPath `$k -Name 'done' -Value '1'
    try { [IO.Directory]::Delete(`$dir, `$true) } catch { }
}
"@
}

function Get-WmiProblemText {
    # One short line from a WMI/DCOM error, saying what to do; the whole error goes to the log.
    param([AllowEmptyString()][string]$Message)
    if ($Message -match '(?i)RPC server is unavailable|serveur RPC n.est pas disponible|0x800706BA|WinRM client cannot|cannot connect') {
        return "Port 135 answers but its firewall blocks WMI: allow 'Windows Management Instrumentation (WMI-In)' or PowerShell remoting on it (Group Policy, see the log)"
    }
    if ($Message -match '(?i)Access is denied|Acc.s refus|0x80070005') { return 'Access is denied over WMI: the account is not an administrator on it' }
    $line = @("$Message" -split "`r?`n" | Where-Object { $_.Trim() })
    if ($line) { $line[0].Trim() } else { 'WMI failed' }
}

function Open-RemoteChannel {
    # A way to run commands and copy files on a PC: Method 'WinRM' (a PowerShell session), 'Smb' or 'Wmi'. 'Local'
    # runs them on this PC itself: the agent on an imaged PC (ImagingAgent.ps1, as SYSTEM) restarts itself into
    # WinPE with the same steps the console uses over the network.
    param([Parameter(Mandatory)][string]$ComputerName, [pscredential]$Credential, [ValidateSet('WinRM', 'Smb', 'Wmi', 'Local')][string]$Method = 'WinRM')
    $ch = [pscustomobject]@{ ComputerName = $ComputerName; Method = $Method; Credential = $Credential; Session = $null; Connected = @(); Cim = $null }
    if ($Method -eq 'Local') { return $ch }
    if ($Method -eq 'Wmi') {
        # Packet privacy: what Windows asks of DCOM since its 2022 hardening (KB5004442).
        $opt = New-CimSessionOption -Impersonation Impersonate -PacketPrivacy   # these options make it a DCOM session
        $a = @{ ComputerName = $ComputerName; SessionOption = $opt; ErrorAction = 'Stop' }
        if ($Credential) { $a.Credential = $Credential }
        try {
            $ch.Cim = New-CimSession @a
            # DCOM connects on the first call: this one says whether WMI answers and lets this account in.
            $null = Get-CimInstance -CimSession $ch.Cim -ClassName Win32_OperatingSystem -Property Caption -ErrorAction Stop
        } catch {
            Close-RemoteChannel $ch
            throw "WMI on ${ComputerName}: $($_.Exception.Message)"
        }
        return $ch
    }
    if ($Method -eq 'WinRM') {
        $credArgs = @{}
        if ($Credential) { $credArgs.Credential = $Credential }
        try {
            $ch.Session = New-PSSession -ComputerName $ComputerName -ErrorAction Stop @credArgs
        } catch {
            # A console PC outside the domain can't use Negotiate without TrustedHosts, but it can ask the domain for
            # a Kerberos ticket with the account given (the PC's full DNS name, the domain's DNS reachable).
            if (-not $Credential -or -not (Test-WinRMSignInError $_.Exception.Message)) { throw }
            $first = $_
            try { $ch.Session = New-PSSession -ComputerName $ComputerName -Authentication Kerberos -ErrorAction Stop @credArgs }
            catch { throw $first }
        }
    } else {
        foreach ($share in 'IPC$', 'ADMIN$', 'C$') {
            $unc = "\\$ComputerName\$share"
            if (Connect-AdminShare -Unc $unc -Credential $Credential) { $ch.Connected += $unc }
        }
        if (-not [IO.Directory]::Exists("\\$ComputerName\ADMIN`$\Temp")) {
            Close-RemoteChannel $ch
            throw "Access is denied to \\$ComputerName\ADMIN`$: the account is not an administrator there, or file sharing is off"
        }
    }
    $ch
}

function Close-RemoteChannel {
    param($Channel)
    if (-not $Channel) { return }
    if ($Channel.Session) { Remove-PSSession $Channel.Session -ErrorAction SilentlyContinue }
    if ($Channel.PSObject.Properties['Cim'] -and $Channel.Cim) { Remove-CimSession $Channel.Cim -ErrorAction SilentlyContinue; $Channel.Cim = $null }
    foreach ($unc in @($Channel.Connected)) { Disconnect-AdminShare $unc }
    $Channel.Connected = @()
}

function Invoke-RemoteChannel {
    # Runs the script block on the PC with these arguments and returns its output. Over Smb it runs as SYSTEM.
    param([Parameter(Mandatory)]$Channel, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds = 180)
    if ($Channel.Method -eq 'WinRM') {
        return Invoke-Command -Session $Channel.Session -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
    }
    if ($Channel.Method -eq 'Local') {
        # In a new scope, as remoting would; errors stop it as they do there.
        $ErrorActionPreference = 'Stop'
        return & $ScriptBlock @ArgumentList
    }
    if ($Channel.Method -eq 'Wmi') { return Invoke-WmiChannel -Channel $Channel -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds }
    $pc = $Channel.ComputerName
    $id = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $local = "C:\Windows\Temp\ImagingTool-$id"
    $unc = "\\$pc\ADMIN`$\Temp\ImagingTool-$id"
    $name = "ImagingToolRun$id"
    [void][IO.Directory]::CreateDirectory($unc)
    try {
        Export-Clixml -LiteralPath "$unc\args.xml" -InputObject $ArgumentList -Depth 4
        [IO.File]::WriteAllText("$unc\run.ps1", (Get-RemoteRunnerScript -ScriptBlock $ScriptBlock -Folder $local), [Text.Encoding]::UTF8)
        $sc = Get-RemoteServiceArgs -ComputerName $pc -Name $name -Script "$local\run.ps1"
        $o = & sc.exe @($sc.Create) 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not create a service on ${pc}: $(($o | Out-String).Trim())" }
        try {
            & sc.exe @($sc.Start) 2>&1 | Out-Null    # 1053 is expected: PowerShell is not a real service
            $until = (Get-Date).AddSeconds($TimeoutSeconds)
            while (-not [IO.File]::Exists("$unc\done.txt")) {
                if ((Get-Date) -gt $until) { throw "$pc did not run the command within $TimeoutSeconds s (its antivirus may block services that start PowerShell)" }
                Start-Sleep -Milliseconds 500
            }
        } finally { & sc.exe @($sc.Delete) 2>&1 | Out-Null }
        if ([IO.File]::Exists("$unc\error.txt")) { throw ([IO.File]::ReadAllText("$unc\error.txt").Trim()) }
        if ([IO.File]::Exists("$unc\out.xml")) {
            # One ArrayList: written out, its items go down the pipeline one by one, as Invoke-Command's would.
            $result = Import-Clixml -LiteralPath "$unc\out.xml"
            $result
        }
    } finally {
        try { [IO.Directory]::Delete($unc, $true) } catch { }
    }
}

function Invoke-WmiChannel {
    # Invoke-RemoteChannel over WMI: see the note above Invoke-WmiRegistry.
    param([Parameter(Mandatory)]$Channel, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @(), [int]$TimeoutSeconds = 180)
    $pc = $Channel.ComputerName; $s = $Channel.Cim
    $id = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $key = "SOFTWARE\ImagingTool\Remote\$id"
    $folder = "C:\Windows\Temp\ImagingTool-$id"
    $null = Invoke-WmiRegistry -Session $s -Method CreateKey -Arguments @{ sSubKeyName = $key }
    try {
        # The list goes as one object, as Export-Clixml writes it for the admin share way.
        $texts = @{ args = [Management.Automation.PSSerializer]::Serialize($ArgumentList, 4); run = (Get-RemoteRunnerScript -ScriptBlock $ScriptBlock -Folder $folder) }
        foreach ($n in $texts.Keys) {
            $parts = @(Split-WmiText $texts[$n])
            for ($i = 0; $i -lt $parts.Count; $i++) { $null = Invoke-WmiRegistry -Session $s -Method SetStringValue -Arguments @{ sSubKeyName = $key; sValueName = "$n.$i"; sValue = $parts[$i] } }
            $null = Invoke-WmiRegistry -Session $s -Method SetStringValue -Arguments @{ sSubKeyName = $key; sValueName = "$n.count"; sValue = "$($parts.Count)" }
        }
        $boot = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-WmiBootstrapScript -Key $key -Folder $folder)))
        $cmd = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $boot"
        $r = Invoke-CimMethod -CimSession $s -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = 'C:\Windows\Temp' } -ErrorAction Stop
        if ($r.ReturnValue -ne 0) { throw "Could not start PowerShell on $pc over WMI (Win32_Process error $($r.ReturnValue))" }
        $read = { param($n) $v = Invoke-CimMethod -CimSession $s -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName GetStringValue -Arguments @{ hDefKey = $script:HKLM; sSubKeyName = $key; sValueName = $n } -ErrorAction Stop
            if ($v.ReturnValue -eq 0) { "$($v.sValue)" } else { $null } }
        $until = (Get-Date).AddSeconds($TimeoutSeconds)
        while (-not (& $read 'done')) {
            if ((Get-Date) -gt $until) { throw "$pc did not run the command within $TimeoutSeconds s (its antivirus may block PowerShell started over WMI)" }
            Start-Sleep -Milliseconds 500
        }
        $err = & $read 'error'
        if ($err) { throw $err.Trim() }
        $out = & $read 'out'
        if ($out) {
            # One ArrayList: written out, its items go down the pipeline one by one, as Invoke-Command's would.
            $result = [Management.Automation.PSSerializer]::Deserialize($out)
            $result
        }
    } finally {
        try { $null = Invoke-WmiRegistry -Session $s -Method DeleteKey -Arguments @{ sSubKeyName = $key } } catch { }
    }
}

function Copy-ToRemoteChannel {
    # Copies a file from this PC to a path on the PC (C:\...).
    param([Parameter(Mandatory)]$Channel, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    if ($Channel.Method -eq 'WinRM') {
        Copy-Item -LiteralPath $Path -Destination $Destination -ToSession $Channel.Session -Force
    } elseif ($Channel.Method -eq 'Local') {
        [IO.File]::Copy($Path, $Destination, $true)
    } elseif ($Channel.Method -eq 'Wmi') {
        $size = (New-Object IO.FileInfo $Path).Length
        if ($size -gt $script:WmiMaxCopy) { throw "$([IO.Path]::GetFileName($Path)) is too big to copy over WMI ($([int]($size / 1MB)) MB): allow PowerShell remoting or file sharing on $($Channel.ComputerName)" }
        $null = Invoke-WmiChannel -Channel $Channel -ArgumentList $Destination, ([IO.File]::ReadAllBytes($Path)) -ScriptBlock {
            param($Destination, $Bytes)
            [IO.File]::WriteAllBytes($Destination, [byte[]]$Bytes)
        }
    } else {
        [IO.File]::Copy($Path, (ConvertTo-AdminSharePath -ComputerName $Channel.ComputerName -Path $Destination), $true)
    }
}

function Test-RemoteTarget {
    # Problems that stop a reimage, from the agent's check-in (ConvertTo-AgentTargetInfo), before anything is changed on the PC.
    # ExpectedName: the computer name in Active Directory. A stale DNS record can point at another PC.
    param([Parameter(Mandatory)]$Info, [string]$ExpectedName)
    if ($ExpectedName -and "$($Info.ComputerName)" -and $Info.ComputerName -ne $ExpectedName) {
        "its address answers as $($Info.ComputerName), not $ExpectedName (an old DNS record?)"
    }
    # Unknown (could not be read) is let through: WinPE checks again and stops on a legacy BIOS PC before erasing.
    if ($Info.Firmware -eq 'Legacy') { 'it starts Windows in legacy BIOS mode; deploys need UEFI' }
    if (-not (Test-UsableSerial $Info.Serial)) { "its BIOS serial '$($Info.Serial)' is not unique to one PC" }
    if ($Info.FreeC -and $Info.FreeC -lt 2GB) { "only $([int]($Info.FreeC / 1MB)) MB free on C: (WinPE needs about 1 GB)" }
}

#endregion

#region WinPE from the PC's own disk

function Get-BcdGuid {
    # The {GUID} in bcdedit /create's output ("The entry {...} was successfully created."), in any language.
    param([AllowEmptyString()][string]$Text)
    if ($Text -match '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}') { return $Matches[0] }
    $null
}

function Get-LocalBootCommands {
    <#
    .SYNOPSIS
        The bcdedit commands that start WinPE once from a boot.wim on the PC's own disk, as a RAM disk (UEFI).
        RamdiskId and LoaderId are the GUIDs bcdedit /create gave. Each item is one argument list.
    #>
    param(
        [Parameter(Mandatory)][string]$RamdiskId,
        [Parameter(Mandatory)][string]$LoaderId,
        [string]$Drive = 'C:',
        [string]$Folder = '\_ImagingBoot'
    )
    $wim = "ramdisk=[$Drive]$Folder\boot.wim,$RamdiskId"
    @(
        , @('/set', $RamdiskId, 'ramdisksdidevice', "partition=$Drive")
        , @('/set', $RamdiskId, 'ramdisksdipath', "$Folder\boot.sdi")
        , @('/set', $LoaderId, 'device', $wim)
        , @('/set', $LoaderId, 'osdevice', $wim)
        , @('/set', $LoaderId, 'path', '\windows\system32\boot\winload.efi')
        , @('/set', $LoaderId, 'systemroot', '\windows')
        , @('/set', $LoaderId, 'winpe', 'yes')
        , @('/set', $LoaderId, 'detecthal', 'yes')
        # One time only: the next restart after this one uses the normal boot order again.
        , @('/bootsequence', $LoaderId)
    )
}

function Get-LocalBootFolderAclArgs {
    # icacls arguments that leave C:\_ImagingBoot readable by Administrators and SYSTEM only: boot.wim holds the
    # answer file key (the network boot image has no WinPE password), so a user of the PC must not copy it.
    param([string]$Folder = 'C:\_ImagingBoot')
    @($Folder, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')
}

function Get-LocalBootCleanupCommand {
    # What the PC runs at its next Windows start (SYSTEM startup task): WinPE did not reimage it, so WinPE and its
    # boot entry go, and the task removes itself. A reimaged PC never runs it: its disk is erased.
    param([string]$BootEntry, [string]$Folder = 'C:\_ImagingBoot', [string]$TaskName = 'ImagingTool\RemoveImagingBoot')
    # No quotes: schtasks /TR keeps a quoted path badly in Windows PowerShell, and these paths have no spaces.
    $cmd = "rd /s /q $Folder"
    if ($BootEntry) { $cmd += " & bcdedit /delete $BootEntry /f" }
    "cmd.exe /c $cmd & schtasks /Delete /TN $TaskName /F"
}

#region Restart notice

# The tasks that restart the PC into WinPE and tell the people signed in to it. Windows' own shutdown /t notice
# ("You're about to be signed out") has only Close, so the console shows its own window with Reboot now.
$script:NoticeFolder = 'C:\_ImagingBoot\Notice'
$script:NoticeScriptPath = 'C:\_ImagingBoot\Notice\ReimageNotice.ps1'
$script:RestartTaskName = 'ImagingTool\ReimageRestart'
$script:NoticeTaskName = 'ImagingTool\ReimageNotice'
# SYSTEM and Administrators full control, signed-in users read and run: Reboot now runs it with schtasks /Run.
$script:RestartTaskSddl = 'D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)'

function Get-ReimageNoticeFolderAclArgs {
    # The notice script sits under C:\_ImagingBoot (removed with it) in a subfolder the users signed in can read.
    @($script:NoticeFolder, '/grant', '*S-1-5-32-545:(OI)(CI)RX')
}

function Get-ReimageRestartCommand {
    # What the SYSTEM restart task runs: closes the notice windows' task, then restarts at once (apps closed).
    "/c schtasks /Delete /TN $script:NoticeTaskName /F & shutdown.exe /r /t 0 /f /d p:4:1"
}

function New-TaskXml {
    <#
    .SYNOPSIS
        Task Scheduler XML (UTF-16, for schtasks /Create /XML): the frame the imaging tool's tasks share. Runs as SYSTEM
        (highest rights), or with -Users in the session of every signed-in user (BUILTIN\Users, their own rights).
        -Triggers: the <Triggers> content ('' = started on demand only). -Settings: extra <Settings> elements.
        -Arguments is escaped here.
    #>
    param(
        [Parameter(Mandatory)][string]$Description,
        [string]$Triggers = '',
        [switch]$Users,
        [string]$MultipleInstances = 'IgnoreNew',
        [Parameter(Mandatory)][string]$TimeLimit,       # ISO 8601: PT10M, PT2H, PT0S (none)
        [string[]]$Settings = @(),
        [Parameter(Mandatory)][string]$Command,
        [string]$Arguments = ''
    )
    $principal = if ($Users) { '<GroupId>S-1-5-32-545</GroupId><RunLevel>LeastPrivilege</RunLevel>' }
                 else { '<UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel>' }
    $trig = if ($Triggers) { "`r`n  <Triggers>`r`n    $($Triggers.Trim())`r`n  </Triggers>" } else { '' }
    $extra = (@($Settings) | ForEach-Object { "`r`n    $_" }) -join ''
    @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>$([Security.SecurityElement]::Escape($Description))</Description></RegistrationInfo>$trig
  <Principals>
    <Principal id="Author">$principal</Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>$MultipleInstances</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowStartOnDemand>true</AllowStartOnDemand>$extra
    <ExecutionTimeLimit>$TimeLimit</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>$([Security.SecurityElement]::Escape($Command))</Command><Arguments>$([Security.SecurityElement]::Escape($Arguments))</Arguments></Exec>
  </Actions>
</Task>
"@
}

function Get-ReimageRestartTaskXml {
    <#
    .SYNOPSIS
        Task Scheduler XML for the SYSTEM task that restarts the PC into WinPE. {START} and {END} are filled on the PC
        with its own clock (local time): it runs once at {START}, and deletes itself after {END} if Windows comes back.
    #>
    New-TaskXml -Description 'Restarts this PC into WinPE to reinstall Windows (imaging console).' `
        -Triggers '<TimeTrigger><StartBoundary>{START}</StartBoundary><EndBoundary>{END}</EndBoundary><Enabled>true</Enabled></TimeTrigger>' `
        -TimeLimit 'PT10M' -Settings '<StartWhenAvailable>true</StartWhenAvailable>', '<DeleteExpiredTaskAfter>PT0S</DeleteExpiredTaskAfter>' `
        -Command 'cmd.exe' -Arguments (Get-ReimageRestartCommand)
}

function Get-ReimageNoticeTaskXml {
    # Task Scheduler XML for the notice window: no trigger, started at once in the session of every user signed in
    # (group BUILTIN\Users, their own rights).
    # conhost --headless: on Windows 11 the default terminal (Windows Terminal) opens powershell.exe in a visible
    # window and ignores -WindowStyle Hidden (Patrick 2026-11-26: a PowerShell window showed with the notice).
    New-TaskXml -Description 'Tells the user this PC restarts to reinstall Windows (imaging console).' -Users -MultipleInstances 'Parallel' `
        -TimeLimit 'PT2H' -Command 'conhost.exe' `
        -Arguments "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $script:NoticeScriptPath"
}

function Get-ReimageNoticeScript {
    <#
    .SYNOPSIS
        The window the users signed in to the PC see: the message, a countdown, Reboot now and Close. {DEADLINE} is
        filled on the PC (UTC ticks of the restart). Reboot now runs the SYSTEM restart task, or restarts directly
        when it can't (users may restart a workstation). Close only hides the window: the PC still restarts on time.
    #>
    param([Parameter(Mandatory)][string]$Message)
    $msg = $Message -replace "'", "''"
    @"
`$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
`$deadline = [datetime]::new([int64]'{DEADLINE}', [DateTimeKind]::Utc)
`$font = New-Object Drawing.Font('Segoe UI', 10)
`$form = New-Object Windows.Forms.Form
`$form.Text = 'Windows is being reinstalled'
`$form.FormBorderStyle = 'FixedDialog'; `$form.MaximizeBox = `$false; `$form.MinimizeBox = `$false
`$form.StartPosition = 'CenterScreen'; `$form.TopMost = `$true; `$form.ShowInTaskbar = `$true
`$form.AutoSize = `$true; `$form.AutoSizeMode = 'GrowAndShrink'; `$form.Font = `$font
`$form.BackColor = [Drawing.Color]::White; `$form.Padding = New-Object Windows.Forms.Padding(8)
`$layout = New-Object Windows.Forms.TableLayoutPanel
`$layout.AutoSize = `$true; `$layout.ColumnCount = 1; `$layout.Dock = 'Fill'
`$title = New-Object Windows.Forms.Label
`$title.Text = 'This PC is about to restart'; `$title.AutoSize = `$true
`$title.Font = New-Object Drawing.Font('Segoe UI Semibold', 13); `$title.Margin = New-Object Windows.Forms.Padding(8, 8, 8, 4)
`$text = New-Object Windows.Forms.Label
`$text.Text = '$msg'; `$text.AutoSize = `$true; `$text.MaximumSize = New-Object Drawing.Size(420, 0)
`$text.Margin = New-Object Windows.Forms.Padding(8, 4, 8, 4)
`$count = New-Object Windows.Forms.Label
`$count.AutoSize = `$true; `$count.Margin = New-Object Windows.Forms.Padding(8, 4, 8, 12); `$count.ForeColor = [Drawing.Color]::DimGray
`$buttons = New-Object Windows.Forms.FlowLayoutPanel
`$buttons.AutoSize = `$true; `$buttons.FlowDirection = 'RightToLeft'; `$buttons.Dock = 'Fill'
`$close = New-Object Windows.Forms.Button
`$close.Text = 'Close'; `$close.AutoSize = `$true; `$close.MinimumSize = New-Object Drawing.Size(100, 32)
`$reboot = New-Object Windows.Forms.Button
`$reboot.Text = 'Reboot now'; `$reboot.AutoSize = `$true; `$reboot.MinimumSize = New-Object Drawing.Size(120, 32)
`$buttons.Controls.AddRange(@(`$close, `$reboot))
`$layout.Controls.AddRange(@(`$title, `$text, `$count, `$buttons))
`$form.Controls.Add(`$layout)
`$form.AcceptButton = `$reboot; `$form.CancelButton = `$close
`$showLeft = {
    `$left = `$deadline - [datetime]::UtcNow
    if (`$left.TotalSeconds -le 0) { `$count.Text = 'Restarting now...'; return }
    `$count.Text = 'Save your work. It restarts by itself in {0}:{1:00}.' -f [int][math]::Floor(`$left.TotalMinutes), `$left.Seconds
}
& `$showLeft
`$timer = New-Object Windows.Forms.Timer
`$timer.Interval = 1000
`$timer.Add_Tick(`$showLeft)
`$timer.Start()
`$close.Add_Click({ `$form.Close() })
`$reboot.Add_Click({
    `$reboot.Enabled = `$false; `$close.Enabled = `$false
    `$timer.Stop(); `$count.Text = 'Restarting now...'; `$form.Refresh()
    & schtasks.exe /Run /TN '$script:RestartTaskName' 2>&1 | Out-Null
    # Users may restart a workstation themselves when the task can't be run.
    if (`$LASTEXITCODE -ne 0) {
        & shutdown.exe /r /t 0 /f /d p:4:1 2>&1 | Out-Null
    }
    if (`$LASTEXITCODE -ne 0) {
        `$close.Enabled = `$true; `$timer.Start()
        `$text.Text = 'This PC could not restart now. It restarts by itself when the time is up.'
    }
})
[void]`$form.ShowDialog()
`$timer.Stop()
"@
}

#endregion

function Invoke-LocalDiskBoot {
    <#
    .SYNOPSIS
        Copies boot.wim to C:\_ImagingBoot on a running PC (PowerShell remoting, or the admin share), adds a one-time
        RAM disk boot entry for it, suspends BitLocker for one restart (the boot manager must read C:), and restarts
        it. On a failure before the restart, the boot entries are removed again and the PC is left as it was.
    #>
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$BootWim,
        [pscredential]$Credential,
        [ValidateSet('WinRM', 'Smb', 'Local')][string]$Method = 'WinRM',
        [int]$DelaySeconds = 60,
        [string]$Message = 'IT is reinstalling Windows on this PC. Save your work: it restarts shortly.',
        [scriptblock]$OnStage = { }
    )
    if (-not (Test-Path -LiteralPath $BootWim)) { throw "No network boot image at $BootWim." }
    $ch = Open-RemoteChannel -ComputerName $ComputerName -Credential $Credential -Method $Method
    $created = @()
    try {
        & $OnStage 'copy'
        Invoke-RemoteChannel -Channel $ch -ArgumentList (, (Get-LocalBootFolderAclArgs)) -ScriptBlock {
            param($AclArgs)
            New-Item -ItemType Directory -Path 'C:\_ImagingBoot' -Force | Out-Null
            # Admins and SYSTEM only, before boot.wim (with the answer file key) is copied in.
            # [string[]]: over the admin share a list arrives as an ArrayList.
            $o = & icacls.exe ([string[]]$AclArgs) 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Could not limit C:\_ImagingBoot to administrators: $o" }
        } | Out-Null
        Copy-ToRemoteChannel -Channel $ch -Path $BootWim -Destination 'C:\_ImagingBoot\boot.wim'
        & $OnStage 'bootentry'
        $out = @(Invoke-RemoteChannel -Channel $ch -ScriptBlock {
            $sdi = 'C:\Windows\Boot\DVD\EFI\boot.sdi'
            if (-not (Test-Path $sdi)) { throw "$sdi is missing on this PC." }
            Copy-Item $sdi 'C:\_ImagingBoot\boot.sdi' -Force
            $ram = (& bcdedit.exe /create /d 'Imaging RAM disk' /device) -join ' '
            $ldr = (& bcdedit.exe /create /d 'Reinstall Windows (WinPE)' /application osloader) -join ' '
            @($ram, $ldr)
        })
        $ramId = Get-BcdGuid $out[0]; $loaderId = Get-BcdGuid $out[1]
        $created = @($ramId, $loaderId | Where-Object { $_ })
        if (-not $ramId -or -not $loaderId) { throw "bcdedit could not create the boot entries: $($out -join ' | ')" }
        $steps = Get-LocalBootCommands -RamdiskId $ramId -LoaderId $loaderId
        $cleanup = Get-LocalBootCleanupCommand -BootEntry $loaderId
        & $OnStage 'restart'
        $notice = [pscustomobject]@{
            Folder = $script:NoticeFolder; FolderAcl = @(Get-ReimageNoticeFolderAclArgs); ScriptPath = $script:NoticeScriptPath
            Script = Get-ReimageNoticeScript -Message $Message; NoticeXml = Get-ReimageNoticeTaskXml
            RestartXml = Get-ReimageRestartTaskXml; RestartSddl = $script:RestartTaskSddl
        }
        Invoke-RemoteChannel -Channel $ch -ArgumentList $steps, $DelaySeconds, $Message, $cleanup, $notice -ScriptBlock {
            param($Steps, $Delay, $Message, $Cleanup, $Notice)
            foreach ($a in $Steps) {
                $o = & bcdedit.exe ([string[]]$a) 2>&1
                if ($LASTEXITCODE -ne 0) { throw "bcdedit $($a -join ' ') failed: $o" }
            }
            # If WinPE does not reimage the PC and Windows starts again, this removes WinPE and its boot entry.
            $o = & schtasks.exe /Create /TN 'ImagingTool\RemoveImagingBoot' /TR $Cleanup /SC ONSTART /RU SYSTEM /RL HIGHEST /F 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Could not create the cleanup task: $o" }
            # With BitLocker on, the changed boot would ask for the recovery key. One restart without it; the deploy
            # erases the disk anyway.
            $bl = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction SilentlyContinue
            if ($bl -and $bl.ProtectionStatus -eq 'On') { Suspend-BitLocker -MountPoint 'C:' -RebootCount 1 | Out-Null }
            # The restart: a SYSTEM task at the time, and a window with Reboot now and Close for each user signed in
            # (Windows' own shutdown /t notice has only Close). Old way if the task can't be made.
            $at = (Get-Date).AddSeconds($Delay)
            $inv = [Globalization.CultureInfo]::InvariantCulture
            $scheduled = $false
            try {
                $svc = New-Object -ComObject Schedule.Service
                $svc.Connect()
                try { $folder = $svc.GetFolder('\ImagingTool') } catch { $folder = $svc.GetFolder('\').CreateFolder('ImagingTool') }
                $xml = $Notice.RestartXml.Replace('{START}', $at.ToString("yyyy-MM-dd'T'HH:mm:ss", $inv)).Replace('{END}', $at.AddHours(1).ToString("yyyy-MM-dd'T'HH:mm:ss", $inv))
                # 6 = create or update, 5 = service account (SYSTEM).
                [void]$folder.RegisterTask('ReimageRestart', $xml, 6, $null, $null, 5, $Notice.RestartSddl)
                $scheduled = $true
                try {
                    New-Item -ItemType Directory -Path $Notice.Folder -Force | Out-Null
                    & icacls.exe ([string[]]$Notice.FolderAcl) 2>&1 | Out-Null
                    $text = $Notice.Script.Replace('{DEADLINE}', "$($at.ToUniversalTime().Ticks)")
                    [IO.File]::WriteAllText($Notice.ScriptPath, $text, (New-Object Text.UTF8Encoding $true))
                    # 4 = group: runs in the session of each user signed in.
                    $task = $folder.RegisterTask('ReimageNotice', $Notice.NoticeXml, 6, $null, $null, 4, $null)
                    [void]$task.Run($null)
                } catch { }    # no window: the PC still restarts on time
            } catch { }
            if (-not $scheduled) {
                # /d p:4:1 = planned, application installation. A delay over 0 also closes the apps that are open.
                & shutdown.exe /r /t $Delay /c $Message /d p:4:1
                if ($LASTEXITCODE -ne 0) { throw "shutdown.exe failed (exit $LASTEXITCODE)." }
            }
        } | Out-Null
        $created = @()
        [pscustomobject]@{ ComputerName = $ComputerName; BootEntry = $loaderId; Method = $Method }
    } catch {
        $err = $_
        try {
            Invoke-RemoteChannel -Channel $ch -ArgumentList (, $created) -ScriptBlock {
                param($Ids)
                foreach ($id in $Ids) { try { & bcdedit.exe /delete $id /f 2>&1 | Out-Null } catch { } }
                foreach ($t in 'RemoveImagingBoot', 'ReimageRestart', 'ReimageNotice') { try { & schtasks.exe /Delete /TN "ImagingTool\$t" /F 2>&1 | Out-Null } catch { } }
                Remove-Item 'C:\_ImagingBoot' -Recurse -Force -ErrorAction SilentlyContinue
            } | Out-Null
        } catch { }
        throw $err
    } finally { Close-RemoteChannel $ch }
}

#endregion

#region Console checks

function Get-NetworkBootImage {
    # The network boot image the Computers tab starts on PCs: <content root>\Boot\boot.wim, and what its build wrote
    # next to it (boot.json: when, and which share it maps).
    param([Parameter(Mandatory)][string]$ContentRoot)
    $wim = Join-ContentPath $ContentRoot 'Boot\boot.wim'
    $info = $null
    try { $info = Get-Content -Raw -LiteralPath (Join-ContentPath $ContentRoot 'Boot\boot.json') -ErrorAction Stop | ConvertFrom-Json } catch { }
    $exists = Test-Path -LiteralPath $wim
    [pscustomobject]@{
        Path   = $wim
        Exists = $exists
        Built  = if ($info -and $info.built) { "$($info.built)" } elseif ($exists) { (Get-Item -LiteralPath $wim).LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { '' }
        Share  = if ($info) { "$($info.share)" } else { '' }
    }
}

function Get-RemoteReimageProblems {
    # What stops a reimage from the Computers tab, before any PC is touched. Settings: the content root's
    # deploy-settings.json. Boot: Get-NetworkBootImage.
    # The network boot image is not one: Reimage builds it first when Get-NetworkBootRebuildReason says so.
    param([Parameter(Mandatory)]$Settings, $Boot)
    Get-DeployShareProblems -Settings $Settings -Why 'The PCs load the image from there.'
}

function Get-NetworkBootRebuildReason {
    <#
    .SYNOPSIS
        Why the network boot image must be built (again) before a reimage, in a few words, or $null when it is ready:
        there is none, it maps another share, it was built with an older version of the tool (-Stale, the
        message of Get-StaleBootImageMessage) or before the deploy settings were last saved (-SettingsNewer: WinPE
        reads them from the boot image). Reimage then builds it first, so there is no button for it.
    #>
    param([Parameter(Mandatory)]$Settings, [Parameter(Mandatory)]$Boot, [string]$Stale, [switch]$SettingsNewer)
    $share = "$($Settings.share.path)".Trim()
    if (-not $Boot.Exists) { return 'there is none yet' }
    if ($share -and $Boot.Share -and $Boot.Share -ne $share) { return "it maps $($Boot.Share), but the share is now $share" }
    if ($Stale) { return 'it was built with an older version of the tool' }
    if ($SettingsNewer) { return 'the deploy settings changed since it was built' }
    $null
}

#endregion

function Test-WinRMSignInError {
    # WinRM answered but would not sign in from this PC: it is outside the domain (no TrustedHosts, no Kerberos).
    param([AllowEmptyString()][string]$Message)
    $Message -match '(?i)TrustedHosts|cannot be authenticated|workgroup|0x8009030e|0x80090311|0x80090322|Kerberos'
}

function Get-RemotingProblemText {
    <#
    .SYNOPSIS
        One short line for the progress window from a PowerShell remoting error, saying what to do. The whole error
        goes to the log. WinRM's messages are long and the same in every language only by their error names.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Message, [string]$Account,
        # A PC outside the domain, signed in to with its own local account.
        [switch]$Local)
    $who = if ($Account) { $Account } else { 'this account' }
    if ($Local -and $Message -match '(?i)Access is denied|Acc.s refus|0x80070005|AccessDenied') {
        return "$who can't get admin rights on it over the network: use its built-in Administrator, or allow remote admin for local accounts there (see the log)"
    }
    if ($Message -match '(?i)TrustedHosts|cannot be authenticated|workgroup|0x8009030e|0x80090311') {
        return "This console PC can't sign in to it over WinRM (the console PC is not in the domain?): run the console on a domain PC, or add the PCs to WinRM TrustedHosts on this one (see the log)"
    }
    if ($Message -match '(?i)Access is denied|Acc.s refus|0x80070005|AccessDenied') {
        return "$who is not an administrator on it: untick Use the Deploy Settings account and use an admin account, or add $who to its Administrators"
    }
    if ($Message -match '(?i)user name or password is incorrect|logon failure|0x8007052e') {
        return "Wrong password for $who"
    }
    if ($Message -match '(?i)WinRM cannot complete|cannot connect|ERROR_WINRM|0x80338012|network path') {
        return 'WinRM does not answer on it: turn on PowerShell remoting there (Enable-PSRemoting -Force, or the Group Policy in the log)'
    }
    $line = @("$Message" -split "`r?`n" | Where-Object { $_.Trim() })
    if ($line) { $line[0].Trim() } else { 'PowerShell remoting failed' }
}

function Read-ReimageTargets {
    <#
    .SYNOPSIS
        The PCs the console's Computers tab hands to Start-RemoteReimage.ps1: a JSON list of { name, address, ou }.
    .DESCRIPTION
        Windows PowerShell 5.1's ConvertFrom-Json returns a JSON list as ONE object (the whole array), so
        @(... | ConvertFrom-Json) gave a list holding a list. $t.address on that inner array then found the array's own
        Address() method instead of the property, and the first reimage tried to reach a PC named
        "System.Object&, mscorlib ... Address(int )". Piping through ForEach-Object unrolls the array in 5.1 and 7.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $text = [IO.File]::ReadAllText($Path)
    @($text | ConvertFrom-Json | ForEach-Object { $_ } | ForEach-Object {
        $name = "$($_.name)".Trim()
        if (-not $name) { return }
        $address = if ($_.PSObject.Properties['address'] -and "$($_.address)".Trim()) { "$($_.address)".Trim() } else { $name }
        $ou = if ($_.PSObject.Properties['ou']) { "$($_.ou)".Trim() } else { '' }
        # local: not in Active Directory (found by IP); credentialFile: its own local admin account (Export-Clixml).
        $local = [bool]($_.PSObject.Properties['local'] -and $_.local)
        $credFile = if ($_.PSObject.Properties['credentialFile']) { "$($_.credentialFile)".Trim() } else { '' }
        [pscustomobject]@{ name = $name.ToUpperInvariant(); address = $address; ou = $(if ($local) { '' } else { $ou }); local = $local; credentialFile = $credFile }
    })
}

function Get-ReimageTargetList {
    # The PCs Install-RemoteAgent.ps1 and Start-RemoteReimage.ps1 work on: -TargetsFile (from the console, deleted once
    # read) plus -Computers, names or addresses (from the console as one comma-separated string).
    param([string]$TargetsFile, [string[]]$Computers)
    $targets = @()
    if ($TargetsFile) {
        try { $targets = @(Read-ReimageTargets -Path $TargetsFile) } finally { Remove-Item -LiteralPath $TargetsFile -Force -ErrorAction SilentlyContinue }
    }
    foreach ($c in @($Computers | ForEach-Object { "$_" -split ',' } | ForEach-Object Trim | Where-Object { $_ })) {
        $targets += [pscustomobject]@{ name = ($c -split '\.')[0].ToUpperInvariant(); address = $c; ou = '' }
    }
    $targets
}

Export-ModuleMember -Function Get-ReimageTargetList, New-TaskXml, Get-ReimageNoticeScript, Get-ReimageNoticeTaskXml, Get-ReimageRestartTaskXml, Get-ReimageRestartCommand, Get-ReimageNoticeFolderAclArgs, Get-RemotingProblemText, Test-WinRMSignInError, Read-ReimageTargets, Test-UsableSerial, ConvertTo-SerialKey, New-ReimageJob, Get-ReimageKeptName, Test-JobExpired, Get-ReimageJob, Remove-ReimageJob, Get-ReimageStartTime, Format-ReimageStartTime,
    Receive-ReimageJob, Get-StartedJob, Get-ReimageRenames, Get-ReimageStates, Find-ReimageJobByName, Get-RemoteOnlineState, Wait-PortProbes, Get-OnlineSummaryText, New-NbstatRequest, ConvertFrom-NbstatResponse, Get-NetBiosComputerNames,
    Select-ComputerAddress, Find-ComputerOnLocalNetwork, ConvertTo-AdminSharePath, Get-RemoteRunnerScript, Get-RemoteServiceArgs, Open-RemoteChannel, Close-RemoteChannel, Invoke-RemoteChannel, Copy-ToRemoteChannel, Invoke-WmiChannel, Split-WmiText, Get-WmiBootstrapScript, Get-WmiProblemText,
    Test-RemoteTarget, Get-BcdGuid, Get-LocalBootCommands, Get-LocalBootFolderAclArgs, Get-LocalBootCleanupCommand, Invoke-LocalDiskBoot, Get-NetworkBootImage, Get-RemoteReimageProblems, Get-NetworkBootRebuildReason
