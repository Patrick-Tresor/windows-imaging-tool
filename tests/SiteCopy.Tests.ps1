# Tests for site copies of the content (Patrick, 2026-12-28: "copies of the content at each site, so remote sites don't
# pull the image over the WAN"): the Site copies box, which site a PC's network picks, taking a file from the site copy
# only when it matches the main share, and the copy to the sites. Run: pwsh -File tests/SiteCopy.Tests.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $repo 'src/SiteCopy.psm1') -Force
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force
Set-DeployLogPath -Path (Join-Path ([IO.Path]::GetTempPath()) "SiteCopy-$([guid]::NewGuid().ToString('N')).log")

# The Site copies box.
$r = ConvertFrom-SiteCopyText -Text "\\SITE2-SRV\Deploy\  10.20.0.0/16, 10.21.4.0/24`r`n`r`n# a note`n\\SITE3\Imager;192.168.5.0/24" -MainShare '\\MAIN\Deploy'
Assert-Equal $r.Problems.Count 0 'two sites read without problems'
Assert-Equal "$($r.Sites[0].path)|$($r.Sites[0].subnets -join ',')" '\\SITE2-SRV\Deploy|10.20.0.0/16,10.21.4.0/24' 'share (no trailing \) and its networks'
Assert-Equal "$($r.Sites[1].path)|$($r.Sites[1].subnets -join ',')" '\\SITE3\Imager|192.168.5.0/24' 'a ; separates too'
Assert-Equal (ConvertTo-SiteCopyText $r.Sites) "\\SITE2-SRV\Deploy  10.20.0.0/16, 10.21.4.0/24`r`n\\SITE3\Imager  192.168.5.0/24" 'saved sites shown back in the box'
Assert-Equal ((ConvertFrom-SiteCopyText -Text 'SITE2\Deploy 10.0.0.0/8').Problems[0] -like '*must start with its share*') $true 'a share without \\ is refused'
Assert-Equal ((ConvertFrom-SiteCopyText -Text '\\SITE2\Deploy').Problems[0] -like '*Add the networks*') $true 'a site needs its networks'
Assert-Equal ((ConvertFrom-SiteCopyText -Text '\\SITE2\Deploy 10.20.0.0/40').Problems[0] -like '*10.20.0.0/40 is not a network*') $true 'a bad mask is refused'
Assert-Equal ((ConvertFrom-SiteCopyText -Text '\\SITE2\Deploy 300.1.1.0/24').Problems[0] -like '*not a network*') $true 'a bad address is refused'
Assert-Equal ((ConvertFrom-SiteCopyText -Text '\\MAIN\Deploy 10.0.0.0/8' -MainShare '\\MAIN\Deploy\').Problems[0] -like '*content share itself*') $true 'the content share cannot be its own site copy'
Assert-Equal ((ConvertFrom-SiteCopyText -Text "\\S2\D 10.0.0.0/8`n\\s2\d 10.1.0.0/16").Problems[0] -like '*listed twice*') $true 'a site listed twice is refused'
Assert-Equal (ConvertFrom-SiteCopyText -Text '').Sites.Count 0 'an empty box: no sites'

# Which site a PC's address picks.
Assert-Equal (Test-AddressInSubnet -Address '10.20.3.4' -Subnet '10.20.0.0/16') $true 'in the network'
Assert-Equal (Test-AddressInSubnet -Address '10.21.3.4' -Subnet '10.20.0.0/16') $false 'outside the network'
Assert-Equal (Test-AddressInSubnet -Address '192.168.1.200' -Subnet '192.168.1.128/25') $true 'a /25 upper half'
Assert-Equal (Test-AddressInSubnet -Address '192.168.1.100' -Subnet '192.168.1.128/25') $false 'not the lower half'
Assert-Equal (Test-AddressInSubnet -Address '10.9.9.9' -Subnet '10.9.9.9') $true 'a lone address is /32'
Assert-Equal (Test-AddressInSubnet -Address 'fe80::1' -Subnet '10.0.0.0/8') $false 'IPv6 never matches'
$sites = $r.Sites
Assert-Equal (Select-ContentSite -Sites $sites -Addresses @('10.10.64.51')).path '' 'a PC at the main site picks no site copy'
Assert-Equal (Select-ContentSite -Sites $sites -Addresses @('169.254.1.1', '10.21.4.30')).path '\\SITE2-SRV\Deploy' 'any of its addresses picks the site'
Assert-Equal (Select-ContentSite -Sites @() -Addresses @('10.21.4.30')) $null 'no sites at all'

# WinPE maps the site copy as Y:, or carries on with the main share alone.
$settings = [pscustomobject]@{ share = [pscustomobject]@{ path = '\\MAIN\Deploy' }; sites = $sites }
$mounted = @()
$used = Connect-SiteShare -Settings $settings -User 'corp.example.com\image' -Password 'x' -Addresses @('192.168.5.7') -Sleep { } -Mount { param($p) $script:mounted += $p }
Assert-Equal $used '\\SITE3\Imager' 'a PC in the site network maps its copy'
Assert-Equal ($mounted -join '|') '\\SITE3\Imager' 'mapped on the first try'
$used = Connect-SiteShare -Settings $settings -Addresses @('10.10.64.51') -Mount { throw 'must not map' }
Assert-Equal $used $null 'no site for the main site network: nothing mapped'
$used = Connect-SiteShare -Settings $settings -Addresses @('10.20.1.1') -RetrySeconds 0 -Sleep { } -Mount {
    $e = New-Object Exception 'Could not map: System error 53 has occurred.'; $e.Data['NetUseCode'] = 53; throw $e }
Assert-Equal $used $null 'an unreachable site server leaves everything to the main share'
Assert-Equal (Get-NearestCopy 'Z:\Images\Win11.wim') 'Z:\Images\Win11.wim' 'after a failed site mapping, paths stay on the main share'

# A file or folder comes from the site copy only when it is the same as the main share's.
$tmp = Join-Path ([IO.Path]::GetTempPath()) "SiteCopy-$([guid]::NewGuid().ToString('N'))"
$main = Join-Path $tmp 'main'; $site = Join-Path $tmp 'site'
foreach ($d in "$main/Images", "$site/Images", "$main/Drivers/Dell/Latitude 5521", "$site/Drivers/Dell/Latitude 5521", "$main/Templates", "$site/Templates") {
    [void][IO.Directory]::CreateDirectory($d)
}
$when = [datetime]::new(2026, 12, 20, 10, 0, 0, [DateTimeKind]::Utc)
foreach ($f in "$main/Images/Win11.wim", "$site/Images/Win11.wim", "$main/Images/Old.wim", "$site/Images/Old.wim", "$main/Images/New.wim",
    "$main/Drivers/Dell/Latitude 5521/a.inf", "$site/Drivers/Dell/Latitude 5521/a.inf", "$main/Templates/T.xml", "$site/Templates/T.xml") {
    [IO.File]::WriteAllText($f, 'same'); [IO.File]::SetLastWriteTimeUtc($f, $when)
}
[IO.File]::WriteAllText("$site/Images/Old.wim", 'older')   # behind the main share
$sep = [IO.Path]::DirectorySeparatorChar
& (Get-Module DeployCommon) { param($m, $s) $script:SiteShare = @{ Root = "$s$([IO.Path]::DirectorySeparatorChar)"; Path = '\\SITE3\Imager'; MainRoot = "$m$([IO.Path]::DirectorySeparatorChar)" }; $script:SiteFingerprints = @{} } $main $site
Assert-Equal (Get-NearestCopy "$main${sep}Images${sep}Win11.wim") "$site${sep}Images${sep}Win11.wim" 'the same image comes from the site copy'
Assert-Equal (Get-NearestCopy "$main${sep}Images${sep}Old.wim") "$main${sep}Images${sep}Old.wim" 'a site copy that is behind is not used'
Assert-Equal (Get-NearestCopy "$main${sep}Images${sep}New.wim") "$main${sep}Images${sep}New.wim" 'an image not copied yet comes from the main share'
Assert-Equal (Get-NearestCopy "$main${sep}Drivers${sep}Dell${sep}Latitude 5521") "$site${sep}Drivers${sep}Dell${sep}Latitude 5521" 'a matching driver folder comes from the site copy'
Assert-Equal (Get-NearestCopy "$main${sep}Templates${sep}T.xml") "$main${sep}Templates${sep}T.xml" 'templates always come from the main share'
Assert-Equal (Get-NearestCopy 'C:\Other\Win11.wim') 'C:\Other\Win11.wim' 'a path elsewhere is left alone'
Assert-Equal (Get-NearestCopy '') '' 'no path: nothing to swap'
[IO.File]::AppendAllText("$site/Drivers/Dell/Latitude 5521/b.inf", 'extra')
& (Get-Module DeployCommon) { $script:SiteFingerprints = @{} }
Assert-Equal (Get-NearestCopy "$main${sep}Drivers${sep}Dell${sep}Latitude 5521") "$main${sep}Drivers${sep}Dell${sep}Latitude 5521" 'a driver folder that differs comes from the main share'
& (Get-Module DeployCommon) { $script:SiteShare = $null }

# The copy to the sites: one robocopy per folder, results kept for Deploy Settings.
$root = Join-Path $tmp 'root'
foreach ($d in 'Images', 'Drivers', 'config') { [void][IO.Directory]::CreateDirectory((Join-Path $root $d)) }
$calls = [Collections.Generic.List[string]]::new()
$connected = [Collections.Generic.List[string]]::new()
$res = Invoke-SiteCopy -ContentRoot $root -Settings $settings -Now { [datetime]'2026-12-28T22:00:00' } -Connect { param($p) $connected.Add($p) } -Robocopy {
    param([string[]]$Arguments)
    $calls.Add("$($Arguments[1])")
    if ($Arguments[1] -like '\\SITE3*Drivers') { 16 } else { 1 }
}
Assert-Equal ($connected -join '|') '\\SITE2-SRV\Deploy|\\SITE3\Imager' 'signs in to each site share'
Assert-Equal ($calls -join '|') '\\SITE2-SRV\Deploy\Images|\\SITE2-SRV\Deploy\Drivers|\\SITE3\Imager\Images|\\SITE3\Imager\Drivers' 'Images and Drivers copied to each site (no Applications folder here)'
Assert-Equal "$($res[0].state)|$($res[1].state)" 'Done|Failed' 'robocopy 16 is a failure, 1 is a copy'
Assert-Equal ($res[1].message -like '*Drivers (robocopy 16)*SiteCopy*SITE3.log*') $true 'the failure names the folder and the log'
$status = @(Get-SiteCopyStatus -ContentRoot $root)
Assert-Equal $status.Count 2 'both results saved'
$text = Format-SiteCopyStatus -Status $status -Sites $sites
Assert-Equal ($text -split "`n")[0] 'SITE2-SRV: up to date at 2026-12-28 22:00.' 'Deploy Settings line for a done copy'
Assert-Equal (($text -split "`n")[1] -like 'SITE3: copy failed at 2026-12-28 22:00. Not copied: Drivers*') $true 'and for a failed one'
Assert-Equal (Format-SiteCopyStatus -Status @() -Sites @($sites[0])) 'SITE2-SRV: not copied yet.' 'a new site is not copied yet'
$a = Get-SiteCopyRobocopyArgs -Source 'C:\Imager\Images' -Destination '\\S\D\Images' -LogPath 'C:\x.log'
Assert-Equal (($a -contains '/MIR') -and ($a -contains '/Z') -and ($a -contains 'Previous') -and ($a -contains '*.guard') -and ($a -contains '/LOG+:C:\x.log')) $true 'mirror, restartable, no earlier versions or lock files'
$t = Get-SiteCopyTaskCommand -ScriptPath 'C:\Tool\src\Sync-SiteContent.ps1' -ContentRoot 'C:\Imager\'
Assert-Equal $t.Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Tool\src\Sync-SiteContent.ps1" -ContentRoot "C:\Imager"' 'the nightly task runs the copy for this content root'

# Deploy Settings keeps the sites, and a site change does not ask for a stick update.
Initialize-ContentRoot -Path (Join-Path $tmp 'cr') | Out-Null
$cr = Join-Path $tmp 'cr'
$r1 = Save-DeploySettingsPage -ContentRoot $cr -SharePath '\\MAIN\Deploy' -Options @{ Sites = @($sites) }
$saved = Get-DeploySettings -ContentRoot $cr
Assert-Equal (ConvertTo-SiteCopyText (Get-DeploySites $saved)) (ConvertTo-SiteCopyText $sites) 'sites saved in deploy-settings.json'
Assert-Equal "$(@($saved.sites[1].subnets).GetType().Name)" 'Object[]' 'one network stays a list'
$r2 = Save-DeploySettingsPage -ContentRoot $cr -SharePath '\\MAIN\Deploy' -Options @{ Sites = @($sites[0]) }
Assert-Equal $r2.MediaOutOfDate $false 'a site change needs no stick update (WinPE reads them from the share)'
$null = Save-DeploySettingsPage -ContentRoot $cr -SharePath '\\MAIN\Deploy' -Options @{ Sites = @() }
Assert-Equal (Get-DeploySites (Get-DeploySettings -ContentRoot $cr)).Count 0 'clearing the box removes the sites'

Remove-Item -LiteralPath $tmp -Recurse -Force
Complete-Tests
