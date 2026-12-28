<#
.SYNOPSIS
    Publish the third-party driver store of a trusted reference PC for automatic Driver Library import.
    Run elevated on the reference PC, with write access to the administrator-managed DriverSources folder.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ContentRoot)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Console/ConsoleData.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Function Get-HardwareIdentity
if (-not (Test-ContentRoot $ContentRoot)) { throw 'Select an existing imaging content root.' }
$pc = Get-HardwareIdentity
if (-not $pc.Maker -or -not $pc.Model -or (Test-VirtualMachineModel -Maker $pc.Maker -Model $pc.Model)) {
    throw 'Use a physical reference PC with a manufacturer and model.'
}
$dir = Join-ContentPath $ContentRoot 'DriverSources'
$id = [guid]::NewGuid().ToString()
$folder = Join-Path $dir $id
New-Item -ItemType Directory -Path $folder -Force | Out-Null
try {
    Export-WindowsDriver -Online -Destination $folder -ErrorAction Stop | Out-Null
    if (-not (Get-ChildItem -LiteralPath $folder -File -Recurse -Filter '*.inf' | Select-Object -First 1)) {
        throw 'No third-party drivers were exported.'
    }
    # Publish last so a refresh cannot pick up an incomplete export.
    @{ maker = $pc.Maker; model = $pc.Model } | ConvertTo-Json | Set-Content -LiteralPath "$folder.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$folder.tmp" -Destination "$folder.json"
} catch {
    Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    throw
}
Write-Host "Published $($pc.Maker) $($pc.Model) in $folder. Refresh the Driver Library."
