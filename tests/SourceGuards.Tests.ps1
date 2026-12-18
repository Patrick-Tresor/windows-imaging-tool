# Exercise the same production source checks that CI runs, using small fixtures.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$check = Join-Path $PSScriptRoot 'Test-SourceReferences.ps1'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('source-check-' + [guid]::NewGuid())
try {
    $null = New-Item -Path $dir -ItemType Directory
    $file = Join-Path $dir 'DeployCommon.Example.ps1'
    foreach ($call in 'Save-JsonFile -InputObject @{ one = 1 }', 'Save-JsonFile -InputObject:@(1,2)') {
        Set-Content -LiteralPath $file -Value $call
        Assert-Throws { & $check -SourcePath $dir } '*explicit JSON depth*' "reject missing depth for $call"
        Set-Content -LiteralPath $file -Value "$call -Depth 6"
        & $check -SourcePath $dir
    }
    Set-Content -LiteralPath $file -Value 'try { Get-Date } catch [Exception] { }'
    Assert-Throws { & $check -SourcePath $dir } '*empty catch blocks*' 'detect a new silent catch, including typed handlers'
    Set-Content -LiteralPath $file -Value 'try { Get-Date } catch { Write-Warning $_ } # catch { }'
    & $check -SourcePath $dir
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
Complete-Tests
