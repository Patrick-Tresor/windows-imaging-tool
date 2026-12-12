# The admin console opens without a black console window behind it: ImagingConsole.cmd hands off with start and
# closes, PowerShell runs hidden, and the elevated relaunch stays hidden too. A startup error then shows in a
# message box and a log instead of vanishing with the hidden window.
# Run: pwsh -File tests/ConsoleWindow.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$launcher = @(Get-Content -LiteralPath (Join-Path $repo 'ImagingConsole.cmd') | Where-Object { $_ -match '(?i)powershell' -and $_ -notmatch '(?i)^\s*rem\b' })
Assert-Equal $launcher.Count 1 'ImagingConsole.cmd starts PowerShell once'
Assert-Equal ($launcher[0] -match '(?i)^\s*start ""\s') $true 'ImagingConsole.cmd uses start, so its own cmd window closes at once'
Assert-Equal ($launcher[0] -match '(?i)-WindowStyle Hidden') $true 'PowerShell starts with its window hidden'
Assert-Equal ($launcher[0] -match '(?i)-HideConsole\s*$') $true 'the console is told to hide its console window'

$text = (Get-ConsoleCode)
$relaunch = [regex]::Match($text, "(?s)Start-Process powershell\.exe -Verb RunAs.*?return").Value
Assert-Equal ($relaunch -match "-WindowStyle Hidden -ArgumentList") $true 'the elevated relaunch opens no visible window'
Assert-Equal ($relaunch -match "'-HideConsole'") $true 'the elevated relaunch hides its console window too'
Assert-Equal ($text -match 'ShowWindow\(\$h, 0\)') $true 'the console hides its own console window (SW_HIDE)'
Assert-Equal ($text -match "(?s)function Write-ConsoleErrorLog.*?console-error\.log.*?trap \{.*?Write-ConsoleErrorLog.*?MessageBox\]::Show") $true 'a startup error is logged and shown in a message box'
$trapAt = $text.IndexOf('trap {'); $windowAt = $text.IndexOf("MainWindow.xaml")
Assert-Equal ($trapAt -gt 0 -and $trapAt -lt $windowAt) $true 'the error trap is set before the main window loads'

# The crash log keeps the real cause: every inner exception with its stack, and the PowerShell stack.
Assert-Equal ($text -match '(?s)function Write-ConsoleErrorLog.*?InnerException.*?ScriptStackTrace') $true 'the crash log records inner exceptions and the PowerShell stack'
Assert-Equal ($text -match '(?s)trap \{.*?Write-ConsoleErrorLog') $true 'the error trap writes through Write-ConsoleErrorLog'
Assert-Equal ($text -match 'Dispatcher\.Add_UnhandledException') $true 'an error in a queued UI callback is logged and the console stays open'

# Dispatcher.BeginInvoke has no (action, priority) overload: BeginInvoke([action]{...}, 'Background') passes the
# priority to the action as an argument and WPF stops the console with 'Parameter count mismatch' (Computers tab,
# 2026-11-22). The priority goes first.
$bad = @(Get-ChildItem (Join-Path $repo 'src') -Recurse -File -Include *.ps1, *.psm1 | ForEach-Object {
    $file = $_
    [regex]::Matches([IO.File]::ReadAllText($file.FullName), '(?is)BeginInvoke\(\s*\[action\]\s*\{(?:[^{}]|\{(?:[^{}]|\{[^{}]*\})*\})*\}(?:\.GetNewClosure\(\))?\s*,') |
        ForEach-Object { "$($file.Name): $($_.Value.Substring(0, [Math]::Min(60, $_.Value.Length)))" }
})
Assert-Equal ($bad -join '; ') '' 'no BeginInvoke passes a priority (or anything else) after the action'

# Taskbar icon (Patrick, 2026-12-12): Windows 11 showed a plain window icon on the console's taskbar button. The
# window carries its app ID, the logo as relaunch icon and ImagingConsole.cmd as relaunch command.
Assert-Equal ($text -match "Add_SourceInitialized\(\{[\s\S]*?Set-WindowAppIdentity -Handle \`$hwnd -AppId 'ImagingTool\.ImagingConsole'[\s\S]*?logo\.ico[\s\S]*?ImagingConsole\.cmd") $true 'the console window gets its taskbar ID, logo icon and relaunch command'
$xw = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/XamlWindow.psm1')
Assert-Equal ($xw -match 'SHGetPropertyStoreForWindow' -and $xw -match 'Set\(store, 3, icon\)' -and $xw -match 'Set\(store, 5, appId\)') $true 'Set-WindowAppIdentity sets the relaunch icon before the app ID'
if ($IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop') {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA') {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        Import-Module (Join-Path $repo 'src/Console/XamlWindow.psm1') -Force
        $w = New-Object Windows.Window -Property @{ Left = -4000; Top = -4000; Width = 200; Height = 100; ShowInTaskbar = $false; ShowActivated = $false }
        $w.Show()
        try {
            $h = (New-Object Windows.Interop.WindowInteropHelper $w).Handle
            $err = ''
            try { Set-WindowAppIdentity -Handle $h -AppId 'ImagingTool.Test' -DisplayName 'Test' -Command '"C:\x.cmd"' -IconPath (Join-Path $repo 'src/Assets/logo.ico') } catch { $err = $_.Exception.Message }
            Assert-Equal $err '' 'Set-WindowAppIdentity works on a real window'
        } finally { $w.Close() }
    } else { Write-Host 'SKIP taskbar identity on a window: needs an STA thread' -ForegroundColor Yellow }
}

Complete-Tests 'All tests passed'
