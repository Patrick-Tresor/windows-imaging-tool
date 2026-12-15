# Source guards for the two patterns that can silently cause bugs later (both bite in PowerShell 5.1, which the
# console and WinPE run):
#  1. Save-JsonFile without -Depth on a literal structure: 5.1's ConvertTo-Json default depth is 2, so a deeper
#     literal is truncated with only a warning and the written file is quietly wrong.
#  2. Empty catch { } in the deploy/agent critical files: an error swallowed there is invisible until a PC fails.
#     The baseline count below is the current, each-justified set; adding one fails this test.
# Run: pwsh -File tests/SourceGuards.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$srcFiles = @(Get-ChildItem -Path (Join-Path $repo 'src') -Recurse -Include '*.ps1', '*.psm1')

# --- Guard 1: Save-JsonFile on a literal array/hashtable must pass -Depth ---------------------------
$bad = @()
foreach ($f in $srcFiles) {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
    $calls = $ast.FindAll({ param($a) $a -is [Management.Automation.Language.CommandAst] -and "$($a.CommandElements[0].Extent.Text)" -eq 'Save-JsonFile' }, $true)
    foreach ($c in $calls) {
        $hasDepth = @($c.CommandElements | Where-Object { $_.Extent.Text -eq '-Depth' }).Count -gt 0
        $arg = @($c.CommandElements | Where-Object { $_.Extent.Text -eq '-InputObject' })
        $text = if ($arg -and $arg[0] -is [Management.Automation.Language.CommandParameterAst] -and $arg[0].Argument) { $arg[0].Argument.Extent.Text } else { '' }
        if (-not $hasDepth -and $text -match '@\(|@\{') { $bad += "$($f.Name):$($c.Extent.StartLineNumber)" }
    }
}
Assert-Equal $bad.Count 0 "Save-JsonFile on a literal structure always passes -Depth (offenders: $($bad -join ', '))"

# --- Guard 2: no new empty catch { } in the deploy/agent critical files -----------------------------
$critical = @($srcFiles | Where-Object { $_.Name -match '^(Deploy-Image|DeployCommon|FirstBoot|ImagingAgent|PostDeployChecks|SecretVault|DeployStatus|RemoteReimage|SysprepAtDeploy)' })
$empty = 0
foreach ($f in $critical) { $empty += ([regex]::Matches((Get-Content -Raw $f.FullName), 'catch\s*\{\s*\}')).Count }
# 49 empty catches as of this test, each a deliberate best effort (probe, cleanup, optional report). A new one must
# log or comment why it is safe to swallow: catch { Write-... } or catch { } # reason.
Assert-Equal ($empty -le 49) $true "no new empty catch in critical files (now $empty, baseline 49)"

Complete-Tests
