# Plain-PowerShell tests for the kept folder scans (src/FolderScan.psm1): the Driver Library's driver counts and the
# Media tab's pack sizes are walked again only for a folder that changed. Run: pwsh -File tests/FolderScan.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("imaging-scan-" + [guid]::NewGuid())
$oldLocal = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $tmp 'local'
try {
    $scan = Import-Module (Join-Path $repo 'src/FolderScan.psm1') -Force -PassThru
    $pack = Join-Path $tmp 'Dell/Latitude 5440'
    [void](New-Item -ItemType Directory -Force (Join-Path $pack 'audio/x64'))
    Set-Content (Join-Path $pack 'audio/x64/a.inf') 'x'
    Set-Content (Join-Path $pack 'b.inf') 'x'

    $script:walks = 0
    $count = { $script:walks++; @(Get-ChildItem -LiteralPath $pack -Filter *.inf -Recurse -File).Count }
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count) 2 'first look walks the files'
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count) 2 'unchanged folder: same count'
    Assert-Equal $script:walks 1 'an unchanged folder is not walked again'

    # A console start reads what the last one kept.
    $scan = Import-Module (Join-Path $repo 'src/FolderScan.psm1') -Force -PassThru
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count) 2 'kept between console starts'
    Assert-Equal $script:walks 1 'kept count used after a restart'
    Assert-Equal ([IO.File]::Exists((Join-Path $env:LOCALAPPDATA 'ImagingConsole/folder-scans.json'))) $true 'kept in folder-scans.json'

    # A driver added deep in the tree changes the stamp (its folder's time).
    $before = Get-FolderTreeStamp -Folder $pack
    Start-Sleep -Milliseconds 1100
    Set-Content (Join-Path $pack 'audio/x64/c.inf') 'x'
    Assert-Equal ((Get-FolderTreeStamp -Folder $pack) -ne $before) $true 'a file added in a sub-folder changes the stamp'
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count) 3 'changed folder: counted again'
    Assert-Equal $script:walks 2 'a changed folder is walked again'

    # A new sub-folder, and a removed one, change it too.
    $before = Get-FolderTreeStamp -Folder $pack
    [void](New-Item -ItemType Directory (Join-Path $pack 'net'))
    Assert-Equal ((Get-FolderTreeStamp -Folder $pack) -ne $before) $true 'a new sub-folder changes the stamp'

    # A result over a day old is asked again (a file replaced in place keeps every folder time).
    & $scan { foreach ($k in @($script:scans.Keys)) { $script:scans[$k].Time = [datetime]::UtcNow.AddDays(-2); $script:scans[$k].Stamp = Get-FolderTreeStamp -Folder $args[0] } } $pack
    [void](Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count)
    Assert-Equal $script:walks 3 'a day-old result is walked again'

    # Another kind for the same folder is its own result.
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'sizes' -Scan { 'sizes' }) 'sizes' 'each kind is kept apart'

    # A missing folder is scanned each time, nothing kept.
    $missing = Join-Path $tmp 'nope'
    $script:walks = 0
    [void](Get-CachedFolderScan -Folder $missing -Kind 'count *.inf' -Scan $count)
    [void](Get-CachedFolderScan -Folder $missing -Kind 'count *.inf' -Scan $count)
    Assert-Equal $script:walks 2 'a folder that cannot be stamped is not kept'

    # A damaged file is ignored: every folder is walked again.
    [IO.File]::WriteAllText((Join-Path $env:LOCALAPPDATA 'ImagingConsole/folder-scans.json'), '{ not json')
    $scan = Import-Module (Join-Path $repo 'src/FolderScan.psm1') -Force -PassThru
    $script:walks = 0
    Assert-Equal (Get-CachedFolderScan -Folder $pack -Kind 'count *.inf' -Scan $count) 3 'damaged file: counted again'
    Assert-Equal $script:walks 1 'damaged file: walked once'

    # The Driver Library and the Media tab use it.
    Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
    Import-Module (Join-Path $repo 'src/MediaContent.psm1') -Force
    $root = Join-Path $tmp 'root'
    Initialize-ContentRoot -Path $root
    $drv = Join-Path $root 'Drivers/Dell/Latitude 5521'
    [void](New-Item -ItemType Directory -Force (Join-Path $drv 'net'))
    [IO.File]::WriteAllBytes((Join-Path $drv 'net/n.inf'), [byte[]]::new(1000))
    [IO.File]::WriteAllBytes((Join-Path $drv 'n.sys'), [byte[]]::new(500))
    $catalog = [pscustomobject]@{ entries = @([pscustomobject]@{ maker = 'Dell'; model = 'Latitude 5521'; path = 'Dell\Latitude 5521' }) }
    $catalog | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $root 'config/driver-catalog.json')
    Assert-Equal (@(Get-DriverCatalogRows -ContentRoot $root)[0].Status) '1 driver' 'library count'
    Assert-Equal (@(Get-DriverCatalogRows -ContentRoot $root)[0].Status) '1 driver' 'library count from what was kept'
    Assert-Equal ((Get-MediaDriverPacks -ContentRoot $root | Where-Object Path -eq 'Dell\Latitude 5521').Size) ([int64]1500) 'pack size'
    Assert-Equal ((Get-MediaDriverPacks -ContentRoot $root | Where-Object Path -eq 'Dell\Latitude 5521').Size) ([int64]1500) 'pack size from what was kept'
    $kept = [IO.File]::ReadAllText((Join-Path $env:LOCALAPPDATA 'ImagingConsole/folder-scans.json')) | ConvertFrom-Json
    Assert-Equal (@($kept.scans | Where-Object { $_.Key -like 'sizes|*latitude 5521' }).Count) 1 'the Media tab keeps its sizes'
    Assert-Equal (@($kept.scans | Where-Object { $_.Key -like 'count `*.inf|*latitude 5521' }).Count) 1 'the Driver Library keeps its count'
    Start-Sleep -Milliseconds 1100
    [IO.File]::WriteAllBytes((Join-Path $drv 'net/m.inf'), [byte[]]::new(250))
    Assert-Equal (@(Get-DriverCatalogRows -ContentRoot $root)[0].Status) '2 drivers' 'a driver added: library counts again'
    Assert-Equal ((Get-MediaDriverPacks -ContentRoot $root | Where-Object Path -eq 'Dell\Latitude 5521').Size) ([int64]1750) 'a driver added: size again'
} finally {
    $env:LOCALAPPDATA = $oldLocal
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests 'All tests passed'
