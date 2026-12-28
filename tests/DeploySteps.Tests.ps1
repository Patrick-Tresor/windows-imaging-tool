# Plain-PowerShell tests for the WinPE deploy's steps (src/Deploy-Image.<part>.ps1), each dot-sourced on its own with
# stand-ins for WinPE, the disks and the native tools: what each step does when something goes wrong (a password
# nobody gave, a refused join account, no internal disk, a disk too small, a share that is down, a DISM or bcdboot
# error, a failing task) and that nothing is erased when a check fails. The whole run is in DeployEndToEnd.Tests.ps1.
# Run: pwsh -File tests/DeploySteps.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$src = Join-Path $repo 'src'
foreach ($m in 'ImageVersions', 'JsonFile', 'SecretVault', 'AnswerFile', 'DeployCommon', 'DeployStatus', 'DeployWizard', 'LibraryPack', 'TaskPack', 'Requirements') {
    Import-Module (Join-Path $src "$m.psm1") -Force -DisableNameChecking
}
foreach ($part in 'Secrets', 'Plan', 'Status', 'Apply', 'Stage') { . (Join-Path $src "Deploy-Image.$part.ps1") }

# Stand-ins: the log and the dashboard only record what they were given.
$script:log = [Collections.Generic.List[string]]::new()
$script:statusCalls = [Collections.Generic.List[hashtable]]::new()
function Write-DeployLog([string]$Message, [string]$Level = 'INFO') { $script:log.Add("[$Level] $Message") }
function Set-DeployStatus { param([string]$Step, $Percent, [string]$Warning, [string]$State, [string]$Message, [string]$Phase, [hashtable]$Fields, [switch]$LocalOnly)
    $script:statusCalls.Add(@{ Step = $Step; Percent = $Percent; Warning = $Warning; State = $State; Message = $Message; Fields = $Fields; LocalOnly = [bool]$LocalOnly }) }
function Reset-Records { $script:log.Clear(); $script:statusCalls.Clear() }
# The image files here are placeholders: Test-ImageFile has its own tests (ImageFileCheck.Tests.ps1).
$script:imageCheck = [pscustomobject]@{ Ok = $true; Problem = ''; Checked = 'stand-in' }
function Test-ImageFile { param([string]$Path, [int]$Index) $script:imageCheck }
function Get-LoggedAt([string]$Level) { @($script:log | Where-Object { $_.StartsWith("[$Level]") }) }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('DeploySteps-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
if (-not $env:SystemRoot) { $env:SystemRoot = $tmp }   # WinPE's X:\Windows; Linux has none
try {
    # --- WinPE's own tools (Deploy-Image.Plan.ps1, src/Requirements.psm1) ---------------------------------------------
    Reset-Records
    Assert-Throws { Assert-WinPETools } '*This WinPE is missing*Nothing was erased*' 'tools: a boot image without a needed tool stops before anything is erased'
    function Test-ToolRequirements { @(Get-ToolRequirements -Where WinPE | Where-Object Name -eq 'bcdboot.exe') }
    Reset-Records
    Assert-Throws { Assert-WinPETools } 'This WinPE is missing bcdboot.exe. Nothing was erased: rebuild the stick or boot image from the console.' 'tools: the short line names what is missing'
    Assert-Equal (@(Get-LoggedAt 'ERROR') -join '') '[ERROR] This WinPE has no bcdboot.exe (WinPE), needed to write the boot files of the new Windows.' 'tools: the log says what it is for'
    function Test-ToolRequirements { @() }
    Reset-Records
    Assert-WinPETools
    Assert-Equal $script:log.Count 0 'tools: nothing missing, nothing logged'

    # --- Passwords (Deploy-Image.Secrets.ps1) -----------------------------------------------------------------------
    $answer = [pscustomobject]@{ Name = 'Staff'; Membership = 'Domain'; Domain = 'corp.local'; JoinUser = 'svc-join'; JoinDomain = ''
        JoinPasswordFile = 'config\secrets\join.txt'; EnableAdministrator = $true; AdminPasswordFile = 'config\secrets\admin.txt'
        Passwords = @{ 'config\secrets\admin.txt' = 'FromAnswer' } }
    Assert-Equal (Get-DeploySecret -RelativePath 'config\secrets\Admin.txt' -Answer $answer -Label 'admin') 'FromAnswer' 'secret: the answer file''s decrypted password is used (key case does not matter)'
    Assert-Throws { Get-DeploySecret -RelativePath 'config\secrets\join.txt' -Answer $answer -Label 'join password' } '*is not on this media*' 'secret: a password nobody gave stops the deploy before the erase'
    Assert-Throws { Get-DeploySecret -RelativePath '' -Answer $answer -Label 'join password' } '*No password file is set*' 'secret: an answer file with no password file named says so'

    $script:CanAskSecrets = $false
    Assert-Equal @(Get-MissingDeploySecrets -Answer $answer).Count 0 'secret: nobody at the PC (reimage job, -NoPrompt): the wizard asks for nothing'
    $script:CanAskSecrets = $true
    Assert-Equal (@(Get-MissingDeploySecrets -Answer $answer | ForEach-Object Key) -join ',') 'config\secrets\join.txt' 'secret: the wizard asks only for the missing join password'
    Reset-Records
    $secrets = @(Get-AnswerSecrets -Answer $answer)
    Save-TypedSecrets -Values @{ 'config\secrets\join.txt' = 'Pw-7f3K'; 'config\secrets\admin.txt' = '' } -Secrets $secrets
    Assert-Equal (Get-DeploySecret -RelativePath 'config\secrets\join.txt' -Answer $answer -Label 'join') 'Pw-7f3K' 'secret: a typed password is used'
    Assert-Equal ($script:TypedSecrets.ContainsKey('config\secrets\admin.txt')) $false 'secret: an empty box is not saved as a password'
    Assert-Equal (($script:log -join "`n") -match 'Pw-7f3K') $false 'secret: the log never has the password itself'
    Clear-TypedSecret 'config\secrets\join.txt'
    Assert-Equal (Test-DeploySecretKnown -RelativePath 'config\secrets\join.txt' -Answer $answer) $false 'secret: a refused password is forgotten'

    # --- Join account (Deploy-Image.Plan.ps1) -------------------------------------------------------------------------
    $script:TypedSecrets['config\secrets\join.txt'] = 'Wrong'
    function Test-JoinAccount { [pscustomobject]@{ Result = 'Refused'; Reason = 'wrong password'; Code = 1326; Cached = $false } }
    Reset-Records
    Assert-Throws { Assert-JoinAccount -Answer $answer } '*refused the join account*' 'join: a refused account stops the deploy before the erase'
    Assert-Equal (Test-DeploySecretKnown -RelativePath 'config\secrets\join.txt' -Answer $answer) $false 'join: the refused typed password is asked again'
    Assert-Equal @(Get-LoggedAt 'ERROR').Count 1 'join: the refusal is in the log'
    $script:TypedSecrets['config\secrets\join.txt'] = 'Right'
    function Test-JoinAccount { [pscustomobject]@{ Result = 'NotChecked'; Reason = 'no domain controller found'; Code = 1355; Cached = $false } }
    Reset-Records
    Assert-JoinAccount -Answer $answer
    Assert-Equal @(Get-LoggedAt 'WARN').Count 1 'join: a domain WinPE cannot reach only warns (Windows joins later)'

    # --- The plan: image, disk, hardware (Deploy-Image.Plan.ps1) ------------------------------------------------------
    $root = Join-Path $tmp 'Content'
    New-Item -ItemType Directory -Path (Join-Path $root 'Images') -Force | Out-Null
    $workgroup = [pscustomobject]@{ Name = 'Lab'; Membership = 'Workgroup'; ImageFile = 'Images\Missing.wim'; ImageIndex = 1; ImageVersion = $null; DiskNumber = -1
        DriverRoot = 'Drivers'; AppLocation = 'Applications'; WmiQuery = ''; NamingMode = 'Serial'; BitLocker = [pscustomobject]@{ Enabled = $false } }
    $hw = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Serial = 'ABC1234'; Sku = '0A20'; MachineType = $null; IsUefi = $true }
    Assert-Throws { Get-DeployPlan -Root $root -Answer $workgroup -Hardware $hw } '*Image not found*' 'plan: a missing image stops the deploy before the erase'

    Set-Content -Path (Join-Path $root 'Images\Lab.wim') -Value 'image'
    $workgroup.ImageFile = 'Images\Lab.wim'
    & {
        function Get-Partition { param($DriveLetter) throw 'unavailable' }
        Assert-Throws { Get-ContentDiskNumber 'C:\Images' -Verify } '*source disk*Nothing was erased*' 'apply: a local source must be identifiable'
        Assert-Equal @(Get-ContentDiskNumber '\\server\share' -Verify).Count 0 'apply: a network source has no local disk'
        function Get-Partition { param($DriveLetter) [pscustomobject]@{ DiskNumber = 0 } }
        Assert-Equal (Get-ContentDiskNumber 'C:\Images' -Verify) 0 'apply: disk zero is a valid source exclusion'
    }
    function Get-ContentDiskNumber { }
    & {
        $disk = [pscustomobject]@{ Number = 0; FriendlyName = 'SSD'; UniqueId = 'abc123'; BusType = 'NVMe'; Size = 256GB }
        function Get-Disk { $disk }
        function Get-ExternalDiskNumbers { 0 }
        function Get-ImageAppliedSize { 20GB }
        $testAnswer = [pscustomobject]@{ DiskNumber = 0; ImageIndex = 1 }
        $path = Join-Path $root 'Images\Lab.wim'
        $testPlan = [pscustomobject]@{ TargetDisk = $disk; ImagePath = $path; ImageKey = (Assert-ImageFile $path 1); ExternalDisks = @(0) }
        Assert-Throws { Assert-DeployTarget $testAnswer $testPlan $root } '*external media*Nothing was erased*' 'an external NVMe cannot receive Windows automatically'
        Assert-Throws { Assert-EraseTargets @($disk) $root } '*Nothing was erased*' 'bulk erase excludes an external NVMe'
        function Get-ExternalDiskNumbers { }
        Assert-Throws { Assert-DeployTarget $testAnswer $testPlan $root } '*external media*Nothing was erased*' 'losing WMI after confirmation cannot clear the external-disk warning'
        $testPlan.ExternalDisks = @()
        function Test-ImageFile { [pscustomobject]@{ Ok = $true; MissingIntegrity = $true } }
        $script:ImageChecks = @{}   # checked afresh (a changed file): the result is not in the wizard's cache
        # Images are checked at capture and update on the console PC; a missing integrity table no longer stops a deploy
        # or opens the wizard (Patrick, 2026-12-17).
        $msg = try { Assert-DeployTarget $testAnswer $testPlan $root; '' } catch { $_.Exception.Message }
        Assert-Equal ($msg -like '*integrity*') $false 'an image with no integrity table deploys without the wizard'
        $disk | Add-Member -NotePropertyName IsReadOnly -NotePropertyValue $true
        Assert-Throws { Assert-EraseTargets @($disk) $root } '*Nothing was erased*' 'bulk erase cannot clear read-only protection'
        $packs = Join-Path $root 'payload'
        $null = New-Item -ItemType Directory -Path (Join-Path $packs 'app'), (Join-Path $packs 'task') -Force
        [IO.File]::WriteAllBytes((Join-Path $packs 'app\installer.bin'), (New-Object byte[] 4097))
        [IO.File]::WriteAllBytes((Join-Path $packs 'task\script.bin'), (New-Object byte[] 20))
        $staged = @{ Apps = @(@{ name = 'app' }); Tasks = @(@{ Phase = 'FIRSTBOOT'; Folder = (Join-Path $packs 'task') }) }
        Assert-Equal (Get-DeployStagingBytes $staged $packs) 12288 'staged apps and tasks both reserve allocation units before erase'
    }
    # Only the boot stick is visible when the wizard opens. A storage driver reveals two disks and the image source.
    & {
        $probe = @{ Loaded = $false }
        function Import-WinPEDrivers { $probe.Loaded = $true; $true }
        function Get-ContentDiskNumber([string]$Path) { if ($probe.Loaded -and $Path -like '*.wim') { 3 } }
        function Get-Disk {
            [pscustomobject]@{ Number = 0; FriendlyName = 'Stick'; BusType = 'USB'; Size = 64GB }
            if ($probe.Loaded) {
                [pscustomobject]@{ Number = 1; FriendlyName = 'Data'; BusType = 'SATA'; Size = 512GB }
                [pscustomobject]@{ Number = 2; FriendlyName = 'SSD'; BusType = 'NVMe'; Size = 256GB }
                [pscustomobject]@{ Number = 3; FriendlyName = 'Image'; BusType = 'SATA'; Size = 128GB }
            }
        }
        function Get-CimInstance { [pscustomobject]@{ TotalPhysicalMemory = 8GB } }
        function Get-ImageAppliedSize { 20GB }
        function Resolve-DriverPack { [pscustomobject]@{ FullPath = $null } }
        function Get-AppPackNames { }
        function Get-PcSerial { 'ABC1234' }
        function Get-WmiNamingValue { }
        function Resolve-ComputerName { 'LAB-01' }
        $recovered = Get-DeployPlan -Root $root -Answer $workgroup.PSObject.Copy() -Hardware $hw -ChoosingDisk
        Assert-Equal ($recovered.TargetDisks.Number -join ',') '1,2' 'plan: after loading the driver the wizard gets all targets, excluding the image disk'
        Assert-Equal $recovered.TargetDisk.Number 2 'plan: the newly visible NVMe disk is the default'
    }
    # Two internal disks that look the same (no ID or serial): the plan names them, so the wizard makes the operator pick.
    & {
        function Get-Disk {
            [pscustomobject]@{ Number = 0; FriendlyName = 'Intel Raid 0 Volume'; Model = ''; BusType = 'RAID'; Size = 512GB; UniqueId = ''; SerialNumber = '' }
            [pscustomobject]@{ Number = 1; FriendlyName = 'Intel Raid 0 Volume'; Model = ''; BusType = 'RAID'; Size = 512GB; UniqueId = ''; SerialNumber = '' }
        }
        function Get-CimInstance { [pscustomobject]@{ TotalPhysicalMemory = 8GB } }
        function Get-ImageAppliedSize { 20GB }
        function Resolve-DriverPack { [pscustomobject]@{ FullPath = $null } }
        function Get-AppPackNames { }
        function Get-PcSerial { 'ABC1234' }
        function Get-WmiNamingValue { }
        function Resolve-ComputerName { 'LAB-01' }
        Reset-Records
        $twins = Get-DeployPlan -Root $root -Answer $workgroup.PSObject.Copy() -Hardware $hw -ChoosingDisk
        Assert-Equal (@($twins.SameLookingDisks).Number -join ',') '0,1' 'plan: disks that look the same are named in the plan'
        Assert-Equal @(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*Disks 0 and 1 look the same*' }).Count 1 'plan: and logged'
    }
    $script:PeDriversLoaded = $false
    $script:ImageSizes = @{}
    $script:DiskNotes = @{}
    $script:RamBytes = $null
    function Get-Disk { }
    function Get-DevicesWithoutDriver { 'PCI\VEN_8086&DEV_467F (RAID controller)' }
    $script:peDriverLoads = 0
    function Import-WinPEDrivers { $script:peDriverLoads++; $false }
    function Resolve-TargetDisk { [pscustomobject]@{ Disk = $null; Reason = 'No internal disk: only a USB disk was found.'; Short = 'No internal disk found.' } }
    Reset-Records
    Assert-Throws { Get-DeployPlan -Root $root -Answer $workgroup -Hardware $hw } 'No internal disk found.' 'plan: no internal disk stops with the short line for the wizard'
    Assert-Throws { Get-DeployPlan -Root $root -Answer $workgroup -Hardware $hw } 'No internal disk found.' 'plan: and again on the wizard''s next Next'
    Assert-Equal $script:peDriverLoads 1 'plan: the WinPE storage drivers are loaded once to look again'
    Assert-Equal "$(@(Get-LoggedAt 'ERROR').Count)|$(@(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*No driver in WinPE*' }).Count)" '1|1' 'plan: the reason and the device with no driver are logged once'

    $disk = [pscustomobject]@{ Number = 0; FriendlyName = 'NVMe'; Size = 64GB; BusType = 'NVMe' }
    function Resolve-TargetDisk { [pscustomobject]@{ Disk = $disk; Reason = 'first internal disk'; Short = '' } }
    function Format-DiskChoice { 'disk 0' }
    function Get-CimInstance { [pscustomobject]@{ TotalPhysicalMemory = 8GB } }
    function Get-ImageAppliedSize { [int64]80GB }
    Reset-Records
    Assert-Throws { Get-DeployPlan -Root $root -Answer $workgroup -Hardware $hw } '*Nothing was erased*' 'plan: a disk too small for the image stops before the erase'
    Assert-Equal (@(Get-LoggedAt 'ERROR') -join '') ('[ERROR] ' + (Get-DeployHardwareCheck -DiskBytes 64GB -ImageBytes 80GB -RamBytes 8GB).Stop) 'plan: the hardware check''s reason is logged'

    # --- What goes on the disk (Deploy-Image.Plan.ps1) ----------------------------------------------------------------
    $bad = $workgroup.PSObject.Copy()
    $bad | Add-Member -NotePropertyName Applications -NotePropertyValue @() -Force
    $bad | Add-Member -NotePropertyName TaskLocation -NotePropertyValue 'Tasks' -Force
    $bad | Add-Member -NotePropertyName EnableAdministrator -NotePropertyValue $false -Force
    $plan = [pscustomobject]@{ DriverMatch = [pscustomobject]@{ Status = 'None' }; DriverPack = $null; DriverRoot = Join-Path $root 'Drivers'; AppRoot = Join-Path $root 'Applications' }
    function Resolve-DeployTasks { @() }
    function New-UnattendXml { '<unattend/>' }
    function Test-UnattendXml { 'The product key is not 5x5.' }
    Reset-Records
    Assert-Throws { Get-DeployContent -Root $root -Answer $bad -DeployPlan $plan -Hardware $hw -ComputerName 'PC1' } '*Windows would reject these settings*Nothing was erased*' 'content: an unattend Windows would reject stops before the erase'
    Assert-Equal (@($script:statusCalls | Where-Object { $_.Warning -like 'No driver pack*' }).Count) 1 'content: no driver pack is a dashboard warning'
    function Test-UnattendXml { }
    $c = Get-DeployContent -Root $root -Answer $bad -DeployPlan $plan -Hardware $hw -ComputerName 'PC1'
    Assert-Equal "$($c.DriverPackName)|$($c.UnattendXml)" 'inbox only|<unattend/>' 'content: inbox drivers only, and the unattend that was checked'

    # --- The status share (Deploy-Image.Status.ps1) -------------------------------------------------------------------
    function wpeutil.exe { }
    function Resolve-StatusTarget { param([string]$ContentRoot, [string]$SharePath)
        if ($SharePath) { [pscustomobject]@{ Map = $SharePath; Local = 'R:\Status'; Unc = "$SharePath\Status" } }
        else { [pscustomobject]@{ Map = $null; Local = "$ContentRoot\Status"; Unc = $null } } }
    function Mount-NetworkShare { throw 'System error 53: the network path was not found' }
    $shareSettings = [pscustomobject]@{ share = [pscustomobject]@{ path = '\\imager\Deploy'; user = '' } }
    Reset-Records
    $t = Connect-StatusFolder -Root 'E:\' -Settings $shareSettings -SettingsPath 'X:\Deploy\config\deploy-settings.json'
    Assert-Equal "$($t.Local)|$($t.Unc)" 'E:\\Status|' 'status: a USB deploy keeps its status on the stick when the share is down'
    Assert-Equal @(Get-LoggedAt 'WARN').Count 1 'status: and says so in the log'
    $t = Connect-StatusFolder -Root 'Z:' -Settings $shareSettings -SettingsPath 'X:\Deploy\config\deploy-settings.json'
    Assert-Equal ($null -eq $t) $true 'status: a network deploy with the status share down reports nowhere, and goes on'

    # --- The end of a run (Deploy-Image.Status.ps1) -------------------------------------------------------------------
    Reset-Records
    $onStick = Complete-DeployRun -Status 'FAILED' -Failure 'Image not found: E:\Images\Lab.wim' -Root '' -Hardware $hw -Answer $workgroup -Plan $null -Job $null
    Assert-Equal "$($script:statusCalls[0].State)|$($script:statusCalls[0].Message)" 'Failed|Image not found: E:\Images\Lab.wim' 'end: a failure reaches the dashboard with its message'
    Assert-Equal $onStick $false 'end: a failed run waits for no stick'
    Reset-Records
    $jobAnswer = [pscustomobject]@{ Name = 'Lab'; Shutdown = $false; Reboot = $false }
    $null = Complete-DeployRun -Status 'OK' -Failure $null -Root '' -Hardware $hw -Answer $jobAnswer -Plan ([pscustomobject]@{}) -Job ([pscustomobject]@{ answerFile = 'Lab' })
    Assert-Equal $jobAnswer.Reboot $true 'end: a PC reimaged from the console restarts by itself'
    Assert-Equal (@($script:statusCalls | Where-Object { $_.State -eq 'Succeeded' -and $_.Percent -eq 100 }).Count -ge 1) $true 'end: with no first boot reporting the dashboard shows it done'

    & {
        $pack = Join-Path $tmp 'model pack'
        $sub = [IO.Directory]::CreateDirectory((Join-Path $pack 'storage'))
        [IO.File]::WriteAllText((Join-Path $sub.FullName 'disk.inf'), 'test')
        Assert-Equal (Test-DriverCacheSpace $pack 20GB) $true 'driver staging: enough room'
        Assert-Equal (Test-DriverCacheSpace $pack (10GB + 4096)) $false 'driver staging: nested files count toward reserve'
        function Invoke-NativeWithProgress {
            param($FilePath, $ArgumentList, [switch]$NoThrow, $OnProgress)
            if (-not $NoThrow -or $ArgumentList[0] -ne $pack -or '/MT:8' -notin $ArgumentList) { throw 'unexpected copy arguments' }
            return $copyCode
        }
        $copyCode = 1
        Copy-NetworkDriverPack $pack 'local'
        foreach ($copyCode in 0, 4, 8, 16) {
            Assert-Throws { Copy-NetworkDriverPack $pack 'local' } '*robocopy exit code*' 'driver staging: never inject an empty or partial copy'
        }

        & {
            function Test-NetworkDriverCache { $true }
            function New-DriverStagingFolder { 'mock-staging' }
            function Start-Process { throw 'cannot launch' }
            $removed = [Collections.Generic.List[string]]::new()
            function Remove-DriverCopy($Path) { $removed.Add($Path) }
            Start-DriverPackPrefetch ([pscustomobject]@{ DriverPack = $pack; DriverMatch = $null; ImageBytes = 1GB })
            Assert-Equal $removed[0] 'mock-staging' 'failed launch removes staging directory'
            $proc = [pscustomobject]@{ HasExited = $false }
            $proc | Add-Member ScriptMethod Kill { $this.HasExited = $true }
            $proc | Add-Member ScriptMethod WaitForExit { param($ms) if ($ms -eq 2000) { throw 'interrupted wait' }; $true }
            $script:DriverPrefetch = @{ Source = $pack; Destination = 'partial'; Process = $proc }
            Assert-Equal (Complete-DriverPackPrefetch $pack) $null 'interrupted copy never used'
            Assert-Equal "$($proc.HasExited)|$($removed[1])" 'True|partial' 'interrupted wait stops copy before cleanup'
            $proc = [pscustomobject]@{ HasExited = $false }
            $proc | Add-Member ScriptMethod Kill { }
            $proc | Add-Member ScriptMethod WaitForExit { $false }
            $script:DriverPrefetch = @{ Source = $pack; Destination = 'active'; Process = $proc }
            Assert-Throws { Stop-DriverPackPrefetch } '*did not stop*' 'a live copy blocks repartitioning'
            Assert-Equal $removed.Count 2 'no deletion while a copy is still writing'
        }
        # Copy during the apply (Patrick 2026-12-22): used once done with exit 1, else deleted and copied again.
        Assert-Equal (Get-DriverPrefetchArgs -Source 'Z:\Drivers\Dell\Latitude 5521\' -Destination 'W:\_D') ('"Z:\Drivers\Dell\Latitude 5521" "W:\_D" /E /MT:8 /XJ /R:1 /W:1 /NFL /NDL /NP /LOG:"' + [IO.Path]::Combine($env:TEMP, 'driver-copy.log') + '"') 'prefetch: paths quoted, no trailing backslash'
        $script:DriverPrefetch = @{ Source = $pack; Destination = 'W:\_ImagingDrivers_x'; Process = [pscustomobject]@{ HasExited = $true; ExitCode = 1 } }
        Assert-Equal (Complete-DriverPackPrefetch -Source $pack) 'W:\_ImagingDrivers_x' 'prefetch: a finished copy is used'
        Assert-Equal $script:DriverPrefetch $null 'prefetch: used once'
        $script:DriverPrefetch = @{ Source = 'other'; Destination = 'W:\_ImagingDrivers_x'; Process = [pscustomobject]@{ HasExited = $true; ExitCode = 1 } }
        Assert-Equal (Complete-DriverPackPrefetch -Source $pack) $null 'prefetch: a copy of another pack is not used'
        Reset-Records
        $script:DriverPrefetch = @{ Source = $pack; Destination = (Join-Path $tmp 'partial'); Process = [pscustomobject]@{ HasExited = $true; ExitCode = 8 } }
        Assert-Equal (Complete-DriverPackPrefetch -Source $pack) $null 'prefetch: a failed copy is not used'
        Assert-Equal @(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*robocopy exit code 8*' }).Count 1 'prefetch: and the log says why'
        $script:DriverPrefetch = $null
        Start-DriverPackPrefetch -DeployPlan ([pscustomobject]@{ DriverPack = 'E:\Drivers\Dell\Latitude 5521.wim'; DriverMatch = $null; ImageBytes = 1GB })
        Assert-Equal $script:DriverPrefetch $null 'prefetch: a stick .wim pack is unpacked after the apply, not copied'
        Start-DriverPackPrefetch -DeployPlan ([pscustomobject]@{ DriverPack = $pack; DriverMatch = [pscustomobject]@{ WinPEFallback = $true }; ImageBytes = 1GB })
        Assert-Equal $script:DriverPrefetch $null 'prefetch: WinPE fallback drivers are not copied'
    }

    # --- Writing the disk (Deploy-Image.Apply.ps1) --------------------------------------------------------------------
    $script:native = [Collections.Generic.List[string]]::new()
    function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
        if ('/Apply-Image' -in $ArgumentList -and $env:OS -eq 'Windows_NT') {
            Assert-Throws { [IO.File]::Open($applyPlan.ImagePath, 'Open', 'Write', 'ReadWrite').Dispose() } '*' 'apply: source is held read-only throughout DISM'
        }
        $script:native.Add("$FilePath $($ArgumentList -join ' ')"); if ($NoThrow) { return 2 }; throw 'dism.exe exited with code 2' }
    Reset-Records
    Add-DeployDrivers -DriverPack 'E:\Drivers\_WinPE\Dell-WinPE' -DriverMatch ([pscustomobject]@{ WinPEFallback = $true }) -DriverPackName '_WinPE\Dell-WinPE' -Hardware $hw
    Assert-Equal @(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*Not every WinPE driver*' }).Count 1 'drivers: a DISM error on the WinPE fallback drivers only warns (the disk is already erased)'
    Assert-Throws { Add-DeployDrivers -DriverPack 'E:\Drivers\Dell\Latitude 5521' -DriverMatch ([pscustomobject]@{ Status = 'Matched' }) -DriverPackName 'Dell\Latitude 5521' -Hardware $hw } '*exited with code 2*' 'drivers: a DISM error on the model''s own pack stops the deploy'
    $script:native.Clear()
    Add-DeployDrivers -DriverPack '' -DriverMatch $null -DriverPackName 'inbox only' -Hardware $hw
    Assert-Equal $script:native.Count 0 'drivers: no pack, no DISM'

    # A pack on the share is copied onto the new disk and trimmed to this PC's drivers; after a failed copy the drivers
    # come from the share's pack, which is never trimmed.
    Push-Location $tmp
    try { & {
        function Test-NetworkDriverCache { $true }
        function New-DriverStagingFolder { [IO.Directory]::CreateDirectory((Join-Path $tmp ('_ImagingDrivers_' + [guid]::NewGuid().ToString('N')))).FullName }
        function Get-PCDeviceIds { ,[Collections.Generic.HashSet[string]]::new() }
        function Remove-OtherHardwareInfs { param($Root, $DeviceIds) $script:trimmed.Add($Root); @{ Total = 2; Removed = 1 } }
        function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress) $script:native.Add("$FilePath $($ArgumentList -join ' ')") }
        $script:trimmed = [Collections.Generic.List[string]]::new()
        function Copy-NetworkDriverPack { param($Source, $Destination) throw 'Unexpected robocopy exit code 8' }
        $script:native.Clear(); Reset-Records
        Add-DeployDrivers -DriverPack '\\srv\Content\Drivers\Dell\Latitude 5521' -DriverMatch ([pscustomobject]@{ Status = 'Matched' }) -DriverPackName 'Dell\Latitude 5521' -Hardware $hw
        Assert-Equal $script:trimmed.Count 0 'drivers: a failed copy is not trimmed'
        Assert-Equal (@($script:native | Where-Object { $_ -like '*Add-Driver*' -and $_ -like '*\\srv\Content\Drivers\Dell\Latitude 5521*' }).Count) 1 'drivers: after a failed copy, added from the share''s pack'
        function Copy-NetworkDriverPack { param($Source, $Destination) }
        $script:native.Clear()
        Add-DeployDrivers -DriverPack '\\srv\Content\Drivers\Dell\Latitude 5521' -DriverMatch ([pscustomobject]@{ Status = 'Matched' }) -DriverPackName 'Dell\Latitude 5521' -Hardware $hw
        Assert-Equal "$($script:trimmed.Count)|$($script:trimmed[0] -like '*_ImagingDrivers_*')" '1|True' 'drivers: the copy on the new disk is trimmed'
        Assert-Equal (@($script:native | Where-Object { $_ -like '*Add-Driver*' -and $_ -like '*_ImagingDrivers_*' }).Count) 1 'drivers: added from the copy'

        # Any other maker with no pack: only the WinPE drivers for this PC's hardware, never the whole folder.
        $peMatch = [pscustomobject]@{ Status = 'Fallback'; WinPEFallback = $true; MatchingOnly = $true }
        function Copy-MatchingDrivers { param($Source, $Destination, $DeviceIds) $script:matchedFrom = $Source; 0 }
        $script:native.Clear(); $script:trimmed.Clear()
        Add-DeployDrivers -DriverPack 'E:\Drivers\_WinPE' -DriverMatch $peMatch -DriverPackName '_WinPE' -Hardware $hw
        Assert-Equal "$($script:matchedFrom)|$($script:native.Count)" 'E:\Drivers\_WinPE|0' 'drivers: no WinPE driver for this PC, no DISM'
        function Copy-MatchingDrivers { param($Source, $Destination, $DeviceIds) 1 }
        Add-DeployDrivers -DriverPack 'E:\Drivers\_WinPE' -DriverMatch $peMatch -DriverPackName '_WinPE' -Hardware $hw
        Assert-Equal "$(@($script:native | Where-Object { $_ -like '*Add-Driver*' -and $_ -like '*_ImagingDrivers_*' }).Count)|$($script:trimmed.Count)" '1|0' 'drivers: the matching WinPE drivers are added from their copy'
    } } finally { Pop-Location; $script:native.Clear() }

    # Windows Recovery: an image without winre.wim only warns, and nothing runs (2026-12-15 list, item 8).
    Reset-Records
    Set-DeployRecovery -DiskNumber 0
    Assert-Equal "$(@(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*No Windows Recovery*reagentc /disable*' }).Count)|$($script:native.Count)" '1|0' 'recovery: no winre.wim in the image is a warning, no diskpart'
    Assert-Equal (@($script:statusCalls | Where-Object { $_.Warning -eq 'No Windows Recovery in the image' }).Count) 1 'recovery: and a dashboard warning'

    function New-DiskpartScript { 'select disk 0' }
    function Invoke-Native { param([string]$FilePath, [string[]]$ArgumentList, [switch]$NoThrow) $script:native.Add("$FilePath $($ArgumentList -join ' ')") }
    $savedTemp = $env:TEMP; $env:TEMP = $tmp
    $target = [pscustomobject]@{ Number = 0; BusType = 'NVMe'; Size = 64GB; UniqueId = 'disk-a'; SerialNumber = 'same' }
    $applyPlan = [pscustomobject]@{ TargetDisk = $target; ImagePath = (Join-Path $tmp 'Lab.wim'); ImageBytes = 20GB; RamBytes = 8GB }
    $install = @{ Answer = [pscustomobject]@{ DiskNumber = 0; ImageIndex = 1 }; DeployPlan = $applyPlan; Root = $tmp }
    Set-Content -LiteralPath $applyPlan.ImagePath -Value 'mock image'
    $applyPlan | Add-Member NoteProperty ImageKey (Assert-ImageFile -Path $applyPlan.ImagePath -Index 1)
    $script:targetNow = $target.PSObject.Copy()
    $script:appliedNow = 20GB
    $script:disksNow = $null
    function Get-Disk { param($Number) if ($script:disksNow) { $script:disksNow } else { $script:targetNow } }
    function Get-ImageAppliedSize { $script:appliedNow }
    $script:targetNow.UniqueId = 'disk-b'
    Assert-Throws { Install-DeployImage @install } '*identity*Nothing was erased*' 'apply: a disk swapped at the same number is rejected'
    # No ID and no serial (some RAID/VMD volumes): the model name, bus and size decide.
    $blank = [pscustomobject]@{ Number = 0; BusType = 'RAID'; Size = 64GB; UniqueId = ''; SerialNumber = ''; FriendlyName = 'Intel Raid 0 Volume'; Model = '' }
    $blankInstall = @{ Answer = $install.Answer; DeployPlan = [pscustomobject]@{ TargetDisk = $blank; ImageKey = $applyPlan.ImageKey; ImagePath = $applyPlan.ImagePath; ImageBytes = 20GB; RamBytes = 8GB }; Root = $tmp }
    $script:targetNow = $blank.PSObject.Copy(); $script:targetNow.FriendlyName = 'Other Volume'
    Assert-Throws { Install-DeployImage @blankInstall } '*identity*Nothing was erased*' 'apply: no ID or serial and another model is rejected'
    $script:targetNow = $blank.PSObject.Copy(); $script:targetNow.FriendlyName = ''
    $blankInstall.DeployPlan.TargetDisk = $script:targetNow.PSObject.Copy()
    Assert-Throws { Install-DeployImage @blankInstall } '*identity*Nothing was erased*' 'apply: no ID, serial or model is rejected'
    $script:targetNow = $target.PSObject.Copy()
    $script:targetNow.BusType = 'USB'
    Assert-Throws { Install-DeployImage @install } '*internal target*' 'apply: the selected disk is now removable'
    $script:targetNow = $null
    Assert-Throws { Install-DeployImage @install } '*internal target*' 'apply: no fallback when a disk disappears'
    $script:targetNow = $target.PSObject.Copy()
    function Get-ContentDiskNumber { 0 }
    Assert-Throws { Install-DeployImage @install } '*internal target*' 'apply: content disk is never erased'
    function Get-ContentDiskNumber { }
    $script:appliedNow = 80GB
    Assert-Throws { Install-DeployImage @install } '*needs at least*Nothing was erased*' 'apply: capacity rechecked if image has grown'
    $script:appliedNow = 0
    Assert-Throws { Install-DeployImage @install } '*size can no longer be verified*' 'apply: stop if size metadata disappears'
    $script:appliedNow = 20GB
    $applyPlan.ImageBytes = 0
    $script:appliedNow = 0
    Assert-Throws { Install-DeployImage @install } '*size can no longer be verified*' 'apply: reject zero in both plan and final check'
    $script:appliedNow = 20GB
    $applyPlan.ImageBytes = 20GB
    $goodKey = $applyPlan.ImageKey
    $applyPlan.ImageKey = 'different file'
    Assert-Throws { Install-DeployImage @install } '*changed after confirmation*' 'apply: same applied size does not establish file identity'
    $applyPlan.ImageKey = $goodKey
    # A damaged or incomplete image file stops before diskpart (2026-12-13 list, item 9).
    $script:imageCheck = [pscustomobject]@{ Ok = $false; Problem = 'the image file is damaged: chunk 2 of 4 does not match its checksum'; Checked = '' }
    # The final check reuses the wizard's quick check for the same file (no full read, Patrick 2026-12-17); a file
    # checked afresh (changed since, so not in the cache) still stops before partitioning.
    $script:ImageChecks = @{}
    Reset-Records
    Assert-Throws { Install-DeployImage @install } "The image can't be used: the image file is damaged*Nothing was erased*" 'apply: a damaged image stops before the erase'
    Assert-Equal @(Get-LoggedAt 'ERROR' | Where-Object { $_ -like '*Image check*damaged*' }).Count 1 'apply: the image check is logged'
    $script:imageCheck = [pscustomobject]@{ Ok = $true; Problem = ''; Checked = 'stand-in' }
    $script:ImageChecks = @{}
    Assert-Equal $script:native.Count 0 'apply: no diskpart or DISM for any rejected target'
    & {
        function Start-Sleep { }
        function Update-HostStorageCache { $script:cacheRefreshes++ }
        function Get-DriveVolumePath { }
        # Right after DiskPart the Storage cache can miss the new letters; a refresh and a second ask must find them.
        $script:cacheRefreshes = 0
        $script:partitionAsks = @{}
        $script:volumeAsks = 0
        function Get-Volume { param($DriveLetter)
            $script:volumeAsks++
            if ($script:volumeAsks -eq 1) { return [pscustomobject]@{ FileSystem = 'RAW' } }
            [pscustomobject]@{ FileSystem = $(if ($DriveLetter -eq 'S') { 'FAT32' } else { 'NTFS' }) } }
        function Get-Partition {
            param($DriveLetter, $DiskNumber)
            if (-not $DriveLetter) { return }
            $script:partitionAsks[$DriveLetter] = 1 + [int]$script:partitionAsks[$DriveLetter]
            if ($script:partitionAsks[$DriveLetter] -lt 2) { throw 'No MSFT_Partition objects found' }
            if ($DriveLetter -eq 'S') { [pscustomobject]@{ DiskNumber=0; PartitionNumber=1; GptType='{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' } }
            else { [pscustomobject]@{ DiskNumber=0; PartitionNumber=3; GptType='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' } }
        }
        Assert-DeployLetters -DiskNumber 0 -AfterPartition
        Assert-Equal ($script:partitionAsks.S -ge 3) $true 'apply: retry when the partition appears before the filesystem'
        Assert-Equal ($script:cacheRefreshes -ge 2) $true 'apply: the Storage cache is refreshed after partitioning'
        # The Recovery partition under its free letter, same stale cache right after DiskPart (GWHZLG3, 2026-12-22:
        # "No MSFT_Partition objects found with property 'DriveLetter' equal to 'T'" on every deploy).
        $script:partitionAsks = @{}
        function Get-Volume { [pscustomobject]@{ FileSystem = 'NTFS' } }
        function Get-Partition {
            param($DriveLetter, $DiskNumber)
            if (-not $DriveLetter) { return }
            $script:partitionAsks[$DriveLetter] = 1 + [int]$script:partitionAsks[$DriveLetter]
            if ($script:partitionAsks[$DriveLetter] -lt 2) { throw "No MSFT_Partition objects found with property 'DriveLetter' equal to '$DriveLetter'" }
            [pscustomobject]@{ DiskNumber=0; PartitionNumber=4; GptType='{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' }
        }
        $re = @(Get-DeployLetterPartition -Letter 'T' -DiskNumber 0 -AfterPartition -Kind Recovery)
        Assert-Equal "$($re.Count)|$($re[0].PartitionNumber)" '1|4' 'recovery: the Recovery partition is found once the cache catches up'
        Assert-Equal (Test-DeployPartitionLayout $re[0] 'T' 'Recovery') $true 'recovery: partition 4, Recovery type, NTFS'
        Assert-Equal (Test-DeployPartitionLayout ([pscustomobject]@{ PartitionNumber=3; GptType='ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' }) 'T' 'Recovery') $false 'recovery: the Windows partition is not taken for it'
        $fn = [IO.File]::ReadAllText((Join-Path $src 'Deploy-Image.Apply.ps1'))
        Assert-Equal $fn.Contains('Get-DeployLetterPartition -Letter $letter -DiskNumber $DiskNumber -AfterPartition -Kind Recovery') $true 'recovery: Set-DeployRecovery asks again like S: and W:'
        function Get-Volume { param($DriveLetter) [pscustomobject]@{ FileSystem = $(if ($DriveLetter -eq 'S') { 'FAT32' } else { 'NTFS' }) } }
        # Found by disk when the letter query still misses it.
        function Get-Partition {
            param($DriveLetter, $DiskNumber)
            if ($DriveLetter) { throw 'No MSFT_Partition objects found' }
            [pscustomobject]@{ DiskNumber=0; PartitionNumber=1; DriveLetter='S'; GptType='{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' }
            [pscustomobject]@{ DiskNumber=0; PartitionNumber=3; DriveLetter='W'; GptType='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' }
        }
        Assert-DeployLetters -DiskNumber 0 -AfterPartition
        # WinPE lists the EFI partition with no letter although DiskPart gave it S: (HP, 2026-12-17): the volume behind
        # S: must be that partition.
        function Get-DriveVolumePath { param($Letter) if ($Letter -eq 'S') { '\\?\Volume{11111111-0000-0000-0000-000000000001}\' } }
        function Get-Partition {
            param($DriveLetter, $DiskNumber)
            if ($DriveLetter -eq 'S') { throw 'No MSFT_Partition objects found' }
            if ($DriveLetter -eq 'W') { return [pscustomobject]@{ DiskNumber=0; PartitionNumber=3; DriveLetter='W'; GptType='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' } }
            [pscustomobject]@{ DiskNumber=0; PartitionNumber=1; DriveLetter=[char]0; GptType='{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
                AccessPaths=@($script:efiPath) }
            [pscustomobject]@{ DiskNumber=0; PartitionNumber=3; DriveLetter='W'; GptType='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'; AccessPaths=@('W:\') }
        }
        $script:efiPath = '\\?\Volume{11111111-0000-0000-0000-000000000001}\'
        Assert-DeployLetters -DiskNumber 0 -AfterPartition
        $script:efiPath = '\\?\Volume{22222222-0000-0000-0000-000000000002}\'
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -AfterPartition } '*Cannot verify S:*' 'apply: S: on another volume than the EFI partition is refused'
        function Get-DriveVolumePath { }
        function Get-Partition { throw 'unknown' }
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -Drives @('S:\') } '*owner is unknown*Nothing was erased*' 'apply: refuse unidentifiable S before partitioning'
        function Get-Partition { [pscustomobject]@{ DiskNumber=1; PartitionNumber=1 } }
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -Drives @('W:\') } '*Drive W:*Nothing was erased*' 'apply: refuse another disk on W before partitioning'
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -AfterPartition } '*Cannot verify S:*' 'apply: never write to another disk'
        function Get-Partition { param($DriveLetter) [pscustomobject]@{ DiskNumber=0; PartitionNumber=$(if ($DriveLetter -eq 'S') {3} else {1}) } }
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -AfterPartition } '*Unexpected partition*' 'apply: refuse reversed EFI and Windows'
        function Get-Volume { [pscustomobject]@{ FileSystem='FAT32' } }
        function Get-Partition { [pscustomobject]@{ DiskNumber=0; PartitionNumber=1; GptType='ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' } }
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -AfterPartition } '*Unexpected partition*' 'apply: the EFI volume must have the EFI system partition type'
        function Get-Partition { [pscustomobject]@{ DiskNumber=0; PartitionNumber=1; GptType='c12a7328-f81f-11d2-ba4b-00a0c93ec93b' } }
        Assert-Throws { Assert-DeployLetters -DiskNumber 0 -AfterPartition } '*separate*' 'apply: separate EFI and OS partitions required'
    }
    $offline = Join-Path $tmp 'offline'
    Assert-Throws { Assert-AppliedWindows $offline } '*incomplete*' 'apply: missing installation cannot proceed'
    foreach ($path in 'System32/config/SYSTEM','System32/config/SOFTWARE','System32/ntoskrnl.exe','System32/winload.efi') {
        $part = Join-Path $offline $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($part))
        [IO.File]::WriteAllText($part,'placeholder')
    }
    Assert-AppliedWindows $offline
    [IO.File]::WriteAllText($part,'')
    Assert-Throws { Assert-AppliedWindows $offline } '*winload.efi*' 'apply: empty boot loader cannot proceed'
    function Assert-AppliedWindows { }
    function Update-HostStorageCache { }
    function Get-DriveVolumePath { }
    function Get-Volume { param($DriveLetter) [pscustomobject]@{ FileSystem=$(if ($DriveLetter -eq 'S') {'FAT32'} else {'NTFS'}) } }
    function Get-Partition { param($DriveLetter) [pscustomobject]@{ DiskNumber=0; PartitionNumber=$(if ($DriveLetter -eq 'S') {1} else {3})
        GptType=$(if ($DriveLetter -eq 'S') {'{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'} else {'{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'}) } }
    Assert-Throws { Install-DeployImage @install } '*exited with code 2*' 'apply: a DISM error stops the deploy'
    [IO.File]::Open($applyPlan.ImagePath, 'Open', 'ReadWrite', 'None').Dispose()
    function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
        $script:native.Add("$FilePath $($ArgumentList -join ' ')"); if ($NoThrow) { 0 } }
    Reset-Records; $script:native.Clear()
    Install-DeployImage @install
    Assert-Equal @($script:native | Where-Object { $_ -like 'diskpart.exe*' }).Count 1 'apply: the confirmed disk is partitioned once'
    Assert-Equal @($script:native | Where-Object { $_ -like 'dism.exe /Apply-Image*' -and $_ -notlike '*/CheckIntegrity*' -and $_ -notlike '*/Verify*' }).Count 1 'apply: the image is applied once, without /CheckIntegrity or /Verify (checked at capture)'
    # The share dropped at 91 % (X1 Yoga on a USB network adapter, 2026-12-21: DISM 53): reconnect, partition again,
    # apply again, instead of throwing the deploy away.
    & {
        function Test-NetworkPath { $true }
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(53, 0))
        function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
            $script:native.Add("$FilePath $($ArgumentList -join ' ')"); if ($NoThrow) { $script:dismCodes.Dequeue() } }
        $script:reconnects = 0
        Reset-Records; $script:native.Clear()
        Install-DeployImage @install -Reconnect { $script:reconnects++; $true }
        Assert-Equal "$($script:reconnects)|$(@($script:native | Where-Object { $_ -like 'diskpart.exe*' }).Count)|$(@($script:native | Where-Object { $_ -like 'dism.exe /Apply-Image*' }).Count)" '1|2|2' 'apply: a dropped share is reconnected, the disk partitioned and the image applied again'
        Assert-Equal @(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*network to the share dropped*DISM code 53*try 2 of 3*' }).Count 1 'apply: the drop is logged'
        # The driver copy started during a cut-off try is stopped before the disk is partitioned again (2026-12-23 list, item 1).
        $script:copyEvents = [Collections.Generic.List[string]]::new()
        function Start-DriverPackPrefetch { param($DeployPlan)
            $proc = [pscustomobject]@{ HasExited = $false; ExitCode = $null }
            $proc | Add-Member -MemberType ScriptMethod -Name Kill -Value { $script:copyEvents.Add('kill'); $this.HasExited = $true }
            $proc | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) $true }
            $script:copyEvents.Add('start')
            $script:DriverPrefetch = @{ Source = 'Z:\Drivers\x'; Destination = 'W:\_ImagingDrivers_t'; Process = $proc }
        }
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(53, 0))
        Reset-Records; $script:native.Clear()
        Install-DeployImage @install -Reconnect { $true }
        Assert-Equal ($script:copyEvents -join ',') 'start,kill,start' 'apply: the first try''s driver copy is stopped before the retry starts its own'
        Assert-Equal $script:DriverPrefetch.Destination 'W:\_ImagingDrivers_t' 'apply: the copy of the try that worked is kept for the driver step'
        $script:DriverPrefetch = $null
        Remove-Item Function:\Start-DriverPackPrefetch
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(53, 64, 53))
        Assert-Throws { Install-DeployImage @install -Reconnect { $true } } '*exited with code 53*dropped*3 times*' 'apply: three drops stop the deploy'
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(-2147024843))
        Assert-Throws { Install-DeployImage @install -Reconnect { $false } } '*did not come back*' 'apply: a share that does not come back stops the deploy (HRESULT form of 53)'
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(112))
        $script:reconnects = 0
        Assert-Throws { Install-DeployImage @install -Reconnect { $script:reconnects++; $true } } 'dism.exe exited with code 112' 'apply: a disk error is not retried'
        Assert-Equal $script:reconnects 0 'apply: no reconnect for a disk error'
        # A check that fails on a retry: the disk was already partitioned by the first try, so the message must not
        # say "Nothing was erased" (2026-12-25 review, item 2).
        $script:targetChecks = 0
        function Assert-DeployTarget { $script:targetChecks++; if ($script:targetChecks -gt 1) { throw 'The selected image changed after confirmation. Nothing was erased.' } }
        $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(53))
        $retryError = try { Install-DeployImage @install -Reconnect { $true }; '' } catch { $_.Exception.Message }
        Assert-Equal ($retryError -like '*image changed after confirmation*' -and $retryError -like '*already erased*' -and $retryError -notlike '*Nothing was erased*') $true 'apply: a check that fails on a retry says the disk was already erased'
        Remove-Item Function:\Assert-DeployTarget
    }
    Assert-Equal "$(Test-NetworkLossCode 53)|$(Test-NetworkLossCode 0x80070040)|$(Test-NetworkLossCode 2)|$(Test-NetworkLossCode $null)" 'True|True|False|False' 'apply: network loss codes'
    $script:dismCodes = [Collections.Generic.Queue[int]]::new([int[]]@(53))
    function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
        $script:native.Add("$FilePath $($ArgumentList -join ' ')"); if ($NoThrow) { $script:dismCodes.Dequeue() } }
    Assert-Throws { Install-DeployImage @install -Reconnect { throw 'must not reconnect' } } 'dism.exe exited with code 53' 'apply: an image on the stick is not retried'
    function Invoke-NativeWithProgress { param([string]$FilePath, [string[]]$ArgumentList, [scriptblock]$OnProgress, [switch]$NoThrow)
        $script:native.Add("$FilePath $($ArgumentList -join ' ')"); if ($NoThrow) { 0 } }
    $script:targetNow = $blank.PSObject.Copy()
    $blankInstall.DeployPlan.TargetDisk = $blank
    Reset-Records; $script:native.Clear()
    Install-DeployImage @blankInstall
    Assert-Equal "$(@($script:native | Where-Object { $_ -like 'diskpart.exe*' }).Count)|$(@(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*no ID or serial*Intel Raid 0 Volume*' }).Count)" '1|1' 'apply: no ID or serial but the same model, bus and size: deployed, with a warning'
    # Two disks with no ID or serial and the same model, bus and size (2026-12-13 list, item 4): never guessed.
    $twin = $blank.PSObject.Copy(); $twin.Number = 1
    $script:disksNow = @($blank.PSObject.Copy(), $twin)
    Reset-Records; $script:native.Clear()
    Assert-Throws { Install-DeployImage @blankInstall } 'Disks 0 and 1 look the same. Nothing was erased: pick the disk in the wizard.' 'apply: look-alike disks not picked by the operator stop before the erase'
    Assert-Equal $script:native.Count 0 'apply: no diskpart for look-alike disks'
    $picked = $install.Answer.PSObject.Copy(); $picked | Add-Member -NotePropertyName DiskPicked -NotePropertyValue $true -Force
    $pickedInstall = @{ Answer = $picked; DeployPlan = $blankInstall.DeployPlan; Root = $tmp }
    Reset-Records; $script:native.Clear()
    Install-DeployImage @pickedInstall
    Assert-Equal "$(@($script:native | Where-Object { $_ -like 'diskpart.exe*' }).Count)|$(@(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*picked by the operator among disks that look the same (1)*' }).Count)" '1|1' 'apply: a look-alike disk the operator picked is deployed, with a warning'
    $script:disksNow = $null

    # Erase this PC: the same final disk check before diskpart clean all (2026-12-13 list, item 5).
    $erased = [Collections.Generic.List[string]]::new()
    function Invoke-DiskErase { param([object[]]$Disks, [scriptblock]$OnProgress, [scriptblock]$BeforeErase) foreach ($d in $Disks) { & $BeforeErase $d; $erased.Add("$($d.Number)") }
        @($Disks | ForEach-Object { [pscustomobject]@{ Number = $_.Number; Model = ''; Serial = ''; SizeGB = 1; Bus = 'NVMe'; Started = (Get-Date); Finished = (Get-Date); Result = 'Erased' } }) }
    $eraseA = [pscustomobject]@{ Number = 0; FriendlyName = 'SSD A'; BusType = 'NVMe'; Size = 256GB; UniqueId = 'id-a'; SerialNumber = 'SA' }
    $eraseB = [pscustomobject]@{ Number = 1; FriendlyName = 'SSD B'; BusType = 'SATA'; Size = 512GB; UniqueId = 'id-b'; SerialNumber = 'SB' }
    $eraseHw = [pscustomobject]@{ Maker = 'Dell'; Model = 'Latitude 5521'; Serial = 'GWHZLG3' }
    $eraseRun = { Invoke-PcErase -Disks @($eraseA, $eraseB) -Hardware $eraseHw -Root $tmp -ToolVersionText 'test' }
    $swapped = $eraseB.PSObject.Copy(); $swapped.SerialNumber = 'OTHER'
    $script:disksNow = @($eraseA.PSObject.Copy(), $swapped)
    Reset-Records; $erased.Clear()
    Assert-Throws $eraseRun 'Disk 1 changed or its identity could not be verified. Nothing was erased.' 'erase: a disk swapped at the same number stops the erase'
    $script:disksNow = @($eraseA.PSObject.Copy(), $eraseB.PSObject.Copy())
    $script:disksNow[1].BusType = 'USB'
    Assert-Throws { Assert-EraseTargets -Disks @($eraseB) -Root $tmp -Recheck } '*no longer safe*' 'recheck refuses a USB replacement'
    Assert-Equal $erased.Count 0 'erase: no disk erased when one check fails'
    $script:disksNow = @($eraseA.PSObject.Copy())
    Assert-Throws $eraseRun 'Disk 1 is missing or no longer an internal disk that can be erased. Nothing was erased.' 'erase: a disk that is gone stops the erase'
    $usb = $eraseB.PSObject.Copy(); $usb.BusType = 'USB'
    $script:disksNow = @($eraseA.PSObject.Copy(), $usb)
    Assert-Throws $eraseRun '*no longer an internal disk*' 'erase: a disk that is now removable stops the erase'
    $script:disksNow = @($eraseA.PSObject.Copy(), $eraseB.PSObject.Copy())
    function Get-ContentDiskNumber { 1 }
    Assert-Throws $eraseRun '*Disk 1 is missing or no longer an internal disk*' 'erase: the disk holding the content is never erased'
    Assert-Throws { Assert-EraseTargets -Disks @($eraseB) -Root $tmp -Recheck } '*no longer safe*' 'recheck refuses a disk that now holds the content'
    function Get-ContentDiskNumber { }
    Assert-Equal $erased.Count 0 'erase: nothing erased by any refused erase'
    $newDisk = [pscustomobject]@{ Number = 2; FriendlyName = 'New'; BusType = 'SATA'; Size = 128GB; UniqueId = 'id-c'; SerialNumber = 'SC' }
    $script:disksNow = @($eraseA.PSObject.Copy(), $eraseB.PSObject.Copy(), $newDisk)
    Reset-Records
    & $eraseRun
    Assert-Equal ($erased -join ',') '0,1' 'erase: the confirmed disks are erased after the check'
    Assert-Equal @(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*Disk 2*not on the confirmed list*' }).Count 1 'erase: a disk that appeared after the confirmation is not erased, with a warning'
    $script:disksNow = $null

    Reset-Records
    function Get-LanguagePackPlan { [pscustomobject]@{ Missing = @('fr-CA'); Packs = @() } }
    Add-DeployLanguagePacks -Answer ([pscustomobject]@{ LanguagePacks = @('fr-CA') }) -Root 'E:\'
    Assert-Equal "$(@(Get-LoggedAt 'WARN').Count)|$(@($script:statusCalls | Where-Object { $_.Warning -like 'Language fr-CA not added*' }).Count)" '1|1' 'languages: a missing language pack warns, Windows still installs'

    $script:bootNext = [pscustomobject]@{ Ok = $false; Message = 'BootNext not set: no Windows Boot Manager entry' }
    function Invoke-Native { param([string]$FilePath, [string[]]$ArgumentList, [switch]$NoThrow) $script:native.Add($FilePath); if ($NoThrow) { -1073741511 } }
    function Set-WindowsBootNext { $script:bootNext }
    function Save-JsonFile { }
    function Protect-StagedItem { }
    Reset-Records; $script:native.Clear()
    Write-DeployBootFiles
    Assert-Equal ($script:native -join ',') ('W:\Windows\System32\bcdboot.exe,' + (Join-Path $env:SystemRoot 'System32\bcdboot.exe')) 'boot files: the image''s bcdboot too new for this WinPE falls back to WinPE''s own'
    Assert-Equal (@(Get-LoggedAt 'WARN') -join "`n") "[WARN] The image's bcdboot failed (exit -1073741511: this WinPE is too old for it, rebuild the boot image with the current ADK); trying WinPE's own bcdboot`n[WARN] BootNext not set: no Windows Boot Manager entry" 'boot files: both problems are warnings with the fix'

    # --- POSTIMAGE tasks (Deploy-Image.Stage.ps1) ---------------------------------------------------------------------
    function Invoke-TaskPack { [pscustomobject]@{ Status = 'Failed'; ExitCode = 1; Message = 'exit code 1' } }
    $soft = [pscustomobject]@{ Name = 'Wallpaper'; Phase = 'POSTIMAGE'; Definition = [pscustomobject]@{ stopOnFailure = $false }; Folder = $tmp; Arguments = '' }
    $hard = [pscustomobject]@{ Name = 'BiosPassword'; Phase = 'POSTIMAGE'; Definition = [pscustomobject]@{ stopOnFailure = $true }; Folder = $tmp; Arguments = '' }
    Reset-Records
    Invoke-Phase -Phase 'POSTIMAGE' -Tasks @($soft) -Root 'E:\'
    Assert-Equal (@($script:statusCalls | Where-Object { $_.Warning -eq 'Task Wallpaper failed' }).Count) 1 'tasks: a failing task warns on the dashboard'
    Assert-Throws { Invoke-Phase -Phase 'POSTIMAGE' -Tasks @($hard) -Root 'E:\' } '*Task BiosPassword failed: exit code 1*' 'tasks: a task set to stop on failure stops the deploy'
    function Invoke-TaskPack { throw 'task.json is not valid JSON' }
    Reset-Records
    Invoke-Phase -Phase 'POSTIMAGE' -Tasks @($soft) -Root 'E:\'
    Assert-Equal (@(Get-LoggedAt 'WARN' | Where-Object { $_ -like '*task Wallpaper Failed: task.json is not valid JSON*' }).Count) 1 'tasks: a task that cannot even start is a failure, not a crash'
}
finally {
    if ($null -ne $savedTemp) { $env:TEMP = $savedTemp }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# A reimage job on a PC with look-alike disks waits in the wizard with a plain status step, instead of failing
# (list after #289, item 3).
$mainScript = Get-Content -Raw (Join-Path $repo 'src/Deploy-Image.ps1')
Assert-Equal ($mainScript -match 'if \(\$job\) \{ \$waitStep = Get-SameLookingDisksWaitStep') $true 'job + look-alike disks: the wizard opens with the waiting step'
Assert-Equal ($mainScript -match 'Set-DeployStatus -Step \$waitStep') $true 'and that step goes to the Dashboard'
Complete-Tests 'All deploy step tests passed.'
