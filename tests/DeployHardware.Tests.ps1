# Exercise WinPE hardware discovery with incomplete SMBIOS records.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$module = Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'src\DeployCommon.psm1') -Force -PassThru

function Get-TestHardware($Records) {
    & $module {
        param($Records)
        function Get-CimInstance {
            [CmdletBinding()]
            param([Parameter(Position = 0)][string]$ClassName, [string]$Namespace)
            $Records[$ClassName]
        }
        function Test-UefiBoot { $true }
        Get-HardwareIdentity
    } $Records
}

$identity = Get-TestHardware @{
    Win32_ComputerSystem = [pscustomobject]@{ Manufacturer = ' QEMU '; Model = ' Standard PC ' }
    Win32_ComputerSystemProduct = [pscustomobject]@{}
    Win32_BIOS = [pscustomobject]@{ SerialNumber = $null }
}
Assert-Equal "$($identity.Maker)|$($identity.Model)|$($identity.Serial)|$($identity.IsUefi)" 'QEMU|Standard PC||True' 'WinPE hardware detection accepts an absent BIOS serial'

$identity = Get-TestHardware @{
    Win32_ComputerSystem = [pscustomobject]@{}
    Win32_ComputerSystemProduct = [pscustomobject]@{ IdentifyingNumber = '  PRODUCT123  ' }
    Win32_BIOS = [pscustomobject]@{}
}
Assert-Equal "$($identity.Maker)|$($identity.Model)|$($identity.Serial)" '||PRODUCT123' 'missing vendor and model are allowed and the system product can supply the serial'

$identity = Get-TestHardware @{
    Win32_ComputerSystem = [pscustomobject]@{ Manufacturer = 'LENOVO'; Model = '21D6XXXXXX' }
    Win32_ComputerSystemProduct = [pscustomobject]@{}
    Win32_BIOS = [pscustomobject]@{ SerialNumber = '  BIOS123  ' }
}
Assert-Equal "$($identity.Maker)|$($identity.Model)|$($identity.MachineType)|$($identity.Serial)" 'Lenovo|21D6XXXXXX|21D6|BIOS123' 'Lenovo keeps its machine type and model when the product version is absent'

$identity = Get-TestHardware @{
    Win32_ComputerSystem = [pscustomobject]@{ Manufacturer = 'Hewlett-Packard'; Model = 'HP ProBook' }
    Win32_ComputerSystemProduct = [pscustomobject]@{ IdentifyingNumber = 'ALT456' }
    Win32_BIOS = [pscustomobject]@{ SerialNumber = 'BIOS456' }
    MS_SystemInformation = [pscustomobject]@{ SystemSKU = ' SKU456 ' }
    Win32_BaseBoard = [pscustomobject]@{}
}
Assert-Equal "$($identity.Maker)|$($identity.Sku)|$($identity.Serial)" 'HP|SKU456|BIOS456' 'HP keeps its reported SKU when the board product is absent and prefers a present BIOS serial'

$identity = Get-TestHardware @{
    Win32_ComputerSystem = [pscustomobject]@{ Manufacturer = ' '; Model = '' }
    Win32_ComputerSystemProduct = [pscustomobject]@{ Vendor = ' Microsoft Corporation '; Name = ' Surface Laptop 5 ' }
    Win32_BIOS = [pscustomobject]@{}
}
Assert-Equal "$($identity.Maker)|$($identity.Model)" 'Microsoft Corporation|Surface Laptop 5' 'product vendor and name fill missing system fields'
Assert-Equal (ConvertTo-MakerName 'HP Inc.') 'HP' 'HP corporate name matches its catalog'
Assert-Equal (ConvertTo-MakerName 'Della Systems') 'Della Systems' 'unrelated names retain their own driver and app scope'

Complete-Tests
