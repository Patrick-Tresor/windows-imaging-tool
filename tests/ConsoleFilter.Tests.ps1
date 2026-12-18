# The console's "Filter rows" boxes: Select-ConsoleRows narrows a list's rows by text (any column,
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
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text '').Count 3 'empty filter keeps all rows'
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text '   ').Count 3 'whitespace filter keeps all rows'

# Case-insensitive, across all columns (text, kind, numbers).
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text 'win11')[0].Name 'Win11-Enterprise' 'filter matches the name, any case'
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text 'DRIVER').Count 1 'filter matches another column, any case'
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text '5.2').Count 1 'filter matches a number column'
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text 'zzz').Count 0 'no match gives an empty list'

# Wrapped in @() like the console does: one match still becomes a list that ItemsSource accepts.
Assert-Equal @(Select-ConsoleRows -Rows $rows -Text 'iot').Count 1 'one match is one row when wrapped in @()'

# No rows at all.
Assert-Equal @(Select-ConsoleRows -Rows $null -Text 'x').Count 0 'null rows give an empty list'
Assert-Equal @(Select-ConsoleRows -Rows @() -Text '').Count 0 'no rows give an empty list'

# Every filter box in the window exists and is wired to its grid (a box added to the XAML but not wired, or the
# other way round, fails here).
$xaml = Get-Content -Raw (Join-Path $repo 'src/Console/MainWindow.xaml')
$code = (Get-ConsoleCode)
# Only the long lists have one (Patrick, 2026-12-04): Images and Answer Files hold a few rows each.
foreach ($box in @('TxtFilterDrivers', 'TxtFilterLibrary', 'TxtFilterComputers', 'TxtFilterDash')) {
    Assert-Equal ($xaml -match [regex]::Escape("x:Name=`"$box`"")) $true "$box is in MainWindow.xaml"
    Assert-Equal ($code -match [regex]::Escape("$box.Add_TextChanged")) $true "$box is wired in ImagingConsole.ps1"
}
foreach ($box in @('TxtFilterImages', 'TxtFilterAnswers')) {
    Assert-Equal ($xaml -match [regex]::Escape("x:Name=`"$box`"")) $false "no ${box}: a short list needs no filter"
}

# What the grid is given (Get-ListFilterSource): a live list as itself while the box is empty, so rows added later
# show; otherwise an array whose rows that report their own changes are the real objects, not PSObject wrappers
# (WPF never sees a wrapped row change: driver download progress didn't show, 2026-12-05).
if (-not ('FilterTest.LiveRow' -as [type])) {
    Add-Type -TypeDefinition @'
using System.ComponentModel;
namespace FilterTest {
    public class LiveRow : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        public string Name { get; set; }
        public void Touch() { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs("Name")); }
    }
    public static class Probe {
        public static bool Wrapped(object[] rows, int i) { return rows[i].GetType().FullName == "System.Management.Automation.PSObject"; }
    }
}
'@
}
$live = New-Object 'Collections.ObjectModel.ObservableCollection[FilterTest.LiveRow]'
foreach ($n in 'Latitude 5521', 'ThinkPad T14') { $r = New-Object FilterTest.LiveRow; $r.Name = $n; $live.Add($r) }
$src = Get-ListFilterSource -Rows $live -Text ''
Assert-Equal ([object]::ReferenceEquals($src, $live)) $true 'grid source: an empty filter shows the live list itself'
$src = Get-ListFilterSource -Rows $live -Text 'latitude'
Assert-Equal "$($src.Count)|$([FilterTest.Probe]::Wrapped($src, 0))" '1|False' 'grid source: a filtered live row is the real object, not a PSObject'
$src = Get-ListFilterSource -Rows $rows -Text ''
Assert-Equal "$($src.GetType().Name)|$($src.Count)" 'Object[]|3' 'grid source: plain rows stay a plain array'
$one = Get-ListFilterSource -Rows $rows -Text 'iot'
Assert-Equal "$($one.GetType().Name)|$($one.Count)" 'Object[]|1' 'grid source: one match is still an array'

# Large-list typing is batched per search box. Empty searches and small lists
# must update synchronously, including the Dashboard's programmatic clear.
$helpers = Get-Content -Raw (Join-Path $repo 'src/Console/Common/Helpers.ps1')
$section = $helpers.Substring($helpers.IndexOf('$script:filterTimers ='))
. ([scriptblock]::Create($section.Substring(0, $section.IndexOf('function Set-ListFilter'))))
function Invoke-Safely([scriptblock]$Action) { & $Action }
$box = @{ Name='Filter'; Text='ab' }
$seen = [Collections.Generic.List[string]]::new()
Request-ListFilter $box 5 { $seen.Add('small') }
Assert-Equal ($seen -join ',') 'small' 'small lists filter immediately'
if ($env:OS -eq 'Windows_NT') {
    Add-Type -AssemblyName PresentationFramework
    Request-ListFilter $box 200 { $seen.Add('old') }
    Request-ListFilter $box 200 { $seen.Add('latest') }
    Assert-Equal ($seen -join ',') 'small' 'typing does not scan the large list on each key'
    $frame = [Windows.Threading.DispatcherFrame]::new()
    $limit = [Windows.Threading.DispatcherTimer]::new()
    $limit.Interval = [TimeSpan]::FromMilliseconds(450)
    $limit.Add_Tick({ $limit.Stop(); $frame.Continue = $false })
    $limit.Start()
    [Windows.Threading.Dispatcher]::PushFrame($frame)
    Assert-Equal ($seen -join ',') 'small,latest' 'one update after a burst of typing'
    Request-ListFilter $box 200 { $seen.Add('cancelled') }
    $box.Text = ''
    Request-ListFilter $box 200 { $seen.Add('cleared') }
    Assert-Equal $filterTimers.Filter.IsEnabled $false 'clear cancels a pending filter'
    Assert-Equal ($seen -join ',') 'small,latest,cleared' 'clear restores the whole list immediately'
}
Complete-Tests
