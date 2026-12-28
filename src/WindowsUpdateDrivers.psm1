# Drivers from Windows Update at first boot, for a PC deployed with no driver pack of its own (any maker the Driver
# Library has no pack for: Acer, ASUS, Microsoft Surface, Fujitsu...). Windows Update has the chipset, graphics,
# network, audio and other drivers that makers publish there. It runs in its own PowerShell process with a time
# limit, so a Windows Update that hangs can't hold first boot (and the logon screen) forever.
# PowerShell 5.1 compatible; nothing Windows-only runs at import.

Import-Module (Join-Path $PSScriptRoot 'JsonFile.psm1')

function Test-WindowsUpdateDriversNeeded {
    # $true when the deploy found no driver pack made for this model: no catalog entry (None), only a maker
    # fallback or WinPE drivers (Fallback), or a listed pack whose folder is missing (MissingFolder).
    param($DriverMatch)
    if (-not $DriverMatch) { return $true }
    "$($DriverMatch.Status)" -in 'None', 'Fallback', 'MissingFolder'
}

function Get-WindowsUpdateDriverScript {
    # The script the separate process runs. Writes { found; installed; failed; reboot; titles; error } to $ResultPath.
    # Searches Windows Update itself (ServerSelection 2), not the WSUS server a domain may set, since WSUS servers
    # rarely carry drivers. A network that is not up yet (just after setup) gets three tries a minute apart.
    param([Parameter(Mandatory)][string]$ResultPath)
    $path = $ResultPath.Replace("'", "''")
    @"
`$ErrorActionPreference = 'Stop'
`$r = [ordered]@{ found = 0; installed = 0; failed = 0; reboot = `$false; titles = @(); error = '' }
try {
    `$session = New-Object -ComObject Microsoft.Update.Session
    `$session.ClientApplicationID = 'Windows Imaging Tool'
    `$searcher = `$session.CreateUpdateSearcher()
    `$searcher.ServerSelection = 2
    `$found = `$null
    for (`$try = 1; -not `$found; `$try++) {
        try { `$found = `$searcher.Search("IsInstalled=0 and Type='Driver' and IsHidden=0") }
        catch { if (`$try -ge 3) { throw }; Start-Sleep -Seconds 60 }
    }
    `$list = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach (`$u in `$found.Updates) {
        if (-not `$u.EulaAccepted) { `$u.AcceptEula() }
        [void]`$list.Add(`$u)
        `$r.titles += "`$(`$u.Title)"
    }
    `$r.found = `$list.Count
    if (`$list.Count) {
        `$downloader = `$session.CreateUpdateDownloader()
        `$downloader.Updates = `$list
        [void]`$downloader.Download()
        `$installer = `$session.CreateUpdateInstaller()
        `$installer.Updates = `$list
        `$result = `$installer.Install()
        for (`$i = 0; `$i -lt `$list.Count; `$i++) {
            # 2 = succeeded, 3 = succeeded with errors
            if (`$result.GetUpdateResult(`$i).ResultCode -in 2, 3) { `$r.installed++ } else { `$r.failed++ }
        }
        `$r.reboot = [bool]`$result.RebootRequired
    }
} catch { `$r.error = `$_.Exception.Message }
[IO.File]::WriteAllText('$path', (`$r | ConvertTo-Json -Depth 3))
"@
}

function ConvertTo-WindowsUpdateDriverSummary {
    # One line for FirstBoot.log from the result file's object ($null: the process gave nothing back).
    param($Result, [switch]$TimedOut)
    if ($TimedOut) { return 'Windows Update drivers: stopped after the time limit; Windows Update carries on by itself later' }
    if (-not $Result) { return 'Windows Update drivers: no result; Windows Update carries on by itself later' }
    if ($Result.error) { return "Windows Update drivers: could not search ($($Result.error)); Windows Update carries on by itself later" }
    if (-not [int]$Result.found) { return 'Windows Update drivers: none needed' }
    $line = "Windows Update drivers: $([int]$Result.installed) of $([int]$Result.found) installed"
    if ([int]$Result.failed) { $line += ", $([int]$Result.failed) failed" }
    if ($Result.reboot) { $line += ' (active after the next restart)' }
    $line
}

function Invoke-WindowsUpdateDrivers {
    <#
    .SYNOPSIS
        Searches Windows Update for this PC's missing drivers and installs them, in a separate PowerShell process
        stopped after -TimeoutMinutes. Returns @{ Summary; Result; TimedOut }. Never throws.
    #>
    param([int]$TimeoutMinutes = 20, [scriptblock]$Log = { param($m) })
    $resultPath = [IO.Path]::Combine($env:WINDIR, 'Temp', 'WindowsUpdateDrivers.json')
    [IO.File]::Delete($resultPath)
    $timedOut = $false
    $result = $null
    try {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-WindowsUpdateDriverScript -ResultPath $resultPath)))
        $exe = [IO.Path]::Combine($env:WINDIR, 'System32\WindowsPowerShell\v1.0\powershell.exe')
        $proc = Start-Process -FilePath $exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded -WindowStyle Hidden -PassThru
        if (-not $proc.WaitForExit($TimeoutMinutes * 60000)) {
            $timedOut = $true
            try { $proc.Kill() } catch { }
        }
        $result = Read-JsonFile -Path $resultPath
    } catch { & $Log "Windows Update drivers: $($_.Exception.Message)" }
    $summary = ConvertTo-WindowsUpdateDriverSummary -Result $result -TimedOut:$timedOut
    if ($result -and @($result.titles).Count) { foreach ($t in @($result.titles)) { & $Log "  $t" } }
    @{ Summary = $summary; Result = $result; TimedOut = $timedOut }
}

Export-ModuleMember -Function Test-WindowsUpdateDriversNeeded, Get-WindowsUpdateDriverScript, ConvertTo-WindowsUpdateDriverSummary, Invoke-WindowsUpdateDrivers
