# Only this PC's drivers (Patrick 2026-12-18): Remove-OtherHardwareInfs drops from the staged driver copy the .inf
# files for PCI/ACPI hardware the PC doesn't have, and keeps everything it can't be sure about.
# Run: pwsh -File tests/DriverTrim.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force -DisableNameChecking

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('DriverTrim-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void][IO.Directory]::CreateDirectory($tmp)
function New-Inf([string]$Rel, [string]$Text, [switch]$Unicode) {
    $path = Join-Path $tmp $Rel
    [void][IO.Directory]::CreateDirectory((Split-Path $path -Parent))
    $enc = if ($Unicode) { [Text.Encoding]::Unicode } else { [Text.UTF8Encoding]::new($false) }
    [IO.File]::WriteAllText($path, $Text, $enc)
    $path
}

try {
    $chipsetThis = New-Inf 'chipset\a\this.inf' @"
[Version]
Class=System
[Manufacturer]
%Intel% = Intel, NTamd64.10.0...16299 ; comment, PCI\VEN_FFFF
[Intel.NTamd64.10.0...16299]
%Dev1% = Needs_NO_DRV, PCI\VEN_8086&DEV_A0A3
[Strings]
Intel = "Intel"
"@
    $chipsetOther = New-Inf 'chipset\b\other.inf' @"
[Manufacturer]
"Intel" = Intel, NTamd64
[Intel.NTamd64]
"Old platform" = Needs_NO_DRV, PCI\VEN_8086&DEV_9D23, PCI\VEN_8086&DEV_9D21
"ACPI thing" = Install, ACPI\INT3400
"@
    $audio = New-Inf 'audio\codec.inf' @"
[Manufacturer]
%Rtk% = Rtk, NTamd64
[Rtk.NTamd64]
%Codec% = Install, INTELAUDIO\FUNC_01&VEN_10EC&DEV_0236
"@
    $mixed = New-Inf 'net\mixed.inf' @"
[Manufacturer]
%M% = M, NTamd64
[M.NTamd64]
%A% = A, PCI\VEN_8086&DEV_0000, USB\VID_0BDA&PID_8153
"@ -Unicode
    $strId = New-Inf 'x\str.inf' @"
[Manufacturer]
%M% = M
[M]
%A% = A, %HWID%
"@
    $primitive = New-Inf 'x\prim.inf' "[Version]`r`nClass=SoftwareComponent`r`n[DefaultInstall]`r`nCopyFiles=a`r`n"

    $r = Get-InfHardwareIds -Path $chipsetOther
    Assert-Equal "$($r.Ids -join '|')|$($r.Unknown)" 'PCI\VEN_8086&DEV_9D23|PCI\VEN_8086&DEV_9D21|ACPI\INT3400|False' 'inf: model IDs read, quotes trimmed'
    $r = Get-InfHardwareIds -Path $chipsetThis
    Assert-Equal "$($r.Ids -join '|')|$($r.Unknown)" 'PCI\VEN_8086&DEV_A0A3|False' 'inf: decorated model section, comments ignored'
    Assert-Equal (Get-InfHardwareIds -Path $mixed).Ids.Count 2 'inf: UTF-16 file read'
    Assert-Equal (Get-InfHardwareIds -Path $strId).Unknown $true 'inf: an ID from a %string% is unknown'
    Assert-Equal (Get-InfHardwareIds -Path $primitive).Unknown $true 'inf: no models = unknown'

    $devices = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [void]$devices.Add('pci\ven_8086&dev_a0a3')
    $none = [Collections.Generic.HashSet[string]]::new()
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $chipsetOther) -DeviceIds $devices) $true 'other hardware: PCI/ACPI only, none present'
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $chipsetThis) -DeviceIds $devices) $false 'this hardware: kept (case ignored)'
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $audio) -DeviceIds $devices) $false 'child device (audio codec): kept'
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $mixed) -DeviceIds $devices) $false 'any non-PCI/ACPI ID: kept'

    # Hardware WinPE may not see although the PC has it: a card turned off in the BIOS, a Thunderbolt controller that
    # shows up only with something plugged in. Those drivers stay.
    $netOff = New-Inf 'keep\wwan.inf' "[Version]`r`nClass = Net`r`n[Manufacturer]`r`n%M% = M, NTamd64`r`n[M.NTamd64]`r`n%A% = A, PCI\VEN_1EAC&DEV_1001`r`n"
    $tbt = New-Inf 'keep\tbt.inf' "[Version]`r`nClass=System`r`n[Manufacturer]`r`n%M% = M, NTamd64`r`n[M.NTamd64]`r`n%A% = A, PCI\VEN_8086&DEV_9A1B`r`n[Strings]`r`nA = `"Intel(R) Thunderbolt(TM) Controller`"`r`n"
    $usb = New-Inf 'keep\usb4.inf' "[Version]`r`nClass=`"USB`"`r`n[Manufacturer]`r`n%M% = M, NTamd64`r`n[M.NTamd64]`r`n%A% = A, PCI\VEN_8086&DEV_9A13`r`n"
    $r = Get-InfHardwareIds -Path $tbt
    Assert-Equal "$($r.Class)|$($r.Thunderbolt)" 'System|True' 'inf: class and Thunderbolt read'
    Assert-Equal (Get-InfHardwareIds -Path $usb).Class 'USB' 'inf: quoted class read'
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $netOff) -DeviceIds $devices) $false 'network card not seen (BIOS off): kept'
    Assert-Equal (Test-InfForOtherHardware -Inf $r -DeviceIds $devices) $false 'Thunderbolt controller not seen: kept'
    Assert-Equal (Test-InfForOtherHardware -Inf (Get-InfHardwareIds $usb) -DeviceIds $devices) $false 'USB controller not seen: kept'
    Remove-Item -LiteralPath (Join-Path $tmp 'keep') -Recurse -Force

    $kept = Remove-OtherHardwareInfs -Root $tmp -DeviceIds $none
    Assert-Equal "$($kept.Total)|$($kept.Removed)|$([IO.File]::Exists($chipsetOther))" '6|0|True' 'no devices from WMI: nothing removed'

    $res = Remove-OtherHardwareInfs -Root $tmp -DeviceIds $devices
    Assert-Equal "$($res.Total)|$($res.Removed)" '6|1' 'trim: one .inf for other hardware removed'
    Assert-Equal "$([IO.File]::Exists($chipsetOther))|$([IO.File]::Exists($chipsetThis))|$([IO.File]::Exists($audio))|$([IO.File]::Exists($primitive))" 'False|True|True|True' 'trim: only that one'

    # Every .inf would go: something is off, keep the whole pack.
    $only = Join-Path $tmp 'only'
    [void][IO.Directory]::CreateDirectory($only)
    [IO.File]::Copy($chipsetThis, (Join-Path $only 'a.inf'))
    $other = [Collections.Generic.HashSet[string]]::new(); [void]$other.Add('PCI\VEN_1234&DEV_0001')
    Assert-Equal (Remove-OtherHardwareInfs -Root $only -DeviceIds $other).Removed 0 'trim: never removes every .inf'

    # Any other maker with no pack (Copy-MatchingDrivers): only the WinPE drivers for a device this PC has.
    $pe = Join-Path $tmp 'pe'
    foreach ($d in 'Dell-WinPE/x64/storage/vmd', 'Dell-WinPE/x64/network/nic', 'HP-WinPE/storage/vmd') { [void][IO.Directory]::CreateDirectory((Join-Path $pe $d)) }
    $vmdInf = "[Manufacturer]`r`n%I% = Intel, NTamd64`r`n[Intel.NTamd64]`r`n%V% = Vmd, PCI\VEN_8086&DEV_A77F`r`n"
    [IO.File]::WriteAllText((Join-Path $pe 'Dell-WinPE/x64/storage/vmd/iaStorVD.inf'), $vmdInf)
    [IO.File]::WriteAllText((Join-Path $pe 'Dell-WinPE/x64/storage/vmd/iaStorVD.sys'), 'sys')
    [IO.File]::WriteAllText((Join-Path $pe 'Dell-WinPE/x64/storage/vmd/other.inf'), "[Manufacturer]`r`n%I% = I, NTamd64`r`n[I.NTamd64]`r`n%X% = X, PCI\VEN_8086&DEV_0001`r`n")
    [IO.File]::WriteAllText((Join-Path $pe 'Dell-WinPE/x64/network/nic/e1d.inf'), "[Manufacturer]`r`n%I% = I, NTamd64`r`n[I.NTamd64]`r`n%N% = N, PCI\VEN_8086&DEV_15F3`r`n")
    [IO.File]::WriteAllText((Join-Path $pe 'HP-WinPE/storage/vmd/iaStorVD.inf'), $vmdInf)
    $pcIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); [void]$pcIds.Add('PCI\VEN_8086&DEV_A77F')
    $dest = Join-Path $tmp 'matched'
    Assert-Equal (Copy-MatchingDrivers -Source $pe -Destination $dest -DeviceIds $pcIds) 2 'matching: the VMD driver from both WinPE packs'
    $copied = @([IO.Directory]::GetFiles($dest, '*', [IO.SearchOption]::AllDirectories) | ForEach-Object { $_.Substring($dest.Length + 1).Replace('\', '/') } | Sort-Object)
    Assert-Equal ($copied -join ',') 'Dell-WinPE/x64/storage/vmd/iaStorVD.inf,Dell-WinPE/x64/storage/vmd/iaStorVD.sys,HP-WinPE/storage/vmd/iaStorVD.inf' 'matching: its files come along, other .inf files and the network driver stay out'
    $none = [Collections.Generic.HashSet[string]]::new(); [void]$none.Add('PCI\VEN_1022&DEV_0001')
    Assert-Equal (Copy-MatchingDrivers -Source $pe -Destination (Join-Path $tmp 'nothing') -DeviceIds $none) 0 'matching: none for an AMD PC'
    Assert-Equal ([IO.Directory]::Exists((Join-Path $tmp 'nothing'))) $false 'matching: and nothing copied'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests 'All tests passed'
