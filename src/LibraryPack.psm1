# What application packs (AppPack.psm1) and library tasks (TaskPack.psm1) have in common: a folder with a JSON file
# under Applications\ or Tasks\, ready-made templates in config\, "only for these makers / models", and running a
# program with a timeout, success codes and a log of its output. Written once here so both behave the same.
# Copied next to AppPack.psm1 and TaskPack.psm1 wherever those go (WinPE, C:\Temp at first boot, the logon tasks).
# PowerShell 5.1 compatible; nothing Windows-only runs at import.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

function Move-PackDirectory([string]$Source, [string]$Destination) {
    for ($attempt = 1; ; $attempt++) {
        try { [IO.Directory]::Move($Source, $Destination); return }
        catch [IO.IOException], [UnauthorizedAccessException] {
            if ($attempt -ge 8 -or [IO.Directory]::Exists($Destination)) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Read-PackJson {
    # <Root>\<Name>\<File> as an object. Throws when it is not there: "Application 'X' has no app.json in ...".
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$File,
          [Parameter(Mandatory)][string]$Noun)
    $json = Join-Path (Join-Path $Root $Name) $File
    if (-not (Test-Path $json)) { throw "$Noun '$Name' has no $File in $Root\$Name." }
    Get-Content -Raw $json | ConvertFrom-Json
}

function Save-PackFolder {
    <#
    .SYNOPSIS
        Writes <Root>\<Name>: copies -Source (a file, or a folder's contents), runs -Fill on the folder, checks it with
        -Problems, then writes -JsonText to -File before publishing the staged folder. Without
        -Overwrite an existing folder is an error. -Problems { param($Folder) } returns the errors ($Folder empty
        before anything is copied); -Fill { param($Folder) } writes extra files (a task's script).
    #>
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Noun,           # 'application', 'task'
        [Parameter(Mandatory)][string]$File,           # 'app.json', 'task.json'
        [Parameter(Mandatory)][string]$JsonText,
        [string]$Source,
        [string]$SourceNoun = 'File',                  # what -Source is, for "Installer not found"
        [scriptblock]$Problems = { param($Folder) },
        [scriptblock]$Fill,
        [switch]$Overwrite
    )
    if ($Name -in '.', '..', '.pack-work' -or $Name -like '.pack-*-*' -or $Name -match '[\\/:]' -or [IO.Path]::GetFileName($Name) -ne $Name) { throw "Invalid pack name: $Name" }
    $rootPath = [IO.Path]::GetFullPath($Root)
    $dest = Join-Path $rootPath $Name
    $article = if ($Noun -match '^[aeiou]') { 'An' } else { 'A' }
    if ((Test-Path $dest) -and -not $Overwrite) { throw "$article $Noun named $Name already exists." }
    if ($Source -and -not (Test-Path $Source)) { throw "$SourceNoun not found: $Source" }
    $errors = @(& $Problems $null)
    if ($errors) { throw ($errors -join "`n") }

    $work = Join-Path $rootPath '.pack-work'
    [void][IO.Directory]::CreateDirectory($work)
    $leasePath = Join-Path $work "$Name.lock"
    $lease = [IO.File]::Open($leasePath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $stage = Join-Path $rootPath ('.pack-stage-' + [guid]::NewGuid().ToString('N'))
    $backup = Join-Path $rootPath ".pack-backup-$Name"
    $published = $false
    try {
        if ([IO.Directory]::Exists($backup) -and -not [IO.Directory]::Exists($dest)) { Move-PackDirectory $backup $dest }
        $exists = [IO.Directory]::Exists($dest)
        if ($exists -and -not $Overwrite) { throw "$article $Noun named $Name already exists." }
        if ([IO.Directory]::Exists($backup)) { [IO.Directory]::Delete($backup, $true) }
        if ($exists -and -not ($Source -or $Fill)) {
            $errors = @(& $Problems $dest)
            if ($errors) { throw ($errors -join "`n") }
            Save-AtomicTextFile -Path (Join-Path $dest $File) -Text $JsonText
            return $dest
        }
        [void][IO.Directory]::CreateDirectory($stage)
        if ($exists) {
            Get-ChildItem -LiteralPath $dest -Force -ErrorAction Stop | Copy-Item -Destination $stage -Recurse -Force -ErrorAction Stop
        }
        if ($Source) {
            if (Test-Path -LiteralPath $Source -PathType Container) {
                Get-ChildItem -LiteralPath $Source -Force -ErrorAction Stop | Copy-Item -Destination $stage -Recurse -Force -ErrorAction Stop
            } else { Copy-Item -LiteralPath $Source -Destination $stage -Force -ErrorAction Stop }
        }
        if ($Fill) { & $Fill $stage }
        $errors = @(& $Problems $stage)
        if ($errors) { throw ($errors -join "`n") }
        [IO.File]::WriteAllText((Join-Path $stage $File), $JsonText, [Text.UTF8Encoding]::new($true))
        if ($exists) { Move-PackDirectory $dest $backup }
        try { Move-PackDirectory $stage $dest; $published = $true }
        catch {
            if ($exists) {
                try { Move-PackDirectory $backup $dest }
                catch { throw "Could not restore '$dest'. The previous pack is in '$backup'. $($_.Exception.Message)" }
            }
            throw
        }
    } finally {
        if ([IO.Directory]::Exists($stage)) { try { [IO.Directory]::Delete($stage, $true) } catch { } }
        if ($published -and [IO.Directory]::Exists($backup)) { try { [IO.Directory]::Delete($backup, $true) } catch { } }
        $lease.Dispose()
    }
    $dest
}

function Get-PackDirectories {
    param([Parameter(Mandatory)][string]$Root)
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root)
    $directory = [IO.DirectoryInfo]::new($path)
    if (-not $directory.Exists) { return }
    $directory.GetDirectories() | Where-Object { $_.Name -ne '.pack-work' -and $_.Name -notlike '.pack-stage-*' -and $_.Name -notlike '.pack-backup-*' } | Sort-Object Name
}

function Get-PackNames {
    # The <Root>\<name> folders that hold <File> (app.json, task.json), by name. .NET calls: the root may be a share
    # or a WinPE volume with no PowerShell drive.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$File)
    @(Get-PackDirectories -Root $Root | Where-Object { [IO.File]::Exists([IO.Path]::Combine($_.FullName, $File)) } | ForEach-Object Name)
}

function Get-PackTemplates {
    # config\<File> (app-templates.json, task-templates.json): its templates list, or nothing when the file is missing.
    param([Parameter(Mandatory)][string]$File, [string]$Path)
    if (-not $Path) { $Path = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'config') $File }
    if (-not (Test-Path $Path)) { return @() }
    @((Get-Content -Raw $Path | ConvertFrom-Json).templates)
}

function Test-PackRequirement {
    # $true when an application or task is for this PC. Makers and models are wildcards, compared with
    # Get-HardwareIdentity's Maker and Model (or Lenovo machine type).
    param([Parameter(Mandatory)]$Definition, [Parameter(Mandatory)]$Identity)
    $r = $Definition.requirements
    $makerOk = -not @($r.makers).Count -or @($r.makers | Where-Object { $Identity.Maker -like $_ }).Count
    $modelOk = -not @($r.models).Count -or @($r.models | Where-Object { $Identity.Model -like $_ -or ($Identity.MachineType -and $Identity.MachineType -like $_) }).Count
    [bool]($makerOk -and $modelOk)
}

function Set-SystemAwake {
    # Tells Windows the system is in use: resets the sleep timer once (like a key press, the screen may still turn
    # off), or with -Continuous keeps the PC from sleeping until this process ends. Called every few seconds while an
    # installer or task runs, and once at the start of first boot. Does nothing where the call is not available.
    param([switch]$Continuous)
    if (-not $script:awakeReady) {
        $script:awakeReady = $true
        if (-not ('ImagingTool.PowerState' -as [type])) {
            try { Add-Type -Namespace ImagingTool -Name PowerState -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);' -ErrorAction Stop } catch { }
        }
    }
    if (-not ('ImagingTool.PowerState' -as [type])) { return }
    # ES_SYSTEM_REQUIRED, plus ES_CONTINUOUS to keep it.
    $flags = if ($Continuous) { [uint32]2147483649 } else { [uint32]1 }
    try { [void][ImagingTool.PowerState]::SetThreadExecutionState($flags) } catch { }
}

function Get-ProcessTreeActivity {
    # A process and everything it started: Work = CPU time + bytes read, written and other I/O (network too), which
    # stays the same while nothing happens; HasWindow = one of them shows a window (a question or an error box).
    param([Parameter(Mandatory)][int]$Id)
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, KernelModeTime, UserModeTime, ReadTransferCount, WriteTransferCount, OtherTransferCount -ErrorAction Stop)
    $tree = @{ $Id = $true }
    do {
        $added = $false
        foreach ($x in $all) { if (-not $tree.ContainsKey([int]$x.ProcessId) -and $tree.ContainsKey([int]$x.ParentProcessId)) { $tree[[int]$x.ProcessId] = $true; $added = $true } }
    } while ($added)
    [uint64]$work = 0; $window = $false
    foreach ($x in $all) {
        if (-not $tree.ContainsKey([int]$x.ProcessId)) { continue }
        $work += [uint64]$x.KernelModeTime + [uint64]$x.UserModeTime + [uint64]$x.ReadTransferCount + [uint64]$x.WriteTransferCount + [uint64]$x.OtherTransferCount
        if (-not $window) { $window = try { [Diagnostics.Process]::GetProcessById([int]$x.ProcessId).MainWindowHandle -ne [IntPtr]::Zero } catch { $false } }
    }
    [pscustomobject]@{ Work = $work; HasWindow = $window }
}

function Invoke-PackProcess {
    <#
    .SYNOPSIS
        Runs a program with a timeout, its output and errors going to $LogPath (UTF-8, after a line with the command).
        Returns @{ TimedOut; Stuck; ExitCode; LastLine } (LastLine: the last line it printed, for the message;
        Stuck: stopped early by -IdleSeconds).
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [Parameter(Mandatory)][int]$TimeoutMinutes,
        [Parameter(Mandatory)][string]$LogPath,
        [scriptblock]$Log = { param($m) Write-Host $m },
        # Stops it early when it shows a window and does nothing (no CPU, no disk or network) for this long: a "silent"
        # installer stuck on a question or an error box waits for a click nobody gives. 0 = only the timeout.
        [int]$IdleSeconds = 0,
        # Tests pass their own; the default is Get-ProcessTreeActivity.
        [scriptblock]$Activity = { param($Id) Get-ProcessTreeActivity -Id $Id }
    )
    & $Log "  > $FilePath $Arguments"
    New-Item -ItemType Directory -Path (Split-Path $LogPath -Parent) -Force | Out-Null
    # Console programs (powershell.exe, cmd.exe) write redirected output in the OEM code page, so read it that way
    # or accented letters in the log come out wrong. Both streams are read while it runs so neither pipe fills.
    $oem = try { [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) } catch { [Console]::OutputEncoding }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = "$Arguments"
    if ($WorkingDirectory -and [IO.Directory]::Exists($WorkingDirectory)) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $oem
    $psi.StandardErrorEncoding = $oem
    $p = [Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    # The deadline is wall-clock time, checked every few seconds, and the PC is kept awake meanwhile: a laptop at the
    # logon screen goes to sleep during first boot, and a plain WaitForExit(30 min) does not count the time asleep
    # (Office "still running after 30 minutes" was logged 2 hours later on a Latitude 5521, 2026-11-23).
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $timedOut = $false; $stuck = $false
    $lastWork = ''; $idleSince = Get-Date
    while (-not $p.WaitForExit(5000)) {
        Set-SystemAwake
        if ((Get-Date) -ge $deadline) { $timedOut = $true; break }
        if ($IdleSeconds -gt 0) {
            $a = try { & $Activity $p.Id } catch { $null }
            $work = if ($a) { "$($a.Work)" } else { '' }
            if (-not $a -or -not $a.HasWindow -or $work -ne $lastWork) { $idleSince = Get-Date }
            $lastWork = $work
            if (((Get-Date) - $idleSince).TotalSeconds -ge $IdleSeconds) { $timedOut = $true; $stuck = $true; break }
        }
    }
    if ($timedOut) { try { & taskkill.exe /PID $p.Id /T /F | Out-Null } catch { } }
    else { $p.WaitForExit() }
    # The pipes close once the program (and anything it started) has ended; don't hang on one that stays open.
    $null = [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), 15000)

    $lines = @("{0:yyyy-MM-dd HH:mm:ss} {1} {2}" -f (Get-Date), $FilePath, $Arguments)
    foreach ($t in $stdout, $stderr) {
        if ($t.IsCompleted -and -not $t.IsFaulted -and $t.Result) { $lines += @($t.Result -split "\r?\n" | Where-Object { $_ -ne '' }) }
    }
    Add-Content -Path $LogPath -Value $lines -Encoding UTF8
    $last = @($lines | Select-Object -Skip 1 | Where-Object { "$_".Trim() } | Select-Object -Last 1)
    [pscustomobject]@{
        TimedOut = $timedOut
        Stuck    = $stuck
        ExitCode = if ($timedOut) { $null } else { $p.ExitCode }
        LastLine = if ($last) { "$($last[0])".Trim() } else { '' }
    }
}

Export-ModuleMember -Function Get-PackDirectories, Get-PackNames, Read-PackJson, Save-PackFolder, Get-PackTemplates, Test-PackRequirement, Invoke-PackProcess, Get-ProcessTreeActivity, Set-SystemAwake
