# Shared helpers for capture and deploy: the log, native tools and the WinPE console window. The rest is in its parts,
# DeployCommon.<topic>.ps1 next to it (drivers, WinPE build, boot, disks, network). Runs in WinPE (PowerShell 5.1,
# WinPE-PowerShell component).

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'Format.psm1')     # Format-ByteSize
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

function Clear-StaleImageMounts {
    <#
    .SYNOPSIS
        Frees what an earlier build or update left mounted when it was stopped (PC turned off, window closed): DISM
        then refuses to mount again or the old job folder can't be deleted. Discards mounts under -WorkRoot that DISM
        reports broken (Invalid or NeedsRemount), then runs dism /Cleanup-Mountpoints. A healthy mount, which another
        job may be using, is left alone. Never throws; returns what it did as lines for the log.
    #>
    param([Parameter(Mandatory)][string]$WorkRoot,
        [scriptblock]$GetMounted = { Get-WindowsImage -Mounted -ErrorAction Stop },
        [scriptblock]$Discard = { param($Path) Dismount-WindowsImage -Path $Path -Discard -ErrorAction Stop | Out-Null },
        [scriptblock]$Cleanup = { & dism.exe /Cleanup-Mountpoints /English | Out-Null; $LASTEXITCODE })
    $root = [IO.Path]::GetFullPath($WorkRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $lines = [Collections.Generic.List[string]]::new()
    try { $mounted = @(& $GetMounted) } catch { $mounted = @(); $lines.Add("Mounted images not listed: $($_.Exception.Message)") }
    foreach ($m in $mounted) {
        $path = "$($m.Path)"
        if ("$($m.MountStatus)" -notin 'Invalid', 'NeedsRemount') { continue }
        if (-not ([IO.Path]::GetFullPath($path).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar).StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try { & $Discard $path; $lines.Add("Discarded a mount left by an earlier job: $path") }
        catch { $lines.Add("Could not discard the earlier mount $($path): $($_.Exception.Message)") }
    }
    try { $code = & $Cleanup; if ($code -and $code -ne 0) { $lines.Add("dism /Cleanup-Mountpoints exited with code $code") } }
    catch { $lines.Add("dism /Cleanup-Mountpoints failed: $($_.Exception.Message)") }
    $lines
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
        startnet.cmd then opens can be seen. Does nothing outside WinPE.
    #>
    param([switch]$Show)
    if (-not (Test-WinPE)) { return $false }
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
    if ($New) { Set-Content -LiteralPath $Path -Value $null }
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

foreach ($part in 'Drivers', 'WinPE', 'Boot', 'Disk', 'Network') { . ([IO.Path]::Combine($PSScriptRoot, "DeployCommon.$part.ps1")) }

Export-ModuleMember -Function New-ImagingWorkDirectory, Get-InfHardwareIds, Copy-MatchingDrivers, Get-PCDeviceIds, Test-InfForOtherHardware, Remove-OtherHardwareInfs, Clear-StaleImageMounts, Get-WinPEDriverPlan, New-WinPEDriverStaging, Get-WinPEDriverResults, Get-WinPEBuildKey, Get-WinPEBuildCacheDir, Find-WinPEBuildCache, Save-WinPEBuildCache, Get-WinPEPackCopyPlan, Format-ConsoleText, Set-DeployConsole, Test-WinPE, Set-DeployConsoleWindow, Get-NativeProgress, Get-NativeLogLines, Read-SharedText, Get-AddDriverArgs, Get-WinPEDriverInfs, Import-WinPEDrivers, Format-WinPEDriverReport, Write-WinPEDriverReport, Get-DevicesWithoutDriver, Set-DeployLogPath, Write-DeployLog, Invoke-Native, Invoke-NativeWithProgress, ConvertTo-MakerName, Get-HardwareIdentity, Test-UefiBoot, New-DiskpartScript, Find-DriverCatalogMatch, Find-WinPEFallbackPack, Resolve-DriverPack,
    Find-ContentRoot, Restore-ContentShare, Get-NetworkStickRoot, Mount-NetworkShare, Get-DeployNetworkState, Format-DeployNetwork, Wait-DeployNetwork, Get-NoNetworkMessage, Get-ShareCandidates, Connect-DeployShare, Get-ShareHosts, Get-ShareDomainHost, Get-NetUseErrorCode, ConvertTo-NetUsePassword, Get-JoinCheckResult, Test-JoinAccount, Get-ShareCredential, Get-SiteCopyFolders, Test-AddressInSubnet, Select-ContentSite, Connect-SiteShare, Get-ContentFingerprint, Get-NearestCopy, Get-DiskConversionCommand, Get-OfflineImageState, New-RecoveryLetterScript, Get-FreeDriveLetter,
    Select-WindowsBootEntry, Get-WindowsBootNextArgs, Set-WindowsBootNext,
    Get-EraseScript, Invoke-DiskErase, New-EraseReport, Get-DeployHardwareCheck, Get-ImageAppliedSize, Test-ImageFile
