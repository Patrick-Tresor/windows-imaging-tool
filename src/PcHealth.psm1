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
        "Disk Unhealthy"), the tooltip with every disk and the battery, and Warn when something needs replacing.
    #>
    param($Health)
    if (-not $Health) { return [pscustomobject]@{ Text = ''; Detail = 'The agent has not reported health yet (an older agent, or it checks every 6 hours).'; Warn = $false } }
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

Export-ModuleMember -Function ConvertTo-DiskHealth, ConvertTo-BatteryHealth, Get-PcHealth, Format-PcHealth, ConvertTo-PatchLevel, Get-PatchLevel, Format-PatchLevel
