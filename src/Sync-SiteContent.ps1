<#
.SYNOPSIS
    Copies the content root's Images, Drivers and Applications to every site copy in Deploy Settings, so PCs at those
    sites take the image from their own server instead of over the WAN. Run by the nightly task \ImagingTool\SiteCopy
    (as SYSTEM) and by Copy now in Deploy Settings. Each site's result is in <content root>\Logs\SiteCopy.
.EXAMPLE
    powershell -File Sync-SiteContent.ps1 -ContentRoot C:\Imager
#>
param([Parameter(Mandatory)][string]$ContentRoot)
$ErrorActionPreference = 'Stop'

Import-Module ([IO.Path]::Combine($PSScriptRoot, 'SiteCopy.psm1')) -Force
Import-Module ([IO.Path]::Combine($PSScriptRoot, 'SecretVault.psm1')) -Force
Import-Module ([IO.Path]::Combine($PSScriptRoot, 'DeployCommon.psm1')) -Function ConvertTo-NetUsePassword -Force

$settings = [IO.File]::ReadAllText([IO.Path]::Combine($ContentRoot, 'config', 'deploy-settings.json')) | ConvertFrom-Json
# The share account opens the site shares (and the main share when the content root is one): the task runs as SYSTEM,
# which has no network rights of its own there.
$user = "$($settings.share.user)".Trim()
$password = $null
if ($user -and $settings.share.PSObject.Properties['encryptedPassword'] -and "$($settings.share.encryptedPassword)") {
    $key = Get-AnswerKey -ContentRoot $ContentRoot
    if ($key) { $password = Unprotect-AnswerPassword -Value "$($settings.share.encryptedPassword)" -Key $key }
}
$connect = {
    param($Path)
    if (-not $user -or -not $password) { return }
    $root = if ("$Path" -match '^(\\\\[^\\]+\\[^\\]+)') { $Matches[1] } else { return }
    $ErrorActionPreference = 'Continue'
    & net.exe use $root /delete /y 2>&1 | Out-Null
    $out = @(& net.exe use $root "/user:$user" (ConvertTo-NetUsePassword -Password $password) 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Could not sign in to $root as ${user}: $((@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1))" }
}
$null = Invoke-SiteCopy -ContentRoot $ContentRoot -Settings $settings -Connect $connect
