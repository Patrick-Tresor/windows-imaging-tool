# Plain-PowerShell tests for updating a USB stick in place (Get-MediaUpdatePlan, Remove-StaleMediaFiles) and for
# the WinPE Copy logs button (Get-LogCopyTarget, Copy-DeployLogs).
# Run: pwsh -File tests/MediaUpdate.Tests.ps1. Works on Windows and Linux; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/MediaCopy.psm1') -Force
Import-Module (Join-Path $repo 'src/MediaContent.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployWizard.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
function New-File([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
    Set-Content -LiteralPath $Path -Value $Text -NoNewline
}

$base = Join-Path ([IO.Path]::GetTempPath()) ("imaging-update-" + [guid]::NewGuid())
$src = Join-Path $base 'src'; $stick = Join-Path $base 'stick'
try {
    New-File (Join-Path $src 'Images/Win11.wim') 'image-v1'
    New-File (Join-Path $src 'AnswerFiles/Staff.xml') '<a/>'
    New-File (Join-Path $src 'Drivers/Dell/5521/a.inf') 'drv'
    New-File (Join-Path $src 'config/deploy-settings.json') '{}'
    $plan = Get-MediaCopyPlan -ContentRoot $src -Folders 'Drivers', 'config' -Files 'AnswerFiles\Staff.xml', 'Images\Win11.wim'
    New-Item -ItemType Directory -Path $stick -Force | Out-Null

    # An empty stick: everything is copied.
    $u = Get-MediaUpdatePlan -Plan $plan -Destination $stick
    Assert-Equal $u.Copy.FileCount 4 'empty stick: every file'
    [void](Copy-MediaContent -Plan $u.Copy -Destination $stick -Quiet)

    # Copied once: nothing to do (the copy keeps the modified time).
    $u = Get-MediaUpdatePlan -Plan $plan -Destination $stick
    Assert-Equal "$($u.Copy.FileCount)|$($u.Unchanged)|$(@($u.Stale).Count)" '0|4|0' 'up to date: nothing copied, nothing deleted'

    # A new image (different size), a dropped driver pack, old password files and the Logs folder on the stick.
    New-File (Join-Path $src 'Images/Win11.wim') 'image-v2-longer'
    New-File (Join-Path $stick 'Drivers/HP/Old/b.inf') 'old'
    New-File (Join-Path $stick 'config/secrets/join.txt') 'pw'
    New-File (Join-Path $stick 'Drivers/_WinPE/Dell/iaStorVD.inf') 'pe'
    New-File (Join-Path $stick 'Logs/PC1/Deploy.log') 'log'
    $plan = Get-MediaCopyPlan -ContentRoot $src -Folders 'Drivers', 'config' -Files 'AnswerFiles\Staff.xml', 'Images\Win11.wim'
    $u = Get-MediaUpdatePlan -Plan $plan -Destination $stick
    Assert-Equal ($u.Copy.Items.Relative -join ';') 'Images\Win11.wim' 'changed image: only it is copied'
    Assert-Equal (@($u.Stale.Relative | Sort-Object) -join ';') 'config\secrets\join.txt;Drivers\HP\Old\b.inf' 'dropped pack and old password files are deleted'
    Assert-Equal $u.NeededBytes ([int64](15 - 8 - 3 - 2)) 'room needed: copied minus replaced minus deleted'
    Assert-Equal $u.StagingBytes ([int64]15) 'staged: the new image sits next to the old one'
    Assert-Equal $u.InPlaceBytes ([int64](15 - 8)) 'in place: the new image only adds what it outgrows the old one by'
    Remove-StaleMediaFiles -UpdatePlan $u -Destination $stick
    [void](Copy-MediaContent -Plan $u.Copy -Destination $stick -Quiet)
    Assert-Equal (Test-Path (Join-Path $stick 'Drivers/HP')) $false 'empty folders removed'
    Assert-Equal (Test-Path (Join-Path $stick 'Logs/PC1/Deploy.log')) $true 'Logs kept'
    Assert-Equal (Test-Path (Join-Path $stick 'Drivers/_WinPE/Dell/iaStorVD.inf')) $true 'WinPE drivers kept'
    Assert-Equal (Get-Content -Raw (Join-Path $stick 'Images/Win11.wim')) 'image-v2-longer' 'new image on the stick'

    # Copy logs: to the DEPLOY volume first, then the share, then another removable volume.
    $vols = @([pscustomobject]@{ DriveLetter = 'E'; FileSystemLabel = 'DATA'; DriveType = 'Removable' },
              [pscustomobject]@{ DriveLetter = 'D'; FileSystemLabel = 'DEPLOY'; DriveType = 'Removable' })
    Assert-Equal (Get-LogCopyTarget -Volumes $vols) 'D:\Logs' 'logs go to the DEPLOY stick'
    if (-not (Test-Path -LiteralPath 'Z:\')) {
        Assert-Equal (Get-LogCopyTarget -Volumes @($vols[0])) 'E:\Logs' 'else another USB stick'
        Assert-Equal ($null -eq (Get-LogCopyTarget -Volumes @([pscustomobject]@{ DriveLetter = 'X'; FileSystemLabel = ''; DriveType = 'Fixed' }))) $true 'nowhere: nothing'
    }
    $logs = Join-Path $base 'pe'
    New-File (Join-Path $logs 'Temp/Deploy.log') 'a'
    New-File (Join-Path $logs 'Panther/setupact.log') 'b'
    $r = Copy-DeployLogs -Serial 'ABC 123' -Destination (Join-Path $base 'out') -Sources @((Join-Path $logs 'Temp/*.log'), (Join-Path $logs 'Panther/setupact.log'), (Join-Path $logs 'missing/*.log'))
    Assert-Equal $r.Count 2 'copy logs: every log found'
    Assert-Equal ((Split-Path $r.Path -Leaf) -like 'ABC_123-*') $true 'copy logs: folder named by serial and time'
}
finally { Remove-Item $base -Recurse -Force -ErrorAction SilentlyContinue }

# A stick made WinPE only: its content goes (read-only files too), Logs and the version file stay.
$light = Join-Path ([IO.Path]::GetTempPath()) ("imaging-light-" + [guid]::NewGuid())
try {
    New-File (Join-Path $light 'Images/Win11.wim') '12345'
    New-File (Join-Path $light 'Drivers/Dell/5521.wim') '123'
    New-File (Join-Path $light 'AnswerFiles/Staff.xml') '<a/>'
    New-File (Join-Path $light 'Logs/PC1/Deploy.log') 'log'
    New-File (Join-Path $light 'tool-version.json') '{}'
    (Get-Item -LiteralPath (Join-Path $light 'Drivers/Dell/5521.wim')).IsReadOnly = $true
    $freed = Clear-StickContent -Destination $light
    Assert-Equal $freed ([int64]12) 'bytes freed: every content file'
    Assert-Equal ([IO.Directory]::Exists((Join-Path $light 'Images')) -or [IO.Directory]::Exists((Join-Path $light 'Drivers')) -or [IO.Directory]::Exists((Join-Path $light 'AnswerFiles'))) $false 'images, drivers and answer files deleted'
    Assert-Equal ((Test-Path (Join-Path $light 'Logs/PC1/Deploy.log')) -and (Test-Path (Join-Path $light 'tool-version.json'))) $true 'logs and the version file stay'
    Assert-Equal (Clear-StickContent -Destination $light) ([int64]0) 'nothing left: nothing freed'
}
finally { Remove-Item $light -Recurse -Force -ErrorAction SilentlyContinue }

# The build: an update never erases.
$build = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($build -match '(?s)if \(\$UpdateOnly\) \{\s*# Plan the differential copy.*?Complete-BuildStep ''stick'' -Detail \$stickDetail\s*\} else \{.*?Reset-UsbDisk') $true 'Reset-UsbDisk only when not updating'
# A WinPE-only stick: no Images folder (Find-ContentRoot would use the stick), the marker, old content deleted on update.
Assert-Equal ($build -match '(?s)if \(-not \$ContentFromShare -and .*?\{\s*New-Item -ItemType Directory -Path \(Join-Path \$destination ''Images''\)') $true 'Images folder only on an offline stick'
Assert-Equal ($build -match 'network-stick\.json' -and $build -match 'Clear-StickContent') $true 'WinPE-only stick: marker written, old content cleared'
Assert-Equal ($build.IndexOf('Copy-MediaContent -Plan $payload') -lt $build.IndexOf('Remove-StaleMediaFiles -UpdatePlan $update')) $true 'USB publication copies before deleting stale content'
Assert-Equal (Get-MediaBuildMode -Target Usb -Options @{ ContentSource = 'X:\Content' }) 'OfflineUsb' 'USB mode: offline content'
Assert-Equal (Get-MediaBuildMode -Target Usb -Options @{ ContentFromShare = $true }) 'ShareUsb' 'USB mode: content from share'
Assert-Equal (Get-MediaBuildMode -Target Usb -Options @{}) 'BootOnlyUsb' 'USB mode: older boot-only CLI remains available'
Assert-Equal (Get-MediaBuildMode -Target Wim -Options @{ ContentSource = 'X:\Content' }) 'Network' 'network WIM can still use content-root WinPE drivers'
Assert-Throws { Get-MediaBuildMode -Target Wim -Options @{ UsbDiskNumber = 0 } } '*-Target Usb*' 'network WIM rejects USB disk flags'
Assert-Throws { Get-MediaBuildMode -Target Usb -Options @{ OutputPath = 'D:\Output' } } '*-Target Wim*' 'USB rejects an ignored network output path'
function Get-BoundMediaMode {
    [CmdletBinding()]
    param([int]$UsbDiskNumber)
    Get-MediaBuildMode -Target Wim -Options $PSBoundParameters
}
Assert-Equal (Get-BoundMediaMode) 'Network' 'network WIM accepts the CLI parameter dictionary'
# Media tab: a network stick gets -ContentFromShare and no -AnswerFiles (empty there, Start-Process refused the
# empty argument); an offline stick always gets its content.
$mediaTab = Get-Content -Raw (Join-Path $repo 'src/Console/Tabs/Media.ps1')
Assert-Equal ($mediaTab -match "if \(\`$fromShare\) \{ \`$buildArgs \+= '-ContentFromShare' \}\s*else \{ \`$buildArgs \+= @\('-ContentSource'") $true 'Media tab: content arguments only for an offline stick'
Assert-Throws { Get-BoundMediaMode -UsbDiskNumber 0 } '*-Target Usb*' 'network WIM validates actual CLI argument presence'

$transaction = Join-Path ([IO.Path]::GetTempPath()) ('imaging-media-publish-' + [guid]::NewGuid())
try {
    $srcFolder = Join-Path $transaction 'source'
    $dest = Join-Path $transaction 'destination'
    $image = Join-Path $srcFolder 'Images\Win11.wim'
    $old = Join-Path $dest 'Images\Win11.wim'
    New-File $image 'new'
    New-File $old 'old'
    [IO.File]::SetLastWriteTimeUtc($old, [IO.File]::GetLastWriteTimeUtc($image))
    $plan = Get-MediaCopyPlan -ContentRoot $srcFolder -Files 'Images\Win11.wim'
    $defaultUpdate = Get-MediaUpdatePlan -Plan $plan -Destination $dest
    $verified = Get-MediaUpdatePlan -Plan $plan -Destination $dest -VerifyChecksum
    Assert-Equal $defaultUpdate.Copy.FileCount 1 'images require matching checksums even in quick mode'
    Assert-Equal $verified.Copy.FileCount 1 'checksum mode detects a changed file with the same size and timestamp'
    Assert-Equal $verified.StagingBytes 3 'a same-size replacement still needs staging room'
    Assert-Equal $verified.InPlaceBytes 0 'a same-size replacement needs no room when it overwrites in place'
    Remove-Item -LiteralPath $image -Force
    Assert-Throws { Copy-MediaContent -Plan $verified.Copy -Destination $dest -Quiet -StageFiles } '*Copying*failed*' 'a staged replacement can fail without modifying the old file'
    Assert-Equal ([IO.File]::ReadAllText($old)) 'old' 'the old file survives incomplete staging'
    New-File $image 'new'
    [void](Copy-MediaContent -Plan $verified.Copy -Destination $dest -Quiet -StageFiles)
    Assert-Equal ([IO.File]::ReadAllText($old)) 'new' 'the staged file becomes visible after it is complete'

    $boot = Join-Path $transaction 'Boot'
    Publish-NetworkBootMedia -WimPath $image -Destination $boot -BootRecord @{ share = 'new share' } -VersionRecord @{ version = 'new version' }
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $boot 'boot.wim'))) 'new' 'network boot media publishes the staged WIM'
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $boot 'boot.json') | ConvertFrom-Json).share) 'new share' 'network boot manifest was published'
    $marker = Join-Path $boot '.boot-publish.lock'
    Assert-Equal (Test-Path -LiteralPath $marker) $false 'a successful publication clears its marker'
    $writer = [IO.File]::Open((Join-Path $boot '.boot-publish.writer'), 'OpenOrCreate', 'Write', 'None')
    try {
        Assert-Throws { Publish-NetworkBootMedia -WimPath $image -Destination $boot -BootRecord @{} -VersionRecord @{} } '*Another job*' 'a simultaneous publisher cannot change the same build'
        Assert-Equal (Test-Path -LiteralPath $marker) $false 'a contender leaves publication state to the active writer'
    } finally { $writer.Dispose() }
    [IO.File]::WriteAllText($marker, 'interrupted')
    New-File $image 'next'
    Publish-NetworkBootMedia -WimPath $image -Destination $boot -BootRecord @{ share = 'next share' } -VersionRecord @{ version = 'next version' }
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $boot 'boot.wim'))) 'next' 'an interrupted publication is replaced by the next completed build'
    Assert-Equal (Test-Path -LiteralPath $marker) $false 'successful recovery clears the old marker'

    $first = New-ImagingWorkDirectory -Root $transaction -Kind build
    $second = New-ImagingWorkDirectory -Root $transaction -Kind service
    Assert-Equal ($first -ne $second -and (Split-Path -Parent $first) -eq $transaction -and (Split-Path -Parent $second) -eq $transaction) $true 'both engine jobs get distinct owned directories under their parent'
} finally { Remove-Item -LiteralPath $transaction -Recurse -Force -ErrorAction SilentlyContinue }

# An incomplete scan of the content root must never delete from the stick: files it could not read look like
# content that was removed. A Missing folder (unreachable) keeps its copy on the stick too.
$sb = Join-Path ([IO.Path]::GetTempPath()) ("imaging-scan-" + [guid]::NewGuid())
$ssrc = Join-Path $sb 'src'; $sst = Join-Path $sb 'stick'
try {
    New-File (Join-Path $ssrc 'Drivers/Dell/5521/a.inf') 'drv'
    New-File (Join-Path $ssrc 'Drivers/HP/840/b.inf') 'hp'
    New-File (Join-Path $ssrc 'config/deploy-settings.json') '{}'
    $plan = Get-MediaCopyPlan -ContentRoot $ssrc -Folders 'Drivers', 'config'
    Assert-Equal @($plan.ScanErrors).Count 0 'scan: a readable content root has no scan errors'
    # The stick as a build left it (plain copies: only presence matters here).
    foreach ($i in @($plan.Items)) { New-File (Join-Path $sst ($i.Relative -replace '\\', '/')) 'x' }
    New-File (Join-Path $sst 'Drivers/Old/c.inf') 'old'

    # The same plan as if the HP folder could not be read: its files are absent from the plan.
    $partial = [pscustomobject]@{ Items = @($plan.Items | Where-Object { $_.Relative -notlike 'Drivers\HP\*' }); Directories = @($plan.Directories)
        TotalBytes = [int64]0; FileCount = 0; Missing = @(); ScanErrors = @('Drivers\HP\840: Access to the path is denied.') }
    $u = Get-MediaUpdatePlan -Plan $partial -Destination $sst
    Assert-Equal @($u.Stale).Count 0 'scan errors: nothing on the stick is marked for deletion'
    Assert-Equal ([bool]$u.DeletionSkipped -and $u.DeletionSkipped -match 'could not be read') $true 'scan errors: the update says why nothing is deleted'
    Remove-StaleMediaFiles -UpdatePlan $u -Destination $sst
    Assert-Equal ((Test-Path (Join-Path $sst 'Drivers/HP/840/b.inf')) -and (Test-Path (Join-Path $sst 'Drivers/Old/c.inf'))) $true 'scan errors: stick files stay'

    # A folder the content root lacks (a share that dropped) keeps its copy; a really dropped pack still goes.
    $gone = [pscustomobject]@{ Items = @($plan.Items | Where-Object { $_.Relative -notlike 'Drivers\HP\*' }); Directories = @($plan.Directories)
        TotalBytes = [int64]0; FileCount = 0; Missing = @('Drivers\HP\840') }
    $u = Get-MediaUpdatePlan -Plan $gone -Destination $sst
    Assert-Equal (@($u.Stale.Relative) -join ';') 'Drivers\Old\c.inf' 'missing folder: its stick copy is kept, a dropped pack is deleted'
    Assert-Equal ($null -eq $u.DeletionSkipped) $true 'no scan errors: deletions go ahead'

    # A real unreadable folder: Get-MediaCopyPlan reports it and the update deletes nothing.
    $locked = Join-Path $ssrc 'Drivers/HP/840'
    $canLock = $false
    if ($IsLinux -or $IsMacOS) {
        if ((& id -u) -ne '0') { & chmod 000 $locked; $canLock = $true }
    } else {
        $acl = Get-Acl -LiteralPath $locked
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $deny = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($deny); Set-Acl -LiteralPath $locked -AclObject $acl
        $canLock = $true
    }
    if ($canLock) {
        try {
            $plan = Get-MediaCopyPlan -ContentRoot $ssrc -Folders 'Drivers', 'config'
            Assert-Equal (@($plan.ScanErrors).Count -ge 1) $true 'scan: an unreadable folder is reported'
            Assert-Equal (@($plan.Items | Where-Object { $_.Relative -like 'Drivers\HP\*' }).Count) 0 'scan: its files are not in the plan'
            $u = Get-MediaUpdatePlan -Plan $plan -Destination $sst
            Assert-Equal "$(@($u.Stale).Count)|$([bool]$u.DeletionSkipped)" '0|True' 'scan: an update after a failed scan deletes nothing'
        } finally {
            if ($IsLinux -or $IsMacOS) { & chmod 755 $locked }
            else { $acl = Get-Acl -LiteralPath $locked; [void]$acl.RemoveAccessRule($deny); Set-Acl -LiteralPath $locked -AclObject $acl }
        }
    } else { Write-Host 'Skipped the unreadable-folder check: running as root, which reads every folder.' }
} finally { Remove-Item -LiteralPath $sb -Recurse -Force -ErrorAction SilentlyContinue }

# An unreadable file in the content root warns (it is not copied, nothing is deleted): it never stops the stick build.
$buildCode = [IO.File]::ReadAllText((Join-Path $repo 'src/New-DeploymentMedia.ps1'))
$scanAt = $buildCode.IndexOf('if ($scanErrors.Count) {')
$scanBlock = $buildCode.Substring($scanAt, $buildCode.IndexOf("`n    }", $scanAt) - $scanAt)
Assert-Equal ($scanBlock -match 'throw') $false 'build: unreadable content files warn, the build goes on'
Assert-Equal ($scanBlock -match 'Write-Warning') $true 'build: unreadable content files are named in the log'

Complete-Tests 'All media update checks passed'
