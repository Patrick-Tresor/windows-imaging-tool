# Supported feature transitions, newest first. Each row needs an explicit Microsoft
# enablement KB and a minimum cumulative revision. Never infer a path by build order.
$script:UpgradeRules = @(
    [pscustomobject]@{ Target='26H2'; KB='KB5121794'; Sources=@(26100,26200); Build=26300; Minimum=9546; Prerequisite='KB5124010' }
    [pscustomobject]@{ Target='25H2'; KB='KB5054156'; Sources=@(26100); Build=26200; Minimum=5074; Prerequisite='KB5064081' }
    [pscustomobject]@{ Target='23H2'; KB='KB5027397'; Sources=@(22621); Build=22631; Minimum=2506; Prerequisite='KB5031455' }
    [pscustomobject]@{ Target='22H2'; KB='KB5015684'; Sources=@(19041,19042,19043,19044); Build=19045; Minimum=1865; Prerequisite='KB5015878' }
    [pscustomobject]@{ Target='21H2'; KB='KB5003791'; Sources=@(19041,19042,19043); Build=19044; Minimum=1237; Prerequisite='KB5005565' }
)

function Get-ImageUpgradeOptions {
    # The same rules drive the dialog and the worker. The worker always reads
    # fresh metadata under the image lock, including the least current edition.
    param([string[]]$Versions, [string]$Target, [object[]]$Editions = @())
    if (-not $Versions) { return }
    $parsed = @($Versions | ForEach-Object { $_ -as [version] })
    if ($parsed.Count -ne $Versions.Count -or @($parsed | Where-Object { $_.Major -ne 10 -or $_.Minor -ne 0 -or $_.Build -ne $parsed[0].Build })) { return }
    if ($Editions.Count -and $Editions.Count -ne $Versions.Count) { return }
    $architectures = @($Editions | ForEach-Object { "$($_.Architecture)" } | Select-Object -Unique)
    if ($architectures.Count -gt 1) { return }
    foreach ($e in $Editions) {
        if (($e.InstallationType -and $e.InstallationType -ne 'Client') -or
            $e.EditionId -match 'Server|EnterpriseS|EnterpriseG|IoT|LTSC' -or $e.ImageName -match '\b(Server|LTSC|LTSB)\b') { return }
    }
    foreach ($rule in $script:UpgradeRules) {
        if ($parsed[0].Build -notin $rule.Sources -or ($Target -and $Target -ne $rule.Target)) { continue }
        [pscustomobject]@{
            Target = $rule.Target; KB = $rule.KB; Build = $rule.Build; Minimum = $rule.Minimum
            Source = $parsed[0].Build; Prerequisite = $rule.Prerequisite
            Ready = -not @($parsed | Where-Object { $_.Revision -lt $rule.Minimum })
            Label = "$($rule.Target)  ($($rule.KB))"
        }
    }
}

function Get-UpgradeArchitecture([string]$Architecture) {
    switch -Regex ($Architecture) {
        '^(9|amd64|x64)$' { 'x64' }
        '^(12|arm64)$' { 'arm64' }
        '^(0|x86)$' { 'x86' }
        default { throw "Unsupported image architecture '$Architecture'." }
    }
}

function Test-UpgradeFileName([string]$Name, $Upgrade, [string]$Architecture) {
    $arch = Get-UpgradeArchitecture $Architecture
    $pattern = if ($arch -eq 'x64') { '(?:x64|amd64)' } else { $arch }
    $major = if ($Upgrade.Build -ge 22000) { 11 } else { 10 }
    $Name -match "^windows$major\.0-$($Upgrade.KB)-$pattern(?:_[a-f0-9]{40}|_[a-f0-9]{64})?\.(cab|msu)$"
}

function Get-StandaloneUpgrade {
    # WUA can expose a feature update as an entire UUP bundle. Only download
    # a single matching leaf via the configured service. Never accept a license,
    # download an OS bundle, or install updates on the servicing computer.
    param($Update, $Upgrade, [string]$Architecture)
    if ($Update.BundledUpdates.Count) {
        foreach ($item in $Update.BundledUpdates) { Get-StandaloneUpgrade $item $Upgrade $Architecture }
        return
    }
    if ($Update.DownloadContents.Count -ne 1 -or $Update.MaxDownloadSize -gt 200MB) { return }
    $uri = $Update.DownloadContents.Item(0).DownloadUrl -as [uri]
    if (-not $uri -or -not $uri.IsAbsoluteUri) { return }
    $file = [IO.Path]::GetFileName($uri.AbsolutePath)
    if (Test-UpgradeFileName $file $Upgrade $Architecture) { $Update }
}

function Save-EnablementPackage {
    param($Upgrade, [string]$Architecture, [string]$Folder, $Session)
    $ErrorActionPreference = 'Stop'
    try {
        if (-not $Session) { $Session = New-Object -ComObject Microsoft.Update.Session }
        $Session.ClientApplicationID = 'Windows Imaging Tool'
        $searcher = $Session.CreateUpdateSearcher()
        $searcher.CanAutomaticallyUpgradeService = $false
        $found = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0")
        if ($found.ResultCode -ne 2) { throw "Update search returned $($found.ResultCode)." }
        $candidates = @(foreach ($u in $found.Updates) { Get-StandaloneUpgrade $u $Upgrade $Architecture })
        if ($candidates.Count -ne 1) { throw "Found $($candidates.Count) standalone packages for this PC." }
        $update = $candidates[0]
        if (-not $update.EulaAccepted) { throw 'The package requires license acceptance through Windows Update.' }
        if (-not $update.IsDownloaded) {
            $list = New-Object -ComObject Microsoft.Update.UpdateColl
            [void]$list.Add($update)
            $downloader = $Session.CreateUpdateDownloader()
            $downloader.Updates = $list
            if ($downloader.Download().ResultCode -ne 2) { throw 'Windows Update could not download this package.' }
        }
        # WUA verifies the download against the service metadata before exporting it.
        [void]$update.CopyFromCache($Folder, $false)
        $files = @(Get-ChildItem -LiteralPath $Folder -File -Recurse | Where-Object { Test-UpgradeFileName $_.Name $Upgrade $Architecture })
        if ($files.Count -ne 1) { throw 'The download has no unique standalone CAB or MSU.' }
        $files[0].FullName
    } catch {
        throw "Unable to retrieve $($Upgrade.KB) via Windows Update or WSUS. $($_.Exception.Message) Place the official $Architecture package in Updates and retry. See https://support.microsoft.com/help/$($Upgrade.KB.Substring(2))."
    }
}

function Assert-EnablementFile {
    # Validate the private staged file. DISM additionally checks the internal
    # servicing catalogs on the disposable image copy before publication.
    param([string]$Path, $Upgrade, [string]$Architecture)
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if (-not $file.Length -or -not (Test-UpgradeFileName $file.Name $Upgrade $Architecture)) {
        throw "Expected the original $($Upgrade.KB) package for $(Get-UpgradeArchitecture $Architecture). Check its filename and architecture."
    }
    if ($file.Name -match '_([a-f0-9]{40}|[a-f0-9]{64})\.') {
        $digest = $Matches[1]
        $alg = if ($digest.Length -eq 64) { 'SHA256' } else { 'SHA1' }
        if ((Get-FileHash -LiteralPath $Path -Algorithm $alg -ErrorAction Stop).Hash -ne $digest) { throw "Checksum mismatch for $($file.Name)." }
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') {
        throw "Cannot verify a trusted Microsoft signature on $($file.Name)."
    }
}

function Assert-UpgradePrerequisite {
    param($Upgrade, [version]$Version, [object[]]$Packages)
    if ($Version.Build -ne $Upgrade.Source) { throw "The selected edition changed before servicing." }
    if ($Version.Revision -ge $Upgrade.Minimum) { return }
    # Offline DISM can still report the original image version after a CU.
    # Only an installed rollup from this servicing family proves readiness.
    $base = if ($Upgrade.Source -ge 26100) { 26100 } elseif ($Upgrade.Source -ge 22621) { 22621 } else { 19041 }
    foreach ($pkg in $Packages) {
        if ($pkg.PackageState -eq 'Installed' -and $pkg.PackageName -match '^Package_for_RollupFix~31bf3856ad364e35~[^~]+~~(\d+)\.(\d+)\.' -and
            [int]$Matches[1] -in @($base, $Upgrade.Source) -and [int]$Matches[2] -ge $Upgrade.Minimum) { return }
    }
    throw "$($Upgrade.Target) requires $($Upgrade.Prerequisite) or later. Finish the cumulative update and any required restart first."
}

function Get-UpgradeOutcome {
    # A zero DISM exit code alone cannot prove the requested release is in the export.
    param($Upgrade, [version]$Version, [string]$PackageState, [bool]$Restart, [version]$Original)
    if ($Original -and $Version.Revision -lt $Original.Revision) {
        throw "Upgrade would lower the cumulative revision from $Original to $Version."
    }
    if ($Version.Major -ne 10 -or $Version.Minor -ne 0 -or $Version.Build -notin @($Upgrade.Build, $Upgrade.Source)) {
        throw "Unexpected Windows build $Version after upgrading to $($Upgrade.Target)."
    }
    if ($Version.Build -eq $Upgrade.Build -and $Version.Revision -ge $Upgrade.Minimum) {
        if ($Restart -or $PackageState -eq 'InstallPending') { return 'Restart required' }
        return 'Verified'
    }
    if ($Version.Build -eq $Upgrade.Source -and $PackageState -in 'Installed','InstallPending') { return 'Pending first boot' }
    throw "Cannot verify $($Upgrade.Target) or a pending $($Upgrade.KB) on build $Version. Original image preserved."
}
