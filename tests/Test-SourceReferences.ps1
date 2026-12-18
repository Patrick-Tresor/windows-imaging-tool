# Production reference check. Tests, export lists and help text do not count as runtime calls.
[CmdletBinding()]
param([string]$SourcePath)

$ErrorActionPreference = 'Stop'
if (-not $SourcePath) { $SourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'src' }
$sourceRoot = (Get-Item -LiteralPath $SourcePath).FullName.TrimEnd('/', '\') + [IO.Path]::DirectorySeparatorChar
$calls = @{}
$definitions = @()
$unusedParameters = @()
$unusedAssignments = @()
# Explicitly list callbacks dispatched by name at runtime if a future addition cannot use a direct call.
$dynamicFunctions = @()

# Bound existing empty handlers per file so cleaning up one script cannot hide
# a new silent failure in another. New deployment and agent scripts start at zero.
$emptyCatchLimits = @{
    'Deploy-Image.Apply.ps1' = 2
    'Deploy-Image.Plan.ps1' = 1
    'Deploy-Image.ps1' = 2
    'DeployCommon.Disk.ps1' = 1
    'DeployCommon.Drivers.ps1' = 1
    'DeployCommon.Network.ps1' = 1
    'DeployCommon.psm1' = 3
    'DeployCommon.WinPE.ps1' = 2
    'DeployStatus.psm1' = 4
    'ImagingAgent.ps1' = 10
    'ImagingAgent.psm1' = 6
    'PostDeployChecks.psm1' = 3
    'RemoteReimage.psm1' = 10
    # The console: what is left drops an error on purpose (closing a window, an animation, a list refresh while a row
    # is edited, a log that can't be written). Anything else writes a line with Write-ConsoleNote.
    'Console\BackgroundWork.ps1' = 3
    'Console\BuildProgress.ps1' = 4
    'Console\CaptureWizard.ps1' = 4
    'Console\CompiledType.psm1' = 1
    'Console\Tabs\Computers.ps1' = 1
    'Console\ConsoleData.psm1' = 3
    'Console\Tabs\Dashboard.ps1' = 3
    'Console\DriverPacks.psm1' = 3
    'Console\GridFit.psm1' = 3
    'Console\ImagingConsole.ps1' = 6
    'Console\Common\Layout.ps1' = 2
    'Console\Tabs\Media.ps1' = 1
    'Console\RowProgress.ps1' = 3
    'Console\WheelScroll.psm1' = 1
    'Console\XamlWindow.psm1' = 1
}

foreach ($file in Get-ChildItem -LiteralPath $SourcePath -Recurse -File | Where-Object Extension -in '.ps1', '.psm1') {
    $tokens = $null
    $parseErrors = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors) { throw "Cannot check references in $($file.FullName): $($parseErrors[0].Message)" }
    $path = $file.FullName.Substring($sourceRoot.Length).Replace('/', '\')
    if ($file.Name -match '^(Deploy-Image|DeployCommon|FirstBoot|ImagingAgent|PostDeployChecks|SecretVault|DeployStatus|RemoteReimage|SysprepAtDeploy)' -or $path -like 'Console\*') {
        $empty = $tree.FindAll({
            param($n)
            $n -is [Management.Automation.Language.CatchClauseAst] -and -not $n.Body.Statements.Count
        }, $true)
        $limit = [int]$emptyCatchLimits[$path]
        if ($empty.Count -gt $limit) {
            throw "$path has $($empty.Count) empty catch blocks (limit $limit). Handle or log the error."
        }
    }
    foreach ($call in $tree.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) {
        $name = $call.GetCommandName()
        # PowerShell stores -InputObject:value on the parameter and -InputObject value in the next element.
        if ($name -eq 'Save-JsonFile') {
            $elements = $call.CommandElements
            $params = @($elements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] })
            if ($params.ParameterName -notcontains 'Depth') {
                foreach ($param in $params | Where-Object ParameterName -eq 'InputObject') {
                    $value = if ($param.Argument) { $param.Argument } else { $elements[$elements.IndexOf($param) + 1] }
                    if ($value.Extent.Text -match '@\(|@\{') {
                        throw "$path line $($call.Extent.StartLineNumber) needs an explicit JSON depth for structured data."
                    }
                }
            }
        }
        if ($name) { $calls[($name -split '\\')[-1]] = $true }
    }
    foreach ($function in $tree.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $name = ($function.Name -split ':')[-1]
        $definitions += [pscustomobject]@{ Name = $name; Location = "$($path):$($function.Extent.StartLineNumber)" }
        $parameters = @($function.Parameters) + @($function.Body.ParamBlock.Parameters)
        if ($function.Body.Extent.Text -match 'PSBoundParameters|MyInvocation|Get-Variable|variable:') { continue }
        foreach ($parameter in $parameters | Where-Object { $_ }) {
            $variable = $parameter.Name.VariablePath.UserPath
            $uses = @($function.Body.FindAll({
                param($n)
                $n -is [Management.Automation.Language.VariableExpressionAst] -and
                $n.Extent.StartOffset -ne $parameter.Name.Extent.StartOffset -and
                $n.VariablePath.UserPath -eq $variable
            }, $true))
            if (-not $uses) { $unusedParameters += "$($path):$($parameter.Extent.StartLineNumber) $name -$variable" }
        }
    }
    $counts = @{}
    foreach ($variable in $tree.FindAll({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] }, $true)) {
        $name = $variable.VariablePath.UserPath
        $counts[$name] = 1 + [int]$counts[$name]
    }
    foreach ($assignment in $tree.FindAll({
        param($n)
        $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left -is [Management.Automation.Language.VariableExpressionAst]
    }, $true)) {
        $name = $assignment.Left.VariablePath.UserPath
        if ($counts[$name] -eq 1 -and $name -notmatch ':|^(null|.*Preference)$') {
            $unusedAssignments += "$($path):$($assignment.Extent.StartLineNumber) $name"
        }
    }
}

foreach ($item in $unusedParameters) { Write-Host "Unused parameter candidate: $item" }
foreach ($item in $unusedAssignments) { Write-Host "Unused assignment candidate: $item" }
$uncalled = @($definitions | Where-Object { -not $calls.ContainsKey($_.Name) -and $_.Name -notin $dynamicFunctions })
foreach ($item in $uncalled) { Write-Host "$($item.Location): no production calls to $($item.Name)" }
if ($uncalled) { exit 1 }
Write-Host 'All production functions have a runtime caller.'
