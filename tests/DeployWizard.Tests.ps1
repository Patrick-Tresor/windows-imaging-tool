# Plain-PowerShell tests for the WinPE deploy wizard's logic (the WinForms window itself needs Windows).
# Run: pwsh -File tests/DeployWizard.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployWizard.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployCommon.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Disks.
$disk = [pscustomobject]@{ Number = 0; FriendlyName = 'NVMe SSD '; Size = 512GB; BusType = 'NVMe' }
Assert-Equal (Format-DiskChoice $disk) '0: NVMe SSD (512 GB, NVMe)' 'disk line shows number, name, size and bus'

# Target disk: a Dell Latitude 5521 booted from a 64 GB stick that WinPE numbered disk 0. The Windows 11 check
# measured the stick (58 GB) and the answer file's default disk 0 would have been the one erased.
$stick = [pscustomobject]@{ Number = 0; FriendlyName = 'SanDisk Ultra'; Size = 58GB; BusType = 'USB' }
$ssd   = [pscustomobject]@{ Number = 1; FriendlyName = 'PM9A1 NVMe Samsung 512GB'; Size = 477GB; BusType = 'NVMe' }
$sata  = [pscustomobject]@{ Number = 2; FriendlyName = 'ST1000LM'; Size = 931GB; BusType = 'SATA' }
$card  = [pscustomobject]@{ Number = 3; FriendlyName = 'SD Card Reader'; Size = 0; BusType = 'SD' }
Assert-Equal ((Select-TargetDisks -Disks $stick, $ssd, $sata, $card) | ForEach-Object Number) '1 2' 'USB sticks and empty card readers are never targets'
Assert-Equal ((Select-TargetDisks -Disks $ssd, $sata -Exclude 2) | ForEach-Object Number) '1' 'the disk holding the content is never a target'
foreach ($bus in 'iSCSI','Fibre Channel','Unknown','File Backed Virtual','') {
    $network = $ssd.PSObject.Copy(); $network.BusType = $bus
    Assert-Equal ($null -eq (Resolve-TargetDisk -Disks @($network)).Disk) $true "unverified storage excluded: $bus"
}
foreach ($bus in 'RAID','SCSI','Virtual','SAS') {
    $local = $ssd.PSObject.Copy(); $local.BusType = $bus
    Assert-Equal (Resolve-TargetDisk -Disks @($local)).Disk.Number 1 "supported target: $bus"
}
$t = Resolve-TargetDisk -Disks $stick, $ssd
Assert-Equal "$($t.Disk.Number) $($t.Reason)" '1 the first internal disk' 'no disk asked: the first internal disk, never the USB stick at disk 0'
Assert-Equal (Resolve-TargetDisk -Disks $stick, $sata, $ssd).Disk.Number 1 'NVMe is picked before SATA'
Assert-Equal (Resolve-TargetDisk -Disks $stick, $ssd, $sata -Requested 2).Disk.Number 2 'an internal disk the operator picked is kept'
$t = Resolve-TargetDisk -Disks $stick, $ssd -Requested 0
Assert-Equal "$($null -eq $t.Disk)|$($t.Short)" 'True|Disk 0 was picked, but disk 0 is a USB disk (0: SanDisk Ultra (58 GB, USB)). Nothing was erased: pick the disk again.' 'a picked USB disk is refused, the reason names it, no other disk takes its place'
$t = Resolve-TargetDisk -Disks $ssd -Requested 5
Assert-Equal "$($null -eq $t.Disk)|$($t.Short)" 'True|Disk 5 was picked, but there is no disk 5. Nothing was erased: pick the disk again.' 'a picked disk that is gone is never replaced by another one'
# A Thunderbolt/USB4 NVMe drive says NVMe like the SSD inside: Windows reports it as external media.
$tb = [pscustomobject]@{ Number = 0; FriendlyName = 'Samsung T9 NVMe'; Size = 1TB; BusType = 'NVMe' }
$t = Resolve-TargetDisk -Disks $tb, $sata -External 0
Assert-Equal "$($t.Disk.Number)|$($t.Reason)" '2|the first internal disk' 'an external NVMe drive is not picked over the internal SATA disk'
$t = Resolve-TargetDisk -Disks $tb -External 0
Assert-Equal $t.RequiresChoice $true 'external NVMe alone requires explicit selection'
Assert-Equal ((Get-ExternalDiskNumbers -Drives { @([pscustomobject]@{ Index = 0; MediaType = 'External hard disk media' }, [pscustomobject]@{ Index = 1; MediaType = 'Fixed hard disk media' }, [pscustomobject]@{ Index = 3; MediaType = 'Removable Media' }) }) -join ',') '0,3' 'external and removable media types are found'
Assert-Equal (@(Get-ExternalDiskNumbers -Drives { throw 'no WMI' }).Count) 0 'no WMI: nothing is treated as external'
$none = Resolve-TargetDisk -Disks $stick
Assert-Equal "$($null -eq $none.Disk)" 'True' 'no internal disk gives no target'
Assert-Equal "$($none.Reason -like '*no internal disk*WinPE sees: 0: SanDisk Ultra (58 GB, USB).*Intel RST/VMD*')" 'True' 'no internal disk says what WinPE sees and points at RST/VMD'
Assert-Equal ($none.Short.Length -le 110) $true 'no internal disk: the wizard line is short (details go to the log)'

$filtered = @{ DiskBox = @{ Items = [Collections.ArrayList]::new() }; DiskText = @{}; DiskLabel = @{}; EraseDisks = @{} }
& (Get-Module DeployWizard) { param($w,$a,$b) Set-WizardDiskChoices -Wiz $w -Disks @($a,$b) -External @(0) } $filtered $tb $sata
Assert-Equal ($filtered.EraseTargets.Number -join ',') '2' 'bulk erase excludes an external NVMe even when the bus is allowed'
# A storage driver loaded while planning can change an empty disk page into a label or a picker.
$wiz = @{ DiskBox = @{ Items = [Collections.ArrayList]::new() }; DiskText = @{}; DiskLabel = @{}; EraseDisks = @{} }
$refresh = { param($w, $target) Set-WizardDiskChoices -Wiz $w -Disks $target.Choices -Requested $target.Disk.Number }
& (Get-Module DeployWizard) $refresh $wiz $none
Assert-Equal $wiz.DiskBox.Items.Count 0 'no stale disk when WinPE sees only the stick'
$one = Resolve-TargetDisk -Disks $stick, $ssd, $sata -Exclude 2
& (Get-Module DeployWizard) $refresh $wiz $one
Assert-Equal "$($wiz.Disks.Count)|$($wiz.Disks[0].Number)|$($wiz.OneDisk)" '1|1|True' 'a driver reveals a sole target, still excluding the content disk'
Assert-Equal "$($wiz.DiskBox.Visible)|$($wiz.DiskText.Visible)" 'False|True' 'one disk is shown as a label'
Assert-Equal $wiz.DiskText.Text (Format-DiskChoice $ssd) 'the label names the newly detected disk'
$multiple = Resolve-TargetDisk -Disks $stick, $sata, $ssd -Requested 2
& (Get-Module DeployWizard) $refresh $wiz $multiple
Assert-Equal "$($wiz.DiskBox.Items.Count)|$($wiz.DiskBox.Visible)|$($wiz.DiskText.Visible)" '2|True|False' 'replanning replaces the disk list and shows the picker'
Assert-Equal $wiz.DiskBox.SelectedIndex 1 'the requested target is selected even when another disk is first'
Assert-Equal $wiz.DiskBox.Items[$wiz.DiskBox.SelectedIndex] (Format-DiskChoice $sata) 'the picker and disk objects have the same order'
Assert-Equal $wiz.EraseDisks.Text ($wiz.DiskBox.Items -join [Environment]::NewLine) 'the maintenance confirmation names the same disks'

# Disks with no ID or serial and the same model, bus and size can't be told apart (2026-12-13 list, item 4).
$raidA = [pscustomobject]@{ Number = 1; FriendlyName = 'Intel Raid 0 Volume'; Model = ''; BusType = 'RAID'; Size = 512GB; UniqueId = ''; SerialNumber = '' }
$raidB = [pscustomobject]@{ Number = 2; FriendlyName = 'Intel Raid 0 Volume'; Model = ''; BusType = 'RAID'; Size = 512GB; UniqueId = ''; SerialNumber = '' }
$raidC = [pscustomobject]@{ Number = 3; FriendlyName = 'Intel Raid 0 Volume'; Model = ''; BusType = 'RAID'; Size = 256GB; UniqueId = ''; SerialNumber = '' }
Assert-Equal (@(Get-DiskLookalikes -Disk $raidA -Disks $raidA, $raidB, $raidC, $stick).Number -join ',') '2' 'look-alikes: same model, bus and size, no ID or serial'
$dupA = $raidA.PSObject.Copy(); $dupB = $raidB.PSObject.Copy()
$dupA.UniqueId = '0000'; $dupB.UniqueId = '0000'
Assert-Equal (Test-DiskHasId $dupA) $false 'placeholder ID gives no assurance'
$dupB.FriendlyName = 'different'
Assert-Equal (Get-DiskChangeReason $dupA $dupB) 'identity' 'model change invalidates placeholder ID'
$dupA.UniqueId = 'reused'; $dupB.UniqueId = 'reused'
Assert-Equal @(Get-DiskLookalikes $dupA @($dupA,$dupB)).Count 1 'duplicate IDs require selection'
Assert-Equal (Get-DiskChangeReason $dupA $dupB) 'identity' 'a stable ID alone does not excuse a model change'
$raidSerial = $raidA.PSObject.Copy(); $raidSerial.SerialNumber = 'S123'
Assert-Equal @(Get-DiskLookalikes -Disk $raidSerial -Disks $raidSerial, $raidB).Count 0 'look-alikes: none for a disk with a serial number'
Assert-Equal (Get-DiskChangeReason -Expected $raidA -Current $raidA.PSObject.Copy()) $null 'same disk: same model, bus and size with no ID'
$moved = $raidA.PSObject.Copy(); $moved.Size = 256GB
Assert-Equal (Get-DiskChangeReason -Expected $raidA -Current $moved) 'identity' 'same disk: another size is another disk'
$ssdNew = $ssd.PSObject.Copy(); $ssdNew | Add-Member -NotePropertyName UniqueId -NotePropertyValue 'other' -Force
$ssdOld = $ssd.PSObject.Copy(); $ssdOld | Add-Member -NotePropertyName UniqueId -NotePropertyValue 'first' -Force
Assert-Equal (Get-DiskChangeReason -Expected $ssdOld -Current $ssdNew) 'identity' 'same disk: another UniqueId is another disk'
Assert-Equal (Get-DiskChangeReason -Expected $ssdOld -Current $null) 'missing' 'same disk: a disk that is gone'
Assert-Equal (Get-SameLookingDisksWaitStep -Disks $raidB, $raidA) 'Waiting for the operator: disks 1 and 2 look the same, pick the disk at this PC' 'a reimage job waiting on look-alike disks says so in its status step'
Assert-Equal ((Format-SameLookingDisks -Disks $raidB, $raidA) -like 'Disks 1 and 2 look the same (Intel Raid 0 Volume, 512 GB, RAID)*pick*') $true 'the notice names the disks, model, size and bus'
$twins = [pscustomobject]@{ Disk = $raidA; Choices = @($raidA, $raidB) }
& (Get-Module DeployWizard) { param($w, $target) Set-WizardDiskChoices -Wiz $w -Disks $target.Choices -Requested $target.Disk.Number -NoDefault } $wiz $twins
Assert-Equal "$($wiz.DiskBox.Items.Count)|$($wiz.DiskBox.SelectedIndex)|$($wiz.DiskBox.Visible)" '2|-1|True' 'look-alike disks: none preselected, the operator must pick'
Assert-Equal ($wiz.DiskLabel.Text -like '*look the same*pick*') $true 'look-alike disks: the label asks to pick'
$wizSource = Get-ModuleSource (Join-Path $repo 'src/DeployWizard.psm1')
Assert-Equal ($wizSource -match 'Add-Member -NotePropertyName DiskPicked -NotePropertyValue \$true') $true 'the wizard marks the disk as picked by the operator'
Assert-Equal ($wizSource -match '-NoDefault:\$sameLooking') $true 'the wizard preselects no disk when the plan has look-alike disks'

# Applications: answer file's in its order and ticked, then the rest of the library sorted and unticked.
$choices = @(Get-AppChoices -Selected 'Office', 'Zoom' -Available 'Zoom', 'Adobe-Reader', 'Office', '7-Zip')
Assert-Equal (($choices | ForEach-Object { "$($_.Name)=$($_.Checked)" }) -join ',') 'Office=True,Zoom=True,7-Zip=False,Adobe-Reader=False' 'app choices keep order and tick the answer file''s'
Assert-Equal @(Get-AppChoices -Selected @() -Available @()).Count 0 'no applications gives no choices'

# Summary.
$answer = Read-AnswerFile -Path (Join-Path $repo 'config/templates/Default.xml')
$plan = [pscustomobject]@{ ImagePath = 'D:\Images\Win11-Enterprise.wim'; DriverPack = $null }
$lines = @(Get-DeploySummary -Answer $answer -Plan $plan -ComputerName 'LAB-01' -Disk $disk -Applications @())
Assert-Equal $lines.Count 7 'summary has seven lines'
Assert-Equal $lines[2] 'Drivers:      inbox only' 'summary says inbox drivers when no pack matches'
Assert-Equal $lines[5] 'Joins:        workgroup WORKGROUP' 'summary shows the workgroup'
Assert-Equal $lines[6] 'ERASE disk:   0: NVMe SSD (512 GB, NVMe)' 'summary names the disk to erase'

$domain = $answer.PSObject.Copy()
$domain.Membership = 'Domain'; $domain.OrganizationalUnit = 'OU=Labs,DC=corp,DC=example,DC=com'
$lines = @(Get-DeploySummary -Answer $domain -Plan $plan -ComputerName 'LAB-01' -Disk $disk -Applications 'Office', 'Zoom')
Assert-Equal $lines[3] 'Applications: Office, Zoom' 'summary lists the chosen applications'
Assert-Equal $lines[5] 'Joins:        domain corp.example.com (OU=Labs,DC=corp,DC=example,DC=com) as CORP\svc-join' 'summary shows the domain, OU and the account Windows signs in as'
$withDetails = [pscustomobject]@{ ImagePath = $plan.ImagePath; DriverPack = $null; Details = @('Firmware:     UEFI (GPT disk)') }
$lines = @(Get-DeploySummary -Answer $answer -Plan $withDetails -ComputerName 'LAB-01' -Disk $disk)
Assert-Equal "$($lines.Count)|$($lines[6])|$($lines[7])" '8|Firmware:     UEFI (GPT disk)|ERASE disk:   0: NVMe SSD (512 GB, NVMe)' 'plan details go just before the ERASE line'

# Confirm must validate the current selection, including after Back and a change of disk.
$ready = [pscustomobject]@{ ImagePath = $plan.ImagePath; DriverPack = $null; ImageBytes = 20GB; RamBytes = 8GB }
$choice = [pscustomobject]@{ Number = 3; FriendlyName = 'SSD'; Size = 24GB; BusType = 'SATA' }
Assert-Throws { Get-DeploySummary -Answer $answer -Plan $ready -ComputerName 'LAB-01' -Disk $choice } '*Nothing was erased*' 'summary rejects a selected disk too small for the image'
$choice.Size = 32GB
$lines = @(Get-DeploySummary -Answer $answer -Plan $ready -ComputerName 'LAB-01' -Disk $choice)
Assert-Equal (@($lines -like 'Warning:*less than 20 GB*').Count) 1 'summary warns about limited space on the selected disk'
$lines = @(Get-DeploySummary -Answer $answer -Plan $ready -ComputerName 'LAB-01' -Disk $disk)
Assert-Equal (@($lines -like 'Warning:*').Count) 0 'summary drops the warning after selecting a larger disk'
Assert-Equal (@($lines -like 'Hardware:*512 GB*20 GB*26 GB*RAM*').Count) 1 'summary shows disk, applied image, minimum and RAM'
$ready.ImageBytes = 0; $ready.RamBytes = 0
$lines = @(Get-DeploySummary -Answer $answer -Plan $ready -ComputerName 'LAB-01' -Disk $disk)
Assert-Equal (@($lines -like 'Hardware:*capacity not checked*RAM unknown*').Count) 1 'unknown measurements stay visible'

# WinPE drivers: only the x64 ones from a pack with x86 and x64 folders (Dell's WinPE pack), all of a flat folder.
$pe = Join-Path ([IO.Path]::GetTempPath()) ("winpe-drivers-" + [guid]::NewGuid())
try {
    foreach ($f in 'winpe/x64/storage/iaStorVD.inf', 'winpe/x64/network/e1d.inf', 'winpe/x86/storage/iaStorVD.inf') {
        $path = Join-Path $pe $f
        New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
        Set-Content $path 'inf'
    }
    Assert-Equal ((Get-WinPEDriverInfs -Folder $pe | ForEach-Object Name) -join ',') 'e1d.inf,iaStorVD.inf' 'winpe drivers: x64 only when the pack has x86 too'
    Assert-Equal @(Get-WinPEDriverInfs -Folder (Join-Path $pe 'winpe/x86')).Count 1 'winpe drivers: a flat folder gives all its drivers'
    Assert-Equal @(Get-WinPEDriverInfs -Folder (Join-Path $pe 'missing')).Count 0 'winpe drivers: missing folder gives none'
}
finally { Remove-Item $pe -Recurse -Force -ErrorAction SilentlyContinue }

# Driver injection: /ForceUnsigned is a bare switch (":No" made DISM fail with error 87 on the Latitude 5521).
$a = @(Get-AddDriverArgs -ImageRoot 'W:\' -DriverPath 'E:\Drivers\Dell\Latitude 5521')
Assert-Equal ($a -join '|') '/Image:W:\|/Add-Driver|/Driver:E:\Drivers\Dell\Latitude 5521|/Recurse' 'add-driver: no /ForceUnsigned argument, path with a space is one argument'
Assert-Equal (@($a | Where-Object { $_ -match '^/ForceUnsigned:' }).Count) 0 'add-driver: never /ForceUnsigned:value'
Assert-Equal (@(Get-AddDriverArgs -ImageRoot 'W:\' -DriverPath 'E:\Drivers\Dell\Latitude 5521\')[2]) '/Driver:E:\Drivers\Dell\Latitude 5521' 'add-driver: trailing backslash removed'
Assert-Equal (@(Get-AddDriverArgs -ImageRoot 'W:\' -DriverPath 'E:\' -ForceUnsigned) -join '|') '/Image:W:\|/Add-Driver|/Driver:E:\|/Recurse|/ForceUnsigned' 'add-driver: drive root keeps its backslash; -ForceUnsigned is bare'

# No DISM call anywhere passes a value to a flag-only switch.
foreach ($f in Get-ChildItem (Join-Path $repo 'src') -Recurse -Include *.ps1, *.psm1 -File) {
    $bad = @(Select-String -Path $f.FullName -Pattern "'/(ForceUnsigned|Recurse|CheckIntegrity|Verify|Commit|Discard|ResetBase):" -SimpleMatch:$false)
    Assert-Equal $bad.Count 0 "$($f.Name): no value on a flag-only DISM switch"
}

# Progress while drivers go into boot.wim: number, folder and name, elapsed time.

# The log line saying which WinPE drivers the boot image has (config\winpe-drivers.json from the build).
$report = [pscustomobject]@{ built = '2026-11-02 10:40'; vmd = $true; problem = $null
    sources = @([pscustomobject]@{ name = 'Dell WinPE 11 driver pack A11'; added = 87; failed = @('bad.inf') }) }
Assert-Equal (Format-WinPEDriverReport $report) 'WinPE drivers in this boot image (built 2026-11-02 10:40): Dell WinPE 11 driver pack A11: 87 added, 1 failed. Intel RST/VMD storage driver: yes.' 'winpe report: pack added with VMD'
$report = [pscustomobject]@{ built = '2026-11-02 10:40'; vmd = $false; problem = 'Dell WinPE driver pack not added: no internet.'; sources = @() }
Assert-Equal (Format-WinPEDriverReport $report) 'No extra WinPE drivers in this boot image (built 2026-11-02 10:40). Dell WinPE driver pack not added: no internet. Intel RST/VMD storage driver: NO, so an SSD behind VMD stays hidden.' 'winpe report: download failed'

Assert-Equal ((Get-DeployWizardStepIndexes) -join ',') '0,2,4,5,6' 'WinPE: default route hides passwords and app customization'
Assert-Equal ((Get-DeployWizardStepIndexes -NeedsPasswords) -join ',') '0,1,2,4,5,6' 'WinPE: passwords are shown when needed'
Assert-Equal ((Get-DeployWizardStepIndexes -CustomizeApps) -join ',') '0,2,3,4,5,6' 'WinPE: app choices only appear after Customize'
Assert-Equal ((Get-DeployWizardStepIndexes -TemplateOnly) -join ',') '0,5,6' 'WinPE: picking a template is the only question'
# Several templates: the operator picks one and the deploy starts, no name, disk, applications or Confirm pages (Patrick, 2026-12-17).
# A WinPE-only stick deploys like any stick; only a network boot with no request from the console waits in the wizard.
$deployOnly = Get-DeployImageCode
Assert-Equal ($deployOnly -match 'Show-DeployWizard [^\r\n]*-TemplateOnly') $true 'several templates: Deploy-Image asks only for the template'
Assert-Equal ($deployOnly -match '\$confirmed = if \(\$pickedTemplate\) \{ \$true \}') $true 'a template picked by hand starts without a countdown'
Assert-Equal ($deployOnly -match '-not \$NoPrompt -and -not \(Get-NetworkStickRoot\)') $true 'a WinPE-only stick does not force the wizard'
Assert-Equal ($deployOnly -match '-not \$networkBoot -and -not \$needsPasswords') $false 'a network deploy no longer always opens the wizard'
Assert-Equal ($deployOnly -match '\$answer\.Mode -ne ''Interactive'' -and -not \$mustConfirm') $true 'an Interactive template opens the wizard, an Unattended one starts by itself'
Assert-Equal ((Get-Content -Raw (Join-Path $repo 'src/Console/AnswerEditor.xaml')) -match '(?s)RbUnattended.*RbInteractive') $true 'the template editor lists Unattended first'
# Sidebar text fits its labels even when the font renders wider than Segoe UI (WinPE cut off "Deploy Win").
if ($env:OS -eq 'Windows_NT') {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $form = New-Object Windows.Forms.Form
    try {
        $labels = New-DeploySidebar -Form $form
        Set-DeploySidebarStep -Labels $labels -Current 4
        $heading = $form.Controls[0].Controls[0]
        foreach ($l in @($heading) + @($labels)) {
            $width = [Windows.Forms.TextRenderer]::MeasureText($l.Text, $l.Font).Width
            Assert-Equal ($width -le $l.Width) $true "sidebar: '$($l.Text)' fits ($width of $($l.Width) px)"
        }
        $wide = New-Object Windows.Forms.Label -Property @{ Width = 120; Text = 'Install Windows on this PC'; Font = New-Object Drawing.Font('Arial', 14) }
        Set-FittingFont -Label $wide
        Assert-Equal ($wide.Font.Size -lt 14) $true 'Set-FittingFont shrinks text that is too wide'
    }
    finally { $form.Dispose() }
} else { Write-Host 'SKIP WinForms sidebar (not Windows)' }

# Every script and module still parses (the wizard is only exercised on Windows).
foreach ($f in Get-ChildItem (Join-Path $repo 'src') -Recurse -Include *.ps1, *.psm1 -File) {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    Assert-Equal (@($errors).Count) 0 "$($f.Name) parses"
}

# Errors are shown as they are.
Assert-Equal (Get-WizardErrorText -Exception (New-Object System.Exception 'Pick the disk to install Windows on.')) 'Pick the disk to install Windows on.' 'other errors are shown as they are'
# No Windows 11 hardware check: any PC gets Windows (Patrick, 2026-11-22).
$wizSrc = Get-ModuleSource (Join-Path $repo 'src/DeployWizard.psm1')
$deploySrc = Get-DeployImageCode
Assert-Equal ($wizSrc -match 'Win11|Install Windows 11 anyway') $false 'the wizard has no Windows 11 Install anyway box'
Assert-Equal ($deploySrc -match 'Win11Readiness|Invoke-Windows11Check|IgnoreWindows11Check') $false 'Deploy-Image does not check Windows 11 requirements'
Assert-Equal (Test-Path (Join-Path $repo 'src/Win11Readiness.psm1')) $false 'the Windows 11 readiness module is gone'


# A template just picked on the template page (-TemplateOnly) is not asked again: the full wizard opens past it.
if ([Environment]::OSVersion.Platform -ne 'Win32NT') {
    Write-Host 'SKIP wizard window: WinForms runs on Windows' -ForegroundColor Yellow
} else {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $module = Get-Module DeployWizard
    $shown = @{}
    # A timer started before ShowDialog can tick before the Shown handler calls GoNext.
    # Observe the transition without advancing the wizard ourselves.
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $timer = New-Object Windows.Forms.Timer -Property @{ Interval = 100 }
    $timer.Add_Tick({
        $shown.Page = & $module { $script:wiz.Page }
        $shown.Template = & $module { "$($script:wiz.Answer.Name)" }
        $shown.Error = & $module { "$($script:wiz.Error.Text)" }
        if ($shown.Page -eq 0 -and -not $shown.Error -and $deadline.Elapsed.TotalSeconds -lt 10) { return }
        $timer.Stop()
        foreach ($f in @([Windows.Forms.Application]::OpenForms)) { $f.Close() }
    })
    $timer.Start()
    $pc = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Serial = 'GWHZLG3'; Sku = '0A67' }
    $one = [pscustomobject]@{ Number = 0; FriendlyName = 'NVMe SSD'; Size = 512GB; BusType = 'NVMe' }
    $read = { param($Name) [pscustomobject]@{ Name = $Name; ImageFile = 'W.wim'; ImageIndex = 1; NamingMode = 'Prompt'; Prefix = ''; Membership = 'Workgroup'
        Domain = ''; Workgroup = 'WORKGROUP'; OrganizationalUnit = ''; DiskNumber = 0; Applications = @(); Tasks = @(); Shutdown = $false; Reboot = $true } }
    $prep = { param($Answer) [pscustomobject]@{ ImagePath = 'E:\Images\W.wim'; DriverPack = ''; AvailableApps = @(); DefaultName = 'PC1'; TargetDisks = @($one); ExternalDisks = @(); TargetDisk = $one } }
    [void](Show-DeployWizard -Hardware $pc -AnswerFiles @('A', 'B') -Default 'B' -Disks @($one) -ReadAnswer $read -PreparePlan $prep -TemplatePicked)
    $timer.Dispose()
    Assert-Equal "$($shown.Template)|$($shown.Page -gt 0)" 'B|True' "picked template: the wizard opens past the template page (page $($shown.Page) $($shown.Error))"
}

Complete-Tests 'All tests passed'
