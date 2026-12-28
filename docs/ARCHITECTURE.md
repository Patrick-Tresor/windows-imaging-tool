# Architecture

A hardware-independent imaging tool built on Microsoft's own tooling (Windows ADK,
WinPE, DISM, Sysprep) and driven by PowerShell. No third-party runtime.

## The pieces

| Piece | Runs on | What it does |
|---|---|---|
| **Reference prep** (`src/Prepare-Reference.ps1`) | Inside the reference machine | Checks for a pending reboot, BitLocker and per-user Store apps (sysprep error 0x80073cf2), then runs sysprep and shuts down. |
| **Capture** (`src/Capture-VMImage.ps1`) | The admin PC, reading the shut-down reference VM's disk file | Captures the sysprepped Windows on the disk to `Images\<name>.wim`; an existing image of that name is replaced once the capture succeeds and kept in `Images\Previous\`. |
| **Sysprep at deploy** (`src/SysprepAtDeploy.psm1`, `src/Invoke-SysprepAtDeploy.ps1`) | WinPE, then the deployed PC's first start | Optional, for an image captured without sysprep (`Capture-VMImage.ps1 -SysprepAtDeploy`). After applying the image, WinPE sees it is not generalized and sets `HKLM\SYSTEM\Setup` SetupType 2 + CmdLine offline. At the first start that hook starts a SYSTEM task and waits for it, so no logon screen appears; the task runs `Prepare-Reference.ps1 -CheckOnly -RemoveUserApps` and `sysprep /generalize /oobe /quit /unattend` (when sysprep stops on a Store app installed for a user but not provisioned, hr 0x80073cf2, it removes that package for every user and runs sysprep again, the provisioned copy stays), and removes the task and its PreventDeviceEncryption value before sysprep. The deploy screen and the PC show nothing about sysprep; only a failure turns the hook off and is shown on the logon screen and logged to `C:\Windows\Temp\SysprepAtDeploy.log`. |
| **Image versions** (`src/ImageVersions.psm1`, `src/Invoke-ImageVersion.ps1`) | WinPE and the admin workstation | Keeps earlier images, rolls back, and resolves the version a template is pinned to. |
| **Reimage over the network** (`src/RemoteReimage.psm1`, `src/Start-RemoteReimage.ps1`) | Admin workstation, then WinPE | The console's Computers tab lists the PCs whose agent checks in (`Status\Agents`, no Active Directory). A reimage goes through each PC's agent only (a PC with no agent checking in is refused; **Reinstall agent** puts one on again over WinRM or the admin share): it writes `Reimage\<serial>.json` on the share and a signed agent job, and the agent copies `Boot\boot.wim` to `C:\_ImagingBoot` with a one-time RAM disk boot entry (`bcdedit /bootsequence`), suspends BitLocker for one restart and restarts. `Deploy-Image.ps1` takes the job by serial (UUID checked) right after mapping the share, moves it to `Reimage\Started`, and deploys its template (which names the PC) into the OU its agent reported, no wizard and no password prompts. |
| **Agent on imaged PCs** (`src/ImagingAgent.psm1`, `src/ImagingAgent.ps1`, `src/Install-RemoteAgent.ps1`) | Deployed PC (SYSTEM task), console | `Deploy-Image.ps1` stages the agent in `C:\ProgramData\ImagingTool\Agent` with `agent.json` (UNC status folder, the console's public key from boot.wim) and `FirstBoot.ps1` registers the task `ImagingTool\Agent`. It checks in to `Status\Agents\<serial>.json` every 30 seconds by default and polls `Status\Agents\Jobs\<serial>\job.json` every 5 seconds. Jobs are RSA-signed by the console (`config\secrets\agent-key.xml`) and bound to serial, UUID and the agent's per-install id; a reimage job carries boot.wim's SHA-256 and the agent runs `Invoke-LocalDiskBoot -Method Local`. `Start-RemoteReimage.ps1` sends reimage jobs through the agent only; a PC whose agent does not pick the job up within 10 minutes is left as it was. |
| **Driver library** (`config/driver-catalog.json` + `Drivers\`) | The share or USB | Maps a PC's identity (maker, model, SKU / Lenovo machine type) to a driver folder. |
| **Deploy** (`src/Deploy-Image.ps1`) | WinPE, booted on the target PC | Detects the model, partitions the disk, applies the WIM, injects the matching drivers offline, writes boot files and unattend. The script is the run order; its steps are in five files it dot-sources (they share its scope, and a test can load each alone): `Deploy-Image.Secrets.ps1` (passwords), `Deploy-Image.Plan.ps1` (every check before the disk is wiped: WinPE's own tools, image, disk, hardware, join account, applications, tasks, unattend), `Deploy-Image.Status.ps1` (countdown, progress window, status folder, end of a run), `Deploy-Image.Apply.ps1` (erase, partition, apply, drivers, languages, boot files) and `Deploy-Image.Stage.ps1` (unattend, first boot files, agent, sysprep at first start, POSTIMAGE tasks). |
| **Shared deploy helpers** (`src/DeployCommon.psm1` and its `DeployCommon.<topic>.ps1` parts) | WinPE and the admin workstation | The log, native tools and the WinPE console window; its parts hold the PC's driver pack (`Drivers`), drivers added to WinPE and the build cache (`WinPE`), starting Windows after a deploy (`Boot`), the image and disk checks and erasing a PC (`Disk`), and reaching the stick or the share (`Network`). |
| **Media builder** (`src/New-DeploymentMedia.ps1`) | Admin workstation with the ADK | Builds the WinPE boot image with the tool baked in, then a bootable USB, or (`-Target Wim`) a `boot.wim` for the Computers tab's network boot, in `Boot\` with a `tool-version.json` the console compares with its own version. Checks the ADK first with `src/AdkCheck.psm1`: the ADK folder from the registry (`KitsRoot10`), Deployment Tools (`DandISetEnv.bat`), the WinPE add-on (`copype.cmd`, `MakeWinPEMedia.cmd`, `winpe.wim`, each optional component it adds), and whether the ADK and add-on versions match. |
| **Image updates** (`src/Update-OfflineImage.ps1`) | Admin workstation | Adds .msu/.cab updates to every edition of a captured WIM offline (mount, add, clean up, commit, export), keeps the old version in `Images\Previous\`. |
| **Admin console** (`src/Console/`) | Admin workstation | WPF GUI over the content root: images, templates, applications, driver library (import and matching rules), media builds, deploy settings, the PCs whose agent checks in, to reimage, a live deployment dashboard with each deployment's result and history. |

## Admin console

`ImagingConsole.ps1` is a WPF window loaded from `MainWindow.xaml`; all file
work lives in `ConsoleData.psm1` (with its image upkeep and Deploy Settings parts in
`ConsoleData\`) so it is testable without a UI. Each page is a file in `Tabs\` (the Computers
tab in two: the list and network check, then reimage, agent and PC actions); `Common\` holds the shared helpers,
the agent check-ins and updates, and the content root bar. `ImagingConsole.ps1` itself only starts the console. The console
edits the content root directly, so a USB stick or the share is managed the
same way. Media builds run `New-DeploymentMedia.ps1` hidden in the background, with a
card in the Progress window, and with `-Force` (the console already confirmed the erase) and bake in the
content root's `deploy-settings.json`. `Deploy-Image.ps1` re-reads that file
from the content root at run time, so settings such as the default image take
effect without rebuilding media.

Row actions live in right-click menus built by `Add-RowMenu` (`RowProgress.ps1`): an item has a Header, a Click
script block (no closures: they would not see the console's functions), an optional When test that greys it out,
and Items for a submenu. `Add-ColumnChooser` gives a grid's column headers a menu of columns to show, saved as
`hiddenColumns.<grid>` in `console.json`. Results to read or copy (BitLocker key, LAPS, deploy
history) open in `DetailsWindow.xaml` (`Show-DetailsWindow`), not a message box; the window has no
status line: a click with nothing selected does nothing, and a refused action (an image another job is changing)
shows a message box.

## WinPE windows

`DeployWizard.psm1` is the WinForms wizard the technician sees in WinPE (WinPE-NetFX has no WPF). Its parts are
`DeployWizard.Look.ps1` (colours, sidebar, layout helpers) and `DeployWizard.Disks.ps1` (which disks Windows may go on). It holds no
deploy logic: `Deploy-Image.ps1` passes it a script block that reads a template and one (`Get-DeployPlan`)
that finds the image, driver pack, applications and suggested name, so a missing image shows before anything is
erased. Its choices come back as a copy of the answer object. `-NoPrompt` and an `Unattended` template's 10 second countdown skip it; an `Interactive` template opens it. With several templates and no
other reason to ask, it opens with `-TemplateOnly`: the technician picks the template and the deploy starts with
everything else from it (no name, disk, applications or Confirm pages). A WinPE-only stick deploys like any stick;
only a network boot with no request from the console waits in the full wizard.

`DeployProgressWindow.ps1` runs in its own process so it keeps redrawing while DISM runs. It reads
`X:\Windows\Temp\DeployProgress.json`, which `DeployStatus.psm1` writes on every `Set-DeployStatus`;
`DeployProgress.psm1` turns a record into what the window shows (`Get-ProgressView`), so that logic is tested
without a screen.

## Capture, versions and updates

`Capture-VMImage.ps1` reads a shut-down VM's disk file on the admin PC (a VHD/VHDX mounted read-only, a VMDK
converted to a temporary VHD with qemu-img, a VMware snapshot selected by VMX configuration or a unique branch tip) and captures into
a unique `.capture-*` staging folder, so a failed capture leaves the current image alone. The wizard's Check the disk page
runs it with `-CheckOnly -ResultPath`; the converted disk is reused while its `.source` note still matches.

`ImageVersions.psm1` (WinPE and console) treats each `Images\Previous\<name>_<stamp>\` folder as a version.
A rollback moves the current image to a new version and hard-links the chosen one back, so templates pinned
to it keep a valid path. Retention keeps the newest 2 versions of each image and never deletes a version an answer
file names. `Update-OfflineImage.ps1` adds .msu/.cab updates to every index of a local copy (DISM mounts must be
on local NTFS), exports to a new WIM, and only then archives and replaces the original; the history goes to
`Images\<name>.updates.json`, keyed by the image file's size and date so it only counts for that file. A new capture
(`Publish-CapturedImage`) clears it next to the new image; the old history stays in the replaced image's version.
Every job that changes an image (update, capture under its name, rollback, deleting versions) holds
`Images\<name>.lock` (`Lock-Image`, created with `CreateNew` so only one console wins on a share) and releases it
in `finally`; a lock whose process is gone (same PC) or older than 24 hours (another PC) is taken over.

Before WinPE erases a disk, `Deploy-Image.Plan.ps1` checks the image file (`Test-ImageFile`: WIM header, every
resource inside the file, SHA-1 of three integrity-table chunks) and the disk (`Get-DiskChangeReason`: ID and serial, or
model, bus and size; disks that look the same need the operator's pick; a reimage job waits for it in the wizard). Erase this PC runs the same disk check
(`Assert-EraseTargets`).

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

Lenovo has no SKU here: its machine type is the ID (its SystemSKU text, `LENOVO_MT_...`, is
not used).

The catalog is matched most-specific first: SKU or machine type, then exact model, then a
wildcard model pattern, then a per-maker fallback (e.g. a generic
storage/network pack), then nothing (Windows inbox drivers only).

## Delivery modes

All three use the same WinPE image and the same `Deploy-Image.ps1`. Only the
**content root** differs, and the script finds it by itself:

1. **Offline USB**: the boot partition (FAT32) holds WinPE, a second NTFS
   partition labelled `DEPLOY` holds `Templates\`, the images those templates name,
   `Drivers\`, `Applications\`, `Tools\` and `config\` (`src/MediaContent.psm1` decides what goes).
   Two partitions because UEFI needs FAT32 to boot and a WIM is usually over 4 GB.
   PCs boot it in UEFI mode only (no legacy BIOS boot code is written).
2. **LAN share**: WinPE boots from a small USB stick (or the network boot image on the PC's own disk, for a reimage), then maps
   `\\server\Deploy` using `config/deploy-settings.json`. The small USB is a WinPE-only stick
   (`New-DeploymentMedia -ContentFromShare`, Media tab **WinPE only**): its DEPLOY partition has
   `network-stick.json` and no `Images\` folder, so `Find-ContentRoot` skips it and maps the share.
3. **Wired network sign-in (802.1X)**: when `deploy-settings.json` has `network.signIn`, `Find-ContentRoot`
   first runs `Connect-WiredSignIn` (`src/NetworkSignIn.psm1`): `net start dot3svc`, `netsh lan add profile`
   (PEAP/MS-CHAP v2; with RADIUS names and a root CA thumbprint the server is checked, with both blank it is not) and `netsh lan set eapuserdata` only after
   installing the verified profile. It then renews DHCP. The temporary account and profile files are deleted
   after use. The media build always stages the root CA in the boot image (`config/wired-root.cer`, else the
   build PC's Trusted Root store; `Resolve-WiredRootCertificate`).
   A port that does not ask for a sign-in ("Network does not support authentication") is logged as not needed, not as a warning.
4. **Site copies**: `deploy-settings.json` `sites` (`[{ path, subnets }]`, Deploy Settings > Site copies). After
   Z: is mapped, `Connect-SiteShare` reads the sites from `Z:\config\deploy-settings.json` (the stick's copy if
   that fails), picks the first site whose networks hold one of the PC's addresses (`Select-ContentSite`) and maps
   its share as Y: (15 s of retries, then it is skipped). `Get-NearestCopy` swaps a path under `Images`, `Drivers`
   or `Applications` on Z: for its Y: copy only when size and last write time match (folders: file count, bytes,
   newest time). The image, the driver pack and each staged application go through it. `Sync-SiteContent.ps1`
   (`src/SiteCopy.psm1`) mirrors those folders to each site with robocopy, from the nightly SYSTEM task or Copy now.

Media boot in UEFI mode only; the deploy stops on a PC that started WinPE in legacy BIOS mode.

## Deploy sequence

1. Detect hardware and content root; take a reimage job for this PC's serial if
   the console left one (its template, name and OU win); else choose the
   template (the only one, or the operator picks one when there are several).
   The PC is named by the template's naming. A `-ComputerName` or
   `-AnswerFile` parameter wins over it.
2. Check everything before touching the disk: image, driver pack, applications,
   passwords, computer name (no Windows 11 hardware check: any PC gets Windows). The unattend is built here too and checked
   by `Test-UnattendXml` (each setting in a pass and component that takes it; computer name,
   product key and time zone values Setup accepts), so a setting Windows would reject at
   "Getting ready" stops the deploy before the erase. Show a summary, then a 10 second
   countdown (none after the operator picked the template).
3. `diskpart` (script from `New-DiskpartScript`): wipe the disk and create the GPT layout (see below).
4. `DISM /Apply-Image` the WIM to `W:`. When the image is on the share and DISM stops with a network error (53, 64,
   1231...: the share went away), `Restore-ContentShare` waits for the network, signs in again and maps `Z:` again; the
   disk is checked and partitioned again and the image applied again, up to 3 tries in all.
5. `DISM /Image:W:\ /Add-Driver /Driver:<pack> /Recurse` for the matched pack.
6. Write `W:\Windows\Panther\unattend.xml`, built from the template in step 2: computer name,
   time zone, owner, product key, domain or workgroup join, locales, OOBE pages,
   Administrator password, FIRSTLOGON commands. The passwords are written with
   `<PlainText>true</PlainText>`, which is inherent to unattend.xml (the base64
   alternative decodes trivially), so exposure is handled by scrubbing instead:
   OOBE reads this file, so it stays in place. FirstBoot.ps1 also keeps a
   copy with the passwords removed in
   `C:\Windows\Temp\unattend-deployed.xml`.
7. Stage the applications in `W:\Temp\Apps` (leaving out those whose maker or
   model requirements don't match this PC), plus `FirstBoot.ps1`, `AppPack.psm1`,
   `TaskPack.psm1`, `LibraryPack.psm1`, `ScriptLog.psm1` and `firstboot.json`. Specialize creates the task
   `ImagingTool\FirstBoot` (`FirstBoot.ps1 -FromTask`). `SetupComplete.cmd` runs `FirstBoot.ps1` itself and
   waits for it, so the logon screen appears only once the applications and FIRSTBOOT tasks are installed (after
   45 minutes there, the next app and the rest go to the startup task after the logon screen). The
   task's five-minute startup trigger handles restarts and Windows editions that skip `SetupComplete.cmd` with
   OEM keys; it waits for Windows Setup and OOBE to finish before running installers. A run holds
   `C:\Temp\firstboot.lock`. A restart resumes from the checkpoint. First boot publishes the result,
   saves any application retries, and records completion. Cleanup releases any waiting FIRSTLOGON tasks,
   then removes the deployment plan and recovery task.
8. Run POSTIMAGE tasks, then `bcdboot W:\Windows /s S: /f UEFI`.
9. Write a log to `W:\Windows\Temp\Deploy.log` and the content root, then
   reboot or shut down. The status record (in `Status\<id>.log`) already holds
   which driver pack the PC got and how it was matched.

### UEFI only

The deploy reads `PEFirmwareType` to see how WinPE booted. Only UEFI is
supported: a PC that started WinPE in legacy BIOS mode (CSM) stops with an error
before anything is erased, telling the operator to pick the UEFI boot entry.

| Disk | Partitions | Boot files |
|---|---|---|
| GPT | EFI 260 MB FAT32 (S:), MSR 16 MB, Windows (W:), Recovery 1 GB | `bcdboot /f UEFI` |

From `SetupComplete.cmd`, before the logon screen, `FirstBoot.ps1` (as SYSTEM) installs the applications in order
(`Invoke-AppInstall`: detect, skip if present, run with a timeout, check the exit code, detect again), applies the
options, runs FIRSTBOOT tasks, turns on BitLocker when asked, runs the post-deploy checks, writes
`C:\ProgramData\ImagingTool\deploy-result.json` and removes only the files it staged in `C:\Temp`.
`AppPack.psm1` and `TaskPack.psm1` hold the app and task pack formats (`app.json`, `task.json`); what they share
(pack folders, task templates, maker/model check, running with a timeout and a log) is in `LibraryPack.psm1`.
Stand-alone scripts log through `ScriptLog.psm1`, staged next to each.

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
   startup PIN and no other method (an old template's PIN or method is ignored).
Microsoft Entra key backup is not done: the PC is not Entra joined at first boot.

### Status reporting

`DeployStatus.psm1` is shared by WinPE, first boot and the console. As soon as
the content root is found, `Deploy-Image.ps1` starts a status record and
rewrites `Status\<id>.log` (write to `.tmp`, then swap) at each step; `<id>` is the
BIOS serial, or `MAC-<mac>` for placeholder serials. It is one file per PC that people
can open: a few summary lines (PC, model, state, times, template, image, drivers,
warnings), the record the console reads (one line of JSON between
`--- status (read by the console, do not edit) ---` and `--- log ---`), then the
whole WinPE and first boot log. The Dashboard reads only up to `--- log ---`.
`Resolve-StatusTarget` picks the folder: the share's `Status` whenever
`deploy-settings.json` names a share (a USB deploy maps it as `R:` with the share
account, and falls back to the stick's `Status` when it can't), else the content
root's `Status`. The example share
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

`PostDeployChecks.psm1`: in WinPE, `New-PostDeployCheckPlan` writes what the PC should look like (name, domain,
BitLocker, device errors, applications) into `firstboot.json`; at the end of first boot `Get-PostDeployFacts`
reads the PC and `Invoke-PostDeployCheck` returns Passed, Failed, Warning or Skipped per check, stored on the
status record. The agent re-runs the checks daily while one did not pass and updates `deploy-result.json`.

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
minutes as Stalled. Timed refreshes (Dashboard, the notices on other tabs, the Media tab's USB list, agent
check-ins) run in background runspaces kept open for them (`Start-ConsoleCall -Runspace`, `BackgroundWork.ps1`), so a
slow share does not freeze the window; opening a tab or pressing a button still reads at once.

The console's template editor (`src/Console/AnswerEditor.ps1` + `.xaml`)
loads an answer object, shows each section as a form, and saves through
`Save-AnswerFromEditor`, which validates it, encrypts typed passwords into the
answer object with the content root's key (`Protect-AnswerPassword`,
`config\secrets\answer-key.txt`) and exports the XML. Plain password files are
not read anywhere. The media build puts the key in `boot.wim`. In WinPE,
`Read-DeployAnswer` decrypts them (`Find-AnswerKey`, `Unprotect-AnswerPassword`)
and `Get-DeploySecret` uses them before the Passwords page.

`AnswerFile.psm1` holds the parsing, validation, naming and unattend
generation. It has no WinPE dependencies, so it is unit tested and shared
by the deploy and the console.

## Driver packs

The driver pack builder (`src/Console/DriverPacks.psm1`, the console's
**Add a driver pack...** window, and `src/Get-DriverPacks.ps1`) uses each
vendor's public catalog of enterprise driver packs:

| Maker | Catalog | Pack | Matched by |
|---|---|---|---|
| Dell | `downloads.dell.com/catalog/DriverPackCatalog.cab` | .cab or self-extracting .exe (`/s /e=<dir>`) | system ID = `SystemSKU` |
| HP | `hpia.hpcloud.hp.com/downloads/driverpackcatalog/HPClientDriverPackCatalog.cab` | SoftPaq .exe (`/s /e /f <dir>`) | platform ID = baseboard product |
| Lenovo | `download.lenovo.com/cdrt/td/catalogv2.xml` | SCCM pack .exe (`/VERYSILENT /DIR=<dir> /EXTRACT=YES`) | machine type |

**Add a driver pack...** on the Driver Library tab searches the three catalogs (`Find-VendorDriverPackOnline`); the
download runs hidden through `Get-DriverPacks.ps1 -JobFile`, with its progress in the model's library row.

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

Rows whose folder is missing or empty, and models deployed without a pack (from the status records'
`driverStatus` and the agents' check-ins, re-checked against the current catalog by `DriverReport.psm1`), are
looked up in their maker's catalog by the background check and downloaded by themselves
(`Get-MissingDriverPacks`, at most once a day per pack). Virtual machine models are skipped. PCs already
deployed keep the drivers they got until they are reimaged.

## Not in v1

BitLocker pre-provisioning in WinPE, BIOS-to-UEFI conversion,
user data migration (USMT), multicast, PXE/WDS, Wake-on-LAN, a Windows 11 hardware check, wipe-and-load / keep-user-data disk options, static IP, display settings and Azure AD join.
