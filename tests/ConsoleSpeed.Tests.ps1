# How long the console's lists take to read on a content root the size of a real one (New-BusyContentRoot), read the
# way the console's background reader reads them (Common\Inventory.ps1, one template cache per batch): how long a
# tab waits for its rows. Each is read twice: the first read is a console start, the second a tab opened again with
# nothing changed, which reuses what did not change (application and task packs, what DISM said about images).
# The times are printed (TIME lines) so a slow list shows in the checks; a second read over its limit fails.
# Run: powershell -File tests/ConsoleSpeed.Tests.ps1

$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $repo 'src/MediaContent.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -DisableNameChecking
Import-Module (Join-Path $repo 'src/Console/DriverReport.psm1') -Force -DisableNameChecking

function Measure-Read([string]$Name, [scriptblock]$Read, [int]$AgainUnderMs) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $rows = @(& $Read)
    $first = [int]$clock.Elapsed.TotalMilliseconds
    $clock.Restart()
    $again = @(& $Read)
    $second = [int]$clock.Elapsed.TotalMilliseconds
    Write-Host ('TIME {0,-28} first {1,6} ms, again {2,6} ms ({3} rows)' -f $Name, $first, $second, $rows.Count)
    Assert-Equal $again.Count $rows.Count "$Name : the same rows the second time"
    if ($second -gt $AgainUnderMs) { Assert-Equal "$second ms" "under $AgainUnderMs ms" "$Name : opened again quickly" }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("console-speed-" + [guid]::NewGuid().ToString('N'))
try {
    New-BusyContentRoot -Path $root
    Measure-Read 'Templates + Media list' { $c = @{}; Get-AnswerFileRows -ContentRoot $root -ReadCache $c; Get-MediaAnswerChoices -ContentRoot $root -ReadCache $c } 2000
    Measure-Read 'Images (rows, used by)' { Get-ImageUsage -ContentRoot $root -ReadCache @{}; Get-ImageList -ContentRoot $root } 1500
    Measure-Read 'Apps and Tasks (rows)' { Get-LibraryRows -ContentRoot $root -ReadCache @{} } 1500
    Measure-Read 'Driver Library (rows)' { Get-DriverCatalogRows -ContentRoot $root -DeferCount } 500
    Measure-Read 'Driver Library (counts)' { Get-DriverCatalogRows -ContentRoot $root } 3000
    Measure-Read 'Unknown models' { Get-UnknownModels -ContentRoot $root } 500

    # A template changed: its next read sees the change (the kept copy is only for an unchanged file).
    $t = Join-Path $root 'Templates/Template1.xml'
    $before = @(Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Template1')[0].Apps
    $x = [IO.File]::ReadAllText($t) -replace '<application order="10">[^<]*</application>', ''
    [IO.File]::WriteAllText($t, $x)
    $after = @(Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Template1')[0].Apps
    Assert-Equal "$before>$after" '10>9' 'a changed template is read again'
    # An application changed: the template that uses it sees the new problem.
    $app = @(Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Template2')[0]
    $name = @((Read-AnswerFile -Path (Join-Path $root 'Templates/Template2.xml') -SkipValidation).Applications)[0]
    Remove-Item -LiteralPath (Join-Path $root "Applications/$name/setup.exe")
    $now = @(Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Template2')[0]
    Assert-Equal "$($app.Status)|$($now.Issues -join ' ')" "Ready|Application ${name}: The installer setup.exe is not in the application folder." 'a removed installer shows at once, though its app.json did not change'
    $json = Join-Path $root "Applications/$name/app.json"
    [IO.File]::WriteAllText($json, ([IO.File]::ReadAllText($json) -replace '"setup.exe /S"', '""'))
    $now = @(Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Template2')[0]
    Assert-Equal ("$($now.Issues -join ' ')" -like "*Application ${name}:*no command*") $true 'a changed app.json is read again'
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'Console speed checks passed.'
