$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$src = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
Import-Module (Join-Path $src 'Console/ConsoleData.psm1') -DisableNameChecking
Import-Module (Join-Path $src 'Console/DriverReport.psm1') -DisableNameChecking
$module = Import-Module (Join-Path $src 'Console/DriverPacks.psm1') -DisableNameChecking -PassThru
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    Initialize-ContentRoot -Path $root
    $dir = Join-Path $root 'DriverSources'
    $folder = Join-Path $dir 'reference'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    'test' | Set-Content (Join-Path $folder 'test.inf')
    $json = Join-Path $dir 'reference.json'
    '{"maker":"ASUSTeK COMPUTER INC.","model":"Book 1"}' | Set-Content $json
    $unknown = [pscustomobject]@{ Maker = 'Acer'; Model = 'Book 1' }
    $result = Get-MissingDriverPacks -ContentRoot $root -UnknownModels @($unknown)
    Assert-Equal $result.Packs.Count 1 'discovers reference PC'
    Assert-Equal $result.NotFound[0].Maker Acer 'same model on another make stays missing'
    $p = $result.Packs[0]
    $job = Join-Path $root job.json
    $p | ConvertTo-Json | Set-Content $job
    $r = Install-VendorDriverPack -ContentRoot $root -Pack (Read-DriverPackJob $job)
    Assert-Equal $r.InfCount 1 'job imports from reference'
    Assert-Equal $r.Path 'ASUSTeK COMPUTER INC%2E\Book 1' 'uses safe import path'
    Assert-Equal (Get-MissingDriverPacks -ContentRoot $root).Packs.Count 0 'installed model skipped'
    Assert-Throws { Install-VendorDriverPack -ContentRoot $root -Pack $p } '*already has drivers*' 'repeat job protects installed drivers'
    $bad = Join-Path $dir 'empty'
    New-Item -ItemType Directory -Path $bad | Out-Null
    '{"maker":"Acme","model":"Empty"}' | Set-Content "$bad.json"
    $p = (Get-MissingDriverPacks -ContentRoot $root).Packs[0]
    Assert-Throws { Install-VendorDriverPack -ContentRoot $root -Pack $p } '*No .inf*' 'empty export fails'
    Assert-Equal (Test-Path (Join-Path $root 'Drivers/Acme/Empty')) False 'failed import publishes no folder'
    Remove-Item "$bad.json"
    $zip = Join-Path $dir 'other.zip'
    Compress-Archive -Path (Join-Path $folder test.inf) -DestinationPath $zip
    '{"maker":"Acer","model":"Book 1"}' | Set-Content (Join-Path $dir 'other.json')
    $p = (Get-MissingDriverPacks -ContentRoot $root).Packs[0]
    Assert-Equal (Install-VendorDriverPack -ContentRoot $root -Pack $p).InfCount 1 'zip pack'
    $web = Join-Path $dir 'web.json'
    $data = @{ maker = 'Framework'; model = 'Laptop'; url = 'https://example.org/pack.zip'; sha256 = ('0' * 64) }
    $data | ConvertTo-Json | Set-Content $web
    & $module {
        param($zip)
        $script:testZip = $zip
        function script:Save-WebFile($Destination) {
            New-Item -ItemType Directory -Path (Split-Path $Destination) -Force | Out-Null
            Copy-Item $script:testZip $Destination
        }
    } $zip
    $p = (Get-MissingDriverPacks -ContentRoot $root).Packs[0]
    Assert-Throws { Install-VendorDriverPack -ContentRoot $root -Pack $p } '*SHA-256 mismatch*' 'reject wrong digest'
    $data.sha256 = (Get-FileHash $zip).Hash
    $data | ConvertTo-Json | Set-Content $web
    Assert-Throws { Install-VendorDriverPack -ContentRoot $root -Pack $p } '*changed*' 'stale job rejected'
    $p = (Get-MissingDriverPacks -ContentRoot $root).Packs[0]
    Assert-Equal (Install-VendorDriverPack -ContentRoot $root -Pack $p).InfCount 1 'verified download'
    Copy-Item $web (Join-Path $dir 'duplicate.json')
    Assert-Equal (Get-MissingDriverPacks -ContentRoot $root -Rows @()).Errors.Count 1 'ambiguous sources rejected'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
Complete-Tests
