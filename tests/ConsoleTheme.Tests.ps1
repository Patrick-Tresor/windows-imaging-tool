# The console's light/dark looks (src/Console/Theme.psm1): both theme tables cover every brush of Styles.xaml with
# a #RRGGBB colour, the choice round-trips through console.json, and the toggle is wired (button in MainWindow.xaml,
# click handler in ImagingConsole.ps1, every new window themed in XamlWindow.psm1).
# Run: pwsh -File tests/ConsoleTheme.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/Theme.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Every brush key of Styles.xaml has a colour in both looks, and every colour is #RRGGBB.
$raw = Get-Content -Raw (Join-Path $repo 'src/Console/Styles.xaml')
$brushKeys = @([regex]::Matches($raw, '<SolidColorBrush x:Key="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
Assert-Equal ($brushKeys.Count -gt 20) $true "Styles.xaml has $($brushKeys.Count) brushes to cover"
foreach ($theme in 'Light', 'Dark') {
    $colors = Get-ThemeBrushColors -Theme $theme
    Assert-Equal @($colors.Keys).Count $brushKeys.Count "$theme covers every Styles.xaml brush"
    foreach ($k in $brushKeys) { Assert-Equal $colors.Contains($k) $true "$theme has $k" }
    foreach ($v in $colors.Values) { Assert-Equal ($v -match '^#[0-9A-Fa-f]{6}$') $true "$theme colour $v is #RRGGBB" }
}

# Unknown looks are refused.
Assert-Throws { Get-ThemeBrushColors -Theme 'Blue' } 'an unknown theme throws'
Assert-Throws { Set-ConsoleTheme -Theme 'Blue' } 'saving an unknown theme throws'

# The choice round-trips through console.json (APPDATA pointed at a temp folder for the test).
$savedAppData = $env:APPDATA
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('theme-test-' + [guid]::NewGuid())
$env:APPDATA = $tmp
try {
    Assert-Equal (Get-ConsoleTheme) 'Light' 'no saved theme defaults to Light'
    Assert-Equal (Set-ConsoleTheme -Theme 'Dark') 'Dark' 'saving returns the theme'
    Assert-Equal (Get-ConsoleTheme) 'Dark' 'the saved theme reads back'
    $cfgPath = [IO.Path]::Combine($tmp, 'ImagingConsole', 'console.json')
    Assert-Equal ((Get-Content -Raw $cfgPath) -match '"theme"\s*:\s*"Dark"') $true 'console.json holds the theme'
    Set-ConsoleTheme -Theme 'Light' | Out-Null
    Assert-Equal (Get-ConsoleTheme) 'Light' 'switching back saves Light'
}
finally {
    $env:APPDATA = $savedAppData
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# The toggle is wired: button in the window, click handler in the console, every new window themed.
$xaml = Get-Content -Raw (Join-Path $repo 'src/Console/MainWindow.xaml')
$code = Get-Content -Raw (Join-Path $repo 'src/Console/ImagingConsole.ps1')
$xw = Get-Content -Raw (Join-Path $repo 'src/Console/XamlWindow.psm1')
Assert-Equal ($xaml -match 'x:Name="BtnTheme"') $true 'the theme button is in MainWindow.xaml'
Assert-Equal ($code -match 'BtnTheme\.Add_Click') $true 'the theme button is wired in ImagingConsole.ps1'
Assert-Equal ($xw -match 'Apply-ConsoleTheme -Window \$window') $true 'every new window gets the saved look'
