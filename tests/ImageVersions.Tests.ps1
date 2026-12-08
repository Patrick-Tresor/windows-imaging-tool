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

    # Deleting and pruning never touch a pinned version.
    Assert-Throws { Remove-ImageVersions -ContentRoot $root -ImageName 'Win11.wim' -Version '20261015-1430' } 'a pinned version cannot be deleted'
    $prune = @(Get-ImageVersionsToPrune -ImagePath $wim -Keep 1 -Pinned @((Get-ImageVersionUsage -ContentRoot $root -ImageName 'Win11.wim').Keys))
    Assert-Equal ($prune.Version -join ',') '20261020-0800,20261001-0900' 'pruning keeps the newest and the pinned versions'
    Remove-ImageVersions -ContentRoot $root -ImageName 'Win11.wim' -Version @($prune.Version)
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') '20261022-1600,20261015-1430' 'pruned versions are gone'

    # Retention: versions beyond versionsToKeep go, pinned ones stay.
    $settingsPath = Join-Path $root 'config/deploy-settings.json'
    $settings = Get-Content -Raw $settingsPath | ConvertFrom-Json
    $settings | Add-Member -NotePropertyName versionsToKeep -NotePropertyValue 0
    $settings | ConvertTo-Json | Set-Content $settingsPath
    Assert-Equal (@(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim)).Count 0 'retention 0 keeps every version'
    $settings.versionsToKeep = 1
    $settings | ConvertTo-Json | Set-Content $settingsPath
    Save-ImageVersion -ImagePath $wim -Date ([datetime]'2026-10-23 17:00') | Out-Null
    $gone = @(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim)
    Assert-Equal ($gone.Version -join ',') '20261022-1600' 'retention deletes the unpinned version beyond the newest one'
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') '20261023-1700,20261015-1430' 'retention keeps the newest and the pinned version'

    # A version protected by a rollback survives retention even when it is the oldest unpinned one.
    $ten = Save-ImageVersion -ImagePath $wim -Date ([datetime]'2026-10-20 10:00')
    Assert-Equal (@(Invoke-ImageVersionRetention -ContentRoot $root -ImagePath $wim -Keep 1 -Protect $ten.Version)).Count 0 'a protected version is not deleted by retention'
    Assert-Equal ((Get-ImageVersions -ImagePath $wim).Version -join ',') "20261023-1700,$($ten.Version),20261015-1430" 'the protected version is still listed'
    Remove-ImageVersion -ImagePath $wim -Version $ten.Version

    # Deploy Settings stores one keep count for the content root, not one file per image.
    $settings.versionsToKeep = 5
    $settings | ConvertTo-Json | Set-Content $settingsPath
    Assert-Equal (Get-VersionsToKeep -ContentRoot $root) 5 'the keep count is read from deploy-settings.json'
    Set-Content (Join-Path $images 'Win11.versions.json') '{"keep":9}'
    Assert-Equal (Get-VersionsToKeep -ContentRoot $root -ImagePath $wim) 5 'an old per-image limit is ignored'
    $settings.versionsToKeep = 1
    $settings | ConvertTo-Json | Set-Content $settingsPath
    Assert-Equal ((Get-ImageList -ContentRoot $root | Where-Object Name -eq 'Win11.wim').Name) 'Win11.wim' 'limit files do not show up as images'
    Assert-Equal (Test-ImageHardLinks -Path $images) $true 'the hard link check runs on the images folder'

    $olderImage = Join-Path $images 'NoHistory.wim'
    [IO.File]::WriteAllText($olderImage, 'older image')
    $olderVersion = Save-ImageVersion -ImagePath $olderImage -Date ([datetime]'2026-10-21 10:00')
    [IO.File]::WriteAllText($olderImage, 'newer image')
    $olderHistory = Join-Path $images 'NoHistory.updates.json'
    $olderInventory = Join-Path $images 'NoHistory.inventory.json'
    [IO.File]::WriteAllText($olderHistory, '{"updates":"newer image"}')
    [IO.File]::WriteAllText($olderInventory, '{"inventory":"newer image"}')
    $newerVersion = Restore-ImageVersion -ImagePath $olderImage -Version $olderVersion.Version -Date ([datetime]'2026-10-22 10:00')
    Assert-Equal ([IO.File]::ReadAllText($olderImage)) 'older image' 'rollback restores the earlier image'
    Assert-Equal "$([IO.File]::Exists($olderHistory))|$([IO.File]::Exists($olderInventory))" 'False|False' 'rollback clears sidecars absent from the selected version'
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
    Assert-Equal ($updateCode -match '(?s)Add-ImageServicingRecord .*?-OutputPath.*?Publish-ImageReplacement .*?-SidecarFolder.*?Invoke-ImageVersionRetention') $true 'offline servicing stages metadata and publishes it with the image before applying retention'
    if ($env:OS -eq 'Windows_NT') {
        $currentImage = Join-Path $images 'Transaction.wim'
        $currentMetadata = Join-Path $images 'Transaction.updates.json'
        $incoming = Join-Path $images 'transaction.tmp'
        $metadata = New-Item -ItemType Directory -Path (Join-Path $root 'StagedMetadata')
        [IO.File]::WriteAllText($currentImage, 'old image')
        [IO.File]::WriteAllText($currentMetadata, '{"revision":1}')
        [IO.File]::WriteAllText($incoming, 'new image')
        [IO.File]::WriteAllText((Join-Path $metadata.FullName 'Transaction.updates.json'), '{"revision":2}')
        $lease = Enter-ImageWriteLease -ImagePath $currentImage
        try { Assert-Throws { Enter-ImageWriteLease -ImagePath (Join-Path $images 'Transaction.esd') } '*Could not lock*' 'capture and servicing share a lease across output formats' }
        finally { $lease.Dispose() }
        $reader = [IO.File]::Open($currentMetadata, 'Open', 'Read', 'Read')
        try {
            Assert-Throws { Publish-ImageReplacement -ImagePath $currentImage -ReplacementPath $incoming -SidecarFolder $metadata.FullName -Reason 'Fixture' } 'a locked sidecar refuses publication'
            Assert-Equal ([IO.File]::ReadAllText($currentImage)) 'old image' 'metadata failure rolls the image back'
            Assert-Equal ([IO.File]::ReadAllText($currentMetadata)) '{"revision":1}' 'metadata failure retains the earlier metadata'
        } finally { $reader.Dispose() }
    }

    # Command lines the console starts.
    $cmd = Get-ImageVersionArguments -ScriptPath 'C:\Tool\src\Invoke-ImageVersion.ps1' -ContentRoot $root -ImageName 'Win11.wim' -Version '20261015-1430'
    Assert-Equal ($cmd -contains '-Version' -and $cmd -contains '20261015-1430') $true 'rollback command names the version'
    Assert-Throws { Get-ImageVersionArguments -ScriptPath 'x' -ContentRoot $root -ImageName 'Win11.wim' } 'rollback needs a version'

    # A new capture replaces the image: the old one becomes a version and the new one moves in from staging.
    function global:Write-DeployLog { param($Message, $Level) }
    $pubDir = Join-Path $root 'PubImages'
    $pubStage = Join-Path $pubDir '.capture-Pub'
    New-Item -ItemType Directory -Path $pubStage -Force | Out-Null
    Set-Content (Join-Path $pubDir 'Pub.wim') 'old'
    Set-Content (Join-Path $pubStage 'Pub.wim') 'new'
    $swap = @{ Swapping = $false }
    $leaf = Publish-CapturedImage -Staging $pubStage -ImagesDir $pubDir -Name 'Pub' -Existing @(Join-Path $pubDir 'Pub.wim') -State $swap
    Assert-Equal "$leaf|$($swap.Swapping)|$((Get-Content (Join-Path $pubDir 'Pub.wim')).Trim())|$(Test-Path $pubStage)" 'Pub.wim|True|new|False' 'a new capture moves in and the staging folder goes'
    Assert-Equal @(Get-ImageVersions -ImagePath (Join-Path $pubDir 'Pub.wim')).Count 1 'the replaced image is kept as a version'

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

Complete-Tests 'All image version tests passed'
