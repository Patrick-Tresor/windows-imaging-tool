# Data layer for the admin console: reads and writes the content root (Images, Drivers, config, Logs).
# No UI code here, so it can be tested without Windows.

$script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'AnswerFile.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'ImageVersions.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'AppPack.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'TaskPack.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'SecretVault.psm1') -Force
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'JsonFile.psm1') -Force

function Get-ConsoleConfigPath {
    $base = if ($env:APPDATA) { $env:APPDATA } else { Join-Path $HOME '.config' }
    Join-ContentPath $base 'ImagingConsole\console.json'
}

function Get-ConsoleConfig {
    $path = Get-ConsoleConfigPath
    if (Test-Path $path) { return Get-Content -Raw $path | ConvertFrom-Json }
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
    foreach ($dir in 'Images', 'Drivers', 'config', 'config\secrets', 'Logs', 'Tools', 'AnswerFiles', 'Applications', 'Tasks', 'Updates', 'LanguagePacks') {
        New-Item -ItemType Directory -Path (Join-ContentPath $Path $dir) -Force | Out-Null
    }
    foreach ($file in 'driver-catalog.json', 'deploy-settings.json') {
        $dest = Join-ContentPath $Path "config\$file"
        if (-not (Test-Path $dest)) { Copy-Item (Join-ContentPath $script:RepoRoot "config\$file") $dest }
    }
    $sample = Join-ContentPath $Path 'AnswerFiles\Default.xml'
    if (-not @(Get-ChildItem (Join-Path $Path 'AnswerFiles') -Filter *.xml).Count) {
        Copy-Item (Join-ContentPath $script:RepoRoot 'config\answer-files\Default.xml') $sample
    }
    Update-ContentTools -ContentRoot $Path
}

function Update-ContentTools {
    # Tools\ holds scripts run on the reference machine from the share, so it is always refreshed from the repo.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $dest = Join-Path $ContentRoot 'Tools'
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item (Join-ContentPath $script:RepoRoot 'src\Prepare-Reference.ps1') $dest -Force
}

function Test-ContentRoot {
    param([string]$Path)
    $Path -and (Test-Path (Join-Path $Path 'Images')) -and (Test-Path (Join-ContentPath $Path 'config\driver-catalog.json'))
}

#region Images

# An image is old when its last update (or its capture, when it was never updated) is more than this many days ago:
# Microsoft ships a cumulative update every month (Patrick, 2026-12-01).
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

function Get-ImageList {
    param([Parameter(Mandatory)][string]$ContentRoot, [datetime]$Now = (Get-Date))
    $dir = Join-Path $ContentRoot 'Images'
    $files = Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.wim', '.esd' }
    foreach ($f in $files) {
        $parts = @(Get-ImageFileItem -ImagePath $f.FullName)
        $indexes = ''
        if (Get-Command Get-WindowsImage -ErrorAction SilentlyContinue) {
            try {
                $indexes = (Get-WindowsImage -ImagePath $f.FullName -ErrorAction Stop |
                    ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" }) -join '; '
            } catch { $indexes = '(could not read image)' }
        }
        $last = @(Get-ImageServicingHistory -ImagePath $f.FullName) | Select-Object -Last 1
        $fresh = Get-ImageFreshness -LastUpdated $(if ($last) { "$($last.date)" }) -Captured $f.LastWriteTime -Now $Now
        [pscustomobject]@{
            Name     = $f.Name
            SizeGB   = [Math]::Round((($parts | Measure-Object Length -Sum).Sum) / 1GB, 2)
            Modified = $f.LastWriteTime
            Indexes  = $indexes
            Versions = @(Get-ImageVersions -ImagePath $f.FullName).Count
            Updated  = (@($(if ($last) { '{0} ({1})' -f $last.date, ((@($last.packages | Where-Object result -eq 'Installed').package | Select-Object -Unique | ForEach-Object { Get-UpdateKB $_ }) -join ', ') }), $fresh.Text) | Where-Object { $_ }) -join ', '
            UpdatedDetail = $fresh.Detail
            UpdatedWarn   = $fresh.Warn
            FullName = $f.FullName
        }
    }
}

#endregion

#region Driver catalog

function Get-DriverCatalog {
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-Content -Raw (Join-ContentPath $ContentRoot 'config\driver-catalog.json') | ConvertFrom-Json
}

# The example rows the repo's driver-catalog.json used to seed every new content root with (Patrick, 2026-11-11:
# "remove all the demo driver"). Remove-SampleDriverEntries takes them out of existing content roots. The
# Microsoft Corporation Virtual Machine row (inbox drivers only) goes too (Patrick, 2026-12-05: don't show it).
$script:SampleDriverEntries = @(
    'Microsoft Corporation|model|Virtual Machine|',
    'Dell|sku|0B0B|Dell\Latitude 5440', 'Dell|model|Latitude 5440|Dell\Latitude 5440',
    'Dell|modelPattern|OptiPlex 70*0*|Dell\OptiPlex 7000 Series',
    'HP|sku|8A86|HP\EliteBook 840 G9', 'HP|model|HP EliteBook 840 14 inch G9 Notebook PC|HP\EliteBook 840 G9',
    'Lenovo|machineType|21HD|Lenovo\ThinkPad T14 Gen 4', 'Lenovo|model|ThinkPad T14 Gen 4|Lenovo\ThinkPad T14 Gen 4'
)

function Remove-SampleDriverEntries {
    <#
    .SYNOPSIS
        Removes the example rows the content root was created with, only while their folder has no drivers (a pack
        downloaded or imported into that folder keeps its rows). Returns how many were removed.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot)
    $path = Join-ContentPath $ContentRoot 'config\driver-catalog.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    $keep = [Collections.Generic.List[object]]::new()
    $removed = 0
    foreach ($e in @($catalog.entries)) {
        $sample = $false
        foreach ($k in 'sku', 'machineType', 'model', 'modelPattern') {
            $props = @($e.PSObject.Properties | Where-Object { $_.Value -and $_.Name -in 'sku', 'machineType', 'model', 'modelPattern' })
            if ($props.Count -eq 1 -and $e.$k -and ("$($e.maker)|$k|$($e.$k)|$($e.path)" -in $script:SampleDriverEntries)) { $sample = $true }
        }
        if ($sample -and $e.path) {
            $full = Join-ContentPath $ContentRoot "Drivers\$($e.path)"
            if (@(Get-ChildItem -Path $full -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue).Count) { $sample = $false }
        }
        if ($sample) { $removed++ } else { $keep.Add($e) }
    }
    if ($removed) {
        $catalog.entries = @($keep)
        Save-JsonFile -Path $path -InputObject $catalog -Depth 5
    }
    $removed
}

function Merge-LenovoSkuEntries {
    <#
    .SYNOPSIS
        Fixes catalog entries keyed on a Lenovo's SystemSKU text (LENOVO_MT_20FR_BU_Think_FM_ThinkPad X1 Yoga 1st),
        which older versions wrote from the Unknown models report: the SKU becomes the machine type (20FR). When
        another Lenovo entry already covers that machine type, the old entry is removed, so one model is one row
        (Patrick, 2026-11-23). Such an entry also won over the downloaded pack at deploy (SKU is matched first), so
        the PC got inbox drivers only. Returns how many entries were changed or removed.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot)
    $path = Join-ContentPath $ContentRoot 'config\driver-catalog.json'
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    $entries = @($catalog.entries)
    $split = { param($v) @("$v" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim().ToUpperInvariant() } | Where-Object { $_ }) }
    $isOld = { param($e) $e.maker -eq 'Lenovo' -and "$($e.sku)".Trim() -match '^LENOVO_MT_[0-9A-Za-z]{4}' }
    if (-not @($entries | Where-Object { & $isOld $_ }).Count) { return 0 }
    $keep = [Collections.Generic.List[object]]::new()
    $changed = 0
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $e = $entries[$i]
        if (-not (& $isOld $e)) { $keep.Add($e); continue }
        $changed++
        $type = "$($e.sku)".Trim().Substring(10, 4).ToUpperInvariant()
        # Covered by another Lenovo entry for that machine type (the downloaded pack): this one goes. An entry with
        # a folder is only replaced by another entry with a folder.
        $others = @(for ($j = 0; $j -lt $entries.Count; $j++) { if ($j -ne $i -and -not (& $isOld $entries[$j])) { $entries[$j] } }) + @($keep)
        $covered = @($others | Where-Object {
            $_.maker -eq 'Lenovo' -and (& $split $_.machineType) -contains $type -and ($_.path -or -not $e.path)
        }).Count
        if ($covered) { continue }
        [void]$e.PSObject.Properties.Remove('sku')
        if (-not "$($e.machineType)".Trim()) { $e | Add-Member -NotePropertyName machineType -NotePropertyValue $type -Force }
        $keep.Add($e)
    }
    $catalog.entries = @($keep)
    Save-JsonFile -Path $path -InputObject $catalog -Depth 5
    $changed
}

function Get-DriverCatalogRows {
    # Flattens catalog entries into uniform rows for a grid, with a status column showing whether the folder is populated.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    foreach ($e in $catalog.entries) {
        $status = 'Inbox drivers only'
        if ($e.path) {
            $full = Join-ContentPath $ContentRoot "Drivers\$($e.path)"
            $infs = @(Get-ChildItem -Path $full -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue).Count
            $status = if (-not (Test-Path $full)) { 'Missing folder' } elseif ($infs -eq 0) { 'No .inf files' } else { "$infs drivers" }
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
    param([string]$Model, [string]$Source)
    $lines = [ordered]@{
        Dell   = '\b(dell|latitude|optiplex|precision|vostro|xps|inspiron|alienware)\b'
        HP     = '\b(hp|hewlett|elitebook|probook|zbook|elitedesk|prodesk|elite\s?one|elitepad|pro\s?one|z[0-9]+ g[0-9]+|sp[0-9]{5,6})\b'
        Lenovo = '\b(lenovo|thinkpad|thinkcentre|thinkstation|thinkbook|ideapad|ideacentre|yoga|legion)\b|^tp_'
    }
    $name = if ($Source) { [IO.Path]::GetFileName("$Source".TrimEnd('\', '/')) } else { '' }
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
        [string]$MachineType
    )
    $safeModel = $Model -replace '[\\/:*?"<>|]', '_'
    $relative = "$Maker\$safeModel"
    $dest = Join-ContentPath $ContentRoot "Drivers\$relative"
    New-Item -ItemType Directory -Path $dest -Force | Out-Null

    if (Test-Path $Source -PathType Container) {
        Copy-Item -Path (Join-Path $Source '*') -Destination $dest -Recurse -Force
    } elseif ($Source -like '*.cab') {
        & expand.exe $Source -F:* $dest | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "expand.exe failed on $Source" }
    } elseif ($Source -like '*.zip') {
        Expand-Archive -Path $Source -DestinationPath $dest -Force
    } else {
        throw 'Unsupported source. Use a folder, .cab or .zip. Extract vendor .exe packs first (HP: /e /s /f <folder>, Lenovo: /VERYSILENT /EXTRACT=YES /DIR=<folder>).'
    }

    $infs = @(Get-ChildItem -Path $dest -Filter *.inf -Recurse -File).Count
    if ($infs -eq 0) { Write-Warning "No .inf files found in $dest. The pack may still be compressed." }

    $rows = @(Get-DriverCatalogRows -ContentRoot $ContentRoot) + [pscustomobject]@{
        Maker = $Maker; Model = $Model; Sku = $Sku; MachineType = $MachineType; ModelPattern = $null; Path = $relative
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
    Join-ContentPath $ContentRoot "AnswerFiles\$Name.xml"
}

function Get-AnswerFileIssues {
    # Validation plus what Deploy-Image.ps1 would trip over on this content root: missing image,
    # applications or password files. Paths outside the content root are not checked.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)]$Answer)
    $a = $Answer
    @(Test-AnswerFile $a)
    $local = { param($p) $p -and -not [IO.Path]::IsPathRooted($p) -and -not $p.StartsWith('\\') -and $p -notmatch '^[A-Za-z]:' }
    if ((& $local $a.ImageFile) -and $a.ImageVersion -and (Test-ImageVersionName $a.ImageVersion)) {
        try { Get-ImageVersionPath -ImagePath (Join-ContentPath $ContentRoot $a.ImageFile) -Version $a.ImageVersion | Out-Null }
        catch { "Version $($a.ImageVersion) of $($a.ImageFile) is no longer in Images\Previous." }
    }
    elseif ((& $local $a.ImageFile) -and -not (Test-Path (Join-ContentPath $ContentRoot $a.ImageFile))) { "Image $($a.ImageFile) is not in the content root." }
    if (& $local $a.AppLocation) {
        foreach ($app in $a.Applications) {
            $appRoot = Join-ContentPath $ContentRoot $a.AppLocation
            if (-not (Test-Path (Join-ContentPath $ContentRoot "$($a.AppLocation)\$app\app.json"))) { "Application $app has no $($a.AppLocation)\$app\app.json."; continue }
            try {
                $def = Read-AppPack -AppRoot $appRoot -Name $app
                foreach ($p in Test-AppPack -Definition $def -Folder (Join-Path $appRoot $app) | Where-Object { $_ -notlike 'Warning:*' }) { "Application ${app}: $p" }
            } catch { "Application ${app}: $($_.Exception.Message)" }
        }
    }
    $taskLocation = if ($a.PSObject.Properties['TaskLocation'] -and $a.TaskLocation) { $a.TaskLocation } else { 'Tasks' }
    if (& $local $taskLocation) {
        $taskRoot = Join-ContentPath $ContentRoot $taskLocation
        foreach ($name in @($a.Tasks | Where-Object { $_.PSObject.Properties['Script'] -and $_.Script } | ForEach-Object Script | Select-Object -Unique)) {
            try {
                $def = Read-TaskPack -TaskRoot $taskRoot -Name $name
                foreach ($p in Test-TaskPack -Definition $def -Folder (Join-Path $taskRoot $name)) { "Task ${name}: $p" }
            } catch { "Task ${name}: $($_.Exception.Message)" }
        }
    }
    # Each password the deploy needs, encrypted in the answer file with this content root's key.
    $key = Get-AnswerKey -ContentRoot $ContentRoot
    foreach ($s in @(Get-AnswerSecrets -Answer $a)) {
        if ($s.Encrypted) {
            if (-not $key) { "$($s.Label) is encrypted, but config\secrets\answer-key.txt is missing: type it again in the editor."; continue }
            try { $null = Unprotect-AnswerPassword -Value $s.Encrypted -Key $key } catch { "$($s.Label) can't be decrypted ($($_.Exception.Message)): type it again in the editor." }
        }
        else { "$($s.Label) is not saved: type it in the editor." }
    }
}

function Get-AnswerFileRows {
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-ChildItem -Path (Join-Path $ContentRoot 'AnswerFiles') -Filter *.xml -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $row = [ordered]@{ Name = $_.BaseName; Mode = ''; Image = ''; Apps = ''; Joins = ''; Status = ''; Issues = @(); FullName = $_.FullName }
        try {
            $a = Read-AnswerFile -Path $_.FullName -SkipValidation
            $issues = @(Get-AnswerFileIssues -ContentRoot $ContentRoot -Answer $a)
            $row.Mode   = $a.Mode
            $row.Image  = if ($a.ImageVersion) { "$($a.ImageFile) (version $($a.ImageVersion))" } else { $a.ImageFile }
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
    $a = Read-AnswerFile -Path (Join-ContentPath $script:RepoRoot 'config\answer-files\Default.xml') -SkipValidation
    $a.Name = $Name
    $a.Path = $null
    $a.JoinPasswordFile = "config\secrets\$Name-join.txt"
    $a.AdminPasswordFile = "config\secrets\$Name-admin.txt"
    $a
}

function Test-SavedPassword {
    # True when a password is saved for this field, encrypted in the answer file. ContentRoot and RelativePath are
    # kept for the callers; plain password files are not read.
    param([Parameter(Mandatory)][string]$ContentRoot, [string]$RelativePath, [string]$Encrypted)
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
        return [pscustomobject]@{ Control = 'PwdJoin'; Message = "Type the join account's password in Password ($page). It is saved encrypted in the answer file." }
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
    if ($a.Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Answer file name '$($a.Name)' may only contain letters, digits, dot, dash and underscore." }
    $dest = Get-AnswerFilePath -ContentRoot $ContentRoot -Name $a.Name
    if ($IsNew -and (Test-Path $dest)) { throw "An answer file named $($a.Name) already exists." }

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
    if ($usage.ContainsKey($Name)) { throw "$Name is still in these answer files: $($usage[$Name] -join ', '). Remove it from them first." }
    $dir = Join-Path (Join-Path $ContentRoot $k.Folder) $Name
    if (-not (Test-Path (Join-Path $dir $k.Json))) { throw "$Name is not a $($k.What) folder." }
    Remove-Item $dir -Recurse -Force
}

#endregion

function Get-ApplicationUsage {
    # Application name -> names of the answer files that install it.
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -Keys { param($a) $a.Applications }
}

function Get-ApplicationList {
    # Applications\<name>\app.json folders, for the Apps and Tasks tab and the answer file editor's picker.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $root = Join-Path $ContentRoot 'Applications'
    $usage = Get-ApplicationUsage -ContentRoot $ContentRoot
    Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $row = [ordered]@{ Name = $_.Name; DisplayName = ''; Version = ''; Type = ''; Command = $null; Detection = ''; For = 'All PCs'; Download = ''
                           UsedBy = if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' }
                           Status = 'Ready'; Issues = @(); Definition = $null; FullName = $_.FullName }
        try {
            $d = Read-AppPack -AppRoot $root -Name $_.Name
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
        $leaf = if ($Source -and (Test-Path $Source -PathType Leaf)) { Split-Path $Source -Leaf } else { '' }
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
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -Keys { param($a) @($a.Tasks | Where-Object Script | ForEach-Object Script | Select-Object -Unique) }
}

function Get-TaskList {
    # Tasks\<name>\task.json folders, for the Apps and Tasks tab and the answer file editor's picker.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $root = Join-Path $ContentRoot 'Tasks'
    $usage = Get-TaskUsage -ContentRoot $ContentRoot
    Get-TaskPackNames -TaskRoot $root | ForEach-Object { [pscustomobject]@{ Name = $_; FullName = Join-Path $root $_ } } | ForEach-Object {
        $row = [ordered]@{ Name = $_.Name; Description = ''; Script = ''; Type = ''; Phase = ''; For = 'All PCs'; CommandLine = ''
                           UsedBy = if ($usage.ContainsKey($_.Name)) { $usage[$_.Name] -join ', ' } else { '' }
                           Status = 'Ready'; Issues = @(); Definition = $null; FullName = $_.FullName }
        try {
            $d = Read-TaskPack -TaskRoot $root -Name $_.Name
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
    param([Parameter(Mandatory)][string]$ContentRoot)
    foreach ($r in @(Get-ApplicationList -ContentRoot $ContentRoot)) {
        $r | Add-Member -NotePropertyName Kind -NotePropertyValue 'Application' -PassThru |
            Add-Member -NotePropertyName Runs -NotePropertyValue 'FIRSTBOOT (app)' -PassThru |
            Add-Member -NotePropertyName Detail -NotePropertyValue ((@($r.Type, $r.Version) | Where-Object { $_ }) -join ' ') -PassThru
    }
    foreach ($r in @(Get-TaskList -ContentRoot $ContentRoot)) {
        $r | Add-Member -NotePropertyName Kind -NotePropertyValue 'Task' -PassThru |
            Add-Member -NotePropertyName Runs -NotePropertyValue $r.Phase -PassThru |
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
    param([Parameter(Mandatory)][string]$ContentRoot)
    Get-AnswerFileUsage -ContentRoot $ContentRoot -Keys { param($a) Split-Path ($a.ImageFile -replace '\\', '/') -Leaf } -Label {
        param($a, $f) if ($a.ImageVersion) { "$($f.BaseName) (version $($a.ImageVersion))" } else { $f.BaseName }
    }
}

#endregion

#region Image versions

function Get-ImageVersionRows {
    # The current image and its archived versions, for the console's Versions dialog and the answer file editor.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    $pinnedBy = { param($v) if ($usage.ContainsKey($v)) { $usage[$v] -join ', ' } else { '' } }
    $parts = @(Get-ImageFileItem -ImagePath $path)
    if ($parts) {
        [pscustomobject]@{
            Version   = ''
            Label     = 'Current'
            Date      = $parts[0].LastWriteTime
            Reason    = 'In use by answer files without a version'
            Note      = ''
            SizeGB    = [Math]::Round((($parts | Measure-Object Length -Sum).Sum) / 1GB, 2)
            UsedBy    = & $pinnedBy ''
            ImagePath = $path
        }
    }
    foreach ($v in Get-ImageVersions -ImagePath $path) {
        [pscustomobject]@{
            Version   = $v.Version
            Label     = $v.Version
            Date      = $v.Archived
            Reason    = $v.Reason
            Note      = $v.Note
            SizeGB    = $v.SizeGB
            UsedBy    = & $pinnedBy $v.Version
            ImagePath = $v.ImagePath
        }
    }
}

function Remove-ImageVersions {
    # Deletes archived versions, refusing any that an answer file is pinned to.
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$ImageName,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Version
    )
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    $pinned = @($Version | Where-Object { $_ -and $usage.ContainsKey($_) })
    if ($pinned) {
        throw ("Answer files still use {0}: {1}. Change them first." -f ($pinned -join ', '), (($pinned | ForEach-Object { $usage[$_] }) -join ', '))
    }
    $path = Join-ContentPath $ContentRoot "Images\$ImageName"
    foreach ($v in $Version | Where-Object { $_ }) { Remove-ImageVersion -ImagePath $path -Version $v }
}

function Get-ImageVersionsToDelete {
    # Versions older than the newest -Keep that no answer file uses, for "Delete older versions".
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName, [Parameter(Mandatory)][int]$Keep)
    $usage = Get-ImageVersionUsage -ContentRoot $ContentRoot -ImageName $ImageName
    Get-ImageVersionsToPrune -ImagePath (Join-ContentPath $ContentRoot "Images\$ImageName") -Keep $Keep -Pinned @($usage.Keys)
}

function Get-ImageEditions {
    # "index: name" for each edition in an image file, e.g. for the editor's list when a version is pinned.
    param([Parameter(Mandatory)][string]$ImagePath)
    @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop | ForEach-Object { "$($_.ImageIndex): $($_.ImageName)" })
}

function Get-ImageCompareArguments {
    # Command line for Compare-ImageVersions.ps1 (an earlier version against the current image), run hidden.
    # -ReportPath: where the changes are saved; the console then shows them itself (-NoOpen, no Notepad).
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName, [string]$Version,
        [string]$ReportPath)
    if (-not (Test-ImageVersionName $Version)) { throw 'Select one earlier version to compare with the current image.' }
    $q = { param($v) '"' + ($v -replace '"', "'") + '"' }
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $ScriptPath), '-ImagePath', (& $q (Join-ContentPath $ContentRoot "Images\$ImageName")), '-Version', $Version)
    if ($ReportPath) { $a += @('-NoOpen', '-ReportPath', (& $q $ReportPath)) }
    $a
}

function Get-ImageVersionArguments {
    # Command line for Invoke-ImageVersion.ps1 (roll back), run by the console hidden, with a card in
    # the Progress window (Start-ConsoleJob adds -ProgressFile and -LogPath), because copying an image takes minutes.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$ImageName,
        [string]$Version
    )
    if (-not (Test-ImageVersionName $Version)) { throw 'Select an earlier version to roll back to.' }
    $q = { param($v) '"' + ($v -replace '"', "'") + '"' }
    $cmd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $ScriptPath),
        '-ImagePath', (& $q (Join-ContentPath $ContentRoot "Images\$ImageName")), '-Version', $Version, '-NoPrompt')
    $cmd
}

#endregion

#region Image updates

function Get-UpdateKB {
    # KB number from a Microsoft Update Catalog file name, e.g. windows11.0-kb5044284-x64_<hash>.msu -> KB5044284.
    param([string]$FileName)
    if ($FileName -match '(?i)kb(\d{6,8})') { "KB$($Matches[1])" } else { '' }
}

function Get-UpdatePackageRows {
    # .msu and .cab files from the given files and folders, in the order they are applied: a standalone servicing
    # stack update first ("ssu" in its name), then Windows updates, then .NET (catalog names contain "ndp"), then
    # anything else; oldest KB first in each. Windows 10 21H2 and later ship the SSU inside the cumulative update.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Path)
    $files = foreach ($p in $Path) {
        if (Test-Path -LiteralPath $p -PathType Container) { Get-ChildItem -LiteralPath $p -File | Where-Object Extension -in '.msu', '.cab' }
        elseif (Test-Path -LiteralPath $p) { Get-Item -LiteralPath $p }
    }
    $files | Sort-Object FullName -Unique | ForEach-Object {
        $kb = Get-UpdateKB $_.Name
        $kind = if ($_.Name -match '(?i)(^|[-_.])ssu([-_.]|$)') { 'SSU' } elseif ($_.Name -match '(?i)ndp\d|dotnet|\.net') { '.NET' } elseif ($_.Name -match '(?i)^windows\d') { 'Windows' } else { 'Other' }
        [pscustomobject]@{
            Name     = $_.Name
            KB       = $kb
            Kind     = $kind
            SizeMB   = [Math]::Round($_.Length / 1MB)
            FullName = $_.FullName
            Order    = @{ 'SSU' = 0; 'Windows' = 1; '.NET' = 2; 'Other' = 3 }[$kind]
            KBNumber = if ($kb) { [int]$kb.Substring(2) } else { [int]::MaxValue }
        }
    } | Sort-Object Order, KBNumber, Name | Select-Object Name, KB, Kind, SizeMB, FullName
}

function Get-ImageServicingHistoryPath {
    # Images\<name>.updates.json, next to the image (split images use the first part's name).
    param([Parameter(Mandatory)][string]$ImagePath)
    Join-Path (Split-Path $ImagePath -Parent) ([IO.Path]::GetFileNameWithoutExtension($ImagePath) + '.updates.json')
}

function Get-ImageServicingHistory {
    param([Parameter(Mandatory)][string]$ImagePath)
    $path = Get-ImageServicingHistoryPath -ImagePath $ImagePath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    @((Get-Content -Raw -LiteralPath $path | ConvertFrom-Json).history)
}

function Add-ImageServicingRecord {
    # Called by Update-OfflineImage.ps1 after a successful update, so the Images tab shows what each image contains.
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string[]]$Builds = @(),
        [switch]$Cleanup,
        [switch]$ResetBase,
        [datetime]$Date = (Get-Date)
    )
    $history = @(Get-ImageServicingHistory -ImagePath $ImagePath)
    $history += [pscustomobject]@{
        date      = $Date.ToString('yyyy-MM-dd HH:mm')
        builds    = @($Builds)
        cleanup   = [bool]$Cleanup
        resetBase = [bool]$ResetBase
        packages  = @($Results | ForEach-Object { [pscustomobject]@{ index = $_.index; package = $_.package; result = $_.result } })
    }
    Save-JsonFile -Path (Get-ImageServicingHistoryPath -ImagePath $ImagePath) -InputObject ([pscustomobject]@{ history = $history }) -Depth 5
}

function ConvertTo-PsLiteral([string]$Value) {
    # A value as a single-quoted PowerShell string, for the command lines below.
    "'" + ($Value -replace "'", "''") + "'"
}

function ConvertTo-EncodedArguments([string]$Command) {
    # powershell.exe arguments that run -Command. -File cannot pass an array to a [string[]] parameter, and
    # command-line quoting strips the quotes in -Command, so the command goes in encoded.
    @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command)))
}

function Get-ImageUpdateArguments {
    # Command line for Update-OfflineImage.ps1, run by the console hidden, with a card in the Progress window.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Packages,
        [switch]$LatestUpdate,
        [int[]]$Index,
        [switch]$Cleanup,
        [switch]$ResetBase,
        [string]$ProgressFile,
        [string]$LogPath
    )
    if (-not $Packages -and -not $LatestUpdate) { throw 'Tick "Download the latest cumulative update" or add an update package (.msu or .cab).' }
    if ($ResetBase -and -not $Cleanup) { throw 'Reset base needs component cleanup turned on.' }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -ImagePath $(ConvertTo-PsLiteral $ImagePath)"
    if ($Packages) { $cmd += ' -PackagePath ' + (($Packages | ForEach-Object { ConvertTo-PsLiteral $_ }) -join ',') }
    if ($LatestUpdate) { $cmd += ' -LatestUpdate' }
    if ($Index) { $cmd += " -Index $($Index -join ',')" }
    if ($Cleanup) { $cmd += ' -Cleanup' }
    if ($ResetBase) { $cmd += ' -ResetBase' }
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    $cmd += ' -NoPrompt'   # the console already asked
    ConvertTo-EncodedArguments $cmd
}

function Get-CaptureSaveFolderProblem {
    # Why the capture wizard's Save to folder can't be used, or nothing. A missing folder is fine when its parent
    # exists (the capture creates it); a share must be written \\server\share\...
    param([string]$Path)
    $p = "$Path".Trim().Trim('"')
    if (-not $p) { return 'Choose where to save the image.' }
    if ($p -match '^\\\\[^\\]+$' -or ($p -notmatch '^\\\\[^\\]+\\[^\\]+' -and $p -notmatch '^[A-Za-z]:\\')) {
        return 'Save to must be a full folder path, like D:\Images or \\server\share\Images.'
    }
    if ([IO.Directory]::Exists($p)) { return $null }
    $parent = [IO.Path]::GetDirectoryName($p.TrimEnd('\'))
    if ($parent -and [IO.Directory]::Exists($parent)) { return $null }
    "The folder $p can't be reached. Check the path, and for a server that this PC can open the share."
}

function Get-VMCaptureArguments {
    # Command line for Capture-VMImage.ps1, run by the console in its own window: a shut-down VM's disk file,
    # sysprepped, or not with -SysprepAtDeploy (each PC runs sysprep at its first start).
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$DiskPath,
        [Parameter(Mandatory)][string]$Name,
        [string]$Description,
        [ValidateSet('max', 'recovery')][string]$Compression = 'max',
        [switch]$SysprepAtDeploy,
        [string]$ReuseConvertedDisk,
        [string]$ProgressFile,
        [string]$LogPath,
        [string]$ImagesDir   # where the image is saved; empty = the content root's Images folder
    )
    if (-not (Test-ImageName $Name)) { throw "Image name '$Name' may only contain letters, digits, dot, dash and underscore." }
    $cmd = "& $(ConvertTo-PsLiteral $ScriptPath) -DiskPath $(ConvertTo-PsLiteral $DiskPath) -Name $(ConvertTo-PsLiteral $Name) -ContentRoot $(ConvertTo-PsLiteral $ContentRoot) -Compression $Compression"
    if ($Description) { $cmd += " -Description $(ConvertTo-PsLiteral $Description)" }
    if ($ImagesDir) { $cmd += " -ImagesDir $(ConvertTo-PsLiteral $ImagesDir)" }
    if ($SysprepAtDeploy) { $cmd += ' -SysprepAtDeploy' }
    if ($ReuseConvertedDisk) { $cmd += " -ReuseConvertedDisk $(ConvertTo-PsLiteral $ReuseConvertedDisk)" }
    if ($ProgressFile) { $cmd += " -ProgressFile $(ConvertTo-PsLiteral $ProgressFile)" }
    if ($LogPath) { $cmd += " -LogPath $(ConvertTo-PsLiteral $LogPath)" }
    $cmd += ' -NoPrompt'   # the console already asked
    ConvertTo-EncodedArguments $cmd
}

#endregion

#region Deleting an answer file

function Get-AnswerFileDeleteCheck {
    <#
    .SYNOPSIS
        What deleting AnswerFiles\<name>.xml affects, for the Answer Files tab's Delete. Text is the confirmation
        question.
    #>
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$Name)
    $path = Get-AnswerFilePath -ContentRoot $ContentRoot -Name $Name
    if (-not (Test-Path -LiteralPath $path)) { throw "There is no answer file named $Name." }
    $lines = @("Delete the answer file $Name (AnswerFiles\$Name.xml)? This cannot be undone.")
    $lines += 'Its image and applications stay. USB sticks keep their copy until you update them.'
    [pscustomobject]@{ Name = $Name; Path = $path; Text = ($lines -join "`n`n") }
}

function Remove-AnswerFile {
    # Deletes AnswerFiles\<name>.xml.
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
    # There is no default answer file any more (each deploy or reimage picks one): drop an older setup's entry.
    $Settings.PSObject.Properties.Remove('defaultAnswerFile')
    Save-JsonFile -Path (Join-ContentPath $ContentRoot 'config\deploy-settings.json') -InputObject $Settings -Depth 5
}

#region Faster builds: folders to exclude from Microsoft Defender

function Get-ScanExclusionFolders {
    <#
    .SYNOPSIS
        The folders the media build and the VM capture write many files to, which Microsoft Defender scans one by one
        and so slows down: the WinPE work folder, the WinPE build cache and the content root's Images folder. The
        console adds them to Defender's exclusions itself when it starts (src\Add-ScanExclusions.ps1, a separate
        script so a Defender block can't stop the console) and shows them on the Media tab only if that fails.
        Folders only, never a drive root or a program, so nothing else on the PC goes unscanned.
    #>
    param([string]$ContentRoot, [string]$WorkDir = 'C:\WinPE_Build')
    $local = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::Combine($HOME, '.cache') }
    $out = @($WorkDir, [IO.Path]::Combine($local, 'ImagingConsole', 'WinPEBuilds'))
    # The folder a VM capture opens the VM's Windows partition at (Get-CaptureMountFolder in Capture-VMImage.ps1):
    # DISM's scan reads every file there, and Defender checking each one was most of the capture time.
    $programData = if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }
    $out += [IO.Path]::Combine($programData, 'ImagingConsole', 'CaptureMount')
    if ("$ContentRoot".Trim() -and "$ContentRoot".Trim() -notmatch '^\\\\') {
        # A network share is scanned by its server, not by this PC.
        $out += [IO.Path]::Combine("$ContentRoot".Trim(), 'Images')
    }
    @($out | Where-Object { $_ } | Select-Object -Unique)
}

function Get-ScanExclusionTodo {
    # The folders the console still has to add, worked out again at each start and each content root change, so a
    # moved content root gets its new Images folder added (console.json scanExclusionsDone keeps the ones Defender
    # took). The old scanTipDone flag from the manual-only banner is ignored: it must not stop the automatic add.
    param([string]$ContentRoot, $Config = (Get-ConsoleConfig))
    $done = @(if ($Config -and $Config.PSObject.Properties['scanExclusionsDone']) { @($Config.scanExclusionsDone) | ForEach-Object { "$_".TrimEnd('\').ToLowerInvariant() } })
    @(Get-ScanExclusionFolders -ContentRoot $ContentRoot | Where-Object { $done -notcontains "$_".TrimEnd('\').ToLowerInvariant() })
}

function Add-ScanExclusionsDone {
    # Remembers folders Defender now skips (or all of them when Defender is not the antivirus), so they aren't added again.
    param([Parameter(Mandatory)]$Config, [string[]]$Folders)
    $all = @(@(if ($Config.PSObject.Properties['scanExclusionsDone']) { @($Config.scanExclusionsDone) }) + @($Folders) |
        Where-Object { $_ } | Select-Object -Unique)
    $Config | Add-Member -NotePropertyName scanExclusionsDone -NotePropertyValue $all -Force
    $Config
}

function Read-ScanExclusionResult {
    # Add-ScanExclusions.ps1's JSON result. No file means the script never ran: Defender may have blocked it.
    param([string]$Path)
    if (-not $Path -or -not [IO.File]::Exists($Path)) {
        return [pscustomobject]@{ Ok = $false; NoDefender = $false; Added = @(); Message = 'the helper script did not run (Defender may have blocked it)' }
    }
    try { [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
    catch { [pscustomobject]@{ Ok = $false; NoDefender = $false; Added = @(); Message = 'its result could not be read' } }
}

function Get-ScanExclusionTip {
    # The Media tab's tip, shown only when the console could not add the folders itself: one line and the folders,
    # or $null when there is nothing left to add.
    param([string]$ContentRoot, $Config = (Get-ConsoleConfig), [string]$Reason)
    $folders = @(Get-ScanExclusionTodo -ContentRoot $ContentRoot -Config $Config)
    # Done, hide this hides the tip for these folders only; a new location shows it again if Windows refuses again.
    $hidden = @(if ($Config -and $Config.PSObject.Properties['scanTipDismissed']) { @($Config.scanTipDismissed) | ForEach-Object { "$_".TrimEnd('\').ToLowerInvariant() } })
    if (-not @($folders | Where-Object { $hidden -notcontains "$_".TrimEnd('\').ToLowerInvariant() }).Count) { return $null }
    $why = if ($Reason) { " ($($Reason.TrimEnd('.')))" } else { '' }
    [pscustomobject]@{
        Text    = "The console could not add these folders to Microsoft Defender's exclusions$why. Builds and captures are faster when Defender skips them. Add them once in Windows Security (Virus & threat protection settings, Exclusions, Add an exclusion, Folder): $($folders -join '; ')"
        Folders = $folders
    }
}

#endregion

#region Deploy settings page

function Get-UncRoot([string]$Path) {
    # \\server\share\Status -> \\server\share; $null for anything that is not a UNC path.
    if ("$Path".Trim() -match '^(\\\\[^\\/]+\\[^\\/]+)') { $Matches[1] } else { $null }
}

function Test-ExampleShare([string]$Path) {
    # The example values from the repo's deploy-settings.json and the docs, which point at no real server.
    $h = if ("$Path" -match '^\\\\([^\\/]+)') { $Matches[1] } else { '' }
    $h -in @('deploy-server', 'server', 'yourserver')
}

function Get-DeploySettingsView {
    <#
    .SYNOPSIS
        The Deploy Settings page's view of config\deploy-settings.json: the network share (empty = USB only), the
        account and whether its password is saved (never the password itself).
    #>
    param([Parameter(Mandatory)][string]$ContentRoot)
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    $share = if ($s.PSObject.Properties['share'] -and $s.share) { $s.share } else { [pscustomobject]@{} }
    $get = { param($o, $n) if ($o.PSObject.Properties[$n]) { "$($o.$n)".Trim() } else { '' } }
    $path = & $get $share 'path'
    [pscustomobject]@{
        Mode           = if ($path) { 'Share' } else { 'Usb' }
        SharePath      = $path
        ShareUser      = & $get $share 'user'
        PasswordSaved  = [bool](Test-AnswerPasswordText (& $get $share 'encryptedPassword'))
    }
}

function Get-SharePassword {
    # The share account's password as text, for the console's connection test: decrypted from deploy-settings.json.
    # $null when none is saved.
    param([Parameter(Mandatory)][string]$ContentRoot)
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    if (-not ($s.PSObject.Properties['share'] -and $s.share)) { return $null }
    $enc = if ($s.share.PSObject.Properties['encryptedPassword']) { "$($s.share.encryptedPassword)" } else { '' }
    if (Test-AnswerPasswordText $enc) {
        $key = Get-AnswerKey -ContentRoot $ContentRoot
        if ($key) { return Unprotect-AnswerPassword -Value $enc -Key $key }
    }
    $null
}

function Get-DeploySettingsProblems {
    <#
    .SYNOPSIS
        What stops the Deploy Settings page from saving, one short sentence each; empty when it can save.
        An empty share means USB only.
    #>
    param(
        [string]$SharePath,
        [string]$ShareUser,
        [bool]$PasswordSaved,
        [string]$NewPassword
    )
    $out = @()
    $SharePath = "$SharePath".Trim(); $ShareUser = "$ShareUser".Trim()
    if ($SharePath) {
        if (-not (Get-UncRoot $SharePath)) { $out += "The network share must look like \\SERVER01\Deploy, not $SharePath." }
        elseif (Test-ExampleShare $SharePath) { $out += "$SharePath is the example value. Type your own server and share." }
        if ($ShareUser) {
            if ($ShareUser -notmatch '^[^\\@\s]+\\[^\\@\s]+$' -and $ShareUser -notmatch '^[^\\@\s]+@[^\\@\s]+\.[^\\@\s]+$') {
                $out += "The account must look like DOMAIN\user or user@domain.com, not $ShareUser."
            } elseif ($ShareUser -match '^DOMAIN\\') { $out += "$ShareUser is the example value. Type your own domain and account." }
            elseif (-not $PasswordSaved -and -not $NewPassword) { $out += "Type the password of $ShareUser." }
        }
    }
    $out
}

function Save-DeploySettingsPage {
    <#
    .SYNOPSIS
        Saves the share and account parts of the Deploy Settings page. An empty share means USB only.
        Every deploy reports to <share>\Status, so an old setup's separate reporting.path is dropped. The share password is kept
        encrypted in deploy-settings.json (share.encryptedPassword, AES-256 with the answer file key, like the answer
        files' passwords): no password file. An older setup's passwordFile entry is dropped (its file is not read).
        Returns whether anything WinPE reads changed, so the page can say the stick needs
        updating.
    #>
    param(
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$SharePath,
        [string]$ShareUser,
        [string]$NewPassword
    )
    $s = Get-DeploySettings -ContentRoot $ContentRoot
    $before = ($s | ConvertTo-Json -Depth 5 -Compress)
    $SharePath = "$SharePath".Trim().TrimEnd('\')
    if (-not $s.PSObject.Properties['share'] -or -not $s.share) { $s | Add-Member -NotePropertyName share -NotePropertyValue ([pscustomobject]@{}) -Force }
    $set = { param($o, $n, $v) if ($o.PSObject.Properties[$n]) { $o.$n = $v } else { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v } }

    # The password typed now, encrypted into the settings. An old passwordFile entry is dropped below: password
    # files are not read any more, so its password has to be typed once.
    if ($NewPassword) {
        $key = Get-AnswerKey -ContentRoot $ContentRoot -Create
        & $set $s.share 'encryptedPassword' (Protect-AnswerPassword -Password $NewPassword -Key $key)
    }

    & $set $s.share 'path' $SharePath
    & $set $s.share 'user' $(if ($SharePath) { "$ShareUser".Trim() } else { '' })
    if ($s.share.PSObject.Properties['passwordFile']) { $s.share.PSObject.Properties.Remove('passwordFile') }
    if ($s.PSObject.Properties['reporting']) { $s.PSObject.Properties.Remove('reporting') }
    $winpe = { param($o) "$($o.share.path)|$($o.share.user)|$(if ($o.share.PSObject.Properties['encryptedPassword']) { $o.share.encryptedPassword })|$(if ($o.PSObject.Properties['reporting'] -and $o.reporting) { $o.reporting.path })" }
    $old = $before | ConvertFrom-Json
    $oldWinpe = if ($old.PSObject.Properties['share'] -and $old.share) { & $winpe $old } else { '' }
    $outOfDate = [bool]$NewPassword -or ((& $winpe $s) -replace '\|aes256:[^|]*', '|') -ne ($oldWinpe -replace '\|aes256:[^|]*', '|')
    # When it changed something WinPE reads: a stick built before then gets the console's Update the stick banner.
    if ($outOfDate) { & $set $s 'winpeChangedAt' (Get-Date).ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
    Save-DeploySettings -ContentRoot $ContentRoot -Settings $s
    [pscustomobject]@{ MediaOutOfDate = $outOfDate }
}

function Get-ShareErrorText([int]$Code) {
    # net use's error number, as one short sentence for the admin console.
    switch ($Code) {
        5    { 'access denied: the account may not open this share' }
        53   { 'the server was not found (check the name and the network)' }
        67   { 'the share was not found on that server' }
        86   { 'wrong password' }
        1219 { 'this PC is already connected to that server with another account; disconnect it (net use) or test from another PC' }
        1326 { 'wrong user name or password' }
        1327 { 'the account may not sign in (account restriction)' }
        1330 { 'the password has expired' }
        1331 { 'the account is disabled' }
        1909 { 'the account is locked out' }
        default { if ($Code -lt 0) { 'net use gave no error number' } else { "net use error $Code" } }
    }
}

function Test-ShareConnection {
    <#
    .SYNOPSIS
        Signs in to the share with the account (net use), checks it has an Images folder and that the Dashboard's
        Status folder can be written, then disconnects. A connection this PC already had is used as it is and left open.
        Ok is false on the first problem; Message is one line for the page. Never throws.
    #>
    param(
        [Parameter(Mandatory)][string]$SharePath,
        [string]$User,
        [string]$Password,
        [string]$NetExe = 'net.exe'
    )
    $ErrorActionPreference = 'Continue'
    $SharePath = $SharePath.Trim().TrimEnd('\')
    $status = $SharePath + '\Status'
    $opened = @()
    $fail = { param($m) [pscustomobject]@{ Ok = $false; Message = $m } }
    try {
        foreach ($root in @(@(Get-UncRoot $SharePath) | Where-Object { $_ })) {
            if (-not $User) { continue }
            $listed = @(& $NetExe use 2>&1 | ForEach-Object { "$_" }) -match [regex]::Escape($root)
            if ($listed) { continue }
            if (-not $Password) { return & $fail "No password for $User. Type it first." }
            $out = @(& $NetExe use $root $Password "/user:$User" /persistent:no 2>&1)
            if ($LASTEXITCODE -ne 0) {
                $text = (@($out) | ForEach-Object { "$_" }) -join "`n"
                $code = if ($text -match 'System error (\d+)') { [int]$Matches[1] } elseif ($text -match '\b(\d{1,5})\b') { [int]$Matches[1] } else { -1 }
                return & $fail "Could not connect to ${root}: $(Get-ShareErrorText $code)."
            }
            $opened += $root
        }
        if (-not [IO.Directory]::Exists($SharePath)) { return & $fail "Connected, but $SharePath does not exist or the account can't open it." }
        $notes = @()
        if (-not [IO.Directory]::Exists([IO.Path]::Combine($SharePath, 'Images'))) { $notes += 'no Images folder there yet (is this the content root?)' }
        try {
            [void][IO.Directory]::CreateDirectory($status)
            $probe = [IO.Path]::Combine($status, ".write-test-$([guid]::NewGuid().ToString('N')).tmp")
            [IO.File]::WriteAllText($probe, 'test')
            [IO.File]::Delete($probe)
        } catch { return & $fail "Connected, but the account can't write to $status, so the Dashboard gets no progress: $($_.Exception.Message)" }
        $msg = "Connected$(if ($User) { " as $User" }). The Dashboard folder $status can be written."
        if ($notes) { $msg += " Note: $($notes -join '; ')." }
        [pscustomobject]@{ Ok = $true; Message = $msg }
    } catch { & $fail "Test failed: $($_.Exception.Message)" }
    finally { foreach ($r in $opened) { & $NetExe use $r /delete /y 2>&1 | Out-Null } }
}

#endregion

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
    # The newest capture or image update log of an image (Logs\CAPTURE-VM-<name>_... or SERVICE-<name>_...), for the
    # Images tab's Open log button; $null when there is none.
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][string]$ImageName)
    $pattern = "^(CAPTURE-VM|CAPTURE|SERVICE)-$([regex]::Escape($ImageName))$"
    @(Get-DeploymentLogs -ContentRoot $ContentRoot | Where-Object { $_.Serial -match $pattern } | Sort-Object When -Descending |
        Select-Object -First 1 | ForEach-Object FullName)[0]
}

#endregion

function Get-WinPEPasswordPath {
    # Where the console keeps the stick's WinPE password: this Windows account's profile on this PC only.
    $local = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::Combine($HOME, '.cache') }
    [IO.Path]::Combine($local, 'ImagingConsole', 'winpe-password.dat')
}

function Save-WinPEPassword {
    <#
    .SYNOPSIS
        Remembers the WinPE password for the next Build or Update, encrypted for this Windows account (DPAPI,
        ConvertFrom-SecureString without a key): another account or another PC can't read it.
    #>
    param([Parameter(Mandatory)][string]$Password, [string]$Path = (Get-WinPEPasswordPath))
    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $enc = ConvertTo-SecureString $Password -AsPlainText -Force | ConvertFrom-SecureString
    [IO.File]::WriteAllText($Path, $enc, (New-Object Text.UTF8Encoding($false)))
}

function Read-WinPEPassword {
    # The remembered WinPE password, or '' when there is none or it can't be decrypted (another account, a copied file).
    param([string]$Path = (Get-WinPEPasswordPath))
    try {
        if (-not [IO.File]::Exists($Path)) { return '' }
        $sec = ConvertTo-SecureString ([IO.File]::ReadAllText($Path).Trim()) -ErrorAction Stop
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { '' }
}

#region Message when a deploy ends

$script:WeeklyTaskPath = '\ImagingTool\'
$script:WeeklyTaskName = 'WeeklySummary'

function Get-WeeklySummaryAction {
    # The scheduled task's program and arguments: Send-WeeklySummary.ps1 for this content root, in a hidden window.
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$ContentRoot)
    [pscustomobject]@{
        Execute   = 'powershell.exe'
        Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" -ContentRoot `"$($ContentRoot.TrimEnd('\'))`""
    }
}

function Test-WeeklySummaryTask {
    # Is the weekly summary task there (for the Deploy Settings tick box)?
    try { [bool](Get-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -ErrorAction Stop) } catch { $false }
}

function Set-WeeklySummaryTask {
    <#
    .SYNOPSIS
        Creates (-Enable) or removes the scheduled task ImagingTool\WeeklySummary on this PC: Mondays at 8:00, as the
        signed-in user (who can read the share), run at the next sign-in when the PC was off or nobody was signed in.
    #>
    param([switch]$Enable, [string]$ScriptPath, [string]$ContentRoot)
    if (-not $Enable) {
        if (Test-WeeklySummaryTask) { Unregister-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -Confirm:$false -ErrorAction Stop }
        return
    }
    $a = Get-WeeklySummaryAction -ScriptPath $ScriptPath -ContentRoot $ContentRoot
    $action = New-ScheduledTaskAction -Execute $a.Execute -Argument $a.Arguments
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At ([datetime]::Today.AddHours(8))
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([timespan]::FromMinutes(10))
    $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited
    $null = Register-ScheduledTask -TaskPath $script:WeeklyTaskPath -TaskName $script:WeeklyTaskName -Action $action -Trigger $trigger -Settings $set -Principal $principal -Force -ErrorAction Stop
}

function ConvertTo-NotifySettings {
    <#
    .SYNOPSIS
        deploy-settings.json "notify" from the Deploy Settings page's boxes (Get-DeployNotifySettings in
        DeployStatus.psm1 reads it on the PCs). "server:587" in the mail server box gives the port. Problems: what
        stops it from saving, one short sentence each. Settings is $null when every box is empty.
    #>
    param([string]$Only, [string]$TeamsUrl, [string]$To, [string]$SmtpServer, [string]$From)
    $TeamsUrl = "$TeamsUrl".Trim(); $To = "$To".Trim(); $SmtpServer = "$SmtpServer".Trim(); $From = "$From".Trim()
    $problems = @()
    $port = 25
    if ($SmtpServer -match '^(?<h>[^:\s]+):(?<p>\d{1,5})$') { $SmtpServer = $Matches.h; $port = [int]$Matches.p }
    $addresses = @($To -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($TeamsUrl -and $TeamsUrl -notmatch '^https://\S+$') { $problems += 'The Teams webhook must be the https:// link Teams gave you.' }
    foreach ($a in @($addresses) + @($(if ($From) { $From }))) {
        if ($a -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { $problems += "$a is not a mail address." }
    }
    if ($addresses -and -not $SmtpServer) { $problems += 'Type the mail server that sends the mail.' }
    if ($SmtpServer -and -not $addresses) { $problems += 'Type who gets the mail (Mail to).' }
    if ($SmtpServer -and $SmtpServer -notmatch '^[A-Za-z0-9.-]+$') { $problems += "The mail server must be a name like smtp.boreal.local, not $SmtpServer." }
    $settings = $null
    if ($TeamsUrl -or $addresses -or $SmtpServer -or $From) {
        $settings = [pscustomobject][ordered]@{
            only = $(if ($Only -eq 'all') { 'all' } else { 'problems' })
            teamsWebhook = $TeamsUrl; to = ($addresses -join '; '); smtpServer = $SmtpServer; smtpPort = $port; from = $From
        }
    }
    [pscustomobject]@{ Settings = $settings; Problems = @($problems) }
}

#endregion

function Filter-ConsoleRows {
    # The rows whose text contains -Text, for the console's "Filter rows" boxes: every property of the row joined,
    # case-insensitive. Empty or whitespace -Text keeps every row. Always returns an array (a lone match must not
    # unroll when it goes to ItemsSource), and $null rows give an empty list.
    param($Rows, [string]$Text)
    $rows = @($Rows | Where-Object { $_ })
    $t = "$Text".Trim()
    if (-not $t) { return $rows }
    $t = $t.ToLowerInvariant()
    @($rows | Where-Object {
        $text = @($_.PSObject.Properties | ForEach-Object { "$($_.Value)" }) -join ' '
        $text.ToLowerInvariant().Contains($t)
    })
}

function Get-ListFilterSource {
    <#
    .SYNOPSIS
        What a grid shows for its filter box: the rows themselves when the box is empty and they are a live
        collection (an ObservableCollection: rows added later, like a driver download's, show at once), else the
        matching rows. A row whose real object reports its own changes (INotifyPropertyChanged, such as the Driver
        Library's rows) goes in as that object, not wrapped in a PSObject: WPF never sees a wrapped row change, so a
        download's progress didn't show in its row (Patrick, 2026-12-05).
    #>
    param($Rows, [string]$Text)
    if (-not "$Text".Trim() -and $Rows -is [Collections.Specialized.INotifyCollectionChanged]) { return , $Rows }
    $list = [Collections.Generic.List[object]]::new()
    foreach ($r in @(Filter-ConsoleRows -Rows $Rows -Text $Text)) {
        if ($r.PSObject.BaseObject -is [ComponentModel.INotifyPropertyChanged]) { $list.Add($r.PSObject.BaseObject) }
        else { $list.Add($r) }
    }
    , $list.ToArray()
}

Export-ModuleMember -Function Get-ImageFreshness, Filter-ConsoleRows, Get-ListFilterSource, Get-WeeklySummaryAction, Test-WeeklySummaryTask, Set-WeeklySummaryTask, Join-ContentPath, Get-ConsoleConfig, Save-ConsoleConfig, Initialize-ContentRoot, Test-ContentRoot, Remove-SampleDriverEntries, Merge-LenovoSkuEntries,
    Get-ImageList, Get-DriverCatalog, Get-DriverCatalogRows, Save-DriverCatalog, Import-DriverPack, Get-DriverPackMaker,
    Get-DeploySettings, Save-DeploySettings, Get-WinPEPasswordPath, Save-WinPEPassword, Read-WinPEPassword,
    Get-ScanExclusionFolders, Get-ScanExclusionTodo, Add-ScanExclusionsDone, Read-ScanExclusionResult, Get-ScanExclusionTip,
    Get-UncRoot, Test-ExampleShare, ConvertTo-NotifySettings, Get-DeploySettingsView, Get-SharePassword, Get-DeploySettingsProblems, Save-DeploySettingsPage, Get-ShareErrorText, Test-ShareConnection,
    Get-DeploymentLogs, Get-DeploymentHistoryRows, Get-ImageLogPath,
    Update-ContentTools, Test-ImageName,
    Get-AnswerFilePath, Get-AnswerFileIssues, Get-AnswerFileRows, Get-ImageUsage,
    Get-NewAnswer, Test-SavedPassword, Save-AnswerFromEditor, Split-JoinAccount, Get-DomainJoinProblem, Get-ApplicationList, New-Application,
    Get-TaskUsage, Get-TaskList, Get-LibraryRows, Save-Task, Remove-LibraryItem,
    Get-ImageVersionRows, Remove-ImageVersions, Get-ImageVersionsToDelete, Get-ImageVersionArguments, Get-ImageCompareArguments,
    Get-ImageEditions,
    Get-UpdateKB, Get-UpdatePackageRows, Get-ImageServicingHistory, Add-ImageServicingRecord, Get-ImageUpdateArguments,
    Get-ApplicationUsage, Save-Application,
    Get-AnswerFileDeleteCheck, Remove-AnswerFile,
    Get-VMCaptureArguments, Get-CaptureSaveFolderProblem
