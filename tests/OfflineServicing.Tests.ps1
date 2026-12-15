# Exercise the servicing worker on tiny stand-ins. Catalog, drive space, DISM and image
# enumeration are simulated. Progress files, image staging, history and cleanup are real.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$src = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
foreach ($module in 'DeployCommon', 'Console/ConsoleData', 'ImageVersions', 'BuildSteps', 'UpdateCatalog', 'LogProblems', 'Format') {
    Import-Module (Join-Path $src "$module.psm1") -Force -DisableNameChecking
}
. (Join-Path $src 'Console/RowProgress.ps1')

# Load the copy helper and the worker statements without the Windows-only entry point or exit.
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $src 'Update-OfflineImage.ps1'), [ref]$null, [ref]$null)
$copy = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Copy-ImageFileLive' }, $true)
. ([scriptblock]::Create($copy.Extent.Text))
$body = $ast.EndBlock.Statements
$first = $body | Where-Object { $_.Extent.Text -like '$notApplicable =*' } | Select-Object -First 1
$work = $body | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] } | Select-Object -Last 1
if (-not $first -or -not $work) { throw 'Cannot locate servicing worker' }
$worker = [scriptblock]::Create($ast.Extent.Text.Substring($first.Extent.StartOffset, $work.Extent.EndOffset - $first.Extent.StartOffset))
function Get-PSDrive { param($Name) [pscustomobject]@{ Free = 200GB; Root = $Name } }
function Find-LatestCumulativeUpdate { param($Build) if ($state.Find) { $state.Finds++; return $state.Find } throw 'offline' }
function Save-LatestCumulativeUpdate { param($Build, $Folder, $Find, $OnFile) $state.Saves++; throw 'offline' }
function Get-WindowsImage {
    param($ImagePath, $Index)
    [pscustomobject]@{ ImageIndex = 1; ImageName = 'Pro'; Version = '10.0.26200.1234'; Architecture = 9 }
}
& (Get-Module ImageVersions) {
    function script:Get-WindowsImage {
        [CmdletBinding()]param($ImagePath)
        [pscustomobject]@{ ImageIndex = 1; ImageName = 'Pro' }
        if ($global:ServicingTwoEditions) { [pscustomobject]@{ ImageIndex = 2; ImageName = 'Home' } }
    }
}
function Invoke-Native { param($FilePath, $ArgumentList, [switch]$NoThrow) return 0 }
function Clear-StaleImageMounts { param($WorkRoot) }
function Invoke-NativeWithProgress {
    param($FilePath, $ArgumentList, $OnProgress, [switch]$NoThrow)
    & $OnProgress 50
    if ('/Add-Package' -in $ArgumentList) {
        $pkg = ($ArgumentList | Where-Object { $_ -like '/PackagePath:*' }) -replace '^/PackagePath:', ''
        $state.Packages += [IO.Path]::GetFileName($pkg)
        if ($pkg -like '*.msu') {
            $state.Files = @(Get-ChildItem -LiteralPath (Split-Path $pkg -Parent) -File | ForEach-Object Name | Sort-Object)
        }
        $view = Get-BuildStepView (Read-BuildProgress -Path $ProgressFile)
        $state.Row = Get-JobRowStatus -Steps $view.Rows -Job $view
        if ($pkg -like '*.cab') {
            if ($state.Case -eq 'lateFailure') { return 7 }
            if ($state.Case -eq 'replaced') { [IO.File]::WriteAllText($ImagePath, 'another capture') }
            return -2146498530
        }
        if ($state.Case -eq 'mixed' -and @($state.Packages -like '*.msu').Count -eq 2) { return -2146498530 }
        return $state.Code
    }
    if ('/Export-Image' -in $ArgumentList) {
        $output = ($ArgumentList | Where-Object { $_ -like '/DestinationImageFile:*' }) -replace '^/DestinationImageFile:', ''
        [IO.File]::WriteAllText($output, 'updated')
    }
}

function Test-ServicingRun([string]$Case, [int]$Code) {
    $state = @{ Case = $Case; Code = $Code; Packages = @(); Finds = 0; Saves = 0 }
    $folder = Join-Path $base $Case
    $ImagePath = Join-Path $folder 'Images/Example.wim'
    $WorkDir = Join-Path $folder 'work'
    $ProgressFile = Join-Path $folder 'progress.json'
    $LogPath = Join-Path $folder 'update.log'
    $updates = Join-Path $folder 'Updates'
    $store = Join-Path $updates 'Catalog/10.0.26200'
    [void][IO.Directory]::CreateDirectory($store)
    [void][IO.Directory]::CreateDirectory((Split-Path $ImagePath -Parent))
    [IO.File]::WriteAllText($ImagePath,'original')
    $manual = Join-Path $updates 'extra.cab'
    [IO.File]::WriteAllText($manual, 'data')
    $cp = 'windows11.0-kb5043080-x64_a.msu'
    $cu = 'windows11.0-kb5143899-x64_b.msu'
    $record = Join-Path $store 'latest-10.0.26200.json'
    if ($Case -ne 'manual') {
        foreach ($p in $cp,$cu,'unrelated.msu') { [IO.File]::WriteAllText((Join-Path $store $p), 'data') }
        @{ kb = 'KB5143899'; files = @($cp, $cu); hashes = @{ $cp = Get-FileSha256 (Join-Path $store $cp); $cu = Get-FileSha256 (Join-Path $store $cu) }; saved = '2026-12-12' } | ConvertTo-Json | Set-Content -LiteralPath $record -Encoding UTF8
    }
    $LatestUpdate = $true
    $PackagePath = @($manual)
    if ($Case -eq 'duplicate') {
        $other = Join-Path $updates $cu
        [IO.File]::WriteAllText($other, 'different package')
        $PackagePath += $other
    }
    if ($Case -eq 'lowSpace') {
        # Just enough for the image allowance, but not for both 4-byte packages.
        function Get-PSDrive { param($Name) [pscustomobject]@{ Free = 10GB + 3 * 8 + 7; Root = $Name } }
        function Copy-Item { $state.Copied = $true; throw 'Unexpected staging' }
    }
    if ($Case -eq 'damagedCopy') {
        $realCopy = (Get-Command Copy-ImageFileLive).ScriptBlock
        function Copy-ImageFileLive {
            param($Source, $Destination, $StepId)
            & $realCopy @PSBoundParameters
            if ($StepId -eq 'save') { [IO.File]::WriteAllText($Destination, 'damaged') }
        }
    }
    $Index = @()
    $Cleanup = $true
    $ResetBase = $false
    $Reinstall = $false
    $global:ServicingTwoEditions = $Case -eq 'mixed'
    try { & $worker } finally { $global:ServicingTwoEditions = $false }
    $data = Read-BuildProgress $ProgressFile
    $view = Get-BuildStepView $data
    if ($Case -eq 'mixed') {
        $entry = @(Get-ImageServicingHistory -ImagePath $ImagePath)[0]
        Assert-Equal (($entry.packages | Where-Object package -eq $cu).result -join ',') 'Installed,Not applicable' 'mixed outcomes are recorded per edition'
        Assert-Equal (Get-SavedCumulativeUpdate -Build '10.0.26200.1' -Folder $store).Kb 'KB5143899' 'partial installation retains a verified offline bundle'
        return
    }
    if ($Case -eq 'lowSpace') {
        Assert-Equal "$($view.Failed)|$([bool]$state.Copied)|$($state.Packages.Count)" 'True|False|0' 'space includes the bundle before staging or DISM'
        Assert-Equal ((Get-Content -Raw -LiteralPath $LogPath) -match 'enough space') $true 'reports insufficient space'
        return
    }
    if ($Case -eq 'duplicate') {
        Assert-Equal $view.Failed $true 'same filename in two folders blocks servicing'
        Assert-Equal $state.Packages.Count 0 'ambiguous inputs never reach DISM'
        Assert-Equal ([IO.File]::ReadAllText($other)) 'different package' 'manual file preserved'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $store $cu))) 'data' 'cached file preserved'
        return
    }
    Assert-Equal $state.Row.Busy $true "$Case - live status while processing packages"
    Assert-Equal $state.Row.Failed $false "$Case - fallback does not report a failed job"
    $failed = $Code -eq 7 -or $Case -in 'lateFailure','replaced','damagedCopy'
    Assert-Equal $view.Failed $failed "$Case - terminal result"
    Assert-Equal $view.Rows[0].State $(if ($Case -eq 'manual') { 'skipped' } else { 'reused' }) "$Case - fallback label"
    Assert-Equal (Test-Path $manual) $true "$Case - inapplicable manual package retained"
    $problems = Get-LogProblems -Path $LogPath -Noun 'update'
    Assert-Equal (@($problems.Problems | Where-Object Title -like '*Microsoft Update Catalog*').Count -gt 0) $true "$Case - correct catalog diagnostic"
    $success = $Code -eq 0 -and -not $failed
    $expected = if ($success) { 'updated' } elseif ($Case -eq 'replaced') { 'another capture' } else { 'original' }
    Assert-Equal ([IO.File]::ReadAllText($ImagePath)) $expected "$Case - published only after installation"
    Assert-Equal @(Get-ImageVersions -ImagePath $ImagePath).Count ([int]$success) "$Case - no redundant backup"
    if ($Case -ne 'manual') {
        Assert-Equal (($state.Packages -like '*.msu') -join ',') $cu "$Case - only target CU is passed to DISM"
        Assert-Equal ($state.Files -join ',') "$cp,$cu" "$Case - isolated checkpoint and target in staging"
        foreach ($p in $record,(Join-Path $store $cp),(Join-Path $store $cu)) {
            Assert-Equal (Test-Path -LiteralPath $p) (-not $success) "$Case - cleanup after publication only"
        }
        Assert-Equal (Test-Path (Join-Path $store 'unrelated.msu')) $true "$Case - unrelated cache file retained"
    }
    if ($failed) {
        Assert-Equal @(Get-ImageServicingHistory -ImagePath $ImagePath).Count 0 "$Case - no history written for an unpublished update"
        Assert-Equal @(Get-ChildItem -LiteralPath (Split-Path $ImagePath -Parent) -Filter '*.tmp' -Force).Count 0 "$Case - partial staging removed"
    } else {
        Assert-Equal $problems.Verdict 'Warnings' "$Case - recovered with warnings"
        $entries = @(Get-ImageServicingHistory -ImagePath $ImagePath)
        Assert-Equal $entries.Count 1 "$Case - attempt recorded"
    }
}
function Test-AlreadyInstalled([string]$Case) {
    # Patrick, 2026-12-13: an image an earlier job updated with KB5143899 downloaded it again.
    $state = @{ Case = $Case; Code = 0; Packages = @(); Finds = 0; Saves = 0 }
    if ($Case -in 'catalog', 'otherEdition', 'reinstall') { $state.Find = [pscustomobject]@{ Kb = 'KB5143899'; Title = '2026-12 Cumulative Update'; Urls = @('https://x/windows11.0-kb5143899-x64_b.msu') } }
    $folder = Join-Path $base "has-$Case"
    $ImagePath = Join-Path $folder 'Images/Example.wim'
    $WorkDir = Join-Path $folder 'work'
    $ProgressFile = Join-Path $folder 'progress.json'
    $LogPath = Join-Path $folder 'update.log'
    $updates = Join-Path $folder 'Updates'
    $store = Join-Path $updates 'Catalog/10.0.26200'
    [void][IO.Directory]::CreateDirectory($store)
    [void][IO.Directory]::CreateDirectory((Split-Path $ImagePath -Parent))
    [IO.File]::WriteAllText($ImagePath, 'original')
    $cp = 'windows11.0-kb5043080-x64_a.msu'
    $cu = 'windows11.0-kb5143899-x64_b.msu'
    if ($Case -eq 'cached') {
        foreach ($p in $cp, $cu) { [IO.File]::WriteAllText((Join-Path $store $p), 'data') }
        @{ kb = 'KB5143899'; files = @($cp, $cu); hashes = @{ $cp = Get-FileSha256 (Join-Path $store $cp); $cu = Get-FileSha256 (Join-Path $store $cu) }; saved = '2026-12-12' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $store 'latest-10.0.26200.json') -Encoding UTF8
    }
    $index = if ($Case -eq 'otherEdition') { 2 } else { 1 }
    Add-ImageServicingRecord -ImagePath $ImagePath -Results @([pscustomobject]@{ index = $index; package = $cu; result = 'Installed' }) -Date ([datetime]'2026-12-13 13:05')
    $LatestUpdate = $Case -ne 'manual'
    $PackagePath = @()
    if ($Case -eq 'manual') {
        $PackagePath = @(Join-Path $updates $cu)
        [IO.File]::WriteAllText($PackagePath[0], 'data')
    }
    $Index = @()
    $Cleanup = $false
    $ResetBase = $false
    if ($Case -in 'catalog','cached') {
        $PackagePath = @(Join-Path $updates $cp)
        [IO.File]::WriteAllText($PackagePath[0], 'leftover')
    }
    $Reinstall = $Case -eq 'reinstall'
    if ($Case -eq 'cacheBusy') {
        $other = [IO.File]::Open((Join-Path $store 'servicing.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        try { & $worker } finally { $other.Dispose() }
        Assert-Equal ((Get-Content -Raw $LogPath) -match 'Cannot lock the update cache') $true 'a second image cannot use the build cache concurrently'
        Assert-Equal "$($state.Finds)|$($state.Saves)|$([IO.File]::ReadAllText($ImagePath))" '0|0|original' 'busy cache leaves the image and downloads alone'
        return
    }
    & $worker
    $view = Get-BuildStepView (Read-BuildProgress $ProgressFile)
    if ($Case -eq 'reinstall') {
        Assert-Equal $state.Saves 1 'reinstall - Reinstall anyway downloads an update the history lists'
        return
    }
    if ($Case -eq 'otherEdition') {
        # Installed in another edition only: still downloaded for this one.
        Assert-Equal $state.Saves 1 'otherEdition - an update installed in another edition is still downloaded'
        return
    }
    Assert-Equal $view.Failed $false "$Case - already up to date is not a failure"
    Assert-Equal $state.Saves 0 "$Case - nothing downloaded"
    Assert-Equal $state.Packages.Count 0 "$Case - nothing passed to DISM"
    Assert-Equal ([IO.File]::ReadAllText($ImagePath)) 'original' "$Case - image left as it is"
    Assert-Equal @(Get-ImageVersions -ImagePath $ImagePath).Count 0 "$Case - no new version"
    Assert-Equal @(Get-ImageServicingHistory -ImagePath $ImagePath).Count 1 "$Case - no history entry added"
    Assert-Equal @($view.Rows | Where-Object State -ne 'skipped').Count 0 "$Case - every step skipped"
    $log = Get-Content -Raw -LiteralPath $LogPath
    if ($Case -eq 'cached') {
        # The catalog could not be reached: cached info never makes the image "up to date" (2026-12-13 list, item 7).
        Assert-Equal ($log -match 'already up to date') $false 'cached - the log never says up to date from cached info'
        Assert-Equal ($log -match 'Catalog unreachable, used cached info') $true 'cached - the log says the catalog was unreachable and cached info was used'
        Assert-Equal @($view.Rows | Where-Object { $_.Detail -match 'up to date' }).Count 0 'cached - no step says up to date'
        Assert-Equal @($view.Rows | Where-Object { $_.Detail -eq 'Catalog unreachable, used cached info' }).Count $view.Rows.Count 'cached - every step says the catalog was unreachable'
    } elseif ($Case -eq 'manual') {
        Assert-Equal ($log -match 'already up to date') $false 'manual installation makes no claim about catalog freshness'
        Assert-Equal ($log -match 'Selected packages already installed') $true 'manual result describes the selection'
    } else {
        Assert-Equal ($log -match 'already up to date') $true "$Case - log says the image is up to date"
    }
}

$base = Join-Path ([IO.Path]::GetTempPath()) ('offline-' + [guid]::NewGuid())
try {
    Test-ServicingRun 'cached' 0
    Test-ServicingRun 'mixed' 0
    Test-ServicingRun 'inapplicable' -2146498530
    Test-ServicingRun 'manual' -2146498530
    Test-ServicingRun 'failed' 7
    Test-ServicingRun 'duplicate' 0
    Test-ServicingRun 'lateFailure' 0
    Test-ServicingRun 'replaced' 0
    Test-ServicingRun 'lowSpace' 0
    Test-ServicingRun 'damagedCopy' 0
    Test-AlreadyInstalled 'cacheBusy'
    Test-AlreadyInstalled 'catalog'
    Test-AlreadyInstalled 'cached'
    Test-AlreadyInstalled 'manual'
    Test-AlreadyInstalled 'otherEdition'
    Test-AlreadyInstalled 'reinstall'

    # Another console holds the image's lock (2026-12-13 list, item 6): this update stops before touching anything.
    $state = @{ Case = 'locked'; Code = 0; Packages = @(); Finds = 0; Saves = 0 }
    $folder = Join-Path $base 'locked'
    $ImagePath = Join-Path $folder 'Images/Example.wim'
    $WorkDir = Join-Path $folder 'work'
    $ProgressFile = Join-Path $folder 'progress.json'
    $LogPath = Join-Path $folder 'update.log'
    [void][IO.Directory]::CreateDirectory((Split-Path $ImagePath -Parent))
    [IO.File]::WriteAllText($ImagePath, 'original')
    $lockFile = Join-Path $folder 'Images/Example.lock'
    ConvertTo-Json -InputObject ([pscustomobject]@{ computer = 'OTHER-PC'; user = 'CORP\pat'; operation = 'Rollback'; started = (Get-Date).ToUniversalTime().ToString('o'); pid = 1; processStart = 0; token = 'theirs' }) |
        Set-Content -LiteralPath $lockFile -Encoding ascii
    $LatestUpdate = $true; $PackagePath = @(); $Index = @(); $Cleanup = $false; $ResetBase = $false; $Reinstall = $false
    & $worker
    $view = Get-BuildStepView (Read-BuildProgress $ProgressFile)
    Assert-Equal $view.Failed $true 'locked - an image another console is changing is not updated'
    Assert-Equal ((Get-Content -Raw -LiteralPath $LogPath) -match 'Example is being changed: Rollback on OTHER-PC') $true 'locked - the log names who holds it'
    Assert-Equal "$($state.Finds)|$([IO.File]::ReadAllText($ImagePath))" '0|original' 'locked - nothing looked up, the image untouched'
    Assert-Equal ([IO.File]::Exists($lockFile)) $true 'locked - the other console''s lock is left in place'
} finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
Complete-Tests
