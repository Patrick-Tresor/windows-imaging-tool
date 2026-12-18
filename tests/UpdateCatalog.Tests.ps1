# Tests for finding the latest cumulative update in the Microsoft Update Catalog (src/UpdateCatalog.psm1), with
# saved copies of the catalog's pages: no network.
# Run: powershell -File tests/UpdateCatalog.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/UpdateCatalog.psm1') -Force

Assert-Equal (Get-WindowsReleaseName -Build '10.0.26100.4349') 'Windows 11 Version 24H2' 'build 26100 is 24H2'
Assert-Equal (Get-WindowsReleaseName -Build '10.0.26300.10075') 'Windows 11 Version 26H2' 'build 26300 is 26H2'
Assert-Equal (Get-WindowsReleaseName -Build '19045') 'Windows 10 Version 22H2' 'build 19045 is Windows 10 22H2'
Assert-Equal (Get-WindowsReleaseName -Build '10.0.99999.1') $null 'an unknown build has no name'

# Rows as the catalog's search page writes them.
function New-Row($Id, $Title, $Date, $N) {
    "<tr id=""${Id}_R$N""><td><a id=""${Id}_link"" href=""javascript:void(0);"" onclick=""goToDetails(&quot;$Id&quot;);"" class=""contentTextItemSpacerNoBreakLink"">`r`n    $Title`r`n</a></td>" +
    "<td class=""resultsbottomBorder resultspadding"" id=""${Id}_C4_R$N"">$Date</td></tr>"
}
$ids = 1..7 | ForEach-Object { [guid]::NewGuid().ToString() }
$html = '<table>' + (@(
    New-Row $ids[0] '2026-09 Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5065426)' '9/9/2026' 1
    New-Row $ids[1] '2026-10 Cumulative Update for Windows 11, version 24H2 for x64-based Systems (KB5066835)' '10/14/2026' 2
    New-Row $ids[2] '2026-10 Cumulative Update Preview for Windows 11 Version 24H2 for x64-based Systems (KB5067036)' '10/28/2026' 3
    New-Row $ids[3] '2026-10 Cumulative Update for Windows 11 Version 24H2 for arm64-based Systems (KB5066835)' '10/14/2026' 4
    New-Row $ids[4] '2026-10 Dynamic Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5066835)' '10/14/2026' 5
    New-Row $ids[5] '2026-10 Cumulative Update for .NET Framework 3.5 and 4.8.1 for Windows 11 Version 24H2 for x64 (KB5066131)' '10/14/2026' 6
    New-Row $ids[6] '2026-10 Cumulative Update for Windows 11 Version 23H2 for x64-based Systems (KB5066793)' '10/14/2026' 7
) -join "`r`n") + '</table>'

$rows = @(ConvertFrom-CatalogSearch -Html $html)
Assert-Equal $rows.Count 7 'every search result row is read'
Assert-Equal "$($rows[1].Kb)|$($rows[1].Date.ToString('yyyy-MM-dd'))" 'KB5066835|2026-10-14' 'KB and date read from a row'
$best = Select-LatestCumulativeUpdate -Rows $rows -Release 'Windows 11 Version 24H2'
Assert-Equal $best.Id $ids[1] 'newest regular x64 update picked: not preview, arm64, dynamic, .NET or another version'
Assert-Equal (Select-LatestCumulativeUpdate -Rows $rows -Release 'Windows 10 Version 22H2') $null 'nothing for a release not in the results'
Assert-Equal @(ConvertFrom-CatalogSearch -Html '<html>no results</html>').Count 0 'a page with no results gives no rows'
# The live page (2026-12) puts the link id in single quotes and the build after the KB.
$liveId = [guid]::NewGuid().ToString()
$live = "<td class=""resultsbottomBorder resultspadding"" id=""${liveId}_C1_R0"">`r`n  <a id='${liveId}_link' href= ""javascript:void(0);"" onclick='goToDetails(""$liveId"");' class=""contentTextItemSpacerNoBreakLink"">`r`n    2026-12 Cumulative Update for Windows 11, version 25H2 for x64-based Systems (KB5143899) (26200.10253)`r`n  </a>`r`n</td>" +
    "<td class=""resultsbottomBorder resultspadding"" id=""${liveId}_C4_R0"">`r`n  12/11/2026`r`n</td>"
$liveRows = @(ConvertFrom-CatalogSearch -Html $live)
Assert-Equal "$($liveRows.Count)|$($liveRows[0].Kb)|$($liveRows[0].Date.ToString('yyyy-MM-dd'))" '1|KB5143899|2026-12-11' 'a row with the id in single quotes is read'
Assert-Equal (Select-LatestCumulativeUpdate -Rows $liveRows -Release 'Windows 11 Version 25H2').Id $liveId 'a title with the build after the KB is picked'

$dialog = @"
var downloadInformation = new Array();
downloadInformation[0] = new Object();
downloadInformation[0].files = new Array();
downloadInformation[0].files[0] = new Object();
downloadInformation[0].files[0].url = 'https://catalog.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/aaa/public/windows11.0-kb5066835-x64_abc.msu';
downloadInformation[0].files[1] = new Object();
downloadInformation[0].files[1].url = 'https://catalog.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/bbb/public/windows11.0-kb5043080-x64_def.msu';
"@
$urls = @(ConvertFrom-CatalogDownloadDialog -Html $dialog)
Assert-Equal $urls.Count 2 'both .msu links read from the download dialog'
Assert-Equal ((Get-UpdateFileOrder -Names @('windows11.0-kb5066835-x64_abc.msu', 'windows11.0-kb5043080-x64_def.msu')) -join ',') 'windows11.0-kb5043080-x64_def.msu,windows11.0-kb5066835-x64_abc.msu' 'checkpoint update (lower KB) applied first'

# The whole search with a fake catalog.
$requests = [Collections.Generic.List[string]]::new()
$fake = { param($Url, $Body) $requests.Add("$Url|$Body"); if ($Url -like '*Search.aspx*') { $html } else { $dialog } }.GetNewClosure()
$found = Find-LatestCumulativeUpdate -Build '10.0.26100.1' -Request $fake
Assert-Equal "$($found.Kb)|$($found.Urls.Count)" 'KB5066835|2' 'finds the update and its files'
Assert-Equal ($requests[1] -like "*DownloadDialog.aspx|updateIDs=*$($ids[1])*") $true 'asks the download dialog for that update'
$metadata = Find-LatestCumulativeUpdate -Build '10.0.26100.1' -MetadataOnly -Request $fake
Assert-Equal "$($metadata.Kb)|$($requests.Count)" 'KB5066835|3' 'opening the update dialog only reads the search page'
# 26H2 (26300) shares 25H2's update: when no row says 26H2, the 25H2 row is used.
$html25 = $html -replace 'Version 24H2', 'Version 25H2' -replace 'version 24H2', 'version 25H2'
$searches = [Collections.Generic.List[string]]::new()
$fake26 = { param($Url, $Body) if ($Url -like '*Search.aspx*') { $searches.Add($Url); if ($Url -like '*26H2*') { $html } else { $html25 } } else { $dialog } }.GetNewClosure()
$found26 = Find-LatestCumulativeUpdate -Build '10.0.26300.10075' -Request $fake26
Assert-Equal "$($found26.Kb)|$($searches.Count)|$($found26.Title -like '*25H2*')" 'KB5066835|2|True' '26H2 falls back to the 25H2 update'
Assert-Throws { Find-LatestCumulativeUpdate -Build '10.0.99999.1' -Request $fake } '*not one the tool knows*' 'unknown build: short message'
Assert-Throws { Find-LatestCumulativeUpdate -Build '10.0.26100.1' -Request { throw 'offline' } } '*Could not reach the Microsoft Update Catalog*' 'catalog unreachable: short message'
Assert-Throws { Find-LatestCumulativeUpdate -Build '10.0.26100.1' -Request { param($u, $b) '<html><body>new layout</body></html>' } } '*could not be read (its layout may have changed)*' 'catalog page not understood: says so, not "no update"'
Assert-Throws { Find-LatestCumulativeUpdate -Build '10.0.26100.1' -Request { param($Url, $Body) if ($Url -like '*Search*') { $html } else { 'nothing' } }.GetNewClosure() } '*no download link*' 'no link: short message'

# Which cumulative update a build holds: the catalog writes the build at the end of the title (checked live 2026-12-16).
$bIds = 1..4 | ForEach-Object { [guid]::NewGuid().ToString() }
$buildHtml = '<table>' + (New-Row $bIds[0] '2026-12 Cumulative Update for Windows 11, version 26H2 for arm64-based Systems (KB5143899) (26300.10253)' '12/9/2026' 1) +
    (New-Row $bIds[1] '2026-12 Dynamic Cumulative Update for Windows 11, version 26H2 for x64-based Systems (KB5143899) (26300.10253)' '12/9/2026' 2) +
    (New-Row $bIds[2] '2026-12 Cumulative Update for Windows 11, version 26H2 for x64-based Systems (KB5143899) (26300.10253)' '12/9/2026' 3) +
    (New-Row $bIds[3] '2026-11 Cumulative Update Preview for Windows 11, version 26H2 for x64-based Systems (KB5132057) (26300.10075)' '11/20/2026' 4) + '</table>'
$asked = [Collections.Generic.List[string]]::new()
$fakeBuild = { param($Url, $Body) $asked.Add($Url); $buildHtml }.GetNewClosure()
$cu = Find-CumulativeUpdateForBuild -Build '10.0.26300.10253' -Request $fakeBuild
Assert-Equal "$($cu.Kb)|$($cu.Month)|$($cu.Preview)|$($cu.Build)" 'KB5143899|2026-12|False|26300.10253' 'build lookup: x64 regular update for that exact build'
Assert-Equal ($asked[0] -like '*Search.aspx?q=26300.10253') $true 'build lookup: searches the catalog for the build'
$pv = Find-CumulativeUpdateForBuild -Build '10.0.26300.10075' -Request $fakeBuild
Assert-Equal "$($pv.Kb)|$($pv.Month)|$($pv.Preview)" 'KB5132057|2026-11|True' 'build lookup: a preview update is found and marked'
# 24H2/25H2/26H2 share the revision: a 26H2 build whose rows are titled 25H2 is found under 26200.
$html25b = $buildHtml -replace '26H2', '25H2' -replace '\(26300\.', '(26200.'
$asked25 = [Collections.Generic.List[string]]::new()
$cu25 = Find-CumulativeUpdateForBuild -Build '10.0.26300.10253' -Request { param($Url, $Body) $asked25.Add($Url); if ($Url -like '*q=26200.*') { $html25b } else { '<table></table>' } }.GetNewClosure()
Assert-Equal "$($cu25.Kb)|$($cu25.Build)|$($asked25.Count)" 'KB5143899|26300.10253|2' 'build lookup: falls back to the same revision of 25H2'
Assert-Equal (Find-CumulativeUpdateForBuild -Build '10.0.19045.6456' -Request { param($u, $b) '<table></table>' }) $null 'build lookup: a build with no titled update gives nothing'
Assert-Equal (Find-CumulativeUpdateForBuild -Build '10.0.26300' -Request $fakeBuild) $null 'build lookup: no revision, no lookup'
Assert-Throws { Find-CumulativeUpdateForBuild -Build '10.0.26300.10253' -Request { throw 'offline' } } '*Could not reach the Microsoft Update Catalog*' 'build lookup: catalog unreachable is said'

# Download into Updates: in apply order, a file already there is not downloaded again.
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('UpdateCatalog-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $tmp | Out-Null
    # Simulate both download transports in module scope. Neither should touch the network.
    $existing = Join-Path $tmp 'existing.msu'
    [IO.File]::WriteAllText($existing, 'complete')
    [IO.File]::WriteAllText("$existing.part", 'other writer')
    Assert-Throws {
        & (Get-Module UpdateCatalog) {
            param($path)
            function Start-BitsTransfer { throw 'BITS offline' }
            function Invoke-WebRequest {
                param($Uri, $OutFile, [switch]$UseBasicParsing)
                [IO.File]::WriteAllText($OutFile, 'partial')
                throw 'interrupted download'
            }
            Save-CatalogFile -Url 'https://example.invalid/test.msu' -Destination $path
        } $existing
    } '*interrupted download*' 'a download failure is reported'
    $mismatch = Join-Path $tmp ("update_" + ('a' * 40) + '.msu')
    [IO.File]::WriteAllText($mismatch, 'prior')
    Assert-Throws {
        & (Get-Module UpdateCatalog) {
            param($path)
            function Start-BitsTransfer { param($Destination) [IO.File]::WriteAllText($Destination, 'bad transfer') }
            Save-CatalogFile -Url 'https://example.invalid/test.msu' -Destination $path
        } $mismatch
    } '*checksum mismatch*' 'a download must match the hash in the catalog filename'
    Assert-Equal ([IO.File]::ReadAllText($mismatch)) 'prior' 'a bad download cannot replace the prior file'
    Assert-Equal ([IO.File]::ReadAllText($existing)) 'complete' 'interruption preserves the prior package'
    Assert-Equal ([IO.File]::ReadAllText("$existing.part")) 'other writer' 'each transfer owns its staging file'
    Assert-Equal @([IO.Directory]::GetFiles($tmp, '*.part')).Count 1 'the failed transfer cleaned its own staging file'
    Set-Content -LiteralPath (Join-Path $tmp 'windows11.0-kb5043080-x64_def.msu') -Value 'old'
    $got = [Collections.Generic.List[string]]::new()
    $downloadArgs = @{
        Build = '10.0.26100.1'
        Folder = $tmp
        Find = { param($Build) [pscustomobject]@{ Kb = 'KB5066835'; Urls = $urls } }.GetNewClosure()
        Download = { param($Url, $Path) $got.Add([IO.Path]::GetFileName($Path)); Set-Content -LiteralPath $Path -Value 'new' }.GetNewClosure()
    }
    $saved = Save-LatestCumulativeUpdate @downloadArgs
    Assert-Equal (($saved.Files | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ',') 'windows11.0-kb5043080-x64_def.msu,windows11.0-kb5066835-x64_abc.msu' 'files returned in apply order'
    Assert-Equal $got.Count 2 'a file with no checksum record must be downloaded too'
    $got.Clear()
    $null = Save-LatestCumulativeUpdate @downloadArgs
    Assert-Equal $got.Count 0 'verified packages are reused'
    Set-Content -LiteralPath $saved.Files[0] -Value 'bad'
    Assert-Equal ($null -eq (Get-SavedCumulativeUpdate -Build $downloadArgs.Build -Folder $tmp)) $true 'offline fallback rejects same-size corruption'
    $null = Save-LatestCumulativeUpdate @downloadArgs
    Assert-Equal ($got -join ',') 'windows11.0-kb5043080-x64_def.msu' 'only the damaged download is replaced'
    # The day the catalog can't be read: the update downloaded last time for that release.
    $last = Get-SavedCumulativeUpdate -Build '10.0.26100.4652' -Folder $tmp
    Assert-Equal "$($last.Kb)|$((@($last.Files) | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ',')" 'KB5066835|windows11.0-kb5043080-x64_def.msu,windows11.0-kb5066835-x64_abc.msu' 'saved: the same KB and files, for any revision of the release'
    Assert-Equal ($null -eq (Get-SavedCumulativeUpdate -Build '10.0.22631.1' -Folder $tmp)) $true 'another release: nothing saved'
    Remove-Item -LiteralPath (Join-Path $tmp 'windows11.0-kb5066835-x64_abc.msu')
    Assert-Equal ($null -eq (Get-SavedCumulativeUpdate -Build '10.0.26100.1' -Folder $tmp)) $true 'a file gone: not used'
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# The script and the window use it.
$script = Get-Content -Raw (Join-Path $repo 'src/Update-OfflineImage.ps1')
Assert-Equal ($script -match 'Save-LatestCumulativeUpdate') $true 'Update-OfflineImage -LatestUpdate downloads the update'
# Checkpoint updates: only the newest Windows cumulative update goes to DISM, which reads the checkpoint beside it
# (adding KB5043080 on its own failed with 0x80070228 on Patrick's 25H2 image, 2026-12-13).
$upd = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'Updates'); $other = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'Other')
$cp = [IO.Path]::Combine($upd, 'windows11.0-kb5043080-x64_953449672073f8fb99badb4cc6d5d7849b9c83e8.msu')
$lcu = [IO.Path]::Combine($upd, 'windows11.0-kb5143899-x64_d866c29a70d6675bcaee067dc5e21d20e05c889e.msu')
$net = [IO.Path]::Combine($upd, 'windows11.0-kb5049622-x64-ndp481_abc.msu')
$blocked = try { $null = Get-CheckpointPlan -Paths @($lcu, 'copy-kb5112000-x64.msu'); $false } catch { $true }
Assert-Equal $blocked $true 'reject unclassified MSUs alongside a cumulative update'
$link = 'https://example.invalid/windows11.0-kb5043080-x64.msu?token=test'
Assert-Equal (@(ConvertFrom-CatalogDownloadDialog "files[0].url = '$link';")[0]) $link 'preserve query strings on dependencies'
$plan = Get-CheckpointPlan -Paths @($cp, $lcu, $net)
Assert-Equal "$((@($plan.Apply) | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ',')|$([IO.Path]::GetFileName(@($plan.Checkpoints)[0]))|$($plan.Together)" "$([IO.Path]::GetFileName($lcu)),$([IO.Path]::GetFileName($net))|$([IO.Path]::GetFileName($cp))|True" 'checkpoint: DISM gets the newest cumulative update and .NET, not KB5043080 on its own'
$plan = Get-CheckpointPlan -Paths @([IO.Path]::Combine($other, [IO.Path]::GetFileName($cp)), $lcu)
Assert-Equal "$(@($plan.Apply).Count)|$($plan.Together)" '1|False' 'checkpoint in another folder: the caller puts them together'
$plan = Get-CheckpointPlan -Paths @($lcu, $net)
Assert-Equal "$(@($plan.Apply).Count)|$(@($plan.Checkpoints).Count)" '2|0' 'one cumulative update: every file is added as before'
$otherCu = $lcu.Replace('5143899','5999999')
foreach ($case in @(
    @{ Paths = @($cp) }
    @{ Paths = @($cp, $net) }
    @{ Paths = @($cp, $lcu.Replace('x64','arm64')) }
    @{ Paths = @($cp, $lcu.Replace('windows11','windows10')) }
    @{ Paths = @($cp, $lcu); Build = '10.0.22631.1' }
    @{ Paths = @($lcu); Architecture = '12' }
    @{ Paths = @($lcu, $otherCu) }
    @{ Paths = @($cp, $cp.Replace('95344967','abcdef12'), $lcu) }
    @{ Paths = @($lcu.Replace('x64','amd64'), $otherCu.Replace('x64','amd64')) }
    @{ Paths = @($cp, $lcu); CatalogKb = 'KB5000000'; CatalogFiles = @($cp,$lcu) }
)) {
    $blocked = try { $null = Get-CheckpointPlan @case; $false } catch { $true }
    Assert-Equal $blocked $true "reject incompatible or ambiguous packages $($case.Paths -join ', ')"
}
$bundle = @($otherCu, $lcu)
$plan = Get-CheckpointPlan -Paths $bundle -CatalogKb KB5143899 -CatalogFiles $bundle -Build 10.0.26200.1 -Architecture 9
Assert-Equal ($plan.Apply -join ',') $lcu 'catalog identifies target even with a higher numbered dependency'
Assert-Equal ($script -match 'Get-CheckpointPlan -Paths') $true 'Update-OfflineImage leaves the checkpoint to DISM'

# After a successful update, the files it added are deleted from Updates (Patrick, 2026-12-13), and only those.
$upd = [IO.Path]::Combine([IO.Path]::GetTempPath(), "upd-$([guid]::NewGuid().ToString('N'))")
$elsewhere = [IO.Path]::Combine($upd, 'Elsewhere')
[void][IO.Directory]::CreateDirectory($elsewhere)
try {
    $cpU = [IO.Path]::Combine($upd, 'windows11.0-kb5043080-x64_abc.msu')
    $lcuU = [IO.Path]::Combine($upd, 'windows11.0-kb5143899-x64_def.msu')
    $keep = [IO.Path]::Combine($upd, 'windows11.0-kb5000001-x64_keep.msu')
    $outside = [IO.Path]::Combine($elsewhere, 'windows11.0-kb5000002-x64.msu')
    foreach ($f in $cpU, $lcuU, $keep, $outside) { [IO.File]::WriteAllText($f, 'x') }
    [IO.File]::WriteAllText([IO.Path]::Combine($upd, 'latest-10.0.26200.json'), '{"kb":"KB5143899","files":["windows11.0-kb5043080-x64_abc.msu","windows11.0-kb5143899-x64_def.msu"],"saved":"2026-12-13"}')
    [IO.File]::WriteAllText([IO.Path]::Combine($upd, 'latest-10.0.26100.json'), '{"kb":"KB5000001","files":["windows11.0-kb5000001-x64_keep.msu"],"saved":"2026-12-01"}')
    $r = Remove-AppliedUpdateFiles -Folder $upd -Paths @($cpU, $lcuU, $outside)
    Assert-Equal (@($r.Deleted | Sort-Object) -join ',') 'latest-10.0.26200.json,windows11.0-kb5043080-x64_abc.msu,windows11.0-kb5143899-x64_def.msu' 'applied update: both .msu files and their latest-*.json deleted'
    Assert-Equal "$([IO.File]::Exists($keep))|$([IO.File]::Exists($outside))|$([IO.File]::Exists([IO.Path]::Combine($upd, 'latest-10.0.26100.json')))" 'True|True|True' 'files not applied, outside Updates, and other releases'' records are kept'
} finally { Remove-Item -LiteralPath $upd -Recurse -Force -ErrorAction SilentlyContinue }
Assert-Equal ($script -match 'Remove-AppliedUpdateFiles -Folder \$updatesDir') $true 'Update-OfflineImage deletes the applied files after the image is saved'
$okAt = $script.IndexOf('Remove-AppliedUpdateFiles -Folder'); $catchAt = $script.IndexOf("`ncatch {")
Assert-Equal ($okAt -gt $script.IndexOf('Save-ImageVersion') -and $okAt -lt $catchAt) $true 'files are deleted only on the success path, after the new image is saved'

# Latest update on: Windows updates left in Updates by an earlier failed run are left out, not refused (2026-12-13 review).
$top = Join-Path ([IO.Path]::GetTempPath()) "upd-$([guid]::NewGuid())"
$catDir = [IO.Path]::Combine($top, 'Catalog', '10.0.26200')
[void][IO.Directory]::CreateDirectory($catDir)
try {
    $catFiles = @([IO.Path]::Combine($catDir, 'windows11.0-kb5043080-x64_aa.msu'), [IO.Path]::Combine($catDir, 'windows11.0-kb5072033-x64_bb.msu'))
    foreach ($f in $catFiles) { [IO.File]::WriteAllText($f, 'catalog') }
    $picked = @(
        [IO.Path]::Combine($top, 'windows11.0-kb5043080-x64_aa.msu')
        [IO.Path]::Combine($top, 'windows11.0-kb5068861-x64_cc.msu')
        [IO.Path]::Combine($top, 'windows11.0-kb5054979-x64-ndp481_dd.msu')
        [IO.Path]::Combine($top, 'ssu-26100.1-x64.msu')
        [IO.Path]::Combine($top, 'language-fix.cab')
        $catFiles[1]
    )
    foreach ($f in $picked) { if (-not [IO.File]::Exists($f)) { [IO.File]::WriteAllText($f, 'catalog') } }
    $pick = Select-ManualUpdatePackages -Paths $picked -CatalogFiles $catFiles
    Assert-Equal (@($pick.Skipped) -join ',') 'windows11.0-kb5043080-x64_aa.msu,windows11.0-kb5068861-x64_cc.msu' 'old Windows cumulative updates and same-size copies of catalog files are left out'
    Assert-Equal (@($pick.Keep | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ',') 'windows11.0-kb5054979-x64-ndp481_dd.msu,ssu-26100.1-x64.msu,language-fix.cab' '.NET, servicing stack and other packages are kept; the catalog file itself is not repeated'
    $plan = Get-CheckpointPlan -Paths (@($pick.Keep) + $catFiles) -CatalogKb KB5072033 -CatalogFiles $catFiles -Build 10.0.26200.8037 -Architecture 9
    Assert-Equal $plan.Newest $catFiles[1] 'what is kept passes the checkpoint plan, with the catalog update as the target'
    # Same name, other content: ambiguous, so it is kept and the job refuses it (#285).
    $other = [IO.Path]::Combine($top, 'windows11.0-kb5072033-x64_bb.msu')
    [IO.File]::WriteAllText($other, 'a different package')
    $pick = Select-ManualUpdatePackages -Paths @($other) -CatalogFiles $catFiles
    Assert-Equal (@($pick.Keep) -join ',') $other 'a same-named file with other content is not silently left out'
    # Same name AND same size, other content (2026-12-13 list, item 3): SHA-256 tells them apart.
    [IO.File]::WriteAllText($other, 'CATALOG')
    Assert-Equal ([IO.FileInfo]::new($other).Length) ([IO.FileInfo]::new($catFiles[1]).Length) 'test setup: both files have the same size'
    $pick = Select-ManualUpdatePackages -Paths @($other) -CatalogFiles $catFiles
    Assert-Equal (@($pick.Keep) -join ',') $other 'a same-named, same-size file with other content is kept (compared by SHA-256), so the job refuses it'
    Assert-Equal (@($pick.Skipped).Count) 0 'and it is not reported as a copy of the catalog file'
    [IO.File]::WriteAllText($other, 'catalog')
    $pick = Select-ManualUpdatePackages -Paths @($other) -CatalogFiles $catFiles
    Assert-Equal (@($pick.Skipped) -join ',') 'windows11.0-kb5072033-x64_bb.msu' 'an exact copy (same SHA-256) is left out'
    Assert-Equal (Get-FileSha256 -Path $other) '652F55016243BF1B9F1BBEA46D5749EF892DBE394E46DE9D66AB1AACF0B4AF57' 'Get-FileSha256 gives the SHA-256 in hex'
    Assert-Equal (Test-SameFileContent -Path $other -Other ([IO.Path]::Combine($top, 'missing.msu'))) $false 'a missing file is never the same content'
} finally { Remove-Item -LiteralPath $top -Recurse -Force -ErrorAction SilentlyContinue }
Assert-Equal ($script -match 'Select-ManualUpdatePackages -Paths') $true 'Update-OfflineImage filters the hand-picked packages when Latest update is on'

# An enablement package (KB5121794: 25H2 -> 26H2) is not a cumulative update (2026-12-15 review): with Latest update on
# it was left out as an "old cumulative update", and next to a hand-picked cumulative update the job refused both.
$ekb = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'Updates', 'windows11.0-kb5121794-x64.msu')
Assert-Equal "$(Test-EnablementPackage -Name ([IO.Path]::GetFileName($ekb)))|$(Test-EnablementPackage -Name 'windows11.0-kb5143899-x64_d8.msu')" 'True|False' 'the 26H2 enablement package is known, a cumulative update is not'
$pick = Select-ManualUpdatePackages -Paths @($ekb) -CatalogFiles @($lcu)
Assert-Equal "$(@($pick.Keep) -join ',')|$(@($pick.Skipped).Count)" "$ekb|0" 'Latest update on: the enablement package is kept'
$plan = Get-CheckpointPlan -Paths @($lcu, $ekb) -CatalogKb KB5143899 -CatalogFiles @($lcu) -Build 10.0.26200.1 -Architecture 9
Assert-Equal "$($plan.Newest)|$(@($plan.Apply) -join ',')" "$lcu|$lcu,$ekb" 'catalog update + enablement package: both added, cumulative update first'
$plan = Get-CheckpointPlan -Paths @($lcu, $ekb) -Build 10.0.26200.1 -Architecture 9
Assert-Equal "$($plan.Newest)|$(@($plan.Apply).Count)" "$lcu|2" 'picked by hand: the cumulative update is the target, the enablement package is not refused'
$ssu = 'SSU-26200-x64.cab'
$plan = Get-CheckpointPlan -Paths @($net, $ekb, $lcu, $ssu, $cp) -Build 10.0.26200.1 -Architecture 9
Assert-Equal ($plan.Apply -join ',') "$ssu,$lcu,$ekb,$net" 'manual input order cannot put enablement ahead of the cumulative update or the SSU'
$plan = Get-CheckpointPlan -Paths @($ekb) -Build 10.0.26200.1 -Architecture 9
Assert-Equal "$(@($plan.Apply) -join ',')|$($null -eq $plan.Newest)" "$ekb|True" 'the enablement package alone is added as it is'
$blocked = try { $null = Get-CheckpointPlan -Paths @($ekb.Replace('x64', 'arm64')) -Build 10.0.26200.1 -Architecture 9; $false } catch { $true }
Assert-Equal $blocked $true 'an enablement package for another architecture is still refused'

$window = Get-Content -Raw (Join-Path $repo 'src/Console/UpdateImage.ps1')
[xml]$layout = Get-Content -Raw (Join-Path $repo 'src/Console/UpdateImage.xaml')
$latest = $layout.SelectSingleNode('//*[@*[local-name()="Name"]="ChkLatestUpdate"]')
Assert-Equal ($latest.GetAttribute('IsChecked') -eq 'True' -and @($latest.ParentNode.LocalName, $latest.ParentNode.ParentNode.LocalName) -contains 'Expander') $true 'catalog lookup defaults on and can be changed under Advanced update sources'
Assert-Equal ($window -match 'ChkLatestUpdate\.IsChecked') $true 'Update image uses the operator''s catalog lookup choice'

Complete-Tests
