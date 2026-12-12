# Plain-PowerShell tests for the tool's dependency list (src/Requirements.psm1): every Windows program src runs is
# listed, docs/REQUIREMENTS.md explains every entry, the WinPE components it names are the ones the build adds, and
# Test-ToolRequirements reports only what is required and missing.
# Run: pwsh -File tests/Requirements.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/Requirements.psm1') -Force
Import-Module (Join-Path $repo 'src/AdkCheck.psm1') -Force

$all = @(Get-ToolRequirements)
$names = @($all | ForEach-Object { $_.Name.ToLowerInvariant() })

# Every program src starts by name (& x.exe, -FilePath 'x.exe' or a full path ending in x.exe) is in the list.
$run = @{}
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Recurse -Include *.ps1, *.psm1) {
    $ast = [Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
    foreach ($c in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) {
        $found = @($c.GetCommandName())
        $els = $c.CommandElements
        for ($i = 0; $i -lt $els.Count - 1; $i++) {
            if ($els[$i] -is [Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq 'FilePath' -and
                $els[$i + 1] -is [Management.Automation.Language.StringConstantExpressionAst]) { $found += $els[$i + 1].Value }
        }
        foreach ($x in $found | Where-Object { $_ -match '\.exe$' }) { $run[($x -split '[\\/]')[-1].ToLowerInvariant()] = $f.Name }
    }
}
Assert-Equal ($run.Count -gt 15) $true "src's programs were found ($($run.Count))"
$unlisted = @($run.Keys | Where-Object { $names -notcontains $_ } | Sort-Object | ForEach-Object { "$_ ($($run[$_]))" })
Assert-Equal ($unlisted -join ', ') '' 'every program src runs is in src/Requirements.psm1'

# The deploy's own steps are checked in WinPE before anything is erased.
$winpe = @(Get-ToolRequirements -Where WinPE | ForEach-Object Name)
foreach ($t in 'dism.exe', 'diskpart.exe', 'bcdboot.exe', 'reg.exe', 'icacls.exe', 'wpeutil.exe', 'Get-Disk') {
    Assert-Equal ($winpe -contains $t) $true "WinPE needs $t"
}
$deploy = Get-DeployImageCode
$checkAt = $deploy.IndexOf('    Assert-WinPETools')
Assert-Equal ($checkAt -gt 0 -and $checkAt -lt $deploy.IndexOf('Install-DeployImage -Answer $answer') -and $checkAt -lt $deploy.IndexOf('Show-DeployWizard -Hardware')) $true 'the deploy checks its tools before the wizard and the erase'

# The WinPE components named here are the ones the build adds (AdkCheck.psm1).
$components = @(Get-WinPEComponentNames)
foreach ($r in $all | Where-Object { $_.Source -like 'WinPE-*' }) {
    Assert-Equal ($components -contains $r.Source) $true "$($r.Name): the build adds $($r.Source)"
}

# Every entry is explained in docs/REQUIREMENTS.md.
$doc = Get-Content -Raw (Join-Path $repo 'docs/REQUIREMENTS.md')
$undocumented = @($all | Where-Object { -not $doc.Contains($_.Name) } | ForEach-Object Name)
Assert-Equal ($undocumented -join ', ') '' 'docs/REQUIREMENTS.md lists every requirement'

# Only what is required and missing is reported; ADK parts are AdkCheck's.
$missing = @(Test-ToolRequirements -Where WinPE -Find { param($r) $r.Name -ne 'bcdboot.exe' })
Assert-Equal (($missing | ForEach-Object Name) -join ',') 'bcdboot.exe' 'a missing required tool is reported'
Assert-Equal @(Test-ToolRequirements -Where WinPE -Find { param($r) $r.Name -eq 'netsh.exe' -or $r.Required }).Count 0 'an optional tool (netsh for wired sign-in) is not'
$console = @(Test-ToolRequirements -Where Console -Find { $false } | ForEach-Object Name)
Assert-Equal "$($console -contains 'Windows ADK')|$($console -contains 'winget.exe')|$($console -contains 'robocopy.exe')" 'False|False|True' 'console: ADK left to AdkCheck, optional winget not reported, robocopy is'

Complete-Tests 'All requirements tests passed.'
