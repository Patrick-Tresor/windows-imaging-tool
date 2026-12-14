# What is inside a captured image (Windows build, updates, Store apps, installed programs), and what changed between
# two versions of it (Patrick, 2026-12-01: Images > Versions > Compare with current). PowerShell 5.1 compatible.
#
# Reading an image mounts it read-only (Compare-ImageVersions.ps1); the inventory is then kept next to the image file
# as <image>.inventory.json, keyed by the file's size and date, so each version is mounted once.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

function Get-ImageInventoryKey {
    # The image file's size and last write time: a cached inventory is only used for the very same file.
    param([Parameter(Mandatory)][string]$ImagePath)
    $f = New-Object IO.FileInfo $ImagePath
    if (-not $f.Exists) { return '' }
    "$($f.Length)|$($f.LastWriteTimeUtc.ToString('o'))"
}

function Get-ImageInventoryPath {
    param([Parameter(Mandatory)][string]$ImagePath)
    [IO.Path]::Combine([IO.Path]::GetDirectoryName($ImagePath), [IO.Path]::GetFileNameWithoutExtension($ImagePath) + '.inventory.json')
}

function Read-ImageInventory {
    # The cached inventory of this very image file, or $null.
    param([Parameter(Mandatory)][string]$ImagePath)
    $p = Get-ImageInventoryPath $ImagePath
    try {
        if (-not [IO.File]::Exists($p)) { return $null }
        $i = [IO.File]::ReadAllText($p) | ConvertFrom-Json
        if ("$($i.key)" -eq (Get-ImageInventoryKey $ImagePath)) { $i } else { $null }
    } catch { $null }
}

function Save-ImageInventory {
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)]$Inventory)
    $Inventory | Add-Member -NotePropertyName key -NotePropertyValue (Get-ImageInventoryKey $ImagePath) -Force
    Save-JsonFile -Path (Get-ImageInventoryPath $ImagePath) -InputObject $Inventory
}

function ConvertTo-UpdateName {
    # A DISM package name as the update people know: Package_for_RollupFix~31bf...~10.0.26100.2314.1.10 ->
    # 'Cumulative update 26100.2314'; Package_for_KB5043080~... -> 'KB5043080'; anything else: $null (not an update).
    param([string]$PackageName)
    if ($PackageName -match '^Package_for_RollupFix~.*~(?:\d+\.\d+\.)?(?<b>\d{5}\.\d+)') { return "Cumulative update $($Matches.b)" }
    if ($PackageName -match '^Package_for_(?:ServicingStack_\d+|DotNetRollup[^~]*|KB(?<kb>\d+))~') {
        if ($Matches.kb) { return "KB$($Matches.kb)" }
        if ($PackageName -match '^Package_for_ServicingStack') { return 'Servicing stack update' }
        return '.NET update'
    }
    $null
}

function ConvertTo-ImageInventory {
    <#
    .SYNOPSIS
        An image's inventory from what was read off its mount: -Packages (Get-WindowsPackage rows, PackageName),
        -Apps (Get-AppxProvisionedPackage rows: DisplayName, Version), -Programs ({ DisplayName, DisplayVersion } from
        the image's Uninstall keys) and -Build ('26100.2314'). Sorted and without duplicates, so two inventories compare.
    #>
    param([object[]]$Packages, [object[]]$Apps, [object[]]$Programs, [string]$Build)
    [pscustomobject][ordered]@{
        build    = $Build
        updates  = @($Packages | ForEach-Object { ConvertTo-UpdateName "$($_.PackageName)" } | Where-Object { $_ } | Sort-Object -Unique)
        apps     = @($Apps | Where-Object { $_ -and $_.DisplayName } | ForEach-Object { "$($_.DisplayName) $($_.Version)".Trim() } | Sort-Object -Unique)
        programs = @($Programs | Where-Object { $_ -and "$($_.DisplayName)".Trim() } | ForEach-Object { "$("$($_.DisplayName)".Trim()) $("$($_.DisplayVersion)".Trim())".Trim() } | Sort-Object -Unique)
    }
}

function Compare-ImageInventory {
    <#
    .SYNOPSIS
        What changed from -Old to -New: { Build = 'old -> new' or '', Updates/Apps/Programs = { Added, Removed } }.
        An app or program whose version changed shows as removed (old version) and added (new version).
    #>
    param([Parameter(Mandatory)]$Old, [Parameter(Mandatory)]$New)
    # Each list goes into a set once (same case rule as -contains), so a big inventory is not searched per line.
    $diff = {
        param($a, $b)
        $inA = New-Object 'Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::InvariantCultureIgnoreCase)
        $inB = New-Object 'Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::InvariantCultureIgnoreCase)
        foreach ($x in @($a)) { if ($null -ne $x) { [void]$inA.Add("$x") } }
        foreach ($x in @($b)) { if ($null -ne $x) { [void]$inB.Add("$x") } }
        [pscustomobject]@{ Added = @(@($b) | Where-Object { $_ -and -not $inA.Contains("$_") }); Removed = @(@($a) | Where-Object { $_ -and -not $inB.Contains("$_") }) }
    }
    [pscustomobject]@{
        Build    = $(if ("$($Old.build)" -ne "$($New.build)") { "$($Old.build) -> $($New.build)" } else { '' })
        Updates  = & $diff $Old.updates $New.updates
        Apps     = & $diff $Old.apps $New.apps
        Programs = & $diff $Old.programs $New.programs
    }
}

function Format-ImageComparison {
    # The comparison as text for Notepad: one section per kind, + added, - removed; "No change" when nothing differs.
    param([Parameter(Mandatory)]$Comparison, [string]$OldLabel = 'older version', [string]$NewLabel = 'current image')
    $lines = @("From $OldLabel to $NewLabel", '')
    $lines += if ($Comparison.Build) { "Windows build: $($Comparison.Build)" } else { 'Windows build: the same' }
    $any = [bool]$Comparison.Build
    foreach ($k in @(@('Updates', 'Windows updates'), @('Apps', 'Store apps (provisioned)'), @('Programs', 'Installed programs'))) {
        $d = $Comparison.($k[0])
        $lines += ''
        $lines += "$($k[1]):"
        if (-not @($d.Added).Count -and -not @($d.Removed).Count) { $lines += '  no change'; continue }
        $any = $true
        foreach ($a in @($d.Added)) { $lines += "  + $a" }
        foreach ($r in @($d.Removed)) { $lines += "  - $r" }
    }
    if (-not $any) { $lines += ''; $lines += 'No change between these two images.' }
    $lines -join [Environment]::NewLine
}

function Get-OfflineProgramList {
    # The programs installed in a mounted image: its SOFTWARE hive's Uninstall keys (64-bit and 32-bit), loaded under
    # HKLM\ImagingInventory and unloaded after. System components and updates are left out.
    param([Parameter(Mandatory)][string]$MountPath)
    $hive = [IO.Path]::Combine($MountPath, 'Windows', 'System32', 'config', 'SOFTWARE')
    $mount = 'HKLM\ImagingInventory'
    $null = & reg.exe load $mount $hive 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not load the image's registry ($hive)." }
    try {
        @(foreach ($sub in 'Microsoft\Windows\CurrentVersion\Uninstall', 'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
            $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("ImagingInventory\$sub")
            if (-not $k) { continue }
            try {
                foreach ($n in $k.GetSubKeyNames()) {
                    $e = $k.OpenSubKey($n); if (-not $e) { continue }
                    try {
                        if ($e.GetValue('SystemComponent') -eq 1 -or $e.GetValue('ParentKeyName') -or -not $e.GetValue('DisplayName')) { continue }
                        [pscustomobject]@{ DisplayName = "$($e.GetValue('DisplayName'))"; DisplayVersion = "$($e.GetValue('DisplayVersion'))" }
                    } finally { $e.Close() }
                }
            } finally { $k.Close() }
        })
        $b = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('ImagingInventory\Microsoft\Windows NT\CurrentVersion')
        if ($b) { try { $script:LastBuild = "$($b.GetValue('CurrentBuild')).$($b.GetValue('UBR'))" } finally { $b.Close() } }
    } finally {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        $null = & reg.exe unload $mount 2>&1
    }
}

function Get-MountedImageInventory {
    # The inventory of an image mounted at -MountPath (Windows only: DISM cmdlets and reg.exe).
    param([Parameter(Mandatory)][string]$MountPath)
    $script:LastBuild = ''
    $programs = @(Get-OfflineProgramList -MountPath $MountPath)
    ConvertTo-ImageInventory -Packages @(Get-WindowsPackage -Path $MountPath -ErrorAction Stop) -Apps @(Get-AppxProvisionedPackage -Path $MountPath -ErrorAction Stop) `
        -Programs $programs -Build $script:LastBuild
}

Export-ModuleMember -Function Get-ImageInventoryKey, Get-ImageInventoryPath, Read-ImageInventory, Save-ImageInventory, ConvertTo-UpdateName, ConvertTo-ImageInventory,
    Compare-ImageInventory, Format-ImageComparison, Get-OfflineProgramList, Get-MountedImageInventory
