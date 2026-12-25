# Plain-PowerShell tests for what a USB stick gets copied: the answer files and the images they name.
# Run: pwsh -File tests/MediaContent.Tests.ps1. Works on Windows and Linux; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/Console/ConsoleData.psm1') -Force
Import-Module (Join-Path $repo 'src/MediaContent.psm1') -Force
Import-Module (Join-Path $repo 'src/AnswerFile.psm1')
Import-Module (Join-Path $repo 'src/SecretVault.psm1')

Import-Module (Join-Path $repo 'src/UsbDisk.psm1') -Force
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
function Set-AnswerImage([string]$Path, [string]$File, [string]$Version) {
    [xml]$x = Get-Content -Raw $Path
    $x.deployment.image.file = $File
    $x.deployment.image.version = $Version
    $x.Save($Path)
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("imaging-media-" + [guid]::NewGuid())
try {
    Initialize-ContentRoot -Path $root
    $answers = Join-Path $root 'Templates'
    $images = Join-Path $root 'Images'

    # The sample answer file names Images\Win11-Enterprise.wim, which isn't captured yet: the build must stop.
    $c = Get-MediaContent -ContentRoot $root
    Assert-Equal $c.Problems.Count 1 'missing image is a problem'
    Assert-Equal ($c.Problems[0] -like '*Default uses image Images\Win11-Enterprise.wim, which is not in*') $true 'problem names the answer file and image'

    # With the image there: the answer file, its image and the folders it uses, but not an image nobody uses.
    Set-Content (Join-Path $images 'Win11-Enterprise.wim') 'wim'
    Set-Content (Join-Path $images 'Win11-Enterprise.updates.json') '{}'
    Set-Content (Join-Path $images 'Unused.wim') 'other'
    $c = Get-MediaContent -ContentRoot $root
    Assert-Equal $c.Problems.Count 0 'no problems once the image exists'
    Assert-Equal ($c.Files -join ';') 'Templates\Default.xml;Images\Win11-Enterprise.wim;Images\Win11-Enterprise.updates.json' 'answer file, its image and history are copied'
    Assert-Equal ($c.Folders -join ';') 'config;Tools;Drivers;Applications;Tasks' 'config, tools, drivers, applications and tasks are copied'
    Assert-Equal ($c.AnswerFiles[0].Image) 'Images\Win11-Enterprise.wim' 'answer file row shows its image'
    Assert-Equal (($c.Notes -join ' ') -like '*Template Default uses image Images\Win11-Enterprise.wim (not checked yet): run Images > Check image*') $true 'never-checked image: the build warns, no problem'
    & (Get-Module MediaContent) { param($file) Save-ImageCheckRecord $file $true 'all chunks' } (Join-Path $images 'Win11-Enterprise.wim')
    Assert-Equal (((Get-MediaContent -ContentRoot $root).Notes -join ' ') -like '*Check image*') $false 'checked image: no warning'
    Remove-Item -LiteralPath (Join-Path $images 'Win11-Enterprise.wim.check.json') -Force -ErrorAction SilentlyContinue

    $stamp = Get-ReimageSourceStamp -Share $root -Name Default
    $image = Join-Path $images 'Win11-Enterprise.wim'
    & (Get-Module MediaContent) { param($file) Save-ImageCheckRecord $file $false 'bad checksum' } $image
    Assert-Throws { Get-ReimageSourceStamp -Share $root -Name Default } '*failed its last full check*' 'reimage refuses failed image'
    Assert-Equal ((Get-MediaContent -ContentRoot $root).Problems[0] -like '*failed its last full check*') $true 'USB build refuses failed image'
    Set-Content $image 'new replacement'
    Assert-Equal ((Get-ReimageSourceStamp -Share $root -Name Default) -ne $stamp) $true 'the reimage source stamp follows an image change'
    Remove-Item -LiteralPath "$image.check.json" -Force

    # Two answer files: only the checked one and its image go on the stick.
    Copy-Item (Join-Path $answers 'Default.xml') (Join-Path $answers 'Lab.xml')
    Set-AnswerImage (Join-Path $answers 'Lab.xml') 'Images\Lab.esd' ''
    Set-Content (Join-Path $images 'Lab.esd') 'p1'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Lab'
    Assert-Equal ($c.Files -join ';') 'Templates\Lab.xml;Images\Lab.esd' 'only the checked answer file and its image'
    $c = Get-MediaContent -ContentRoot $root
    Assert-Equal ($c.AnswerFiles.Name -join ',') 'Default,Lab' 'no names given: every answer file'

    # A pinned version copies its folder in Images\Previous, not the current image.
    $prev = Join-Path $images 'Previous/Win11-Enterprise_20261022-1530'
    New-Item -ItemType Directory -Path $prev -Force | Out-Null
    Set-Content (Join-Path $prev 'Win11-Enterprise.wim') 'old'
    Set-AnswerImage (Join-Path $answers 'Default.xml') 'Images\Win11-Enterprise.wim' '20261022-1530'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal ($c.Files -join ';') 'Templates\Default.xml' 'pinned: current image not copied'
    Assert-Equal ($c.Folders -contains 'Images\Previous\Win11-Enterprise_20261022-1530') $true 'pinned: version folder copied'
    Set-AnswerImage (Join-Path $answers 'Default.xml') 'Images\Win11-Enterprise.wim' '20250101-0000'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal $c.Problems.Count 1 'pinned to a missing version: problem'

    # An image on a network path is read at deploy time, not copied.
    Set-AnswerImage (Join-Path $answers 'Default.xml') '\\server\images\Win11.wim' ''
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal $c.Problems.Count 0 'network image: not a problem'
    Assert-Equal ($c.Files -join ';') 'Templates\Default.xml' 'network image: not copied'

    # Driver packs: the Media tab lists the folders the catalog names, and only the checked ones are copied.
    Set-Content (Join-Path $root 'config/driver-catalog.json') @'
{
  "entries": [
    { "maker": "Dell", "sku": "0B0B", "path": "Dell\\Latitude 5440" },
    { "maker": "Dell", "model": "Latitude 5440", "path": "Dell\\Latitude 5440" },
    { "maker": "HP", "model": "EliteBook 840 G9", "path": "HP\\EliteBook 840 G9" },
    { "maker": "Lenovo", "machineType": "21HD", "path": "Lenovo\\T14, Gen 4" },
    { "maker": "Microsoft Corporation", "model": "Virtual Machine", "path": null }
  ],
  "fallbacks": { "Dell": "Dell\\_Generic" }
}
'@
    foreach ($d in 'Dell/Latitude 5440', 'HP/EliteBook 840 G9', 'Dell/_Generic', 'Unlisted/Model') {
        New-Item -ItemType Directory -Path (Join-Path $root "Drivers/$d") -Force | Out-Null
        Set-Content (Join-Path $root "Drivers/$d/net.inf") 'inf'
    }
    $packs = @(Get-MediaDriverPacks -ContentRoot $root)
    Assert-Equal ($packs.Path -join ';') 'Dell\Latitude 5440;HP\EliteBook 840 G9;Lenovo\T14, Gen 4;Dell\_Generic' 'driver packs: one row per catalog folder, not unlisted folders'
    Assert-Equal ($packs[0].Models -join ',') 'SKU 0B0B,Latitude 5440' 'driver packs: models that use the pack'
    Assert-Equal ($packs[0].Size -gt 0) $true 'driver packs: size measured'
    Assert-Equal $packs[2].Exists $false 'driver packs: missing folder flagged'
    Assert-Equal ($packs[2].Label -like '*folder missing*') $true 'driver packs: missing folder in label'
    Assert-Equal $packs[3].Fallback $true 'driver packs: maker fallback flagged'
    Assert-Equal ($packs[3].Label -like '*Dell fallback for unlisted models*') $true 'driver packs: fallback in label'
    $savedCatalog = Get-Content -Raw (Join-Path $root 'config/driver-catalog.json')
    Set-Content (Join-Path $root 'config/driver-catalog.json') '{ "entries": [], "fallbacks": { "HP": "HP\\_Generic", "Lenovo": "Lenovo\\_Generic" } }'
    New-Item -ItemType Directory -Path (Join-Path $root 'Drivers/HP/_Generic') -Force | Out-Null
    Set-Content (Join-Path $root 'Drivers/HP/_Generic/a.inf') 'inf'
    $fb = @(Get-MediaDriverPacks -ContentRoot $root)
    Assert-Equal ($fb.Path -join ';') 'HP\_Generic' 'fallback with a folder: listed'
    Assert-Equal (@($fb | Where-Object { $_.Label -like '*folder missing*' }).Count) 0 'fallback with no folder: not listed'
    Set-Content (Join-Path $root 'config/driver-catalog.json') $savedCatalog
    Remove-Item -Recurse -Force (Join-Path $root 'Drivers/HP/_Generic')
    # A pack inside another listed pack: both sizes right (files under the parent counted once each).
    Set-Content (Join-Path $root 'config/driver-catalog.json') '{ "entries": [ { "maker": "Dell", "model": "All Dell", "path": "Dell" }, { "maker": "Dell", "model": "Latitude 5440", "path": "Dell\\Latitude 5440" } ], "fallbacks": {} }'
    $nested = @(Get-MediaDriverPacks -ContentRoot $root)
    $one = (Get-Item (Join-Path $root 'Drivers/Dell/Latitude 5440/net.inf')).Length
    $all = [int64](Get-ChildItem (Join-Path $root 'Drivers/Dell') -Recurse -File | Measure-Object Length -Sum).Sum
    Assert-Equal "$(($nested | Where-Object Path -eq 'Dell').Size)|$(($nested | Where-Object Path -eq 'Dell\Latitude 5440').Size)" "$all|$one" 'driver packs: a pack inside another gets its own size, the outer one all of it'
    Set-Content (Join-Path $root 'config/driver-catalog.json') $savedCatalog

    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal ($c.Folders -contains 'Drivers') $true 'no pack choice: whole driver folder'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default' -DriverPacks 'Dell\Latitude 5440', 'Dell/_Generic', 'Lenovo\T14, Gen 4'
    Assert-Equal (@($c.Folders | Where-Object { $_ -like 'Drivers*' }) -join ';') 'Drivers\Dell\Latitude 5440;Drivers\Dell\_Generic' 'pack choice: only checked packs that exist'
    Assert-Equal ($c.Notes -join '' -like '*Driver packs on this stick: 2*') $true 'pack choice: note'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default' -DriverPacks @()
    Assert-Equal @($c.Folders | Where-Object { $_ -like 'Drivers*' }).Count 0 'no packs checked: no drivers copied'
    Assert-Equal ($c.Notes -join '' -like '*inbox drivers only*') $true 'no packs checked: note'
    Assert-Equal ($c.Folders -contains 'config') $true 'no packs checked: config still copied'
    # Drivers\_WinPE (drivers WinPE loads at start) always goes on the stick, whichever packs are checked.
    New-Item -ItemType Directory -Path (Join-Path $root 'Drivers/_WinPE/x64') -Force | Out-Null
    Set-Content (Join-Path $root 'Drivers/_WinPE/x64/iaStorVD.inf') 'inf'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default' -DriverPacks @()
    Assert-Equal (@($c.Folders | Where-Object { $_ -like 'Drivers*' }) -join ';') 'Drivers\_WinPE' 'no packs checked: WinPE drivers still copied'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal (@($c.Folders | Where-Object { $_ -like 'Drivers*' }) -join ';') 'Drivers' 'whole driver folder covers the WinPE drivers'
    Remove-Item (Join-Path $root 'Drivers/_WinPE') -Recurse -Force

    # Password files never go on the stick as plain text: config\secrets, and the share account's password file
    # when deploy-settings.json keeps it elsewhere (the old default, config\share.cred).
    Import-Module (Join-Path $repo 'src/MediaCopy.psm1') -Force
    $set = Join-Path $root 'config/deploy-settings.json'
    $s = if (Test-Path $set) { Get-Content -Raw $set | ConvertFrom-Json } else { [pscustomobject]@{ share = [pscustomobject]@{ path = ''; user = ''; passwordFile = '' } } }
    $s.share | Add-Member -NotePropertyName passwordFile -NotePropertyValue 'config\share.cred' -Force
    $s | ConvertTo-Json -Depth 6 | Set-Content $set
    Set-Content (Join-Path $root 'config/share.cred') 'SharePw'
    $c = Get-MediaContent -ContentRoot $root -AnswerFiles 'Default'
    Assert-Equal ($c.Exclude -join ';') 'config\secrets;config\share.cred' 'share password file outside config\secrets is left off the stick'
    $plan = Get-MediaCopyPlan -ContentRoot $root -Folders $c.Folders -Files $c.Files -Exclude $c.Exclude
    Assert-Equal (@($plan.Items | Where-Object { $_.Relative -like '*share.cred' }).Count) 0 'the copy plan has no share.cred'
    $s.share.passwordFile = 'config\secrets\share.txt'
    $s | ConvertTo-Json -Depth 6 | Set-Content $set
    Assert-Equal ((Get-MediaContent -ContentRoot $root -AnswerFiles 'Default').Exclude -join ';') 'config\secrets' 'share password file in config\secrets: one exclude'
    Remove-Item (Join-Path $root 'config/share.cred')

    # Unknown answer file, none checked, none at all.
    Assert-Equal ((Get-MediaContent -ContentRoot $root -AnswerFiles 'Nope').Problems[0]) "Template Nope is not in $root\Templates." 'unknown answer file'
    $choices = @(Get-MediaAnswerChoices -ContentRoot $root)
    Assert-Equal ($choices.Name -join ',') 'Default,Lab' 'Media tab lists every answer file'
    Assert-Equal ($choices[1].Label -like 'Lab  ->  Images\Lab.esd*') $true 'Media tab shows the image each one deploys'
    Remove-Item (Join-Path $answers '*.xml')
    Assert-Equal ((Get-MediaContent -ContentRoot $root).Problems[0] -like 'There are no templates*') $true 'no answer files at all'

    # Update the stick: what a stick holds (templates, driver packs as folders or one .wim each).
    $stick = Join-Path $root 'stick'
    New-Item -ItemType Directory -Path (Join-Path $stick 'Templates'), (Join-Path $stick 'Drivers/Dell/Latitude 5521'), (Join-Path $stick 'Drivers/HP') -Force | Out-Null
    Set-Content (Join-Path $stick 'Templates/Staff.xml') '<deployment/>'
    Set-Content (Join-Path $stick 'Templates/Lab.xml') '<deployment/>'
    Set-Content (Join-Path $stick 'Drivers/HP/EliteBook 840 G9.wim') 'x'
    $on = Get-StickContentChoice -StickRoot $stick
    Assert-Equal ($on.AnswerFiles -join ',') 'Lab,Staff' 'old stick: its answer files'
    Assert-Equal ($on.DriverPacks -join ';') 'Dell\Latitude 5521;HP\EliteBook 840 G9' 'old stick: its driver packs, folder or .wim'
    Assert-Equal "$((Get-StickContentChoice -StickRoot (Join-Path $root 'nothing')).AnswerFiles.Count)" '0' 'a stick without the folders: empty lists'
    Assert-Equal "$($on.OldTemplateFolder)" 'False' 'a stick with Templates: not the old folder'
    # A stick built before 2026-12-13 keeps its templates in AnswerFiles, which nothing reads any more: the console
    # says so instead of "Choose at least one template" (2026-12-25 review, item 3).
    $oldStick = Join-Path $root 'oldstick'
    New-Item -ItemType Directory -Path (Join-Path $oldStick 'AnswerFiles') -Force | Out-Null
    Set-Content (Join-Path $oldStick 'AnswerFiles/Staff.xml') '<deployment/>'
    $old = Get-StickContentChoice -StickRoot $oldStick
    Assert-Equal "$($old.AnswerFiles.Count)|$($old.OldTemplateFolder)" '0|True' 'a stick with only AnswerFiles: no templates, old folder flagged'

    # A stick with WINPE and DEPLOY partitions was built by this tool: Build media updates it in place.
    Assert-Equal (Test-ToolStickLabels @('WINPE', 'DEPLOY')) $true 'WINPE + DEPLOY: built by this tool'
    Assert-Equal (Test-ToolStickLabels @('deploy', 'WinPE')) $true 'labels in any case'
    Assert-Equal (Test-ToolStickLabels @('KINGSTON')) $false 'any other stick is erased'
    Assert-Equal (Test-ToolStickLabels @()) $false 'no partitions: erased'

    # A WinPE-only stick: network-stick.json and no Images folder.
    $light = Join-Path $root 'light'
    New-Item -ItemType Directory -Path $light -Force | Out-Null
    Assert-Equal (Test-NetworkStick -StickRoot $light) $false 'no marker: not a WinPE-only stick'
    Set-Content (Join-Path $light 'network-stick.json') '{"share":"\\\\IMAGER\\Imager"}'
    Assert-Equal (Test-NetworkStick -StickRoot $light) $true 'marker and no Images: WinPE only'
    New-Item -ItemType Directory -Path (Join-Path $light 'Images') -Force | Out-Null
    Assert-Equal (Test-NetworkStick -StickRoot $light) $false 'an Images folder wins: the stick has its content'

    # What stops a WinPE-only stick, before the stick is erased.
    $set = { param($path, $user, $enc) [pscustomobject]@{ share = [pscustomobject]@{ path = $path; user = $user; encryptedPassword = $enc } } }
    $p = @(Get-NetworkStickProblems -Settings (& $set '' '' '') -ShareAnswerFiles @('Staff'))
    Assert-Equal ($p.Count -eq 1 -and $p[0] -like 'No network share*') $true 'no share: one line, set it on Deploy Settings'
    $p = @(Get-NetworkStickProblems -Settings (& $set 'Z:\Deploy' '' '') -ShareAnswerFiles @('Staff'))
    Assert-Equal ($p[0] -like '*is not a \\SERVER\Share path*') $true 'a drive letter is not a share'
    $p = @(Get-NetworkStickProblems -Settings (& $set '\\IMAGER\Imager' 'DOM\svc' '') -ShareAnswerFiles @('Staff'))
    Assert-Equal ($p[0] -like '*DOM\svc has no saved password*') $true 'share account without its password'
    $p = @(Get-NetworkStickProblems -Settings (& $set '\\IMAGER\Imager' 'DOM\svc' 'aes256:12345678:AAAA') -ShareAnswerFiles @())
    Assert-Equal ($p[0] -like '\\IMAGER\Imager has no template*') $true 'a share without answer files has nothing to deploy'
    $p = @(Get-NetworkStickProblems -Settings (& $set '\\IMAGER\Imager' 'DOM\svc' 'aes256:12345678:AAAA') -ShareAnswerFiles @() -ShareUnreachable)
    Assert-Equal $p.Count 0 'a share this PC cannot read does not stop the build'
    $p = @(Get-NetworkStickProblems -Settings (& $set '\\IMAGER\Imager' '' '') -ShareAnswerFiles @('Staff', 'Lab'))
    Assert-Equal $p.Count 0 'share with answer files: ready'

    $bad = & $set '\\IMAGER\Imager' 'DOM\svc' 'invalid'
    Assert-Equal (@(Get-NetworkStickProblems -Settings $bad -ShareAnswerFiles @('Staff'))[0] -like '*invalid*') $true 'malformed saved password blocks the build'

    # Template passwords the stick can't decrypt: WinPE would ask for them at every deploy, so the build stops
    # before erasing (2026-12-17: a WinPE-only stick asked for both passwords on an HP).
    $tpl = Join-Path $root 'pwcheck'; New-Item -ItemType Directory -Path $tpl -Force | Out-Null
    Copy-Item (Join-Path $repo 'config/templates/Default.xml') (Join-Path $tpl 'Lab.xml')
    $a = Read-AnswerFile -Path (Join-Path $tpl 'Lab.xml') -SkipValidation
    $a.EnableAdministrator = $true
    $a.Membership = 'Domain'; $a.JoinUser = 'CORP\svc-join'; $a.Domain = 'corp.example.com'
    $a.JoinPasswordEncrypted = ''; $a.AdminPasswordEncrypted = ''
    Export-AnswerFile -Answer $a -Path (Join-Path $tpl 'Lab.xml')
    $p = @(Get-TemplatePasswordProblems -ContentRoot $root -Folder $tpl)
    Assert-Equal $p.Count 2 'passwords not saved in the template: both listed'
    Assert-Equal ($p[0] -like 'Template Lab: the Local Administrator password is not saved*') $true 'not saved: names the template and the password'
    $key = Get-AnswerKey -ContentRoot $root -Create
    $other = New-AnswerKey
    $a | Add-Member -NotePropertyName AdminPasswordEncrypted -NotePropertyValue (Protect-AnswerPassword -Password 'Adm' -Key $key) -Force
    $a | Add-Member -NotePropertyName JoinPasswordEncrypted -NotePropertyValue (Protect-AnswerPassword -Password 'Join' -Key $other) -Force
    Export-AnswerFile -Answer $a -Path (Join-Path $tpl 'Lab.xml')
    $p = @(Get-TemplatePasswordProblems -ContentRoot $root -Folder $tpl)
    Assert-Equal $p.Count 1 'one password saved with this key, one with another'
    Assert-Equal ($p[0] -like "Template Lab: the Join account password*saved with another key ($(Get-AnswerKeyId $other)*") $true 'another key: named'
    # The share's own key goes into boot.wim too: its templates saved with it are fine.
    $share = Join-Path $root 'sharekey'; New-Item -ItemType Directory -Path (Join-Path $share 'config/secrets') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $share 'config/secrets/answer-key.txt'), $other)
    Assert-Equal @(Get-TemplatePasswordProblems -ContentRoot $root -Folder $tpl -SharePath $share).Count 0 'saved with the share key: the stick carries it, no problem'
    $a | Add-Member -NotePropertyName JoinPasswordEncrypted -NotePropertyValue (Protect-AnswerPassword -Password 'Join' -Key $key) -Force
    Export-AnswerFile -Answer $a -Path (Join-Path $tpl 'Lab.xml')
    Assert-Equal @(Get-TemplatePasswordProblems -ContentRoot $root -Folder $tpl).Count 0 'every password saved with this key: ready'
    Assert-Equal @(Get-TemplatePasswordProblems -ContentRoot $root -Folder (Join-Path $root 'nowhere')).Count 0 'no template folder (share not readable): nothing'
    # What the stick build does with them: the stick's own templates stop it, share templates only warn.
    $two = @('Template A: the Join account password is not saved.', 'Template B: the Local Administrator password is not saved.')
    Assert-Throws { Assert-TemplatePasswords -Problems $two } '*Template A*Template B*' 'stick templates: the build stops and names every problem'
    $warned = @(Assert-TemplatePasswords -Problems $two -FromShare 3>&1)
    Assert-Equal $warned.Count 2 'share templates: one warning each, the build goes on'
    Assert-Equal ("$($warned[0])" -like 'Template A*Then deploy again; no rebuild needed.') $true 'share templates: the warning says what to do'
    Assert-Equal @(Assert-TemplatePasswords -Problems @() 3>&1).Count 0 'no problems: nothing said'
    Assert-Equal @(Assert-TemplatePasswords -Problems @('', $null) 3>&1).Count 0 'empty lines are not problems'
}
finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }

# The build stops on missing or cut-short boot files.
$pe = Join-Path ([IO.Path]::GetTempPath()) "bootfiles-$([guid]::NewGuid().ToString('N'))"
try {
    $mediaDir = [IO.Path]::Combine($pe, 'media')
    [void][IO.Directory]::CreateDirectory([IO.Path]::Combine($mediaDir, 'EFI', 'Boot'))
    # A PE fixture with a single raw section at 512..1023. The last byte identifies its source.
    function Write-TestBootFile($Path, [byte]$Tag) {
        $bytes = New-Object byte[] 1024
        $bytes[0] = 0x4d; $bytes[1] = 0x5a; $bytes[60] = 128
        $bytes[128] = 0x50; $bytes[129] = 0x45; $bytes[134] = 1; $bytes[148] = 240
        $bytes[409] = 2; $bytes[413] = 2; $bytes[1023] = $Tag
        [IO.File]::WriteAllBytes($Path, $bytes)
    }
    $boot = [IO.Path]::Combine($mediaDir, 'EFI', 'Boot', 'bootx64.efi')
    $manager = [IO.Path]::Combine($mediaDir, 'bootmgr.efi')
    Write-TestBootFile $boot 1
    [IO.File]::WriteAllBytes($manager, @())
    Assert-Throws { Test-MediaBootFiles -MediaDir $mediaDir } '*incomplete*' 'an empty boot manager is refused'
    Write-TestBootFile $manager 2
    Test-MediaBootFiles -MediaDir $mediaDir
    Assert-Equal ([IO.File]::ReadAllBytes($manager)[-1]) 2 'complete boot files pass and stay as they are'
}
finally { Remove-Item -LiteralPath $pe -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All media content checks passed'
