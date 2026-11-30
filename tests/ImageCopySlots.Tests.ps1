# Plain-PowerShell tests for "PCs at once": how many PCs may copy the image from the share at the same time
# (share.maxDeploysAtOnce), and the slot files in Status\Slots that WinPE takes and gives back.
# Run: pwsh -File tests/ImageCopySlots.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Assert-Equal (Get-MaxDeploysAtOnce ([pscustomobject]@{ share = [pscustomobject]@{ path = '\\srv\Deploy' } })) 0 'no setting: no limit'
Assert-Equal (Get-MaxDeploysAtOnce ([pscustomobject]@{ share = [pscustomobject]@{ maxDeploysAtOnce = 3 } })) 3 'the setting'
Assert-Equal (Get-MaxDeploysAtOnce ([pscustomobject]@{ share = [pscustomobject]@{ maxDeploysAtOnce = 'x' } })) 0 'a bad value: no limit'
Assert-Equal (Get-MaxDeploysAtOnce $null) 0 'no settings: no limit'

$dir = Join-Path ([IO.Path]::GetTempPath()) ("slots-" + [guid]::NewGuid())
try {
    $a = Enter-ImageCopySlot -Folder $dir -Max 2 -Id 'PC-A'
    $b = Enter-ImageCopySlot -Folder $dir -Max 2 -Id 'PC-B'
    Assert-Equal "$([IO.Path]::GetFileName($a))|$([IO.Path]::GetFileName($b))" 'slot-1|slot-2' 'each PC takes its own place'
    $waited = [Collections.Generic.List[int]]::new()
    $c = Enter-ImageCopySlot -Folder $dir -Max 2 -Id 'PC-C' -PollSeconds 0 -MaxWaitMinutes 0 -OnWait { param($n) $waited.Add($n); if ($waited.Count -ge 2) { Exit-ImageCopySlot $a } }
    Assert-Equal "$($waited.Count)|$([IO.Path]::GetFileName($c))" '2|slot-1' 'a third PC waits until one gives its place back'
    # A place whose PC died is freed after StaleMinutes.
    [IO.File]::SetLastWriteTime($b, (Get-Date).AddHours(-3))
    $d = Enter-ImageCopySlot -Folder $dir -Max 2 -Id 'PC-D' -PollSeconds 0
    Assert-Equal ([IO.Path]::GetFileName($d)) 'slot-2' 'a stale place is taken over'
    Exit-ImageCopySlot $c; Exit-ImageCopySlot $d; Exit-ImageCopySlot $null
    Assert-Equal @(Get-ChildItem -LiteralPath $dir -File).Count 0 'places given back'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All image copy slot tests passed'
