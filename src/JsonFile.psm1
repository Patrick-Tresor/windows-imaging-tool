# Atomic JSON and text writes for the console, deployment media, WinPE, and the deployed PC.

function Save-JsonFile {
    <#
    .SYNOPSIS
        Writes -InputObject as JSON to -Path. Each writer stages a temporary file on the destination volume and swaps it in, so a reader
        (the console, a progress window, another PC on the share) never reads half a file. A reader that has the
        file open can block the swap for a moment, so it is tried a few times.
    .DESCRIPTION
        UTF-8 with a BOM by default, so 5.1's Get-Content reads accented letters right. -StagingDirectory lets callers
        stage the file in a protected directory on the same volume. -Depth is ConvertTo-Json's (2 by default).
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowNull()]$InputObject,
        [int]$Depth = 2,
        [switch]$Compress,
        [switch]$NoBom,
        [string]$StagingDirectory
    )
    Save-AtomicTextFile -Path $Path -Text (ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress:$Compress) -NoBom:$NoBom -StagingDirectory $StagingDirectory
}

function Save-AtomicTextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [switch]$NoBom,
        [string]$StagingDirectory
    )
    $path = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($path)
    if ($StagingDirectory) {
        $directory = [IO.Path]::GetFullPath($StagingDirectory)
        if ([IO.Path]::GetPathRoot($directory) -ne [IO.Path]::GetPathRoot($path)) { throw 'The staging directory must be on the destination volume.' }
    }
    $tmp = [IO.Path]::Combine($directory, ([IO.Path]::GetRandomFileName() + '.tmp'))
    $stream = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new(-not $NoBom))
        try { $writer.Write($Text) } finally { $writer.Dispose() }
        for ($attempt = 1; ; $attempt++) {
            try {
                if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
                else { [IO.File]::Move($tmp, $Path) }
                return
            } catch [IO.IOException] {
                if ($attempt -ge 5) { throw }
                Start-Sleep -Milliseconds 50
            } catch [UnauthorizedAccessException] {
                # Replace also copies the old file's ACL and attributes, which a share can refuse to an account
                # allowed to write the file itself (Status files on the share). Delete and move instead; if that is
                # refused too, the first error is the one worth reporting.
                $replaceError = $_
                try { [IO.File]::Delete($Path); [IO.File]::Move($tmp, $Path) } catch { throw $replaceError }
                return
            }
        }
    } finally {
        $stream.Dispose()
        try { [IO.File]::Delete($tmp) } catch { }
    }
}

function Read-JsonFile {
    # A JSON file as an object, or $null if it is missing or unreadable.
    param([string]$Path)
    if (-not $Path) { return $null }
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
        try {
            $reader = [IO.StreamReader]::new($stream)
            try { $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
    } catch { $null }
}

function Get-JsonFileSnapshot {
    # Return parsed files and their metadata; a caller's cache can be shared across folders. Skip corrupt files.
    # -Read: how a file is read (Read-JsonFile; the Dashboard reads Status\<id>.log with Read-StatusFile).
    param([Parameter(Mandatory)][string]$Folder, [hashtable]$Cache, [string]$Filter = '*.json', [scriptblock]$Read)
    $dir = [IO.DirectoryInfo]::new($Folder)
    try { $files = @(if ($dir.Exists) { $dir.GetFiles($Filter) }) }
    catch [IO.IOException] { return }
    catch [UnauthorizedAccessException] { return }
    if ($null -ne $Cache -and $Filter -in '*.json', '*.log') {
        # Only this listing's kind of file: the Dashboard lists *.log and *.json of one folder with one cache.
        $ext = [IO.Path]::GetExtension($Filter)
        $present = @{}
        foreach ($file in $files) { $present[$file.FullName] = $true }
        foreach ($key in @($Cache.Keys)) {
            if ($Cache[$key].Folder -eq $dir.FullName -and [IO.Path]::GetExtension($key) -eq $ext -and -not $present.ContainsKey($key)) { $Cache.Remove($key) }
        }
    }
    foreach ($file in $files) {
        $key = $file.FullName
        $stamp = "$($file.Length):$($file.LastWriteTimeUtc.Ticks)"
        $entry = if ($null -ne $Cache) { $Cache[$key] }
        if (-not $entry -or $entry.Stamp -ne $stamp) {
            $record = if ($Read) { try { & $Read $key } catch { $null } } else { Read-JsonFile -Path $key }
            if (-not $record) { continue }
            $entry = [pscustomobject]@{ Folder = $dir.FullName; Stamp = $stamp; Record = $record }
            if ($null -ne $Cache) { $Cache[$key] = $entry }
        }
        [pscustomobject]@{ File = $file; Record = $entry.Record }
    }
}

function Set-HiddenFile {
    # Hides a helper file (a lock, a lock guard, an image's check record) in Explorer, so the shared folders show only
    # what the operator works with (Patrick, 2026-12-21). Writes still work: none of these files is opened with
    # FileMode.Create, which Windows refuses on a hidden file. A file that is gone is skipped.
    param([Parameter(Mandatory)][string]$Path)
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        if (-not ($attributes -band [IO.FileAttributes]::Hidden)) { [IO.File]::SetAttributes($Path, $attributes -bor [IO.FileAttributes]::Hidden) }
    } catch { }
}

function Open-GuardFile {
    # The empty <name>.guard file a job holds open (no sharing) while it changes <name>: two writers, on this PC or
    # another, never change it at once. The file stays (a waiter must not open a different file), hidden.
    param([Parameter(Mandatory)][string]$Path)
    # Rethrown, so a guard that is taken stops the caller as the open did when it was written inline.
    try { $guard = [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') } catch { throw }
    Set-HiddenFile $Path
    $guard
}

$script:TempSweeps = @{}
function Remove-StaleTempFiles {
    <#
    .SYNOPSIS
        Deletes the *.tmp files Save-AtomicTextFile left in -Folder: a writer that lost power, slept or lost the share
        mid-write leaves its temporary file (and Windows its ~RF*.TMP backup of a replace), and the agents rewrite
        their check-in every 30 seconds, so Status\Agents gathered dozens (Patrick, 2026-12-21). Only files older
        than -OlderThanMinutes, so a write in progress is never touched; at most once an hour per folder (-Now for
        tests). Returns how many were deleted.
    #>
    param([Parameter(Mandatory)][string]$Folder, [int]$OlderThanMinutes = 60, [datetime]$Now = (Get-Date))
    $key = $Folder.TrimEnd('\', '/').ToUpperInvariant()
    if ($script:TempSweeps.ContainsKey($key) -and ($Now - $script:TempSweeps[$key]).TotalMinutes -lt 60) { return 0 }
    $script:TempSweeps[$key] = $Now
    $deleted = 0
    $files = try { @([IO.DirectoryInfo]::new($Folder).GetFiles('*.*') | Where-Object { $_.Extension -ieq '.tmp' }) } catch { @() }
    foreach ($f in $files) {
        if (($Now.ToUniversalTime() - $f.LastWriteTimeUtc).TotalMinutes -lt $OlderThanMinutes) { continue }
        try { $f.Attributes = 'Normal'; $f.Delete(); $deleted++ } catch { }
    }
    $deleted
}

function ConvertFrom-IsoTime {
    # A time from a JSON file (written with ToString('o')), or $null when empty or unreadable. ConvertFrom-Json in
    # PowerShell 7 already makes dates of such strings; 5.1 leaves them as strings. -Local: in local time.
    param($Value, [switch]$Local)
    $d = $null
    if ($Value -is [datetime]) { $d = $Value }
    elseif ("$Value") {
        $p = [datetime]::MinValue
        if ([datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$p)) { $d = $p }
    }
    if ($null -eq $d) { return $null }
    if ($Local) { $d.ToLocalTime() } else { $d }
}

# Serials some makers leave in the BIOS of boards they did not fill in: many PCs share them, so a reimage job keyed by
# one could be taken by the wrong PC, and a computer name made from one would be the same on every PC (HP Pavilion
# laptops answer 'Chassis Serial Number' for Win32_SystemEnclosure).
$script:GenericSerials = @('', '0', '00000000', '0123456789', '1234567890', 'NONE', 'N/A', 'NA', 'DEFAULT STRING', 'DEFAULT',
    'TO BE FILLED BY O.E.M.', 'TO BE FILLED BY OEM', 'SYSTEM SERIAL NUMBER', 'SERIAL NUMBER', 'INVALID', 'NOT APPLICABLE',
    'NOT SPECIFIED', 'CHASSIS SERIAL NUMBER', 'XXXXXXXX')

function Test-HardwareSerial {
    param([AllowEmptyString()][AllowNull()][string]$Serial)
    $s = "$Serial".Trim().ToUpperInvariant()
    -not ($s -in $script:GenericSerials -or $s -match '^(.)\1+$')
}

Export-ModuleMember -Function Test-HardwareSerial, Save-JsonFile, Save-AtomicTextFile, Read-JsonFile, Get-JsonFileSnapshot, ConvertFrom-IsoTime, Set-HiddenFile, Open-GuardFile, Remove-StaleTempFiles
