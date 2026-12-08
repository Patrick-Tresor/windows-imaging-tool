# Plain-PowerShell tests for saving shared JSON files.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/JsonFile.psm1') -Force
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('imaging-json-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$path = Join-Path $root 'shared.json'
$other = "$path.tmp"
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
    }
    Assert-Equal (@(Get-ChildItem -LiteralPath $root -File).Count) 2 'only the destination and the unrelated staging file remain'
} finally {
    [IO.File]::Delete($other)
    [IO.File]::Delete($path)
    [IO.Directory]::Delete($root)
}
Complete-Tests 'All shared JSON save tests passed.'
