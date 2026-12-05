# Architecture

A hardware-independent imaging tool built on Microsoft's own tooling (Windows ADK,
WinPE, DISM, Sysprep) and driven by PowerShell. No third-party runtime.

## The four pieces

| Piece | Runs on | What it does |
|---|---|---|
| **Reference prep** (`src/Prepare-Reference.ps1`) | Inside the reference machine | Checks for a pending reboot, BitLocker and per-user Store apps (sysprep error 0x80073cf2), then runs sysprep and shuts down. |
| **Capture** (`src/Capture-VMImage.ps1`) | The admin PC, reading the shut-down reference VM's disk file | Captures the sysprepped Windows on the disk to `Images\<name>.wim`; an existing image of that name is replaced once the capture succeeds and kept in `Images\Previous\`. |
| **Sysprep at deploy** (`src/SysprepAtDeploy.psm1`, `src/Invoke-SysprepAtDeploy.ps1`) | WinPE, then the deployed PC's first start | Optional, for an image captured without sysprep (`Capture-VMImage.ps1 -SysprepAtDeploy`). After applying the image, WinPE sees it is not generalized and sets `HKLM\SYSTEM\Setup` SetupType 2 + CmdLine offline. At the first start that hook starts a SYSTEM task and waits for it, so no logon screen appears; the task runs `Prepare-Reference.ps1 -CheckOnly -RemoveUserApps` and `sysprep /generalize /oobe /quit /unattend` (when sysprep stops on a Store app installed for a user but not provisioned, hr 0x80073cf2, it removes that package for every user and runs sysprep again, the provisioned copy stays), and removes the task and its PreventDeviceEncryption value before sysprep. The deploy screen and the PC show nothing about sysprep; only a failure turns the hook off and is shown on the logon screen and logged to `C:\Windows\Temp\SysprepAtDeploy.log`. |
| **Image versions** (`src/ImageVersions.psm1`, `src/Invoke-ImageVersion.ps1`) | WinPE and the admin workstation | Keeps earlier images, rolls back, and resolves the version an answer file is pinned to. |
| **Reimage from Active Directory** (`src/ActiveDirectory.psm1`, `src/RemoteReimage.psm1`, `src/Start-RemoteReimage.ps1`) | Admin workstation, then WinPE | The console's Computers tab lists computer accounts over LDAP (ADSI, no RSAT). A reimage goes through each PC's agent only (a PC with no agent checking in is refused; **Install agent** puts one on over WinRM, the admin share or WMI): it writes `Reimage\<serial>.json` on the share and a signed agent job, and the agent copies `Boot\boot.wim` to `C:\_ImagingBoot` with a one-time RAM disk boot entry (`bcdedit /bootsequence`), suspends BitLocker for one restart and restarts. `Deploy-Image.ps1` takes the job by serial (UUID checked) right after mapping the share, moves it to `Reimage\Started`, and deploys its answer file with the kept name and OU, no wizard and no password prompts. |
| **Agent on imaged PCs** (`src/ImagingAgent.psm1`, `src/ImagingAgent.ps1`, `src/Install-RemoteAgent.ps1`) | Deployed PC (SYSTEM task), console | `Deploy-Image.ps1` stages the agent in `C:\ProgramData\ImagingTool\Agent` with `agent.json` (UNC status folder, the console's public key from boot.wim) and `FirstBoot.ps1` registers the task `ImagingTool\Agent`. It checks in to `Status\Agents\<serial>.json` every 5 minutes and polls `Status\Agents\Jobs\<serial>\job.json` every minute. Jobs are RSA-signed by the console (`config\secrets\agent-key.xml`) and bound to serial, UUID and the agent's per-install id; a reimage job carries boot.wim's SHA-256 and the agent runs `Invoke-LocalDiskBoot -Method Local`. `Start-RemoteReimage.ps1` sends reimage jobs through the agent only; a PC whose agent does not pick the job up within 10 minutes is left as it was. |
| **Driver library** (`config/driver-catalog.json` + `Drivers\`) | The share or USB | Maps a PC's identity (maker, model, SKU / Lenovo machine type) to a driver folder. |
| **Deploy** (`src/Deploy-Image.ps1`) | WinPE, booted on the target PC | Detects the model, partitions the disk, applies the WIM, injects the matching drivers offline, writes boot files and unattend. |
| **Media builder** (`src/New-DeploymentMedia.ps1`) | Admin workstation with the ADK | Builds the WinPE boot image with the tool baked in, then a bootable USB, or (`-Target Wim`) a `boot.wim` for the Computers tab's network boot plus `Deploy-WinPE.iso` of the same WinPE, both in `Boot\` with a `tool-version.json` the console compares with its own version. Checks the ADK first with `src/AdkCheck.psm1`: the ADK folder from the registry (`KitsRoot10`), Deployment Tools (`DandISetEnv.bat`, `oscdimg.exe`, `efisys_noprompt.bin`), the WinPE add-on (`copype.cmd`, `MakeWinPEMedia.cmd`, `winpe.wim`, each optional component it adds), and whether the ADK and add-on versions match. |
| **Image updates** (`src/Update-OfflineImage.ps1`) | Admin workstation | Adds .msu/.cab updates to every edition of a captured WIM offline (mount, add, clean up, commit, export), keeps the old version in `Images\Previous\`. |
| **Admin console** (`src/Console/`) | Admin workstation | WPF GUI over the content root: images, answer files, applications, driver library (import and matching rules), media builds, deploy settings, Active Directory computers to reimage, a live deployment dashboard with each deployment's result and history. |

## Admin console

`ImagingConsole.ps1` is a WPF window loaded from `MainWindow.xaml`; all file
work lives in `ConsoleData.psm1` so it is testable without a UI. The console
edits the content root directly, so a USB stick or the share is managed the
same way. Media builds run `New-DeploymentMedia.ps1` hidden in the background, with a
card in the Progress window, and with `-Force` (the console already confirmed the erase) and bake in the
content root's `deploy-settings.json`. `Deploy-Image.ps1` re-reads that file
from the content root at run time, so settings such as the default image take
effect without rebuilding media.

Row actions live in right-click menus built by `Add-RowMenu` (`RowProgress.ps1`): an item has a Header, a Click
script block (no closures: they would not see the console's functions), an optional When test that greys it out,
and Items for a submenu. `Add-ColumnChooser` gives a grid's column headers a menu of columns to show, saved as
`hiddenColumns.<grid>` in `console.json`. Results to read or copy (BitLocker key, LAPS, deploy history, a deploy
preview) open in `DetailsWindow.xaml` (`Show-DetailsWindow`), not a message box; a hint such as
"select a PC first" goes to the status bar.

## Deploy wizard

`DeployWizard.psm1` is the window the technician sees in WinPE. WinPE-NetFX
has no WPF, so it uses WinForms. Its pages are: answer file (with a preview and
any validation problems), computer name, OU and target disk, applications (the
answer file's ticked, the rest of the library unticked), and a summary with an
erase confirmation. It holds no deploy logic: `Deploy-Image.ps1` passes it two
script blocks, one that reads an answer file and one (`Get-DeployPlan`) that
maps the answer file's shares and finds the image, driver pack, application
library and suggested name (from the answer file's naming). So a
missing image is reported when the answer file is picked, before anything is
erased. There is no Windows 11 hardware check. The plan also carries extra
summary lines (BitLocker) that the wizard shows before the ERASE line. The choices come back as a copy of the
answer object with `DiskNumber`, `OrganizationalUnit` and `Applications`
replaced, and the deploy continues exactly as for a command-line run.
`-NoPrompt` and an `Unattended` countdown skip the window;
a key pressed during the countdown opens it.

Both the wizard and the progress window list the steps (answer file, computer
name, applications, confirm, install, finish) down a sidebar.

## Progress window

From the moment WinPE starts the deploy, `Deploy-Image.ps1` starts
`DeployProgressWindow.ps1` in its own process, so the window keeps redrawing
while DISM runs. It shows the hardware, the answer file, image, computer name
and driver pack, the current step with a progress bar and elapsed time, and the
end of `Deploy.log`. During an `Unattended` countdown it shows the seconds left
and a **Change settings** button that opens the wizard instead. At the end it
shows the result (installed, installed with warnings, failed with the error and
the step it failed in, or cancelled) with **Restart** and **Shut down**, plus
**View log** (Notepad) and **Command prompt** at any time. If the deploy script
dies without writing a result, the window says it stopped.

The window reads `X:\Windows\Temp\DeployProgress.json`, which `DeployStatus.psm1`
writes on every `Set-DeployStatus` (`Start-LocalProgress`), whether or not the
dashboard share is reachable; `Set-DeployStatus -LocalOnly` updates only that
file. `DeployProgress.psm1` turns a record into what the window shows
(`Get-ProgressView`), so that logic is tested without a screen.

## Capture wizard

The wizard captures a VM's disk file: it runs `Capture-VMImage.ps1 -DiskPath` on the
admin PC, and no media is built (the capture ISO that booted the VM into WinPE was
removed on 2026-11-22). A VHD or VHDX is mounted read-only; a VMDK, VDI,
qcow2 or raw disk is first converted to a temporary VHD with qemu-img or
VirtualBox (`Get-DiskConversionCommand`). A VMware disk with snapshots is read at
the newest delta (`Resolve-VmdkCurrentDisk` in `VMwareVM.psm1`). The VM, its
disk and its snapshots are not changed.

Before that, the wizard's Check the disk page runs the quick checks of
`Get-CaptureDiskChecklist` (`CaptureCheck.psm1`), then `Capture-VMImage.ps1 -CheckOnly
-ResultPath` in a hidden PowerShell. It mounts the disk read-only, reads the edition
from a copy of the SOFTWARE hive and the sysprep state, and writes a JSON result the
page reads twice a second (`Get-CaptureCheckView`). The temporary VHD it made is kept
with a `.source` note (names, sizes and times of the VM's disk files); the capture
gets it with `-ReuseConvertedDisk` and uses it only while that note still matches
(`Test-ConvertedDiskReusable`). The capture then reports its steps with `-ProgressFile`
to the console, which shows it on top of the Images list (RowProgress.ps1) with the time left for a
step with a percent (`Format-TimeLeft` in `BuildSteps.psm1`).

## Image versions

`ImageVersions.psm1` (used in WinPE and by the console) treats every folder
`Images\Previous\<name>_<stamp>\` that holds the image's file as a version. The
stamp (`yyyyMMdd-HHmm`, `-2` for a second one in the same minute) is the
version's name. A folder holds the image's parts with their original names, its
`<name>.updates.json` history when there is one, and `version.json` (reason,
note). Backups made by the offline updater have no `version.json` and are listed
as kept by an offline update.

- `Save-ImageVersion` copies the image to a new version, or with `-Move`
  empties the slot first (recapture, rollback). A failed move is put back. The
  update history is copied in both cases, so it stays with the image slot.
- `Restore-ImageVersion` moves the current image to a new version and then
  *links* the chosen one back (a hard link, or a copy where the volume can't), so
  answer files pinned to it keep a valid path and a rollback takes no extra space.
  Only image files are linked; the update history is copied, since it is rewritten
  in place. Nothing writes an image in place, so the two names can share data.
  If the link fails, the partial copy is removed and the old current image moved back.
- Retention: `Invoke-ImageVersionRetention` (in `ImageVersions.psm1`, so WinPE can
  use it too) keeps the newest N and deletes older versions that no answer file is
  pinned to, plus anything passed as `-Protect`. N is `versionsToKeep` in
  deploy-settings.json (one count for every image, set in the Versions window), else
  0 (keep all). It runs after a rollback, a capture (`Capture-VMImage.ps1`) and an
  offline update.
- `Test-ImageHardLinks` tells the rollback whether it can link; the console and
  `Invoke-ImageVersion.ps1` warn when it can't and the rollback will copy.
- `Capture-VMImage.ps1` captures into `Images\.capture-<name>\`, then archives
  the old image (when there is one) and moves the new one in, so a failed capture
  leaves the current image alone.
- `Deploy-Image.ps1` reads `<image><version>`; when it is set it deploys
  `Get-ImageVersionPath` (the file in the version folder) instead of the current image.
- Deleting and pruning (`Remove-ImageVersions`, `Get-ImageVersionsToDelete` in
  `ConsoleData.psm1`) refuse versions an answer file names.

## Offline image updates

`UpdateImage.ps1` (the console dialog) lists packages from `Updates\` with
`Get-UpdatePackageRows` and starts `Update-OfflineImage.ps1` through
`-EncodedCommand`, because `-File` can't pass the package list as an array. The
script works on a local copy in `%ProgramData%\ImagingConsole\Servicing` (DISM
mounts must be on a local NTFS volume). Per index: `DISM /Mount-Image`,
`/Add-Package` for each package in order (exit 0x800F081E, not applicable, is a
warning), `/Cleanup-Image /StartComponentCleanup` (always from the console; `/ResetBase` only with `-ResetBase` on the command line),
`/Unmount-Image /Commit`. Then every index is exported to a new WIM to reclaim the
space of superseded components, and only after the export is verified is the
original moved to `Images\Previous\` and replaced. Any failure before that
discards the mount and leaves the original alone. `Add-ImageServicingRecord`
appends the packages, results and resulting builds to `Images\<name>.updates.json`,
which the Images tab reads.

## Why the golden image is hardware-independent

Build the reference image in a **VM** (VMware Workstation, VirtualBox, Hyper-V...), not on real hardware, so it
contains no OEM drivers. Run `sysprep /generalize /oobe /shutdown` before
capture. All hardware specifics arrive at deploy time from the driver library.
One golden image serves every model; only the driver pack changes.

## Model detection

Read from WMI inside WinPE:

- `Win32_ComputerSystem.Manufacturer` and `.Model` (Dell, HP, most others)
- `Win32_ComputerSystemProduct.Version` (Lenovo friendly name, e.g. "ThinkPad T14 Gen 4")
- `Win32_ComputerSystem.Model` first 4 chars (Lenovo machine type, e.g. "21HD")
- `MS_SystemInformation.SystemSKU` (Dell SKU / HP product ID, more exact than the name)

Lenovo has no SKU here: its machine type is the ID (an old `LENOVO_MT_...` SystemSKU in
the catalog or a status record is read as the machine type, one row per model).

The catalog is matched most-specific first: SKU or machine type, then exact model, then a
wildcard model pattern, then a per-maker fallback (e.g. a generic
storage/network pack), then nothing (Windows inbox drivers only).

## Delivery modes

All three use the same WinPE image and the same `Deploy-Image.ps1`. Only the
**content root** differs, and the script finds it by itself:

1. **Offline USB**: the boot partition (FAT32) holds WinPE, a second NTFS
   partition labelled `DEPLOY` holds `AnswerFiles\`, the images those answer files name,
   `Drivers\`, `Applications\`, `Tools\` and `config\` (`src/MediaContent.psm1` decides what goes).
   Two partitions because UEFI needs FAT32 to boot and a WIM is usually over 4 GB.
   The stick is MBR with the FAT32 partition active and `bootsect /nt60 /mbr`
   boot code, so it also boots legacy BIOS machines (a capture VM, say); deploys
   still need UEFI.
2. **LAN share**: WinPE boots from a small USB or ISO, then maps
   `\\server\Deploy` using `config/deploy-settings.json`. The small USB is a WinPE-only stick
   (`New-DeploymentMedia -ContentFromShare`, Media tab **WinPE only**): its DEPLOY partition has
   `network-stick.json` and no `Images\` folder, so `Find-ContentRoot` skips it and maps the share.
3. **Content service (HTTP)**: when `deploy-settings.json` has `contentService.url`, `Find-ContentRoot` uses it
   when the share can't be reached: port 445 closed (`Test-SmbReachable`, 3 s) or `net use` failing (`src/ContentService.psm1`; the server side is `src/ContentService.ps1`, a SYSTEM task made by
   `Install-ContentService.ps1`). WinPE mirrors the content root's small files to `X:\HttpContent` (empty
   stand-ins for the rest) and uses that as its content root; `Get-ContentServiceItem` downloads what the deploy
   uses onto `W:\_ImagingContent` after partitioning. Requests are HMAC-signed with the answer file key. For
   networks that drop TCP 445 from PCs not in Windows yet.
4. **Wired network sign-in (802.1X)**: when `deploy-settings.json` has `network.signIn`, `Find-ContentRoot`
   first runs `Connect-WiredSignIn` (`src/NetworkSignIn.psm1`): `net start dot3svc`, `netsh lan add profile`
   (PEAP/MS-CHAP v2, no server validation) and `netsh lan set eapuserdata` with the share account on every wired
   adapter, then `ipconfig /renew` and waits for an address. The account file (clear-text password) is
   deleted right after `netsh` reads it.

Every medium boots both UEFI and legacy BIOS;
the deploy itself stops on a PC that started WinPE in legacy BIOS mode. The ISO carries both
`etfsboot.com` and `efisys.bin`, taken
from the ADK's `Deployment Tools\amd64\Oscdimg` folder (newer copype versions
no longer create `fwfiles`).

## Deploy sequence

1. Detect hardware and content root; take a reimage job for this PC's serial if
   the console left one (its answer file, name and OU win); else choose the
   answer file (the default, or a menu in interactive mode).
   The PC is named by the answer file's naming. A `-ComputerName` or
   `-AnswerFile` parameter wins over it.
2. Check everything before touching the disk: image, driver pack, applications,
   passwords, computer name (no Windows 11 hardware check: any PC gets Windows). The unattend is built here too and checked
   by `Test-UnattendXml` (each setting in a pass and component that takes it; computer name,
   product key and time zone values Setup accepts), so a setting Windows would reject at
   "Getting ready" stops the deploy before the erase. Show a summary, then either a countdown
   (unattended) or a YES prompt (interactive).
3. `diskpart` (script from `New-DiskpartScript`): wipe the disk and create the GPT layout (see below).
4. `DISM /Apply-Image` the WIM to `W:`.
5. `DISM /Image:W:\ /Add-Driver /Driver:<pack> /Recurse` for the matched pack.
6. Write `W:\Windows\Panther\unattend.xml`, built from the answer file in step 2: computer name,
   time zone, owner, product key, domain or workgroup join, locales, OOBE pages,
   Administrator password, FIRSTLOGON commands. The passwords are written with
   `<PlainText>true</PlainText>`, which is inherent to unattend.xml (the base64
   alternative decodes trivially), so exposure is handled by scrubbing instead:
   Setup blanks the passwords in its cached copy after use. OOBE reads it after
   SetupComplete.cmd, so the file is left in place; FirstBoot.ps1 also keeps a
   copy with the passwords removed in
   `C:\Windows\Temp\unattend-deployed.xml`.
7. Stage the applications in `W:\Temp\Apps` (leaving out those whose maker or
   model requirements don't match this PC), plus `FirstBoot.ps1`, `AppPack.psm1`,
   `TaskPack.psm1`, `LibraryPack.psm1`, `ScriptLog.psm1` and `firstboot.json`, and write `SetupComplete.cmd` to run it. Windows skips
   SetupComplete.cmd with an OEM product key (firmware keys on Dell, HP and
   Lenovo) except on Enterprise, so specialize also creates the startup task
   `ImagingTool\FirstBoot` (`FirstBoot.ps1 -FromTask`, 5 minute delay). The
   first run claims `C:\Temp\firstboot.started`, deletes the task and runs;
   a second one stops.
8. Run POSTIMAGE tasks, then `bcdboot W:\Windows /s S: /f UEFI`.
9. Write a log to `W:\Windows\Temp\Deploy.log` and the content root, then
   reboot or shut down. The status record (`Status\<id>.json`) already holds
   which driver pack the PC got and how it was matched.

### UEFI only

The deploy reads `PEFirmwareType` to see how WinPE booted. Only UEFI is
supported: a PC that started WinPE in legacy BIOS mode (CSM) stops with an error
before anything is erased, telling the operator to pick the UEFI boot entry.

| Disk | Partitions | Boot files |
|---|---|---|
| GPT | EFI 260 MB FAT32 (S:), MSR 16 MB, Windows (W:), Recovery 1 GB | `bcdboot /f UEFI` |

On first boot, `FirstBoot.ps1` (as SYSTEM, before logon) installs the
applications in order through `Invoke-AppInstall` (detect, skip if present, run
with a timeout, stopped early when stuck on a window for 5 idle minutes (`Invoke-PackProcess -IdleSeconds`, `Get-ProcessTreeActivity`), check exit code, detect again), writes the results to
`C:\ProgramData\ImagingTool\deploy-result.json`, applies the options,
runs FIRSTBOOT tasks, turns on BitLocker if the answer file asks for it, runs the
post-deploy checks and removes the files it staged in `C:\Temp` (other files there are left alone).
It keeps the PC awake until it ends, and `Invoke-PackProcess` times each installer against the
clock. An Office Deployment Tool pack is installed from the Office files the console put next to
`setup.exe` (`Update-OfficeSources`, run by `New-DeploymentMedia.ps1` and `Start-RemoteReimage.ps1`):
`New-OfficeDeployConfig` writes `configuration-deploy.xml` on the PC from the pack's own
configuration (Display None, AcceptEULA, CDN fallback, an unreachable SourcePath and any DownloadPath dropped, Logging to `C:\Windows\Temp`: a console PC log folder made setup.exe stop with "directory name invalid"). A downloaded MSI's product code replaces the pack's single MSI detection rule (`Update-MsiDetectionRule`), since a "latest" MSI link changes it with every version.

`AppPack.psm1` holds the application pack format: reading and normalizing
`app.json`, validation, installer inspection (MSI properties through the Windows
Installer COM object, MSIX manifests, framework markers in .exe files), silent
switch suggestions, templates (`config\app-templates.json`), downloads at first boot
(`Get-AppDownload`: SHA256 check, or a file signed by the pack's publisher; `Get-AppExpectedSigners` adds the signer names of well-known publishers by name or download site), maker and
model requirements, and detection rules (all must match). The console's builder is
`src/Console/AppPackEditor.ps1` + `.xaml`.

`TaskPack.psm1` is the same for library tasks (`task.json`). What applications and
tasks share is written once in `LibraryPack.psm1`: reading and saving the pack
folder, templates, the maker and model check, and running the program with a
timeout, success codes and a log of its output (`App-<name>.log`, `Task-<name>.log`
in `C:\Windows\Temp`). The two editor windows share their Makers / Models boxes,
template picker and File... / Folder... buttons through `XamlWindow.psm1`.
The scripts that run on their own (`FirstBoot.ps1`, `Clear-UnattendPasswords.ps1`,
`Invoke-SysprepAtDeploy.ps1`, `Add-ScanExclusions.ps1`) write their logs through
`ScriptLog.psm1`, staged next to each.

## BitLocker

BitLocker is turned on by `FirstBoot.ps1` as SYSTEM, after the domain join
(specialize pass) and the FIRSTBOOT tasks:

1. Skip if the drive is not fully decrypted, or if there is no ready TPM (logged).
2. Add a recovery password protector and back it up: `Backup-BitLockerKeyProtector`
   to the computer object in AD (four tries, 15 s apart, in case the network is
   still coming up), and/or a text file in `recoveryKeyFolder` written with the
   computer account.
3. If no backup worked, remove the protector and leave BitLocker off (the
   editor always saves `requireBackup`).
4. `Enable-BitLocker -TpmProtector -EncryptionMethod XtsAes256`, used space
   only, skipping the hardware test so encryption starts at once. There is no
   startup PIN and no other method (an old answer file's PIN or method is ignored).
Microsoft Entra key backup is not done: the PC is not Entra joined at first boot.

### Status reporting

`DeployStatus.psm1` is shared by WinPE, first boot and the console. As soon as
the content root is found, `Deploy-Image.ps1` starts a status record and
rewrites `Status\<id>.json` (write to `.tmp`, then rename) plus `Status\<id>.log`
at each step; `<id>` is the BIOS serial, or `MAC-<mac>` for placeholder serials.
`Resolve-StatusTarget` picks the folder: the share's `Status` whenever
`deploy-settings.json` names a share (a USB deploy maps it as `R:` with the share
account, and falls back to the stick's `Status` when it can't), else the content
root's `Status`. An older `reporting.path` is still honoured. The example share
names (`\\deploy-server`, `\\server`, `\\yourserver`) count as no share. DISM's apply runs
through `Invoke-NativeWithProgress`, which polls its output every 15 seconds
for a percentage and doubles as a heartbeat. Reporting never fails a deployment:
a write error is one warning in the log.

When the status folder has a UNC path, `firstboot.json` carries it and the id,
WinPE leaves the record Running at 90 %, and `FirstBoot.ps1` resumes it
(`Resume-DeployStatus`, retried for a minute while the network comes up) and
finishes it at 100 %. Application failures are recorded as warnings, so the PC
ends as Warning instead of Succeeded.

### Post-deploy checks

`PostDeployChecks.psm1` is split so it can be tested off Windows. In WinPE,
`New-PostDeployCheckPlan` writes what the PC should look like into
`firstboot.json` (`checks`: name, membership, domain, BitLocker and device errors
(always `Report`: a warning, never a failure), applications and any legacy `detect` rule). At the end of `FirstBoot.ps1`,
`Get-PostDeployFacts` reads the PC (`Win32_ComputerSystem`,
`Test-ComputerSecureChannel`, `Win32_PnPEntity` with a non-zero
`ConfigManagerErrorCode`, the Uninstall registry keys, `Get-BitLockerVolume`),
`Invoke-PostDeployCheck` compares the two and returns Passed, Failed, Warning
or Skipped per check, and `Set-DeployCheckResult` (in `DeployStatus.psm1`)
stores them on the status record as `checks`, `checkResult` and `checkSummary`.
Failed checks are one warning that starts with `Post-deploy checks:`, so a
re-run replaces it. FirstBoot copies both modules, `Test-Deployment.ps1` and
`deploy-result.json` to `C:\ProgramData\ImagingTool`: the PC's one result file
(check plan, status folder and id, each app pack's install result, every check,
and what WinPE recorded). `DeployResult.txt` is made from it, and the app retry,
the agent's BitLocker check and `Test-Deployment.ps1` (which re-runs the checks
and updates the record, keeping the original finish time) all change it.

USB deploys without a network folder (or when WinPE cannot reach it) keep
their status on the stick's `Status` folder. Whenever a DEPLOY stick is
plugged into the console PC, the Dashboard refresh (and a USB build, before it
erases the stick) runs `Import-StickDeployStatus`: each record moves into the
dashboard folder unless the one there is newer, and final logs in the stick's
`Logs` are copied to the content root's `Logs`. Such deploys have no first boot
reporting. At first boot, `FirstBoot.ps1` tries the status share again every
2 minutes and before the checks and the end, so a PC whose share was not
reachable at the start is picked up later instead of staying Stalled.

The console's Dashboard tab reads the folder every 10 seconds with
`Get-DeploymentStatus`, which marks a Running record with no update for 45
minutes as Stalled.

The console's answer file editor (`src/Console/AnswerEditor.ps1` + `.xaml`)
loads an answer object, shows each section as a form, and saves through
`Save-AnswerFromEditor`, which validates it, encrypts typed passwords into the
answer object with the content root's key (`Protect-AnswerPassword`,
`config\secrets\answer-key.txt`) and exports the XML. Plain password files are
not read anywhere. The media build puts the key in `boot.wim` (in the WinPE
password vault when there is one). In WinPE, `Read-DeployAnswer` decrypts them (`Find-AnswerKey`,
`Unprotect-AnswerPassword`) and `Get-DeploySecret` uses them before the vault
or the Passwords page.

`AnswerFile.psm1` holds the parsing, validation, naming and unattend
generation. It has no WinPE dependencies, so it is unit tested and shared
by the deploy and the console.

## Driver packs

The driver pack builder (`src/Console/DriverPacks.psm1`, the console's
**Find a model online** box, and `src/Get-DriverPacks.ps1`) uses each
vendor's public catalog of enterprise driver packs:

| Maker | Catalog | Pack | Matched by |
|---|---|---|---|
| Dell | `downloads.dell.com/catalog/DriverPackCatalog.cab` | .cab or self-extracting .exe (`/s /e=<dir>`) | system ID = `SystemSKU` |
| HP | `hpia.hpcloud.hp.com/downloads/driverpackcatalog/HPClientDriverPackCatalog.cab` | SoftPaq .exe (`/s /e /f <dir>`) | platform ID = baseboard product |
| Lenovo | `download.lenovo.com/cdrt/td/catalogv2.xml` | SCCM pack .exe (`/VERYSILENT /DIR=<dir> /EXTRACT=YES`) | machine type |

**Find a model online** on the Driver Library tab searches all three catalogs at
once (`Find-VendorDriverPackOnline`): type the model ("Latitude 5521",
"EliteBook 840 G9", "T14 Gen 4"), a Dell/HP SKU or a Lenovo machine type, pick
the pack and click **Download**. Every word must match (a number as a whole
word); a maker name in the query reads only that catalog. The download runs hidden
through `Get-DriverPacks.ps1 -JobFile`, with its progress in the model's row of the library.

Catalogs are cached for a day in `%LOCALAPPDATA%\ImagingConsole\VendorCatalogs`.
For each model and OS only the newest x64 pack is offered (highest Windows
release, then newest date; Dell WinPE packs are skipped). Installing a pack:

1. Downloads it with BITS (Invoke-WebRequest as a fallback) to a `.part` file.
2. Checks the catalog's SHA256 (or MD5 for older Dell and HP entries). Lenovo
   lists a hash only for some packs; when there is none, only the signature is checked.
3. Runs a vendor .exe only if it has a valid Authenticode signature from that vendor.
4. Extracts to `Drivers\<Maker>\<Model>.new`, checks it has .inf files, then
   replaces the old folder, so a failed update keeps the drivers you had.
5. Writes `pack.json` (vendor, OS, release, version, URL) in the folder; the
   window uses it to show what is installed and which models have a newer pack.
6. Adds catalog entries for every SKU or machine type the pack covers plus its
   model name, at the top of `driver-catalog.json`, replacing older entries
   with the same key.

Missing driver files: each time the Driver Library opens, the background catalog check (the one that
finds newer packs) also runs `Get-MissingDriverPacks` (DriverReport.psm1): every Dell, HP or Lenovo row
whose folder is missing or has no .inf files is looked up in its maker's catalog (`Find-VendorPackForModel`,
any of the row's SKUs or machine types, then the model name). The console downloads the packs found
(`Start-MissingDriverDownloads`, same hidden job and row progress as a manual download), skipping a pack
already downloading and, through `Select-AutoDownloadPacks`, one started in the last 24 hours (recorded in
`%LOCALAPPDATA%\ImagingConsole\auto-driver-downloads-v2.json`). Virtual machine models
(`Test-VirtualMachineModel`) are never looked up and are left out of the unknown models report; the
example Microsoft Corporation Virtual Machine row is removed from content roots.

The downloads run in a hidden PowerShell process (`Get-DriverPacks.ps1
-JobFile`, the script's only mode), like media builds, so the console stays usable.

Packs can still be added by hand: extract one to `Drivers\<Maker>\<Model>\`
and import it from the Driver Library tab (**Import...**).

### Models deployed without a driver pack

Every deployment's dashboard status record (`Status\<id>.json`, the same
file the Dashboard reads) holds the PC's maker, model, SKU / machine type,
computer name, and `driverStatus`, the result from `Find-DriverCatalogMatch`
(the same matching as the deploy): `Matched`, `InboxOnly` (a catalog entry
with no folder), `Fallback` (maker fallback), `None`, or `MissingFolder`.
One record per PC, so a reimage replaces it. Cancelled deployments are left
out. Older versions wrote `Reports\Drivers\<serial>.json`; those files are
still read, and a newer status record of the same PC wins.

Agent check-ins (`Status\Agents\<serial>.json`, maker and model from WMI, read as the deploy reads them: a
Lenovo's model is its machine type) add the PCs that have no status record, so a model with no pack shows
before its first reimage. `Get-FleetDriverPackPaths` matches every known PC the same way; the Media tab
starts with those packs checked (all of them when no PC is known yet).

`src/Console/DriverReport.psm1` reads these records and re-checks each PC against
the current catalog and `Drivers\` folder, so a model leaves the report as soon
as the library covers it. The rest are grouped by maker, model and SKU / machine
type, most PCs first. For Dell, HP and Lenovo it looks the model up in the
vendor catalog (SKU or machine type, then model name). The Driver Library page
lists them under **Deployed without a driver pack**; **Find its pack**
puts the selected model's pack in the **Find a model online** list, which downloads it with
the same job. **No pack needed**
adds a catalog entry with no folder, keyed on the SKU, machine type or model.

PCs already deployed keep the drivers they got. Reimage them, or install the
pack on them by other means, once it is in the library.

## Not in v1

BitLocker pre-provisioning in WinPE, BIOS-to-UEFI conversion,
user data migration (USMT), multicast, PXE/WDS, Wake-on-LAN, a Windows 11 hardware check, wipe-and-load / keep-user-data disk options, static IP, display settings and Azure AD join.
