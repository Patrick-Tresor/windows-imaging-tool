# Offline fixtures for release selection, signed package validation and WUA discovery.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/UpdateCatalog.psm1') -Force -DisableNameChecking

$version = '10.0.26200.10253'
$rule = Get-ImageUpgradeOptions -Versions $version
Assert-Equal "$($rule.Target)|$($rule.KB)|$($rule.Ready)|$($rule.Build)" '26H2|KB5121794|True|26300' 'patched 25H2 still has a separate 26H2 upgrade'
Assert-Equal (@(Get-ImageUpgradeOptions -Versions '10.0.26100.9546').Target -join ',') '26H2,25H2' 'newest supported release first'
Assert-Equal (Get-ImageUpgradeOptions -Versions $version,'10.0.26200.9545').Ready $false 'one edition below the minimum requires a cumulative update'
Assert-Equal (Get-ImageUpgradeOptions -Versions $version,'10.0.26200.9546').Ready $true 'all editions meet the minimum'
Assert-Equal (Get-ImageUpgradeOptions -Versions '10.0.22621.2506').Target '23H2' '22H2 can enable 23H2'
Assert-Equal (Get-ImageUpgradeOptions -Versions '10.0.19044.1865').KB 'KB5015684' 'Windows 10 uses its own package'
foreach ($unsupported in '10.0.26300.10253','10.0.99999.1','6.1.26200.1234','bad','') {
    Assert-Equal @(Get-ImageUpgradeOptions -Versions $unsupported).Count 0 "no guessed path from '$unsupported'"
}
Assert-Equal @(Get-ImageUpgradeOptions -Versions $version,'10.0.26100.10253').Count 0 'mixed builds fail closed'
Assert-Equal @(Get-ImageUpgradeOptions -Versions $version,$version -Editions @(@{Architecture=9},@{Architecture=12})).Count 0 'mixed architectures fail closed'
Assert-Equal @(Get-ImageUpgradeOptions -Versions $version -Target 25H2).Count 0 'no self upgrade'
foreach ($edition in @(@{InstallationType='Server'},@{EditionId='EnterpriseS'},@{ImageName='Windows 11 IoT Enterprise LTSC'})) {
    Assert-Equal @(Get-ImageUpgradeOptions -Versions $version -Editions $edition).Count 0 'server and long-term servicing images excluded'
}
$rollup = @{PackageState='InstallPending'; PackageName='Package_for_RollupFix~31bf3856ad364e35~amd64~~26100.9546.1.1'}
Assert-Throws { Assert-UpgradePrerequisite $rule '10.0.26200.7000' @($rollup) } '*KB5124010*' 'pending rollup does not qualify'
$rollup.PackageState = 'Installed'
Assert-UpgradePrerequisite $rule '10.0.26200.7000' @($rollup)
$rollup.PackageName = $rollup.PackageName.Replace('26100','22621')
Assert-Throws { Assert-UpgradePrerequisite $rule '10.0.26200.7000' @($rollup) } '*KB5124010*' 'other family rollup does not qualify'
Assert-Throws { Get-UpgradeOutcome $rule $version '' $true } '*Cannot verify*' 'restart code alone cannot confirm an upgrade'
Assert-Throws { Get-UpgradeOutcome $rule '10.0.26300.9600' '' $false $version } '*lower*' 'never reduce the patch level'
Assert-Throws { Get-UpgradeOutcome $rule '10.0.26400.10253' 'Installed' $false } '*Unexpected*' 'unexpected result cannot publish'
Assert-Equal (Get-UpgradeOutcome $rule '10.0.26300.10253' 'Installed' $true) 'Restart required' 'target build with restart is explicit'

[xml]$xaml = Get-Content -LiteralPath (Join-Path $repo 'src/Console/UpdateImage.xaml') -Raw
Assert-Equal $xaml.SelectSingleNode('//*[@*[local-name()="Name"]="ChkUpgrade"]').IsChecked 'False' 'feature change is always opt-in'

$tempDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    [void][IO.Directory]::CreateDirectory($tempDir)
    $name = 'windows11.0-kb5121794-x64.cab'
    $content = @{ DownloadUrl = "https://example.invalid/$name" }
    $leaf = [pscustomobject]@{
        BundledUpdates = @(); DownloadContents = [Collections.ArrayList]@($content)
        EulaAccepted = $true; IsDownloaded = $true; MaxDownloadSize = 120KB; File = $name
    }
    $leaf | Add-Member ScriptMethod CopyFromCache {
        param($folder, $extract)
        if ($extract) { throw 'Unexpected extraction.' }
        [IO.File]::WriteAllText((Join-Path $folder $this.File), 'fixture')
    }
    $bundle = @{ BundledUpdates = @($leaf) }
    $searcher = [pscustomobject]@{ CanAutomaticallyUpgradeService=$true; Results=@{ResultCode=2; Updates=@($bundle)} }
    $searcher | Add-Member ScriptMethod Search { param($filter) $this.Results }
    $session = [pscustomobject]@{ ClientApplicationID=''; Searcher=$searcher }
    $session | Add-Member ScriptMethod CreateUpdateSearcher { $this.Searcher }
    $path = Save-EnablementPackage $rule 9 $tempDir $session
    Assert-Equal $path (Join-Path $tempDir $name) 'export only the matching standalone leaf from the configured service'
    Assert-Equal $searcher.CanAutomaticallyUpgradeService $false 'lookup does not upgrade the service'
    Assert-Throws { Save-EnablementPackage $rule 12 $tempDir $session } '*Found 0*' 'wrong service architecture ignored'
    $leaf.MaxDownloadSize = 4GB
    Assert-Throws { Save-EnablementPackage $rule 9 $tempDir $session } '*Found 0*' 'no whole operating system download'
    $leaf.MaxDownloadSize = 120KB
    $leaf.EulaAccepted = $false
    Assert-Throws { Save-EnablementPackage $rule 9 $tempDir $session } '*license*' 'no implicit license acceptance'
    $searcher.Results.Updates = @($leaf,$leaf)
    Assert-Throws { Save-EnablementPackage $rule 9 $tempDir $session } '*Found 2*' 'ambiguous matches refused'
    $searcher.Results.ResultCode = 4
    Assert-Throws { Save-EnablementPackage $rule 9 $tempDir $session } '*Place the official*' 'unavailable service describes manual fallback'

    $check = {
        param($path, $rule, $status, $subject)
        function Get-AuthenticodeSignature {
            param($LiteralPath)
            @{ Status=$status; SignerCertificate=@{Subject=$subject} }
        }
        Assert-EnablementFile -Path $path -Upgrade $rule -Architecture 9
    }
    $module = Get-Module UpdateCatalog
    $subject = 'CN=Microsoft Windows, O=Microsoft Corporation, C=US'
    & $module $check $path $rule 'Valid' $subject
    Assert-Throws { & $module $check $path $rule 'NotSigned' $subject } '*signature*' 'unsigned package rejected'
    Assert-Throws { & $module $check $path $rule 'Valid' 'O=Microsoft Corporation Example' } '*signature*' 'other publishers rejected'
    Assert-Throws { Assert-EnablementFile $path $rule 12 } '*architecture*' 'wrong local architecture rejected'
    $bad = Join-Path $tempDir ('windows11.0-kb5121794-x64_' + ('0' * 40) + '.msu')
    Copy-Item -LiteralPath $path -Destination $bad
    Assert-Throws { Assert-EnablementFile $bad $rule 9 } '*Checksum mismatch*' 'digest in a package name must match'
    # The name must be the package's own name from start to end, not one with something added before it.
    $renamed = Join-Path $tempDir 'copy-of-windows11.0-kb5121794-x64.msu'
    Copy-Item -LiteralPath $path -Destination $renamed
    Assert-Throws { & $module $check $renamed $rule 'Valid' $subject } '*filename*' 'a package name with text before it is refused'
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}
Complete-Tests
