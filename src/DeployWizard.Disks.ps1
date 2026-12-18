# Part of DeployWizard.psm1 (dot-sourced into it): which disks Windows may go on, and the wizard's disk list.

function Format-DiskChoice {
    # One line per disk in the wizard's disk list.
    param([Parameter(Mandatory)]$Disk)
    '{0}: {1} ({2:N0} GB, {3})' -f $Disk.Number, "$($Disk.FriendlyName)".Trim(), ($Disk.Size / 1GB), $Disk.BusType
}

# Only local storage buses. Never assume that an unknown device or a SAN volume is local.
$script:TargetBus = 'NVMe', 'SATA', 'ATA', 'RAID', 'SAS', 'SCSI', 'Virtual', 'SCM'

function Select-TargetDisks {
    # Disks Windows can go on, from Get-Disk output: internal, not empty, and not the disk holding the content (Exclude).
    param([object[]]$Disks = @(), [int[]]$Exclude = @())
    @($Disks | Where-Object { $_ -and "$($_.BusType)" -in $script:TargetBus -and $_.Size -gt 0 -and $_.Number -notin $Exclude } | Sort-Object Number)
}

function Get-TargetDisks {
    param([int[]]$Exclude = @())
    Select-TargetDisks -Disks @(Get-Disk) -Exclude $Exclude
}

function Get-ExternalDiskNumbers {
    # Disk numbers Windows reports as external or removable media (Win32_DiskDrive MediaType): a Thunderbolt or USB4
    # drive has bus type NVMe like the SSD inside the PC. Nothing when WMI can't say (Resolve-TargetDisk -External).
    param([scriptblock]$Drives = { Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop })
    @(try { & $Drives | Where-Object { "$($_.MediaType)" -match 'External|Removable' } | ForEach-Object { [int]$_.Index } } catch { })
}

function Get-DiskModelKey {
    # The disk's model name (FriendlyName and Model), what tells a disk with no ID or serial number from another.
    param([Parameter(Mandatory)]$Disk)
    "$($Disk.FriendlyName)|$($Disk.Model)".Trim('|', ' ')
}

function Get-DiskIdentifier([string]$Value) {
    $id = $Value.Trim()
    if ($id -match '^(?:[0\s{}:-]+|[f\s{}:-]{8,}|unknown|none|n/a|not specified|default string|to be filled by o\.e\.m\.)$') { return '' }
    $id
}

function Test-DiskHasId {
    param([Parameter(Mandatory)]$Disk)
    [bool]((Get-DiskIdentifier $Disk.UniqueId) -or (Get-DiskIdentifier $Disk.SerialNumber))
}

function Get-DiskLookalikes {
    # A shared identifier is not evidence of uniqueness. Compare all available identifiers.
    param([Parameter(Mandatory)]$Disk, [object[]]$Disks = @())
    $model = Get-DiskModelKey $Disk
    $id = Get-DiskIdentifier $Disk.UniqueId
    $serial = Get-DiskIdentifier $Disk.SerialNumber
    @(foreach ($other in Select-TargetDisks -Disks $Disks) {
        if ($other.Number -eq $Disk.Number) { continue }
        if ($id -or $serial) {
            if ($id -and $id -ne (Get-DiskIdentifier $other.UniqueId)) { continue }
            if ($serial -and $serial -ne (Get-DiskIdentifier $other.SerialNumber)) { continue }
        } elseif ((Get-DiskModelKey $other) -ne $model -or $other.BusType -ne $Disk.BusType -or $other.Size -ne $Disk.Size) {
            continue
        }
        $other
    })
}

function Get-DiskChangeReason {
    # Return a reason for refusing a disk, or null when every available detail still matches.
    param($Expected, $Current)
    if (-not $Expected -or -not $Current) { return 'missing' }
    $model = Get-DiskModelKey $Expected
    if (-not $model -and -not (Test-DiskHasId $Expected)) { return 'identity' }
    if ($model -ne (Get-DiskModelKey $Current)) { return 'identity' }
    foreach ($field in 'UniqueId', 'SerialNumber') {
        if ((Get-DiskIdentifier $Expected.$field) -ne (Get-DiskIdentifier $Current.$field)) { return 'identity' }
    }
    if ("$($Current.BusType)" -ne "$($Expected.BusType)" -or $Current.Size -ne $Expected.Size) { return 'identity' }
    $null
}

function Format-SameLookingDisks {
    # One line for the wizard and the log: which disks look the same and why the operator must pick.
    param([Parameter(Mandatory)][object[]]$Disks)
    $numbers = @($Disks | Sort-Object Number | ForEach-Object Number)
    $first = $Disks[0]
    'Disks {0} look the same ({1}, {2:N0} GB, {3}) and lack a unique identifier: pick the disk to erase.' -f (($numbers -join ' and ')), (Get-DiskModelKey $first), ($first.Size / 1GB), $first.BusType
}

function Get-SameLookingDisksWaitStep {
    # The deploy status step while a reimage job waits in the wizard for someone at the PC to pick one of the disks that
    # look the same. The Dashboard and Computers tab show it; the WinPE progress window
    # treats every 'Waiting for the operator*' step alike (DeployProgress.psm1).
    param([Parameter(Mandatory)][object[]]$Disks)
    'Waiting for the operator: disks {0} look the same, pick the disk at this PC' -f ((@($Disks | Sort-Object Number | ForEach-Object Number)) -join ' and ')
}

function Resolve-TargetDisk {
    <#
    .SYNOPSIS
        The disk Windows goes on: the first internal disk (NVMe, then SATA, then the rest), never a USB stick (they
        often take disk 0 in WinPE). -Requested (a disk the operator picked in the wizard) is kept when it is an
        internal disk; when it is gone or no longer a target, no other disk takes its place (Disk is $null and Short
        says why), so a disk nobody picked is never erased. -External: disk numbers Windows reports as external or
        removable media (a Thunderbolt or USB4 NVMe drive says NVMe like the SSD inside): picked first only when
        there is no other internal disk. Disk is $null when there is no internal disk; Reason says why in plain words.
    #>
    param([object[]]$Disks = @(), [int]$Requested = -1, [int[]]$Exclude = @(), [int[]]$External = @())
    $targets = @(Select-TargetDisks -Disks $Disks -Exclude $Exclude)
    $rank = @{ NVMe = 0; SATA = 1; ATA = 1; RAID = 2; SAS = 3; SCSI = 4 }
    $first = $targets | Sort-Object @{ Expression = { if ($_.Number -in $External) { 1 } else { 0 } } },
        @{ Expression = { $b = "$($_.BusType)"; if ($rank.ContainsKey($b)) { $rank[$b] } else { 9 } } }, Number |
        Select-Object -First 1
    if ($Requested -lt 0 -and $first) {
        $why = if ($first.Number -in $External) { 'external or removable media, explicit selection required' } else { 'the first internal disk' }
        return [pscustomobject]@{ Disk = $first; Choices = $targets; Reason = $why; RequiresChoice = $first.Number -in $External }
    }
    $hit = $targets | Where-Object Number -eq $Requested | Select-Object -First 1
    if ($hit) { return [pscustomobject]@{ Disk = $hit; Choices = $targets; Reason = "disk $Requested, as picked" } }

    $asked = $Disks | Where-Object { $_ -and $_.Number -eq $Requested } | Select-Object -First 1
    $why = if (-not $asked) { "there is no disk $Requested" }
           elseif ($asked.Number -in $Exclude) { "disk $Requested holds the deployment content ($(Format-DiskChoice $asked))" }
           elseif ("$($asked.BusType)" -notin $script:TargetBus) { "disk $Requested is a $($asked.BusType) disk ($(Format-DiskChoice $asked))" }
           else { "disk $Requested is empty or unreadable" }

    if ($Requested -ge 0) {
        # Never another disk in its place: nobody confirmed erasing that one.
        $msg = "Disk $Requested was picked, but $why. Nothing was erased: pick the disk again."
        return [pscustomobject]@{ Disk = $null; Choices = $targets; Short = $msg; Reason = $msg }
    }

    $seen = @($Disks | Where-Object { $_ } | Sort-Object Number | ForEach-Object { Format-DiskChoice $_ })
    [pscustomobject]@{
        Disk    = $null
        Choices = $targets
        # Short enough for the wizard's two lines; Reason, for the log, says what WinPE sees and how to fix it.
        Short  = 'No internal disk found, so nothing was erased. WinPE is missing the storage driver.'
        Reason = ('This PC has no internal disk that WinPE can see, so Windows has nowhere to go. Nothing was erased. ' +
            "WinPE sees: $(if ($seen) { $seen -join '; ' } else { 'no disks at all' }). " +
            'The SSD is usually hidden by Intel RST/VMD (Dell 11th gen and later ship with it on): set SATA/NVMe Operation to AHCI/NVMe in the BIOS, ' +
            'or check the "WinPE drivers in this boot image" line above: it must say Intel RST/VMD storage driver: yes.')
    }
}

function Set-WizardDiskChoices {
    # The initial inventory can be empty until the answer file loads a storage driver.
    # Keep the labels, dropdown and maintenance list in sync with the actual disk objects.
    # -NoDefault: no disk is preselected, so the operator must pick one (disks that look the same, Get-DiskLookalikes).
    param($Wiz, [object[]]$Disks, [int]$Requested = -1, [switch]$NoDefault, [int[]]$External = @())
    $Wiz.Disks = $Disks
    $Wiz.DiskBox.Items.Clear()
    $names = @(foreach ($disk in $Disks) {
        $label = Format-DiskChoice $disk
        if ($disk.Number -in $External) { "External or removable - $label" } else { $label }
    })
    foreach ($name in $names) { [void]$Wiz.DiskBox.Items.Add($name) }
    if ($names.Count -and $NoDefault) {
        $Wiz.DiskBox.SelectedIndex = -1
    } elseif ($names.Count) {
        $Wiz.DiskBox.SelectedIndex = 0
        for ($i = 0; $i -lt $Disks.Count; $i++) {
            if ($Disks[$i].Number -eq $Requested) { $Wiz.DiskBox.SelectedIndex = $i; break }
        }
    }
    $Wiz.OneDisk = $names.Count -eq 1 -and -not $NoDefault
    $Wiz.DiskText.Text = if ($Wiz.OneDisk) { $names[0] } else { '' }
    $Wiz.DiskLabel.Text = if ($Wiz.OneDisk) { 'Windows is installed on this disk, which is erased' }
                          elseif ($NoDefault -and $External.Count) { 'Check external media carefully. Pick the disk to erase.' }
                          elseif ($NoDefault) { 'These disks look the same: pick the one to erase and install Windows on' }
                          else { 'Disk to erase and install Windows on' }
    $Wiz.DiskBox.Visible = -not $Wiz.OneDisk
    $Wiz.DiskText.Visible = $Wiz.OneDisk
    $Wiz.EraseTargets = @($Disks | Where-Object { $_.Number -notin $External -and -not $_.IsOffline -and -not $_.IsReadOnly })
    $Wiz.EraseDisks.Text = @($Wiz.EraseTargets | ForEach-Object { Format-DiskChoice $_ }) -join [Environment]::NewLine
    if ($Wiz.EraseConfirm) {
        $Wiz.EraseConfirm.Checked = $false
        $Wiz.EraseConfirm.Enabled = $Wiz.EraseTargets.Count -gt 0
    }
}
