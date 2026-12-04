# The console's "Filter rows" boxes: Filter-ConsoleRows narrows a list's rows by text (any column,
# case-insensitive), and every filter box in MainWindow.xaml is wired to its grid in ImagingConsole.ps1.
# Run: pwsh -File tests/ConsoleFilter.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$rows = @(
    [pscustomobject]@{ Name = 'Win11-Enterprise'; Kind = 'Image'; SizeGB = 5.2 }
    [pscustomobject]@{ Name = 'Win10-IoT'; Kind = 'Image'; SizeGB = 4.1 }
    [pscustomobject]@{ Name = 'Latitude 5521'; Kind = 'Driver'; SizeGB = 0 }
)

# Empty or whitespace filter keeps every row.
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text '').Count 3 'empty filter keeps all rows'
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text '   ').Count 3 'whitespace filter keeps all rows'

# Case-insensitive, across all columns (text, kind, numbers).
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text 'win11')[0].Name 'Win11-Enterprise' 'filter matches the name, any case'
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text 'DRIVER').Count 1 'filter matches another column, any case'
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text '5.2').Count 1 'filter matches a number column'
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text 'zzz').Count 0 'no match gives an empty list'

# Wrapped in @() like the console does: one match still becomes a list that ItemsSource accepts.
Assert-Equal @(Filter-ConsoleRows -Rows $rows -Text 'iot').Count 1 'one match is one row when wrapped in @()'

# No rows at all.
Assert-Equal @(Filter-ConsoleRows -Rows $null -Text 'x').Count 0 'null rows give an empty list'
Assert-Equal @(Filter-ConsoleRows -Rows @() -Text '').Count 0 'no rows give an empty list'

# Every filter box in the window exists and is wired to its grid (a box added to the XAML but not wired, or the
# other way round, fails here).
$xaml = Get-Content -Raw (Join-Path $repo 'src/Console/MainWindow.xaml')
$code = Get-Content -Raw (Join-Path $repo 'src/Console/ImagingConsole.ps1')
# Only the long lists have one (Patrick, 2026-12-04): Images and Answer Files hold a few rows each.
foreach ($box in @('TxtFilterDrivers', 'TxtFilterLibrary', 'TxtFilterAd', 'TxtFilterDash')) {
    Assert-Equal ($xaml -match [regex]::Escape("x:Name=`"$box`"")) $true "$box is in MainWindow.xaml"
    Assert-Equal ($code -match [regex]::Escape("$box.Add_TextChanged")) $true "$box is wired in ImagingConsole.ps1"
}
foreach ($box in @('TxtFilterImages', 'TxtFilterAnswers')) {
    Assert-Equal ($xaml -match [regex]::Escape("x:Name=`"$box`"")) $false "no ${box}: a short list needs no filter"
}
