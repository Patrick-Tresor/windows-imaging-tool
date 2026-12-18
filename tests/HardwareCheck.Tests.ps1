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

Assert-Equal ([bool](Get-DeployHardwareCheck -DiskBytes 64GB -ImageBytes 58GB -RamBytes 16GB -StagingBytes 8GB).Stop) $true 'preflight includes app and task staging bytes'
$tight = Get-DeployHardwareCheck -DiskBytes 32GB -ImageBytes 20GB -RamBytes 8GB
Assert-Equal "$($tight.Stop)|$(@($tight.Warnings).Count)" '|1' 'a disk with little room left only warns'
Assert-Equal ($tight.Warnings[0] -like '*less than 20 GB free*') $true 'the warning says why'

$ram = Get-DeployHardwareCheck -DiskBytes 256GB -ImageBytes 20GB -RamBytes 2GB
Assert-Equal (($ram.Warnings -join '') -like ('*{0:N1} GB of memory*' -f 2)) $true 'less than 4 GB of memory warns'
$four = Get-DeployHardwareCheck -DiskBytes 256GB -ImageBytes 20GB -RamBytes 3.8GB
Assert-Equal @($four.Warnings).Count 0 'a 4 GB PC that reports a little less does not warn'

$unknown = Get-DeployHardwareCheck -DiskBytes 10GB -ImageBytes 0 -RamBytes 0
Assert-Equal "$($unknown.Stop)|$(@($unknown.Warnings).Count)" '|0' 'an image size or memory that could not be read is not checked'

# Even on WinPE builds with no size data, distinguish an unknown size from an invalid index.
$common = Get-Module DeployCommon
& $common {
    function script:Get-WindowsImage {
        param($ImagePath, $Index)
        if ($Index -eq 7) { throw 'Invalid image index' }
        [pscustomobject]@{ ImageIndex = $Index; ImageSize = 0 }
    }
}
Assert-Equal (Get-ImageAppliedSize -ImagePath 'test.wim' -Index 1 -VerifyIndex) 0 'a valid edition can have an unknown size'
Assert-Throws { Get-ImageAppliedSize -ImagePath 'test.wim' -Index 7 -VerifyIndex } '*Nothing was erased*Invalid image index*' 'DISM rejecting the image index blocks the final check'

& $common {
    function script:Get-Command { param($Name) return $null }
}
Assert-Equal (Get-ImageAppliedSize -ImagePath 'test.wim') 0 'without DISM the plan can still show unknown size'
Assert-Throws { Get-ImageAppliedSize -ImagePath 'test.wim' -VerifyIndex } '*Nothing was erased*WinPE-DismCmdlets*' 'missing image verification blocks diskpart'

$deploy = Get-DeployImageCode
$before = $deploy.Substring(0, $deploy.IndexOf('Assert-JoinAccount -Answer $Answer'))
Assert-Equal ($before -match 'Get-DeployHardwareCheck' -and $before -match 'throw \$hwCheck\.Stop') $true 'the deploy checks the hardware before the join check and the erase'
Assert-Equal ($deploy -match '(?i)Get-Tpm|Win32_Tpm') $false 'no TPM check'

Complete-Tests 'All hardware check tests passed'
