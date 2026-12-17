# The whole admin console starts, shows every tab and closes without an error: once with no content root (first
# start on a new PC) and once with a new, empty content root. It runs ImagingConsole.ps1 itself in startup-check mode
# (IMAGING_CONSOLE_SELFTEST, off screen, closes by itself), so a startup error fails the checks instead of stopping
# the console on the admin PC (PR #211 fixed one that only showed there).
# Run on Windows: powershell -File tests/ConsoleStartup.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

if (-not ($IsWindows -or $env:OS -eq 'Windows_NT')) { Complete-Tests 'Skipped: the console needs Windows.' }

Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
$console = Join-Path $repo 'src/Console/ImagingConsole.ps1'
$shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"   # the console always runs in Windows PowerShell 5.1

function Invoke-ConsoleStartup([string]$Name, [string]$ContentRoot) {
    $work = Join-Path ([IO.Path]::GetTempPath()) ("console-start-" + [guid]::NewGuid().ToString('N'))
    $result = Join-Path $work 'result.txt'
    $saved = @{ APPDATA = $env:APPDATA; LOCALAPPDATA = $env:LOCALAPPDATA; IMAGING_CONSOLE_SELFTEST = $env:IMAGING_CONSOLE_SELFTEST }
    try {
        # Its own settings folders, so the test never reads or changes this PC's console settings.
        $env:APPDATA = Join-Path $work 'Roaming'; $env:LOCALAPPDATA = Join-Path $work 'Local'
        [void][IO.Directory]::CreateDirectory($env:APPDATA); [void][IO.Directory]::CreateDirectory($env:LOCALAPPDATA)
        if ($ContentRoot) { Save-ConsoleConfig -Config ([pscustomobject]@{ contentRoot = $ContentRoot }) }
        $env:IMAGING_CONSOLE_SELFTEST = $result
        $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$console`"")
        $null = $p.Handle
        if (-not $p.WaitForExit(180000)) { try { $p.Kill() } catch { }; Assert-Equal 'still running after 3 minutes' 'closed' "$Name : the console closes by itself" ; return }
        $lines = @(if (Test-Path -LiteralPath $result) { Get-Content -LiteralPath $result })
        foreach ($l in $lines) { Write-Host "  $l" }
        if ($Name -eq 'populated content root') {
            Assert-Equal ([bool]($lines -match '^INVENTORY images=0 templates=25 library=16 ')) $true 'the populated library reached the UI'
        }
        $bad = @($lines | Where-Object { $_ -match '^(STOPPED|ERROR|ASKED):' })
        Assert-Equal ($bad -join ' | ') '' "$Name : no error, stop or question at start"
        Assert-Equal @($lines | Where-Object { $_ -like 'TAB: *' }).Count 9 "$Name : every tab opened"
        Assert-Equal @($lines | Where-Object { $_ -match '^TIMING Tab' } | Sort-Object { ($_ -split ' ')[1] } -Unique).Count 9 "$Name : layout timing captured for every tab"
        Assert-Equal ($lines -contains 'CLOSED') $true "$Name : the console closed normally"
        Assert-Equal $p.ExitCode 0 "$Name : exit code 0"
        $crash = [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'console-error.log')
        if (Test-Path -LiteralPath $crash) { Get-Content -LiteralPath $crash | ForEach-Object { Write-Host "  $_" } }
        Assert-Equal (Test-Path -LiteralPath $crash) $false "$Name : no console-error.log"
    } finally {
        foreach ($k in $saved.Keys) { Set-Item -Path "Env:$k" -Value $saved[$k] -ErrorAction SilentlyContinue; if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-ConsoleStartup -Name 'no content root'

$root = Join-Path ([IO.Path]::GetTempPath()) ("console-root-" + [guid]::NewGuid().ToString('N'))
try {
    Initialize-ContentRoot -Path $root
    Invoke-ConsoleStartup -Name 'new content root' -ContentRoot $root
    # Exercise repeated template references and populated tables on Windows.
    # These timings are diagnostic. Shared CI machines have variable load.
    $source = Join-Path $root 'sample.msi'
    Set-Content -LiteralPath $source 'test fixture'
    foreach ($i in 1..16) {
        New-Application -ContentRoot $root -Name "Sample-$i" -Source $source -Command 'msiexec /i sample.msi /qn' | Out-Null
    }
    $template = Get-Content -LiteralPath (Join-Path $root 'Templates/Default.xml') -Raw
    $apps = 1..6 | ForEach-Object { '<application order="{0}">Sample-{0}</application>' -f $_ }
    $template = $template.Replace('</applications>', ($apps -join '') + '</applications>')
    foreach ($i in 1..24) { Set-Content -LiteralPath (Join-Path $root "Templates/Site-$i.xml") -Value $template -Encoding UTF8 }
    [void][IO.Directory]::CreateDirectory((Join-Path $root 'Status'))
    foreach ($i in 1..40) {
        @{ id="PC-$i"; serial="PC-$i"; computerName="PC-$i"; state='Succeeded'; updated=(Get-Date).ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root "Status/PC-$i.json") -Encoding UTF8
    }
    Invoke-ConsoleStartup -Name 'populated content root' -ContentRoot $root
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

# The startup-check mode stays a test switch: it never shows a message box, never changes Defender, and is off
# unless the variable is set.
$text = Get-ConsoleCode
Assert-Equal ($text -match '(?s)function Show-Error.*?if \(\$script:selfTest\) \{ Write-SelfTestLine') $true 'in the startup check, errors go to the result file'
Assert-Equal ($text -match 'Start-ScanExclusions|Add-ScanExclusions\\.ps1') $false 'console startup does not change Defender exclusions'

Complete-Tests
