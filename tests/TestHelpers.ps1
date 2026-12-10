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
