# What a USB stick's DEPLOY partition needs so it deploys offline: the chosen answer files, the image each one
# names (its pinned version when it has one), the drivers, applications and tasks they use, and config.
# Used by New-DeploymentMedia.ps1 and the console's Media tab. PowerShell 5.1 compatible.

Import-Module (Join-Path $PSScriptRoot 'AnswerFile.psm1')
Import-Module (Join-Path $PSScriptRoot 'ImageVersions.psm1')
Import-Module (Join-Path $PSScriptRoot 'SecretVault.psm1')  # Get-TemplatePasswordProblems
Import-Module (Join-Path $PSScriptRoot 'Format.psm1')     # Format-ByteSize
Import-Module (Join-Path $PSScriptRoot 'MicrosoftImage.psm1')   # Get-MicrosoftEditionLabel

function Get-MediaBuildMode {
    # Interpret the existing CLI switches before the builder opens a password file or touches a disk.
    param([Parameter(Mandatory)][ValidateSet('Usb', 'Wim')][string]$Target, [Parameter(Mandatory)][System.Collections.IDictionary]$Options)
    if ($Target -eq 'Wim') {
        $usbOnly = @('UsbDiskNumber', 'UsbDiskUniqueId', 'UsbDiskFingerprint', 'Templates', 'DriverPacks', 'NoDriverPacks', 'UpdateOnly', 'ContentFromShare', 'Force', 'VerifyContent')
        foreach ($name in $usbOnly) {
            if ($Options.Keys -contains $name) { throw "-$name is only for -Target Usb." }
        }
        # ContentSource also supplies optional WinPE drivers to a network build.
        return 'Network'
    }
    if ($Options.Keys -contains 'OutputPath') { throw '-OutputPath is only for -Target Wim.' }
    if ($Options.ContentFromShare -and $Options.ContentSource) { throw 'Pass -ContentFromShare or -ContentSource, not both.' }
    if ($Options.Templates -and -not $Options.ContentSource) { throw '-Templates needs -ContentSource.' }
    if (($Options.DriverPacks -or $Options.NoDriverPacks) -and -not $Options.ContentSource) { throw '-DriverPacks and -NoDriverPacks need -ContentSource.' }
    if ($Options.DriverPacks -and $Options.NoDriverPacks) { throw 'Pass -DriverPacks or -NoDriverPacks, not both.' }
    if ($Options.VerifyContent -and -not ($Options.UpdateOnly -and $Options.ContentSource)) { throw '-VerifyContent needs an offline USB update.' }
    if ($Options.ContentFromShare) { return 'ShareUsb' }
    if ($Options.ContentSource) { return 'OfflineUsb' }
    'BootOnlyUsb'
}

function ConvertTo-MediaRelative([string]$Path) {
    ($Path -replace '/', '\') -replace '^\\+|\\+$', ''
}

function Split-MediaPath([string]$Path) {
    # Folder and base name of a content path with backslashes, the same on Windows and in tests off Windows.
    $rel = ConvertTo-MediaRelative $Path
    $dir = ''
    $leaf = $rel
    if ($rel -match '^(.*)\\([^\\]*)$') { $dir = $Matches[1]; $leaf = $Matches[2] }
    $base = $leaf -replace '\.[^.]*$', ''
    if (-not $base) { $base = $leaf }
    New-Object PSObject -Property @{ Dir = $dir; Base = $base }
}

function Join-MediaRelative([string[]]$Parts) {
    @($Parts | Where-Object { $_ }) -join '\'
}

function Test-MediaRooted([string]$Path) {
    # Y:\... or \\server\... (read at deploy time), also when the tests run off Windows.
    [IO.Path]::IsPathRooted($Path) -or $Path -match '^([A-Za-z]:|\\\\)'
}

function Test-MediaWithin([string]$Path, [string[]]$Folders) {
    # True when $Path is inside one of $Folders (not equal to it).
    foreach ($f in $Folders) { if ($Path.StartsWith("$f\", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $false
}

function Get-MediaSecretExcludes {
    <#
    .SYNOPSIS
        What a stick never gets as plain text: config\secrets, and the share account's password file named in the
        content root's deploy-settings.json when it is kept somewhere else (the old default was config\share.cred).
        WinPE gets that password from the boot image instead (encrypted, see New-DeploymentMedia.ps1).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot)
    $out = @('config\secrets')
    $settings = Join-ContentPath $ContentRoot 'config\deploy-settings.json'
    $s = if (Test-Path -LiteralPath $settings) { try { Get-Content -Raw -LiteralPath $settings | ConvertFrom-Json } catch { $null } } else { $null }
    $pf = if ($s -and $s.share -and $s.share.PSObject.Properties['passwordFile']) { ConvertTo-MediaRelative "$($s.share.passwordFile)".Trim() } else { '' }
    if ($pf -and -not (Test-MediaRooted $pf) -and -not (Test-MediaWithin $pf @('config\secrets'))) { $out += $pf }
    $out
}

function Read-MediaAnswer {
    # What one answer file puts on the stick (its image, language packs, driver, application and task folders) and
    # its problems and notes. Get-MediaContent adds these up; Get-MediaAnswerChoices reads one per row.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Name, [bool]$PickPacks, [string[]]$Packs, [hashtable]$ReadCache)
    $packs = @($Packs | Where-Object { $_ })
    $folders = @(); $files = @(); $problems = @(); $notes = @(); $driverRoots = @(); $packsCopied = @(); $row = $null
    $out = { [pscustomobject]@{ Row = $row; Folders = $folders; Files = $files; Problems = $problems; Notes = $notes; DriverRoots = $driverRoots; PacksCopied = $packsCopied } }
    $folder = 'Templates'
    $path = Join-ContentPath $ContentRoot "$folder\$name.xml"
    if (-not (Test-Path -LiteralPath $path)) { $problems += "Template $name is not in $ContentRoot\$folder."; return (& $out) }
    $files += "$folder\$name.xml"
    $a = $null
    try { $a = Read-AnswerFile -Path $path -SkipValidation -ReadCache $ReadCache } catch { $problems += "Template $name can't be read: $($_.Exception.Message)" }
    if (-not $a) { return (& $out) }

    $image = "$($a.ImageFile)"
    $size = [int64]0
    if ($a.ImageSource -eq 'Microsoft') {
        # Nothing to copy: Windows is downloaded from Microsoft at deploy.
        $image = "$(Get-MicrosoftEditionLabel $a.ImageEdition) (Microsoft)"
        $notes += "Template $name downloads Windows from Microsoft at deploy (about 5 GB): each PC needs internet in WinPE."
    }
    elseif (-not $image) { $problems += "Template $name names no image. Choose one on its Image page." }
    elseif (Test-MediaRooted $image) {
        $notes += "Template $name reads its image from $image, which is not copied: the PC needs that path at deploy time."
    } else {
        $file = $null
        $current = Join-ContentPath $ContentRoot $image
        $sp = Split-MediaPath $image
        if ($a.ImageVersion) {
            # A pinned answer file deploys the copy in Images\Previous\<name>_<version>; copy that whole folder.
            $pinned = $null
            try { $pinned = Get-ImageVersionPath -ImagePath $current -Version $a.ImageVersion }
            catch { $problems += "Template $name uses image $image version $($a.ImageVersion): $($_.Exception.Message)" }
            if ($pinned) {
                $folders += Join-MediaRelative $sp.Dir, 'Previous', "$($sp.Base)_$($a.ImageVersion)"
                $file = Get-ImageFileItem -ImagePath $pinned
                if ($file) { $size = $file.Length }
            }
        } else {
            $file = Get-ImageFileItem -ImagePath $current
            if ($file) { $files += Join-MediaRelative $sp.Dir, $file.Name; $size = $file.Length }
            else { $problems += "Template $name uses image $image, which is not in $ContentRoot. Capture it or pick another image on the template's Image page." }
            if (Test-Path -LiteralPath (Join-Path (Split-Path $current -Parent) "$($sp.Base).updates.json")) {
                $files += Join-MediaRelative $sp.Dir, "$($sp.Base).updates.json"
            }
        }
        if ($file) {
            try { Assert-ImageCheckPassed -ImagePath $file.FullName }
            catch { $problems += "Template $name : $($_.Exception.Message)" }
            # The deploy applies the image right after erasing the disk, with no full check of its own: say when it never
            # passed one (an older capture, an imported or hand-copied file). A warning only, the build goes on.
            $check = try { Get-ImageCheckText -ImagePath $file.FullName } catch { '' }
            if ($check -and $check -notlike 'Checked *') { $notes += "Template $name uses image $image ($($check.ToLowerInvariant())): run Images > Check image before deploying it." }
        }
    }
    $row = [pscustomobject]@{ Name = $name; Image = $image; Version = $a.ImageVersion; Size = $size }
    # Language packs the answer file adds at deploy (LanguagePacks\<tag>).
    foreach ($lang in @($(if ($a.PSObject.Properties['LanguagePacks']) { $a.LanguagePacks }) | Where-Object { $_ })) {
        $lpDir = "LanguagePacks\$lang"
        if (Test-Path -LiteralPath (Join-ContentPath $ContentRoot $lpDir)) { $folders += $lpDir }
        else { $notes += "Template $name adds language $lang, but $ContentRoot\$lpDir is not there: put that language's .cab files in it." }
    }

    # The deploy wizard offers every application in the library, so copy the whole folder, not only this file's.
    # The task library is small (scripts), so it goes whole too.
    $taskDir = if ($a.PSObject.Properties['TaskLocation']) { $a.TaskLocation } else { 'Tasks' }
    foreach ($dir in @($a.DriverRoot, $a.AppLocation, $taskDir)) {
        if (-not $dir) { continue }
        if (Test-MediaRooted $dir) { $notes += "Template $name reads $dir at deploy time; it is not copied."; continue }
        if ($dir -eq $a.DriverRoot) { $driverRoots += ConvertTo-MediaRelative $dir }
        if ($pickPacks -and $dir -eq $a.DriverRoot) {
            # Only the chosen packs; PCs whose pack is left off get the maker fallback if it is on, else inbox drivers.
            foreach ($p in $packs) {
                $packDir = Join-MediaRelative $dir, $p
                if (Test-Path -LiteralPath (Join-ContentPath $ContentRoot $packDir)) { $folders += $packDir; $packsCopied += $p }
            }
            continue
        }
        if (Test-Path -LiteralPath (Join-ContentPath $ContentRoot $dir)) { $folders += $dir }
    }
    & $out
}

function Get-MediaContent {
    <#
    .SYNOPSIS
        The folders and files to copy from a content root to a USB stick for the given answer files (all of them
        when none are named). Problems are things that would make the stick fail at deploy time; the build stops
        on them before the stick is erased. Paths in Folders and Files are relative to the content root.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string[]]$AnswerFiles,
        # Driver catalog paths to copy (Get-MediaDriverPacks). Not passed: the whole driver folder. Empty: no driver packs.
        [AllowEmptyCollection()][string[]]$DriverPacks
    )
    $pickPacks = $PSBoundParameters.ContainsKey('DriverPacks')
    $packsCopied = @()
    $packs = @($DriverPacks | ForEach-Object { ConvertTo-MediaRelative $_ } | Where-Object { $_ } | Select-Object -Unique)
    $all = @(Get-AnswerFileNames -ContentRoot $ContentRoot)
    $names = @(if ($AnswerFiles) { $AnswerFiles } else { $all })
    # Plain arrays: everything is added with +=, and paths are deduplicated at the end.
    $folders = @(); $files = @(); $problems = @(); $notes = @(); $rows = @(); $driverRoots = @()

    if (-not $all) { $problems += "There are no templates in $(Get-TemplateFolder -Root $ContentRoot). Create one on the Templates tab: it says which image the stick deploys." }
    elseif (-not $names) { $problems += 'Choose at least one template to put on the USB stick.' }

    # Always: settings, driver catalog and the tools (never the password files).
    # Drivers\_WinPE: drivers WinPE itself loads at start (drvload), whichever driver packs are picked.
    foreach ($dir in 'config', 'Tools', 'Drivers\_WinPE') { if (Test-Path -LiteralPath (Join-ContentPath $ContentRoot $dir)) { $folders += $dir } }

    foreach ($name in $names) {
        $r = Read-MediaAnswer -ContentRoot $ContentRoot -Name $name -PickPacks $pickPacks -Packs $packs
        $folders += $r.Folders; $files += $r.Files; $problems += $r.Problems; $notes += $r.Notes
        $driverRoots += $r.DriverRoots; $packsCopied += $r.PacksCopied
        if ($r.Row) { $rows += $r.Row }
    }

    # Same path once, in the order first seen; a folder already copied whole covers the files and folders inside it.
    $folders = @($folders | ForEach-Object { ConvertTo-MediaRelative $_ } | Where-Object { $_ } | Select-Object -Unique)
    $files = @($files | ForEach-Object { ConvertTo-MediaRelative $_ } | Where-Object { $_ } | Select-Object -Unique)
    $outer = $folders
    $folders = @($folders | Where-Object { -not (Test-MediaWithin $_ $outer) })
    $files = @($files | Where-Object { -not (Test-MediaWithin $_ $outer) })

    if ($pickPacks -and $names) {
        $copied = @($packsCopied | Select-Object -Unique).Count
        $notes += $(if ($copied) { "Driver packs on this stick: $copied. Other models get their maker's fallback pack if it is on the stick, otherwise Windows inbox drivers." }
                    else { 'No driver packs on this stick: PCs get Windows inbox drivers only.' })
    }
    # Password files (config\secrets: join, share and Administrator passwords, the answer file key) never go on the
    # stick: a lost stick would give them away. WinPE uses the passwords encrypted in the answer files instead.
    $exclude = @(Get-MediaSecretExcludes -ContentRoot $ContentRoot)
    if ($names -and (Test-Path -LiteralPath (Join-ContentPath $ContentRoot 'config\secrets'))) {
        $notes += 'Password files (config\secrets) are not copied to the stick. The templates carry their passwords encrypted, and WinPE decrypts them with the key the build puts in boot.wim.'
    }
    [pscustomobject]@{
        AnswerFiles = $rows
        Folders     = $folders
        Files       = $files
        Exclude     = $exclude
        # Driver folders on the stick (relative), where the build packs each driver pack into one file.
        DriverRoots = @($driverRoots | Where-Object { $_ } | Select-Object -Unique)
        Problems    = $problems
        Notes       = $notes
    }
}

function Get-MediaAnswerChoices {
    # One row per answer file for the Media tab's list: name, the image it deploys, and that image's size.
    param([Parameter(Mandatory)][string]$ContentRoot, [hashtable]$ReadCache)
    # Each answer file is read once (Read-MediaAnswer), without looking for the answer files and shared folders again.
    foreach ($name in Get-AnswerFileNames -ContentRoot $ContentRoot) {
        $c = Read-MediaAnswer -ContentRoot $ContentRoot -Name $name -ReadCache $ReadCache
        $r = $c.Row
        $image = if (-not $r) { '(unreadable)' } elseif (-not $r.Image) { '(no image)' } elseif ($r.Version) { "$($r.Image) version $($r.Version)" } else { $r.Image }
        $size = if ($r -and $r.Size) { " ($(Format-ByteSize $r.Size))" } else { '' }
        $state = if ($c.Problems) { "  - $($c.Problems[0])" } else { '' }
        [pscustomobject]@{ Name = $name; Label = "$name  ->  $image$size$state"; Ready = -not $c.Problems }
    }
}

function Get-MediaDriverPacks {
    <#
    .SYNOPSIS
        One row per driver pack folder the catalog (config\driver-catalog.json) points to, for the Media tab's
        driver pack list: the catalog path, the models that use it, whether it is a maker fallback, and its size.
        Folders the catalog doesn't name are left out, since no PC would get them.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$DriverRoot = 'Drivers'
    )
    $catalogPath = Join-ContentPath $ContentRoot 'config\driver-catalog.json'
    if (-not (Test-Path -LiteralPath $catalogPath)) { return }
    $catalog = Get-Content -Raw -Path $catalogPath | ConvertFrom-Json
    $byPath = [ordered]@{}
    $add = {
        param([string]$Path, [string]$Model, [bool]$Fallback)
        $key = ConvertTo-MediaRelative $Path
        if (-not $key) { return }
        if (-not $byPath.Contains($key.ToLowerInvariant())) {
            $byPath[$key.ToLowerInvariant()] = [pscustomobject]@{ Path = $key; Maker = ''; Models = @(); Fallback = $false }
        }
        $row = $byPath[$key.ToLowerInvariant()]
        if ($Model -and $Model -notin $row.Models) { $row.Models += $Model }
        if ($Fallback) { $row.Fallback = $true }
    }
    foreach ($e in @($catalog.entries)) {
        if (-not $e.path) { continue }
        $model = @($e.model, $e.modelPattern, $(if ($e.sku) { "SKU $($e.sku)" }), $(if ($e.machineType) { "type $($e.machineType)" })) |
            Where-Object { $_ } | Select-Object -First 1
        & $add $e.path $model $false
        $byPath[(ConvertTo-MediaRelative $e.path).ToLowerInvariant()].Maker = $e.maker
    }
    if ($catalog.fallbacks) {
        foreach ($p in $catalog.fallbacks.PSObject.Properties) {
            if (-not $p.Value) { continue }
            & $add $p.Value '' $true
            $byPath[(ConvertTo-MediaRelative $p.Value).ToLowerInvariant()].Maker = $p.Name
        }
    }
    # Sizes: each existing folder that is not inside another listed one is walked once, and every file counts for each
    # listed folder it is in, so a pack inside another pack (Dell and Dell\Latitude 5521) is not read twice.
    $sizes = @{}
    $existing = @(foreach ($row in $byPath.Values) {
        if (Test-Path -LiteralPath (Join-ContentPath $ContentRoot (Join-MediaRelative $DriverRoot, $row.Path))) { $row.Path }
    })
    foreach ($path in $existing) { $sizes[$path.ToLowerInvariant()] = [int64]0 }
    foreach ($path in $existing) {
        $key = $path.ToLowerInvariant()
        if (@($existing | Where-Object { $key.StartsWith("$($_.ToLowerInvariant())\") }).Count) { continue }
        $full = Join-ContentPath $ContentRoot (Join-MediaRelative $DriverRoot, $path)
        $base = (Get-Item -LiteralPath $full).FullName.TrimEnd('\', '/')
        # .NET enumeration: several times faster than Get-ChildItem -Recurse on a share (the Media tab opened slowly).
        $files = try { @([IO.DirectoryInfo]::new($base).EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) }
                 catch { @(Get-ChildItem -LiteralPath $full -Recurse -File -ErrorAction SilentlyContinue) }
        foreach ($file in $files) {
            # The file's folder relative to the driver root, then each folder above it up to this one.
            $rel = $key + $file.DirectoryName.Substring($base.Length).Replace('/', '\').ToLowerInvariant()
            while ($rel.Length -ge $key.Length) {
                if ($sizes.ContainsKey($rel)) { $sizes[$rel] += $file.Length }
                $cut = $rel.LastIndexOf('\')
                if ($cut -lt 0) { break }
                $rel = $rel.Substring(0, $cut)
            }
        }
    }
    foreach ($row in $byPath.Values) {
        $exists = $sizes.ContainsKey($row.Path.ToLowerInvariant())
        $size = if ($exists) { [int64]$sizes[$row.Path.ToLowerInvariant()] } else { [int64]0 }
        $what = @($row.Models | Where-Object { $_ }) -join ', '
        if ($row.Fallback) { $what = (@("$($row.Maker) fallback for unlisted models") + @($row.Models)) -join ', ' }
        # A maker fallback with no folder is left out: there is nothing to copy, and the deploy gives unlisted
        # models the WinPE driver packs on the stick instead (Find-WinPEFallbackPack).
        if ($row.Fallback -and -not $exists) { continue }
        $state = if (-not $exists) { '  - folder missing, nothing to copy' } else { "  ($(Format-ByteSize $size))" }
        [pscustomobject]@{
            Path     = $row.Path
            Maker    = $row.Maker
            Models   = $row.Models
            Fallback = $row.Fallback
            Exists   = $exists
            Size     = $size
            Label    = "$($row.Path)  ->  $what$state"
        }
    }
}

function Get-StickContentChoice {
    <#
    .SYNOPSIS
        What a stick this tool built holds, to update it with the same content: the template names in its
        Templates folder, and the driver pack paths (Maker\Model) in its Drivers folder, as a folder or as the
        one-file <Model>.wim. $null for a list that can't be read. OldTemplateFolder: the stick has no Templates folder
        but the one used before 2026-12-13 (AnswerFiles), which nothing reads any more.
    #>
    param([Parameter(Mandatory)][string]$StickRoot)
    $answers = Get-TemplateFolder -Root $StickRoot
    $names = @(if ([IO.Directory]::Exists($answers)) {
        [IO.Directory]::GetFiles($answers, '*.xml') | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) } | Sort-Object
    })
    $drivers = [IO.Path]::Combine($StickRoot, 'Drivers')
    $packs = @(if ([IO.Directory]::Exists($drivers)) {
        foreach ($maker in [IO.Directory]::GetDirectories($drivers)) {
            $m = [IO.Path]::GetFileName($maker)
            foreach ($d in [IO.Directory]::GetDirectories($maker)) { "$m\$([IO.Path]::GetFileName($d))" }
            foreach ($w in [IO.Directory]::GetFiles($maker, '*.wim')) { "$m\$([IO.Path]::GetFileNameWithoutExtension($w))" }
        }
    })
    $oldFolder = -not [IO.Directory]::Exists($answers) -and [IO.Directory]::Exists([IO.Path]::Combine($StickRoot, 'AnswerFiles'))
    [pscustomobject]@{ AnswerFiles = $names; DriverPacks = @($packs | Sort-Object -Unique); OldTemplateFolder = $oldFolder }
}

function Test-NetworkStick {
    # A "WinPE only" stick (New-DeploymentMedia -ContentFromShare): DEPLOY holds network-stick.json and no Images
    # folder, so WinPE loads the answer files, images, drivers and apps from the share in the deploy settings.
    param([Parameter(Mandatory)][string]$StickRoot)
    [IO.File]::Exists([IO.Path]::Combine($StickRoot, 'network-stick.json')) -and -not [IO.Directory]::Exists([IO.Path]::Combine($StickRoot, 'Images'))
}

function Get-ReimageSourceStamp {
    # Pin the exact share template and the resolved image while WinPE or an agent is being prepared.
    param([string]$Share, [string]$Name)
    if (-not $Name -or [IO.Path]::GetFileName($Name) -ne $Name) { throw 'Invalid template name.' }
    $path = [IO.Path]::Combine((Get-TemplateFolder -Root $Share), "$Name.xml")
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
    $answer = Read-AnswerFile -Path $path
    # Windows from Microsoft: no image file on the share to pin.
    if ($answer.ImageSource -eq 'Microsoft') { return "$hash|Microsoft|$($answer.ImageEdition)" }
    $image = Join-ContentPath $Share $answer.ImageFile
    if ($answer.ImageVersion) { $image = Get-ImageVersionPath -ImagePath $image -Version $answer.ImageVersion }
    $key = Get-ImageFileKey $image
    if (-not $key) { throw "Cannot read the image for template $Name on $Share." }
    Assert-ImageCheckPassed -ImagePath $image -Key $key
    "$hash|$key"
}

function Get-NetworkStickProblems {
    <#
    .SYNOPSIS
        What stops a WinPE-only stick from deploying, checked before the stick is erased, one short line each.
        Settings: the content root's deploy-settings.json. ShareAnswerFiles: the answer file names on the share;
        -ShareUnreachable when this PC can't read the share (that alone does not stop the build: the deploy uses
        the share account, which this PC may not).
    #>
    param([Parameter(Mandatory)]$Settings, [AllowNull()][AllowEmptyCollection()][string[]]$ShareAnswerFiles, [switch]$ShareUnreachable)
    $problems = @(Get-DeployShareProblems -Settings $Settings -Why 'A WinPE-only stick loads everything from there.')
    if ($problems) { $problems; return }
    $share = "$($Settings.share.path)".Trim()
    if (-not $ShareUnreachable -and -not @($ShareAnswerFiles | Where-Object { $_ }).Count) {
        "$share has no template (Templates\*.xml), so the stick would have nothing to deploy."
    }
}

function Assert-TemplatePasswords {
    <#
    .SYNOPSIS
        What the stick build does with Get-TemplatePasswordProblems' list. Templates copied onto the stick must open by
        themselves: a problem there stops the build. For a WinPE-only stick or the network boot image every template on
        the share is checked: one old template there only warns (WinPE asks for its passwords), it never blocks the build.
    #>
    param([AllowEmptyCollection()][string[]]$Problems, [switch]$FromShare)
    $Problems = @($Problems | Where-Object { $_ })
    if (-not $Problems) { return }
    if ($FromShare) { foreach ($p in $Problems) { Write-Warning "$p Then deploy again; no rebuild needed." }; return }
    throw ($Problems -join [Environment]::NewLine)
}

function Get-TemplatePasswordProblems {
    <#
    .SYNOPSIS
        One line per template password that WinPE could not use without asking: not saved in the template, saved
        with another key, or not readable with this key. Key is the answer file key the build puts in boot.wim (the
        console's content root, ContentRoot here). Folder holds the templates the stick deploys (the content root's,
        or the share's for a WinPE-only stick); Names limits the check to those templates. A template that can't be
        read is left to the other checks. Wrap the call in @().
    #>
    # SharePath: the share whose own key the build also puts in boot.wim (Get-ShareAnswerKey), so its templates open.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Folder, [string[]]$Names, [string]$SharePath)
    if (-not [IO.Directory]::Exists($Folder)) { return }
    $keys = @(@((Get-AnswerKey -ContentRoot $ContentRoot), (Get-ShareAnswerKey -SharePath $SharePath)) | Where-Object { $_ })
    $ids = @($keys | ForEach-Object { Get-AnswerKeyId $_ })
    $id = if ($ids) { $ids -join ', ' } else { '' }
    $files = if ($Names) { @($Names | ForEach-Object { [IO.Path]::Combine($Folder, "$_.xml") }) } else { @([IO.Directory]::GetFiles($Folder, '*.xml') | Sort-Object) }
    foreach ($f in $files) {
        $name = [IO.Path]::GetFileNameWithoutExtension($f)
        $a = try { Read-AnswerFile -Path $f -SkipValidation } catch { $null }
        if (-not $a) { "Cannot read template $name. Check the file and permissions."; continue }
        foreach ($s in @(Get-AnswerSecrets -Answer $a)) {
            $why = if (-not (Test-AnswerPasswordText $s.Encrypted)) { 'is not saved in it' }
                elseif ($ids -notcontains ($s.Encrypted -split ':')[1]) { "was saved with another key ($(($s.Encrypted -split ':')[1]), this console has $(if ($id) { $id } else { 'none' }))" }
                else { try { $null = Unprotect-AnswerPassword -Value $s.Encrypted -Key (Select-AnswerKey -Value $s.Encrypted -Keys $keys); $null } catch { "can't be read ($($_.Exception.Message))" } }
            if ($why) { "Template ${name}: the $($s.Label) $why, so WinPE would ask for it at every deploy. Open the template in Templates, type the password again and Save." }
        }
    }
}

function Test-MediaBootFile([string]$Path) {
    # A partial ADK copy can have a valid file name and DOS header. Check that
    # the PE section table and all nonempty raw sections fit in the file.
    $reader = $null
    try {
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
        $stream = $reader.BaseStream
        if ($reader.ReadUInt16() -ne 0x5a4d) { return $false }
        $stream.Position = 60
        $pe = $reader.ReadUInt32()
        if ($pe -lt 64 -or $pe + 24 -gt $stream.Length) { return $false }
        $stream.Position = $pe
        if ($reader.ReadUInt32() -ne 0x4550) { return $false }
        $stream.Position = $pe + 6
        $count = $reader.ReadUInt16()
        $stream.Position = $pe + 20
        $sections = $pe + 24 + $reader.ReadUInt16()
        if ($count -lt 1 -or $count -gt 96 -or $sections + 40 * $count -gt $stream.Length) { return $false }
        $hasData = $false
        for ($i = 0; $i -lt $count; $i++) {
            $stream.Position = $sections + $i * 40 + 16
            $size = $reader.ReadUInt32()
            $offset = $reader.ReadUInt32()
            if (-not $size) { continue }
            if ($offset -lt $sections + 40 * $count -or [int64]$offset + $size -gt $stream.Length) { return $false }
            $hasData = $true
        }
        $hasData
    } catch { $false }
    finally { if ($reader) { $reader.Dispose() } }
}

function Test-MediaBootFiles {
    <#
    .SYNOPSIS
        Stops the build when copype's boot files are missing or cut short.
    #>
    param([Parameter(Mandatory)][string]$MediaDir)
    foreach ($path in [IO.Path]::Combine($MediaDir, 'EFI', 'Boot', 'bootx64.efi'), [IO.Path]::Combine($MediaDir, 'bootmgr.efi')) {
        if (-not (Test-MediaBootFile $path)) { throw "Missing or incomplete boot file $path. Check the Windows ADK WinPE add-on." }
    }
}

Export-ModuleMember -Function Get-ReimageSourceStamp, Test-MediaBootFiles, Get-MediaBuildMode, Get-MediaSecretExcludes, Get-MediaContent, Get-MediaAnswerChoices, Get-MediaDriverPacks, Assert-TemplatePasswords, Get-StickContentChoice, Test-NetworkStick, Get-NetworkStickProblems,
    Get-TemplatePasswordProblems
