# Disk, battery and Windows update health of a deployed PC. PowerShell 5.1 compatible.
#
# The agent (ImagingAgent.ps1) reads them about every 6 hours and puts them in its check-in (health, patch); the
# console's Computers tab shows them in its Health and Updates columns (Patrick, 2026-12-01). The Get-* functions read
# the PC; the ConvertTo-*/Format-* functions only work on what they are given, so tests run anywhere.

# A disk is worn at this percentage of its rated writes; a battery is worn below this percentage of its design capacity.
$script:DiskWornPercent = 80
$script:BatteryWornPercent = 60
# Windows is behind when its last update is older than this.
$script:PatchLateDays = 45
# C: is low on space below this (Windows updates need about 10 GB; Patrick, 2026-12-01).
$script:LowFreeBytes = [int64]10GB

function ConvertTo-DiskHealth {
    <#
    .SYNOPSIS
        One row per internal disk: { model, health ('Healthy', 'Warning', 'Unhealthy'), wear (percent of rated writes
        used, or $null), tempC }. -Disks are Get-PhysicalDisk rows; -Counters maps a disk's DeviceId to its
        Get-StorageReliabilityCounter row. USB disks are skipped.
    #>
    param([object[]]$Disks, [hashtable]$Counters = @{})
    @(foreach ($d in @($Disks)) {
        if (-not $d -or "$($d.BusType)" -in 'USB', '7') { continue }
        $c = $Counters["$($d.DeviceId)"]
        $wear = if ($c -and $null -ne $c.Wear -and "$($c.Wear)" -ne '') { [int]$c.Wear } else { $null }
        $temp = if ($c -and $c.Temperature) { [int]$c.Temperature } else { $null }
        [pscustomobject][ordered]@{
            model  = "$($d.FriendlyName)".Trim()
            health = "$($d.HealthStatus)" -replace '^0$', 'Healthy' -replace '^1$', 'Warning' -replace '^2$', 'Unhealthy'
            wear   = $wear
            tempC  = $temp
        }
    })
}

function ConvertTo-BatteryHealth {
    # Percent of its design capacity the battery still holds, or $null (no battery, or Windows does not say).
    param($FullCharged, $Designed)
    $full = 0.0; $design = 0.0
    if (-not [double]::TryParse("$FullCharged", [ref]$full) -or -not [double]::TryParse("$Designed", [ref]$design) -or $design -le 0 -or $full -le 0) { return $null }
    [int][Math]::Min(100, [Math]::Round(100 * $full / $design))
}

function Get-PcHealth {
    # PC: { disks = ConvertTo-DiskHealth, battery = percent or $null, checkedAt }. Nothing that fails stops the agent.
    param([datetime]$Now = (Get-Date))
    $disks = @(try { Get-PhysicalDisk -ErrorAction Stop } catch { })
    $counters = @{}
    foreach ($d in $disks) {
        try { $c = $d | Get-StorageReliabilityCounter -ErrorAction Stop; if ($c) { $counters["$($d.DeviceId)"] = $c } } catch { }
    }
    $full = @(try { Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop } catch { })
    $static = @(try { Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop } catch { })
    $battery = if ($full -and $static) { ConvertTo-BatteryHealth ($full[0].FullChargedCapacity) ($static[0].DesignedCapacity) } else { $null }
    [pscustomobject][ordered]@{ disks = @(ConvertTo-DiskHealth -Disks $disks -Counters $counters); battery = $battery; checkedAt = $Now.ToUniversalTime().ToString('o') }
}

function Format-PcHealth {
    <#
    .SYNOPSIS
        Console, Computers tab: the Health column for a check-in's health ("OK", "Disk worn 85%", "Battery 52%",
        "Disk Unhealthy", "C: 6 GB free"), the tooltip with every disk and the battery, and Warn when something needs
        replacing or C: has less than 10 GB free. -FreeC: the free bytes on C: from the agent's check-in (every 5 minutes).
    #>
    param($Health, $FreeC)
    $free = [int64]-1
    if ($null -ne $FreeC -and "$FreeC" -ne '') { try { $free = [int64]$FreeC } catch { $free = -1 } }
    $low = if ($free -ge 0 -and $free -lt $script:LowFreeBytes) { "C: $([Math]::Floor($free / 1GB)) GB free" } else { $null }
    $freeLine = if ($free -ge 0) { "C: drive: $('{0:N1}' -f ($free / 1GB)) GB free$(if ($low) { ' (less than 10 GB: Windows updates may fail; empty the Recycle Bin, Downloads or run Disk Cleanup)' })" } else { $null }
    if (-not $Health) {
        if ($low) { return [pscustomobject]@{ Text = $low; Detail = $freeLine; Warn = $true } }
        return [pscustomobject]@{ Text = ''; Detail = (@('The agent has not reported health yet (an older agent, or it checks every 6 hours).', $freeLine) | Where-Object { $_ }) -join "`n"; Warn = $false }
    }
    $problems = @(); $detail = @()
    foreach ($d in @($Health.disks)) {
        if (-not $d) { continue }
        $bits = @("$($d.health)")
        if ($null -ne $d.wear -and "$($d.wear)" -ne '') { $bits += "$($d.wear)% worn" }
        if ($d.tempC) { $bits += "$($d.tempC) C" }
        $detail += "Disk $($d.model): $($bits -join ', ')"
        if ("$($d.health)" -and "$($d.health)" -ne 'Healthy') { $problems += "Disk $($d.health)" }
        elseif ($null -ne $d.wear -and "$($d.wear)" -ne '' -and [int]$d.wear -ge $script:DiskWornPercent) { $problems += "Disk worn $($d.wear)%" }
    }
    if ($null -ne $Health.battery -and "$($Health.battery)" -ne '') {
        $detail += "Battery: holds $($Health.battery)% of its design capacity"
        if ([int]$Health.battery -lt $script:BatteryWornPercent) { $problems += "Battery $($Health.battery)%" }
    }
    if ($freeLine) { $detail += $freeLine }
    if ($low) { $problems += $low }
    $text = if ($problems) { $problems -join ', ' } elseif ($null -ne $Health.battery -and "$($Health.battery)" -ne '') { "OK, battery $($Health.battery)%" } else { 'OK' }
    [pscustomobject]@{ Text = $text; Detail = ($detail -join "`n"); Warn = [bool]$problems }
}

function ConvertTo-PatchLevel {
    <#
    .SYNOPSIS
        { build ('26100.2314'), lastUpdate (yyyy-MM-dd of the newest installed update), lastKb }. -HotFixes are
        Get-HotFix rows (InstalledOn can be empty); -Build and -Ubr come from the registry.
    #>
    param([object[]]$HotFixes, [string]$Build, $Ubr)
    $dated = @($HotFixes | Where-Object { $_ -and $_.InstalledOn } | Sort-Object { [datetime]$_.InstalledOn } -Descending)
    [pscustomobject][ordered]@{
        build      = $(if ($Build) { if ("$Ubr" -ne '') { "$Build.$Ubr" } else { $Build } } else { '' })
        lastUpdate = $(if ($dated) { ([datetime]$dated[0].InstalledOn).ToString('yyyy-MM-dd') } else { '' })
        lastKb     = $(if ($dated) { "$($dated[0].HotFixID)" } else { '' })
    }
}

function Get-PatchLevel {
    # PC: ConvertTo-PatchLevel from Get-HotFix and the registry.
    $hf = @(try { Get-HotFix -ErrorAction Stop } catch { })
    $build = ''; $ubr = ''
    try {
        $k = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $build = "$($k.CurrentBuild)"; $ubr = "$($k.UBR)"
    } catch { }
    ConvertTo-PatchLevel -HotFixes $hf -Build $build -Ubr $ubr
}

function Format-PatchLevel {
    # Console, Computers tab: the Updates column ("2026-11-12 (19 days)"), its tooltip, and Warn when it is behind.
    param($Patch, [datetime]$Now = (Get-Date))
    if (-not $Patch -or -not "$($Patch.lastUpdate)") {
        $b = if ($Patch -and $Patch.build) { "Windows build $($Patch.build). " } else { '' }
        return [pscustomobject]@{ Text = ''; Detail = "${b}No update date reported yet."; Warn = $false }
    }
    $at = [datetime]::ParseExact("$($Patch.lastUpdate)", 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $days = [int][Math]::Floor(($Now.Date - $at).TotalDays)
    $late = $days -gt $script:PatchLateDays
    [pscustomobject]@{
        Text   = "$($Patch.lastUpdate) ($days day$(if ($days -ne 1) { 's' }))$(if ($late) { ', behind' })"
        Detail = "Last update installed $($Patch.lastUpdate)$(if ($Patch.lastKb) { " ($($Patch.lastKb))" }). Windows build $($Patch.build).$(if ($late) { " More than $script:PatchLateDays days: check Windows Update on this PC." })"
        Warn   = $late
    }
}

function ConvertTo-ProgramList {
    # { n = name, v = version } per program, sorted, each once: from Uninstall-key rows (DisplayName, DisplayVersion,
    # SystemComponent, ParentKeyName). Windows parts and updates are left out.
    param([object[]]$Rows)
    $seen = @{}
    @($Rows | Where-Object { $_ -and "$($_.DisplayName)".Trim() -and "$($_.SystemComponent)" -ne '1' -and -not "$($_.ParentKeyName)" } |
        Sort-Object { "$($_.DisplayName)".Trim() } | ForEach-Object {
            $n = "$($_.DisplayName)".Trim(); $v = "$($_.DisplayVersion)".Trim()
            if (-not $seen.ContainsKey("$n|$v")) { $seen["$n|$v"] = $true; [pscustomobject][ordered]@{ n = $n; v = $v } }
        })
}

function Get-InstalledPrograms {
    # PC: ConvertTo-ProgramList from this PC's Uninstall keys (64-bit and 32-bit).
    $rows = foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | Select-Object DisplayName, DisplayVersion, SystemComponent, ParentKeyName
    }
    ConvertTo-ProgramList -Rows @($rows)
}

function Save-AgentPrograms {
    # PC: <status folder>\Agents\Programs\<serial>.json = { computerName, serial, checkedAt, programs }.
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Serial, [string]$ComputerName, [object[]]$Programs, [datetime]$Now = (Get-Date))
    $dir = [IO.Path]::Combine($StatusFolder, 'Agents', 'Programs')
    [void][IO.Directory]::CreateDirectory($dir)
    $key = ($Serial.Trim().ToUpperInvariant() -replace '[^A-Z0-9_-]', '_')
    $o = [pscustomobject][ordered]@{ computerName = "$ComputerName".ToUpperInvariant(); serial = $Serial.Trim(); checkedAt = $Now.ToUniversalTime().ToString('o'); programs = @($Programs) }
    [IO.File]::WriteAllText([IO.Path]::Combine($dir, "$key.json"), ($o | ConvertTo-Json -Depth 4 -Compress), (New-Object Text.UTF8Encoding $false))
}

function Find-ProgramOnPcs {
    <#
    .SYNOPSIS
        Console, Computers tab Find software: the PCs whose program list has a program whose name (or name and version) contains
        -Text (a * works as a wildcard), as @({ Computer, Program, Version, CheckedAt }), sorted by computer.
    #>
    param([Parameter(Mandatory)][string]$StatusFolder, [Parameter(Mandatory)][string]$Text)
    $pattern = "*$($Text.Trim().Trim('*'))*"
    $dir = [IO.Path]::Combine($StatusFolder, 'Agents', 'Programs')
    $files = @(if ([IO.Directory]::Exists($dir)) { [IO.Directory]::GetFiles($dir, '*.json') })
    @(foreach ($f in $files) {
        try { $o = [IO.File]::ReadAllText($f) | ConvertFrom-Json } catch { continue }
        foreach ($p in @($o.programs)) {
            if ("$($p.n)" -like $pattern -or "$($p.n) $($p.v)" -like $pattern) {
                [pscustomobject]@{ Computer = "$($o.computerName)"; Program = "$($p.n)"; Version = "$($p.v)"; CheckedAt = "$($o.checkedAt)" }
            }
        }
    }) | Sort-Object Computer, Program
}

Export-ModuleMember -Function ConvertTo-ProgramList, Get-InstalledPrograms, Save-AgentPrograms, Find-ProgramOnPcs, ConvertTo-DiskHealth, ConvertTo-BatteryHealth, Get-PcHealth, Format-PcHealth, ConvertTo-PatchLevel, Get-PatchLevel, Format-PatchLevel
