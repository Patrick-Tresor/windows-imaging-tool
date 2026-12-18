# What a walk through every file of a folder found (the Driver Library's driver counts, the Media tab's pack sizes),
# kept in %LOCALAPPDATA%\ImagingConsole\folder-scans.json between console starts and asked again only for a folder
# that changed. Walking every file of every pack on the share each time a tab opened was slow on a big library.
#
# A folder "changed" when its tree stamp changed: how many folders it holds and the newest folder time among them.
# A file added, removed or renamed anywhere in the tree changes the time of the folder it is in. A file replaced in
# place does not, so a result is also asked again once it is a day old.

$script:scans = @{}
$script:scansLoaded = $false
$script:MaxScanAge = [TimeSpan]::FromDays(1)

function Get-FolderScanCachePath {
    if (-not $env:LOCALAPPDATA) { return '' }
    [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'folder-scans.json')
}

function Read-FolderScanFile {
    $map = @{}
    $path = Get-FolderScanCachePath
    if (-not $path -or -not [IO.File]::Exists($path)) { return $map }
    try {
        foreach ($e in @(([IO.File]::ReadAllText($path) | ConvertFrom-Json).scans)) {
            if ($e.Key -and $e.Stamp) { $map[$e.Key] = [pscustomobject]@{ Stamp = "$($e.Stamp)"; Time = [datetime]$e.Time; Value = $e.Value } }
        }
    } catch { }   # a damaged file: every folder is walked again
    $map
}

function Save-FolderScanFile([string]$Key) {
    $path = Get-FolderScanCachePath
    if (-not $path) { return }
    try {
        # Another console part (the Driver Library and the Media tab run in their own background threads) may have
        # saved its own results since this one read the file: keep them, put this folder's result over them.
        $map = Read-FolderScanFile
        $map[$Key] = $script:scans[$Key]
        $data = [pscustomobject]@{ scans = @(foreach ($k in $map.Keys) {
            [pscustomobject]@{ Key = $k; Stamp = $map[$k].Stamp; Time = $map[$k].Time.ToString('o'); Value = $map[$k].Value }
        }) }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $tmp = "$path.$PID.tmp"
        [IO.File]::WriteAllText($tmp, ($data | ConvertTo-Json -Depth 6))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
    } catch {
        try { if ($tmp -and [IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch { }
    }
}

function Get-FolderTreeStamp {
    # How many folders the tree holds and the newest folder time in it. Listing folders only reads a small part of
    # what listing every file reads. Empty when the folder can't be read.
    param([Parameter(Mandatory)][string]$Folder)
    try {
        $root = [IO.DirectoryInfo]::new($Folder)
        if (-not $root.Exists) { return '' }
        $count = 0
        $newest = [IO.Directory]::GetLastWriteTimeUtc($root.FullName).Ticks
        # Each folder's time asked of the folder itself: the time a folder listing gives for a sub-folder comes from
        # its parent's entry, which NTFS updates late, so a driver just added would not change the stamp.
        foreach ($d in [IO.Directory]::EnumerateDirectories($root.FullName, '*', [IO.SearchOption]::AllDirectories)) {
            $count++
            $t = [IO.Directory]::GetLastWriteTimeUtc($d).Ticks
            if ($t -gt $newest) { $newest = $t }
        }
        "$count|$newest"
    } catch { '' }
}

function Get-CachedFolderScan {
    <#
    .SYNOPSIS
        Runs -Scan for -Folder, or gives what it gave last time when the folder has not changed since (and that
        result is less than a day old). -Kind tells apart two scans of the same folder (a count, sizes).
        A folder that can't be stamped is scanned each time and nothing is kept.
    #>
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][scriptblock]$Scan
    )
    if (-not $script:scansLoaded) { $script:scans = Read-FolderScanFile; $script:scansLoaded = $true }
    $key = "$Kind|$($Folder.TrimEnd('\', '/').ToLowerInvariant())"
    $stamp = Get-FolderTreeStamp -Folder $Folder
    if (-not $stamp) { return & $Scan }
    $known = $script:scans[$key]
    if ($known -and $known.Stamp -eq $stamp -and ([datetime]::UtcNow - $known.Time.ToUniversalTime()) -lt $script:MaxScanAge) {
        return $known.Value
    }
    $value = & $Scan
    $script:scans[$key] = [pscustomobject]@{ Stamp = $stamp; Time = [datetime]::UtcNow; Value = $value }
    Save-FolderScanFile -Key $key
    $value
}

Export-ModuleMember -Function Get-FolderTreeStamp, Get-CachedFolderScan
