# Plain-PowerShell test: every script in src imports, itself, each module whose functions it calls.
# A module another module imports stays inside that module, so the script can't see its functions. That was the
# stick build's "The term 'ConvertFrom-SecretBytes' is not recognized" (New-DeploymentMedia.ps1 with a WinPE password).
# src\Console\*.ps1 are left out: the console dot-sources them into its own scope, which has its modules.
# Run: pwsh -File tests/ScriptImports.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Which module defines each function.
$defs = @{}
foreach ($m in Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Filter *.psm1 -Recurse) {
    foreach ($f in [regex]::Matches([IO.File]::ReadAllText($m.FullName), '(?mi)^\s*function\s+([\w-]+)')) {
        $name = $f.Groups[1].Value.ToLowerInvariant()
        if (-not $defs.ContainsKey($name)) { $defs[$name] = [Collections.Generic.List[string]]::new() }
        $defs[$name].Add($m.Name.ToLowerInvariant())
    }
}

$checked = 0
foreach ($s in Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Filter *.ps1 -File) {
    # A script's parts (Deploy-Image.Plan.ps1 for Deploy-Image.ps1) are dot-sourced into it: checked with it, on its imports.
    if ($s.Name -match '^[\w-]+\.\w+\.ps1$') { continue }
    $parts = @(Get-ChildItem -LiteralPath $s.DirectoryName -Filter "$($s.BaseName).*.ps1" -File)
    $text = (@($s) + $parts | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join [Environment]::NewLine
    $imported = @([regex]::Matches($text, '([\w]+\.psm1)') | ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() })
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    $own = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name.ToLowerInvariant() })
    $used = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique)
    $missing = @(foreach ($c in $used) {
        if ($defs.ContainsKey($c) -and $own -notcontains $c -and -not @($defs[$c] | Where-Object { $imported -contains $_ })) { "$c ($($defs[$c] -join ', '))" }
    })
    Assert-Equal ($missing -join '; ') '' "$($s.Name) imports the modules of the functions it calls"
    $checked++
}
Assert-Equal ($checked -gt 10) $true 'the scripts in src were checked'

Complete-Tests
