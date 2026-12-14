# Shared helpers for capture and deploy. Runs in WinPE (PowerShell 5.1, WinPE-PowerShell component).

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'NetworkSignIn.psm1')   # Connect-WiredSignIn (802.1X) for Find-ContentRoot

$script:LogPath = 'X:\Windows\Temp\Deploy.log'

function New-ImagingWorkDirectory {
    # Each job owns only this child, so its cleanup never removes a sibling job or the caller's parent folder.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][ValidateSet('build', 'service')][string]$Kind)
    $fullRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root)
    [void][IO.Directory]::CreateDirectory($fullRoot)
    New-Item -ItemType Directory -Path (Join-Path $fullRoot "$Kind-$([guid]::NewGuid().ToString('N'))") -ErrorAction Stop |
        Select-Object -ExpandProperty FullName
}

function Format-ConsoleText {
    <#
    .SYNOPSIS
        Splits a console line into lines that fit the window, at spaces where possible. Continuation lines are
        indented, so a long error reads as one block instead of running off the right edge.
    #>
    param([AllowEmptyString()][string]$Text, [int]$Width = 100, [int]$Indent = 9)
    if ($Width -lt 20) { $Width = 20 }
    $lines = New-Object System.Collections.Generic.List[string]
    $pad = ' ' * $Indent
    $rest = $Text
    $first = $true
    while ($true) {
        $room = if ($first) { $Width } else { $Width - $Indent }
        if ($rest.Length -le $room) { $lines.Add($(if ($first) { $rest } else { $pad + $rest })); break }
        $cut = $rest.LastIndexOf(' ', $room)
        if ($cut -lt [int]($room / 2)) { $cut = $room }   # no good space: break inside the word
        $part = $rest.Substring(0, $cut).TrimEnd()
        $lines.Add($(if ($first) { $part } else { $pad + $part }))
        $rest = $rest.Substring($cut).TrimStart()
        $first = $false
        if (-not $rest) { break }
    }
    $lines.ToArray()
}

function Get-ConsoleWidth {
    try { $w = $Host.UI.RawUI.WindowSize.Width; if ($w -gt 0) { return $w - 1 } } catch { }
    100
}

function Set-DeployConsole {
    # Makes the WinPE console wide enough for the log (up to 140 columns, as the screen allows), with the buffer
    # as wide as the window so nothing is cut off at the right edge, and a long history to scroll back in.
    try {
        $raw = $Host.UI.RawUI
        $raw.WindowTitle = 'Deploy Windows'
        $max = $raw.MaxPhysicalWindowSize
        $w = [Math]::Min(140, $max.Width); $h = [Math]::Min(40, $max.Height)
        if ($w -lt 20 -or $h -lt 10) { return }
        $buffer = New-Object Management.Automation.Host.Size($w, [Math]::Max(3000, $raw.BufferSize.Height))
        $window = New-Object Management.Automation.Host.Size($w, $h)
        # The buffer can never be narrower than the window: shrink the window first, grow the buffer first.
        if ($w -lt $raw.WindowSize.Width) { $raw.WindowSize = $window; $raw.BufferSize = $buffer }
        else { $raw.BufferSize = $buffer; $raw.WindowSize = $window }
    } catch { }   # a host without a resizable console (ISE, CI): keep what it has
}

function Test-WinPE {
    # WinPE has this key; a normal Windows (the console PC, CI) does not.
    try { $null -ne [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\MiniNT') } catch { $false }
}

function Set-DeployConsoleWindow {
    <#
    .SYNOPSIS
        Hides or shows the black console window that startnet.cmd and Deploy-Image.ps1 run in. In WinPE the deploy
        windows are full screen and the log is in their log box and What happened, so the console only got in the way.
        It comes back when a deployment fails with no progress window to show it, so the command prompt that
        startnet.cmd then opens can be seen. Does nothing outside WinPE unless -Force.
    #>
    param([switch]$Show, [switch]$Force)
    if (-not $Force -and -not (Test-WinPE)) { return $false }
    try {
        if (-not ('ImagingTool.DeployConsoleWindow' -as [type])) {
            Add-Type -Namespace ImagingTool -Name DeployConsoleWindow -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
        }
        $h = [ImagingTool.DeployConsoleWindow]::GetConsoleWindow()
        if ($h -eq [IntPtr]::Zero) { return $false }
        [void][ImagingTool.DeployConsoleWindow]::ShowWindow($h, $(if ($Show) { 5 } else { 0 }))   # 5 = SW_SHOW, 0 = SW_HIDE
        $true
    } catch { $false }
}

function Set-DeployLogPath {
    # Write-DeployLog writes to X:\Windows\Temp\Deploy.log (WinPE) unless a script points it somewhere else.
    # -New starts the file empty.
    param([Parameter(Mandatory)][string]$Path, [switch]$New)
    if ($New) { Set-Content -Path $Path -Value $null }
    $script:LogPath = $Path
}

function Write-DeployLog {
    # The log keeps the full line with date and level; the console gets the time and the message, wrapped to fit.
    param([Parameter(Mandatory)][string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO')
    $now = Get-Date
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f $now, $Level, $Message
    Add-Content -Path $script:LogPath -Value $line
    $color = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
    $prefix = @{ INFO = ''; WARN = 'Warning: '; ERROR = 'ERROR: ' }[$Level]
    foreach ($l in (Format-ConsoleText -Text ('{0:HH:mm:ss} {1}{2}' -f $now, $prefix, $Message) -Width (Get-ConsoleWidth))) {
        Write-Host $l -ForegroundColor $color
    }
}

function Invoke-Native {
    # Runs an external tool, logs it, and throws on a non-zero exit code. -NoThrow returns the exit code instead,
    # for callers that accept some codes (DISM's "not applicable").
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [switch]$NoThrow)
    Write-DeployLog "> $FilePath $($ArgumentList -join ' ')"
    & $FilePath @ArgumentList 2>&1 | ForEach-Object { Add-Content -Path $script:LogPath -Value "  $_" }
    if ($NoThrow) { return $LASTEXITCODE }
    if ($LASTEXITCODE -ne 0) { throw "$FilePath exited with code $LASTEXITCODE" }
}

function Get-NativeProgress {
    <#
    .SYNOPSIS
        How far a DISM run is, from what it has printed so far. $null before it printed any progress.
    .DESCRIPTION
        /Add-Driver prints "Installing 12 of 76 - ...": Percent counts the drivers done, Done/Total give the count.
        Everything else (/Apply-Image, /Capture-Image) draws a bar "[=====  45.0%  ]": Percent is its last value.
    #>
    param([AllowEmptyString()][string]$Text)
    if (-not $Text) { return $null }
    $drivers = [regex]::Matches($Text, 'Installing (\d+) of (\d+)')
    # DISM on a French or German console PC: "Installation de 12 sur 76 - C:\...\x.inf", "12 von 76 - ...".
    if (-not $drivers.Count) { $drivers = [regex]::Matches($Text, '(?m)\b(\d+) \p{L}+ (\d+) - [^\r\n]*\.inf\b') }
    if ($drivers.Count) {
        $m = $drivers[$drivers.Count - 1]
        $n = [int]$m.Groups[1].Value; $total = [int]$m.Groups[2].Value
        if ($total -gt 0) {
            return [pscustomobject]@{ Percent = [int][Math]::Floor(100 * ($n - 1) / $total); Done = $n - 1; Total = $total }
        }
    }
    # qemu-img convert -p prints "    (45.00/100%)": the first number is the percent, not the 100.
    $qemu = [regex]::Matches($Text, '\((\d{1,3})(?:[.,]\d+)?/100%\)')
    if ($qemu.Count) {
        return [pscustomobject]@{ Percent = [Math]::Min(100, [int]$qemu[$qemu.Count - 1].Groups[1].Value); Done = $null; Total = $null }
    }
    $found = [regex]::Matches($Text, '(\d{1,3})(?:[.,]\d+)?\s?%')
    if (-not $found.Count) { return $null }
    $pct = [Math]::Min(100, [int]$found[$found.Count - 1].Groups[1].Value)
    [pscustomobject]@{ Percent = $pct; Done = $null; Total = $null }
}

function Get-NativeLogLines {
    # The lines of a tool's output worth keeping in the log: no progress bar redraws ("[==== 45.0% ]", one per
    # percent when DISM writes to a file), no blank lines.
    param([AllowEmptyString()][string]$Text)
    if (-not $Text) { return @() }
    @($Text -split "[`r`n]+" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*\[[=\s]*\d{1,3}(?:[.,]\d+)?\s?%[=\s]*\]\s*$' })
}

function Read-SharedText([string]$Path) {
    # Reads a file another process still writes to. File.ReadAllText asks for FileShare.Read, which fails while
    # the redirected stream has the file open for writing.
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { '' }
}

function Invoke-NativeWithProgress {
    # Like Invoke-Native for long DISM runs: reads the tool's output every few seconds and calls OnProgress with
    # the last percentage it printed (or $null) and the Get-NativeProgress result, so the progress window and the
    # dashboard follow along. Only the result lines go to the log, not every progress bar redraw.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory)][scriptblock]$OnProgress,
        [scriptblock]$OnLog,
        [switch]$NoThrow
    )
    $command = "> $FilePath $($ArgumentList -join ' ')"
    if ($OnLog) { & $OnLog $command | Out-Null } else { Write-DeployLog $command }
    $logBase = Join-Path $env:TEMP "native-$([guid]::NewGuid().ToString('N'))"
    $stdout = "$logBase.out"
    $stderr = "$logBase.err"
    $start = @{
        FilePath = $FilePath; RedirectStandardOutput = $stdout; RedirectStandardError = $stderr
        NoNewWindow = $true; PassThru = $true; ErrorAction = 'Stop'
    }
    if ($ArgumentList.Count) {
        # Start-Process joins arguments into a Windows command line. Escape embedded quotes and trailing backslashes.
        $start.ArgumentList = (($ArgumentList | ForEach-Object {
            if ($_ -and $_ -notmatch '[\s"]') { $_ }
            else { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
        }) -join ' ')
    }
    $p = $null
    try {
        $p = Start-Process @start
        $null = $p.Handle   # PowerShell 5.1 only keeps ExitCode if the handle was read before exit
        while (-not $p.WaitForExit(2000)) {
            $text = "$(Read-SharedText $stdout)`n$(Read-SharedText $stderr)"
            $info = Get-NativeProgress -Text $text
            try { & $OnProgress $(if ($info) { $info.Percent } else { $null }) $info $text | Out-Null } catch { }
        }
        $p.WaitForExit()
        $code = $p.ExitCode
        Get-NativeLogLines -Text "$(Read-SharedText $stdout)`n$(Read-SharedText $stderr)" | ForEach-Object {
            if ($OnLog) { & $OnLog $_ | Out-Null } else { Add-Content -Path $script:LogPath -Value "  $_" }
        }
        if ($NoThrow) { return $code }
        if ($code -ne 0) { throw "$FilePath exited with code $code" }
    } finally {
        if ($p) { $p.Dispose() }
        Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-MakerName {
    # The short maker name the driver catalog and every screen use: Dell Inc. -> Dell, Hewlett-Packard -> HP,
    # LENOVO -> Lenovo; any other maker as WMI gives it.
    param([string]$Manufacturer)
    $m = "$Manufacturer".Trim()
    switch -Wildcard ($m) {
        'Dell*'    { 'Dell' }
        'HP'       { 'HP' }
        'Hewlett*' { 'HP' }
        'LENOVO'   { 'Lenovo' }
        default    { $m }
    }
}

function Get-HardwareIdentity {
    # Returns the values the driver catalog can match on.
    $cs   = Get-CimInstance Win32_ComputerSystem
    $csp  = Get-CimInstance Win32_ComputerSystemProduct
    $bios = Get-CimInstance Win32_BIOS
    $sku  = $null
    try { $sku = (Get-CimInstance -Namespace root\wmi -ClassName MS_SystemInformation -ErrorAction Stop).SystemSKU } catch { }

    # Some firmware does not supply all the SMBIOS strings. An absent identifier must not stop deployment.
    $maker = ConvertTo-MakerName ([string]$cs.Manufacturer)

    $model = ([string]$cs.Model).Trim()
    $machineType = $null
    if ($maker -eq 'Lenovo') {
        # Lenovo puts the machine type (e.g. 21HDS0AB00) in Model and the friendly name in Version.
        $machineType = $model.Substring(0, [Math]::Min(4, $model.Length))
        $version = ([string]$csp.Version).Trim()
        if ($version) { $model = $version }
    }
    if ($maker -eq 'Lenovo') {
        # Lenovo's SystemSKU is a long text (LENOVO_MT_20FR_BU_Think_FM_ThinkPad X1 Yoga 1st), not an ID driver
        # catalogs use: the machine type is the Lenovo ID. Kept as a SKU it became a second catalog row (Patrick,
        # 2026-11-23: three Lenovo rows for one model).
        $sku = $null
    }
    if ($maker -eq 'HP' -and $sku) {
        # HP's SystemSKU is the order number; the 4-char baseboard product is what driver catalogs use.
        $product = ([string](Get-CimInstance Win32_BaseBoard).Product).Trim()
        if ($product) { $sku = $product }
    }

    $serial = ([string]$bios.SerialNumber).Trim()
    if (-not $serial) { $serial = ([string]$csp.IdentifyingNumber).Trim() }
    [pscustomobject]@{
        Maker       = $maker
        Model       = $model
        MachineType = $machineType
        Sku         = if ($sku) { ([string]$sku).Trim() } else { $null }
        Serial      = $serial
        IsUefi      = Test-UefiBoot
    }
}

function Get-WinPEDriverInfs {
    # The .inf files to load in WinPE from a folder: the x64 ones when the folder has per-architecture
    # subfolders (Dell's WinPE packs have x64 and x86), otherwise all of them. Never $script:WinPEExcludedInfs (AMD RAID).
    param([Parameter(Mandatory)][string]$Folder)
    if (-not (Test-Path $Folder)) { return @() }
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
    if (-not (Test-Path $Folder)) { Write-DeployLog "No WinPE drivers to load: $Folder does not exist"; return $false }
    $infs = @(Get-WinPEDriverInfs -Folder $Folder)
    if (-not $infs) { Write-DeployLog "No WinPE drivers to load in $Folder"; return $false }
    $failed = 0
    foreach ($inf in $infs) {
        & drvload.exe $inf.FullName | Out-Null
        if ($LASTEXITCODE -ne 0) { $failed++ }
    }
    Write-DeployLog "Loaded $($infs.Count - $failed) of $($infs.Count) WinPE driver(s) from $Folder" -Level $(if ($failed -eq $infs.Count) { 'WARN' } else { 'INFO' })
    if ($failed -eq $infs.Count) { return $false }
    try { Update-HostStorageCache -ErrorAction Stop } catch { }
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
    $r = if (Test-Path $Path) { try { Get-Content -Raw $Path | ConvertFrom-Json } catch { $null } } else { $null }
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
# HP and Dell PCs alike (reimage, 2026-12-07), also with one version only. A PC with its disk in AMD RAID mode is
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
    $info = [ordered]@{ built = (Get-Date).ToString('yyyy-MM-dd HH:mm'); sources = @($Sources) }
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

function New-DeployedMarker {
    # Written to <Windows drive>\Temp\deployed.json after a deployment; FirstBoot.ps1 deletes it once Windows runs.
    # While it is there, WinPE knows this disk holds a Windows that has not started yet.
    param([Parameter(Mandatory)]$Identity, [string]$AnswerFile, [string]$ComputerName)
    [pscustomobject]@{
        serial       = "$($Identity.Serial)"
        answerFile   = $AnswerFile
        computerName = $ComputerName
        deployed     = (Get-Date).ToString('o')
    }
}

function Find-UnstartedDeployment {
    <#
    .SYNOPSIS
        Looks on this PC's volumes for a Windows this tool deployed that has never started (\Temp\deployed.json with this PC's
        serial). Found means the PC restarted into WinPE again, usually from a USB stick left in,
        so an Unattended countdown must not wipe it a second time. Returns the marker or $null.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Serial,
        [string[]]$Roots = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' } | ForEach-Object { $_.RootDirectory.FullName }),
        [string[]]$ExcludeRoots = @()
    )
    $skip = @($ExcludeRoots + 'X:\' | Where-Object { $_ } | ForEach-Object { $_.Substring(0, [Math]::Min(2, $_.Length)).ToUpperInvariant() })
    foreach ($r in $Roots) {
        if ($r.Length -ge 2 -and $r.Substring(0, 2).ToUpperInvariant() -in $skip) { continue }
        # .NET calls, not Join-Path/Test-Path/Get-Content: a volume PowerShell has no drive for (the old Windows
        # partition at C: on a BitLocker or not-yet-ready disk) makes those throw "A drive with the name 'C' does
        # not exist", which stopped the deploy before the wizard opened.
        try {
            $path = [IO.Path]::Combine($r, 'Temp', 'deployed.json')
            if (-not [IO.File]::Exists($path)) { continue }
            $m = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        } catch { continue }
        if ("$($m.serial)" -eq $Serial) {
            $m | Add-Member -NotePropertyName path -NotePropertyValue $path -Force
            return $m
        }
    }
    $null
}

function Get-DeployHardwareCheck {
    <#
    .SYNOPSIS
        Before anything is erased (Patrick, 2026-12-01): Stop when the target disk can't hold the image (its applied
        size, the boot and recovery partitions and room for Windows to start), Warnings when the disk leaves little
        room or the PC has less than 4 GB of memory. A size that is 0 or unknown is not checked. No TPM or other
        Windows 11 check: Windows goes on any PC (Patrick, 2026-11-22).
    #>
    param([int64]$DiskBytes, [int64]$ImageBytes, [int64]$RamBytes)
    $gb = { param([int64]$b) '{0:N0} GB' -f [Math]::Ceiling($b / 1GB) }
    $partitions = [int64]1.5GB   # EFI 260 MB, MSR 16 MB, Recovery 1 GB, rounded up
    $stop = $null; $warnings = @(); $needed = 0
    if ($DiskBytes -gt 0 -and $ImageBytes -gt 0) {
        $needed = $ImageBytes + $partitions + [int64]4GB
        if ($DiskBytes -lt $needed) {
            $stop = "The disk is $(& $gb $DiskBytes) but this image needs at least $(& $gb $needed). Nothing was erased: use a bigger disk or a smaller image."
        } elseif ($DiskBytes -lt $ImageBytes + $partitions + [int64]20GB) {
            $warnings += "The disk ($(& $gb $DiskBytes)) leaves less than 20 GB free after the image ($(& $gb $ImageBytes)): updates and apps may fill it."
        }
    }
    if ($RamBytes -gt 0 -and $RamBytes -lt [int64]3.5GB) {
        # 3.5: a "4 GB" PC reports a little less (memory the firmware and graphics keep).
        $warnings += "This PC has $('{0:N1}' -f ($RamBytes / 1GB)) GB of memory: Windows is slow with less than 4 GB."
    }
    $space = if ($needed) { "disk $(& $gb $DiskBytes), image $(& $gb $ImageBytes), minimum $(& $gb $needed)" }
             else { 'image size unknown, capacity not checked' }
    $memory = if ($RamBytes -gt 0) { '{0:N1} GB' -f ($RamBytes / 1GB) } else { 'unknown' }
    [pscustomobject]@{ Stop = $stop; Warnings = @($warnings); Summary = "$space, RAM $memory" }
}

function Get-ImageAppliedSize {
    # A plan can show an unknown size. Before diskpart, require a verified edition.
    param([Parameter(Mandatory)][string]$ImagePath, [int]$Index = 1, [switch]$VerifyIndex)
    try {
        if (-not (Get-Command Get-WindowsImage -ErrorAction SilentlyContinue)) {
            throw 'Get-WindowsImage is unavailable. Rebuild the boot media with WinPE-DismCmdlets.'
        }
        $edition = Get-WindowsImage -ImagePath $ImagePath -Index $Index -ErrorAction Stop
        if (-not $edition -or $edition.ImageIndex -ne $Index) { throw "Index $Index was not found." }
        [int64]$edition.ImageSize
    } catch {
        if ($VerifyIndex) { throw "Cannot verify index $Index in $ImagePath. Nothing was erased. $($_.Exception.Message)" }
        [int64]0
    }
}

function Test-ImageFile {
    <#
    .SYNOPSIS
        Checks a .wim or .esd before a disk is erased for it (2026-12-13 list, item 9), in a few seconds whatever its size:
        the WIM header (MSWIM, one part, enough editions for -Index), every resource it names (lookup table, XML,
        boot metadata, integrity table) inside the file, so a copy cut short is caught, and, when the image has an
        integrity table (captures and exports here use /CheckIntegrity), the SHA-1 of its first, middle and last chunk
        (-Samples). A full check would read the whole image, which takes minutes from a stick or share.
    .OUTPUTS
        Ok, Problem (one short line), Checked (what was checked, for the log).
    #>
    param([Parameter(Mandatory)][string]$Path, [int]$Index = 1, [int]$Samples = 3)
    $fail = { param($Why) [pscustomobject]@{ Ok = $false; Problem = $Why; Checked = '' } }
    if (-not [IO.File]::Exists($Path)) { return & $fail 'the image file is missing' }
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $length = $stream.Length
        if ($length -lt 208) { return & $fail 'the image file is too short to be a WIM (incomplete copy?)' }
        $reader = New-Object IO.BinaryReader($stream)
        $header = $reader.ReadBytes(208)
        if ([Text.Encoding]::ASCII.GetString($header, 0, 5) -ne 'MSWIM' -or $header[5] -ne 0) { return & $fail 'the image file is not a WIM or ESD (bad header)' }
        if ([BitConverter]::ToUInt32($header, 8) -ne 208) { return & $fail 'the image header has an unknown size' }
        $totalParts = [BitConverter]::ToUInt16($header, 42)
        if ($totalParts -ne 1) { return & $fail "the image is split into $totalParts parts" }
        $count = [BitConverter]::ToUInt32($header, 44)
        if ($Index -lt 1 -or $Index -gt $count) { return & $fail "the image has $count edition(s), not index $Index" }
        # Resource headers: 7-byte size, 1 flag byte, 8-byte offset, 8-byte original size.
        $resource = {
            param($At)
            $sizeBytes = New-Object byte[] 8
            [Array]::Copy($header, $At, $sizeBytes, 0, 7)   # the 8th byte is the flags
            [pscustomobject]@{ Size = [BitConverter]::ToInt64($sizeBytes, 0); Offset = [BitConverter]::ToInt64($header, $At + 8) }
        }
        $named = [ordered]@{ 'lookup table' = (& $resource 48); 'XML data' = (& $resource 72); 'boot metadata' = (& $resource 96); 'integrity table' = (& $resource 124) }
        foreach ($k in $named.Keys) {
            $r = $named[$k]
            if ($r.Size -le 0) { continue }
            if ($r.Offset -lt 208 -or $r.Offset + $r.Size -gt $length) { return & $fail "the image file is incomplete: its $k is past the end of the file (copy cut short?)" }
        }
        if ($named['lookup table'].Size -le 0 -or $named['XML data'].Size -le 0) { return & $fail 'the image file has no lookup table or XML data (incomplete capture?)' }
        $checked = "header, $count edition(s), $('{0:N1}' -f ($length / 1GB)) GB"
        $table = $named['integrity table']
        if ($table.Size -lt 12) { return [pscustomobject]@{ Ok = $true; Problem = ''; Checked = "$checked; no integrity table, chunk hashes not checked" } }
        [void]$stream.Seek($table.Offset, [IO.SeekOrigin]::Begin)
        $tableBytes = $reader.ReadBytes([int][Math]::Min($table.Size, 64MB))
        $entries = [BitConverter]::ToUInt32($tableBytes, 4)
        $chunk = [BitConverter]::ToUInt32($tableBytes, 8)
        # The integrity table covers the file from the end of the header to the end of the lookup table.
        $covered = $named['lookup table'].Offset + $named['lookup table'].Size - 208
        if ($chunk -le 0 -or $entries -le 0 -or 12 + 20 * [int64]$entries -gt $tableBytes.Length -or [Math]::Ceiling($covered / $chunk) -ne $entries) {
            return & $fail 'the image integrity table does not match the file (damaged or incomplete image)'
        }
        $picks = @(0, [int][Math]::Floor(($entries - 1) / 2), ($entries - 1)) | Select-Object -Unique | Select-Object -First ([Math]::Max(1, $Samples))
        $sha = [Security.Cryptography.SHA1]::Create()
        try {
            foreach ($i in $picks) {
                $start = 208 + [int64]$i * $chunk
                $size = [int][Math]::Min([int64]$chunk, $covered - [int64]$i * $chunk)
                [void]$stream.Seek($start, [IO.SeekOrigin]::Begin)
                $data = $reader.ReadBytes($size)
                if ($data.Length -ne $size) { return & $fail 'the image file is incomplete (copy cut short?)' }
                $actual = $sha.ComputeHash($data)
                $expected = New-Object byte[] 20
                [Array]::Copy($tableBytes, 12 + 20 * $i, $expected, 0, 20)
                if ([BitConverter]::ToString($actual) -ne [BitConverter]::ToString($expected)) {
                    return & $fail "the image file is damaged: chunk $($i + 1) of $entries does not match its checksum"
                }
            }
        } finally { $sha.Dispose() }
        [pscustomobject]@{ Ok = $true; Problem = ''; Checked = "$checked; checksums of $($picks.Count) of $entries chunks match" }
    } catch {
        & $fail "the image file can't be read: $($_.Exception.Message)"
    } finally { if ($stream) { $stream.Dispose() } }
}

function New-DiskpartScript {
    # Wipes the disk and creates Microsoft's recommended UEFI layout: GPT with EFI (S:), MSR, Windows (W:), Recovery.
    param([Parameter(Mandatory)][int]$DiskNumber)
    @"
select disk $DiskNumber
clean
convert gpt
create partition efi size=260
format quick fs=fat32 label="System"
assign letter=S
create partition msr size=16
create partition primary
shrink minimum=1024
format quick fs=ntfs label="Windows"
assign letter=W
create partition primary
format quick fs=ntfs label="Recovery"
set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"
gpt attributes=0x8000000000000001
exit
"@
}

function Test-CatalogIdMatch {
    # Whether a catalog entry's sku or machineType (one value, or several split by commas or semicolons) holds $Value.
    param($List, $Value)
    if (-not "$List".Trim() -or -not "$Value".Trim()) { return $false }
    @("$List" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -contains "$Value".Trim()
}

function Find-DriverCatalogMatch {
    # The most specific catalog entry for a PC, without logging, so the console can re-check reported PCs.
    # Status: Matched, InboxOnly (an entry with no path), Fallback (maker fallback), None.
    param(
        [Parameter(Mandatory)]$Identity,
        [string]$CatalogPath,
        $Catalog   # the parsed catalog, instead of CatalogPath, when checking many PCs
    )
    $catalog = if ($Catalog) { $Catalog } else { Get-Content -Raw -Path $CatalogPath | ConvertFrom-Json }
    $mine = @($catalog.entries | Where-Object { $_.maker -eq $Identity.Maker })

    $by = 'sku'
    # sku and machineType may list several values ("0B0B, 0C1D"): a downloaded pack is one entry for all its IDs.
    $match = $mine | Where-Object { Test-CatalogIdMatch $_.sku $Identity.Sku } | Select-Object -First 1
    if (-not $match) { $by = 'machineType';  $match = $mine | Where-Object { Test-CatalogIdMatch $_.machineType $Identity.MachineType } | Select-Object -First 1 }
    if (-not $match) { $by = 'model';        $match = $mine | Where-Object { $_.model -and $_.model -eq $Identity.Model } | Select-Object -First 1 }
    if (-not $match) { $by = 'modelPattern'; $match = $mine | Where-Object { $_.modelPattern -and $Identity.Model -like $_.modelPattern } | Select-Object -First 1 }

    if ($match) {
        $status = if ($match.path) { 'Matched' } else { 'InboxOnly' }
        return [pscustomobject]@{ Status = $status; MatchedBy = $by; Path = $match.path }
    }
    if ($catalog.fallbacks -and $catalog.fallbacks.PSObject.Properties[$Identity.Maker]) {
        return [pscustomobject]@{ Status = 'Fallback'; MatchedBy = 'fallback'; Path = $catalog.fallbacks.($Identity.Maker) }
    }
    [pscustomobject]@{ Status = 'None'; MatchedBy = $null; Path = $null }
}

function Find-WinPEFallbackPack {
    <#
    .SYNOPSIS
        The folder a maker fallback uses when its own folder is missing: the maker's vendor WinPE pack on the
        stick (Drivers\_WinPE\Dell-WinPE11-A11, HP-WinPE-sp173204), newest first. A maker with no WinPE pack
        (Lenovo) gets the whole Drivers\_WinPE folder: its Intel RST/VMD and NIC drivers match those PCs too, and
        without the RST/VMD driver Windows can't boot from an SSD behind VMD. $null when there are no WinPE drivers.
        .NET calls only: in WinPE the stick may have no PowerShell drive.
    #>
    param([string]$Maker, [Parameter(Mandatory)][string]$WinPEDriverRoot)
    if (-not [IO.Directory]::Exists($WinPEDriverRoot)) { return $null }
    $packs = @([IO.Directory]::GetDirectories($WinPEDriverRoot) | Sort-Object -Descending)
    if ($Maker) {
        $own = $packs | Where-Object { [IO.Path]::GetFileName($_) -like "$Maker-WinPE*" } | Select-Object -First 1
        if ($own) { return $own }
    }
    $hasInf = @([IO.Directory]::GetFiles($WinPEDriverRoot, '*.inf', [IO.SearchOption]::AllDirectories)).Count -gt 0
    if ($hasInf) { return $WinPEDriverRoot.TrimEnd('\', '/') }
    $null
}

function Resolve-DriverPack {
    # Picks the most specific catalog entry for this PC. Returns a full path (a folder, or <folder>.wim on a stick),
    # or $null for inbox drivers only.
    # -Detailed returns the Find-DriverCatalogMatch result with FullPath added (MissingFolder when it is not there).
    param(
        [Parameter(Mandatory)]$Identity,
        [Parameter(Mandatory)][string]$CatalogPath,
        [Parameter(Mandatory)][string]$DriverRoot,
        [string]$WinPEDriverRoot,   # Drivers\_WinPE on the stick: the vendor WinPE packs, used when a maker fallback folder is missing
        [switch]$Detailed
    )
    if (-not $WinPEDriverRoot) { $WinPEDriverRoot = [IO.Path]::Combine($DriverRoot, '_WinPE') }
    $m = Find-DriverCatalogMatch -Identity $Identity -CatalogPath $CatalogPath
    switch ($m.Status) {
        'Matched'   { Write-DeployLog "Driver catalog match: $($m.Path)" }
        'InboxOnly' { Write-DeployLog "Catalog says Windows inbox drivers only for '$($Identity.Model)'" }
        'Fallback'  { Write-DeployLog "No exact driver pack for '$($Identity.Model)'; using maker fallback $($m.Path)" -Level WARN }
        'None'      { Write-DeployLog "No driver pack for $($Identity.Maker) '$($Identity.Model)'; Windows inbox drivers only" -Level WARN }
    }

    $full = $null
    if ($m.Path) {
        $full = Join-Path $DriverRoot ($m.Path -replace '[\\/]', [IO.Path]::DirectorySeparatorChar)
        # A stick carries each pack as one file, <folder>.wim (DriverPackFile.psm1); the deploy unpacks it.
        if (Test-Path -LiteralPath "$full.wim" -PathType Leaf) { $full = "$full.wim" }
        if (-not (Test-Path $full)) {
            Write-DeployLog "Driver folder missing: $full" -Level WARN
            $full = $null
            if ($m.Status -eq 'Matched') { $m.Status = 'MissingFolder' }
        }
    }
    if ($m.Status -eq 'Fallback' -and -not $full) {
        # No fallback folder: the vendor WinPE packs every stick carries (storage, network) stand in for it.
        $pe = Find-WinPEFallbackPack -Maker $Identity.Maker -WinPEDriverRoot $WinPEDriverRoot
        if ($pe) {
            $full = $pe
            $m.Path = $pe
            # The deploy only warns when DISM can't add all of these: they are made for WinPE, not for this model.
            $m | Add-Member -NotePropertyName WinPEFallback -NotePropertyValue $true -Force
            Write-DeployLog "Using the WinPE storage and network drivers instead: $pe"
        }
    }
    if (-not $Detailed) { return $full }
    $m | Add-Member -NotePropertyName FullPath -NotePropertyValue $full -PassThru
}

function Find-ContentRoot {
    # USB first: any volume labelled DEPLOY that holds an Images folder. Otherwise map the share from settings.
    # Decrypt: turns the share password the console encrypted in the settings into text (Get-ShareCredential).
    param([string]$SettingsPath, [scriptblock]$Decrypt)
    $networkStick = $null
    foreach ($vol in Get-Volume | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -eq 'DEPLOY' }) {
        $root = "$($vol.DriveLetter):\"
        # .NET, not Test-Path/Join-Path: a volume PowerShell has no drive for makes those fail in WinPE.
        if ([IO.Directory]::Exists([IO.Path]::Combine($root, 'Images'))) { Write-DeployLog "Using USB content at $root"; return $root }
        # A WinPE-only stick (built with "Content from the share"): everything comes from the share below.
        if ([IO.File]::Exists([IO.Path]::Combine($root, 'network-stick.json'))) { $networkStick = $root }
    }
    if ($networkStick) { Write-DeployLog "The USB stick at $networkStick is WinPE only: loading the templates, images, drivers and apps from the network" }

    if (-not $SettingsPath -or -not (Test-Path $SettingsPath)) { throw 'No DEPLOY volume found and no settings file to locate a network share.' }
    $settings = Get-Content -Raw $SettingsPath | ConvertFrom-Json
    if (-not $settings.share.path) { throw 'No DEPLOY volume found and no share configured.' }

    Write-DeployLog "Waiting for network to reach $($settings.share.path)"
    Invoke-Native -FilePath 'wpeutil.exe' -ArgumentList @('WaitForNetwork')
    # WaitForNetwork returns at once even with no cable (GWHZLG3, on Wi-Fi in Windows: "System error 53" 20 s later).
    $net = Wait-DeployNetwork
    Write-DeployLog "Network: $($net.Text)"
    if (-not $net.Ok) { throw ($(if ($networkStick) { 'This stick loads the images from the network. ' }) + (Get-NoNetworkMessage -Adapters $net.Adapters)) }

    $cred = Get-ShareCredential -SettingsPath $SettingsPath -Decrypt $Decrypt
    # Networks where a switch port only lets a PC through once it signs in (802.1X): WinPE signs in with the share
    # account, as Windows does, then waits for the address the normal network gives it.
    if (Test-WiredSignInEnabled $settings) {
        if (-not $cred.User -or -not $cred.Password) {
            Write-DeployLog 'Network sign-in is on in Deploy Settings, but there is no share account and password to sign in with' -Level WARN
        } elseif (Connect-WiredSignIn -Account $cred.User -Password $cred.Password -WorkDir $env:TEMP `
            -ServerNames @($settings.network.serverNames) -TrustedRootThumbprint $settings.network.trustedRootThumbprint `
            -RootCertificatePath (Join-Path (Split-Path $SettingsPath -Parent) 'wired-root.cer')) {
            $net = Wait-DeployNetwork
            Write-DeployLog "Network after sign-in: $($net.Text)"
        }
    } else {
        Write-DeployLog 'Network sign-in (802.1X) is off in Deploy Settings'
    }
    # The server's full name and IP addresses, written when the boot image was built: WinPE may not resolve the short name.
    $hostsPath = [IO.Path]::Combine((Split-Path $SettingsPath -Parent), 'share-hosts.json')
    $hosts = @(try { if ([IO.File]::Exists($hostsPath)) { $h = [IO.File]::ReadAllText($hostsPath) | ConvertFrom-Json; @($h.fqdn) + @($h.ips) } } catch { })
    # The short name with the share account's domain (borealc.on.ca\image: imager.borealc.on.ca), for a boot image built
    # where the server's full name was not known.
    if ($settings.share.path) { $hosts += @(Get-ShareDomainHost -SharePath $settings.share.path -User $cred.User) }

    try {
        $used = Connect-DeployShare -LocalName 'Z:' -SharePath $settings.share.path -OtherHosts $hosts -User $cred.User -Password $cred.Password
    } catch {
        # A switch port that only lets signed-in PCs through gives WinPE an address and then drops everything: say
        # what fixes it when the sign-in is off.
        if (-not (Test-WiredSignInEnabled $settings) -and $_.Exception.Message -match 'System error 53') {
            throw "$($_.Exception.Message) If PCs reach the share in Windows but not in WinPE, tick 'Sign in to the wired network with this account (802.1X)' in Deploy Settings and rebuild the stick."
        }
        throw
    }
    Write-DeployLog "Using network content at Z:\ ($used)"
    'Z:\'
}

function Get-ShareDomainHost {
    # The share's short server name plus the DNS domain of the share account (DOMAIN.TLD\user or user@domain.tld).
    # $null when the server is already a full name or an IP, or the account has no dotted domain.
    param([string]$SharePath, [string]$User)
    if ("$SharePath" -notmatch '^\\\\([^\\.]+)(\\|$)') { return $null }
    $server = $Matches[1]
    if ($server -match '^\d+$') { return $null }
    $domain = if ("$User" -match '^([^\\]+)\\') { $Matches[1] } elseif ("$User" -match '@([^@]+)$') { $Matches[1] } else { '' }
    if ($domain -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$') { return $null }
    "$server.$domain"
}

function Get-ShareHosts {
    <#
    .SYNOPSIS
        Build time: the share server's full DNS name and IPv4 addresses, for config\share-hosts.json in boot.wim. WinPE
        tries them when the short name in the share path does not resolve there (no DNS suffix). $null when unknown.
    #>
    param([string]$SharePath, [scriptblock]$Resolve = { param($n) [Net.Dns]::GetHostEntry($n) })
    if ("$SharePath" -notmatch '^\\\\([^\\]+)') { return $null }
    $server = $Matches[1]
    if ($server -match '^\d+(\.\d+){3}$') { return $null }
    try { $e = & $Resolve $server } catch { return $null }
    if (-not $e) { return $null }
    $ips = @($e.AddressList | Where-Object { "$($_.AddressFamily)" -eq 'InterNetwork' } | ForEach-Object { "$_" } |
        Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' } | Select-Object -Unique -First 3)
    [pscustomobject][ordered]@{ server = $server; fqdn = $(if ("$($e.HostName)" -match '\.') { "$($e.HostName)" } else { '' }); ips = @($ips) }
}

function Get-DeployNetworkState {
    # The adapters WinPE sees and their IPv4 addresses (not 169.254: no DHCP answer). .NET, since WinPE has no NetTCPIP cmdlets.
    @(foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ("$($n.NetworkInterfaceType)" -in 'Loopback', 'Tunnel') { continue }
        $ips = @($n.GetIPProperties().UnicastAddresses | Where-Object { "$($_.Address.AddressFamily)" -eq 'InterNetwork' } |
            ForEach-Object { "$($_.Address)" } | Where-Object { $_ -notlike '169.254.*' })
        [pscustomobject]@{ Name = "$($n.Description)"; Up = ("$($n.OperationalStatus)" -eq 'Up'); Ips = $ips }
    })
}

function Format-DeployNetwork($Adapters) {
    $a = @($Adapters | Where-Object { $_ })
    if (-not $a) { return 'no network adapter' }
    (@($a | ForEach-Object { "$($_.Name): $(if ($_.Ips) { $_.Ips -join ', ' } elseif ($_.Up) { 'no address' } else { 'no cable' })" })) -join '; '
}

function Wait-DeployNetwork {
    # Until an adapter has an IPv4 address (DHCP can take a while after the cable or the driver comes up), at most TimeoutSeconds.
    param([int]$TimeoutSeconds = 90, [scriptblock]$GetState = { Get-DeployNetworkState }, [scriptblock]$Sleep = { Start-Sleep -Seconds 3 })
    $start = Get-Date
    while ($true) {
        $state = @(& $GetState)
        if (@($state | Where-Object { $_.Ips }).Count) { return [pscustomobject]@{ Ok = $true; Adapters = $state; Text = (Format-DeployNetwork $state) } }
        if (((Get-Date) - $start).TotalSeconds -ge $TimeoutSeconds) { return [pscustomobject]@{ Ok = $false; Adapters = $state; Text = (Format-DeployNetwork $state) } }
        & $Sleep
    }
}

function Get-NoNetworkMessage($Adapters) {
    $a = @($Adapters | Where-Object { $_ })
    if (-not $a) { return 'WinPE found no network adapter it has a driver for. Connect a network cable to a port or dock WinPE knows (Drivers\_WinPE), then restart the PC.' }
    "WinPE has no network ($(Format-DeployNetwork $a)). WinPE has no Wi-Fi: connect a network cable or dock, then restart the PC."
}

function Get-ShareCandidates {
    # The share path, then the same share on each other name or address of its server (full name, IP addresses).
    param([Parameter(Mandatory)][string]$SharePath, [string[]]$OtherHosts)
    $out = [Collections.Generic.List[string]]::new()
    $out.Add($SharePath)
    if ($SharePath -match '^\\\\([^\\]+)(\\.*)?$') {
        $server = $Matches[1]; $rest = "$($Matches[2])"
        foreach ($h in @($OtherHosts | Where-Object { "$_".Trim() })) {
            $p = "\\$("$h".Trim())$rest"
            if ("$h".Trim() -ne $server -and -not $out.Contains($p)) { $out.Add($p) }
        }
    }
    @($out)
}

function Connect-DeployShare {
    <#
    .SYNOPSIS
        Maps the share, trying its other names and addresses (Get-ShareCandidates) and again for RetrySeconds while the
        error is a network one (53 network path not found, 64, 67, 121, 1231, 1232: the name does not resolve yet, or
        the network is still coming up). A sign-in error stops at once. Returns the path it mapped.
    #>
    param([Parameter(Mandatory)][string]$LocalName, [Parameter(Mandatory)][string]$SharePath, [string[]]$OtherHosts,
        [string]$User, [string]$Password, [int]$RetrySeconds = 60, [scriptblock]$Mount, [scriptblock]$Sleep = { Start-Sleep -Seconds 5 })
    if (-not $Mount) { $Mount = { param($Path) Mount-NetworkShare -LocalName $LocalName -RemoteName $Path -User $User -Password $Password } }
    $paths = Get-ShareCandidates -SharePath $SharePath -OtherHosts $OtherHosts
    $start = Get-Date
    $last = $null
    while ($true) {
        foreach ($p in $paths) {
            try { & $Mount $p | Out-Null; return $p }
            catch {
                $last = $_.Exception
                $code = if ($last.Data.Contains('NetUseCode')) { [int]$last.Data['NetUseCode'] }
                        elseif ("$($last.Message)" -match 'System error (\d+)') { [int]$Matches[1] } else { -1 }
                Write-DeployLog "Could not map ${p}: $($last.Message)" -Level WARN
                if ($code -notin 53, 64, 67, 121, 1231, 1232, 1222) { throw }
            }
        }
        if (((Get-Date) - $start).TotalSeconds -ge $RetrySeconds) { break }
        & $Sleep
    }
    throw "Could not reach $SharePath from WinPE ($($last.Message)). Network: $(Format-DeployNetwork (Get-DeployNetworkState)). Check that this PC's network reaches the server."
}

function Mount-NetworkShare {
    # Maps a share with net use. With a user but no password, net use prompts for it on the console.
    param(
        [Parameter(Mandatory)][string]$LocalName,
        [Parameter(Mandatory)][string]$RemoteName,
        [string]$User,
        [string]$Password
    )
    $netArgs = @('use', $LocalName, $RemoteName)
    if ($User) { $netArgs += @("/user:$User", $(if ($Password) { $Password } else { '*' })) }
    # Log the command without the password.
    Write-DeployLog "Mapping $LocalName to $RemoteName$(if ($User) { " as $User" })"
    $out = @()
    # Continue, not the caller's Stop: with Stop, Windows PowerShell 5.1 turns net use's first stderr line ("System error
    # 53 has occurred.") into an exception of its own, without NetUseCode, so Connect-DeployShare gave up at once
    # instead of retrying and trying the server's full name and IP (HP Pavilion 5CD5486G4X, 2026-12-04).
    $ErrorActionPreference = 'Continue'
    if ($User -and -not $Password) { & net.exe @netArgs }   # leave the console attached so the prompt shows
    else { $out = @(& net.exe @netArgs 2>&1) }
    if ($LASTEXITCODE -ne 0) {
        # The Windows error (System error 53 ...) in the message and in Data, for Connect-DeployShare's retries.
        $code = Get-NetUseErrorCode -Output $out
        $text = (@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1)
        $e = New-Object Exception "Could not map $RemoteName$(if ($text) { ": $text" } else { " (net use exit code $LASTEXITCODE)" })"
        $e.Data['NetUseCode'] = $code
        throw $e
    }
}

# Join account checks already made while WinPE runs (Test-JoinAccount), by domain, account and password hash.
$script:JoinChecks = @{}

function Get-NetUseErrorCode {
    # The Windows error number in net use's output: "System error 1326 has occurred." In another language, the first number.
    param([object[]]$Output = @())
    $text = (@($Output) | ForEach-Object { "$_" }) -join "`n"
    if ($text -match 'System error (\d+)') { return [int]$Matches[1] }
    if ($text -match '\b(\d{1,5})\b') { return [int]$Matches[1] }
    -1
}

function Get-JoinCheckResult {
    # What signing in with the join account returned (Test-JoinAccount). Refused only when the domain answered and
    # turned the account down; anything else (no network, DNS, NTLM blocked from WinPE) is NotChecked.
    param([int]$Code)
    $refused = @{
        1326 = 'wrong user name or password'
        1327 = 'the account may not sign in (account restriction)'
        1330 = 'its password has expired'
        1331 = 'the account is disabled'
        1793 = 'the account has expired'
        1907 = 'its password must be changed first'
        1909 = 'the account is locked out'
    }
    if ($Code -eq 0) { return [pscustomobject]@{ Result = 'Passed'; Code = 0; Reason = 'signed in' } }
    if ($refused.ContainsKey($Code)) { return [pscustomobject]@{ Result = 'Refused'; Code = $Code; Reason = $refused[$Code] } }
    $reason = if ($Code -in 53, 64, 67, 121, 1231, 1232, 1311, 1355) { 'could not reach the domain from WinPE (network or DNS)' }
              elseif ($Code -eq 1219) { 'WinPE is already connected to that server as another account' }
              elseif ($Code -eq 1937) { 'the domain does not accept NTLM sign-ins from WinPE' }
              elseif ($Code -lt 0) { 'net use gave no error number' }
              else { "net use error $Code" }
    [pscustomobject]@{ Result = 'NotChecked'; Code = $Code; Reason = $reason }
}

function Test-JoinAccount {
    <#
    .SYNOPSIS
        Signs in to the domain with the join account (net use \\<domain>\IPC$), so a wrong password shows in WinPE
        before the disk is wiped, not after the restart, when Windows tries it for 15 minutes and the PC stays out of
        the domain.
    .DESCRIPTION
        One sign-in per account and password while WinPE runs: Passed and Refused are kept, so pressing Next again
        costs no more failed logons (a domain may lock the account). NotChecked is tried again after a minute, in case
        the network came up late. Cached says the answer is a kept one. Never throws.
    #>
    param([Parameter(Mandatory)][string]$Domain, [Parameter(Mandatory)][string]$Account, [string]$Password, [string]$NetExe = 'net.exe')
    # Without a password net use would ask for one on the console and the deploy would hang.
    if (-not $Password) { return [pscustomobject]@{ Result = 'NotChecked'; Code = -1; Reason = 'the password file is empty'; Cached = $false } }
    # net use's error text on stderr must not become a terminating error before its exit code is read.
    $ErrorActionPreference = 'Continue'
    $sha = [Security.Cryptography.SHA256]::Create()
    $key = "$Domain|$Account|" + [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$Password")))
    $kept = $script:JoinChecks[$key]
    if ($kept -and ($kept.Result -ne 'NotChecked' -or ((Get-Date) - $kept.Time).TotalSeconds -lt 60)) {
        return [pscustomobject]@{ Result = $kept.Result; Code = $kept.Code; Reason = $kept.Reason; Cached = $true }
    }
    $target = '\\' + $Domain + '\IPC$'
    $code = try {
        $out = @(& $NetExe use $target $Password "/user:$Account" /persistent:no 2>&1)
        if ($LASTEXITCODE -eq 0) { & $NetExe use $target /delete /y 2>&1 | Out-Null; 0 } else { Get-NetUseErrorCode -Output $out }
    } catch { Get-NetUseErrorCode -Output @($_.Exception.Message) }
    $r = Get-JoinCheckResult -Code $code
    $script:JoinChecks[$key] = [pscustomobject]@{ Result = $r.Result; Code = $r.Code; Reason = $r.Reason; Time = Get-Date }
    [pscustomobject]@{ Result = $r.Result; Code = $r.Code; Reason = $r.Reason; Cached = $false }
}

function Get-ShareCredential {
    # The share account from deploy-settings.json. The console keeps its password encrypted in share.encryptedPassword
    # (AES-256 with the answer file key, which is in the boot image or the vault); Decrypt turns it into text.
    param([Parameter(Mandatory)][string]$SettingsPath, [scriptblock]$Decrypt)
    $settings = Get-Content -Raw $SettingsPath | ConvertFrom-Json
    $password = $null
    if ($settings.share.user) {
        if ($Decrypt -and $settings.share.PSObject.Properties['encryptedPassword'] -and $settings.share.encryptedPassword) {
            try { $password = & $Decrypt "$($settings.share.encryptedPassword)" }
            catch { Write-DeployLog "Share account password in the settings not usable: $($_.Exception.Message)" -Level WARN }
        }
    }
    [pscustomobject]@{ User = $settings.share.user; Password = $password }
}

function Get-DiskConversionCommand {
    # The command that converts a VMware disk (VMDK) to a VHD Windows can mount, with qemu-img, or $null when it is a
    # VHD or VHDX already. Other disk formats are refused.
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath,
        [string]$QemuImg
    )
    $ext = [IO.Path]::GetExtension($SourcePath).ToLowerInvariant()
    if ($ext -in '.vhd', '.vhdx') { return $null }
    if ($ext -ne '.vmdk') { throw "$(Split-Path $SourcePath -Leaf) is not a VMDK, VHD or VHDX disk: only those are captured." }
    if ($QemuImg) { return @{ FilePath = $QemuImg; ArgumentList = @('convert', '-p', '-O', 'vpc', $SourcePath, $DestinationPath) } }
    throw "Cannot convert $(Split-Path $SourcePath -Leaf) to VHD: install qemu-img (QEMU for Windows)."
}

function Get-OfflineImageState {
    # What sysprep left in an offline Windows at $Root: ImageState from Windows\Setup\State\State.ini ($null when the
    # file is missing), whether that means generalized, and the last SYSPRP error line in the sysprep Panther log.
    # IMAGE_STATE_COMPLETE means sysprep never ran or failed; IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE means it finished.
    # .NET calls, not Join-Path/Test-Path/Select-String: in WinPE a volume can have no PowerShell drive.
    param([Parameter(Mandatory)][string]$Root)
    $sep = [IO.Path]::DirectorySeparatorChar
    $state = $null
    $ini = [IO.Path]::Combine($Root, ('Windows\Setup\State\State.ini' -replace '\\', $sep))
    if ([IO.File]::Exists($ini)) {
        $m = @([IO.File]::ReadAllLines($ini) | Where-Object { $_ -match '^\s*ImageState\s*=\s*(\S+)' } | Select-Object -First 1)
        $state = if ($m -and $m[0] -match '^\s*ImageState\s*=\s*(\S+)') { $Matches[1] } else { '' }
    }
    $lastError = $null
    $errLog = [IO.Path]::Combine($Root, ('Windows\System32\Sysprep\Panther\setuperr.log' -replace '\\', $sep))
    if ([IO.File]::Exists($errLog)) {
        $lastError = [IO.File]::ReadAllLines($errLog) | Where-Object { $_ -match '\bSYSPRP\b' } | Select-Object -Last 1 | ForEach-Object { $_.Trim() }
    }
    [pscustomobject]@{
        Root        = $Root
        ImageState  = $state
        Generalized = ($null -eq $state) -or ($state -eq 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE')
        LastError   = $lastError
    }
}

#region Erase a retired PC

function Get-EraseScript {
    # diskpart: clean all writes zeros over every sector of the disk (partitions, data, old BitLocker volumes).
    param([Parameter(Mandatory)][int]$DiskNumber)
    "select disk $DiskNumber`r`nonline disk noerr`r`nattributes disk clear readonly noerr`r`nclean all`r`n"
}

function Invoke-DiskErase {
    <#
    .SYNOPSIS
        WinPE's Erase this PC (Patrick, 2026-11-30: before a PC is given away or recycled): every internal disk in
        -Disks, one after the other, with diskpart clean all. -OnProgress { param($Index, $Disk, $Elapsed) } every
        few seconds; -Runner { param($ScriptPath) } runs diskpart and returns its exit code (tests pass a stand-in).
        Returns one row per disk: Number, Model, Serial, SizeGB, Bus, Started, Finished, Result ('Erased' or the error).
    #>
    param(
        [Parameter(Mandatory)][object[]]$Disks,
        [scriptblock]$OnProgress,
        [scriptblock]$Runner = {
            param($ScriptPath)
            $out = [IO.Path]::Combine($env:TEMP, 'erase-diskpart.txt')
            $proc = Start-Process -FilePath 'diskpart.exe' -ArgumentList @('/s', "`"$ScriptPath`"") -RedirectStandardOutput $out -PassThru -WindowStyle Hidden
            while (-not $proc.WaitForExit(5000)) { Send-EraseProgress }
            if ([IO.File]::Exists($out)) { foreach ($l in [IO.File]::ReadAllLines($out)) { if ($l.Trim()) { Write-DeployLog "  $($l.Trim())" } } }
            $proc.ExitCode
        }
    )
    $rows = @()
    $i = 0
    foreach ($d in $Disks) {
        $started = Get-Date
        $script:EraseState = @{ OnProgress = $OnProgress; Index = $i; Disk = $d; Started = $started }
        Send-EraseProgress
        $dpFile = [IO.Path]::Combine($env:TEMP, "erase-disk$($d.Number).txt")
        [IO.File]::WriteAllText($dpFile, (Get-EraseScript -DiskNumber $d.Number))
        Write-DeployLog ("Erasing disk {0}: {1}, serial {2}, {3:N0} GB ({4}) with diskpart clean all" -f $d.Number, "$($d.FriendlyName)".Trim(), "$($d.SerialNumber)".Trim(), ($d.Size / 1GB), $d.BusType)
        $result = 'Erased'
        try {
            $code = & $Runner $dpFile
            if ($code -ne 0) { $result = "diskpart exited with code $code" }
        } catch { $result = $_.Exception.Message }
        $finished = Get-Date
        Write-DeployLog "Disk $($d.Number): $result in $([int]($finished - $started).TotalMinutes) min" -Level $(if ($result -eq 'Erased') { 'INFO' } else { 'ERROR' })
        $rows += [pscustomobject]@{
            Number = $d.Number; Model = "$($d.FriendlyName)".Trim(); Serial = "$($d.SerialNumber)".Trim(); SizeGB = [Math]::Round($d.Size / 1GB)
            Bus = "$($d.BusType)"; Started = $started; Finished = $finished; Result = $result
        }
        $i++
    }
    $script:EraseState = $null
    $rows
}

function Send-EraseProgress {
    # Invoke-DiskErase's -OnProgress for the disk being erased now (called while diskpart runs).
    $st = $script:EraseState
    if ($st -and $st.OnProgress) { try { & $st.OnProgress $st.Index $st.Disk ((Get-Date) - $st.Started) } catch { } }
}

function New-EraseReport {
    # The erase report kept as proof (Logs\Erase on the share or stick): the PC, each disk, the method and the result.
    param([Parameter(Mandatory)]$Hardware, [Parameter(Mandatory)][object[]]$Results, [string]$ToolVersion)
    $ok = -not @($Results | Where-Object Result -ne 'Erased')
    $lines = @(
        'Erase report',
        '',
        "Result:     $(if ($ok) { 'ERASED: every disk below was overwritten with zeros' } else { 'NOT COMPLETE: see the disks below' })",
        "Computer:   $($Hardware.Maker) $($Hardware.Model)",
        "Serial:     $($Hardware.Serial)",
        "Method:     diskpart clean all (every sector of each internal disk written with zeros), from WinPE",
        "Tool:       imaging tool $ToolVersion",
        ''
    )
    foreach ($r in $Results) {
        $lines += "Disk $($r.Number): $($r.Model), serial $($r.Serial), $($r.SizeGB) GB, $($r.Bus)"
        $lines += "  Started $($r.Started.ToString('yyyy-MM-dd HH:mm:ss')), finished $($r.Finished.ToString('yyyy-MM-dd HH:mm:ss')): $($r.Result)"
    }
    [pscustomobject]@{ Ok = $ok; Text = ($lines -join "`r`n") }
}

#endregion

Export-ModuleMember -Function New-ImagingWorkDirectory, Get-WinPEDriverPlan, New-WinPEDriverStaging, Get-WinPEDriverResults, Get-WinPEBuildKey, Get-WinPEBuildCacheDir, Find-WinPEBuildCache, Save-WinPEBuildCache, Get-WinPEPackCopyPlan, Format-ConsoleText, Set-DeployConsole, Test-WinPE, Set-DeployConsoleWindow, Get-NativeProgress, Get-NativeLogLines, Read-SharedText, Get-AddDriverArgs, Get-WinPEDriverInfs, Import-WinPEDrivers, Format-WinPEDriverReport, Write-WinPEDriverReport, Get-DevicesWithoutDriver, Set-DeployLogPath, Write-DeployLog, Invoke-Native, Invoke-NativeWithProgress, ConvertTo-MakerName, Get-HardwareIdentity, Test-UefiBoot, New-DiskpartScript, Find-DriverCatalogMatch, Find-WinPEFallbackPack, Resolve-DriverPack,
    Find-ContentRoot, Mount-NetworkShare, Get-DeployNetworkState, Format-DeployNetwork, Wait-DeployNetwork, Get-NoNetworkMessage, Get-ShareCandidates, Connect-DeployShare, Get-ShareHosts, Get-ShareDomainHost, Get-NetUseErrorCode, Get-JoinCheckResult, Test-JoinAccount, Get-ShareCredential, Get-DiskConversionCommand, Get-OfflineImageState,
    Select-WindowsBootEntry, Get-WindowsBootNextArgs, Set-WindowsBootNext, New-DeployedMarker, Find-UnstartedDeployment,
    Get-EraseScript, Invoke-DiskErase, New-EraseReport, Get-DeployHardwareCheck, Get-ImageAppliedSize, Test-ImageFile
