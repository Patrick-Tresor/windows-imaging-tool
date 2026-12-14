# Part of DeployCommon.psm1: booting into Windows after a deploy.
# Dot-sourced into the module, so it shares its scope; its functions are exported there. Runs in WinPE (PowerShell
# 5.1).

function Test-UefiBoot {
    # WinPE records the firmware type here: 1 = BIOS, 2 = UEFI.
    (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name PEFirmwareType -ErrorAction SilentlyContinue).PEFirmwareType -eq 2
}

function Select-WindowsBootEntry {
    <#
    .SYNOPSIS
        Picks the firmware entry that starts the Windows just deployed, from `bcdedit /enum firmware` output.
    .DESCRIPTION
        bcdboot /f UEFI writes a Windows Boot Manager entry (\EFI\Microsoft\Boot\bootmgfw.efi). bcdedit's labels are
        localized, so this reads only identifiers, paths and devices: blocks are split on the dashed lines, and an
        entry on the system partition just written (partition=S:) wins over another Windows Boot Manager, such as
        one left by an older Windows on a second disk. Returns {bootmgr}, a {GUID} or $null.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$BcdText,
        [string]$SystemDrive = 'S:'
    )
    $idPattern = '\{(bootmgr|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\}'
    $candidates = foreach ($b in ($BcdText -split '(?m)^-{5,}\s*$')) {
        $lines = @($b.Trim() -split "`r?`n" | Where-Object { $_.Trim() })
        if (-not $lines) { continue }
        # The block's own identifier is on its first line; {fwbootmgr} lists other entries in displayorder.
        $id = [regex]::Match($lines[0], $idPattern)
        if (-not $id.Success) { continue }
        if ($b -notmatch '(?im)\\EFI\\Microsoft\\Boot\\bootmgfw\.efi\s*$') { continue }
        $onSystem = $b -match ('(?im)partition=' + [regex]::Escape($SystemDrive.TrimEnd('\')) + '\s*$')
        [pscustomobject]@{ Id = $id.Value; Rank = $(if ($onSystem) { 1 } elseif ($id.Value -eq '{bootmgr}') { 2 } else { 3 }) }
    }
    $best = @($candidates | Sort-Object Rank | Select-Object -First 1)
    if ($best) { $best[0].Id } else { $null }
}

function Get-WindowsBootNextArgs {
    # The two bcdedit calls that make the firmware start Windows: first in the boot order, and the next boot
    # (BootNext), which the firmware honours even when a USB stick or the network stays above it in its own order.
    param([Parameter(Mandatory)][string]$Entry)
    @(@('/set', '{fwbootmgr}', 'displayorder', $Entry, '/addfirst'), @('/set', '{fwbootmgr}', 'bootsequence', $Entry))
}

function Set-WindowsBootNext {
    <#
    .SYNOPSIS
        After bcdboot on a UEFI PC: makes the next restart start the deployed Windows instead of the USB stick
        or the network again. Never throws; returns Ok, Entry and Message for the log.
    #>
    param([string]$SystemDrive = 'S:', [string]$BcdEdit = 'bcdedit.exe')
    # bcdedit's error text on stderr must not become a terminating error before its exit code is read.
    $ErrorActionPreference = 'Continue'
    try {
        $text = (& $BcdEdit /enum firmware 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Ok = $false; Entry = $null; Message = "bcdedit /enum firmware failed (exit $LASTEXITCODE): $($text.Trim())" } }
        $entry = Select-WindowsBootEntry -BcdText $text -SystemDrive $SystemDrive
        if (-not $entry) { return [pscustomobject]@{ Ok = $false; Entry = $null; Message = 'No Windows Boot Manager entry in the firmware boot list.' } }
        foreach ($a in (Get-WindowsBootNextArgs -Entry $entry)) {
            $out = (& $BcdEdit @a 2>&1 | Out-String)
            if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Ok = $false; Entry = $entry; Message = "bcdedit $($a -join ' ') failed (exit $LASTEXITCODE): $($out.Trim())" } }
        }
        [pscustomobject]@{ Ok = $true; Entry = $entry; Message = "Next boot and first in the boot order: Windows Boot Manager $entry" }
    } catch {
        [pscustomobject]@{ Ok = $false; Entry = $null; Message = $_.Exception.Message }
    }
}
