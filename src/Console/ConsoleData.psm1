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
            Indexes  = $indexes
            Versions = @(Get-ImageVersions -ImagePath $f.FullName).Count
            # Last updated is the row's one date (the Modified column folded into it, Patrick 2026-12-07): the last update
            # with its KBs, or the capture date when the image was never updated; the file's own date is in the tooltip.
            Updated  = (@($(if ($last) { '{0} ({1})' -f $last.date, ((@($last.packages | Where-Object result -eq 'Installed').package | Select-Object -Unique | ForEach-Object { Get-UpdateKB $_ }) -join ', ') } else { "Captured $($f.LastWriteTime.ToString('yyyy-MM-dd'))" }), $fresh.Text) | Where-Object { $_ }) -join ', '
            UpdatedDetail = "$($fresh.Detail) File saved $($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))."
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

function Test-VirtualMachineModel {
    # True for a virtual machine's maker/model (Hyper-V "Microsoft Corporation Virtual Machine", VMware, VirtualBox,
    # KVM, QEMU): it needs no driver pack.
    param([string]$Maker, [string]$Model)
    "$Maker $Model" -match '(?i)Virtual Machine|VMware|VirtualBox|\bKVM\b|QEMU'
}

function Get-DriverCatalogRows {
    # Flattens catalog entries into uniform rows for a grid, with a status column showing whether the folder is populated.
    # A virtual machine row with no folder (the Microsoft Corporation Virtual Machine row older content roots were
    # created with) is not listed, so the next save drops it: a VM needs no pack (Patrick, 2026-12-05/06).
    param([Parameter(Mandatory)][string]$ContentRoot)
    $catalog = Get-DriverCatalog -ContentRoot $ContentRoot
    foreach ($e in $catalog.entries) {
        if (-not "$($e.path)".Trim() -and (Test-VirtualMachineModel -Maker $e.maker -Model "$($e.model) $($e.modelPattern)")) { continue }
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
    # Passwords saved with another console's answer file key (answer files copied from another content root): the
    # stick cannot decrypt them, so WinPE asks for them and the deploy stops waiting for someone at the PC.
    $key = Get-AnswerKey -ContentRoot $ContentRoot
    foreach ($m in @(Get-AnswerKeyMismatch -Answer $a -Key $key)) {
        "$($m.Label) was saved with another console's key ($($m.KeyId)), so the stick cannot read it: type it again in the editor and Save."
    }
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

# The rest of the module, one file per subject (they define functions only).
foreach ($part in 'ImageUpkeep.ps1', 'DeploySettingsPage.ps1') { . ([IO.Path]::Combine($PSScriptRoot, 'ConsoleData', $part)) }

Export-ModuleMember -Function Test-VirtualMachineModel, Get-ImageFreshness, Filter-ConsoleRows, Get-ListFilterSource, Join-ContentPath, Get-ConsoleConfig, Save-ConsoleConfig, Initialize-ContentRoot, Test-ContentRoot,
    Get-ImageList, Get-DriverCatalog, Get-DriverCatalogRows, Save-DriverCatalog, Import-DriverPack, Get-DriverPackMaker,
    Get-DeploySettings, Save-DeploySettings, Get-WinPEPasswordPath, Save-WinPEPassword, Read-WinPEPassword,
    Get-ScanExclusionFolders, Get-ScanExclusionTodo, Add-ScanExclusionsDone, Read-ScanExclusionResult, Get-ScanExclusionTip,
    Get-UncRoot, Test-ExampleShare, ConvertTo-NotifySettings, Get-DeploySettingsView, Get-SharePasswordState, Get-SharePassword, Get-DeploySettingsProblems, Save-DeploySettingsPage, Get-ShareErrorText, Test-ShareConnection,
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
