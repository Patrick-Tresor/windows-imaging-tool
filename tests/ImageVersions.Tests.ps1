# Plain-PowerShell tests for image versions and rollback. Run: pwsh -File tests/ImageVersions.Tests.ps1
# Works on Windows and Linux; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
Import-Module (Join-Path $repo 'src/ImageVersions.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("imaging-versions-" + [guid]::NewGuid())
try {
    Initialize-ContentRoot -Path $root
    $images = Join-Path $root 'Images'
    $wim = Join-Path $images 'Win11.wim'
    Set-Content $wim 'v1'
    Set-Content (Join-Path $images 'Win11.updates.json') '{"history":[{"date":"v1"}]}'

    # Keep a copy: the current image stays, a version appears with its history and note.
    $v1 = Save-ImageVersion -ImagePath $wim -Note 'Known good' -Date ([datetime]'2026-10-01 09:00')
    Assert-Equal $v1.Version '20261001-0900' 'version is named after its time stamp'
    Assert-Equal (Get-Content $wim) 'v1' 'keeping a copy leaves the current image in place'
    Assert-Equal (Test-Path (Join-Path $v1.Folder 'Win11.updates.json')) $true 'the update history travels with the version'
    Assert-Equal $v1.Note 'Known good' 'the note is stored'
    $again = Save-ImageVersion -ImagePath $wim -Date ([datetime]'2026-10-01 09:00')
    Assert-Equal $again.Version '20261001-0900-2' 'a second copy in the same minute gets a suffix'
    Remove-ImageVersion -ImagePath $wim -Version $again.Version

    # Recapture-style replacement: move the current image out, put a new one in.
    $v2 = Save-ImageVersion -ImagePath $wim -Move -Reason 'Replaced by a new capture' -Date ([datetime]'2026-10-15 14:30')
    Assert-Equal (Test-Path $wim) $false 'moving empties the current slot'
    Assert-Equal (Test-Path (Join-Path $images 'Win11.updates.json')) $true 'moving keeps the update history with the image slot'
    Assert-Equal (Test-Path (Join-Path $v2.Folder 'Win11.updates.json')) $true 'the version gets a copy of the update history'
    Set-Content $wim 'v3'

    # A backup from before version.json existed (no version.json) is listed too.
    $legacy = Join-Path $images 'Previous/Win11_20261020-0800'
    New-Item -ItemType Directory -Path $legacy -Force | Out-Null
    Set-Content (Join-Path $legacy 'Win11.wim') 'v2b'
    # A folder for another image whose name starts the same way is not.
    New-Item -ItemType Directory -Path (Join-Path $images 'Previous/Win11_Lab_20261020-0800') -Force | Out-Null
    Set-Content (Join-Path $images 'Previous/Win11_Lab_20261020-0800/Win11_Lab.wim') 'lab'

    $list = @(Get-ImageVersions -ImagePath $wim)
    Assert-Equal ($list.Version -join ',') '20261020-0800,20261015-1430,20261001-0900' 'versions are listed newest first'
    Assert-Equal ($list | Where-Object Version -eq '20261020-0800').Reason 'Kept by an offline update' 'offline update backups are listed'
    Assert-Equal (Get-ImageVersionPath -ImagePath $wim -Version '20261001-0900') (Join-Path $v1.Folder 'Win11.wim') 'a version resolves to its archived file'
    Assert-Equal (Get-ImageVersionPath -ImagePath $wim -Version '') $wim 'no version resolves to the current image'
    Assert-Throws { Get-ImageVersionPath -ImagePath $wim -Version '20250101-0000' } 'a missing version throws'
    Assert-Throws { Get-ImageVersionPath -ImagePath $wim -Version '..\x' } 'a malformed version throws'

    # Rollback: current is archived, the chosen version is copied back and stays archived.
    $old = Restore-ImageVersion -ImagePath $wim -Version '20261001-0900' -Date ([datetime]'2026-10-22 16:00')
    Assert-Equal (Get-Content $wim) 'v1' 'rollback makes the chosen version current'
    Assert-Equal (Get-Content (Join-Path $old.Folder 'Win11.wim')) 'v3' 'the image rolled away from is kept'
    Assert-Equal $old.Reason 'Replaced by a rollback to 20261001-0900' 'the kept image says why'
    Assert-Equal (Test-Path (Join-Path $v1.Folder 'Win11.wim')) $true 'the restored version stays archived for pinned answer files'
    Assert-Equal ((Get-Content -Raw (Join-Path $images 'Win11.updates.json')).Trim()) '{"history":[{"date":"v1"}]}' 'rollback restores the matching update history'
    Set-Content (Join-Path $v1.Folder 'Win11.wim') 'v1'
    Assert-Equal (Get-Content (Join-Path $v1.Folder 'Win11.wim')) 'v1' 'the chosen version is still archived after a rollback'

    # An .esd moves like a .wim.
    Set-Content (Join-Path $images 'Big.esd') 'a'
    $big = Save-ImageVersion -ImagePath (Join-Path $images 'Big.esd') -Move
    Assert-Equal ((Get-ChildItem $big.Folder -Filter *.esd).Name -join ',') 'Big.esd' 'an .esd image is archived'

    # Answer files: version pinned in XML, round trip, validation, console issues.
    $answerPath = Get-AnswerFilePath -ContentRoot $root -Name 'Default'
    $a = Read-AnswerFile -Path $answerPath -SkipValidation
    Assert-Equal "$($a.ImageVersion)" '' 'the sample answer file uses the current image'
    $a.ImageFile = 'Images\Win11.wim'
    $a.ImageVersion = '20261015-1430'
    Export-AnswerFile -Answer $a -Path $answerPath
    $b = Read-AnswerFile -Path $answerPath -SkipValidation
    Assert-Equal $b.ImageVersion '20261015-1430' 'the version survives a save'
    Assert-Equal (@(Get-AnswerFileIssues -ContentRoot $root -Answer $b).Count) 0 'a pinned version that exists is not a problem'
    $b.ImageVersion = '20250101-0000'
    Assert-Equal (@(Get-AnswerFileIssues -ContentRoot $root -Answer $b) -join '') 'Version 20250101-0000 of Images\Win11.wim is no longer in Images\Previous.' 'a pinned version that is gone is reported'
    $b.ImageVersion = 'latest'
    Assert-Equal (@(Test-AnswerFile $b).Count) 1 'a version that is not a time stamp is invalid'

    $lab = Get-NewAnswer -Name 'Lab'
    $lab.ImageFile = 'Images\Win11.wim'
    Export-AnswerFile -Answer $lab -Path (Get-AnswerFilePath -ContentRoot $root -Name 'Lab')

    Assert-Equal ((Get-ImageUsage -ContentRoot $root)['Win11.wim'] -join ', ') 'Default (version 20261015-1430), Lab' 'image usage shows pinned versions'
    Assert-Equal ((Get-AnswerFileRows -ContentRoot $root | Where-Object Name -eq 'Default').Image) 'Images\Win11.wim (version 20261015-1430)' 'answer file list shows the version'

    $rows = @(Get-ImageVersionRows -ContentRoot $root -ImageName 'Win11.wim')
    Assert-Equal ($rows.Label -join ',') 'Current,20261022-1600,20261020-0800,20261015-1430,20261001-0900' 'version rows start with the current image'
    Assert-Equal $rows[0].UsedBy 'Lab' 'the current row lists answer files without a version'
    Assert-Equal ($rows | Where-Object Version -eq '20261015-1430').UsedBy 'Default' 'a version row lists answer files pinned to it'
    Assert-Equal ((Get-ImageList -ContentRoot $root | Where-Object Name -eq 'Win11.wim').Versions) 4 'the image list counts earlier versions'

    $lockedTemplate = [IO.File]::Open($answerPath, 'Open', 'Read', 'None')
    try {
        Assert-Equal @(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim -Keep 1 -WarningAction SilentlyContinue).Count 0 'a locked template stops the entire retention pass'
        Assert-Equal @(Get-ImageVersions -ImagePath $wim).Count 4 'no version removed after a partial pin scan'
    } finally { $lockedTemplate.Dispose() }
    # Deleting and pruning never touch a pinned version.
    Assert-Throws { Remove-ImageVersions -ContentRoot $root -ImageName 'Win11.wim' -Version '20261015-1430' } 'a pinned version cannot be deleted'
    $prune = @(Get-ImageVersionsToPrune -ImagePath $wim -Keep 1 -Pinned @((Get-ImageVersionUsage -ContentRoot $root -ImageName 'Win11.wim').Keys))
    Assert-Equal ($prune.Version -join ',') '20261020-0800,20261001-0900' 'pruning keeps the newest and the pinned versions'
    Remove-ImageVersions -ContentRoot $root -ImageName 'Win11.wim' -Version @($prune.Version)
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') '20261022-1600,20261015-1430' 'pruned versions are gone'

    # Retention: the newest 2 by default (fixed, 2026-12-12), pinned ones stay.
    Assert-Equal (@(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim -Keep 0)).Count 0 'retention 0 keeps every version'
    Assert-Equal (@(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim)).Count 0 'the default keeps the newest 2: nothing to delete here'
    Save-ImageVersion -ImagePath $wim -Date ([datetime]'2026-10-23 17:00') | Out-Null
    $gone = @(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim -Keep 1)
    Assert-Equal ($gone.Version -join ',') '20261022-1600' 'retention deletes the unpinned version beyond the newest one'
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') '20261023-1700,20261015-1430' 'retention keeps the newest and the pinned version'

    # A version protected by a rollback survives retention even when it is the oldest unpinned one.
    $ten = Save-ImageVersion -ImagePath $wim -Date ([datetime]'2026-10-20 10:00')
    Assert-Equal (@(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim -Keep 1 -Protect $ten.Version)).Count 0 'a protected version is not deleted by retention'
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') "20261023-1700,$($ten.Version),20261015-1430" 'the protected version is still listed'
    Remove-ImageVersion -ImagePath $wim -Version $ten.Version

    Set-Content (Join-Path $images 'Win11.versions.json') '{"keep":9}'
    Assert-Equal ((Get-ImageList -ContentRoot $root | Where-Object Name -eq 'Win11.wim').Name) 'Win11.wim' 'limit files do not show up as images'
    Assert-Equal (Test-ImageHardLinks -Path $images) $true 'the hard link check runs on the images folder'

    $olderImage = Join-Path $images 'NoHistory.wim'
    [IO.File]::WriteAllText($olderImage, 'older image')
    $olderVersion = Save-ImageVersion -ImagePath $olderImage -Date ([datetime]'2026-10-21 10:00')
    [IO.File]::WriteAllText($olderImage, 'newer image')
    $olderHistory = Join-Path $images 'NoHistory.updates.json'
    [IO.File]::WriteAllText($olderHistory, '{"updates":"newer image"}')
    $newerVersion = Restore-ImageVersion -ImagePath $olderImage -Version $olderVersion.Version -Date ([datetime]'2026-10-22 10:00')
    Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'older image' 'rollback restores the earlier image'
    Assert-Equal ([IO.File]::Exists($olderHistory)) $false 'rollback clears sidecars absent from the selected version'
    Assert-Equal ([IO.File]::Exists((Join-Path $newerVersion.Folder 'NoHistory.updates.json'))) $true 'the archive retains the replaced image history'

    $serviced = Join-Path $images '.serviced-test.tmp'
    [IO.File]::WriteAllText($serviced, 'serviced image')
    $prior = Save-ImageVersion -ImagePath $olderImage -ReplacementPath $serviced -Date ([datetime]'2026-10-23 10:00')
    Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'serviced image' 'a staged replacement becomes current'
    Assert-Equal ([IO.File]::ReadAllText($prior.ImagePath)) 'older image' 'the same swap keeps the previous image'
    Assert-Throws { Save-ImageVersion -ImagePath $olderImage -ReplacementPath $serviced -Date ([datetime]'2026-10-24 10:00') } 'a missing replacement cannot publish'
    Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'serviced image' 'a failed swap leaves the current image usable'
    if ($env:OS -eq 'Windows_NT') {
        [IO.File]::WriteAllText($serviced, 'replacement while in use')
        $lock = [IO.File]::Open($olderImage, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            Assert-Throws { Save-ImageVersion -ImagePath $olderImage -ReplacementPath $serviced -Date ([datetime]'2026-10-24 10:30') } 'a locked current image is not replaced'
        } finally { $lock.Dispose() }
        Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'serviced image' 'a locked image is still at its current path'
        Assert-Equal ([IO.File]::ReadAllText($serviced)) 'replacement while in use' 'the staged replacement is still available'
    }
    $updateCode = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Update-OfflineImage.ps1')
    Assert-Equal ($updateCode -match '(?s)Save-ImageVersion .*?-ReplacementPath.*?Add-ImageServicingRecord.*?Invoke-ImageVersionRetention') $true 'offline servicing applies retention after publishing and recording the update'

    # Command lines the console starts.
    $cmd = Get-ImageVersionArguments -ScriptPath 'C:\Tool\src\Invoke-ImageVersion.ps1' -ContentRoot $root -ImageName 'Win11.wim' -Version '20261015-1430'
    $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($cmd[-1]))
    Assert-Equal ($cmd -contains '-EncodedCommand' -and $decoded -like "& 'C:\Tool\src\Invoke-ImageVersion.ps1' -ImagePath '*Win11.wim' -Version '20261015-1430'") $true 'rollback command names the version, built like the others'
    Assert-Throws { Get-ImageVersionArguments -ScriptPath 'x' -ContentRoot $root -ImageName 'Win11.wim' } 'rollback needs a version'
    $cmd = Get-ImageCheckArguments -ScriptPath 'C:\Tool\src\Test-GoldenImage.ps1' -ImagePath "\\srv\Deploy\Images\O'Brien.wim" -ProgressFile 'p.json'
    $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($cmd[-1]))
    Assert-Equal $decoded "& 'C:\Tool\src\Test-GoldenImage.ps1' -ImagePath '\\srv\Deploy\Images\O''Brien.wim' -ProgressFile 'p.json'" 'Check image command quotes the path'

    # The full check's record (Images\<name>.check.json) and the card's line.
    $checked = Join-Path $root 'Checked.wim'
    [IO.File]::WriteAllText($checked, 'captured image')
    Assert-Equal (Get-ImageCheckText -ImagePath $checked) 'Not checked yet' 'card: an image never checked'
    Save-ImageCheckRecord -ImagePath $checked -Ok $true -Detail 'checksums of 4 of 4 chunks match' -Now ([datetime]'2026-12-17 10:00')
    Assert-Equal (Get-ImageCheckText -ImagePath $checked) 'Checked 2026-12-17, no damage' 'card: the last check and its date'
    Save-ImageCheckRecord -ImagePath $checked -Ok $false -Detail 'The image is damaged: chunk 3 of 4' -Now ([datetime]'2026-12-17 11:00')
    Assert-Equal (Get-ImageCheckText -ImagePath $checked) 'Check failed 2026-12-17: The image is damaged: chunk 3 of 4' 'card: a failed check says why'
    Assert-Throws { Assert-ImageCheckPassed $checked } '*failed its last full check*' 'failed check blocks reusing this image'
    $esd = [IO.Path]::ChangeExtension($checked, 'esd')
    [IO.File]::WriteAllText($esd, 'compressed')
    Save-ImageCheckRecord $esd $true 'read through (no checksums in this image)'
    Assert-Equal ((Get-ImageCheckText $esd) -like '*readable only*') $true 'readability is distinct from integrity'
    Assert-Throws { Assert-ImageCheckPassed $checked } '*failed its last full check*' 'ESD record cannot replace WIM failure'
    [IO.File]::WriteAllText($checked, 'updated image, longer')
    Assert-ImageCheckPassed $checked
    Assert-Equal (Get-ImageCheckText -ImagePath $checked) 'Not checked since it changed' 'card: a record for an earlier file does not count'
    # Patrick, 2026-12-21: the helper files next to an image are hidden in Explorer, and an older console's record
    # under the old name (<name>.check.json) goes once this image's record is written under the new one.
    $isHidden = { param($p) [bool]([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::Hidden) }
    $onWindows = [Environment]::OSVersion.Platform -eq 'Win32NT'
    if ($onWindows) { Assert-Equal (& $isHidden "$checked.check.json") $true 'the check record is hidden' }
    Save-ImageCheckRecord $checked $true 'all chunks' -Now ([datetime]'2026-12-21 10:00')
    Assert-Equal (Get-ImageCheckText $checked) "Checked 2026-12-21, no damage" 'a hidden check record can be written again'
    $oldName = [IO.Path]::ChangeExtension($checked, 'check.json')
    [IO.File]::Delete("$checked.check.json")
    [IO.File]::WriteAllText($oldName, (ConvertTo-Json ([pscustomobject]@{ image = 'Checked.wim'; checked = '2026-12-17T10:00:00Z'; ok = $true; detail = ''; key = (Get-ImageFileKey $checked) })))
    Assert-Equal ((Get-ImageCheckText $checked) -like 'Checked *') $true 'a record under the old name is still read'
    if ($onWindows) { Assert-Equal (& $isHidden $oldName) $true 'and hidden when it is read' }
    Save-ImageCheckRecord $checked $true 'all chunks'
    Assert-Equal "$([IO.File]::Exists($oldName))|$([IO.File]::Exists("$checked.check.json"))" 'False|True' 'the old name goes when the record is written again'
    [IO.File]::WriteAllText($oldName, (ConvertTo-Json ([pscustomobject]@{ image = 'Checked.esd'; checked = '2026-12-17T10:00:00Z'; ok = $true; detail = ''; key = 'x' })))
    Save-ImageCheckRecord $checked $true 'all chunks'
    Assert-Equal ([IO.File]::Exists($oldName)) $true 'an old-name record for the .esd of that name stays'
    [IO.File]::Delete($oldName)
    foreach ($f in 'Capture-VMImage.ps1', 'Update-OfflineImage.ps1') {
        $code = Get-Content -Raw (Join-Path $repo "src/$f")
        Assert-Equal ($code -match '(?s)Test-ImageIntegrity.*Save-ImageCheckRecord') $true "$f checks the whole image before publishing it and records it"
    }

    # A new capture replaces the image: the old one becomes a version and the new one moves in from staging.
    function global:Write-DeployLog { param($Message, $Level) }
    $pubDir = Join-Path $root 'PubImages'
    $pubStage = Join-Path $pubDir '.capture-Pub'
    New-Item -ItemType Directory -Path $pubStage -Force | Out-Null
    Set-Content (Join-Path $pubDir 'Pub.wim') 'old'
    Set-Content (Join-Path $pubStage 'Pub.wim') 'new'
    Add-ImageServicingRecord -ImagePath (Join-Path $pubDir 'Pub.wim') -Results @([pscustomobject]@{ index = 1; package = 'windows11.0-kb5143899-x64.msu'; result = 'Installed' })
    $swap = @{ Swapping = $false }
    $leaf = Publish-CapturedImage -Staging $pubStage -ImagesDir $pubDir -Name 'Pub' -Existing @(Join-Path $pubDir 'Pub.wim') -State $swap
    Assert-Equal "$leaf|$($swap.Swapping)|$((Get-Content (Join-Path $pubDir 'Pub.wim')).Trim())|$(Test-Path $pubStage)" 'Pub.wim|True|new|False' 'a new capture moves in and the staging folder goes'
    $pubVersions = @(Get-ImageVersions -ImagePath (Join-Path $pubDir 'Pub.wim'))
    Assert-Equal $pubVersions.Count 1 'the replaced image is kept as a version'
    # Patrick, 2026-12-13: the old image's update history stayed next to the new capture, so Update image skipped the CU.
    Assert-Equal (Test-Path (Join-Path $pubDir 'Pub.updates.json')) $false 'a new capture does not keep the old image''s history'
    Assert-Equal ((Get-ImageInstalledKBs -ImagePath (Join-Path $pubDir 'Pub.wim')) -join ',') '' 'a new capture has no installed KBs'
    Assert-Equal (Test-Path (Join-Path $pubVersions[0].Folder 'Pub.updates.json')) $true 'the history went with the old image into its version'

    # Smallest compression: an .esd, listed and replaced like a .wim, never split.
    Assert-Equal (Get-ImageFileExtension -Compression recovery) '.esd' 'Smallest makes an .esd'
    Assert-Equal (Get-ImageFileExtension -Compression max) '.wim' 'Maximum makes a .wim'
    Assert-Equal ((Get-CaptureImageArgs -WimPath 'D:\S\W.wim' -CaptureDir 'C:\' -Name 'W' -Compression recovery -Description 'Ref') -join ' ') '/Capture-Image /ImageFile:D:\S\W.wim /CaptureDir:C:\ /Name:W /Compress:max /CheckIntegrity /Description:Ref' 'Smallest captures with max first'
    Assert-Equal ((Get-CaptureImageArgs -WimPath 'W.wim' -CaptureDir 'V:\' -Name 'W' -Compression max) -join ' ') '/Capture-Image /ImageFile:W.wim /CaptureDir:V:\ /Name:W /Compress:max /CheckIntegrity' 'VM capture: no /Verify'
    Set-Content (Join-Path $pubDir 'Small.esd') 'old esd'
    Assert-Equal ((Get-ExistingImageFiles -ImagesDir $pubDir -Name 'Small' | ForEach-Object { Split-Path $_ -Leaf }) -join ',') 'Small.esd' 'an existing .esd counts as the image of that name'
    $esdStage = Join-Path $pubDir '.capture-Small'
    New-Item -ItemType Directory -Path $esdStage -Force | Out-Null
    Set-Content (Join-Path $esdStage 'Small.esd') 'new esd'
    $leaf = Publish-CapturedImage -Staging $esdStage -ImagesDir $pubDir -Name 'Small' -Compression recovery -Existing @(Get-ExistingImageFiles -ImagesDir $pubDir -Name 'Small') -State @{ Swapping = $false }
    Assert-Equal "$leaf|$((Get-Content (Join-Path $pubDir 'Small.esd')).Trim())" 'Small.esd|new esd' 'a Smallest capture replaces the .esd and keeps the old one'
    New-Item -ItemType Directory -Path (Join-Path $root 'Images') -Force | Out-Null
    Set-Content (Join-Path $root 'Images/Tiny.esd') 'x'
    Assert-Equal (@(Get-ImageList -ContentRoot $root | Where-Object { $_.Name -eq 'Tiny.esd' }).Count) 1 'the Images tab lists .esd images'
    $literalImage = Join-Path $images 'Tiny[old].wim'
    Set-Content -LiteralPath $literalImage 'literal'
    Assert-Equal (Get-ImageFileItem -ImagePath $literalImage).Name 'Tiny[old].wim' 'image lookup treats brackets as literal'
    $notAnImage = Join-Path $images 'Directory.wim'
    New-Item -ItemType Directory -Path $notAnImage | Out-Null
    Assert-Equal @(Get-ImageFileItem -ImagePath $notAnImage).Count 0 'a directory is not an image'

    $imageModule = Get-Module ImageVersions
    & $imageModule { function script:Save-JsonFile { throw 'simulated archive metadata failure' } }
    Assert-Throws { Save-ImageVersion -ImagePath $olderImage -Move -Date ([datetime]'2026-10-25 10:00') } '*simulated archive metadata failure*' 'a metadata write failure stops archiving'
    Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'serviced image' 'metadata failure leaves the original at its current path'
    Remove-Item function:global:Write-DeployLog
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Image lock (2026-12-13 list, item 6): one console at a time updates, captures over, rolls back or deletes versions.
Import-Module (Join-Path $repo 'src/ImageVersions.psm1') -Force
$lockDir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-lock-" + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($lockDir)
try {
    $img = Join-Path $lockDir 'Win11.wim'
    Assert-Equal (Get-ImageLockPath -ImagePath $img) (Join-Path $lockDir 'Win11.lock') 'the lock is Images\<name>.lock'
    Assert-Equal (Get-ImageLockPath -ImagePath (Join-Path $lockDir 'Win11.esd')) (Join-Path $lockDir 'Win11.lock') 'the same lock for the .esd of that name'
    Assert-Equal $null (Get-ImageLock -ImagePath $img) 'no lock file: not locked'

    $first = Lock-Image -ImagePath $img -Operation 'Update image'
    $held = Get-ImageLock -ImagePath $img
    Assert-Equal "$($held.Operation)|$($held.Pid)|$($held.Stale)" "Update image|$PID|False" 'the lock names the job and its process, and is live while that process runs'
    Assert-Throws { Lock-Image -ImagePath $img -Operation 'Rollback' } 'Win11 is being changed: Update image on *since*Wait for it to finish, then try again. If that job no longer runs, right-click the image and choose Remove lock.' 'a second job on the same image is refused and told who holds it'
    Assert-Throws { Lock-Image -ImagePath (Join-Path $lockDir 'Win11.esd') -Operation 'Capture' } '*being changed*' 'a capture over the same name is refused too'
    Assert-Equal (Remove-ImageLock -ImagePath $img -Token $first.Token) $false 'manual lock removal cannot evict a live writer'
    Assert-Throws { Lock-Image -ImagePath $img -Operation 'Long update' -Now (Get-Date).AddHours(26) -ProcessAlive { $false } } '*being changed*' 'an active writer keeps its lock across a stale decision'
    $other = Lock-Image -ImagePath (Join-Path $lockDir 'Win10.wim') -Operation 'Update image'
    Assert-Equal ([IO.File]::Exists((Join-Path $lockDir 'Win10.lock'))) $true 'another image can be changed at the same time'
    if ([Environment]::OSVersion.Platform -eq 'Win32NT') {
        $hidden = { param($p) [bool]([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::Hidden) }
        Assert-Equal "$(& $hidden (Join-Path $lockDir 'Win11.lock'))|$(& $hidden (Join-Path $lockDir 'Win11.lock.guard'))" 'True|True' 'the lock and its guard are hidden'
    }
    Unlock-Image $other
    Unlock-Image $first
    $relock = Lock-Image -ImagePath $img -Operation 'Update image'
    Unlock-Image $relock
    Assert-Equal ([IO.File]::Exists((Join-Path $lockDir 'Win11.lock'))) $false 'a hidden guard is opened again by the next job'
    Assert-Equal ([IO.File]::Exists((Join-Path $lockDir 'Win11.lock'))) $false 'Unlock-Image releases it'

    # Another PC's lock: live for 24 hours (its process can't be seen from here), then stale and taken over.
    $lockFile = Join-Path $lockDir 'Win11.lock'
    $write = { param($Computer, $Started, $ProcessId)
        ConvertTo-Json -InputObject ([pscustomobject]@{ computer = $Computer; user = 'CORP\pat'; operation = 'Update image'; started = $Started.ToUniversalTime().ToString('o'); pid = $ProcessId; processStart = 0; token = 'theirs' }) |
            Set-Content -LiteralPath $lockFile -Encoding ascii -Force }
    & $write 'OTHER-PC' (Get-Date).AddHours(-3) 4242
    Assert-Equal (Get-ImageLock -ImagePath $img).Stale $false 'another PC''s lock of 3 hours is live'
    Assert-Throws { Lock-Image -ImagePath $img -Operation 'Rollback' } '*Update image on OTHER-PC (CORP\pat) since*' 'and refused, naming the PC and the user'
    & $write 'OTHER-PC' (Get-Date).AddHours(-25) 4242
    $notes = [Collections.Generic.List[string]]::new()
    $taken = Lock-Image -ImagePath $img -Operation 'Rollback' -OnNote { param($m) $notes.Add($m) }
    Assert-Equal "$((Get-ImageLock -ImagePath $img).Operation)|$($notes.Count)" 'Rollback|1' 'a lock from another PC older than 24 hours is stale: taken over, with a note'
    Assert-Equal ($notes[0] -like '*stale lock*more than 24 hours old*') $true 'the note says why it was stale'
    Unlock-Image $taken

    # Same PC: stale as soon as its process is gone.
    & $write "$env:COMPUTERNAME" (Get-Date).AddMinutes(-5) 999999
    $dead = Get-ImageLock -ImagePath $img -ProcessAlive { param($ProcessId, $StartTicks) $false }
    Assert-Equal "$($dead.Stale)|$($dead.StaleWhy -like '*no longer runs*')" 'True|True' 'a lock from this PC whose process ended is stale'
    $taken = Lock-Image -ImagePath $img -Operation 'Update image' -ProcessAlive { param($ProcessId, $StartTicks) $false }
    Assert-Equal (Get-ImageLock -ImagePath $img).Operation 'Update image' 'and taken over'
    # Unlock-Image never deletes a lock that is not its own.
    & $write 'OTHER-PC' (Get-Date) 1
    Unlock-Image $taken
    Assert-Equal ([IO.File]::Exists($lockFile)) $true 'a job does not release a lock another job took over'
    Remove-Item -LiteralPath $lockFile -Force

    # Remove lock (Images tab, list after #289 item 2): the operator removes another PC's live lock, but only the one
    # they saw; a lock another job took meanwhile stays.
    & $write 'OTHER-PC' (Get-Date).AddHours(-1) 4242
    $seen = Get-ImageLock -ImagePath $img
    Assert-Equal (Remove-ImageLock -ImagePath $img -Token 'someone-else') $false 'a lock with another token is not removed'
    Assert-Equal ([IO.File]::Exists($lockFile)) $true 'and stays'
    Assert-Equal (Remove-ImageLock -ImagePath $img -Token $seen.Token) $true 'the lock the operator saw is removed'
    Assert-Equal ([IO.File]::Exists($lockFile)) $false 'and the image can be changed again'
    Assert-Equal (Remove-ImageLock -ImagePath $img -Token $seen.Token) $false 'removing it twice does nothing'
    Set-Content -LiteralPath $lockFile -Value 'not json'
    Assert-Equal (Remove-ImageLock -ImagePath $img -Token (Get-ImageLock -ImagePath $img).Token) $true 'an unreadable lock can be removed too'

    # A damaged lock file is stale once it is a few minutes old.
    Set-Content -LiteralPath $lockFile -Value 'not json'
    (Get-Item -LiteralPath $lockFile).LastWriteTime = (Get-Date).AddMinutes(-10)
    Assert-Equal (Get-ImageLock -ImagePath $img).Stale $true 'an unreadable old lock file is stale'
    Remove-Item -LiteralPath $lockFile -Force
} finally { Remove-Item $lockDir -Recurse -Force -ErrorAction SilentlyContinue }

# Where a capture, update or rollback leaves its log: the content root's Logs folder, named for the console's list.
$logRoot = Join-Path ([IO.Path]::GetTempPath()) ("joblog-" + [guid]::NewGuid())
try {
    New-Item -ItemType Directory -Path (Join-Path $logRoot 'Images'), (Join-Path $logRoot 'Logs'), (Join-Path $logRoot 'Other') -Force | Out-Null
    Assert-Equal (Get-ImageJobLogFolder -ImagePath (Join-Path $logRoot 'Images/W11.wim') -Fallback 'T') (Join-Path $logRoot 'Logs') 'job log: the content root''s Logs folder'
    Assert-Equal (Get-ImageJobLogFolder -ImagePath (Join-Path $logRoot 'Other/W11.wim') -Fallback 'T') 'T' 'job log: an image outside Images uses the fallback'
    $src = Join-Path $logRoot 'job.log'; Set-Content -LiteralPath $src 'log'
    Save-ImageJobLog -LogPath $src -Folder (Join-Path $logRoot 'Logs') -Kind 'SERVICE' -Name 'W11' -Status 'OK' -Now ([datetime]'2026-12-14 09:05')
    Assert-Equal (Test-Path -LiteralPath (Join-Path $logRoot 'Logs/SERVICE-W11_20261214-0905_OK.log')) $true 'job log: copied as <kind>-<name>_<time>_<status>.log'
    Save-ImageJobLog -LogPath $src -Folder (Join-Path $logRoot 'Logs') -Kind 'SERVICE' -Name 'W11' -Status 'OK' -Now ([datetime]'2026-12-14 09:05')
    Assert-Equal @(Get-ChildItem (Join-Path $logRoot 'Logs') -Filter '*.log').Count 2 'second attempt in the same minute keeps both logs'
    Save-ImageJobLog -LogPath (Join-Path $logRoot 'missing.log') -Folder (Join-Path $logRoot 'Logs') -Kind 'VERSION' -Name 'W11' -Status 'FAILED'
} finally { Remove-Item -LiteralPath $logRoot -Recurse -Force -ErrorAction SilentlyContinue }
foreach ($f in 'Update-OfflineImage.ps1', 'Capture-VMImage.ps1', 'Invoke-ImageVersion.ps1') {
    Assert-Equal ((Get-Content -Raw (Join-Path $repo "src/$f")) -match 'Save-ImageJobLog -LogPath \$logPath') $true "$f keeps its log the shared way"
}

# Every job that changes an image holds the lock, and releases it in finally.
foreach ($f in 'Update-OfflineImage.ps1', 'Capture-VMImage.ps1', 'Invoke-ImageVersion.ps1', 'Console/ConsoleData/ImageUpkeep.ps1') {
    $code = Get-Content -Raw (Join-Path $repo "src/$f")
    Assert-Equal ($code -match 'Lock-Image -ImagePath' -and $code -match 'Unlock-Image \$(imageLock|lock)') $true "$f locks the image and releases it"
}

Complete-Tests 'All image version tests passed'
