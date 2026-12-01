# Plain-PowerShell tests for the WinPE hardware check before a deploy erases anything (Get-DeployHardwareCheck in
# DeployCommon.psm1): a disk too small for the image stops; little room or memory only warns. No TPM or other
# Windows 11 check (Patrick, 2026-11-22). Run: pwsh -File tests/HardwareCheck.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$ok = Get-DeployHardwareCheck -DiskBytes 256GB -ImageBytes 20GB -RamBytes 16GB
Assert-Equal "$($ok.Stop)|$(@($ok.Warnings).Count)" '|0' 'a 256 GB disk and 16 GB of memory: nothing to say'

$small = Get-DeployHardwareCheck -DiskBytes 24GB -ImageBytes 20GB -RamBytes 8GB
Assert-Equal ($small.Stop -like 'The disk is 24 GB but this image needs at least 26 GB. Nothing was erased*') $true 'a disk smaller than the image stops before erasing'

$tight = Get-DeployHardwareCheck -DiskBytes 32GB -ImageBytes 20GB -RamBytes 8GB
Assert-Equal "$($tight.Stop)|$(@($tight.Warnings).Count)" '|1' 'a disk with little room left only warns'
Assert-Equal ($tight.Warnings[0] -like '*less than 20 GB free*') $true 'the warning says why'

$ram = Get-DeployHardwareCheck -DiskBytes 256GB -ImageBytes 20GB -RamBytes 2GB
Assert-Equal (($ram.Warnings -join '') -like '*2.0 GB of memory*') $true 'less than 4 GB of memory warns'
$four = Get-DeployHardwareCheck -DiskBytes 256GB -ImageBytes 20GB -RamBytes 3.8GB
Assert-Equal @($four.Warnings).Count 0 'a 4 GB PC that reports a little less does not warn'

$unknown = Get-DeployHardwareCheck -DiskBytes 10GB -ImageBytes 0 -RamBytes 0
Assert-Equal "$($unknown.Stop)|$(@($unknown.Warnings).Count)" '|0' 'an image size or memory that could not be read is not checked'

$deploy = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.ps1')
$before = $deploy.Substring(0, $deploy.IndexOf('Assert-JoinAccount -Root $Root -Answer $Answer'))
Assert-Equal ($before -match 'Get-DeployHardwareCheck' -and $before -match 'throw \$hwCheck\.Stop') $true 'the deploy checks the hardware before the join check and the erase'
Assert-Equal ($deploy -match '(?i)Get-Tpm|Win32_Tpm') $false 'no TPM check'

Complete-Tests 'All hardware check tests passed'
