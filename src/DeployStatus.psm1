# Deployment status reporting for the dashboard.
# Deploy-Image.ps1 (WinPE) and FirstBoot.ps1 (the new Windows) write Status\<id>.log: a summary, the status record
# and a live copy of the log in one file; the console reads it. PowerShell 5.1 compatible, no UI code, so it can be tested without Windows.
# Reporting is best effort: a failed write is a warning and never stops a deployment.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

$script:Folder   = $null   # where this deployment's status is written
$script:Record   = $null   # the status record, kept in memory and rewritten on each update
$script:LogPaths = @()     # logs concatenated into the log part of Status\<id>.log
$script:Warned   = $false
$script:LocalPath = $null  # this PC's own copy for the progress window in WinPE (DeployProgress.psm1), kept even without a dashboard
$script:Local     = $null

#region The status file (one per PC)

# Status\<id>.log, one file per PC (Patrick, 2026-12-22: one file, not a .json and a .log, and people read it):
# a few summary lines, the record the console reads (one line of JSON between the two markers) and the whole
# deploy log. Older sticks and agents write Status\<id>.json and a plain <id>.log; those are still read, and the
# console merges a finished pair into one file (Convert-OldDeployStatus).
$script:StatusMarker = '--- status (read by the console, do not edit) ---'
$script:LogMarker    = '--- log ---'

function ConvertTo-StatusFileName([string]$Id) { $Id.Trim() -replace '[\\/:*?"<>|\s]', '_' }

function Get-StatusFilePath {
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Id)
    [IO.Path]::Combine($Folder, (ConvertTo-StatusFileName $Id) + '.log')
}

function Format-StatusText {
    # The status file's text: summary lines for people, the record, the log.
    param([Parameter(Mandatory)]$Record, [AllowEmptyString()][AllowNull()][string]$Log)
    $r = if ($Record -is [Collections.IDictionary]) { [pscustomobject]$Record } else { $Record }
    $get = { param($n) $p = $r.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value) { "$($p.Value)".Trim() } else { '' } }
    $time = { param($n) $t = ConvertFrom-IsoTime $r.PSObject.Properties[$n].Value -Local; if ($t) { $t } }
    $name = if (& $get 'computerName') { & $get 'computerName' } else { & $get 'serial' }
    $model = (@((& $get 'maker'), (& $get 'model')) | Where-Object { $_ }) -join ' '
    $lines = @((@($name, $model, (& $get 'state')) | Where-Object { $_ }) -join ' - ')
    $started = if ($r.PSObject.Properties['started']) { & $time 'started' }
    $finished = if ($r.PSObject.Properties['finished']) { & $time 'finished' }
    if ($started -and $finished) {
        $lines += 'Started {0:yyyy-MM-dd HH:mm}, finished {1:yyyy-MM-dd HH:mm} ({2})' -f $started, $finished, (Format-Duration ($finished - $started))
    } elseif ($started) {
        $now = & $get 'step'
        # The step often already says its percent ('Applying the image (50 %)').
        $pct = & $get 'percent'
        $lines += ('Started {0:yyyy-MM-dd HH:mm}' -f $started) + $(if ($now) { ", now: $now" + $(if ($pct -and $now -notmatch '%') { " ($pct %)" }) })
    }
    $what = @(
        if (& $get 'answerFile') { "Template $(& $get 'answerFile')" }
        if (& $get 'image') { "image $(& $get 'image')" }
        if (& $get 'driverPack') { "drivers $(& $get 'driverPack')" }
    )
    if ($what) { $lines += $what -join ', ' }
    $warnings = @(@(if ($r.PSObject.Properties['warnings']) { $r.warnings }) | Where-Object { $_ })
    $lines += 'Warnings: ' + $(if ($warnings) { $warnings -join '; ' } else { 'none' })
    $json = ConvertTo-Json -InputObject $r -Depth 8 -Compress
    $text = (@($lines) + $script:StatusMarker + $json + $script:LogMarker) -join "`r`n"
    $text + "`r`n" + "$Log"
}

function ConvertFrom-StatusText {
    # The record and the log in a status file's text, or $null when it is not one (an older plain <id>.log).
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if (-not $Text) { return $null }
    $s = $Text.IndexOf($script:StatusMarker)
    if ($s -lt 0) { return $null }
    $from = $s + $script:StatusMarker.Length
    $e = $Text.IndexOf("`n" + $script:LogMarker, $from)
    if ($e -lt 0) { return $null }
    $record = try { $Text.Substring($from, $e - $from).Trim() | ConvertFrom-Json -ErrorAction Stop } catch { $null }
    if (-not $record) { return $null }
    $log = $Text.Substring($e + 1 + $script:LogMarker.Length).TrimStart("`r").TrimStart("`n")
    [pscustomobject]@{ Record = $record; Log = $log }
}

function Read-StatusFile {
    # A status file's record and log ($null for a plain log). -RecordOnly stops at the log, so the Dashboard, which
    # polls every few seconds, does not read a long log each time. IO errors are thrown (FileNotFoundException).
    param([Parameter(Mandatory)][string]$Path, [switch]$RecordOnly)
    $fs = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = [IO.StreamReader]::new($fs, $true)
        if (-not $RecordOnly) { $text = $reader.ReadToEnd() }
        else {
            $sb = [Text.StringBuilder]::new()
            for ($n = 0; $n -lt 40; $n++) {
                $line = $reader.ReadLine()
                if ($null -eq $line) { return $null }
                [void]$sb.Append($line).Append("`n")
                if ($line -eq $script:LogMarker) { break }
            }
            $text = $sb.ToString()
        }
    } finally { $fs.Dispose() }
    ConvertFrom-StatusText $text
}

function Read-DeployStatusRecord {
    # This PC's record and log: Status\<id>.log, else an older writer's <id>.json with its plain <id>.log.
    # Throws FileNotFoundException when the PC has neither (DirectoryNotFoundException when the folder is gone).
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Id)
    $path = Get-StatusFilePath -Folder $Folder -Id $Id
    $json = [IO.Path]::ChangeExtension($path, '.json')
    if ([IO.File]::Exists($json)) {
        # Newer writers delete the .json, so one that is there was written last: an older stick deploying this PC.
        $record = [IO.File]::ReadAllText($json) | ConvertFrom-Json -ErrorAction Stop
        $log = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) } else { '' }
        $merged = ConvertFrom-StatusText $log
        if ($merged) { $log = $merged.Log }
        return [pscustomobject]@{ Record = $record; Log = $log; Path = $path }
    }
    $s = Read-StatusFile -Path $path
    if (-not $s) { throw [IO.FileNotFoundException]::new("$path holds no status record.", $path) }
    [pscustomobject]@{ Record = $s.Record; Log = $s.Log; Path = $path }
}

function Save-DeployStatusFile {
    # Writes Status\<id>.log (staged and swapped in, so a reader never sees half of it) and removes an older
    # writer's <id>.json for the same PC, which this file replaces.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)]$Record,
          [AllowEmptyString()][AllowNull()][string]$Log, [switch]$NoBom)
    $path = Get-StatusFilePath -Folder $Folder -Id $Id
    Save-AtomicTextFile -Path $path -Text (Format-StatusText -Record $Record -Log $Log) -NoBom:$NoBom
    $old = [IO.Path]::ChangeExtension($path, '.json')
    # Left there it would be read first (it looks newer), so a failure to delete it is reported.
    if ([IO.File]::Exists($old)) { [IO.File]::Delete($old) }
    $path
}

function Add-StatusLogLines {
    # A log with -Lines added at the end.
    param([AllowEmptyString()][AllowNull()][string]$Log, [string[]]$Lines)
    $add = @($Lines | Where-Object { $_ })
    if (-not $add) { return "$Log" }
    $head = "$Log".TrimEnd("`r", "`n")
    ((@(if ($head) { $head }) + $add) -join "`r`n") + "`r`n"
}

#endregion

#region Writing (WinPE and first boot)

function Get-StatusId {
    # The BIOS serial names the files; a redeployed PC replaces its previous status. Placeholder serials
    # (blank, "To Be Filled By O.E.M.", "System Serial Number", "Default string") fall back to the MAC address.
    param([string]$Serial, [string]$MacAddress)
    $s = if ($Serial) { $Serial.Trim() } else { '' }
    if (-not (Test-HardwareSerial $s)) {
        $s = if ($MacAddress) { 'MAC-' + ($MacAddress -replace '[:-]', '') } else { 'PC-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
    }
    $safe = $s -replace '[\\/:*?"<>|\s]', '_'
    if ($safe -ne $s) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $safe += '-' + ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($s.ToUpperInvariant())), 0, 8) -replace '-', '') }
        finally { $sha.Dispose() }
    }
    $safe
}

function Get-RealSharePath([string]$Path) {
    # The share from deploy-settings.json, or '' for none or the shipped example (\\deploy-server\Deploy), which
    # points at no real server: a content root nobody has set up yet keeps its status in <content root>\Status.
    $p = "$Path".Trim().TrimEnd('\')
    if ($p -match '^\\\\(deploy-server|server|yourserver)\\') { return '' }
    $p
}

function Resolve-StatusTarget {
    # Works out where WinPE writes status and which UNC path, if any, the new Windows can report to at first boot.
    # With a share in the settings every deploy reports to <share>\Status, USB deploys too (mapped as R:; when the
    # share can't be reached, Deploy-Image keeps the status on the stick). Without a share: <content root>\Status.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$SharePath   # deploy-settings share.path
    )
    # Z: is where Find-ContentRoot maps the share.
    $onShare = $SharePath -and $ContentRoot.TrimEnd('\') -eq 'Z:'
    $realShare = Get-RealSharePath $SharePath
    if ($realShare -and -not $onShare) {
        $report = $realShare + '\Status'
        return [pscustomobject]@{ Local = 'R:\'; Map = $report; Unc = $report }
    }
    [pscustomobject]@{
        Local = $ContentRoot.TrimEnd('\') + '\Status'   # a WinPE path; string-built so tests run off Windows
        Map   = $null
        Unc   = if ($onShare) { $SharePath.TrimEnd('\') + '\Status' } else { $null }
    }
}

function New-StatusRecord {
    # The fields the dashboard record and the local progress file share, so they are typed once. -First goes in
    # front (the id), -Extra after the shared ones.
    param($Identity, $First = [ordered]@{}, $Extra = [ordered]@{})
    $now = (Get-Date).ToString('o')
    $r = [ordered]@{}
    foreach ($k in $First.Keys) { $r[$k] = $First[$k] }
    $r.computerName = ''
    $r.serial       = "$($Identity.Serial)"
    $r.maker        = "$($Identity.Maker)"
    $r.model        = "$($Identity.Model)"
    $r.sku          = "$($Identity.Sku)"
    $r.machineType  = "$($Identity.MachineType)"
    $r.answerFile   = ''
    $r.image        = ''
    $r.driverPack   = ''
    $r.driverStatus = ''
    $r.state        = 'Running'
    $r.phase        = 'WinPE'
    $r.step         = 'Starting'
    $r.percent      = 0
    $r.message      = ''
    foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] }
    $r.started      = $now
    $r.updated      = $now
    $r.finished     = $null
    $r.warnings     = @()
    $r
}

function Start-DeployStatus {
    # Begins reporting for this PC. Returns the status id.
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)]$Identity,     # Get-HardwareIdentity
        [string]$MacAddress,
        [string]$IpAddress,
        [datetime]$Started = (Get-Date),
        [string[]]$LogPath = @('X:\Windows\Temp\Deploy.log')
    )
    $script:Folder = $Folder
    $script:LogPaths = $LogPath
    $script:Record = New-StatusRecord -Identity $Identity -First ([ordered]@{ id = Get-StatusId -Serial $Identity.Serial -MacAddress $MacAddress }) `
        -Extra ([ordered]@{ macAddress = $MacAddress; ipAddress = $IpAddress; logFile = '' })
    $script:Record.started = $Started.ToString('o')
    try { New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop | Out-Null } catch { Write-StatusWarning $_ }
    Save-DeployStatus
    $script:Record.id
}

function Test-StatusGeneration($Record, $Deploy) {
    # Older clients did not supply a generation. Never let such a retry
    # overwrite a new deployment in progress.
    if (-not $Deploy) { return $true }
    $started = ConvertFrom-IsoTime $Record.started
    $expected = ConvertFrom-IsoTime $Deploy.started
    if ($expected -and $started) { return $started.ToUniversalTime() -eq $expected.ToUniversalTime() }
    if ($Record.state -eq 'Running') { return $false }
    $finished = ConvertFrom-IsoTime $Deploy.finished
    -not ($started -and $finished -and $started -gt $finished)
}

function Resume-DeployStatus {
    # Picks up the record WinPE wrote, at first boot. Returns $false when the status folder cannot be reached.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Id, [string[]]$LogPath = @(), $Deploy)
    $script:Folder = $Folder
    $script:LogPaths = $LogPath
    try {
        $saved = (Read-DeployStatusRecord -Folder $Folder -Id $Id).Record
        if (-not (Test-StatusGeneration $saved $Deploy)) { return $false }
        $script:Record = [ordered]@{}
        foreach ($p in $saved.PSObject.Properties) { $script:Record[$p.Name] = $p.Value }
        $script:Record.warnings = @($saved.warnings | Where-Object { $_ })
        $true
    } catch { Write-StatusWarning $_; $false }
}

function Set-DeployStatus {
    # Updates the record and rewrites the status and live log. Any field of the record can be set through -Fields.
    # The local progress file (Start-LocalProgress) gets every update too; -LocalOnly updates only that one, for
    # changes the dashboard does not need, such as each second of a countdown.
    param(
        [string]$Step,
        [Nullable[int]]$Percent,
        [ValidateSet('Running', 'Succeeded', 'Warning', 'Failed', 'Cancelled')][string]$State,
        [string]$Phase,
        [string]$Message,
        [string]$Warning,       # appended to the warnings list; the deployment finishes as Warning instead of Succeeded
        [hashtable]$Fields = @{},
        [switch]$LocalOnly,
        [switch]$PreserveFinished
    )
    $update = @{}
    foreach ($k in $PSBoundParameters.Keys) { if ($k -ne 'LocalOnly') { $update[$k] = $PSBoundParameters[$k] } }
    if ($script:Local) {
        Update-StatusRecord -Record $script:Local @update
        Save-LocalProgress
    }
    if ($LocalOnly -or -not $script:Record) { return }
    Update-StatusRecord -Record $script:Record @update
    Save-DeployStatus
}

function Update-StatusRecord {
    param(
        [Parameter(Mandatory)]$Record,
        [string]$Step,
        [Nullable[int]]$Percent,
        [string]$State,
        [string]$Phase,
        [string]$Message,
        [string]$Warning,
        [hashtable]$Fields = @{},
        [switch]$PreserveFinished
    )
    if ($Step)    { $Record.step = $Step }
    if ($null -ne $Percent) { $Record.percent = [Math]::Max(0, [Math]::Min(100, [int]$Percent)) }
    if ($Phase)   { $Record.phase = $Phase }
    if ($PSBoundParameters.ContainsKey('Message')) { $Record.message = $Message }
    if ($Warning) { $Record.warnings = @($Record.warnings) + $Warning }
    foreach ($k in $Fields.Keys) { $Record[$k] = $Fields[$k] }
    if ($State) {
        if ($State -eq 'Succeeded' -and @($Record.warnings).Count) { $State = 'Warning' }
        $Record.state = $State
        if ($State -ne 'Running' -and (-not $PreserveFinished -or -not $Record.finished)) { $Record.finished = (Get-Date).ToString('o') }
    }
    $Record.updated = (Get-Date).ToString('o')
}

function Start-LocalProgress {
    # Starts the progress file that the window on this PC's screen reads (DeployProgressWindow.ps1). Unlike the
    # dashboard record it needs no share, so it is written for every deployment.
    param(
        [Parameter(Mandatory)][string]$Path,
        $Identity
    )
    $script:LocalPath = $Path
    $script:Local = New-StatusRecord -Identity $Identity `
        -Extra ([ordered]@{ countdown = 0; whenDone = ''; removeMedia = 0; removableMedia = $false })
    Remove-Item -LiteralPath (Get-ProgressCancelPath $Path) -Force -ErrorAction SilentlyContinue
    Save-LocalProgress
}

function Save-LocalProgress {
    if (-not $script:LocalPath -or -not $script:Local) { return }
    try {
        Save-JsonFile -Path $script:LocalPath -InputObject ([pscustomobject]$script:Local) -Depth 6
    } catch { }   # the window just shows the previous step
}

function Get-ProgressCancelPath([string]$Path) { "$Path.cancel" }

function Receive-ProgressCancel {
    # True once when the progress window asked to stop the countdown (its "Change settings" button writes the file).
    if (-not $script:LocalPath) { return $false }
    $flag = Get-ProgressCancelPath $script:LocalPath
    if (-not (Test-Path -LiteralPath $flag)) { return $false }
    Remove-Item -LiteralPath $flag -Force -ErrorAction SilentlyContinue
    $true
}

function Set-DeployCheckResult {
    # Records post-deploy check results (PostDeployChecks.psm1) on the status. Failed or warned checks become one warning,
    # replaced on a re-run, so a deployment that finished as Warning only because of its checks goes back to Succeeded once they pass.
    param([Parameter(Mandatory)][object[]]$Results, [Parameter(Mandatory)]$Summary, [string]$Warning)
    if (-not $script:Record) { return }
    $script:Record.warnings = @(@($script:Record.warnings) | Where-Object { $_ -and "$_" -notlike 'Post-deploy checks:*' })
    if ($Warning) { $script:Record.warnings = @($script:Record.warnings) + $Warning }
    $fields = @{ checks = @($Results); checkResult = $Summary.Result; checkSummary = $Summary.Text; checked = (Get-Date).ToString('o') }
    if ($script:Record.state -in 'Succeeded', 'Warning') {
        Set-DeployStatus -State Succeeded -Fields $fields -PreserveFinished
    } else {
        Set-DeployStatus -Fields $fields
    }
}

function Save-DeployStatus {
    if (-not $script:Folder -or -not $script:Record) { return }
    try {
        $text = @(foreach ($log in $script:LogPaths) {
            if (Test-Path -LiteralPath $log) { [IO.File]::ReadAllText($log) }    # ReadAllText shares the file with the writer
        })
        $logText = if ($text) { ($text -join [Environment]::NewLine) + [Environment]::NewLine } else { '' }
        # One file, staged then swapped in, so the console never reads a half-written one.
        $null = Save-DeployStatusFile -Folder $script:Folder -Id $script:Record.id -Record ([pscustomobject]$script:Record) -Log $logText
    } catch { Write-StatusWarning $_ }
}

function Write-StatusWarning($ErrorRecord) {
    # Once per session, so an unreachable share does not flood the log.
    if ($script:Warned) { return }
    $script:Warned = $true
    Write-Warning "Status reporting to $($script:Folder) failed: $($ErrorRecord.Exception.Message). The deployment continues."
}

function Get-PrimaryNetworkAddress {
    # MAC and IPv4 of the first adapter with an address, for the dashboard. WinPE has WMI, so this works there too.
    try {
        $nic = Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True' -ErrorAction Stop |
            Where-Object { $_.IPAddress } | Select-Object -First 1
        if ($nic) {
            return [pscustomobject]@{ MacAddress = $nic.MACAddress; IpAddress = @($nic.IPAddress | Where-Object { $_ -match '^\d+\.' })[0] }
        }
    } catch { }
    [pscustomobject]@{ MacAddress = $null; IpAddress = $null }
}

#endregion

#region Reading (console)

function Get-StatusFolder {
    # The console reads from <share>\Status when deploy-settings has a share (every deploy reports there),
    # otherwise <content root>\Status.
    param([Parameter(Mandatory)][string]$ContentRoot, $Settings)
    $share = if ($Settings -and $Settings.PSObject.Properties['share'] -and $Settings.share) { Get-RealSharePath $Settings.share.path } else { '' }
    if ($share) { return $share + '\Status' }
    Join-Path $ContentRoot 'Status'
}

function Convert-OldDeployStatus {
    <#
    .SYNOPSIS
        Console: merges each finished <id>.json + <id>.log pair an older stick or agent wrote into one Status\<id>.log.
        A Running pair is left alone: that PC's older first boot still reads its <id>.json. Returns how many merged.
    #>
    param([Parameter(Mandatory)][string]$Folder)
    $files = try { @([IO.Directory]::GetFiles($Folder, '*.json')) } catch { @() }
    $count = 0
    foreach ($file in $files) {
        try {
            $record = [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop
            if (-not $record.id -or "$($record.state)" -eq 'Running') { continue }
            $log = [IO.Path]::ChangeExtension($file, '.log')
            $text = if ([IO.File]::Exists($log)) { [IO.File]::ReadAllText($log) } else { '' }
            $merged = ConvertFrom-StatusText $text
            if ($merged) { $text = $merged.Log }
            $null = Save-DeployStatusFile -Folder $Folder -Id ([IO.Path]::GetFileNameWithoutExtension($file)) -Record $record -Log $text
            $count++
        } catch { Write-Verbose "Not merged yet, read as it is: $file ($($_.Exception.Message))" }   # half-written or foreign: tried again next time
    }
    $count
}

function Get-DeployStatusRecords {
    # Console: every PC's record in -Folder: File (the file read), Record, LogPath. Status\<id>.log files, and the
    # <id>.json of older writers (LogPath = their <id>.log). One per id, the newest.
    param([Parameter(Mandatory)][string]$Folder, [hashtable]$Cache)
    $readStatus = { param($Path) $s = Read-StatusFile -Path $Path -RecordOnly; if ($s) { $s.Record } }
    $byId = @{}
    $entries = @(
        foreach ($e in Get-JsonFileSnapshot -Folder $Folder -Cache $Cache -Filter '*.log' -Read $readStatus) {
            [pscustomobject]@{ File = $e.File; Record = $e.Record; LogPath = $e.File.FullName }
        }
        foreach ($e in Get-JsonFileSnapshot -Folder $Folder -Cache $Cache) {
            $log = [IO.Path]::ChangeExtension($e.File.FullName, '.log')
            [pscustomobject]@{ File = $e.File; Record = $e.Record; LogPath = $(if ([IO.File]::Exists($log)) { $log }) }
        }
    )
    foreach ($e in $entries) {
        $id = "$($e.Record.id)"
        if (-not $id) { $id = $e.File.FullName }
        $other = $byId[$id]
        if ($other) {
            $a = ConvertFrom-IsoTime $e.Record.updated; $b = ConvertFrom-IsoTime $other.Record.updated
            if (-not $a -or ($b -and $b -ge $a)) { continue }
        }
        $byId[$id] = $e
    }
    $byId.Values
}

function Get-DeploymentStatus {
    # One row per PC, newest first. A Running deployment with no update for StaleMinutes shows as Stalled:
    # the PC lost power or the network, hung, or (at first boot) cannot write to the status share.
    param(
        [Parameter(Mandatory)][string]$Folder,
        [int]$StaleMinutes = 45,
        [datetime]$Now = (Get-Date),
        [hashtable]$Cache
    )
    # Temporary files a deploy left when it lost the share mid-write (at most once an hour).
    [void](Remove-StaleTempFiles -Folder $Folder -Now $Now)
    [void](Convert-OldDeployStatus -Folder $Folder)
    $rows = foreach ($entry in Get-DeployStatusRecords -Folder $Folder -Cache $Cache) {
        $file = $entry.File
        $s = $entry.Record
        $started  = (ConvertFrom-IsoTime $s.started -Local)
        $updated  = (ConvertFrom-IsoTime $s.updated -Local)
        $finished = (ConvertFrom-IsoTime $s.finished -Local)
        $state = $s.state
        $percent = 0
        $badPercent = $null -ne $s.percent -and -not [int]::TryParse("$($s.percent)", [ref]$percent)
        $warnings = @($s.warnings | Where-Object { $_ })
        if ($badPercent) { $warnings += 'The status record has an invalid progress value.' }
        if ($state -eq 'Running') {
            # The times in the record come from the PC's own clock. A PC whose clock is behind (a flat clock battery: an
            # X1 Yoga said 2024-04-01) looked Stalled while it was still applying the image (2026-12-17, R90N2PJE).
            # When the file was written well after the time it holds, its times are moved by that gap.
            $written = $file.LastWriteTimeUtc.ToLocalTime()
            if (-not $updated -or $updated -gt $Now.AddMinutes(1)) { $updated = $written }
            elseif ($written -gt $updated.AddMinutes(5)) {
                $shift = $written - $updated
                $updated = $written
                if ($started) { $started += $shift }
            }
            if ($updated -gt $Now.AddMinutes(1)) { $state = 'Stalled' }
        }
        # Windows setup on the PC (90 %, before first boot reports) sends nothing for its whole length, and with sysprep
        # at deploy and the Store app cleanup it can take over an hour: it gets 2 hours before it counts as Stalled.
        $staleAfter = if ("$($s.phase)" -eq 'FirstBoot' -and $percent -eq 90) { [Math]::Max($StaleMinutes, 120) } else { $StaleMinutes }
        if ($state -eq 'Running' -and $updated -and ($Now - $updated).TotalMinutes -ge $staleAfter) { $state = 'Stalled' }
        $end = if ($finished) { $finished } elseif ($state -eq 'Running') { $Now } else { $updated }
        $log = $entry.LogPath
        $result = $null
        try {
            $deploy = [pscustomobject]@{ computerName = $s.computerName; maker = $s.maker; model = $s.model; answerFile = $s.answerFile; image = $s.image
                driverPack = $s.driverPack; driversAdded = $(if ($s.PSObject.Properties['driversAdded']) { $s.driversAdded }); toolVersion = $(if ($s.PSObject.Properties['toolVersion']) { $s.toolVersion })
                started = $s.started; finished = $s.finished; state = $state; message = $s.message }
            $result = Get-DeployResultSummary -Deploy $deploy -Checks $(if ($s.PSObject.Properties['checks']) { @($s.checks) } else { @() }) -Now $Now
        } catch { $result = $null }
        # State and Result say the same thing: a finished deployment whose checks found a problem shows it in State too
        # (Not ready when something failed, Warning when only warnings), so the row colour and the counts match Result.
        if ($result -and $state -in 'Succeeded', 'Warning') {
            if ($result.Result -eq 'NotReady') { $state = 'Not ready' }
            elseif ($result.Result -eq 'Warning') { $state = 'Warning' }
        }
        [pscustomobject]@{
            Id           = $s.id
            ComputerName = $s.computerName
            Serial       = $s.serial
            Model        = (@($s.maker, $s.model) | Where-Object { $_ }) -join ' '
            IpAddress    = $s.ipAddress
            MacAddress   = $s.macAddress
            AnswerFile   = $s.answerFile
            Image        = $s.image
            DriverPack   = $s.driverPack
            State        = $state
            RecordedState = $s.state
            Phase        = $s.phase
            Step         = $s.step
            Percent      = [Math]::Max(0, [Math]::Min(100, $percent))
            Message      = $s.message
            Warnings     = $warnings -join '; '
            CheckResults = if ($s.PSObject.Properties['checks']) { @($s.checks | Where-Object { $_ }) } else { @() }
            Checked      = if ($s.PSObject.Properties['checked']) { (ConvertFrom-IsoTime $s.checked -Local) } else { $null }
            Started      = $started
            Updated      = $updated
            Duration     = if ($started -and $end) { Format-Duration ($end - $started) } else { '' }
            LogPath      = if ($log -and [IO.File]::Exists($log)) { $log } else { $null }
            LogFile      = if ($s.PSObject.Properties['logFile']) { "$($s.logFile)" } else { '' }
            StatusPath   = $file.FullName
            ToolVersion  = if ($s.PSObject.Properties['toolVersion']) { $s.toolVersion } else { '' }
            Result       = if ($result) { $result.Verdict } else { '' }
            ResultState  = if ($result) { $result.Result } else { '' }
            ResultText   = if ($result) { $result.Text } else { '' }
            ResultLines  = if ($result) { @($result.Lines) } else { @() }
        }
    }
    @($rows) | Sort-Object Started -Descending
}

function Get-DeploymentSummary {
    param([object[]]$Rows = @())
    $summary = [pscustomobject]@{ Total = 0; Running = 0; Succeeded = 0; Warning = 0; Failed = 0 }
    foreach ($row in $Rows) {
        $summary.Total++
        switch ($row.State) {
            'Running'   { $summary.Running++ }
            'Succeeded' { $summary.Succeeded++ }
            'Warning'   { $summary.Warning++ }
            { $_ -in 'Failed', 'Stalled', 'Not ready' } { $summary.Failed++ }
        }
    }
    $summary
}

function Remove-DeploymentStatus {
    # Clears a PC from the dashboard. Its final log in Logs\ is kept.
    param([Parameter(Mandatory)][object[]]$Rows)
    foreach ($r in $Rows) {
        # A serial is reused. Lock the observed record while detaching its log, then
        # verify the exact bytes claimed by rename before deleting anything.
        $path = $r.StatusPath
        $suffix = ".$([guid]::NewGuid().ToString('N')).pending"
        $claimed = $path + $suffix
        # A Status\<id>.log holds its own log; an older writer's <id>.json has its log beside it.
        $log = if ($r.LogPath -ne $path) { $r.LogPath }
        $heldLog = $null
        try {
            if (-not [IO.File]::Exists($path)) { continue }
            $reader = [IO.File]::OpenText($path)
            try {
                $text = $reader.ReadToEnd()
                $current = if ($path -like '*.json') { $text | ConvertFrom-Json -ErrorAction Stop } else { (ConvertFrom-StatusText $text).Record }
                if (-not $current) { continue }
                if ($current.id -ne $r.Id -or $current.state -ne $r.RecordedState -or
                    ((ConvertFrom-IsoTime $current.started -Local)) -ne $r.Started -or
                    ((ConvertFrom-IsoTime $current.updated -Local)) -ne $r.Updated) { continue }
                if ($log -and [IO.File]::Exists($log)) {
                    [IO.File]::Move($log, $log + $suffix)
                    $heldLog = $log + $suffix
                }
            } finally { $reader.Dispose() }
            [IO.File]::Move($path, $claimed)
            if ([IO.File]::ReadAllText($claimed) -cne $text) { continue }
            [IO.File]::Delete($claimed)
            if ($heldLog) { [IO.File]::Delete($heldLog) }
        } finally {
            # A new writer wins. Never replace its files during recovery.
            if ($heldLog -and [IO.File]::Exists($heldLog) -and -not [IO.File]::Exists($log)) { [IO.File]::Move($heldLog, $log) }
            if ([IO.File]::Exists($claimed) -and -not [IO.File]::Exists($path)) { [IO.File]::Move($claimed, $path) }
        }
    }
}

function Get-ExpiredDeployments {
    # Finished PCs (Succeeded, Warning, Cancelled; not Failed or Not ready) not heard from for -Days: the console moves them off the Dashboard
    # by itself (there is no Clear finished button). Their final log stays under History.
    param([AllowEmptyCollection()][object[]]$Rows, [int]$Days = 7, [datetime]$Now = (Get-Date))
    @($Rows | Where-Object { $_.State -in 'Succeeded', 'Warning', 'Cancelled' -and $_.Updated -and $_.Updated -lt $Now.AddDays(-$Days) })
}

function Import-StickDeployStatus {
    <#
    .SYNOPSIS
        Moves the status of PCs deployed from a USB stick into the dashboard folder. Without a network folder to report
        to, WinPE writes Status\<id>.log on the stick's DEPLOY partition (older sticks <id>.json and <id>.log); the console calls this when the stick is
        plugged in, so those deployments show too. A record already in the dashboard folder is replaced only when the
        stick's copy is newer. The stick's copies are removed once moved, so a PC cleared from the dashboard does not
        come back. Final logs in the stick's Logs folder are copied to the content root's Logs (kept on the stick).
        Returns how many deployments were imported.
    #>
    param(
        [Parameter(Mandatory)][string]$StickRoot,   # the DEPLOY partition, for example E:\
        [Parameter(Mandatory)][string]$Folder,      # the dashboard folder (Get-StatusFolder)
        [string]$LogFolder                          # <content root>\Logs
    )
    $src = [IO.Path]::Combine($StickRoot, 'Status')
    $count = 0
    $same = { param($a, $b) [IO.Path]::GetFullPath($a).TrimEnd('\', '/') -eq [IO.Path]::GetFullPath($b).TrimEnd('\', '/') }
    if ([IO.Directory]::Exists($src) -and -not (& $same $src $Folder)) {
        $names = @(@([IO.Directory]::GetFiles($src, '*.json')) + @([IO.Directory]::GetFiles($src, '*.log')) |
            ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) } | Select-Object -Unique)
        foreach ($name in $names) {
            # A half-written or foreign file, or a log with no record, stays on the stick.
            $s = try { Read-DeployStatusRecord -Folder $src -Id $name } catch { $null }
            if (-not $s -or -not $s.Record.id) { continue }
            $newer = $true
            try {
                $old = (Read-DeployStatusRecord -Folder $Folder -Id $name).Record
                $a = (ConvertFrom-IsoTime $s.Record.updated -Local); $b = (ConvertFrom-IsoTime $old.updated -Local)
                $newer = -not $b -or ($a -and $a -gt $b)
            } catch { }
            if ($newer) {
                [void][IO.Directory]::CreateDirectory($Folder)
                $null = Save-DeployStatusFile -Folder $Folder -Id $name -Record $s.Record -Log $s.Log
                $count++
            }
            foreach ($ext in '.json', '.log') {
                $f = [IO.Path]::Combine($src, $name + $ext)
                if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) }
            }
        }
    }
    $logs = [IO.Path]::Combine($StickRoot, 'Logs')
    if ($LogFolder -and [IO.Directory]::Exists($logs) -and -not (& $same $logs $LogFolder)) {
        foreach ($file in [IO.Directory]::GetFiles($logs, '*.log')) {
            $target = [IO.Path]::Combine($LogFolder, [IO.Path]::GetFileName($file))
            if ([IO.File]::Exists($target)) { continue }
            [void][IO.Directory]::CreateDirectory($LogFolder)
            [IO.File]::Copy($file, $target)
        }
    }
    $count
}

function Get-DeployResultSummary {
    <#
    .SYNOPSIS
        One clear result for a deployment: is the PC ready, and drivers, applications, tasks, domain join, BitLocker
        and total time in one line each. Used by the console's Dashboard and by FirstBoot.ps1 (DeployResult.txt).
    .DESCRIPTION
        -Deploy holds what WinPE recorded (status record or firstboot.json's deploy part): computerName, maker, model,
        answerFile, image, driverPack, driversAdded, toolVersion, started, and when known finished, state, message.
        -Checks are the post-deploy check results ({ name, result, detail }). Returns { Verdict, Result, Lines, Text }:
        Result is Ready, Warning, NotReady, Failed, Cancelled or Running; each line is { Item, Result (OK, Warning, Failed, Info), Detail }.
    #>
    param([Parameter(Mandatory)]$Deploy, [object[]]$Checks = @(), [datetime]$Now = (Get-Date))
    $get = { param($n) if ($Deploy -and $Deploy.PSObject.Properties[$n]) { $Deploy.$n } else { $null } }
    $Checks = @($Checks | Where-Object { $_ })
    $lines = [Collections.Generic.List[object]]::new()
    $add = { param($item, $result, $detail) $lines.Add([pscustomobject]@{ Item = $item; Result = $result; Detail = "$detail" }) }
    # Applications and tasks that did not pass, by line and result, so the verdict can name them (Not ready: Chrome failed).
    $named = @{}
    $fromCheck = { param($r) switch ("$r") { 'Passed' { 'OK' } 'Failed' { 'Failed' } 'Warning' { 'Warning' } default { 'Info' } } }

    $pc = (@((& $get 'maker'), (& $get 'model')) | Where-Object { $_ }) -join ' '
    & $add 'Windows' 'OK' ((@("$(& $get 'image')", $(if (& $get 'answerFile') { "template $(& $get 'answerFile')" })) | Where-Object { $_ }) -join ', ')

    # Drivers: the pack WinPE added, and the Device drivers check (errors in Device Manager) when it ran.
    $pack = "$(& $get 'driverPack')"
    $added = & $get 'driversAdded'
    $devCheck = @($Checks | Where-Object name -eq 'Device drivers') | Select-Object -First 1
    $driverText = if (-not $pack -or $pack -eq 'inbox only') { "No driver pack for $(if ($pc) { $pc } else { 'this model' }): Windows' own drivers" }
                  elseif ($null -ne $added -and "$added" -ne '') { "$pack, $added driver(s) added" } else { $pack }
    $driverResult = if ($devCheck) { & $fromCheck $devCheck.result } elseif (-not $pack -or $pack -eq 'inbox only') { 'Warning' } else { 'OK' }
    if ($devCheck -and $devCheck.result -ne 'Passed') { $driverText += "; $($devCheck.detail)" }
    elseif ($driverResult -eq 'OK' -and (-not $pack -or $pack -eq 'inbox only')) { $driverResult = 'Warning' }
    & $add 'Drivers' $driverResult $driverText

    foreach ($kind in @(@('Applications', 'App: ', 'installed'), @('Tasks', 'Task: ', 'succeeded'))) {
        $list = @($Checks | Where-Object { "$($_.name)".StartsWith($kind[1]) })
        if (-not $list) { continue }
        $bad = @($list | Where-Object result -ne 'Passed')
        $text = '{0} of {1} {2}' -f ($list.Count - $bad.Count), $list.Count, $kind[2]
        if ($bad) { $text += ': ' + (($bad | ForEach-Object { "$("$($_.name)".Substring($kind[1].Length)) ($($_.detail))" }) -join '; ') }
        foreach ($b in $bad) {
            $key = "$($kind[0])|$(if ($b.result -eq 'Failed') { 'Failed' } else { 'Warning' })"
            if (-not $named[$key]) { $named[$key] = [Collections.Generic.List[string]]::new() }
            $named[$key].Add("$($b.name)".Substring($kind[1].Length))
        }
        & $add $kind[0] $(if (@($bad | Where-Object result -eq 'Failed')) { 'Failed' } elseif ($bad) { 'Warning' } else { 'OK' }) $text
    }
    foreach ($name in 'Computer name', 'Domain join', 'Workgroup', 'BitLocker', 'BitLocker backup', 'First boot', 'Deployment verification') {
        $c = @($Checks | Where-Object name -eq $name) | Select-Object -First 1
        if ($c) { & $add $name (& $fromCheck $c.result) $c.detail }
    }

    $started = (ConvertFrom-IsoTime (& $get 'started') -Local)
    $finished = (ConvertFrom-IsoTime (& $get 'finished') -Local)
    $state = "$(& $get 'state')"
    if ($started) {
        $end = if ($finished) { $finished } else { $Now }
        & $add 'Total time' 'Info' ((Format-Duration ($end - $started)) + $(if (-not $finished -and $state -in 'Running', '') { ' so far' } else { '' }))
    }
    if (& $get 'toolVersion') { & $add 'Tool version' 'Info' (& $get 'toolVersion') }

    $result = if ($state -in 'Failed', 'Cancelled') { $state } elseif ($state -in 'Running', 'Stalled') { 'Running' }
              elseif (@($lines | Where-Object Result -eq 'Failed')) { 'NotReady' } elseif ($state -eq 'Warning' -or @($lines | Where-Object Result -eq 'Warning')) { 'Warning' } else { 'Ready' }
    # The parts with this result: an application or task line gives the names of those that did not pass.
    $parts = { param($r) @($lines | Where-Object Result -eq $r | ForEach-Object {
        $n = $named["$($_.Item)|$r"]
        if ($n) { $n } else { $_.Item }
    }) -join ', ' }
    $verdict = switch ($result) {
        'Failed'   { "Deployment failed: $(& $get 'message')".TrimEnd(': ') }
        'Cancelled' { 'Deployment cancelled' }
        'Running'  { if ($state -eq 'Stalled') { 'Not finished: the PC stopped reporting' } else { 'Still deploying' } }
        'NotReady' { 'Not ready: ' + (& $parts 'Failed') + ' failed' }
        'Warning'  { ('Ready, with warnings: ' + (& $parts 'Warning')).TrimEnd(': ') }
        default    { 'Ready' }
    }
    $head = (@((& $get 'computerName'), $(if ($pc) { "($pc)" })) | Where-Object { $_ }) -join ' '
    $textLines = @($(if ($head) { "$head - $verdict" } else { $verdict })) +
        @($lines | ForEach-Object { '  {0,-8} {1,-13} {2}' -f $(switch ($_.Result) { 'OK' { 'OK' } 'Failed' { 'FAILED' } 'Warning' { 'WARNING' } default { '' } }), $_.Item, $_.Detail })
    [pscustomobject]@{ Verdict = $verdict; Result = $result; Lines = $lines.ToArray(); Text = ($textLines -join [Environment]::NewLine) }
}

function Merge-CheckResults {
    # A check list with each new check in place of the old one of the same name (added at the end when new).
    param([AllowEmptyCollection()][object[]]$Checks = @(), [AllowEmptyCollection()][object[]]$Results = @())
    $list = [Collections.Generic.List[object]]::new()
    foreach ($c in @($Checks)) { if ($c) { $list.Add($c) } }
    foreach ($x in @($Results)) {
        if (-not $x) { continue }
        $new = [pscustomobject]@{ name = "$($x.name)"; result = "$($x.result)"; detail = "$($x.detail)" }
        $old = @($list | Where-Object name -eq $new.name) | Select-Object -First 1
        if ($old) { $list[$list.IndexOf($old)] = $new } else { $list.Add($new) }
    }
    ,$list.ToArray()
}

function ConvertTo-AppChecks {
    # Apps installed again after first boot ({ name, ok, status, message }) as checks ('App: <name>', Passed or Failed).
    param([AllowEmptyCollection()][object[]]$Results = @(), [string]$By = 'a retry', [datetime]$Now = (Get-Date))
    @(foreach ($x in @($Results | Where-Object { $_ })) {
        [pscustomobject]@{
            name   = "App: $($x.name)"
            result = $(if (-not $x.ok) { 'Failed' } elseif ($x.PSObject.Properties['rebootNeeded'] -and $x.rebootNeeded) { 'Warning' } else { 'Passed' })
            detail = $(if ($x.ok) { "Installed by $By $($Now.ToString('yyyy-MM-dd HH:mm'))$(if ($x.message) { ": $($x.message)" })" } else { "$($x.status): $($x.message)" })
        }
    })
}

function Update-DeployAppResults {
    <#
    .SYNOPSIS
        PC: puts each app's new result (installed again after first boot) into this PC's deployment status
        (<status folder>\<id>.json, the Dashboard's row) and a line in its live log. A check that passes now drops that
        app's warning; with nothing failed or warned any more, the deployment goes back to Succeeded.
        -Results: { name, ok, status, message } per app. Returns the record, or $null when there is none.
    #>
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
          [string]$By = 'a retry', [datetime]$Now = (Get-Date), $Deploy)
    $who = (Get-Culture).TextInfo.ToTitleCase(($By -replace '^(the|a) ', ''))
    $logLines = @($Results | Where-Object { $_ } | ForEach-Object {
        '{0:yyyy-MM-dd HH:mm:ss} [INFO] {1}: {2} {3} ({4}){5}' -f $Now, $who, $_.name, $(if ($_.ok) { 'installed' } else { 'FAILED' }), $_.status, $(if ($_.message) { ": $($_.message)" })
    })
    Update-DeployCheckResults -StatusFolder $StatusFolder -Id $Id -Deploy $Deploy -Results @(ConvertTo-AppChecks -Results $Results -By $By -Now $Now) -By $By -Now $Now `
        -FixedApps @($Results | Where-Object { $_ -and $_.ok } | ForEach-Object { "$($_.name)" }) -LogLines $logLines
}

function Update-DeployCheckResults {
    <#
    .SYNOPSIS
        PC: puts checks made again after first boot (an app installed again, the agent's BitLocker check once a
        FIRSTLOGON task turned it on) into this PC's deployment status (<status folder>\<id>.log, the Dashboard's
        row) and a line each in its log. Each result replaces the check of the same name. -CheckWarning gets
        the whole new list and returns the 'Post-deploy checks: ...' warning (or nothing); without it that warning
        only goes once nothing fails or warns. -FixedApps: apps installed now, whose '<app> failed' warning goes.
        Returns the record, or $null when there is none.
    #>
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
          [scriptblock]$CheckWarning, [string[]]$FixedApps = @(), [string[]]$LogLines, [string]$By = 'the agent', [datetime]$Now = (Get-Date), $Deploy)
    # File.Exists hides network and permission errors. Only a genuinely absent row
    # in a reachable directory allows the agent to finish locally.
    try { $status = Read-DeployStatusRecord -Folder $StatusFolder -Id $Id }
    catch [IO.FileNotFoundException] {
        if (-not [IO.Directory]::Exists($StatusFolder)) { throw }
        return $null
    }
    $r = $status.Record
    if (-not (Test-StatusGeneration $r $Deploy)) { return $null }
    $checks = Merge-CheckResults -Checks @(if ($r.PSObject.Properties['checks']) { @($r.checks) }) -Results $Results
    $warnings = @(if ($r.PSObject.Properties['warnings']) { @($r.warnings) | Where-Object { $_ } })
    foreach ($n in @($FixedApps | Where-Object { $_ })) { $warnings = @($warnings | Where-Object { "$_" -notlike "$n failed*" }) }
    if ($CheckWarning) {
        $w = & $CheckWarning $checks
        $warnings = @(@($warnings | Where-Object { "$_" -notlike 'Post-deploy checks:*' }) + @($w | Where-Object { $_ }))
    } elseif (-not @($checks | Where-Object { $_.result -in 'Failed', 'Warning' })) {
        $warnings = @($warnings | Where-Object { "$_" -notlike 'Post-deploy checks:*' })
    }
    if (-not $PSBoundParameters.ContainsKey('LogLines')) {
        $who = (Get-Culture).TextInfo.ToTitleCase(($By -replace '^(the|a) ', ''))
        $LogLines = @($Results | ForEach-Object { '{0:yyyy-MM-dd HH:mm:ss} [INFO] {1}: {2} check {3}: {4}' -f $Now, $who, $_.name, $_.result, $_.detail })
    }
    $set = { param($n, $v) $r | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
    if (-not (Get-Command Get-PostDeployCheckSummary -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'PostDeployChecks.psm1') -ErrorAction Stop
    }
    $summary = Get-PostDeployCheckSummary -Results $checks
    & $set 'checkResult' $summary.Result
    & $set 'checkSummary' $summary.Text
    & $set 'checks' @($checks)
    & $set 'warnings' @($warnings)
    & $set 'updated' $Now.ToString('o')
    & $set 'checked' $Now.ToString('o')
    if ("$($r.state)" -in 'Succeeded', 'Warning') { & $set 'state' $(if ($warnings) { 'Warning' } else { 'Succeeded' }) }
    $null = Save-DeployStatusFile -Folder $StatusFolder -Id $Id -Record $r -Log (Add-StatusLogLines -Log $status.Log -Lines $LogLines) -NoBom
    $r
}

function Get-LocalDeployResultPath {
    # The one file where a deployed PC keeps its result: C:\ProgramData\ImagingTool\deploy-result.json.
    $dataRoot = if ($env:ProgramData) { $env:ProgramData } else { [Environment]::GetFolderPath('CommonApplicationData') }
    [IO.Path]::Combine($dataRoot, 'ImagingTool\deploy-result.json')
}

function Read-LocalDeployResult {
    # deploy-result.json, or $null when this PC has none (deployed before it existed, or no first boot yet).
    param([string]$Path = (Get-LocalDeployResultPath))
    if (-not [IO.File]::Exists($Path)) { return $null }
    [IO.File]::ReadAllText($Path) | ConvertFrom-Json
}

function Save-LocalDeployResult {
    <#
    .SYNOPSIS
        A deployed PC's one result file (deploy-result.json), changed in place: what DeployResult.txt is made from
        (-Deploy: what WinPE recorded; -Checks: every check, apps and tasks too) and what the agent needs to
        check again (-Fields plan, status, appResults, taskResults). Only what is given changes. Replaces the old
        checks.json, last-check.json, FirstBoot-apps.json and FirstBoot-tasks.json.
    #>
    param($Deploy, [AllowEmptyCollection()][object[]]$Checks, [hashtable]$Fields = @{}, [string]$Path = (Get-LocalDeployResultPath))
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $data = Read-LocalDeployResult -Path $Path
    # Keep staged fields on the first save. Never inherit a destination or a pending
    # upload from a previous run, including a legacy result with no start time.
    if (-not $data -or ($Deploy -and $data.deploy -and
        ($Deploy.computerName -ne $data.deploy.computerName -or -not (ConvertFrom-IsoTime $Deploy.started) -or
        -not (ConvertFrom-IsoTime $data.deploy.started) -or -not (Test-StatusGeneration $data.deploy $Deploy)))) {
        $data = [pscustomobject]@{}
    }
    $set = { param($n, $v) $data | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
    if ($PSBoundParameters.ContainsKey('Deploy')) { & $set 'deploy' $Deploy }
    if ($PSBoundParameters.ContainsKey('Checks')) { & $set 'checks' @($Checks | Where-Object { $_ }) }
    foreach ($k in $Fields.Keys) { & $set $k $Fields[$k] }
    Save-JsonFile -Path $Path -InputObject $data -Depth 8
}

function Update-LocalDeployResult {
    <#
    .SYNOPSIS
        PC: new check results (an app installed again, BitLocker checked again) into C:\Windows\Temp\DeployResult.txt,
        the result the agent reports. Each one replaces the check of the same name in deploy-result.json and the whole
        result is made again, so the agent's hourly retry and its BitLocker check never undo one
        another. A PC deployed before deploy-result.json existed gets each line changed in place (apps excepted).
        -AppResults: the installs behind App: results ({ name, ok, status, message }), so the agent's daily check runs
        those apps again from their new install, not first boot's. Returns the new first line, or $null when there
        was nothing to update.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results, [object[]]$AppResults = @(), [string]$DataPath = (Get-LocalDeployResultPath),
          [string]$ResultPath = "$env:WINDIR\Temp\DeployResult.txt")
    $Results = @($Results | Where-Object { $_ })
    if (-not $Results) { return $null }
    $data = Read-LocalDeployResult -Path $DataPath
    $fields = @{}
    if ($data -and @($AppResults | Where-Object { $_ })) {
        $runs = [Collections.Generic.List[object]]::new()
        foreach ($a in @(if ($data.PSObject.Properties['appResults']) { @($data.appResults) })) { if ($a -and @($AppResults | Where-Object { $_ -and "$($_.name)" -eq "$($a.name)" }).Count -eq 0) { $runs.Add($a) } }
        foreach ($a in @($AppResults | Where-Object { $_ })) { $runs.Add($a) }
        $fields.appResults = $runs.ToArray()
        # Keep unacknowledged apps across restarts even when every local check passed.
        $pending = @($data.pendingAppResults | Where-Object { $_ -and $_.name -notin $AppResults.name })
        $fields.pendingAppResults = $pending + @($AppResults)
    }
    if ($data) {
        $checks = Merge-CheckResults -Checks @(if ($data.PSObject.Properties['checks']) { @($data.checks) }) -Results $Results
        Save-LocalDeployResult -Checks $checks -Fields $fields -Path $DataPath
    }
    if ($data -and $data.PSObject.Properties['deploy'] -and $data.deploy) {
        $summary = Get-DeployResultSummary -Deploy $data.deploy -Checks $checks
        Save-AtomicTextFile -Path $ResultPath -Text $summary.Text
        return ($summary.Text -split '\r?\n')[0]
    }
    if (-not [IO.File]::Exists($ResultPath)) { return $null }
    $text = [IO.File]::ReadAllText($ResultPath)
    foreach ($x in @($Results | Where-Object { -not "$($_.name)".StartsWith('App: ') -and -not "$($_.name)".StartsWith('Task: ') })) {
        $mark = switch ("$($x.result)") { 'Passed' { 'OK' } 'Failed' { 'Failed' } default { 'Warning' } }
        $text = Update-DeployResultText -Text $text -Item "$($x.name)" -Result $mark -Detail "$($x.detail)"
    }
    Save-AtomicTextFile -Path $ResultPath -Text $text
    ($text -split '\r?\n')[0]
}

function Publish-AppRetryResults {
    <#
    .SYNOPSIS
        PC: the results of a retry of the failed apps (Invoke-AppRetryPlan) in DeployResult.txt (Update-LocalDeployResult;
        a PC deployed before deploy-result.json existed starts it from the plan) and on the Dashboard row the plan names
        (as the computer account; a share that can't be reached is tried at the next retry).
    #>
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results, [string]$By = 'a retry',
          [string]$DataPath = (Get-LocalDeployResultPath), [string]$ResultPath = "$env:WINDIR\Temp\DeployResult.txt", [scriptblock]$Log = { param($m) })
    try {
        $have = Read-LocalDeployResult -Path $DataPath
        if ($have.deploy -and $Plan.deploy -and
            ($have.deploy.computerName -ne $Plan.deploy.computerName -or -not (Test-StatusGeneration $have.deploy $Plan.deploy))) {
            & $Log 'The app retry belongs to a previous deployment. Results ignored.'
            return
        }
        if (-not $have.deploy -and $Plan.deploy) {
            Save-LocalDeployResult -Deploy $Plan.deploy -Checks @(if ($Plan.PSObject.Properties['checks']) { @($Plan.checks) }) -Path $DataPath
        }
        $verdict = Update-LocalDeployResult -Results @(ConvertTo-AppChecks -Results $Results -By $By) -AppResults $Results -DataPath $DataPath -ResultPath $ResultPath
        if ($verdict) { & $Log "DeployResult.txt now: $verdict" }
    } catch { & $Log "Could not update DeployResult.txt: $($_.Exception.Message)" }
    $status = if ($Plan.PSObject.Properties['status']) { $Plan.status } else { $null }
    if ($status -and $status.folder) {
        try {
            $data = Read-LocalDeployResult -Path $DataPath
            $pending = @($data.pendingAppResults | Where-Object { $_ })
            if (-not $pending) { $pending = $Results }
            $row = Update-DeployAppResults -StatusFolder $status.folder -Id "$($status.id)" -Results $pending -By $By -Deploy $Plan.deploy
            if ($row -and $data) { Save-LocalDeployResult -Path $DataPath -Fields @{ pendingAppResults = @() } }
            & $Log $(if ($row) { "Dashboard updated in $($status.folder)" } else { "No status for this PC in $($status.folder) any more; Dashboard not updated" })
        } catch { & $Log "Could not update the Dashboard: $($_.Exception.Message)" }
    }
}

function Update-DeployResultText {
    <#
    .SYNOPSIS
        DeployResult.txt (Get-DeployResultSummary's Text) with one line's result and detail changed, and its first
        line's verdict to match: an item that passes now leaves 'Ready, with warnings: ...', and with no warning
        left it says Ready. A 'Not ready' or failed deployment keeps its verdict. -Result: OK, Warning or Failed.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Item, [Parameter(Mandatory)][string]$Result, [string]$Detail)
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($l in ($Text -split '\r?\n')) { $lines.Add($l) }
    while ($lines.Count -and -not $lines[$lines.Count - 1].Trim()) { $lines.RemoveAt($lines.Count - 1) }
    if (-not $lines.Count) { return $Text }
    $mark = switch ($Result) { 'OK' { 'OK' } 'Failed' { 'FAILED' } 'Warning' { 'WARNING' } default { '' } }
    $new = '  {0,-8} {1,-13} {2}' -f $mark, $Item, $Detail
    $at = -1
    for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^  \S*\s+$([regex]::Escape($Item))(\s|`$)") { $at = $i; break } }
    if ($at -ge 0) { $lines[$at] = $new } else { $lines.Add($new) }
    # The verdict: "<PC> - Ready, with warnings: A, B" (or without the PC part).
    if ($lines[0] -match '^(?<head>.*? - )?Ready, with warnings: (?<list>.*)$') {
        $head = $Matches['head']
        $left = @($Matches['list'] -split ',\s*' | Where-Object { $_ -and ($_ -ne $Item -or $Result -eq 'Warning') })
        if ($Result -eq 'Warning' -and $left -notcontains $Item) { $left += $Item }
        $lines[0] = "$head$(if ($Result -eq 'Failed') { "Not ready: $Item failed" } elseif ($left) { 'Ready, with warnings: ' + ($left -join ', ') } else { 'Ready' })"
    } elseif ($lines[0] -match '^(?<head>.*? - )?Ready$' -and $Result -ne 'OK') {
        $lines[0] = "$($Matches['head'])$(if ($Result -eq 'Failed') { "Not ready: $Item failed" } else { "Ready, with warnings: $Item" })"
    }
    $lines.ToArray() -join [Environment]::NewLine
}

function Get-DeployChecklist {
    <#
    .SYNOPSIS
        The Dashboard's details for one PC: one line per part of the result (Windows, Drivers, Domain join, BitLocker,
        time...), with one line per application and per task instead of their totals, so a failed one shows by name
        with its reason. Each line: { Item, Result (OK, Warning, Failed, Info), Detail }.
    #>
    param([Parameter(Mandatory)]$Row)
    $checks = @(if ($Row.PSObject.Properties['CheckResults']) { @($Row.CheckResults) | Where-Object { $_ } })
    $lines = @(if ($Row.PSObject.Properties['ResultLines']) { @($Row.ResultLines) | Where-Object { $_ } })
    $mark = { param($r) switch ("$r") { 'Passed' { 'OK' } 'Failed' { 'Failed' } 'Warning' { 'Warning' } default { 'Info' } } }
    foreach ($l in $lines) {
        $prefix = switch ($l.Item) { 'Applications' { 'App: ' } 'Tasks' { 'Task: ' } default { '' } }
        $each = if ($prefix) { @($checks | Where-Object { "$($_.name)".StartsWith($prefix) }) } else { @() }
        if ($each) {
            # Failed ones first, then warnings, then the rest in their order.
            $order = { param($c) switch ("$($c.result)") { 'Failed' { 0 } 'Warning' { 1 } default { 2 } } }
            foreach ($c in @($each | Sort-Object { & $order $_ })) {
                [pscustomobject]@{ Item = "$($c.name)".Substring($prefix.Length); Result = (& $mark $c.result); Detail = "$($c.detail)" }
            }
        } else {
            [pscustomobject]@{ Item = $l.Item; Result = $l.Result; Detail = "$($l.Detail)" }
        }
    }
}

function Get-DeployNotices {
    <#
    .SYNOPSIS
        What changed since the last Dashboard read that is worth a notification: a PC that finished (Succeeded,
        Warning, Not ready), failed or stalled. -Previous: Id -> State from the last read ($null on the first read:
        no notice for what was already there). Returns { Id, Title, Text, Bad }.
    #>
    param([object[]]$Rows = @(), [hashtable]$Previous)
    if ($null -eq $Previous) { return }
    foreach ($r in $Rows) {
        $was = $Previous["$($r.Id)"]
        if ($was -eq $r.State -or $r.State -in 'Running', 'Cancelled') { continue }
        if ($null -ne $was -and $was -ne 'Running') { continue }
        $name = if ($r.ComputerName) { $r.ComputerName } else { $r.Serial }
        $title = switch ($r.State) {
            'Succeeded' { "$name is ready" }
            'Warning'   { "$name finished with warnings" }
            'Not ready' { "$name is not ready" }
            'Failed'    { "$name failed to deploy" }
            'Stalled'   { "$name stopped reporting" }
            default     { "${name}: $($r.State)" }
        }
        $text = if ($r.Result) { "$($r.Result)" } elseif ($r.Step) { "$($r.Step)" } else { "$($r.Model)" }
        [pscustomobject]@{ Id = "$($r.Id)"; Title = $title; Text = $text; Bad = ($r.State -in 'Failed', 'Stalled', 'Not ready') }
    }
}

function Get-DeployStickRoots {
    # DEPLOY partitions of sticks this tool built that are plugged into this PC. DriveInfo, not Get-Volume: the
    # dashboard calls this every 10 seconds.
    # Only local disks: IsReady on a mapped network drive whose server is gone can hang the console for a minute.
    # A stick's DEPLOY partition is Removable, a USB SSD's is Fixed.
    @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -in 'Removable', 'Fixed' } | Where-Object {
        # Images: a stick with its content; network-stick.json: a WinPE-only stick that loads it from the share.
        try { $_.IsReady -and $_.VolumeLabel -eq 'DEPLOY' -and ([IO.Directory]::Exists([IO.Path]::Combine($_.RootDirectory.FullName, 'Images')) -or
            [IO.File]::Exists([IO.Path]::Combine($_.RootDirectory.FullName, 'network-stick.json'))) } catch { $false }
    } | ForEach-Object { $_.RootDirectory.FullName })
}


function Format-Duration($Span) {
    # The one duration formatter (dashboard, WinPE progress window, media build and USB copy): a timespan or a
    # number of seconds. 42 -> '42s', 192 -> '3m 12s', 3900 -> '1h 05m', 2 days -> '2d 0h'.
    if ($Span -isnot [timespan]) { $Span = [timespan]::FromSeconds([Math]::Round([double]$Span)) }
    if ($Span.TotalSeconds -lt 0) { $Span = [timespan]::Zero }
    if ($Span.TotalHours -ge 24) { return '{0}d {1}h' -f [int][Math]::Floor($Span.TotalDays), $Span.Hours }
    if ($Span.TotalMinutes -ge 60) { return '{0}h {1:00}m' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes }
    if ($Span.TotalMinutes -ge 1) { return '{0}m {1:00}s' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds }
    '{0}s' -f [int][Math]::Floor($Span.TotalSeconds)
}

#endregion



function Get-PcDeployHistory {
    <#
    .SYNOPSIS
        Console, right-click a PC: every deployment of that PC, newest first, one line each:
        "2026-11-30 14:02  Ready  Win11-Test, Win11-24H2 (42 min)". -Rows are Dashboard and History rows; a PC is matched
        by serial, or by name when its serial is not known.
    #>
    param([object[]]$Rows = @(), [string]$Serial, [string]$ComputerName)
    $sn = "$Serial".Trim().ToUpperInvariant(); $name = "$ComputerName".Trim().ToUpperInvariant()
    $get = { param($r, $n) if ($r.PSObject.Properties[$n] -and $null -ne $r.$n) { "$($r.$n)" } else { '' } }
    $mine = @($Rows | Where-Object {
        $_ -and (($sn -and (& $get $_ 'Serial').Trim().ToUpperInvariant() -eq $sn) -or (-not $sn -and $name -and (& $get $_ 'ComputerName').ToUpperInvariant() -eq $name))
    })
    # A dashboard row and its archived copy can point to the same final log. Never merge distinct deploys just
    # because they started in the same minute, and keep rows with no reliable shared identity.
    $liveLogs = @{}
    foreach ($row in $mine) {
        $log = & $get $row 'LogFile'
        if (-not $row.IsHistory -and $log) { $liveLogs[[IO.Path]::GetFileName($log)] = $true }
    }
    $mine = @($mine | Where-Object {
        if (-not $_.IsHistory) { return $true }
        $log = & $get $_ 'LogPath'
        -not $log -or -not $liveLogs.ContainsKey([IO.Path]::GetFileName($log))
    })
    @($mine | Sort-Object { if ($_.Started -is [datetime]) { $_.Started } else { [datetime]::MinValue } } -Descending | ForEach-Object {
        $when = if ($_.Started -is [datetime]) { ([datetime]$_.Started).ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { 'date unknown' }
        $verdict = if (& $get $_ 'Result') { (& $get $_ 'Result') } else { (& $get $_ 'State') }
        $what = @((& $get $_ 'AnswerFile'), (& $get $_ 'Image')) | Where-Object { $_ }
        $dur = & $get $_ 'Duration'
        "$when  $verdict$(if ($what) { "  $($what -join ', ')" })$(if ($dur) { " ($dur)" })"
    })
}


Export-ModuleMember -Function Get-PcDeployHistory, Get-StatusId, Resolve-StatusTarget, Start-DeployStatus, Resume-DeployStatus, Set-DeployStatus, Set-DeployCheckResult,
    Start-LocalProgress, Get-ProgressCancelPath, Receive-ProgressCancel,
    Get-PrimaryNetworkAddress, Get-StatusFolder, Get-DeploymentStatus, Get-DeploymentSummary,
    Get-DeployChecklist, Get-DeployNotices, Update-DeployAppResults, Update-DeployCheckResults, Update-DeployResultText,
    Merge-CheckResults, ConvertTo-AppChecks, Get-LocalDeployResultPath, Read-LocalDeployResult, Save-LocalDeployResult, Update-LocalDeployResult, Publish-AppRetryResults,
    Remove-DeploymentStatus, Get-ExpiredDeployments, Import-StickDeployStatus, Get-StatusFilePath, Read-StatusFile, Read-DeployStatusRecord,
    Save-DeployStatusFile, ConvertFrom-StatusText, Get-DeployStatusRecords, Convert-OldDeployStatus, Get-DeployStickRoots, Format-Duration, Get-DeployResultSummary
