# Tests for the tool version (src/ToolVersion.psm1): reading it from version.txt and from a stick, and the console's
# "this stick is older" message.
# Run: powershell -File tests/ToolVersion.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/ToolVersion.psm1') -Force
Import-Module (Join-Path $repo 'src/JsonFile.psm1') -Force

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ToolVersion-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    # version.txt as GitHub's zip download fills it in.
    $v = ConvertTo-ToolVersion '853ca2f 2026-11-20T22:10:00+00:00'
    Assert-Equal $v.Commit '853ca2f' 'commit read from version.txt'
    Assert-Equal $v.Date.ToString('yyyy-MM-dd HH:mm') '2026-11-20 22:10' 'date read as UTC'
    Assert-Equal ($v.Text -like '853ca2f (2026-11-2*)') $true 'text has the commit and the date'
    Assert-Equal (ConvertTo-ToolVersion '$Format:%h %cI %s$') $null 'the unfilled placeholder is not a version'
    Assert-Equal $v.Release '' 'no subject: no v1 number'

    # v1.NN: pull requests merged since #143 (v1.00), from the merge commit's subject.
    $r = ConvertTo-ToolVersion '1aa57f4 2026-11-23T13:42:38+00:00 Merge pull request #143 from Patrick-Tresor/claude/x'
    Assert-Equal "$($r.Release)|$($r.Text)|$($r.Commit)" 'v1.00|v1.00|1aa57f4' 'the merge of #143 is v1.00'
    Assert-Equal (Get-ToolReleaseNumber 'Merge pull request #144 from a/b') 'v1.01' 'the next merge is v1.01'
    Assert-Equal (Get-ToolReleaseNumber 'Fix the stick copy (#250)') 'v1.107' 'a squash merge counts too'
    Assert-Equal (Get-ToolReleaseNumber 'Merge pull request #120 from a/b') '' 'a merge before v1.00 has no number'
    Assert-Equal (Get-ToolReleaseNumber 'Dashboard: History after 7 days') '' 'a plain commit has no number'
    $plain = ConvertTo-ToolVersion '853ca2f 2026-11-20T22:10:00+00:00 Dashboard: History after 7 days'
    Assert-Equal ($plain.Text -like '853ca2f (2026-11-2*)') $true 'a plain commit shows its commit and date'
    $rec = ConvertTo-ToolVersionRecord -Version $r -Target Usb
    $recPath = Join-Path $tmp 'rel.json'
    Save-JsonFile -Path $recPath -InputObject $rec
    Assert-Equal (Read-ToolVersionFile -Path $recPath).Text 'v1.00' 'the stick keeps the v1 number'
    Assert-Equal (ConvertTo-ToolVersion '') $null 'empty is not a version'

    # The repo's own version.txt keeps the placeholder that GitHub fills in, and .gitattributes asks for it.
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $repo 'src/version.txt')).Trim()) '$Format:%h %cI %s$' 'version.txt holds the git placeholder'
    Assert-Equal ([bool](Select-String -LiteralPath (Join-Path $repo '.gitattributes') -Pattern '^src/version\.txt export-subst' -Quiet)) $true '.gitattributes fills version.txt in downloads'

    # A downloaded copy (no git): version.txt wins.
    $dl = Join-Path $tmp 'dl'
    New-Item -ItemType Directory -Path $dl | Out-Null
    [IO.File]::WriteAllText((Join-Path $dl 'version.txt'), "abcdef1 2026-11-01T10:00:00Z`n")
    Assert-Equal (Get-ToolVersion -SourceRoot $dl).Commit 'abcdef1' 'downloaded copy: version from version.txt'

    # Inside WinPE: the build's tool-version.json wins over everything.
    New-Item -ItemType Directory -Path (Join-Path $dl 'config') | Out-Null
    $baked = ConvertTo-ToolVersionRecord -Version (ConvertTo-ToolVersion '1234567 2026-11-10T08:00:00Z') -Target Usb -Built ([datetime]'2026-11-10 09:30')
    Save-JsonFile -Path (Join-Path $dl 'config/tool-version.json') -InputObject $baked
    $pe = Get-ToolVersion -SourceRoot $dl
    Assert-Equal $pe.Commit '1234567' 'WinPE: version from the baked tool-version.json'
    Assert-Equal $pe.Built '2026-11-10 09:30' 'WinPE: build time kept'

    # A copy with neither: "dev".
    $bare = Join-Path $tmp 'bare'
    New-Item -ItemType Directory -Path $bare | Out-Null
    Set-Content -LiteralPath (Join-Path $bare 'a.ps1') -Value '#'
    $dev = Get-ToolVersion -SourceRoot $bare
    Assert-Equal ($dev.Commit -in 'dev') $true 'no version.txt and no git: dev'

    # Comparing a stick with the console.
    $console = ConvertTo-ToolVersion '2222222 2026-11-20T10:00:00Z'
    $older = ConvertTo-ToolVersion '1111111 2026-11-11T10:00:00Z'
    $newer = ConvertTo-ToolVersion '3333333 2026-11-25T10:00:00Z'
    Assert-Equal (Compare-ToolVersion -Console $console -Stick $console) 'Same' 'same commit: Same'
    Assert-Equal (Compare-ToolVersion -Console $console -Stick $older) 'Older' 'older commit: Older'
    Assert-Equal (Compare-ToolVersion -Console $console -Stick $newer) 'Newer' 'newer commit: Newer'
    Assert-Equal (Compare-ToolVersion -Console $console -Stick $null) 'Older' 'stick without a version file: Older'
    Assert-Equal (Compare-ToolVersion -Console (New-ToolVersion -Commit 'dev') -Stick $older) 'Unknown' 'dev console without a date: Unknown'

    # The banner text, from sticks' DEPLOY roots.
    $stickA = Join-Path $tmp 'stickA'; $stickB = Join-Path $tmp 'stickB'; $stickC = Join-Path $tmp 'stickC'
    New-Item -ItemType Directory -Path $stickA, $stickB, $stickC | Out-Null
    Save-JsonFile -Path (Join-Path $stickA 'tool-version.json') -InputObject (ConvertTo-ToolVersionRecord -Version $older -Target Usb -Built ([datetime]'2026-11-11 12:00'))
    Save-JsonFile -Path (Join-Path $stickB 'tool-version.json') -InputObject (ConvertTo-ToolVersionRecord -Version $console -Target Usb)
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickB)) $null 'an up-to-date stick: no banner'
    $msg = Get-StaleStickMessage -Console $console -StickRoots @($stickA, $stickB)
    Assert-Equal ($msg -like "*$stickA*1111111*2026-11-11 12:00*2222222*Update the stick*") $true 'an old stick: banner names it, both versions and how to update'
    $msg = Get-StaleStickMessage -Console $console -StickRoots @($stickC)
    Assert-Equal ($msg -like '*built before this console stamped versions*') $true 'a stick from before versions: banner too'
    # Home's USB stick tile: the same facts in a few words, next to its own Update link.
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickA) -Short) "Built with $($older.Text) on 2026-11-11 12:00. This console is $($console.Text)." 'short: both versions, no drive or how-to'
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickB) -Short) $null 'short: an up-to-date stick has none'
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickC) -Short) "Built before versions were stamped. This console is $($console.Text)." 'short: a stick from before versions'
    # One banner for Deploy Settings too: a stick of this version built before the settings changed needs updating.
    $stickD = Join-Path $tmp 'stickD'; New-Item -ItemType Directory -Path $stickD | Out-Null
    Save-JsonFile -Path (Join-Path $stickD 'tool-version.json') -InputObject (ConvertTo-ToolVersionRecord -Version $console -Target Usb -Built ([datetime]'2026-11-26 09:00'))
    $msg = Get-StaleStickMessage -Console $console -StickRoots @($stickD) -SettingsChanged '2026-11-27 15:40'
    Assert-Equal ($msg -like "*$stickD*2026-11-26 09:00*Deploy Settings changed on 2026-11-27 15:40*Update the stick*") $true 'a stick built before the settings changed: banner'
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickD) -SettingsChanged '2026-11-27 15:40' -Short) 'Built on 2026-11-26 09:00, before the Deploy Settings changed on 2026-11-27 15:40.' 'short: settings changed after the build'
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickD) -SettingsChanged '2026-11-25 08:00') $null 'built after the change: no banner'
    Assert-Equal (Test-StickStale -Console $console -Stick (Get-StickToolVersion -StickRoot $stickD) -SettingsChanged '') $false 'no settings change recorded: up to date'

    $change = '2026-11-26 09:00:15.0000000'
    Assert-Equal (Test-StickStale -Console $console -Stick (Get-StickToolVersion -StickRoot $stickD) -SettingsChanged $change) $true 'legacy media built in the minute of a newer settings change is refreshed'
    $record = ConvertTo-ToolVersionRecord -Version $console -Target Usb -Built ([datetime]'2026-11-26 09:00:12')
    $record['winpeSettingsChangedAt'] = $change
    Save-JsonFile -Path (Join-Path $stickD 'tool-version.json') -InputObject $record
    $applied = Get-StickToolVersion -StickRoot $stickD
    Assert-Equal $applied.Built '2026-11-26 09:00' 'the existing build-date format is unchanged'
    Assert-Equal (Test-StickStale -Console $console -Stick $applied -SettingsChanged $change) $false 'the applied settings revision supersedes the older build start time'
    Assert-Equal (Get-StaleStickMessage -Console $console -StickRoots @($stickD)) $null 'callers that omit settings can still check only the tool version'
    Assert-Equal (Test-StickStale -Console $console -Stick $applied -SettingsChanged '2026-11-26 09:00:16.0000000') $true 'a later settings save in the same minute still marks media stale'
    Assert-Equal (Test-WinPESettingsStale -CurrentChange $change -AppliedChange '') $true 'a boot image built before any settings changes is stale after the first save'

    # The network boot image (<root>\Boot) gets a banner too when it is older than the console.
    $root = Join-Path $tmp 'root'; $boot = Join-Path $root 'Boot'
    New-Item -ItemType Directory -Path $boot | Out-Null
    Assert-Equal (Get-StaleBootImageMessage -Console $console -ContentRoot $root) $null 'no network boot image: no banner'
    Set-Content -LiteralPath (Join-Path $boot 'boot.wim') -Value 'x'
    Assert-Equal ((Get-StaleBootImageMessage -Console $console -ContentRoot $root) -like '*network boot image was built before*') $true 'boot image without a version: banner'
    Save-JsonFile -Path (Join-Path $boot 'tool-version.json') -InputObject (ConvertTo-ToolVersionRecord -Version $older -Target Wim)
    Assert-Equal ((Get-StaleBootImageMessage -Console $console -ContentRoot $root) -like '*1111111*2222222*Rebuild*') $true 'older boot image: banner names both versions'
    Save-JsonFile -Path (Join-Path $boot 'tool-version.json') -InputObject (ConvertTo-ToolVersionRecord -Version $console -Target Wim)
    Assert-Equal (Get-StaleBootImageMessage -Console $console -ContentRoot $root) $null 'up-to-date boot image: no banner'

    # The media build writes the version into boot.wim and onto the stick; WinPE logs it.
    $build = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
    Assert-Equal ($build -match 'config\\tool-version\.json') $true 'build puts tool-version.json into boot.wim'
    Assert-Equal ($build -match 'Join-Path \$destination ''tool-version\.json''') $true 'build puts tool-version.json on the DEPLOY partition'
    $copy = Get-Content -Raw (Join-Path $repo 'src/MediaCopy.psm1')
    Assert-Equal ($build -match 'Publish-NetworkBootMedia .*?-VersionRecord \$versionRecord' -and
        $copy -match "tool-version\.json'\) -InputObject \x24VersionRecord") $true 'network boot publication writes Boot\tool-version.json'
    $deploy = Get-DeployImageCode
    Assert-Equal ($deploy -match 'Imaging tool version') $true 'Deploy.log starts with the version'
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests
