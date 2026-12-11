# Exercise the planner without Windows copy APIs or a physical USB device.
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../src/MediaCopy.psm1')
$base = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    $src = Join-Path $base 'source'
    $stick = Join-Path $base 'stick'
    foreach ($path in 'source/Applications/Test/setup.exe', 'source/OEM/Dell/a.inf',
        'stick/Images/os.wim', 'stick/Applications/Test.wim', 'stick/OEM/Dell.wim') {
        New-Item -Path (Join-Path $base $path) -ItemType File -Force | Out-Null
    }
    $plan = Get-MediaCopyPlan $src -Files 'Images\os.wim' -Folders 'Gone'
    $blocked = $false
    try { $null = Get-MediaUpdatePlan $plan $stick }
    catch { $blocked = $_.Exception.Message -like '*Images\os.wim*' }
    if (-not $blocked) { throw 'Incomplete source allowed a deletion plan' }
    $check = Compare-StickContent $plan $stick
    if ($check.UpToDate -or $check.NotInRoot.Count -ne 2) { throw 'Missing source diagnostics lost' }

    $plan = Get-MediaCopyPlan $src -Folders Applications, OEM
    $check = Compare-StickContent $plan $stick -DriverRoots OEM
    if ($check.UpToDate -or ($check.Missing -join ',') -ne 'Applications\Test\setup.exe') { throw 'Application hidden by WIM' }
    if (($check.Packed -join ',') -ne 'OEM\Dell') { throw 'Custom driver pack was not recognized' }

    # Simulate a nonterminating enumeration error even on runners with full filesystem access.
    foreach ($kind in 'Directory', 'File') {
        $blocked = & (Get-Module MediaCopy) {
            param($root, $kind)
            function Get-ChildItem {
                [CmdletBinding()]
                param($LiteralPath, [switch]$Directory, [switch]$File, [switch]$Recurse, [switch]$Force)
                if ($PSBoundParameters.ContainsKey($kind)) { Write-Error 'Scan failed' }
            }
            $ErrorActionPreference = 'Continue'
            try { $null = Get-MediaCopyPlan $root -Folders Applications; $false }
            catch { $_.Exception.Message -like '*Scan failed*' }
        } $src $kind
        if (-not $blocked) { throw "$kind scan error was ignored" }
    }
    Write-Host 'Media safety checks passed.'
} finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
