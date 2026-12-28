# Plain-PowerShell tests for saving shared JSON files.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/JsonFile.psm1') -Force
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# A serial of one repeated character is a placeholder many boards share, not one PC's serial.
foreach ($s in '1111111111', 'FFFFFFFF', ' 9999999 ') {
    Assert-Equal (Test-HardwareSerial $s) $false "serial '$s' (one character repeated) is not a real serial"
}
Assert-Equal (Test-HardwareSerial 'GWHZLG3') $true 'a real serial is accepted'

$root = Join-Path ([IO.Path]::GetTempPath()) ('imaging-json-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$path = Join-Path $root 'shared.json'
$other = "$path.tmp"
$staging = Join-Path $root 'private'
try {
    [IO.File]::WriteAllText($other, 'another writer')
    $lock = [IO.File]::Open($other, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { Save-JsonFile -Path $path -InputObject @{ name = 'first' } }
    finally { $lock.Dispose() }
    Assert-Equal ([IO.File]::ReadAllText($other)) 'another writer' 'a save does not use another writer''s staging file'
    Assert-Equal (Read-JsonFile $path).name 'first' 'a missing destination is created'
    Assert-Equal (([IO.File]::ReadAllBytes($path))[0..2] -join ',') '239,187,191' 'JSON keeps its UTF-8 BOM for Windows PowerShell'

    Save-JsonFile -Path $path -InputObject @{ name = 'second' }
    Assert-Equal (Read-JsonFile $path).name 'second' 'a save replaces an existing destination'
    if ($env:OS -eq 'Windows_NT') {
        $lock = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try { Assert-Throws { Save-JsonFile -Path $path -InputObject @{ name = 'blocked' } } 'a reader that prevents replacement blocks the write' }
        finally { $lock.Dispose() }
        Assert-Equal (Read-JsonFile $path).name 'second' 'a failed replacement leaves the prior file readable'
        [IO.File]::SetAttributes($path, [IO.FileAttributes]::ReadOnly)
        try { Assert-Throws { Save-JsonFile -Path $path -InputObject @{ name = 'refused' } } 'a refused replacement whose fallback is refused too still fails' }
        finally { [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal) }
        Assert-Equal (Read-JsonFile $path).name 'second' 'the refused fallback leaves the prior file in place'
    }
    [void][IO.Directory]::CreateDirectory($staging)
    Save-JsonFile -Path $path -InputObject @{ name = 'private-stage' } -StagingDirectory $staging -NoBom -Compress
    Assert-Equal ([IO.File]::ReadAllText($path)) '{"name":"private-stage"}' 'JSON can use a separate staging directory, without a BOM, in compact form'
    Assert-Equal ([IO.File]::ReadAllBytes($path)[0]) 123 'the no-BOM file starts with its opening brace'
    Assert-Equal (@(Get-ChildItem -LiteralPath $staging -File).Count) 0 'a successful write cleans up the private staging file'
    Assert-Equal (@(Get-ChildItem -LiteralPath $root -File).Count) 2 'only the destination and the unrelated staging file remain'
} finally {
    [IO.File]::Delete($other)
    [IO.File]::Delete($path)
    if ([IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging) }
    [IO.Directory]::Delete($root)
}
# Leftovers in the shared folders (Patrick, 2026-12-21): the temporary files of interrupted writes are deleted once they
# are an hour old, at most once an hour per folder; the guard files are hidden and can be opened again.
$sweep = Join-Path ([IO.Path]::GetTempPath()) ('imaging-sweep-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($sweep)
try {
    $now = Get-Date
    $old = Join-Path $sweep 'abcd1234.xyz.tmp'; $backup = Join-Path $sweep 'PC1.json~RF5b93bea.TMP'; $fresh = Join-Path $sweep 'efgh5678.xyz.tmp'
    $keep = Join-Path $sweep 'PC1.json'
    foreach ($f in $old, $backup, $fresh, $keep) { [IO.File]::WriteAllText($f, '{}') }
    foreach ($f in $old, $backup, $keep) { [IO.File]::SetLastWriteTimeUtc($f, $now.ToUniversalTime().AddHours(-2)) }
    Assert-Equal (Remove-StaleTempFiles -Folder $sweep -Now $now) 2 'temporary files older than an hour are deleted'
    Assert-Equal "$([IO.File]::Exists($old))|$([IO.File]::Exists($backup))|$([IO.File]::Exists($fresh))|$([IO.File]::Exists($keep))" 'False|False|True|True' 'a write in progress and the real files stay'
    [IO.File]::SetLastWriteTimeUtc($fresh, $now.ToUniversalTime().AddHours(-2))
    Assert-Equal (Remove-StaleTempFiles -Folder $sweep -Now $now.AddMinutes(10)) 0 'the folder is swept at most once an hour'
    Assert-Equal (Remove-StaleTempFiles -Folder $sweep -Now $now.AddMinutes(61)) 1 'and again after an hour'
    Assert-Equal (Remove-StaleTempFiles -Folder (Join-Path $sweep 'missing') -Now $now) 0 'a missing folder is skipped'

    $guardPath = Join-Path $sweep 'PC1.guard'
    $g = Open-GuardFile $guardPath
    try {
        if ($env:OS -eq 'Windows_NT') { Assert-Equal ([bool]([IO.File]::GetAttributes($guardPath) -band [IO.FileAttributes]::Hidden)) $true 'a guard file is hidden' }
        Assert-Throws { Open-GuardFile $guardPath } 'a guard held open stops a second writer'
    } finally { $g.Dispose() }
    $g = Open-GuardFile $guardPath
    $g.Dispose()
    Assert-Equal ([IO.File]::Exists($guardPath)) $true 'a hidden guard is opened again and stays'
} finally { [IO.Directory]::Delete($sweep, $true) }

Complete-Tests 'All shared JSON save tests passed.'
