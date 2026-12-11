# Plain-PowerShell tests for Images > Versions > Compare with current (ImageInventory.psm1): what an image holds, the
# cache next to it, and the list of changes. No image is mounted. Run: pwsh -File tests/ImageInventory.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/ImageInventory.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Assert-Equal (ConvertTo-UpdateName 'Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.2314.1.10') 'Cumulative update 26100.2314' 'a cumulative update'
Assert-Equal (ConvertTo-UpdateName 'Package_for_KB5043080~31bf3856ad364e35~amd64~~26100.1742.1.0') 'KB5043080' 'a KB'
Assert-Equal "[$(ConvertTo-UpdateName 'Microsoft-Windows-Foundation-Package~31bf3856ad364e35~amd64~~10.0.26100.1')]" '[]' 'a Windows part is not an update'

$old = ConvertTo-ImageInventory -Build '26100.2033' -Packages @([pscustomobject]@{ PackageName = 'Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.2033.1.10' }) `
    -Apps @([pscustomobject]@{ DisplayName = 'Microsoft.WindowsStore'; Version = '22409.1401.5.0' }) `
    -Programs @([pscustomobject]@{ DisplayName = 'Google Chrome'; DisplayVersion = '130.0' }, [pscustomobject]@{ DisplayName = '7-Zip'; DisplayVersion = '24.08' })
$new = ConvertTo-ImageInventory -Build '26100.2314' -Packages @([pscustomobject]@{ PackageName = 'Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.2314.1.10' }) `
    -Apps @([pscustomobject]@{ DisplayName = 'Microsoft.WindowsStore'; Version = '22409.1401.5.0' }) `
    -Programs @([pscustomobject]@{ DisplayName = 'Google Chrome'; DisplayVersion = '131.0' }, [pscustomobject]@{ DisplayName = 'Microsoft 365 Apps'; DisplayVersion = '16.0' })
$d = Compare-ImageInventory -Old $old -New $new
Assert-Equal $d.Build '26100.2033 -> 26100.2314' 'the build'
Assert-Equal "$($d.Updates.Added -join ',')|$($d.Updates.Removed -join ',')" 'Cumulative update 26100.2314|Cumulative update 26100.2033' 'the updates'
Assert-Equal "$($d.Programs.Added -join ',')|$($d.Programs.Removed -join ',')" 'Google Chrome 131.0,Microsoft 365 Apps 16.0|7-Zip 24.08,Google Chrome 130.0' 'the programs (a new version is removed + added)'
Assert-Equal "$(@($d.Apps.Added).Count)|$(@($d.Apps.Removed).Count)" '0|0' 'no Store app change'
$text = Format-ImageComparison -Comparison $d -OldLabel 'v1' -NewLabel 'v2'
Assert-Equal "$($text -match '\+ Microsoft 365 Apps 16\.0')|$($text -match '- 7-Zip 24\.08')|$($text -match 'Store apps \(provisioned\):\r?\n  no change')" 'True|True|True' 'the text'
Assert-Equal ((Format-ImageComparison -Comparison (Compare-ImageInventory -Old $old -New $old)) -match 'No change between these two images') $true 'the same image'
# Case is ignored as -contains did, and a big inventory compares in one pass each way.
$caseDiff = Compare-ImageInventory -Old ([pscustomobject]@{ build = '1'; updates = @('KB1'); apps = @(); programs = @('7-Zip 24.08') }) -New ([pscustomobject]@{ build = '1'; updates = @('kb1'); apps = @(); programs = @('7-zip 24.08') })
Assert-Equal "$(@($caseDiff.Updates.Added).Count)|$(@($caseDiff.Programs.Removed).Count)" '0|0' 'a change of case only is no change'
$big = @(1..20000 | ForEach-Object { "Program $_ 1.0" })
$watch = [Diagnostics.Stopwatch]::StartNew()
$bigDiff = Compare-ImageInventory -Old ([pscustomobject]@{ build = '1'; updates = $big; apps = @(); programs = @() }) -New ([pscustomobject]@{ build = '1'; updates = @($big + 'KB9'); apps = @(); programs = @() })
$watch.Stop()
Assert-Equal "$(@($bigDiff.Updates.Added) -join ',')|$(@($bigDiff.Updates.Removed).Count)" 'KB9|0' '20,000 lines: the one new line found'
Assert-Equal ($watch.Elapsed.TotalSeconds -lt 20) $true "20,000 lines compare quickly ($([int]$watch.Elapsed.TotalSeconds) s)"

$dir = Join-Path ([IO.Path]::GetTempPath()) ("inventory-" + [guid]::NewGuid())
try {
    [void][IO.Directory]::CreateDirectory($dir)
    $wim = Join-Path $dir 'Win11.wim'
    [IO.File]::WriteAllText($wim, 'image')
    Save-ImageInventory -ImagePath $wim -Inventory $old
    Assert-Equal (Read-ImageInventory -ImagePath $wim).build '26100.2033' 'the cache is used for the same file'
    [IO.File]::WriteAllText($wim, 'another image')
    Assert-Equal "[$(Read-ImageInventory -ImagePath $wim)]" '[]' 'a changed image file is read again'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All image inventory tests passed'
