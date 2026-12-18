# Part of DeployCommon.psm1: drivers added to WinPE, the WinPE build cache and the WinPE packs copied to the stick.
# Dot-sourced into the module, so it shares its scope; its functions are exported there. Runs in WinPE (PowerShell
# 5.1).

function Get-WinPEDriverInfs {
    # The .inf files to load in WinPE from a folder: the x64 ones when the folder has per-architecture
    # subfolders (Dell's WinPE packs have x64 and x86), otherwise all of them. Never $script:WinPEExcludedInfs (AMD RAID).
    param([Parameter(Mandatory)][string]$Folder)
    if (-not (Test-Path -LiteralPath $Folder)) { return @() }
    $base = (Resolve-Path $Folder).ProviderPath.TrimEnd('\', '/')
    $infs = @(Get-ChildItem -Path $base -Filter *.inf -Recurse -File | Where-Object { $script:WinPEExcludedInfs -notcontains $_.Name.ToLowerInvariant() } | Sort-Object FullName)
    # Folder names below the given folder only, so a folder that is itself called x86 still gives its drivers.
    $below = { param($f) ($f.FullName.Substring($base.Length) -replace '\\', '/').ToLowerInvariant() }
    $x64 = @($infs | Where-Object { (& $below $_) -match '/(x64|amd64)/' })
    if ($x64) { $x64 } else { @($infs | Where-Object { (& $below $_) -notmatch '/(x86|arm64)/' }) }
}

function Import-WinPEDrivers {
    # Loads drivers into the running WinPE with drvload, then rescans storage. True when at least one loaded.
    param([Parameter(Mandatory)][string]$Folder)
    if (-not (Test-Path -LiteralPath $Folder)) { Write-DeployLog "No WinPE drivers to load: $Folder does not exist"; return $false }
    $infs = @(Get-WinPEDriverInfs -Folder $Folder)
    if (-not $infs) { Write-DeployLog "No WinPE drivers to load in $Folder"; return $false }
    $failed = 0
    foreach ($inf in $infs) {
        & drvload.exe $inf.FullName | Out-Null
        if ($LASTEXITCODE -ne 0) { $failed++ }
    }
    Write-DeployLog "Loaded $($infs.Count - $failed) of $($infs.Count) WinPE driver(s) from $Folder" -Level $(if ($failed -eq $infs.Count) { 'WARN' } else { 'INFO' })
    if ($failed -eq $infs.Count) { return $false }
    try { Update-HostStorageCache -ErrorAction Stop } catch { Write-Verbose "Storage cache refresh unavailable. $($_.Exception.Message)" }
    Start-Sleep -Seconds 3   # a newly loaded storage controller takes a moment to list its disks
    $true
}

function Format-WinPEDriverReport {
    # One log line from config\winpe-drivers.json (written by New-DeploymentMedia.ps1).
    param([Parameter(Mandatory)]$Report)
    $parts = @(foreach ($s in @($Report.sources)) { "$($s.name): $($s.added) added$(if (@($s.failed).Count) { ", $(@($s.failed).Count) failed" })" })
    $text = if ($parts) { "WinPE drivers in this boot image (built $($Report.built)): $($parts -join '; ')." } else { "No extra WinPE drivers in this boot image (built $($Report.built))." }
    if ($Report.problem) { $text += " $($Report.problem)" }
    $text + $(if ($Report.vmd) { ' Intel RST/VMD storage driver: yes.' } else { ' Intel RST/VMD storage driver: NO, so an SSD behind VMD stays hidden.' })
}

function Write-WinPEDriverReport {
    param([Parameter(Mandatory)][string]$Path)
    $r = if (Test-Path -LiteralPath $Path) { try { Get-Content -Raw $Path | ConvertFrom-Json } catch { $null } } else { $null }
    if ($r) { Write-DeployLog (Format-WinPEDriverReport $r) -Level $(if ($r.vmd) { 'INFO' } else { 'WARN' }) }
}

function Get-DevicesWithoutDriver {
    # Devices WinPE found but has no driver for (code 28), storage controllers first: "Name (PCI\VEN_8086&DEV_9A0B)".
    $devs = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.ConfigManagerErrorCode -eq 28 })
    $devs | Sort-Object @{ Expression = { if ("$($_.DeviceID)" -match 'VEN_8086&DEV_(9A0B|467F|A77F|7D0B|AD0B)') { 0 } else { 1 } } } |
        ForEach-Object { '{0} ({1})' -f $(if ($_.Name) { $_.Name } else { 'unknown device' }), ("$($_.DeviceID)" -replace '&SUBSYS.*$', '') }
}

function Get-AddDriverArgs {
    <#
    .SYNOPSIS
        DISM arguments that inject a driver folder into an offline Windows. Unsigned drivers are refused unless
        -ForceUnsigned: DISM's /ForceUnsigned is a bare switch, and "/ForceUnsigned:No" fails with error 87.
        PowerShell quotes an argument with a space ("/Driver:E:\Drivers\Dell\Latitude 5521") as a whole, which DISM
        reads; a trailing backslash is removed so it can't escape that closing quote.
    #>
    param([Parameter(Mandatory)][string]$ImageRoot, [Parameter(Mandatory)][string]$DriverPath, [switch]$ForceUnsigned)
    $path = $DriverPath.TrimEnd('\', '/')
    if ($path -match '^[A-Za-z]:$') { $path += '\' }   # a bare drive root keeps its backslash
    $dismArgs = @("/Image:$ImageRoot", '/Add-Driver', "/Driver:$path", '/Recurse')
    if ($ForceUnsigned) { $dismArgs += '/ForceUnsigned' }
    $dismArgs
}

# Bump when what goes into a cached WinPE build changes (components, how drivers are added), so old caches are not reused.
$script:WinPEBuildCacheFormat = 3

function Get-WinPEDriverPlan {
    <#
    .SYNOPSIS
        The .inf files each WinPE driver source adds to boot.wim (Get-WinPEDriverInfs), each with a key
        "name|SHA256". The same driver in a second source (Intel NICs and RST are in Dell's and HP's packs) is
        marked Duplicate, so it goes in once. The keys also make the WinPE build cache key.
    #>
    param([object[]]$Sources)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $plan = @(foreach ($src in @($Sources | Where-Object { $_ })) {
        $infs = @(foreach ($inf in @(Get-WinPEDriverInfs -Folder $src.Path)) {
            $key = '{0}|{1}' -f $inf.Name, (Get-FileHash -LiteralPath $inf.FullName -Algorithm SHA256).Hash
            [pscustomobject]@{ File = $inf; Key = $key; Duplicate = -not $seen.Add($key) }
        })
        [pscustomobject]@{ Name = $src.Name; Path = $src.Path; Infs = $infs }
    })
    $plan
}

# Drivers never put into WinPE. AMD RAID (rcbottom = boot-start bottom filter, rcraid, rccfg; in HP's and Dell's
# WinPE packs): with it in boot.wim the boot manager stopped on "rcbottom.sys 0xc0000098" before WinPE started, on
# HP and Dell PCs alike (reimage), also with one version only. A PC with its disk in AMD RAID mode is
# not supported in WinPE; set the disk to AHCI/NVMe in the BIOS.
$script:WinPEExcludedInfs = @('rcbottom.inf', 'rcraid.inf', 'rccfg.inf')

function New-WinPEDriverStaging {
    <#
    .SYNOPSIS
        Copies every driver of a Get-WinPEDriverPlan that goes into boot.wim (x64 only, each driver once) into one
        folder, so a single DISM /Add-Driver /Recurse adds them all in one servicing session. One Add-WindowsDriver
        call per driver opens and closes the image's registry each time: about 10 seconds a driver, 45 minutes for
        Dell's and HP's WinPE packs. Each source gets its own numbered subfolder with its folder layout (a driver's
        .sys and .cat files sit next to its .inf or below it). Other .inf files there (duplicates, x86) are left out,
        so DISM only sees the ones the plan picked.
        Returns one row per staged .inf: SourceIndex (0-based, in plan order), Name, Staged path.
    #>
    param([object[]]$Plan, [Parameter(Mandatory)][string]$Destination)
    # Remove-Item -Force: driver files out of a vendor cab are often read-only, which Directory.Delete refuses.
    if ([IO.Directory]::Exists($Destination)) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    [void][IO.Directory]::CreateDirectory($Destination)
    $sep = [IO.Path]::DirectorySeparatorChar
    $rows = New-Object System.Collections.ArrayList
    $plan = @($Plan | Where-Object { $_ })
    for ($n = 0; $n -lt $plan.Count; $n++) {
        $src = $plan[$n]
        $keep = @($src.Infs | Where-Object { -not $_.Duplicate })
        if (-not $keep) { continue }
        $base = (Resolve-Path -LiteralPath $src.Path).ProviderPath.TrimEnd('\', '/')
        $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($k in $keep) { [void]$wanted.Add($k.File.FullName) }
        # Each driver's folder once, and not a folder that is inside one already taken.
        $top = New-Object System.Collections.ArrayList
        foreach ($d in @($keep | ForEach-Object { $_.File.DirectoryName.TrimEnd('\', '/') } | Sort-Object -Unique)) {
            $inside = $false
            foreach ($t in $top) { if ($d -ieq $t -or $d.StartsWith("$t$sep", [StringComparison]::OrdinalIgnoreCase)) { $inside = $true; break } }
            if (-not $inside) { [void]$top.Add($d) }
        }
        foreach ($d in $top) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d -Recurse -File -Force)) {
                $rel = $f.FullName.Substring($base.Length).TrimStart('\', '/')
                if ($f.Extension -ieq '.inf' -and -not $wanted.Contains($f.FullName)) { continue }
                $target = [IO.Path]::Combine($Destination, "$($n + 1)", $rel)
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                [IO.File]::Copy($f.FullName, $target, $true)
                if ($f.Extension -ieq '.inf') { [void]$rows.Add([pscustomobject]@{ SourceIndex = $n; Name = $f.Name; Staged = $target }) }
            }
        }
    }
    @($rows)
}

function Get-WinPEDriverResults {
    <#
    .SYNOPSIS
        The WinPE driver report (one entry per plan source: name, added, failed, vmd) after one DISM run over the
        New-WinPEDriverStaging folder. InstalledNames are the .inf names of the drivers now in the image
        (Get-WindowsDriver's OriginalFileName), so it works whatever language DISM prints in. Without them
        (Get-WindowsDriver failed), ExitCode 0 counts every staged driver as added.
    #>
    param([object[]]$Plan, [object[]]$Staged, [string[]]$InstalledNames, [int]$ExitCode = 0)
    $left = @{}
    $known = $PSBoundParameters.ContainsKey('InstalledNames') -and $null -ne $InstalledNames
    foreach ($i in @($InstalledNames | Where-Object { $_ })) { $k = "$i".ToLowerInvariant(); $left[$k] = 1 + [int]$left[$k] }
    $plan = @($Plan | Where-Object { $_ })
    @(for ($n = 0; $n -lt $plan.Count; $n++) {
        $added = @(); $failed = @()
        foreach ($r in @($Staged | Where-Object { $_.SourceIndex -eq $n })) {
            $k = $r.Name.ToLowerInvariant()
            $ok = if ($known) { [int]$left[$k] -gt 0 } else { $ExitCode -eq 0 }
            if ($ok) { if ($known) { $left[$k]-- }; $added += $r.Name } else { $failed += $r.Name }
        }
        [ordered]@{ name = $plan[$n].Name; added = $added.Count; failed = @($failed)
            vmd = @($added | Where-Object { $_ -match '^(iaStorVD|iaStorAC|iaStorAVC|iaVROC|iaStorE)\.inf$' } | Select-Object -Unique) }
    })
}

function Get-WinPEBuildKey {
    <#
    .SYNOPSIS
        A key for boot.wim with its optional components and WinPE drivers in: the same key means the same result,
        so a build can reuse it instead of adding them again (minutes of DISM calls). It changes with the ADK's
        WinPE (copype's boot.wim size and date), the component list, and any driver source or .inf file.
    #>
    param([Parameter(Mandatory)][string]$BaseWim, [string[]]$Components, [object[]]$DriverPlan)
    $wim = Get-Item -LiteralPath $BaseWim
    $lines = @("format=$script:WinPEBuildCacheFormat", "wim=$($wim.Length)|$($wim.LastWriteTimeUtc.Ticks)", "components=$(@($Components) -join ',')")
    foreach ($s in @($DriverPlan)) {
        $lines += "source=$($s.Name)|$($s.Path)"
        foreach ($i in @($s.Infs)) { $lines += "inf=$($i.Key)" }
        foreach ($file in Get-ChildItem -LiteralPath $s.Path -Recurse -File -Force -ErrorAction Stop | Sort-Object FullName) {
            $lines += "$($file.FullName)|$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash)"
        }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))) } finally { $sha.Dispose() }
    (-join ($bytes[0..7] | ForEach-Object { $_.ToString('x2') }))
}

function Get-WinPEBuildCacheDir {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::Combine($HOME, '.cache') }
    [IO.Path]::Combine($base, 'ImagingConsole', 'WinPEBuilds')
}

function Find-WinPEBuildCache {
    # The cached boot.wim for Key and the driver report saved with it; $null when there is none.
    param([Parameter(Mandatory)][string]$Key, [string]$CacheDir = (Get-WinPEBuildCacheDir))
    $dir = [IO.Path]::Combine($CacheDir, $Key)
    $wim = [IO.Path]::Combine($dir, 'boot.wim')
    $json = [IO.Path]::Combine($dir, 'build.json')
    if (-not ([IO.File]::Exists($wim) -and [IO.File]::Exists($json))) { return $null }
    try { $info = [IO.File]::ReadAllText($json) | ConvertFrom-Json } catch { return $null }
    try {
        if (-not $info.sha256 -or [IO.FileInfo]::new($wim).Length -eq 0 -or
            (Get-FileHash -LiteralPath $wim -Algorithm SHA256 -ErrorAction Stop).Hash -ne $info.sha256) { return $null }
    } catch { return $null }
    [pscustomobject]@{ Wim = $wim; Built = $info.built; Sources = @($info.sources | Where-Object { $_ }) }
}

function Save-WinPEBuildCache {
    <#
    .SYNOPSIS
        Keeps a copy of boot.wim (components and drivers in, nothing else) and its driver report under Key, and
        deletes all but the newest Keep builds: each one is a few hundred MB.
    #>
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$WimPath,
        [object[]]$Sources,
        [string]$CacheDir = (Get-WinPEBuildCacheDir),
        [int]$Keep = 2
    )
    $dir = [IO.Path]::Combine($CacheDir, $Key)
    $staging = "$dir.new"
    if ([IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging, $true) }
    [void][IO.Directory]::CreateDirectory($staging)
    [IO.File]::Copy($WimPath, [IO.Path]::Combine($staging, 'boot.wim'))
    $digest = (Get-FileHash -LiteralPath $WimPath -Algorithm SHA256 -ErrorAction Stop).Hash
    $info = [ordered]@{ sha256 = $digest; built = (Get-Date).ToString('yyyy-MM-dd HH:mm'); sources = @($Sources) }
    Save-JsonFile -Path ([IO.Path]::Combine($staging, 'build.json')) -InputObject $info -Depth 4
    if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir, $true) }
    [IO.Directory]::Move($staging, $dir)
    # The JSON marks a finished build; a folder without one (a build stopped halfway) is removed too.
    $old = @(Get-ChildItem -LiteralPath $CacheDir -Directory | Where-Object { $_.FullName -ne (Get-Item -LiteralPath $dir).FullName } |
        Sort-Object @{ Expression = { $j = [IO.Path]::Combine($_.FullName, 'build.json'); if ([IO.File]::Exists($j)) { [IO.File]::GetLastWriteTimeUtc($j) } else { [DateTime]::MinValue } }; Descending = $true })
    $old | Select-Object -Skip ([Math]::Max(0, $Keep - 1)) | ForEach-Object { try { [IO.Directory]::Delete($_.FullName, $true) } catch { } }
    $dir
}

function Get-WinPEPackCopyPlan {
    <#
    .SYNOPSIS
        A Get-MediaCopyPlan-shaped plan that puts a vendor WinPE driver pack on the stick under
        Drivers\_WinPE\<pack folder>, for drvload when boot.wim lacks a driver. The x86 and arm64 folders are left
        out: WinPE is x64 and Get-WinPEDriverInfs never loads them, and they are about half the files.
    #>
    param([Parameter(Mandatory)][string]$PackPath, [string]$Under = 'Drivers\_WinPE')
    $base = (Get-Item -LiteralPath $PackPath).FullName.TrimEnd('\', '/')
    $prefix = "$($Under.Trim('\'))\$(Split-Path $base -Leaf)"
    $items = New-Object System.Collections.ArrayList
    $dirs = New-Object System.Collections.ArrayList
    [void]$dirs.Add($prefix)
    $skip = '(^|[\\/])(x86|arm64)([\\/]|$)'
    foreach ($d in Get-ChildItem -LiteralPath $base -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object FullName) {
        $rel = $d.FullName.Substring($base.Length + 1)
        if ($rel -notmatch $skip) { [void]$dirs.Add("$prefix\$($rel -replace '/', '\')") }
    }
    $total = [int64]0
    foreach ($f in Get-ChildItem -LiteralPath $base -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName) {
        $rel = $f.FullName.Substring($base.Length + 1)
        if ($rel -match $skip) { continue }
        [void]$items.Add([pscustomobject]@{ Relative = "$prefix\$($rel -replace '/', '\')"; Source = $f.FullName; Length = [int64]$f.Length })
        $total += $f.Length
    }
    [pscustomobject]@{ Items = @($items); Directories = @($dirs); TotalBytes = $total; FileCount = $items.Count; Missing = @() }
}
