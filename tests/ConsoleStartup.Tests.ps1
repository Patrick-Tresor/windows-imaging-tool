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

function Invoke-ConsoleStartup([string]$Name, [string]$ContentRoot, [int]$MaxTabMs = 3000, [string]$KeepSettings) {
    # -KeepSettings: a folder for the console's settings that stays for the next call (a second start on the same PC).
    $work = if ($KeepSettings) { $KeepSettings } else { Join-Path ([IO.Path]::GetTempPath()) ("console-start-" + [guid]::NewGuid().ToString('N')) }
    $result = Join-Path $work 'result.txt'
    Remove-Item -LiteralPath $result -Force -ErrorAction SilentlyContinue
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
        $bad = @($lines | Where-Object { $_ -match '^(STOPPED|ERROR|ASKED):' })
        Assert-Equal ($bad -join ' | ') '' "$Name : no error, stop or question at start"
        Assert-Equal @($lines | Where-Object { $_ -like 'TAB: *' }).Count 9 "$Name : every tab opened"
        Assert-Equal @($lines | Where-Object { $_ -like 'AGAIN: *' }).Count 9 "$Name : every tab opened a second time"
        # How long each page kept the console busy when it opened (the console freezes for that long). A page over
        # 3 seconds on this content root fails, so a change that makes a tab slow again is caught here.
        foreach ($l in @($lines | Where-Object { $_ -match '^(TAB|AGAIN): (.+) \((\d+) ms\)$' })) {
            $null = $l -match '^(TAB|AGAIN): (.+) \((\d+) ms\)$'
            if ([int]$Matches[3] -gt $MaxTabMs) { Assert-Equal "$($Matches[2]) took $($Matches[3]) ms" "under $MaxTabMs ms" "$Name : $($Matches[2]) opens quickly" }
        }
        Assert-Equal ($lines -contains 'CLOSED') $true "$Name : the console closed normally"
        Assert-Equal $p.ExitCode 0 "$Name : exit code 0"
        $crash = [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'console-error.log')
        if (Test-Path -LiteralPath $crash) { Get-Content -LiteralPath $crash | ForEach-Object { Write-Host "  $_" } }
        Assert-Equal (Test-Path -LiteralPath $crash) $false "$Name : no console-error.log"
    } finally {
        foreach ($k in $saved.Keys) { Set-Item -Path "Env:$k" -Value $saved[$k] -ErrorAction SilentlyContinue; if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } }
        if (-not $KeepSettings) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ConsoleStartup -Name 'no content root'

$root = Join-Path ([IO.Path]::GetTempPath()) ("console-root-" + [guid]::NewGuid().ToString('N'))
try {
    Initialize-ContentRoot -Path $root
    Invoke-ConsoleStartup -Name 'new content root' -ContentRoot $root
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

function New-BusyContentRoot([string]$Path) {
    # A content root the size of a real one: 40 applications, 15 tasks, 15 templates that each install 10 of them
    # and run 4 tasks, 60 driver packs of 150 drivers each, and 4 images, so the timings above show what a tab costs
    # once the library has grown.
    Initialize-ContentRoot -Path $Path
    $rand = New-Object Random 7
    $apps = foreach ($i in 1..40) {
        $d = [IO.Path]::Combine($Path, 'Applications', "App$i"); [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText([IO.Path]::Combine($d, 'setup.exe'), 'x')
        [IO.File]::WriteAllText([IO.Path]::Combine($d, 'app.json'), (@{ displayName = "App $i"; version = '1.0'; installerType = 'exe'; installer = 'setup.exe'
            command = 'setup.exe /S'; successCodes = @(0, 3010); detection = @{ match = 'any'; rules = @(@{ type = 'file'; target = "C:\App$i\app.exe" }) } } | ConvertTo-Json -Depth 5))
        "App$i"
    }
    $tasks = foreach ($i in 1..15) {
        $d = [IO.Path]::Combine($Path, 'Tasks', "Task$i"); [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText([IO.Path]::Combine($d, 'run.ps1'), 'Write-Output done')
        [IO.File]::WriteAllText([IO.Path]::Combine($d, 'task.json'), (@{ description = "Task $i"; script = 'run.ps1'; type = 'PowerShell'; phase = 'FIRSTBOOT'
            timeoutMinutes = 30; successCodes = @(0) } | ConvertTo-Json))
        "Task$i"
    }
    foreach ($i in 1..4) { $f = [IO.File]::Create([IO.Path]::Combine($Path, 'Images', "Win11-$i.wim")); $f.SetLength(10MB); $f.Close() }
    $templates = [IO.Path]::Combine($Path, 'Templates')
    $xml = [IO.File]::ReadAllText([IO.Path]::Combine($repo, 'config', 'templates', 'Default.xml'))
    foreach ($i in 1..15) {
        $order = 0
        $appXml = (@($apps | Sort-Object { $rand.Next() } | Select-Object -First 10) | ForEach-Object { $order++; "<application order=""$order"">$_</application>" }) -join ''
        $taskXml = (@($tasks | Sort-Object { $rand.Next() } | Select-Object -First 4) | ForEach-Object { "<task phase=""FIRSTBOOT"" script=""$_""></task>" }) -join ''
        $text = $xml.Replace('<applications location="Applications">', '<applications location="Applications">' + $appXml).Replace('<tasks location="Tasks">', '<tasks location="Tasks">' + $taskXml)
        $text = $text.Replace('<file>Images\Win11-Enterprise.wim</file>', "<file>Images\Win11-$((($i - 1) % 4) + 1).wim</file>")
        [IO.File]::WriteAllText([IO.Path]::Combine($templates, "Template$i.xml"), $text)
    }
    $catalogPath = [IO.Path]::Combine($Path, 'config', 'driver-catalog.json')
    $catalog = [IO.File]::ReadAllText($catalogPath) | ConvertFrom-Json
    $catalog.entries = @(foreach ($i in 1..60) {
        foreach ($s in 1..10) {
            $d = [IO.Path]::Combine($Path, 'Drivers', 'Dell', "Model$i", "sub$s"); [void][IO.Directory]::CreateDirectory($d)
            foreach ($k in 1..15) { [IO.File]::WriteAllText([IO.Path]::Combine($d, "d$k.inf"), 'x'); [IO.File]::WriteAllText([IO.Path]::Combine($d, "d$k.sys"), 'x') }
        }
        [pscustomobject]@{ maker = 'Dell'; model = "Latitude $i"; sku = ('0A{0:X2}' -f $i); machineType = ''; modelPattern = ''; path = "Dell\Model$i" }
    })
    [IO.File]::WriteAllText($catalogPath, ($catalog | ConvertTo-Json -Depth 5))
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("console-busy-" + [guid]::NewGuid().ToString('N'))
try {
    New-BusyContentRoot -Path $root
    # Twice with the same settings folder: the first start on a PC, then every start after it.
    $settings = Join-Path ([IO.Path]::GetTempPath()) ("console-start-" + [guid]::NewGuid().ToString('N'))
    Invoke-ConsoleStartup -Name 'busy content root' -ContentRoot $root -KeepSettings $settings
    Invoke-ConsoleStartup -Name 'busy content root, next start' -ContentRoot $root -KeepSettings $settings
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    if ($settings) { Remove-Item -LiteralPath $settings -Recurse -Force -ErrorAction SilentlyContinue }
}

# The startup-check mode stays a test switch: it never shows a message box, never changes Defender, and is off
# unless the variable is set.
$text = Get-ConsoleCode
Assert-Equal ($text -match '(?s)function Show-Error.*?if \(\$script:selfTest\) \{ Write-SelfTestLine') $true 'in the startup check, errors go to the result file'
Assert-Equal ($text -match 'Start-ScanExclusions|Add-ScanExclusions\\.ps1') $false 'console startup does not change Defender exclusions'

Complete-Tests
