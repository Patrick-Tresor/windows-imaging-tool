# Plain-PowerShell tests for Test-ImageFile (src/DeployCommon.psm1): the check WinPE runs on the .wim or .esd before a
# disk is erased for it (2026-12-13 list, item 9). The images here are small files laid out like a WIM: the 208-byte
# header, data, a lookup table, XML and an integrity table of SHA-1 chunk hashes. Run: pwsh -File tests/ImageFileCheck.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

function New-FakeWim {
    # A WIM-shaped file: header | data | lookup table | XML | integrity table (chunks of -Chunk bytes from the end of
    # the header to the end of the lookup table, as WIMGAPI writes them).
    param([Parameter(Mandatory)][string]$Path, [int]$Images = 2, [int]$Chunk = 1000, [int]$DataBytes = 3500, [switch]$NoIntegrity, [int]$Parts = 1)
    $data = New-Object byte[] $DataBytes
    (New-Object Random 7).NextBytes($data)
    $lookup = New-Object byte[] 150
    (New-Object Random 9).NextBytes($lookup)
    $xml = [Text.Encoding]::Unicode.GetBytes('<WIM><IMAGE INDEX="1"/></WIM>')
    $lookupOffset = 208 + $data.Length
    $xmlOffset = $lookupOffset + $lookup.Length
    $covered = New-Object byte[] ($data.Length + $lookup.Length)
    [Array]::Copy($data, 0, $covered, 0, $data.Length)
    [Array]::Copy($lookup, 0, $covered, $data.Length, $lookup.Length)
    $sha = [Security.Cryptography.SHA1]::Create()
    $entries = [int][Math]::Ceiling($covered.Length / $Chunk)
    $table = New-Object IO.MemoryStream
    $tw = New-Object IO.BinaryWriter($table)
    $tw.Write([uint32](12 + 20 * $entries)); $tw.Write([uint32]$entries); $tw.Write([uint32]$Chunk)
    for ($i = 0; $i -lt $entries; $i++) {
        $n = [Math]::Min($Chunk, $covered.Length - $i * $Chunk)
        $tw.Write($sha.ComputeHash($covered, $i * $Chunk, $n))
    }
    $tableBytes = $table.ToArray()
    $integrityOffset = $xmlOffset + $xml.Length
    $resource = {
        param($Size, $Offset)
        $b = New-Object byte[] 24
        [Array]::Copy([BitConverter]::GetBytes([int64]$Size), 0, $b, 0, 7)
        $b[7] = 0x02
        [Array]::Copy([BitConverter]::GetBytes([int64]$Offset), 0, $b, 8, 8)
        [Array]::Copy([BitConverter]::GetBytes([int64]$Size), 0, $b, 16, 8)
        , $b
    }
    $header = New-Object byte[] 208
    [Array]::Copy([Text.Encoding]::ASCII.GetBytes('MSWIM'), 0, $header, 0, 5)
    [Array]::Copy([BitConverter]::GetBytes([uint32]208), 0, $header, 8, 4)
    [Array]::Copy([BitConverter]::GetBytes([uint16]1), 0, $header, 40, 2)
    [Array]::Copy([BitConverter]::GetBytes([uint16]$Parts), 0, $header, 42, 2)
    [Array]::Copy([BitConverter]::GetBytes([uint32]$Images), 0, $header, 44, 4)
    [Array]::Copy((& $resource $lookup.Length $lookupOffset), 0, $header, 48, 24)
    [Array]::Copy((& $resource $xml.Length $xmlOffset), 0, $header, 72, 24)
    if (-not $NoIntegrity) { [Array]::Copy((& $resource $tableBytes.Length $integrityOffset), 0, $header, 124, 24) }
    $out = New-Object IO.MemoryStream
    foreach ($part in $header, $data, $lookup, $xml) { $out.Write($part, 0, $part.Length) }
    if (-not $NoIntegrity) { $out.Write($tableBytes, 0, $tableBytes.Length) }
    [IO.File]::WriteAllBytes($Path, $out.ToArray())
}

$dir = Join-Path ([IO.Path]::GetTempPath()) "ImageFileCheck-$([guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory($dir)
try {
    $wim = Join-Path $dir 'Good.wim'
    New-FakeWim -Path $wim
    $r = Test-ImageFile -Path $wim -Index 2
    Assert-Equal "$($r.Ok)|$($r.Problem)" 'True|' 'a whole image passes'
    Assert-Equal ($r.Checked -like '*2 edition(s)*checksums of 3 of 4 chunks match*') $true 'the log line says what was checked'

    Assert-Equal (Test-ImageFile -Path $wim -Index 3).Problem 'the image has 2 edition(s), not index 3' 'an index the image does not have is refused'
    Assert-Equal (Test-ImageFile -Path (Join-Path $dir 'none.wim')).Problem 'the image file is missing' 'a missing file is refused'

    # A copy cut short: the end of the file (XML and integrity table) is gone.
    $short = Join-Path $dir 'Short.wim'
    $bytes = [IO.File]::ReadAllBytes($wim)
    [IO.File]::WriteAllBytes($short, $bytes[0..($bytes.Length - 40)])
    Assert-Equal ((Test-ImageFile -Path $short).Problem -like '*incomplete*past the end of the file*') $true 'an image cut short is refused'
    [IO.File]::WriteAllBytes($short, $bytes[0..100])
    Assert-Equal ((Test-ImageFile -Path $short).Problem -like '*too short*') $true 'a file shorter than the header is refused'

    # One byte changed in the middle chunk (sampled): its checksum no longer matches.
    $bad = Join-Path $dir 'Damaged.wim'
    $damaged = [byte[]]$bytes.Clone()
    $damaged[208 + 1500] = $damaged[208 + 1500] -bxor 0xFF
    [IO.File]::WriteAllBytes($bad, $damaged)
    Assert-Equal (Test-ImageFile -Path $bad).Problem 'the image file is damaged: chunk 2 of 4 does not match its checksum' 'a damaged sampled chunk is refused'
    $damaged = [byte[]]$bytes.Clone()
    $damaged[208 + 3600] = $damaged[208 + 3600] -bxor 0xFF   # last chunk: data end and the lookup table
    [IO.File]::WriteAllBytes($bad, $damaged)
    Assert-Equal ((Test-ImageFile -Path $bad).Problem -like '*chunk 4 of 4*') $true 'damage in the last chunk is refused'

    $damaged = [byte[]]$bytes.Clone()
    $damaged[208 + 2200] = $damaged[208 + 2200] -bxor 0xFF
    [IO.File]::WriteAllBytes($bad, $damaged)
    Assert-Equal (Test-ImageFile -Path $bad).Ok $true 'a quick preview can miss a damaged chunk'
    Assert-Equal ((Test-ImageFile -Path $bad -Full).Problem -like '*chunk 3 of 4*') $true 'the full check (capture, update, Check image) finds unsampled chunks'
    Assert-Equal (Test-ImageFile -Path $bad -Samples 100).Ok $false 'a higher sample count is honored'
    Assert-Equal ((Test-ImageFile -Path $wim -Full).Checked -like '*4 of 4*') $true 'the full check reads every checksum'

    $notWim = Join-Path $dir 'NotWim.wim'
    $plain = [byte[]]$bytes.Clone(); $plain[0] = [byte][char]'X'
    [IO.File]::WriteAllBytes($notWim, $plain)
    Assert-Equal ((Test-ImageFile -Path $notWim).Problem -like '*not a WIM or ESD*') $true 'a file that is not a WIM is refused'

    $split = Join-Path $dir 'Split.swm'
    New-FakeWim -Path $split -Parts 2
    Assert-Equal (Test-ImageFile -Path $split).Problem 'the image is split into 2 parts' 'a split image is refused'

    $noTable = Join-Path $dir 'NoTable.wim'
    New-FakeWim -Path $noTable -NoIntegrity
    $r = Test-ImageFile -Path $noTable
    Assert-Equal $r.MissingIntegrity $true 'the deploy can require confirmation for an image without a table'
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*no integrity table*')" 'True|True' 'an image with no integrity table passes on its header, and the log says the chunks were not checked'

    # A big image: only three chunks are read, so it stays fast whatever the size.
    $big = Join-Path $dir 'Big.wim'
    New-FakeWim -Path $big -DataBytes 2000000 -Chunk 10000
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $r = Test-ImageFile -Path $big
    Assert-Equal "$($r.Ok)|$($r.Checked -like '*3 of 201 chunks*')" 'True|True' 'a 201-chunk image checks a sample of 3 chunks'
    Assert-Equal ($clock.Elapsed.TotalSeconds -lt 5) $true 'and it takes seconds'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

# Deploy-Image.Plan.ps1 runs it while planning and again right before diskpart.
$plan = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.Plan.ps1')
Assert-Equal ([regex]::Matches($plan, 'Assert-ImageFile -Path').Count) 2 'the plan and the final check before diskpart both check the image file'
# The check runs while the wizard waits: no progress step, or the progress window covers the wizard. No full read.
Assert-Equal ($plan -match 'Verifying the image|Test-ImageFile[^\r\n]*-Full') $false 'the image is never read in full before it is applied, and the check shows no progress step'

Complete-Tests
