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
Complete-Tests 'All shared JSON save tests passed.'
