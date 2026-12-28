# Data layer for the admin console: reads and writes the content root (Images, Drivers, config, Logs).
# No UI code here, so it can be tested without Windows.

$script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'AnswerFile.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'ImageVersions.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'MicrosoftImage.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'AppPack.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'TaskPack.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'SecretVault.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'JsonFile.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'UpdateCatalog.psm1') -Force
$script:consoleNotes = [Collections.Generic.HashSet[string]]::new()   # Write-ConsoleNote: written once per console start
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'DeployCommon.psm1') -Function ConvertTo-NetUsePassword, ConvertTo-MakerName   # Deploy Settings: Test the share

function Get-ConsoleConfigPath {
    $base = if ($env:APPDATA) { $env:APPDATA } else { Join-Path $HOME '.config' }
    Join-ContentPath $base 'ImagingConsole\console.json'
}

function Get-ConsoleConfig {
    $path = Get-ConsoleConfigPath
    if (Test-Path -LiteralPath $path) { return Get-Content -Raw $path | ConvertFrom-Json }
    [pscustomobject]@{ contentRoot = '' }
}

function Save-ConsoleConfig {
    param([Parameter(Mandatory)]$Config)
    $path = Get-ConsoleConfigPath
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    Save-JsonFile -Path $path -InputObject $Config
}

function Initialize-ContentRoot {
    # Creates the folder layout and seeds config files from the repo defaults without overwriting existing ones.
    param([Parameter(Mandatory)][string]$Path)
    foreach ($dir in 'Images', 'Drivers', 'config', 'config\secrets', 'Logs', 'Tools', 'Templates', 'Applications', 'Tasks', 'Updates', 'LanguagePacks') {
        New-Item -ItemType Directory -Path (Join-ContentPath $Path $dir) -Force | Out-Null
    }
    foreach ($file in 'driver-catalog.json', 'deploy-settings.json') {
        $dest = Join-ContentPath $Path "config\$file"
        if (-not (Test-Path -LiteralPath $dest)) { Copy-Item -LiteralPath (Join-ContentPath $script:RepoRoot "config\$file") $dest }
    }
    $templates = Get-TemplateFolder -Root $Path
    $sample = [IO.Path]::Combine($templates, 'Default.xml')
    if (-not @(Get-ChildItem -LiteralPath $templates -Filter *.xml).Count) {
        Copy-Item -LiteralPath (Join-ContentPath $script:RepoRoot 'config\templates\Default.xml') $sample
    }
    Update-ContentTools -ContentRoot $Path
}

function Update-ContentTools {
    # Tools\ holds scripts run on the reference machine from the share, so it is always refreshed from the repo.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $dest = Join-Path $ContentRoot 'Tools'
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -LiteralPath (Join-ContentPath $script:RepoRoot 'src\Prepare-Reference.ps1') $dest -Force
}

function Test-ContentRoot {
    param([string]$Path)
    $Path -and (Test-Path -LiteralPath (Join-Path $Path 'Images')) -and (Test-Path -LiteralPath (Join-ContentPath $Path 'config\driver-catalog.json'))
}

#region Images

# An image is old when its last update (or its capture, when it was never updated) is more than this many days ago:
# Microsoft ships a cumulative update every month.
$script:ImageOldDays = 45

function Get-ImageFreshness {
    <#
    .SYNOPSIS
        Images tab, Last updated column: { Text, Detail, Warn }. -LastUpdated is the newest update record's date
        ('yyyy-MM-dd HH:mm', or empty), -Captured the image file's date. Warn (orange) after 45 days: PCs deployed from
        it then start without a month or more of security updates, and spend their first hours downloading them.
    #>
    param([string]$LastUpdated, [datetime]$Captured, [datetime]$Now = (Get-Date))
    $at = $null; $what = 'updated'
    $d = [datetime]::MinValue
    if ("$LastUpdated".Trim() -and [datetime]::TryParse("$LastUpdated", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { $at = $d }
    if (-not $at) { $at = $Captured; $what = 'captured' }
    if (-not $at -or $at -eq [datetime]::MinValue) { return [pscustomobject]@{ Text = ''; Detail = ''; Warn = $false } }
    $days = [int][Math]::Floor(($Now.Date - $at.Date).TotalDays)
    $old = $days -gt $script:ImageOldDays
    [pscustomobject]@{
        Text   = $(if ($old) { "$days days old: update it" } else { '' })
        Detail = "Last $what $($at.ToString('yyyy-MM-dd')), $days day$(if ($days -ne 1) { 's' }) ago.$(if ($old) { " More than $script:ImageOldDays days: right-click the image, Update image... adds the latest cumulative update." })"
        Warn   = $old
    }
}

function Format-ImageRelease {
    # One edition's release and build: '10.0.26200.8037' -> 'Windows 11 25H2, build 26200.8037'. '' when unknown.
    param([string]$Version)
    if ($Version -notmatch '^\d+\.\d+\.(\d+)(?:\.(\d+))?') { return '' }
    $build = if ($Matches[2]) { "$($Matches[1]).$($Matches[2])" } else { $Matches[1] }
    $name = Get-WindowsReleaseName -Build $Version
    if ($name) { "$($name -replace ' Version ', ' '), build $build" } else { "Windows build $build" }
}

#region What DISM says about each image, kept between console starts

# Get-WindowsImage costs a DISM call per image and one more per edition, over the share for most content roots, and
# the console ran them all again at each start. What DISM said is kept here, with each image's key (size, time and
# WIM header), in %LOCALAPPDATA%\ImagingConsole\image-info.json, and asked again only for an image that changed.
# A failed read is not kept: it is asked again at the next refresh.
$script:editionCache = @{}
$script:VersionCache = @{}
$script:imageInfoLoaded = $false

function Get-ImageInfoCachePath {
    if (-not $env:LOCALAPPDATA) { return '' }
    [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'image-info.json')
}

function ConvertTo-ImageInfo($Item, [switch]$Detail) {
    # The fields the console reads from a Get-WindowsImage result, as plain text (Architecture stays DISM's number).
    $o = [ordered]@{ ImageIndex = [int]$Item.ImageIndex; ImageName = "$($Item.ImageName)" }
    if ($Detail) { foreach ($p in 'Version', 'Architecture', 'EditionId', 'InstallationType') { $o[$p] = "$($Item.$p)" } }
    [pscustomobject]$o
}

function Import-ImageInfoCache {
    if ($script:imageInfoLoaded) { return }
    $script:imageInfoLoaded = $true
    $path = Get-ImageInfoCachePath
    if (-not $path -or -not [IO.File]::Exists($path)) { return }
    try {
        $saved = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        foreach ($e in @($saved.editions)) { if ($e.Path -and $e.Key) { $script:editionCache[$e.Path] = @{ Key = $e.Key; Editions = @($e.Editions | Where-Object { $_ }) } } }
        foreach ($e in @($saved.details)) { if ($e.Path -and $e.Key) { $script:VersionCache[$e.Path] = @{ Key = $e.Key; Details = @($e.Details | Where-Object { $_ }) } } }
    } catch { }   # a damaged file: DISM is asked again
}

function Save-ImageInfoCache {
    param([object[]]$Files)
    # Serialize only this inventory. Probing old paths can block on disconnected shares.
    $present = @{}
    foreach ($f in $Files) { $present[$f.FullName] = $true }
    $path = Get-ImageInfoCachePath
    if (-not $path) { return }
    $data = [pscustomobject]@{
        editions = @(foreach ($k in @($script:editionCache.Keys)) { if ($present[$k]) { [pscustomobject]@{ Path = $k; Key = $script:editionCache[$k].Key; Editions = @($script:editionCache[$k].Editions) } } })
        details  = @(foreach ($k in @($script:VersionCache.Keys)) { if ($present[$k]) { [pscustomobject]@{ Path = $k; Key = $script:VersionCache[$k].Key; Details = @($script:VersionCache[$k].Details) } } })
    }
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllText($path, ($data | ConvertTo-Json -Depth 6))
    } catch { }
}

#endregion

function Get-ImageEditionDetails {
    # Keep the edition and architecture along with the build for compatibility checks.
    param($File, [object[]]$Editions, [string]$FileKey)
    if (-not $Editions) { return @() }
    # The console refreshes the list whenever the tab opens. Avoid repeating
    # slow DISM detail queries for an unchanged image, especially over SMB.
    if (-not $FileKey) { $FileKey = Get-ImageFileKey $File.FullName }
    $key = "$FileKey|$($Editions.ImageIndex -join ',')"
    $cached = $script:VersionCache[$File.FullName]
    if ($FileKey -and $cached -and $cached.Key -eq $key) { return @($cached.Details) }
    $details = [Collections.Generic.List[object]]::new()
    foreach ($edition in $Editions) {
        $detail = $edition
        if (-not $detail.Version) {
            try { $detail = Get-WindowsImage -ImagePath $File.FullName -Index $edition.ImageIndex -ErrorAction Stop }
            catch { return @() }
        }
        if (-not $detail.Version) { return @() }
        $details.Add((ConvertTo-ImageInfo $detail -Detail))
    }
    $script:VersionCache[$File.FullName] = @{ Key = $key; Details = $details.ToArray() }
    $script:imageInfoChanged = $true
    $details.ToArray()
}

function Get-ImageReleaseLabel {
    # Individual editions can be serviced independently. Only show a single
    # release for the whole image when all indexes report the same version.
    param([object[]]$Editions, [string[]]$Versions)
    if (-not $Editions -or -not $Versions -or $Versions.Count -ne $Editions.Count) { return '' }
    $labels = @(foreach ($version in $Versions) {
        $label = Format-ImageRelease -Version $version
        if (-not $label) { return '' }
        $label
    })
    if (@($labels | Select-Object -Unique).Count -eq 1) { return $labels[0] }
    $perIndex = for ($i = 0; $i -lt $Editions.Count; $i++) { "$($Editions[$i].ImageIndex): $($labels[$i])" }
    "Multiple builds ($($perIndex -join '; '))"
}

function Get-ImageList {
    param([Parameter(Mandatory)][string]$ContentRoot, [datetime]$Now = (Get-Date), [switch]$SkipRelease)
    $dir = Join-Path $ContentRoot 'Images'
    $files = Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.wim', '.esd' }
    Import-ImageInfoCache
    $script:imageInfoChanged = $false
    $dismHere = $null
    foreach ($f in $files) {
        $editions = @()
        $key = Get-ImageFileKey -ImagePath $f.FullName
        $hit = $script:editionCache[$f.FullName]
        if ($hit -and $key -and $hit.Key -eq $key) { $editions = @($hit.Editions) }
        else {
            if ($null -eq $dismHere) { $dismHere = [bool](Get-Command Get-WindowsImage -ErrorAction SilentlyContinue) }
            if ($dismHere) {
                try { $editions = @(Get-WindowsImage -ImagePath $f.FullName -ErrorAction Stop | ForEach-Object { ConvertTo-ImageInfo $_ }) }
                catch { $editions = @() }
                if ($editions -and $key) { $script:editionCache[$f.FullName] = @{ Key = $key; Editions = $editions }; $script:imageInfoChanged = $true }
                else { $script:editionCache.Remove($f.FullName) }
            }
        }
        $choices = @($editions | ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" })
        $versions = @(Get-ImageVersions -ImagePath $f.FullName)
        $details = @(if (-not $SkipRelease) { Get-ImageEditionDetails -File $f -Editions $editions -FileKey $key })
        $builds = @($details | ForEach-Object { "$($_.Version)" })
        $summary = Get-ImageUpdateSummary -File $f -Versions $versions -Now $Now -Indexes @($editions | ForEach-Object ImageIndex) -Builds $builds
        $checkText = try { Get-ImageCheckText -ImagePath $f.FullName -Key $key } catch { '' }
        [pscustomobject]@{
            Name     = $f.Name
            SizeGB   = [Math]::Round($f.Length / 1GB, 2)
            Indexes  = $choices -join '; '
            EditionChoices = $choices
            Release  = Get-ImageReleaseLabel -Editions $editions -Versions $builds
            EditionBuilds = $builds
            SupportsCatalog = $details.Count -gt 0 -and -not @($details | Where-Object { "$($_.Architecture)" -notin '9','amd64','x64' })
            UpgradeOptions = @(Get-ImageUpgradeOptions -Versions $builds -Editions $details |
                Where-Object { $_.KB -notin $summary.AppliedUpgrades })
            UpgradeStatus = $summary.UpgradeStatus
            Versions = $versions.Count
            Updated  = $summary.Updated
            UpdatedDateText = $summary.UpdatedDateText
            InstalledKBs = $summary.InstalledKBs
            # Its last full check for damage (Images\<name>.check.json): after a capture, an update or Check image.
            CheckText = $checkText
            CheckWarn = $checkText -like 'Check failed*'
            UpdatedDetail = $summary.Detail
            UpdatedWarn   = $summary.Warn
            LastAttempt   = $summary.LastAttempt
            # Its build, when the console still has to look up which cumulative update it holds (Images tab).
            LookupBuild   = $summary.LookupBuild
            # Another console (or a job here) is changing it: one line on the card, and right-click > Remove lock when
            # that job is gone (Get-ImageLock; a stale lock is taken over by the next job, so it is not shown).
            LockText = $(try { $lock = Get-ImageLock -ImagePath $f.FullName; if ($lock -and -not $lock.Stale) { "Locked: $($lock.Text)" } else { '' } } catch { '' })
            FullName = $f.FullName
        }
    }
    if ($script:imageInfoChanged) { Save-ImageInfoCache -Files @($files) }
}

#endregion

#region Driver catalog

function Get-DriverCatalog {
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-Content -Raw (Join-ContentPath $ContentRoot 'config\driver-catalog.json') | ConvertFrom-Json
}

function Repair-DriverCatalogModels {
    # Rows saved from Dell's catalog before 2026-12-07 have the product line twice ("Latitude Latitude 5531"). That
    # model matches no PC, so those PCs deployed without their pack. Writes the catalog back once with the model
    # fixed (its folder keeps its name) and returns the models it fixed.
    param([Parameter(Mandatory)][string]$ContentRoot, $Catalog)
    if (-not $Catalog) { $Catalog = Get-DriverCatalog -ContentRoot $ContentRoot }
    $fixed = foreach ($e in @($catalog.entries | Where-Object { $_ -and $_.PSObject.Properties['model'] })) {
        $model = "$($e.model)".Trim()
        $clean = $model -replace '^(\S+)\s+\1\s+', '$1 '
        if ($clean -ne $model) { $e.model = $clean; $clean }
    }
    if ($fixed) { Save-JsonFile -Path (Join-ContentPath $ContentRoot 'config\driver-catalog.json') -InputObject $catalog -Depth 5 }
    @($fixed)
}

function Test-VirtualMachineModel {
    # True for a virtual machine's maker/model (Hyper-V "Microsoft Corporation Virtual Machine", VMware, VirtualBox,
    # KVM, QEMU): it needs no driver pack.
    param([string]$Maker, [string]$Model)
    "$Maker $Model" -match '(?i)Virtual Machine|VMware|VirtualBox|\bKVM\b|QEMU'
}

function Write-ConsoleNote {
    <#
    .SYNOPSIS
        Writes an error the console carries on after (a list that did not refresh, a check that could not run) as one
        line in %LOCALAPPDATA%\ImagingConsole\console-error.log: when, where and what. Before, those errors were
        dropped without a trace, so a click that "did nothing" left nothing to look at. Each place and message is
        written once per console start. Never throws.
    #>
    param($ErrorRecord)
    try {
        if (-not $env:LOCALAPPDATA -or -not $ErrorRecord) { return }
        $where = if ($ErrorRecord.InvocationInfo -and $ErrorRecord.InvocationInfo.ScriptName) {
            "$([IO.Path]::GetFileName($ErrorRecord.InvocationInfo.ScriptName)):$($ErrorRecord.InvocationInfo.ScriptLineNumber)"
        } else { 'console' }
        $what = "$($ErrorRecord.Exception.Message)" -replace '\s+', ' '
        $seen = "$where|$what"
        if ($script:consoleNotes.Contains($seen)) { return }
        [void]$script:consoleNotes.Add($seen)
        $log = [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'console-error.log')
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($log))
        [IO.File]::AppendAllText($log, ('{0:yyyy-MM-dd HH:mm:ss} {1}: {2}{3}' -f (Get-Date), $where, $what, [Environment]::NewLine))
    } catch { }   # the log itself can't be written: nothing more to do
}

function Get-FolderFileCount {
    # Files under a folder that match -Pattern, at any depth. .NET enumeration: on a share it is several times faster
    # than Get-ChildItem -Recurse, which made the Driver Library slow to open.
    param([Parameter(Mandatory)][string]$Folder, [string]$Pattern = '*')
    try {
        $n = 0
        foreach ($f in [IO.Directory]::EnumerateFiles($Folder, $Pattern, [IO.SearchOption]::AllDirectories)) { $n++ }
        $n
    } catch {
        # A folder it may not read: count what can be read, as before.
        @(Get-ChildItem -LiteralPath $Folder -Filter $Pattern -Recurse -File -ErrorAction SilentlyContinue).Count
    }
}

function Get-DriverCatalogRows {
    # Flattens catalog entries into uniform rows for a grid, with a status column showing whether the folder is populated.
    # A virtual machine row with no folder (the Microsoft Corporation Virtual Machine row older content roots were
    # created with) is not listed, so the next save drops it: a VM needs no pack.
    param([Parameter(Mandatory)][string]$ContentRoot, [switch]$DeferCount, $Catalog)
    if (-not $Catalog) { $Catalog = Get-DriverCatalog -ContentRoot $ContentRoot }
    $folderStatus = @{}
    foreach ($e in $catalog.entries) {
        if (-not "$($e.path)".Trim() -and (Test-VirtualMachineModel -Maker $e.maker -Model "$($e.model) $($e.modelPattern)")) { continue }
        $status = 'Inbox drivers only'
        if ($e.path -and $DeferCount) { $status = 'Checking...' }
        elseif ($e.path -and $folderStatus.ContainsKey($e.path)) { $status = $folderStatus[$e.path] }
        elseif ($e.path) {
            $full = Join-ContentPath $ContentRoot "Drivers\$($e.path)"
            $there = [IO.Directory]::Exists($full)
            $infs = if ($there) { Get-FolderFileCount -Folder $full -Pattern '*.inf' } else { 0 }
            $status = if (-not $there) { 'Missing folder' }
                      elseif ($infs -eq 0) { 'No .inf files' }
                      elseif ($infs -eq 1) { '1 driver' }
                      else { "$infs drivers" }
            $folderStatus[$e.path] = $status
        }
        [pscustomobject]@{
            Maker        = $e.maker
            Model        = $e.model
            Sku          = $e.sku
            MachineType  = $e.machineType
            ModelPattern = $e.modelPattern
            Path         = $e.path
            Status       = $status
        }
    }
}

function Save-DriverCatalog {
    # Writes grid rows back, dropping empty match fields so the JSON stays readable. Keeps fallbacks and comment.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows
    )
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    $entries = foreach ($r in $Rows) {
        if (-not $r.Maker) { continue }
        $e = [ordered]@{ maker = $r.Maker }
        foreach ($k in 'sku', 'machineType', 'model', 'modelPattern') {
            $v = $r.$k
            if ($v) { $e[$k] = "$v".Trim() }
        }
        if ($e.Count -eq 1) { throw "Entry for $($r.Maker) needs at least one of SKU, machine type, model or model pattern." }
        $e['path'] = if ($r.Path) { "$($r.Path)".Trim() } else { $null }
        [pscustomobject]$e
    }
    $catalog.entries = @($entries)
    Save-JsonFile -Path (Join-ContentPath $ContentRoot 'config\driver-catalog.json') -InputObject $catalog -Depth 5
}

function Get-DriverPackMaker {
    # Works out the maker (Dell, HP, Lenovo) for an imported pack: from the model name first (maker word or
    # product line), then from the source file or folder name. Returns '' when it cannot tell.
    param([string]$Model, [string]$Source, [string]$Manufacturer)
    if ($Manufacturer.Trim()) { return ConvertTo-MakerName $Manufacturer }
    $lines = [ordered]@{
        Dell   = '\b(dell|latitude|optiplex|precision|vostro|xps|inspiron|alienware)\b'
        HP     = '\b(hp|hewlett|elitebook|probook|zbook|elitedesk|prodesk|elite\s?one|elitepad|pro\s?one|z[0-9]+ g[0-9]+|sp[0-9]{5,6})\b'
        Lenovo = '\b(lenovo|thinkpad|thinkcentre|thinkstation|thinkbook|ideapad|ideacentre|yoga|legion)\b|^tp_'
    }
    $name = if ($Source) { [IO.Path]::GetFileName("$Source".TrimEnd('\', '/').Replace('\', '/')) } else { '' }
    foreach ($text in @($Model, ($name -replace '[_\-.]', ' '), $name)) {
        if (-not $text) { continue }
        foreach ($maker in $lines.Keys) { if ($text -match $lines[$maker]) { return $maker } }
    }
    ''
}

function Import-DriverPack {
    # Copies a driver folder, or expands a CAB, into Drivers\<Maker>\<Model> and adds a catalog entry.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Maker,
        [Parameter(Mandatory)][string]$Model,
        [string]$Sku,
        [string]$MachineType,
        [switch]$Automatic
    )
    $Maker = ConvertTo-MakerName $Maker
    $Model = $Model.Trim()
    # Keep the firmware strings in the catalog. Only folder names need Windows-safe spelling.
    $parts = foreach ($value in $Maker, $Model) {
        if (-not $value -or $value -match '^\.+$|[\x00-\x1f]' -or $value -eq '_WinPE') { throw 'Invalid driver manufacturer or model.' }
        $part = [regex]::Replace($value, '[%\\/:*?"<>|\[\]]|\.+$', {
            param($match)
            ($match.Value.ToCharArray() | ForEach-Object { '%{0:X2}' -f [int]$_ }) -join ''
        })
        if ($part -match '^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') { $part = '%5F' + $part }
        $part
    }
    $relative = $parts -join '\'
    $dest = Join-ContentPath $ContentRoot "Drivers\$relative"
    $target = $dest
    if ($Automatic) { $dest = "$target.$([guid]::NewGuid()).partial" }
    try {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null

        if (Test-Path -LiteralPath $Source -PathType Container) {
            Get-ChildItem -LiteralPath $Source -Force -ErrorAction Stop | Copy-Item -Destination $dest -Recurse -Force -ErrorAction Stop
        } elseif ($Source -like '*.cab') {
            & expand.exe $Source -F:* $dest | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "expand.exe failed on $Source" }
        } elseif ($Source -like '*.zip') {
            Expand-Archive -LiteralPath $Source -DestinationPath $dest -Force -ErrorAction Stop
        } else {
            throw 'Unsupported source. Use a folder, .cab or .zip. Extract vendor .exe packs first (HP: /e /s /f <folder>, Lenovo: /VERYSILENT /EXTRACT=YES /DIR=<folder>).'
        }

        $infs = @(Get-ChildItem -LiteralPath $dest -Filter *.inf -Recurse -File -ErrorAction Stop).Count
        if ($infs -eq 0) { throw 'No .inf files found. Extract the driver pack before importing.' }

        if ($Automatic) {
            # Never merge partial imports or overwrite an existing pack, even after a slow download.
            $existing = @(Get-DriverCatalogRows -ContentRoot $ContentRoot -DeferCount | Where-Object {
                $_.Maker -eq $Maker -and $_.Model -eq $Model
            })
            foreach ($entry in $existing) {
                if (-not $entry.Path -or $entry.ModelPattern -or "$($entry.Sku)" -ne "$Sku" -or "$($entry.MachineType)" -ne "$MachineType") {
                    throw 'The catalog entry changed. Refresh the Driver Library.'
                }
                $old = Join-ContentPath $ContentRoot "Drivers\$($entry.Path)"
                if ((Test-Path -LiteralPath $old) -and (Get-ChildItem -LiteralPath $old -Filter *.inf -Recurse -File -ErrorAction Stop | Select-Object -First 1)) {
                    throw 'This model already has drivers.'
                }
            }
            if (Test-Path -LiteralPath $target) {
                # Delete only an empty directory. Directory.Delete fails if files were added concurrently.
                [IO.Directory]::Delete($target)
            }
            [IO.Directory]::Move($dest, $target)
        }
    } finally {
        if ($Automatic -and (Test-Path -LiteralPath $dest)) { Remove-Item -LiteralPath $dest -Recurse -Force }
    }

    # An earlier inbox-only or missing row must not shadow a newly imported model.
    $rows = @(Get-DriverCatalogRows -ContentRoot $ContentRoot -DeferCount)
    $row = $rows | Where-Object {
        $_.Maker -eq $Maker -and $_.Model -eq $Model -and -not $_.ModelPattern -and
        "$($_.Sku)" -eq "$Sku" -and "$($_.MachineType)" -eq "$MachineType"
    } | Select-Object -First 1
    if ($row) { $row.Path = $relative }
    else {
        $rows += [pscustomobject]@{
            Maker = $Maker; Model = $Model; Sku = $Sku; MachineType = $MachineType; ModelPattern = $null; Path = $relative
        }
    }
    Save-DriverCatalog -ContentRoot $ContentRoot -Rows $rows
    [pscustomobject]@{ Path = $relative; InfCount = $infs }
}

#endregion

#region Capture

function Test-ImageName {
    # The name rule for images (the file name): the capture wizard and Get-VMCaptureArguments check it.
    param([string]$Name)
    $Name -match '^[A-Za-z0-9._-]+$'
}

#endregion

#region Answer files

function Get-AnswerFilePath {
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Name)
    [IO.Path]::Combine((Get-TemplateFolder -Root $ContentRoot), "$Name.xml")
}

$script:PackReadCache = @{}
function Read-LibraryPackCached {
    # Read-AppPack or Read-TaskPack for the lists (Apps and Tasks tab, template checks), kept while its app.json or
    # task.json has the same size and time, so a refresh reads only what changed. The definition is shared: callers
    # only read it (the editors read with Read-AppPack and Read-TaskPack).
    param([Parameter(Mandatory)][ValidateSet('Application', 'Task')][string]$Kind, [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name)
    $f = [IO.FileInfo]::new([IO.Path]::Combine($Root, $Name, $(if ($Kind -eq 'Task') { 'task.json' } else { 'app.json' })))
    $stamp = if ($f.Exists) { "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)" } else { '' }
    $key = "$Kind|$($f.FullName)"
    $hit = $script:PackReadCache[$key]
    if ($stamp -and $hit -and $hit.Stamp -eq $stamp -and $hit.Name -ceq $Name) { return $hit.Definition }
    $d = if ($Kind -eq 'Task') { Read-TaskPack -TaskRoot $Root -Name $Name } else { Read-AppPack -AppRoot $Root -Name $Name }
    if ($stamp) { $script:PackReadCache[$key] = @{ Stamp = $stamp; Name = $Name; Definition = $d } }
    $d
}

function Get-AnswerFileIssues {
    # Validation plus what Deploy-Image.ps1 would trip over on this content root: missing image,
    # applications or password files. Paths outside the content root are not checked.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Answer, [hashtable]$Checks = @{})
    $a = $Answer
    @(Test-AnswerFile $a)
    # Passwords saved with another console's answer file key (answer files copied from another content root): the
    # stick cannot decrypt them, so WinPE asks for them and the deploy stops waiting for someone at the PC.
    if (-not $Checks.ContainsKey('Key')) { $Checks.Key = Get-AnswerKey -ContentRoot $ContentRoot }
    $key = $Checks.Key
    foreach ($m in @(Get-AnswerKeyMismatch -Answer $a -Key $key)) {
        "$($m.Label) was saved with another console's key ($($m.KeyId)), so the stick cannot read it: type it again in the editor and Save."
    }
    $local = { param($p) $p -and -not [IO.Path]::IsPathRooted($p) -and -not $p.StartsWith('\\') -and $p -notmatch '^[A-Za-z]:' }
    if ($a.ImageSource -eq 'Microsoft') { }   # downloaded from Microsoft at deploy: no file to look for
    elseif ((& $local $a.ImageFile) -and $a.ImageVersion -and (Test-ImageVersionName $a.ImageVersion)) {
        try { Get-ImageVersionPath -ImagePath (Join-ContentPath $ContentRoot $a.ImageFile) -Version $a.ImageVersion | Out-Null }
        catch { "Version $($a.ImageVersion) of $($a.ImageFile) is no longer in Images\Previous." }
    }
    elseif ((& $local $a.ImageFile) -and -not (Test-Path -LiteralPath (Join-ContentPath $ContentRoot $a.ImageFile))) { "Image $($a.ImageFile) is not in the content root." }
    if ($a.Applications -and (& $local $a.AppLocation)) {
        $appRoot = Join-ContentPath $ContentRoot $a.AppLocation
        foreach ($app in $a.Applications) {
            $path = Join-ContentPath $appRoot "$app\app.json"
            if (-not $Checks.ContainsKey($path)) {
                $Checks[$path] = @(
                    if (-not (Test-Path -LiteralPath $path)) { "Application $app has no $($a.AppLocation)\$app\app.json." } else {
                        try {
                            $def = Read-LibraryPackCached -Kind Application -Root $appRoot -Name $app
                            foreach ($p in Test-AppPack -Definition $def -Folder (Join-Path $appRoot $app) | Where-Object { $_ -notlike 'Warning:*' }) { "Application ${app}: $p" }
                        } catch { "Application ${app}: $($_.Exception.Message)" }
                    }
                )
            }
            $Checks[$path]
        }
    }
    $taskLocation = if ($a.PSObject.Properties['TaskLocation'] -and $a.TaskLocation) { $a.TaskLocation } else { 'Tasks' }
    if (& $local $taskLocation) {
        $taskRoot = Join-ContentPath $ContentRoot $taskLocation
        foreach ($name in @($a.Tasks | Where-Object { $_.PSObject.Properties['Script'] -and $_.Script } | ForEach-Object Script | Select-Object -Unique)) {
            $path = Join-ContentPath $taskRoot "$name\task.json"
            if (-not $Checks.ContainsKey($path)) {
                $Checks[$path] = @(
                    try {
                        $def = Read-LibraryPackCached -Kind Task -Root $taskRoot -Name $name
                        foreach ($p in Test-TaskPack -Definition $def -Folder (Join-Path $taskRoot $name)) { "Task ${name}: $p" }
                    } catch { "Task ${name}: $($_.Exception.Message)" }
                )
            }
            $Checks[$path]
        }
    }
    # Each password the deploy needs, encrypted in the answer file with this content root's key.
    foreach ($s in @(Get-AnswerSecrets -Answer $a)) {
        if ($s.Encrypted) {
            if (-not $key) { "$($s.Label) is encrypted, but config\secrets\answer-key.txt is missing: type it again in the editor."; continue }
            try { $null = Unprotect-AnswerPassword -Value $s.Encrypted -Key $key } catch { "$($s.Label) can't be decrypted ($($_.Exception.Message)): type it again in the editor." }
        }
        else { "$($s.Label) is not saved: type it in the editor." }
    }
}

function Get-AnswerFileRows {
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    # Every refresh rechecks the files and key once, even when many templates share a pack.
    $checks = @{}
    Get-ChildItem -LiteralPath (Get-TemplateFolder -Root $ContentRoot) -Filter *.xml -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $row = [ordered]@{ Name = $_.BaseName; Mode = ''; Image = ''; Apps = ''; Joins = ''; Status = ''; Issues = @(); FullName = $_.FullName }
        try {
            $a = Read-AnswerFile -Path $_.FullName -SkipValidation -ReadCache $ReadCache
            $issues = @(Get-AnswerFileIssues -ContentRoot $ContentRoot -Answer $a -Checks $checks)
            $row.Mode   = $a.Mode
            $row.Image  = if ($a.ImageSource -eq 'Microsoft') { "$(Get-MicrosoftEditionLabel $a.ImageEdition) (Microsoft)" } elseif ($a.ImageVersion) { "$($a.ImageFile) (version $($a.ImageVersion))" } else { $a.ImageFile }
            $row.Apps   = $a.Applications.Count
            $row.Joins  = if ($a.Membership -eq 'Domain') { $a.Domain } else { "Workgroup $($a.Workgroup)" }
            $row.Issues = $issues
            $row.Status = if ($issues) { "$($issues.Count) problem(s)" } else { 'Ready' }
        } catch {
            $row.Status = 'Unreadable'
            $row.Issues = @($_.Exception.Message)
        }
        [pscustomobject]$row
    }
}

function Get-NewAnswer {
    # A fresh answer object for the editor: the repo sample's defaults, with password files named after it.
    param([Parameter(Mandatory)][string]$Name)
    $a = Read-AnswerFile -Path (Join-ContentPath $script:RepoRoot 'config\templates\Default.xml') -SkipValidation
    $a.Name = $Name
    $a.Path = $null
    $a.JoinPasswordFile = "config\secrets\$Name-join.txt"
    $a.AdminPasswordFile = "config\secrets\$Name-admin.txt"
    $a
}

function Test-SavedPassword {
    # True when a password is saved for this field, encrypted in the answer file (plain password files are not read).
    param([string]$Encrypted)
    [bool](Test-AnswerPasswordText $Encrypted)
}

function Split-JoinAccount {
    # "CORP\svc-join" typed as the join account -> user svc-join, domain CORP, whatever the account's domain box held:
    # Windows signs in as domain\user, so keeping both made CORP\svc-join into OTHER\CORP\svc-join and the join failed.
    # A UPN (svc-join@corp.example.com) needs no domain, so the box is cleared. Other forms are left for
    # Get-DomainJoinProblem to point at.
    param([string]$User, [string]$Domain)
    $User = "$User".Trim(); $Domain = "$Domain".Trim()
    if ($Domain -notmatch '[\\/@]') {
        if ($User -match '^([^\\@/]+)\\([^\\@/]+)$') { $User = $Matches[2].Trim(); $Domain = $Matches[1].Trim() }
        elseif ($User -match '^[^\\@/]+@[^\\@/]+$') { $Domain = '' }
    }
    [pscustomobject]@{ User = $User; Domain = $Domain }
}

function Get-DomainJoinProblem {
    <#
    .SYNOPSIS
        The first missing domain join field in the answer file editor, as the control to show and a plain message.
        Nothing when the answer is a workgroup one or every field is filled in.
    #>
    param(
        [Parameter(Mandatory)]$Answer,
        [bool]$PasswordTyped,
        [bool]$PasswordSaved
    )
    if ($Answer.Membership -ne 'Domain') { return }
    $page = 'Domain or workgroup page'
    if (-not $Answer.Domain) {
        return [pscustomobject]@{ Control = 'TxtDomain'; Message = "Type the domain to join, such as corp.example.com, in Domain ($page)." }
    }
    if (-not $Answer.JoinUser) {
        return [pscustomobject]@{ Control = 'TxtJoinUser'; Message = "Type the user name of the account that joins PCs to the domain, such as svc-join, in Join account user name ($page)." }
    }
    $account = Resolve-JoinAccount -Answer $Answer
    if ($account.ProblemField -eq 'Domain') {
        return [pscustomobject]@{ Control = 'TxtJoinDomain'; Message = "Account's domain must be just a domain name such as CORP, without \ or @. To give the domain with the user, type DOMAIN\user in Join account user name ($page)." }
    }
    if ($account.ProblemField -eq 'User') {
        return [pscustomobject]@{ Control = 'TxtJoinUser'; Message = "Type the join account as svc-join, CORP\svc-join or svc-join@corp.example.com in Join account user name ($page)." }
    }
    if (-not $PasswordTyped -and -not $PasswordSaved) {
        return [pscustomobject]@{ Control = 'PwdJoin'; Message = "Type the join account's password in Password ($page). It is saved encrypted in the template." }
    }
}

function Save-AnswerFromEditor {
    <#
    .SYNOPSIS
        Saves an answer object edited in the console. Passwords typed in the editor are saved in the answer file,
        encrypted with the content root's answer file key (SecretVault.psm1; made the first time). Each one keeps a
        passwordFile name (named after the answer file when it has none), which only names the password for the deploy
        wizard; no file is written. Throws with the problems if it can't be deployed.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)]$Answer,
        [string]$JoinPassword,
        [string]$AdminPassword,
        [switch]$IsNew
    )
    $a = $Answer
    if ($a.Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Template name '$($a.Name)' may only contain letters, digits, dot, dash and underscore." }
    $dest = Get-AnswerFilePath -ContentRoot $ContentRoot -Name $a.Name
    if ($IsNew -and (Test-Path -LiteralPath $dest)) { throw "A template named $($a.Name) already exists." }

    if (-not $a.JoinPasswordFile) { $a.JoinPasswordFile = "config\secrets\$($a.Name)-join.txt" }
    if (-not $a.AdminPasswordFile) { $a.AdminPasswordFile = "config\secrets\$($a.Name)-admin.txt" }

    $problems = @(Test-AnswerFile $a)
    if ($problems) { throw "Can't save yet:`n - " + ($problems -join "`n - ") }

    $typed = @($JoinPassword, $AdminPassword) | Where-Object { $_ }
    $key = if ($typed) { Get-AnswerKey -ContentRoot $ContentRoot -Create } else { $null }
    $protect = {
        param($Object, [string]$Property, [string]$Password)
        if (-not $Password) { return }
        $Object | Add-Member -NotePropertyName $Property -NotePropertyValue (Protect-AnswerPassword -Password $Password -Key $key) -Force
    }
    & $protect $a 'JoinPasswordEncrypted' $JoinPassword
    & $protect $a 'AdminPasswordEncrypted' $AdminPassword
    Export-AnswerFile -Answer $a -Path $dest
    $dest
}

#region Library folders (Applications\<name>, Tasks\<name>)

# What differs between an application pack and a task: its folder and its json file.
$script:LibraryKinds = @{
    Application = @{ Folder = 'Applications'; Json = 'app.json'; What = 'application' }
    Task        = @{ Folder = 'Tasks'; Json = 'task.json'; What = 'task' }
}

function Remove-LibraryItem {
    # Deletes <content root>\Applications\<name> or Tasks\<name>. Refuses while an answer file still uses it.
    param([Parameter(Mandatory)][ValidateSet('Application', 'Task')][string]$Kind, [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$Name)
    $k = $script:LibraryKinds[$Kind]
    $usage = if ($Kind -eq 'Application') { Get-ApplicationUsage -ContentRoot $ContentRoot } else { Get-TaskUsage -ContentRoot $ContentRoot }
    if ($usage.ContainsKey($Name)) { throw "$Name is still in these templates: $($usage[$Name] -join ', '). Remove it from them first." }
    $dir = Join-Path (Join-Path $ContentRoot $k.Folder) $Name
    if (-not (Test-Path -LiteralPath (Join-Path $dir $k.Json))) { throw "$Name is not a $($k.What) folder." }
    Remove-Item -LiteralPath $dir -Recurse -Force
}

#endregion

function Get-ApplicationUsage {
    # Application name -> names of the answer files that install it.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -ReadCache $ReadCache -Keys { param($a) $a.Applications }
}

function Get-ApplicationList {
    # Applications\<name>\app.json folders, for the Apps and Tasks tab and the answer file editor's picker.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    $root = Join-Path $ContentRoot 'Applications'
    $usage = Get-ApplicationUsage -ContentRoot $ContentRoot -ReadCache $ReadCache
    Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $row = [ordered]@{ Name = $_.Name; DisplayName = ''; Version = ''; Type = ''; Command = $null; Detection = ''; For = 'All PCs'; Download = ''
                           UsedBy = if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' }
                           Status = 'Ready'; Issues = @(); Definition = $null; FullName = $_.FullName }
        try {
            $d = Read-LibraryPackCached -Kind Application -Root $root -Name $_.Name
            $row.Definition = $d
            $row.DisplayName = $d.displayName; $row.Version = $d.version; $row.Type = $d.installerType; $row.Command = $d.command
            $row.Download = $d.downloadUrl
            $row.Detection = if ($d.detection.rules) { (@($d.detection.rules | ForEach-Object { "$($_.type) $($_.target)" }) -join " $($d.detection.match) ") } else { 'none' }
            $for = @($d.requirements.makers) + @($d.requirements.models)
            if ($for) { $row.For = $for -join ', ' }
            $row.Issues = @(Test-AppPack -Definition $d -Folder $_.FullName)
            $errors = @($row.Issues | Where-Object { $_ -notlike 'Warning:*' })
            $row.Status = if ($errors) { "$($errors.Count) problem(s)" } elseif ($row.Issues) { 'Ready (no detection)' } else { 'Ready' }
        } catch { $row.Status = $_.Exception.Message; $row.Issues = @($_.Exception.Message) }
        [pscustomobject]$row
    }
}

function New-Application {
    # Creates Applications\<name>: copies the installer (a file, or a folder's contents) and writes app.json.
    # The simple form (-Command, -SuccessCodes) or a full -Definition from the application pack builder.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$Name,
        # Empty for an application the PC downloads at first boot (downloadUrl in -Definition).
        [string]$Source,
        [string]$Command,
        [int[]]$SuccessCodes = @(0, 3010),
        $Definition
    )
    if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Application name '$Name' may only contain letters, digits, dot, dash and underscore." }
    if (-not $Definition) {
        $leaf = if ($Source -and (Test-Path -LiteralPath $Source -PathType Leaf)) { Split-Path $Source -Leaf } else { '' }
        $Definition = ConvertTo-AppDefinition -Name $Name -Json ([pscustomobject]@{ command = $Command; successCodes = $SuccessCodes; installer = $leaf })
    }
    $Definition.name = $Name
    Save-AppPack -AppRoot (Join-Path $ContentRoot 'Applications') -Definition $Definition -Source $Source
}

function Save-Application {
    # Saves an edited definition over Applications\<name>; -Source adds or replaces installer files.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Definition, [string]$Source)
    Save-AppPack -AppRoot (Join-Path $ContentRoot 'Applications') -Definition $Definition -Source $Source -Overwrite
}

function Get-TaskUsage {
    # Task library name -> names of the answer files that run it.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -ReadCache $ReadCache -Keys { param($a) @($a.Tasks | Where-Object Script | ForEach-Object Script | Select-Object -Unique) }
}

function Get-TaskList {
    # Tasks\<name>\task.json folders, for the Apps and Tasks tab and the answer file editor's picker.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    $root = Join-Path $ContentRoot 'Tasks'
    $usage = Get-TaskUsage -ContentRoot $ContentRoot -ReadCache $ReadCache
    Get-TaskPackNames -TaskRoot $root | ForEach-Object { [pscustomobject]@{ Name = $_; FullName = Join-Path $root $_ } } | ForEach-Object {
        $row = [ordered]@{ Name = $_.Name; Description = ''; Script = ''; Type = ''; Phase = ''; For = 'All PCs'; CommandLine = ''
                           UsedBy = if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' }
                           Status = 'Ready'; Issues = @(); Definition = $null; FullName = $_.FullName }
        try {
            $d = Read-LibraryPackCached -Kind Task -Root $root -Name $_.Name
            $row.Definition = $d
            $row.Description = $d.description; $row.Script = $d.script; $row.Type = $d.type; $row.Phase = $d.phase
            $for = @($d.requirements.makers) + @($d.requirements.models)
            if ($for) { $row.For = $for -join ', ' }
            if ($d.script -and $d.type) { $row.CommandLine = Get-TaskCommandLine -Definition $d -Folder "<task folder>" }
            $row.Issues = @(Test-TaskPack -Definition $d -Folder $_.FullName)
            if ($row.Issues) { $row.Status = "$($row.Issues.Count) problem(s)" }
        } catch { $row.Status = $_.Exception.Message; $row.Issues = @($_.Exception.Message) }
        [pscustomobject]$row
    }
}

function Get-LibraryRows {
    # The Applications and tasks tab: one list, applications first. Each row keeps its own list's fields and adds
    # Kind (Application or Task), Runs (when it runs) and Detail (installer type and version, or the script).
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    if ($null -eq $ReadCache) { $ReadCache = @{} }
    foreach ($r in @(Get-ApplicationList -ContentRoot $ContentRoot -ReadCache $ReadCache)) {
        $r | Add-Member -NotePropertyName Kind -NotePropertyValue 'Application' -PassThru |
            Add-Member -NotePropertyName Runs -NotePropertyValue (Get-TaskPhaseText 'FIRSTBOOT') -PassThru |
            Add-Member -NotePropertyName Detail -NotePropertyValue ((@($r.Type, $r.Version) | Where-Object { $_ }) -join ' ') -PassThru
    }
    foreach ($r in @(Get-TaskList -ContentRoot $ContentRoot -ReadCache $ReadCache)) {
        $r | Add-Member -NotePropertyName Kind -NotePropertyValue 'Task' -PassThru |
            Add-Member -NotePropertyName Runs -NotePropertyValue (Get-TaskPhaseText $r.Phase) -PassThru |
            Add-Member -NotePropertyName Detail -NotePropertyValue (@($r.Script, $r.Description) | Where-Object { $_ } | Select-Object -First 1) -PassThru
    }
}

function Save-Task {
    # Creates or updates Tasks\<name>: -Source copies a script file (or a folder's contents), -ScriptText writes the
    # script typed in the console. -New refuses an existing name.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)]$Definition,
        [string]$Source,
        [AllowNull()][string]$ScriptText,
        [switch]$New
    )
    $save = @{ TaskRoot = (Join-Path $ContentRoot 'Tasks'); Definition = $Definition; Source = $Source; Overwrite = -not $New }
    if ($PSBoundParameters.ContainsKey('ScriptText')) { $save.ScriptText = $ScriptText }
    Save-TaskPack @save
}

function Get-ImageUsage {
    # Image file name -> names of the answer files that deploy it, for the Images tab.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -ReadCache $ReadCache -Keys { param($a) if ($a.ImageSource -ne 'Microsoft' -and $a.ImageFile) { Split-Path ($a.ImageFile -replace '\\', '/') -Leaf } } -Label {
        param($a, $f) if ($a.ImageVersion) { "$($f.BaseName) (version $($a.ImageVersion))" } else { $f.BaseName }
    }
}

#endregion


#region Deleting an answer file

function Get-AnswerFileDeleteCheck {
    <#
    .SYNOPSIS
        What deleting Templates\<name>.xml affects, for the Templates tab's Delete. Text is the confirmation
        question.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Name)
    $path = Get-AnswerFilePath -ContentRoot $ContentRoot -Name $Name
    if (-not (Test-Path -LiteralPath $path)) { throw "There is no template named $Name." }
    $lines = @("Delete the template $Name ($(Split-Path (Split-Path $path -Parent) -Leaf)\$Name.xml)? This cannot be undone.")
    $lines += 'Its image and applications stay. USB sticks keep their copy until you update them.'
    [pscustomobject]@{ Name = $Name; Path = $path; Text = ($lines -join "`n`n") }
}

function Remove-AnswerFile {
    # Deletes Templates\<name>.xml.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Name)
    $check = Get-AnswerFileDeleteCheck -ContentRoot $ContentRoot -Name $Name
    Remove-Item -LiteralPath $check.Path -Force
    $check
}

#endregion

#region Settings and logs

function Get-DeploySettings {
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-Content -Raw (Join-ContentPath $ContentRoot 'config\deploy-settings.json') | ConvertFrom-Json
}

function Save-DeploySettings {
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Settings)
    Save-JsonFile -Path (Join-ContentPath $ContentRoot 'config\deploy-settings.json') -InputObject $Settings -Depth 5
}


function Get-DeploymentLogs {
    # Log names are <serial>_<yyyyMMdd-HHmm>_<OK|FAILED>.log (Deploy-Image.ps1), CAPTURE-VM-<name>_... (Capture-VMImage.ps1)
    # or SERVICE-<name>_... (Update-OfflineImage.ps1).
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-ChildItem -Path (Join-Path $ContentRoot 'Logs') -Filter *.log -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        ForEach-Object {
            # Split from the right: capture logs are CAPTURE-<image name>, and image names may contain underscores.
            $serial, $stamp, $status = $_.BaseName, '', ''
            if ($_.BaseName -match '^(.*)_(\d{8}-\d{4})_([A-Z]+)$') { $serial, $stamp, $status = $Matches[1], $Matches[2], $Matches[3] }
            $when = [datetime]::MinValue
            [void][datetime]::TryParseExact($stamp, 'yyyyMMdd-HHmm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$when)
            [pscustomobject]@{
                Serial   = $serial
                When     = if ($when -ne [datetime]::MinValue) { $when } else { $_.LastWriteTime }
                Status   = $status
                FullName = $_.FullName
            }
        }
}

function Set-DashboardRowDisplay {
    # Prepare presentation fields once in the refresh worker. Agent check-ins only change the last three fields.
    param([object[]]$Rows)
    foreach ($row in $Rows) {
        $state = "$($row.State)"
        $step = "$($row.Step)".Trim()
        $active = $state -in 'Running', 'Stalled'
        $text = if ($state -eq 'Running' -and $step) { $step }
                elseif ($state -eq 'Stalled' -and $step) { "Stalled: $step" }
                elseif (-not $active -and $row.Result) { $row.Result }
                else { $state }
        # Keep the complete verdict for sorting and search. Only the short outcome gets a colored badge.
        $label = $text
        $detail = ''
        if (-not $active -and $text -match '^(Not ready|Deployment failed|Ready, with warnings):\s*(.+)$') {
            $label = $Matches[1]
            $detail = $Matches[2]
        }
        $tip = if (-not $active -and $row.ResultText) { $row.ResultText }
               elseif ($active) { (@($state, $step) -ne '' -join ': ') + " ($($row.Percent)%)" }
               elseif ($row.IsHistory) { "$state - $step" }
               else { $text }
        $tone = switch ($state) {
            'Running'   { 'Accent' }
            'Succeeded' { 'Success' }
            'Warning'   { 'Warning' }
            { $_ -in 'Failed', 'Stalled', 'Not ready' } { 'Error' }
            default { '' }
        }
        $row | Add-Member -NotePropertyMembers @{
            # Archived logs identify the PC by serial. Keep ComputerName unchanged for actions and exports.
            ComputerLabel = if ("$($row.ComputerName)".Trim()) { $row.ComputerName } else { $row.Serial }
            StatusText = $text
            StatusLabel = $label
            StatusDetail = $detail
            ShowProgress = $active
            StatusTip = $tip
            Tone = $tone
            ProgressValue = [double]$row.Percent
            ReportedIpAddress = "$($row.IpAddress)"
            IpAddress = "$($row.IpAddress)"
            LastSeenText = ''
            Agent = $null
        } -Force
    }
}

function Get-DeploymentHistoryRows {
    # The Dashboard's History view: deployments no longer on the Dashboard (removed or cleared), from their final log
    # in Logs\, shaped like Dashboard rows so the same grid and log pane show them. Newest first.
    # DashboardLogFiles: the Logs\ file names the Dashboard rows point to (their status record's logFile).
    param([Parameter(Mandatory)][string]$ContentRoot, [string[]]$DashboardLogFiles = @())
    $onDash = @{}
    foreach ($f in $DashboardLogFiles) { if ($f) { $onDash[$f.ToUpperInvariant()] = $true } }
    foreach ($log in Get-DeploymentLogs -ContentRoot $ContentRoot) {
        if ($log.Serial -like 'CAPTURE-*' -or $log.Serial -like 'SERVICE-*') { continue }
        if ($onDash.ContainsKey([IO.Path]::GetFileName($log.FullName).ToUpperInvariant())) { continue }
        [pscustomobject]@{
            Id        = "log:$([IO.Path]::GetFileName($log.FullName))"
            IsHistory = $true
            Serial    = $log.Serial
            State     = switch ($log.Status) { 'OK' { 'Succeeded' } 'FAILED' { 'Failed' } default { "$($log.Status)" } }
            Step      = 'Removed from the Dashboard'
            Started   = $log.When
            Percent   = 100
            LogPath   = $log.FullName
        }
    }
}

function Get-ImageLogPath {
    # The newest capture, image update or image check log of an image (Logs\CAPTURE-VM-<name>_..., SERVICE-<name>_...,
    # CHECK-<name>_...), for the Images tab's What happened menu item; $null when there is none.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    $pattern = "^(CAPTURE-VM|CAPTURE|SERVICE|CHECK)-$([regex]::Escape($ImageName))$"
    @(Get-DeploymentLogs -ContentRoot $ContentRoot | Where-Object { $_.Serial -match $pattern } | Sort-Object When -Descending |
        Select-Object -First 1 | ForEach-Object FullName)[0]
}

#endregion

function Select-ConsoleRows {
    # The rows whose text contains -Text, for the console's "Filter rows" boxes: every property of the row joined,
    # case-insensitive. Get-ListFilterSource keeps a single match in a collection for WPF.
    param($Rows, [string]$Text)
    $term = "$Text".Trim()
    foreach ($row in $Rows) {
        if (-not $row) { continue }
        if (-not $term) { $row; continue }
        $values = foreach ($property in $row.PSObject.Properties) { "$($property.Value)" }
        if (($values -join ' ').IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $row }
    }
}

function Get-ListFilterSource {
    <#
    .SYNOPSIS
        What a grid shows for its filter box: the rows themselves when the box is empty and they are a live
        collection (an ObservableCollection: rows added later, like a driver download's, show at once), else the
        matching rows. A row whose real object reports its own changes (INotifyPropertyChanged, such as the Driver
        Library's rows) goes in as that object, not wrapped in a PSObject: WPF never sees a wrapped row change, so a
        download's progress didn't show in its row.
    #>
    param($Rows, [string]$Text)
    if (-not "$Text".Trim() -and $Rows -is [Collections.Specialized.INotifyCollectionChanged]) { return , $Rows }
    $list = [Collections.Generic.List[object]]::new()
    foreach ($r in @(Select-ConsoleRows -Rows $Rows -Text $Text)) {
        if ($r.PSObject.BaseObject -is [ComponentModel.INotifyPropertyChanged]) { $list.Add($r.PSObject.BaseObject) }
        else { $list.Add($r) }
    }
    , $list.ToArray()
}

# The rest of the module, one file per subject (they define functions only).
foreach ($part in 'ImageUpkeep.ps1', 'DeploySettingsPage.ps1', 'ShareProbe.ps1') { . ([IO.Path]::Combine($PSScriptRoot, 'ConsoleData', $part)) }

Export-ModuleMember -Function Format-ImageRelease, Test-VirtualMachineModel, Get-ImageFreshness, Select-ConsoleRows, Get-ListFilterSource, Join-ContentPath, Get-ConsoleConfig, Save-ConsoleConfig, Initialize-ContentRoot, Test-ContentRoot,
    Write-ConsoleNote, Get-ImageList, Get-DriverCatalog, Repair-DriverCatalogModels, Get-DriverCatalogRows, Save-DriverCatalog, Import-DriverPack, Get-DriverPackMaker,
    Get-DeploySettings, Save-DeploySettings,
    Get-UncRoot, Test-ExampleShare, Get-DeploySettingsView, Get-SharePasswordState, Get-SharePassword, Get-DeploySettingsProblems, Save-DeploySettingsPage, Get-ShareErrorText, Test-ShareConnection,
    Get-DeploymentLogs, Get-DeploymentHistoryRows, Set-DashboardRowDisplay, Get-ImageLogPath,
    Update-ContentTools, Test-ImageName,
    Get-AnswerFilePath, Get-AnswerFileIssues, Get-AnswerFileRows, Get-ImageUsage,
    Get-NewAnswer, Test-SavedPassword, Save-AnswerFromEditor, Split-JoinAccount, Get-DomainJoinProblem, Get-ApplicationList, New-Application,
    Get-TaskUsage, Get-TaskList, Get-LibraryRows, Save-Task, Remove-LibraryItem,
    Get-ImageVersionRows, Remove-ImageVersions, Get-ImageVersionArguments, Get-ImageCheckArguments,
    Get-ImageEditions,
    Get-UpdateKB, Get-UpdatePackageRows, Get-BuildUpdate, Set-BuildUpdateResult, Get-ImageServicingHistory, Get-ImageInstalledKBs, Add-ImageServicingRecord, Get-ImageUpdateArguments,
    Get-ApplicationUsage, Save-Application,
    Get-AnswerFileDeleteCheck, Remove-AnswerFile,
    Get-VMCaptureArguments, Get-CaptureSaveFolderProblem
