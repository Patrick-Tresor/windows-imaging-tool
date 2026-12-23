# Shared by every *.Tests.ps1: dot-source it at the top (. (Join-Path $PSScriptRoot 'TestHelpers.ps1')), call the
# Assert-* functions, and end with Complete-Tests, which sets the exit code Run-All.ps1 reads.

$failures = 0

function Assert-Equal($Actual, $Expected, $Name) {
    if ("$Actual" -ceq "$Expected") { Write-Host "PASS $Name" -ForegroundColor Green }
    else { Write-Host "FAIL $Name`n  expected: $Expected`n  actual:   $Actual" -ForegroundColor Red; $script:failures++ }
}

function Assert-Throws {
    # Assert-Throws { ... } '*part of the message*' 'name', or Assert-Throws { ... } 'name' for any error.
    param([scriptblock]$Block, [string]$Like, $Name)
    if (-not $PSBoundParameters.ContainsKey('Name')) { $Name = $Like; $Like = '*' }
    try { & $Block | Out-Null; Write-Host "FAIL $Name (no error)" -ForegroundColor Red; $script:failures++ }
    catch {
        if ($_.Exception.Message -like $Like) { Write-Host "PASS $Name" -ForegroundColor Green }
        else { Write-Host "FAIL $Name`n  error: $($_.Exception.Message)" -ForegroundColor Red; $script:failures++ }
    }
}

function Complete-Tests([string]$Message = 'All tests passed.') {
    if ($script:failures) { Write-Host "$($script:failures) check(s) failed" -ForegroundColor Red; exit 1 }
    Write-Host $Message -ForegroundColor Green
    exit 0
}

function Get-ConsoleCode {
    # The admin console's own code as one text: src/Console/ImagingConsole.ps1 with each tab file
    # (src/Console/Tabs/*.ps1) and shared part (src/Console/Common/*.ps1) put in place of the line that dot-sources it,
    # so text checks see it in run order.
    $dir = [IO.Path]::Combine((Split-Path $PSScriptRoot -Parent), 'src', 'Console')
    $main = [IO.File]::ReadAllText([IO.Path]::Combine($dir, 'ImagingConsole.ps1'))
    [regex]::Replace($main, "\. \(Join-Path \`$PSScriptRoot '(Tabs|Common)\\([A-Za-z]+\.ps1)'\)", {
        param($m) [IO.File]::ReadAllText([IO.Path]::Combine($dir, $m.Groups[1].Value, $m.Groups[2].Value))
    })
}

function Get-DeployImageCode {
    # The WinPE deploy's code as one text: src/Deploy-Image.ps1 with each of its parts (src/Deploy-Image.<part>.ps1)
    # put in place of the line that dot-sources it, so text checks see the whole deploy.
    $dir = [IO.Path]::Combine((Split-Path $PSScriptRoot -Parent), 'src')
    $main = [IO.File]::ReadAllText([IO.Path]::Combine($dir, 'Deploy-Image.ps1'))
    [regex]::Replace($main, "\. \(Join-Path \`$PSScriptRoot '(Deploy-Image\.[A-Za-z]+\.ps1)'\)", {
        param($m) [IO.File]::ReadAllText([IO.Path]::Combine($dir, $m.Groups[1].Value))
    })
}

function New-BusyContentRoot([string]$Path) {
    # A content root the size of a real one: 40 applications, 15 tasks, 15 templates that each install 10 of them
    # and run 4 tasks, 60 driver packs of 150 drivers each, and 4 images, so speed checks see what a tab costs
    # once the library has grown (ConsoleStartup, ConsoleSpeed). Needs ConsoleData.psm1 imported.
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
    $xml = [IO.File]::ReadAllText([IO.Path]::Combine((Split-Path $PSScriptRoot -Parent), 'config', 'templates', 'Default.xml'))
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

function Set-StatusFixture([string]$Path, [string]$Json, [string]$Log = '') {
    # A Status\<id>.log as a deploy leaves it: the record on one line between its two markers, then the log
    # (DeployStatus.psm1; the Dashboard reads only the first lines).
    $oneLine = $Json -replace '\r?\n\s*', ''
    [IO.File]::WriteAllText($Path, "--- status (read by the console, do not edit) ---`r`n$oneLine`r`n--- log ---`r`n$Log")
}

function Get-ModuleSource([string]$Path) {
    # A module's text with its parts (DeployWizard.Look.ps1 next to DeployWizard.psm1), which it dot-sources.
    $dir = Split-Path $Path -Parent
    $base = [IO.Path]::GetFileNameWithoutExtension($Path)
    $files = @($Path) + @(Get-ChildItem -LiteralPath $dir -Filter "$base.*.ps1" -File | Sort-Object Name | ForEach-Object FullName)
    ($files | ForEach-Object { [IO.File]::ReadAllText($_) }) -join [Environment]::NewLine
}
