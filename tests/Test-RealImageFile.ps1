# Checks Test-ImageFile (src/DeployCommon.psm1) on images DISM itself writes, not only on the fake WIMs of
# tests/ImageFileCheck.Tests.ps1: a .wim captured with /CheckIntegrity, the same file after a second edition is
# appended, the .esd that "Smallest" compression exports, and an export with no integrity table. Each one must pass,
# and a damaged or cut-short copy must not (2026-12-13 list after PR 289, item 1). If DISM's integrity table covered
# another part of the file than Test-ImageFile assumes, every deploy would stop on a good image: this catches that.
# Needs Windows, dism.exe and an elevated shell (the GitHub runner). Not a *.Tests.ps1 file, so Run-All skips it.
# Run: powershell -NoProfile -File tests\Test-RealImageFile.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$dism = Join-Path $env:WINDIR 'System32\dism.exe'
if (-not (Test-Path -LiteralPath $dism)) { throw 'dism.exe not found: run this on Windows.' }

function Invoke-Dism([string[]]$Arguments) {
    $out = & $dism @Arguments '/English' 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "dism $($Arguments[0]) failed ($LASTEXITCODE): $(($out | Select-Object -Last 5) -join ' ')" }
}

$dir = Join-Path ([IO.Path]::GetTempPath()) ("realwim-" + [guid]::NewGuid().ToString('N'))
try {
    # Two folders of incompressible files, so the images span several 10 MB integrity chunks.
    $rand = New-Object Random 11
    foreach ($set in 'one', 'two') {
        $src = Join-Path $dir "src-$set"
        [void][IO.Directory]::CreateDirectory((Join-Path $src 'Windows\System32'))
        for ($i = 0; $i -lt 4; $i++) {
            $bytes = New-Object byte[] (6MB + $i * 1000)
            $rand.NextBytes($bytes)
            [IO.File]::WriteAllBytes((Join-Path $src "Windows\System32\file$i.bin"), $bytes)
        }
        [IO.File]::WriteAllText((Join-Path $src 'readme.txt'), "edition $set")
    }

    $wim = Join-Path $dir 'Test.wim'
    Invoke-Dism @('/Capture-Image', "/ImageFile:$wim", "/CaptureDir:$(Join-Path $dir 'src-one')", '/Name:One', '/Compress:max', '/CheckIntegrity')
    $r = Test-ImageFile -Path $wim -Index 1
    Write-Host "Captured .wim: $($r.Checked) $($r.Problem)"
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*chunks match*')" 'True|True' 'a .wim DISM captured with /CheckIntegrity passes, chunk checksums included'

    Invoke-Dism @('/Append-Image', "/ImageFile:$wim", "/CaptureDir:$(Join-Path $dir 'src-two')", '/Name:Two', '/CheckIntegrity')
    $r = Test-ImageFile -Path $wim -Index 2
    Write-Host "Appended .wim: $($r.Checked) $($r.Problem)"
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*2 edition(s)*chunks match*')" 'True|True' 'the same .wim with a second edition appended passes for index 2'
    Assert-Equal ((Test-ImageFile -Path $wim -Index 3).Ok) $false 'and index 3 is refused'

    $esd = Join-Path $dir 'Test.esd'
    Invoke-Dism @('/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:1', "/DestinationImageFile:$esd", '/Compress:recovery', '/CheckIntegrity')
    $r = Test-ImageFile -Path $esd -Index 1
    Write-Host "Exported .esd: $($r.Checked) $($r.Problem)"
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*chunks match*')" 'True|True' 'an .esd exported with /Compress:recovery /CheckIntegrity passes'

    $plain = Join-Path $dir 'Plain.wim'
    Invoke-Dism @('/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:2', "/DestinationImageFile:$plain", '/Compress:fast')
    $r = Test-ImageFile -Path $plain -Index 1
    Write-Host "Export with no integrity table: $($r.Checked) $($r.Problem)"
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*no integrity table*')" 'True|True' 'an export with no integrity table passes on its header'

    # Exercise the real apply options with the same read-only lock held by the deployment worker.
    # Apply to empty scratch folders, never a physical disk.
    foreach ($file in $wim, $esd, $plain) {
        $dest = [IO.Directory]::CreateDirectory("$file-applied").FullName
        $source = [IO.File]::Open($file, 'Open', 'Read', 'Read')
        try {
            $check = Test-ImageFile -Path $file -Index 1 -Full
            Assert-Equal $check.Ok $true "$file passes pre-deployment verification $($check.Problem)"
            Invoke-Dism @('/Apply-Image', "/ImageFile:$file", '/Index:1', "/ApplyDir:$dest", '/CheckIntegrity', '/Verify')
            $expected = if ($file -eq $plain) { 'edition two' } else { 'edition one' }
            Assert-Equal ([IO.File]::ReadAllText((Join-Path $dest 'readme.txt'))) $expected "applied the selected edition from $file"
        } finally { $source.Dispose() }
    }

    # A byte changed in the first chunk (right after the header) is found.
    $damaged = Join-Path $dir 'Damaged.wim'
    $bytes = [IO.File]::ReadAllBytes($wim)
    $bytes[208 + 4096] = $bytes[208 + 4096] -bxor 0xFF
    [IO.File]::WriteAllBytes($damaged, $bytes)
    Assert-Equal ((Test-ImageFile -Path $damaged -Index 1).Problem -like '*damaged*chunk 1 *') $true 'a changed byte in a checked chunk is found'

    # A copy cut short is found.
    $short = Join-Path $dir 'Short.wim'
    $fs = [IO.File]::Create($short)
    try { $fs.Write($bytes, 0, [int]($bytes.Length * 0.8)) } finally { $fs.Dispose() }
    Assert-Equal ((Test-ImageFile -Path $short -Index 1).Problem -like '*incomplete*') $true 'a copy cut short is refused'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
