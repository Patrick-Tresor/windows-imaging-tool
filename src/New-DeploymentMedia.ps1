<#
.SYNOPSIS
    Builds the WinPE boot image with the deploy tool inside, then a USB stick, or the network boot image: boot.wim
    in a folder (what the Computers tab starts on PCs; it loads everything from the share).
.DESCRIPTION
    Run as admin on a workstation with the Windows ADK and the WinPE add-on installed.
    UEFI only: deploys need UEFI, so the stick carries no legacy BIOS boot code.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare
    Copies every answer file, the images they deploy, drivers, applications and config to the stick.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare -AnswerFiles Staff-W11
    Copies only the Staff-W11 answer file and the image it names (not every image in the content root).
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare -DriverPacks 'Dell\Latitude 5440|Dell\_Generic WinPE-Storage-Net'
    Puts only those two driver packs on the stick instead of the whole Drivers folder.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare -WinPEPasswordFile C:\Temp\pe.txt
    WinPE asks for the password in that file before it does anything. The answer file key goes into boot.wim
    encrypted with it. Without a WinPE password the answer files still carry their passwords encrypted, and the key
    that decrypts them is in boot.wim, so the deploy needs no typing either way.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare -UpdateOnly
    Updates a stick built earlier without erasing it: new WinPE, and only the content files that changed.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentFromShare -SettingsPath \\server\Deploy\config\deploy-settings.json -WinPEPasswordFile C:\Temp\pe.txt
    A WinPE-only stick: no images, drivers or apps on it. At deploy WinPE maps the share in the settings and shows
    every answer file there, like the network boot image. Needs a network cable at deploy; quick to build anywhere.
.EXAMPLE
    .\New-DeploymentMedia.ps1 -Target Wim -OutputPath D:\DeployShare\Boot -SettingsPath D:\DeployShare\config\deploy-settings.json
    Writes boot.wim and boot.json to the folder (the console's Computers tab starts boot.wim on PCs over the network).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Usb', 'Wim')][string]$Target,
    [string]$WorkDir = 'C:\WinPE_Build', # parent for isolated build jobs
    [int]$UsbDiskNumber = -1,
    [string]$ContentSource,          # content root to copy to the USB's DEPLOY partition (answer files, their images, drivers, apps, config)
    [string[]]$AnswerFiles,          # with -ContentSource: only these answer files and the images they name; default all
    [string[]]$DriverPacks,          # with -ContentSource: only these driver packs (catalog paths, e.g. 'Dell\Latitude 5440'); default all
    [switch]$NoDriverPacks,          # with -ContentSource: no driver packs at all (PCs get Windows inbox drivers)
    [string]$OutputPath = (Get-Location).Path,
    [switch]$NoWinPECache,           # add the WinPE components and drivers again instead of reusing the last build's boot.wim
    [string]$SettingsPath,           # deploy-settings.json to bake in; defaults to the repo copy
    [string]$WinPEPasswordFile,      # file holding the WinPE password (read, then deleted when it is in %TEMP%): WinPE asks for it at start
    [switch]$UpdateOnly,             # with -Target Usb: update a stick this tool built (WINPE + DEPLOY) without erasing it
    [switch]$ContentFromShare,       # with -Target Usb: WinPE only on the stick; at deploy it loads everything from the share in the settings
    [string]$ProgressFile,           # JSON file the console's Build progress window reads: each step, its percent and time
    [string]$LogPath,                # transcript of the build (the Progress window's What happened button)
    [switch]$Force,                  # skip the USB erase prompt (the console confirms before calling)
    [string]$UsbDiskFingerprint,
    [string]$UsbDiskUniqueId,         # device ID selected by the console, or read at the start of a command-line build
    [switch]$VerifyContent           # verify unchanged candidates by checksum on an offline USB update
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $PSScriptRoot 'BuildSteps.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'MediaContent.psm1') -Force
$buildMode = Get-MediaBuildMode -Target $Target -Options $PSBoundParameters
$mediaJob = @{ Path = $null; Mount = $null }

function Close-MediaBuild {
    if ($mediaJob.Mount) {
        try {
            Dismount-WindowsImage -Path $mediaJob.Mount -Discard -ErrorAction Stop | Out-Null
            $mediaJob.Mount = $null
        } catch {
            Write-Warning "WinPE is still mounted at $($mediaJob.Mount). The job directory was kept for recovery."
        }
    }
    if ($mediaJob.Path -and -not $mediaJob.Mount) {
        Remove-Item -LiteralPath $mediaJob.Path -Recurse -Force -ErrorAction SilentlyContinue
        $mediaJob.Path = $null
    }
}

if ($LogPath) {
    New-Item -ItemType Directory -Path (Split-Path $LogPath -Parent) -Force -ErrorAction SilentlyContinue | Out-Null
    try { Start-Transcript -Path $LogPath -Append | Out-Null } catch { Write-Warning "No build log: $($_.Exception.Message)"; $LogPath = $null }
}
# The steps the progress window lists, in the order they run. Only the parameters decide them, so the list is
# there before anything can fail.
$appDownloads = $buildMode -eq 'OfflineUsb'
$steps = @(, @('check', 'Checking the ADK and the content'))
if ($appDownloads) { $steps += , @('apps', 'Downloading online applications') }
$packDrivers = $buildMode -eq 'OfflineUsb'
if ($packDrivers) { $steps += , @('packdrivers', 'Packing each driver pack into one file') }
$steps += , @('copype', 'Copying WinPE files')
$steps += , @('pedrivers', 'Getting the WinPE driver packs')
$steps += @(
    , @('mount', 'Mounting boot.wim')
    , @('components', 'Adding WinPE components')
    , @('drivers', 'Adding drivers to WinPE')
)
if (-not $NoWinPECache) { $steps += , @('cache', 'Saving WinPE for the next build') }
$steps += @(
    , @('configure', 'Configuring WinPE')
    , @('unmount', 'Unmounting boot.wim')
)
switch ($Target) {
    'Usb' {
        $steps += , @('stick', $(if ($UpdateOnly) { 'Checking what changed on the stick' } else { 'Partitioning the USB stick' }))
        if ($ContentSource) { $steps += , @('content', $(if ($UpdateOnly) { 'Copying changed images and content' } else { 'Copying images and content' })) }
        $steps += , @('bootfiles', 'Writing WinPE to the stick')
        if (-not $ContentFromShare) { $steps += , @('packs', 'Copying WinPE driver packs to the stick') }
    }
    'Wim' { $steps += , @('wim', 'Writing boot.wim') }
}
$title = switch ($Target) {
    'Usb' { if ($UpdateOnly) { "Updating USB stick (disk $UsbDiskNumber)" } else { "Creating USB stick (disk $UsbDiskNumber)" } }
    'Wim' { 'Creating the network boot image' }
}
Start-BuildProgress -Path $ProgressFile -Title $title -Steps $steps -LogPath $LogPath
# Any error from here on: the progress window shows the step that failed and one line, this window and the log the rest.
trap {
    Stop-BuildProgress -Message $_.Exception.Message
    Close-MediaBuild
    if ($LogPath) { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red; try { Stop-Transcript | Out-Null } catch { } }
    break
}
Start-BuildStep 'check'
Import-Module (Join-Path $PSScriptRoot 'AdkCheck.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'UsbDisk.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'MediaCopy.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Format.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DeployStatus.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DriverPackFile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Console\DriverPacks.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'DeployCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DeployWizard.psm1') -Function New-WinPEWallpaper -Force
Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SecretVault.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'AppPack.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ToolVersion.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ImagingAgent.psm1') -Force
# ConvertFrom-SecretBytes (the WinPE password file). Other modules import it too, but only for themselves.
Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')

# The version of the tool this build puts on the media: shown in the WinPE wizard, written in every Deploy.log, and
# read back by the console to say a stick is older than the console.
$toolVersion = Get-ToolVersion
$versionRecord = ConvertTo-ToolVersionRecord -Version $toolVersion -Target $Target
Write-Host "Imaging tool version $($toolVersion.Text)"

# Check the ADK first: without it nothing below can work, and copype's own errors are cryptic.
$adkStatus = Get-AdkStatus
if (-not $adkStatus.Ready) { throw ("Can't build media on this PC yet:`n - " + ($adkStatus.Problems -join "`n - ")) }
Write-Host $adkStatus.Summary
foreach ($w in $adkStatus.Warnings) { Write-Warning $w }
$adk = $adkStatus.Root
$peRoot = "$adk\Windows Preinstallation Environment"

if (-not $SettingsPath) { $SettingsPath = "$repo\config\deploy-settings.json" }
# The console passes the names as one comma-separated argument (powershell.exe -File doesn't take arrays).
$AnswerFiles = @($AnswerFiles | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
# Pack folders can contain commas, so the console joins them with | (not allowed in Windows file names).
$DriverPacks = @($DriverPacks | ForEach-Object { $_ -split '\|' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
# The WinPE password: read now, and the console's temporary file removed, so it is not left on disk.
$winPEPassword = $null
if ($WinPEPasswordFile) {
    if (-not (Test-Path -LiteralPath $WinPEPasswordFile)) { throw "WinPE password file not found: $WinPEPasswordFile" }
    $winPEPassword = (ConvertFrom-SecretBytes ([IO.File]::ReadAllBytes($WinPEPasswordFile))).Trim()
    $tempFull = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
    if ([IO.Path]::GetFullPath($WinPEPasswordFile).StartsWith($tempFull, [StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $WinPEPasswordFile -Force }
    if ($winPEPassword.Length -lt 8) { throw 'The WinPE password needs at least 8 characters.' }
}
$stickShare = $null
if ($buildMode -eq 'ShareUsb') {
    # WinPE only: the deploy maps the share, so the settings must name one, and nothing else goes on the stick.
    $stickShare = "$((Get-Content -Raw $SettingsPath | ConvertFrom-Json).share.path)".Trim()
    if (-not $stickShare) { throw "No network share in $SettingsPath`: a WinPE-only stick loads everything from it. Set it on the Deploy Settings tab." }
    Write-Host "WinPE-only stick: at deploy it loads the templates, images, drivers and apps from $stickShare"
}
$packArgs = @{}
if ($NoDriverPacks) { $packArgs.DriverPacks = @() } elseif ($DriverPacks) { $packArgs.DriverPacks = $DriverPacks }
$content = $null
if ($buildMode -eq 'OfflineUsb') {
    # The templates' old folder name (AnswerFiles, before 2026-12-13) becomes Templates here too, so the stick gets
    # Templates. Not moved (a file open elsewhere): the stick gets AnswerFiles, which WinPE also reads.
    try { [void](Move-LegacyTemplateFolder -Root $ContentSource) } catch { Write-Warning "Could not rename $ContentSource\AnswerFiles to Templates: $($_.Exception.Message)" }
    # Check the content before the build and before the stick is erased: a stick without its template and
    # image boots, then fails on the PC ("Cannot find path D:\Templates").
    $content = Get-MediaContent -ContentRoot $ContentSource -AnswerFiles $AnswerFiles @packArgs
    if ($content.Problems) { throw ("The USB stick would not deploy:`n - " + ($content.Problems -join "`n - ")) }
    foreach ($a in $content.AnswerFiles) { Write-Host "Template $($a.Name): image $($a.Image)$(if ($a.Version) { " version $($a.Version)" })" }
    foreach ($n in $content.Notes) { Write-Warning $n }
}
$copyPlan = $null
if ($content) {
    # Every file to copy and the total, for the progress bar and to check the stick is big enough before it is erased.
    $copyPlan = Get-MediaCopyPlan -ContentRoot $ContentSource -Folders $content.Folders -Files $content.Files -Exclude $content.Exclude
    Write-Host ('Content to copy: {0} files, {1}' -f $copyPlan.FileCount, (Format-ByteSize $copyPlan.TotalBytes))
    $scanErrors = @($copyPlan.ScanErrors | Where-Object { $_ })
    if ($scanErrors.Count) {
        # Those files are not copied, and an update deletes nothing from the stick this time (Get-MediaUpdatePlan).
        # A warning, not a stop: one locked file must not block the stick. The templates' images were checked above.
        Write-Warning ('{0} folder(s) or file(s) in the content root could not be read and are not on the stick. An update deletes nothing this time.' -f $scanErrors.Count)
        foreach ($e in @($scanErrors | Select-Object -First 10)) { Write-Warning "  $e" }
    }
}
if ($Target -eq 'Usb') {
    # Keep the selected device's identity through the long build, even if Windows reuses the disk number.
    if ($UsbDiskNumber -lt 0) { throw 'Pass -UsbDiskNumber (see Get-Disk).' }
    $disk = Get-UsbTargetDisk -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
    $UsbDiskUniqueId = "$($disk.UniqueId)".Trim()
    $UsbDiskFingerprint = Get-UsbDiskFingerprint $disk
    if ($UpdateOnly) { $null = Get-UsbStickVolumes -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint }
}

Complete-BuildStep 'check' -Detail $(if ($copyPlan) { '{0} files, {1} to copy' -f $copyPlan.FileCount, (Format-ByteSize $copyPlan.TotalBytes) } else { '' })

if ($appDownloads -and $copyPlan) {
    # Applications that download at first boot (Find an app online, or Download from in the application builder): download them here
    # once, so an offline stick installs them without internet. Cached for the next build; a failure only warns.
    Start-BuildStep 'apps'
    $appCache = [IO.Path]::Combine($(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $env:TEMP }), 'ImagingConsole', 'AppDownloads')
    $onApp = { param($name, $i, $count) Set-BuildStepProgress 'apps' -Percent ([int](100 * ($i - 1) / [Math]::Max(1, $count))) -Detail $name }
    $dl = Get-MediaAppDownloads -Plan $copyPlan -CacheRoot $appCache -OnApp $onApp
    $copyPlan = Add-MediaCopyItems -Plan $copyPlan -Items $dl.Items
    foreach ($f in $dl.Failed) { Write-Warning "$f was not downloaded onto the stick: the PC downloads it at first boot, so it needs internet." }
    $appDetail = if (-not $dl.Items -and -not $dl.Failed) { 'No online applications' }
                 else { '{0} on the stick{1}' -f @($dl.Items).Count, $(if ($dl.Failed) { ", not downloaded: $($dl.Failed -join ', ')" }) }
    Complete-BuildStep 'apps' -Detail $appDetail
} elseif ($appDownloads) { Start-BuildStep 'apps'; Complete-BuildStep 'apps' -Detail 'No content to copy' }

if ($packDrivers) {
    # Each driver pack goes on the stick as one .wim: a stick writes thousands of small driver files at a few MB/s,
    # one big file many times faster. Packed once and cached on this PC; the deploy unpacks the PC's pack only.
    Start-BuildStep 'packdrivers'
    $packFolders = @(if ($copyPlan) { Get-DriverPackFolders -Plan $copyPlan -CatalogPath (Join-Path $ContentSource 'config\driver-catalog.json') -DriverRoots $content.DriverRoots })
    if ($packFolders) {
        $packCache = [IO.Path]::Combine($(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $env:TEMP }), 'ImagingConsole', 'DriverPackFiles')
        $onPackFolder = {
            param($folder, $i, $count, $reused)
            Set-BuildStepProgress 'packdrivers' -Percent ([int](100 * ($i - 1) / [Math]::Max(1, $count))) -Detail $(if ($reused) { "$folder (packed before)" } else { $folder })
            Write-Host $(if ($reused) { "Driver pack ${folder}: packed before, reusing it" } else { "Packing driver pack $folder..." })
        }
        $copyPlan = ConvertTo-PackedDriverPlan -Plan $copyPlan -ContentRoot $ContentSource -Folders $packFolders -CacheRoot $packCache -OnPack $onPackFolder
        foreach ($f in @($copyPlan.Failed)) { Write-Warning "Driver pack $($f.Folder) goes on the stick as plain files (slower to copy): $($f.Reason)" }
        Remove-OldDriverPackFiles -CacheRoot $packCache -InUse @($copyPlan.Items | ForEach-Object { $_.Source } | Where-Object { $_ -like "$packCache*" })
        $files = 0; $before = [int64]0; $after = [int64]0
        foreach ($p in @($copyPlan.Packed)) { $files += $p.Files; $before += $p.Bytes; $after += $p.PackedBytes }
        $packDetail = '{0} pack(s): {1} files, {2}, now {3}' -f @($copyPlan.Packed).Count, $files, (Format-ByteSize $before), (Format-ByteSize $after)
        Write-Host "Driver packs: $packDetail"
        Write-Host ('Content to copy now: {0} files, {1}' -f $copyPlan.FileCount, (Format-ByteSize $copyPlan.TotalBytes))
        Complete-BuildStep 'packdrivers' -Detail $packDetail
    } else { Complete-BuildStep 'packdrivers' -State skipped -Detail 'No driver packs on this stick' }
}

# copype and MakeWinPEMedia expect the ADK environment variables that DandISetEnv.bat sets.
Start-BuildStep 'copype'
$envBat = "$adk\Deployment Tools\DandISetEnv.bat"
cmd /c "`"$envBat`" && set" | ForEach-Object { if ($_ -match '^(.*?)=(.*)$') { Set-Item "env:$($Matches[1])" $Matches[2] } }

# A build stopped half way (PC off, window closed) leaves boot.wim mounted and DISM refuses the next mount.
foreach ($line in @(Clear-StaleImageMounts -WorkRoot $WorkDir)) { Write-Host $line -ForegroundColor DarkGray }
$mediaJob.Path = New-ImagingWorkDirectory -Root $WorkDir -Kind build
$WorkDir = Join-Path $mediaJob.Path 'pe'
& cmd /c "copype amd64 `"$WorkDir`""
if ($LASTEXITCODE -ne 0) { throw 'copype failed' }
Complete-BuildStep 'copype'

$mount = Join-Path $WorkDir 'mount'
$bootWim = Join-Path $WorkDir 'media\sources\boot.wim'

# Storage and network drivers for WinPE itself. Without the Intel RST/VMD driver, WinPE sees no SSD on PCs that
# ship with VMD on (Dell 11th gen and later, and others), and the deploy stops with "No internal disk found".
# Each vendor's WinPE pack (Dell: Intel RST/VMD, NICs; HP: its business PCs' storage and NICs) is downloaded once
# into the cache; a build without internet carries on without it. Lenovo publishes no single WinPE pack, but the
# Intel storage drivers in Dell's pack match the controller, so they cover Lenovo PCs with VMD too.
$peSources = @(); $peProblem = $null; $vendorPacks = @()
Start-BuildStep 'pedrivers'
foreach ($vendor in 'Dell', 'HP') {
    Set-BuildStepProgress 'pedrivers' -Detail "$vendor (downloaded once, then taken from the cache)"
    try {
        $pack = if ($vendor -eq 'HP') { Save-HpWinPEDriverPack } else { Save-WinPEDriverPack }
        $vendorPacks += $pack
        $peSources += [pscustomobject]@{ Path = $pack.Path; Name = $pack.Source }
    } catch {
        $msg = "$vendor WinPE driver pack not added: $($_.Exception.Message)"
        $peProblem = (@($peProblem, $msg) | Where-Object { $_ }) -join ' '
        Write-Warning $msg
    }
}
Complete-BuildStep 'pedrivers' -Detail $(if ($peProblem) { 'Some packs missing (What happened lists them)' } else { (@($vendorPacks | ForEach-Object Source) -join ', ') })
# Other NIC/storage drivers WinPE itself needs: put them in Drivers\_WinPE.
if ($ContentSource -and (Test-Path -LiteralPath "$ContentSource\Drivers\_WinPE")) { $peSources += [pscustomobject]@{ Path = "$ContentSource\Drivers\_WinPE"; Name = 'Drivers\_WinPE' } }
# x64 drivers only (Dell's pack also has x86), each driver once.
$pePlan = @(Get-WinPEDriverPlan -Sources $peSources)

# Adding the components and a few hundred drivers to boot.wim takes minutes. The result
# is kept in the cache and reused while the ADK, the components and every driver .inf stay the same.
$peKey = Get-WinPEBuildKey -BaseWim $bootWim -Components (Get-WinPEComponentNames) -DriverPlan $pePlan
$peCached = if ($NoWinPECache) { $null } else { Find-WinPEBuildCache -Key $peKey }
if (-not $NoWinPECache -and -not $peCached) {
    # Says why the drivers go in again: a new driver pack version, another ADK, or the first build.
    $cacheDir = Get-WinPEBuildCacheDir
    $saved = @(if ([IO.Directory]::Exists($cacheDir)) { [IO.Directory]::GetDirectories($cacheDir) | ForEach-Object { [IO.Path]::GetFileName($_) } })
    Write-Host ("No saved WinPE build matches this one (key {0}; saved: {1}). A driver pack, the ADK or the components changed, so the components and drivers go in again; this build is saved for the next one." -f $peKey, $(if ($saved) { $saved -join ', ' } else { 'none' })) -ForegroundColor DarkGray
    foreach ($peSrc in $pePlan) { Write-Host "  WinPE driver source: $($peSrc.Name) ($($peSrc.Path)), $(@($peSrc.Infs).Count) .inf" -ForegroundColor DarkGray }
}
$peReport = @()
Start-BuildStep 'mount'
if ($peCached) {
    Copy-Item -LiteralPath $peCached.Wim -Destination $bootWim -Force
    $peReport = @($peCached.Sources)
    Write-Host ("WinPE components and drivers reused from the build of {0} (same ADK and drivers): {1} driver(s) in." -f $peCached.Built, (@($peReport | ForEach-Object { [int]$_.added }) | Measure-Object -Sum).Sum) -ForegroundColor Green
}

Mount-WindowsImage -ImagePath $bootWim -Index 1 -Path $mount | Out-Null
$mediaJob.Mount = $mount
Complete-BuildStep 'mount'
try {
    if ($peCached) {
        $reused = "From the build of $($peCached.Built)"
        Complete-BuildStep 'components' -State reused -Detail $reused
        Complete-BuildStep 'drivers' -State reused -Detail $reused
        Complete-BuildStep 'cache' -State skipped -Detail 'Same ADK and drivers as last time'
    } else {
        # PowerShell, WMI, and storage cmdlets inside WinPE. Order matters: dependencies first.
        $ocs = "$peRoot\amd64\WinPE_OCs"
        Write-Host 'Adding the WinPE components (PowerShell, WMI, storage)...'
        Start-BuildStep 'components'
        $ocNames = @(Get-WinPEComponentNames)
        for ($n = 0; $n -lt $ocNames.Count; $n++) {
            $oc = $ocNames[$n]
            Set-BuildStepProgress 'components' -Percent (100 * $n / $ocNames.Count) -Detail $oc
            Add-WindowsPackage -Path $mount -PackagePath "$ocs\$oc.cab" | Out-Null
            $lang = "$ocs\en-us\$($oc)_en-us.cab"
            if (Test-Path -LiteralPath $lang) { Add-WindowsPackage -Path $mount -PackagePath $lang | Out-Null }
        }
        Complete-BuildStep 'components' -Detail "$($ocNames.Count) components"
        Start-BuildStep 'drivers'
        # All the drivers in one DISM run over one staging folder: one servicing session instead of one per
        # driver (that took about 10 seconds a driver, 45 minutes for Dell's and HP's packs).
        $infTotal = (@($pePlan | ForEach-Object { @($_.Infs | Where-Object { -not $_.Duplicate }).Count }) | Measure-Object -Sum).Sum
        $infSame = (@($pePlan | ForEach-Object { @($_.Infs | Where-Object Duplicate).Count }) | Measure-Object -Sum).Sum
        $infAdded = 0
        if ($infTotal) {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            Set-BuildStepProgress 'drivers' -Percent 0 -Detail "Gathering $infTotal driver(s)"
            $staging = Join-Path $WorkDir 'pedrivers'
            $staged = @(New-WinPEDriverStaging -Plan $pePlan -Destination $staging)
            Write-Host ('Adding {0} WinPE driver(s) from {1} in one DISM run{2}...' -f $staged.Count, (@($pePlan | ForEach-Object Name) -join ', '), $(if ($infSame) { " ($infSame already in another pack)" } else { '' }))
            $dism = Join-Path $env:SystemRoot 'System32\dism.exe'
            $dismArgs = Get-AddDriverArgs -ImageRoot $mount -DriverPath $staging
            $dismCode = Invoke-NativeWithProgress -FilePath $dism -ArgumentList @($dismArgs + '/English') -NoThrow -OnProgress {
                param($percent, $info, $text)
                $last = [regex]::Matches($text, '(?m)- ([^\r\n]*?\.inf)\b')
                $name = if ($last.Count) { Split-Path $last[$last.Count - 1].Groups[1].Value -Leaf } else { '' }
                if ($info -and $info.Total) {
                    Set-BuildStepProgress 'drivers' -Percent $percent -Detail ('{0} of {1}: {2}' -f ($info.Done + 1), $info.Total, $name)
                } else { Set-BuildStepProgress 'drivers' -Detail 'DISM is reading the drivers' }
            } -OnLog {
                param($line)
                if ($line -notmatch 'successfully installed') { Write-Host "  $line" }
            }
            $installed = $null
            try { $installed = @(Get-WindowsDriver -Path $mount -ErrorAction Stop | ForEach-Object { Split-Path "$($_.OriginalFileName)" -Leaf }) }
            catch { Write-Warning "Could not list the drivers in boot.wim ($($_.Exception.Message)); using DISM's exit code $dismCode instead." }
            $peReport = @(if ($null -ne $installed) { Get-WinPEDriverResults -Plan $pePlan -Staged $staged -InstalledNames $installed }
                          else { Get-WinPEDriverResults -Plan $pePlan -Staged $staged -ExitCode $dismCode })
            Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
            foreach ($r in $peReport) {
                $infAdded += $r.added
                if (@($r.failed).Count) { Write-Warning "$(@($r.failed).Count) WinPE driver(s) from $($r.name) could not be added: $((@($r.failed) | Select-Object -Unique) -join ', '). DISM's log: $env:SystemRoot\Logs\DISM\dism.log" }
            }
            Write-Host ('Done: {0} of {1} WinPE driver(s) added in {2:m\:ss}.' -f $infAdded, $staged.Count, $clock.Elapsed)
        } else {
            $peReport = @(Get-WinPEDriverResults -Plan $pePlan -Staged @())
        }
        Complete-BuildStep 'drivers' -Detail $(if ($pePlan) { "$infAdded driver(s) added" } else { 'No WinPE drivers' })
        # A DISM run that added nothing (it failed as a whole) must not be cached: the next builds would reuse a
        # WinPE without its storage and network drivers while the key stays the same.
        $peCacheThis = -not $NoWinPECache -and -not ($infTotal -and $infAdded -eq 0)
        if ($infTotal -and $infAdded -eq 0) { Write-Warning "No WinPE driver could be added (DISM exit code $dismCode). This WinPE is not saved for the next build. DISM's log: $env:SystemRoot\Logs\DISM\dism.log" }
        if ($peCacheThis) {
            # Save now, before the scripts and settings of this build go in, and keep that boot.wim for the next build.
            Write-Host 'Saving WinPE with its components and drivers for the next build...'
            Start-BuildStep 'cache'
            Dismount-WindowsImage -Path $mount -Save | Out-Null
            try { $null = Save-WinPEBuildCache -Key $peKey -WimPath $bootWim -Sources $peReport }
            catch { Write-Warning "WinPE build not cached (the next build adds the drivers again): $($_.Exception.Message)" }
            Mount-WindowsImage -ImagePath $bootWim -Index 1 -Path $mount | Out-Null
            Complete-BuildStep 'cache'
        } elseif (-not $NoWinPECache) {
            Complete-BuildStep 'cache' -State skipped -Detail 'Not saved: no WinPE driver was added'
        }
    }
    Start-BuildStep 'configure'
    # WinPE's own time zone is Pacific. A PC's clock holds its local time, so in Toronto WinPE was 3 hours ahead: wrong
    # times in Deploy.log and on the Dashboard, and reimage jobs from the Computers tab looked expired. WinPE gets this
    # PC's time zone (the deploy PCs are normally in the same place).
    $tz = try { (Get-TimeZone).Id } catch { $null }
    if ($tz) {
        & dism.exe /English /Image:$mount "/Set-TimeZone:$tz" | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "WinPE time zone: $tz" -ForegroundColor DarkGray }
        else { Write-Warning "Could not set the WinPE time zone to $tz (DISM exit $LASTEXITCODE): WinPE keeps Pacific time, so its log times can be off." }
    }
    $vmdAdded = @($peReport | ForEach-Object { $_.vmd } | Where-Object { $_ }).Count -gt 0
    if ($vmdAdded) { Write-Host "WinPE has the Intel RST/VMD storage driver ($((@($peReport | ForEach-Object { $_.vmd } | Where-Object { $_ }) | Select-Object -Unique) -join ', '))." -ForegroundColor Green }
    else { Write-Warning 'WinPE has no Intel RST/VMD storage driver: PCs with VMD on (many 11th gen and later laptops) will show no internal disk.' }

    $deployDir = Join-Path $mount 'Deploy'
    New-Item -ItemType Directory -Path "$deployDir\config" -Force | Out-Null
    Copy-Item "$repo\src\*.ps1", "$repo\src\*.psm1" $deployDir
    # The logo shown in the WinPE wizard and progress window.
    Copy-Item -LiteralPath "$repo\src\Assets" "$deployDir\Assets" -Recurse -Force
    # WinPE's desktop background, seen while it starts: the logo on the deploy windows' dark graphite instead of plain blue.
    # winpe.jpg belongs to TrustedInstaller, so Administrators (by SID: the group has another name on a French PC)
    # take it first. A failure keeps the plain blue.
    try {
        $wallpaper = Join-Path $mount 'Windows\System32\winpe.jpg'
        $newWallpaper = New-WinPEWallpaper -Path (Join-Path $WorkDir 'winpe.jpg') -LogoPath "$repo\src\Assets\logo.png"
        if (Test-Path -LiteralPath $wallpaper) {
            & takeown.exe /f $wallpaper /a 2>&1 | Out-Null
            & icacls.exe $wallpaper /grant '*S-1-5-32-544:F' 2>&1 | Out-Null
        }
        Copy-Item -LiteralPath $newWallpaper -Destination $wallpaper -Force
    } catch { Write-Warning "WinPE keeps its plain blue background: $($_.Exception.Message)" }
    Copy-Item -LiteralPath $SettingsPath "$deployDir\config\deploy-settings.json"
    Import-Module (Join-Path $PSScriptRoot 'NetworkSignIn.psm1')
    $stagedSettings = Get-Content -Raw -LiteralPath "$deployDir\config\deploy-settings.json" | ConvertFrom-Json
    $versionRecord['winpeSettingsChangedAt'] = "$($stagedSettings.winpeChangedAt)"
    if (Test-WiredSignInEnabled $stagedSettings) {
        $trust = Get-WiredSignInTrust -ServerNames @($stagedSettings.network.serverNames) -TrustedRootThumbprint $stagedSettings.network.trustedRootThumbprint
        $wiredRoot = Join-Path (Split-Path $SettingsPath -Parent) 'wired-root.cer'
        if (-not $trust) {
            Write-Host '802.1X: no RADIUS server names in Deploy Settings, WinPE signs in without checking the server'
        } else {
            # Always staged when the server is checked: WinPE's root store does not have the network's CA.
            $rootBytes = Resolve-WiredRootCertificate -Thumbprint $trust.TrustedRootThumbprint -Path $wiredRoot
            [IO.File]::WriteAllBytes("$deployDir\config\wired-root.cer", $rootBytes)
            Write-Host "802.1X: RADIUS root CA $($trust.TrustedRootThumbprint) added to WinPE$(if (-not (Test-Path -LiteralPath $wiredRoot -PathType Leaf)) { " (from this PC's Trusted Root certificates)" })"
        }
    }
    # The share server's full name and addresses: WinPE tries them when the short name does not resolve there.
    try {
        $shareHosts = Get-ShareHosts -SharePath "$($stagedSettings.share.path)"
        if ($shareHosts) {
            Save-JsonFile -Path "$deployDir\config\share-hosts.json" -InputObject $shareHosts
            Write-Host "WinPE can also reach the share as: $(@(@($shareHosts.fqdn) + $shareHosts.ips | Where-Object { $_ }) -join ', ')"
        }
    } catch { Write-Warning "Could not look up the share server's other names: $($_.Exception.Message)" }
    Save-JsonFile -Path "$deployDir\config\tool-version.json" -InputObject $versionRecord
    # The content root that holds config\secrets: its answer file key decrypts the passwords in the answer files.
    $secretRoot = if ($ContentSource) { $ContentSource } else { Split-Path (Split-Path $SettingsPath -Parent) -Parent }
    $answerKey = Get-AnswerKey -ContentRoot $secretRoot
    # The share's own key too, when its templates were saved by a console that used the share as its content root:
    # Offline media never needs the separate key for network templates.
    $shareKey = if ($ContentFromShare -or $Target -eq 'Wim') { Get-ShareAnswerKey -SharePath "$($stagedSettings.share.path)" } else { '' }
    if ($shareKey -eq $answerKey) { $shareKey = '' }
    $useShare = $ContentFromShare -or ($Target -eq 'Wim' -and $stagedSettings.share.path)
    if ($useShare -or (Test-WiredSignInEnabled $stagedSettings)) {
        $issues = @(Get-DeployShareProblems -Settings $stagedSettings)
        if ($issues) { throw $issues[0] }
        if ($stagedSettings.share.user) {
            $encrypted = "$($stagedSettings.share.encryptedPassword)"
            $key = Select-AnswerKey -Value $encrypted -Keys @($answerKey, $shareKey)
            try { $valid = $key -and [bool](Unprotect-AnswerPassword -Value $encrypted -Key $key) }
            catch { $valid = $false }
            if (-not $valid) { throw 'This boot image cannot read the share password. Save it again in Deploy Settings.' }
        }
    }
    $templateRoot = if ($useShare) { "$($stagedSettings.share.path)" } else { $secretRoot }
    $templateNames = if ($useShare) { @() } else { @($AnswerFiles) }
    $keyShare = if ($useShare) { $templateRoot } else { '' }
    $issues = @(Get-TemplatePasswordProblems -ContentRoot $secretRoot -Folder (Get-TemplateFolder -Root $templateRoot) -Names $templateNames -SharePath $keyShare)
    # Templates copied onto the stick must open by themselves. Every template on the share is checked for a WinPE-only
    # stick or the network boot image: one old template there only warns (WinPE asks for its passwords), it never
    # blocks the build.
    if ($issues -and $useShare) { foreach ($i in $issues) { Write-Warning "$i Then deploy again; no rebuild needed." } }
    elseif ($issues) { throw ($issues -join [Environment]::NewLine) }
    # The console's public key: the agent on each PC this WinPE deploys takes only the jobs signed with the console's
    # private key (config\secrets\agent-key.xml, made here the first time; it never goes on a stick).
    try {
        $agentKey = Get-AgentPublicKey -ContentRoot $secretRoot -Create
        [IO.File]::WriteAllText("$deployDir\config\agent-public-key.xml", $agentKey, [Text.Encoding]::ASCII)
        Write-Host "Agent key $(Get-AgentKeyId $agentKey) is in boot.wim: the PCs it deploys take reimage jobs from this console." -ForegroundColor Green
    } catch { Write-Warning "No agent key in boot.wim, so the PCs it deploys take no jobs from the console: $($_.Exception.Message)" }
    $locked = [bool]$winPEPassword
    if ($locked) {
        # The answer file key, encrypted with the WinPE password, inside boot.wim. WinPE asks for it at start; the key
        # then decrypts the passwords in the answer files and the share password in the settings.
        $secrets = @{}
        if ($answerKey) { $secrets['config\secrets\answer-key.txt'] = $answerKey }
        if ($shareKey) { $secrets['config\secrets\answer-key-share.txt'] = $shareKey }
        New-SecretVault -Password $winPEPassword -Secrets $secrets | ConvertTo-Json | Set-Content -LiteralPath "$deployDir\config\vault.json" -Encoding ascii
        Write-Host "WinPE password set: WinPE asks for it at start. $(if ($answerKey) { 'The template key is' } else { 'Nothing is' }) inside boot.wim, encrypted with it." -ForegroundColor Green
        $winPEPassword = $null
        # cmd /c instead of WinPE's default cmd /k: Ctrl+C at the password prompt ends the shell, and WinPE restarts
        # instead of leaving a command prompt behind the lock.
        "[LaunchApps]`r`n%SYSTEMROOT%\System32\cmd.exe, /c %SYSTEMROOT%\System32\startnet.cmd`r`n" |
            Set-Content -LiteralPath "$mount\Windows\System32\winpeshl.ini" -Encoding ascii
    } elseif ($answerKey) {
        # No WinPE password: the key goes into boot.wim as it is, so the passwords in the answer files decrypt
        # without anyone typing. The answer files on the DEPLOY partition alone give nothing away, but someone with
        # the whole stick can take the key out of boot.wim.
        [IO.File]::WriteAllText("$deployDir\config\answer-key.txt", $answerKey, [Text.Encoding]::ASCII)
        Write-Host "Template key $(Get-AnswerKeyId $answerKey) is in boot.wim: the passwords encrypted in the templates are used without typing." -ForegroundColor Green
    }
    if ($shareKey -and -not $locked) {
        [IO.File]::WriteAllText("$deployDir\config\answer-key-share.txt", $shareKey, [Text.Encoding]::ASCII)
        Write-Host "The share's template key $(Get-AnswerKeyId $shareKey) is in boot.wim too: the share's templates saved with it open without typing." -ForegroundColor Green
    }
    if (-not $answerKey -and -not $locked -and $Target -eq 'Usb' -and $ContentSource) {
        Write-Warning 'No template key in config\secrets: no template has an encrypted password, so the deploy wizard asks for the passwords on its Passwords page.'
    }
    $answerKey = $null; $shareKey = $null
    # What WinPE drivers went in, so Deploy-Image can log it: "no internal disk" is then easy to explain.
    Save-JsonFile -Path "$deployDir\config\winpe-drivers.json" -Depth 4 -InputObject ([ordered]@{
        built = (Get-Date).ToString('yyyy-MM-dd HH:mm'); sources = @($peReport); vmd = $vmdAdded; problem = $peProblem })
    Copy-Item -LiteralPath "$repo\winpe\startnet.cmd" "$mount\Windows\System32\startnet.cmd" -Force
    if ($Target -eq 'Usb') {
        Test-MediaBootFiles -MediaDir (Join-Path $WorkDir 'media')
        Save-JsonFile -Path "$deployDir\config\tool-version.json" -InputObject $versionRecord
    }
    Complete-BuildStep 'configure' -Detail $(if ($vmdAdded) { 'Intel RST/VMD storage driver in' } else { 'No Intel RST/VMD storage driver (What happened says why)' })
}
catch {
    Close-MediaBuild
    throw
}
$bakedShare = if ($buildMode -eq 'Network') { "$($stagedSettings.share.path)" }
Start-BuildStep 'unmount' -Detail 'Saving the changes to boot.wim'
Dismount-WindowsImage -Path $mount -Save | Out-Null
$mediaJob.Mount = $null
Complete-BuildStep 'unmount'

switch ($Target) {
    'Wim' {
        $outWim = Join-Path $OutputPath 'boot.wim'
        Start-BuildStep 'wim' -Detail $outWim
        $bootRecord = [ordered]@{ built = (Get-Date).ToString('yyyy-MM-dd HH:mm'); share = $bakedShare; toolVersion = $toolVersion.Text
            winpeSettingsChangedAt = $versionRecord.winpeSettingsChangedAt }
        Publish-NetworkBootMedia -WimPath $bootWim -Destination $OutputPath -BootRecord $bootRecord -VersionRecord $versionRecord
        Complete-BuildStep 'wim'
        Write-Host "boot.wim written to $OutputPath."
    }
    'Usb' {
        function Disable-ShortNames([string]$Letter) {
            # No 8.3 short names on DEPLOY: NTFS makes one for every new file, an extra write per driver file on a
            # slow stick. Nothing here uses them. A failure only costs that speed.
            try { & fsutil.exe 8dot3name set "${Letter}:" 1 2>&1 | Out-Null } catch { Write-Verbose "fsutil 8dot3name: $_" }
        }
        $disk = Get-UsbTargetDisk -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
        $update = $null
        $payload = $copyPlan
        $onCopy = {
            param($p)
            Set-BuildStepProgress 'content' -Percent $p.Percent -Detail ('{0} of {1}, {2}/s, about {3} left' -f
                (Format-ByteSize $p.BytesDone), (Format-ByteSize $p.TotalBytes), (Format-ByteSize ([int64]$p.BytesPerSecond)), (Format-Duration $p.SecondsLeft))
        }
        # Measure the final boot tree, including the serviced boot.wim. Vendor
        # packs are a separate copy step and must fit before any content is changed.
        $bootBytes = [int64]0
        foreach ($file in Get-ChildItem -LiteralPath "$WorkDir\media" -Force -Recurse -File -ErrorAction Stop) { $bootBytes += $file.Length }
        if ($ContentFromShare) { $vendorPacks = @() }
        $packPlans = @(foreach ($pack in $vendorPacks) { Get-WinPEPackCopyPlan -PackPath $pack.Path })
        if (@($packPlans | ForEach-Object { $_.ScanErrors } | Where-Object { $_ }).Count) {
            throw 'A WinPE driver pack could not be read. The stick was not changed.'
        }
        $inputs = @($ContentSource, $WorkDir, $PSScriptRoot, $SettingsPath, $secretRoot, $stickShare) + @($vendorPacks | ForEach-Object { $_.Path })
        $stageUpdate = $false
        if ($UpdateOnly) {
            # Plan the differential copy before changing the stick.
            Start-BuildStep 'stick'
            $sticks = Get-UsbStickVolumes -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
            $bootLetter = $sticks.Boot.Letter
            $dataLetter = $sticks.Data.Letter
            Assert-UsbStickVolumes -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint -Volumes $sticks
            $stickDetail = ''
            if ($copyPlan) {
                $update = Get-MediaUpdatePlan -Plan $copyPlan -Destination "${dataLetter}:\" -VerifyChecksum:$VerifyContent
                $payload = $update.Copy
                $stickDetail = '{0} file(s) to copy, {1} unchanged, {2} to delete' -f $payload.FileCount, $update.Unchanged, @($update.Stale).Count
                if ($update.DeletionSkipped) {
                    $stickDetail = '{0} file(s) to copy, {1} unchanged, nothing deleted (content root not fully readable)' -f $payload.FileCount, $update.Unchanged
                    Write-Warning $update.DeletionSkipped
                }
                Write-Host "Update: $stickDetail"
            }
            $packUpdates = @(foreach ($plan in $packPlans) {
                Get-MediaUpdatePlan -Plan $plan -Destination ("{0}:\" -f $dataLetter) -VerifyChecksum:$VerifyContent
            })
            $space = Get-UsbCopySpace -BootBytes $bootBytes -BootCapacity $sticks.Boot.SizeBytes -DataCapacity $sticks.Data.FreeBytes -Plans (@($update) + $packUpdates) -UpdateOnly
            $packPlans = @($packUpdates | ForEach-Object { $_.Copy })
            $stageUpdate = $space.StageFiles
            if (-not $stageUpdate -and $space.StagingBytes) {
                Write-Warning ('DEPLOY has {0} free, too little to keep the old files until the new ones are copied ({1}). Files are overwritten in place: if the update stops, run Update the stick again before using the stick.' -f
                    (Format-ByteSize $sticks.Data.FreeBytes), (Format-ByteSize $space.StagingBytes))
            }
            Complete-BuildStep 'stick' -Detail $stickDetail
        } else {
            # Reserve the 2 GB WINPE partition and space for NTFS metadata.
            $room = [int64]$disk.Size - 2GB - [int64]($disk.Size * 0.02)
            $null = Get-UsbCopySpace -BootBytes $bootBytes -BootCapacity 2GB -DataCapacity $room -Plans (@($copyPlan) + $packPlans)
            if (-not $Force -and (Read-Host "ERASE disk $UsbDiskNumber ($($disk.FriendlyName))? Type YES") -ne 'YES') {
                Stop-BuildProgress -Message 'Cancelled: the stick was not erased.'
                Close-MediaBuild
                if ($LogPath) { try { Stop-Transcript | Out-Null } catch { } }
                return
            }
            Write-Host "Erasing and partitioning USB disk $UsbDiskNumber..."
            Start-BuildStep 'stick' -Detail "$($disk.FriendlyName): WINPE (FAT32) and DEPLOY (NTFS)"
            Assert-UsbInputPaths -DiskNumber $UsbDiskNumber -Paths $inputs
            Reset-UsbDisk -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
            $disk = Get-UsbTargetDisk -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
            $boot = New-Partition -InputObject $disk -Size 2GB -IsActive -AssignDriveLetter
            Format-Volume -Partition $boot -FileSystem FAT32 -NewFileSystemLabel 'WINPE' -Confirm:$false | Out-Null
            $data = New-Partition -InputObject $disk -UseMaximumSize -AssignDriveLetter
            Format-Volume -Partition $data -FileSystem NTFS -NewFileSystemLabel 'DEPLOY' -Confirm:$false | Out-Null

            $sticks = Get-UsbStickVolumes -DiskNumber $UsbDiskNumber -ExpectedUniqueId $UsbDiskUniqueId -ExpectedFingerprint $UsbDiskFingerprint
            $bootLetter = $sticks.Boot.Letter
            $dataLetter = $sticks.Data.Letter
            Complete-BuildStep 'stick' -Detail "WINPE on ${bootLetter}:, DEPLOY on ${dataLetter}:"
        }

        $binding = @{ DiskNumber = $UsbDiskNumber; ExpectedUniqueId = $UsbDiskUniqueId; ExpectedFingerprint = $UsbDiskFingerprint; Volumes = $sticks }
        Assert-UsbStickVolumes @binding
        $destination = "${dataLetter}:\"
        if ($UpdateOnly) {
            Assert-UsbInputPaths -DiskNumber $UsbDiskNumber -Paths $inputs
            Assert-UsbStickVolumes @binding
            # An interrupted refresh must not advertise the previous successful build.
            $oldVersion = Join-Path $destination 'tool-version.json'
            if (Test-Path -LiteralPath $oldVersion) { Remove-Item -LiteralPath $oldVersion -Force -ErrorAction Stop }
        }
        # WinPE must never deploy a mixture of old and new content after a failed copy.
        $incomplete = Join-Path $destination 'media-build.incomplete'
        Set-Content -LiteralPath $incomplete -Value 'Run the USB build again.' -Encoding ASCII -ErrorAction Stop
        if (-not $UpdateOnly -or $update) { Disable-ShortNames $dataLetter }
        # An Images folder identifies offline media to Find-ContentRoot.
        if (-not $ContentFromShare -and (-not $UpdateOnly -or $payload)) {
            New-Item -ItemType Directory -Path (Join-Path $destination 'Images') -Force | Out-Null
        }
        if ($payload) {
            Start-BuildStep 'content'
            Assert-UsbStickVolumes @binding
            $copied = Copy-MediaContent -Plan $payload -Destination $destination -OnProgress $onCopy -StageFiles:$stageUpdate
            $copyDetail = '{0} files, {1}, in {2}' -f $copied.FileCount, (Format-ByteSize $copied.Bytes), (Format-Duration $copied.Seconds)
            Write-Host "Copied $copyDetail"
            Complete-BuildStep 'content' -Detail $copyDetail
        }
        Start-BuildStep 'bootfiles' -Detail "${bootLetter}:"
        $bootCopyMode = if ($UpdateOnly) { '/MIR' } else { '/E' }
        Assert-UsbStickVolumes @binding
        robocopy "$WorkDir\media" "${bootLetter}:\" $bootCopyMode /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "Writing the WinPE boot files on ${bootLetter}: failed (robocopy exit code $LASTEXITCODE)." }
        Complete-BuildStep 'bootfiles'
        # Remove old content after its replacements and the boot files have been written.
        Assert-UsbStickVolumes @binding
        if ($update) { Remove-StaleMediaFiles -UpdatePlan $update -Destination $destination }
        if ($ContentFromShare -and $UpdateOnly) {
            $freed = Clear-StickContent -Destination $destination
            if ($freed) { Write-Host "Deleted the content on the stick ($(Format-ByteSize $freed)): it now loads everything from $stickShare" }
        }
        if ($content) { Write-Host "Templates on the stick: $(($content.AnswerFiles | ForEach-Object Name) -join ', ')" }
        # The vendor WinPE packs on the stick too, so WinPE can load them with drvload when boot.wim lacks a driver.
        # Only the x64 drivers, with progress, and on an update only the files that changed.
        if ($vendorPacks) { Start-BuildStep 'packs' }
        $packCopied = 0
        for ($n = 0; $n -lt $vendorPacks.Count; $n++) {
            $pack = $vendorPacks[$n]
            $packPlan = $packPlans[$n]
            if (-not $packPlan.FileCount) { Write-Host "$($pack.Source) is already on the stick."; continue }
            Write-Host ('Copying {0} to the stick: {1} files, {2}' -f $pack.Source, $packPlan.FileCount, (Format-ByteSize $packPlan.TotalBytes))
            $packBase = 100 * $n / $vendorPacks.Count; $packShare = 100 / $vendorPacks.Count; $packName = $pack.Source
            $onPack = { param($p) Set-BuildStepProgress 'packs' -Percent ($packBase + $packShare * $p.Percent / 100) -Detail ('{0}: {1} of {2}' -f $packName, (Format-ByteSize $p.BytesDone), (Format-ByteSize $p.TotalBytes)) }
            Assert-UsbStickVolumes @binding
            $copied = Copy-MediaContent -Plan $packPlan -Destination $destination -OnProgress $onPack -StageFiles:$stageUpdate
            $packCopied++
            Write-Host ('Copied in {0}' -f (Format-Duration $copied.Seconds))
        }
        if ($vendorPacks) { Complete-BuildStep 'packs' -Detail $(if ($packCopied) { "$packCopied pack(s) copied" } else { 'Already on the stick' }) }
        Assert-UsbStickVolumes @binding
        # Write the mode and version at the end, so the console sees a finished build.
        $marker = Join-Path $destination 'network-stick.json'
        if ($ContentFromShare) { Save-JsonFile -Path $marker -Depth 6 -InputObject ([ordered]@{ share = $stickShare; built = (Get-Date).ToString('yyyy-MM-dd HH:mm') }) }
        elseif (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        Assert-UsbStickVolumes @binding
        Save-JsonFile -Path (Join-Path $destination 'tool-version.json') -InputObject $versionRecord
        Assert-UsbStickVolumes @binding
        Remove-Item -LiteralPath $incomplete -Force -ErrorAction Stop
        Write-Host ''
        Write-Host '==============================================' -ForegroundColor Green
        Write-Host ' USB media ready' -ForegroundColor Green
        if ($ContentFromShare) { Write-Host " WinPE on ${bootLetter}:, content from $stickShare at deploy (needs a network cable)" -ForegroundColor Green }
        else { Write-Host " WinPE on ${bootLetter}:, content on ${dataLetter}: (DEPLOY)" -ForegroundColor Green }
        Write-Host " Tool version $($toolVersion.Text)" -ForegroundColor Green
        Write-Host ' Eject the stick in Windows before you unplug it.' -ForegroundColor Green
        Write-Host ' Boot menu key: Dell F12, HP F9, Lenovo F12 (or the Novo button), Microsoft Surface: hold Volume down' -ForegroundColor Green
        Write-Host '==============================================' -ForegroundColor Green
    }
}
Stop-BuildProgress
Close-MediaBuild
if ($LogPath) { try { Stop-Transcript | Out-Null } catch { } }
