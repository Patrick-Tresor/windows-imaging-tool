# Hardware test checklist

Windows CI cannot verify a physical deployment. Test only on lab PCs whose target disks
are approved for erasure. Use **Copy logs** in WinPE if a step fails.

## Timing a network deployment

Use the same PC, wired link, template and application versions for repeated runs.
Time from WinPE startup through the final first boot result. Record time to usable
network, image apply, driver copy plus injection, Windows Setup and first boot
separately. Compare the slowest run with the 30-minute target. Keep image verification
and required recovery backup enabled.

- If wired sign-in fails but the share connects, check the switch policy, RADIUS
  server names and trusted root certificate. Rebuild boot media after changes.
- To avoid running Sysprep on every PC, follow [reference preparation](REFERENCE-PC.md)
  and capture the generalized VM after shutdown. Confirm that the source contains
  `Windows\System32\Recovery\Winre.wim` and check `reagentc /info` on the deployed PC.
- Check Deploy.log for robocopy and the subsequent DISM driver path. Compare the
  driver count and Device Manager with a direct network deployment. Confirm no
  temporary driver folder remains on the Windows volume.
- Verify domain join, recovery key escrow, protection status and application results.
  A fast deployment with a failed required backup does not pass.

Run at least three times per model. Record each duration and any failure, including
retries. A model meets the target only if every run finishes successfully within
30 minutes. Confirm each vendor utility is installed only on its intended hardware.

| Model | Run 1 | Run 2 | Run 3 | Slowest | Recovery ID verified |
|---|---|---|---|---|---|
| Dell Latitude 5521 | Pending | Pending | Pending | Pending | Pending |
| HP (record model) | Pending | Pending | Pending | Pending | Pending |
| Lenovo (record model) | Pending | Pending | Pending | Pending | Pending |

For a separate failure test, deny backup to a dedicated lab share with AD backup
disabled and required backup enabled. Confirm the result is Not ready. Restore
access and redeploy twice with the same name. Check that both records survive and
the latest protector has a matching key. Keep recovery passwords out of test logs.

## Release validation

Use the same candidate ZIP for every run. Verify its SHA-256, then record the commit,
test date, exact model, storage controller mode, firmware, boot method and image build.
The Latitude 5521 with Intel VMD was used previously. Each new candidate needs fresh results.

| Test PC | WinPE storage and network | Confirm and deploy | First boot, drivers and apps | Log and verdict |
|---|---|---|---|---|
| Dell Latitude 5521, VMD enabled | Pending | Pending | Pending | Pending |
| HP, record model | Pending | Pending | Pending | Pending |
| Lenovo, record model | Pending | Pending | Pending | Pending |

1. Run the USB checks below. Verify that the boot drive is excluded. On a machine with
   two lab disks, change targets and check the size and identity on Confirm. Cancel before
   erasing. Verify a too-small disk and an invalid image index both stop before DiskPart.
2. Deploy the intended image to the approved disk. Check storage and network in Windows,
   Device Manager, required applications and the final deployment log after reboot.
3. On the admin PC, service a copy of a multi-edition ESD. Verify edition names and indexes,
   progress through compression, and rollback. Repeat with an inapplicable package and
   verify the image hash and last successful update date stay unchanged.
4. In VMware, verify that a powered-off VM with two branches selects its configured disk
   even if another branch has a later timestamp. Without a readable VMX, verify ambiguous
   selection stops before conversion.

## 1. USB stick (offline)

| # | Test | Pass when |
|---|------|-----------|
| 1.1 | Build a stick on the Media tab | Build ends with "USB media ready" and the boot key line; `config\secrets` is not on the DEPLOY partition |
| 1.1b | Media tab with a USB stick, a USB hard drive or SSD with files on it and the internal disk | **USB disk** lists only the stick (a stick of any size); `New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber <external drive>` stops at once with "Disk N is a USB hard drive with partitions on it, not a USB stick. Not erased." (or "an external USB drive...") and the drive is untouched; the build log shows the media type it read |
| 1.2 | Boot console-built media on the 5521 (F12) | Verify the test disk before booting. WinPE skips the media password. Several templates show a choice. One fully configured template with an unambiguous disk starts a 10-second countdown. |
| 1.3 | Password-protected build, Ctrl+C at the password window | WinPE restarts; no command prompt |
| 1.4 | Deploy wizard when input is required | The SSD shows (Intel RST/VMD driver), the USB stick is not offered as the target disk |
| 1.4a | Deploy wizard on a PC with one internal disk, then on the Confirm page | The **Name and disk** step shows the disk as text (no drop-down); Confirm lists one line per item with no scroll bar and the ERASE line in red |
| 1.5 | Domain template | "Join account ... signed in" in Deploy.log, or a clear refusal **before** the disk is erased |
| 1.6 | Copy logs and Command prompt in the wizard | A `Logs\<serial>-<date>` folder appears on the stick; cmd opens |
| 1.7 | Full deploy | Progress window shows percent for apply and drivers; no clipped text; PC restarts into Windows, not WinPE |
| 1.8 | First boot | PC is in the domain, apps and tasks ran (`C:\Windows\Temp\Task-*.log`), clock right |
| 1.9 | Build media, boot it | WinPE asks for no password at start; template passwords typed in the editor: no Passwords page, `Deploy.log` says "encrypted password(s) decrypted"; the PC joins the domain; the template on the DEPLOY partition shows only `aes256:...` |
| 1.10 | Update the stick in place (Media tab) after changing one template | Only the changed files are copied, it is much faster than a full build, and the stick still deploys |
| 1.11 | USB copy speed | Note the MB/s the build prints for the image |
| 1.11b | Driver packs as one file each | The build's "Packing each driver pack into one file" step lists the packs (a second build says "packed before"); `Drivers\<maker>\<model>.wim` is on the DEPLOY partition, not the folder; the build prints a `Small files` MB/s line; a deploy shows "Unpacking drivers" then "Injecting drivers", and `W:\_ImagingDrivers` is gone afterwards |
| 1.12 | Pick the stick in the boot menu in legacy BIOS (CSM) mode | It does not boot (no legacy boot code); in UEFI mode it boots |
| 1.13 | Stick built with an online app (they always go on the stick), deployed with the network cable out | The build's Downloading online applications step lists the apps; `FirstBoot.log` says the installer "is already in the folder; not downloaded" and the apps install |
| 1.14 | Tool version on the stick | The console header shows the version; the WinPE wizard shows the same one at the bottom of its left band and `Deploy.log` starts with "Imaging tool version"; plugging in a stick built before an update makes the Media tab's title band say "built with version ...", and Home's **Update the stick** updates it with the templates and driver packs it already holds (after the confirmation) |
| 1.14b | Change the share password on Deploy Settings, Save, plug in a stick built before | The button is green and its tooltip says the stick was built before the Deploy Settings changed; a click updates it and the button goes back to normal |
| 1.15 | Full screen, no console, logo background | While WinPE starts, the background is dark graphite with the disk logo and "Deploy Windows" (not plain blue); after any configured password prompt, the wizard and the progress window fill the screen with no black console behind them; Command prompt and What happened open over them; after a deploy that stays in WinPE (or fails), closing the progress window shows the console with a command prompt |
| 1.16 | On another PC, console content root = the server share; Media tab, **WinPE only**, Build media | The build has no content copy step and ends with "content from \\SERVER\Share at deploy"; DEPLOY holds only `network-stick.json`, `tool-version.json` (no `Images`); booted with a cable, `Deploy.log` says the stick "is WinPE only" and "Using network content at Z:\", every template on the share is offered; without a cable one line says the stick loads from the share and to plug one in |
| 1.17 | Stick whose image was cut short (copy a `.wim` by hand and stop it halfway, or truncate a test copy) | Picking the template shows "The image can't be used: the image file is incomplete ..." and Deploy.log has the "Image check" line; nothing is erased. With the whole image, Deploy.log says "Image check, <name> index N: header, ... checksums of 3 of N chunks match" within seconds |
| 1.18 | PC with two identical disks that report no serial number (RAID/VMD volumes, or two lab disks of one model) | The Name and disk page preselects no disk and says they look the same; Next asks to pick one; the deploy opens the wizard instead of counting down; a reimage from the console waits in the wizard, and its Dashboard status says "Waiting for the operator: disks ... look the same, pick the disk at this PC" |
| 1.19 | Erase this PC, then pull one internal disk (or a USB-to-SATA disk standing in) before ticking the confirmation | The erase stops with "Disk N is missing ... Nothing was erased"; with every disk in place it erases and the report lists them |
| 1.21 | Deploy wizard: pick disk 1 on the Name and disk step, then pull that disk (or a USB-to-SATA disk standing in) before Confirm | The deploy stops with "Disk 1 was picked, but ... Nothing was erased"; no other disk is touched |
| 1.22 | Deploy wizard: **Cancel** | Nothing is erased; WinPE says "Deployment cancelled" and opens a command prompt; the PC does not restart by itself |
| 1.23 | Deploy, then on the new PC run `reagentc /info` | Windows RE status Enabled, location on the Recovery partition (partition 4); with an image captured before this change the Dashboard shows "No Windows Recovery in the image" |

## 2. Network (LAN share)

| # | Test | Pass when |
|---|------|-----------|
| 2.1 | WinPE-only stick reaching the share | Console-built media maps the share with the saved account without a password prompt. |
| 2.3 | Dashboard | Each PC shows live progress, then the post-deploy checks |
| 2.3a | Dashboard with USB deploys, no network share set | Deploy a PC from the stick with no network, then plug the stick into the console PC with the Dashboard open: the PC appears within 10 s (state Succeeded, "applications install at first boot"), its log shows under its Dashboard row, and the stick's `Status` folder is empty |
| 2.3b | Dashboard with USB deploys, network share set (Domain Computers can write to its `Status` folder) | The PC shows live from WinPE, then first boot (apps, checks) until "Deployment complete"; unplug the network cable in WinPE before the deploy and the status goes to the stick instead (2.3a) |
| 2.4 | With a share already open on a lab PC, test a dedicated test account and then the correct saved credentials in Deploy Settings | A rejected password cannot produce success from the open connection. The mapping survives. A successful write leaves no test file. Check the separate computer permissions result against the server's share and Status folder rules. Confirm reporting after first boot. |
| 2.5 | Computers tab: open it, type part of a name or IP in **Search name or IP** | Only the PCs whose agent checks in are listed (no Active Directory, no Search button) with IP, OU, OS, model, last seen; the Agent column says the version and last check-in; typing narrows the list |
| 2.6 | Reimage with no network boot image yet | The confirmation says it is built first; a "Building the network boot image" card in the Progress window, then the reimage in each PC's Reimage column; `Boot\boot.wim`, `boot.json`, `tool-version.json` and `Deploy-WinPE.iso` on the content root; after updating the console or saving Deploy Settings, the next Reimage rebuilds it first |
| 2.7 | Reimage one running PC (BitLocker on) | It restarts into WinPE with no recovery key prompt, deploys without questions, is named by the template, keeps its OU, restarts into Windows; the Dashboard shows it |
| 2.8 | Reimage a listed PC that is off | It is left as it was; the Reimage window says its agent is not checking in |
| 2.10 | Reimage notice on a PC with someone signed in | A window shows the countdown with **Reboot now** and **Close**; Reboot now restarts at once |
| 2.11 | Deploy a PC from the share (new stick or network boot image), wait 5 min | Task `ImagingTool\Agent` is running; `Status\Agents\<serial>.json` appears; the Computers tab's Agent column says "v1.x, seen just now" or "seen x min ago", the Dashboard's Last seen too |
| 2.12 | Block WinRM and file sharing on that PC (firewall), Reimage; then stop its agent task and Reimage again | First the reimage goes through the agent: notice, restart into WinPE, deploy, back on the Dashboard. Then Reimage refuses it: no agent checking in |
| 2.13 | Reinstall agent on a listed PC | The row ends "Checked in from <IP>"; the Agent column fills in |
| 2.13b | On a PC imaged before the agent (not listed), run `\\server\share\Agent\Install-Agent.cmd` as administrator | "Done: <PC> checked in"; the PC appears on the Computers tab |
| 2.13c | Reimage a laptop on Wi-Fi only through its agent, then again with a cable | First: "on Wi-Fi only", the PC does not restart. Then: WinPE maps the share (Deploy.log "Network: ..." and "Using network content at Z:\ (...)") |
| 2.14 | Copy an old `job.json` back into `Status\Agents\Jobs\<serial>` after the reimage | The agent refuses it ("made for an earlier install"), nothing restarts |
| 2.16 | Dashboard: click each count box, then History | The list shows only those PCs, the box is outlined; PCs listed shows them all again |
| 2.17 | Start a deploy, switch to another tab (or another window) until it ends | A Windows notification "<PC> is ready" (or "not ready", "failed"), the taskbar button flashes; clicking the notification opens the Dashboard on that PC |
| 2.18 | Deploy a PC with an app that fails (agent on), wait an hour | `ImagingAgent.log` has "Retry 1 of 3 by the agent"; once it installs, the Dashboard row and `DeployResult.txt` say Ready, BitLocker stays OK if a first-logon task turned it on; no `ImagingTool\RetryApps` task on that PC |
| 2.19 | After updating the console, open the Computers tab with a PC whose agent is from the previous version (but has automatic updates) | The Agent column says "v1.x updating, ...", then "v1.y, seen ..." within a few minutes; `ImagingAgent.log` says "Agent updated from ... to ..." and the agent checks in again |
| 2.20 | Turn a PC with the agent off for over a day, open the Dashboard | A line above the list names it ("have not checked in for over a day") |
| 2.25 | Deploy Settings, Network share and account: on a PC with the network's Group Policy wired profile, tick **Wired sign-in** and save (the line under it names the RADIUS server), rebuild the WinPE-only stick, deploy on a bench port where WinPE got a restricted address before | Deploy.log: "Network sign-in on Ethernet as ...: trusted profile added, account set", "Network sign-in succeeded", "Network after sign-in:" with a normal address, then "Using network content at Z:\" |
| 2.26 | Same, with a wrong password for the account | Deploy.log: "Network sign-in did not succeed ..."; the deploy goes on and fails on the share as before (no hang) |
| 2.27 | Deploy Settings: a share account whose password has a `"` or ends with `\`; build the stick and deploy | WinPE maps the share; **Test** on Deploy Settings connects too |
| 2.28 | Deploy Settings: add a site copy (another server's share and its network), Save, **Copy now** | Task `\ImagingTool\SiteCopy` exists (daily 22:00); the line under the box says "copying", then "up to date at ..." on reopening the page; the site share has `Images`, `Drivers`, `Applications` |
| 2.29 | Deploy a PC on that site's network (WinPE-only stick or reimage) | Deploy.log: "Site copy at Y:\", "From the site copy: Images\...", the driver pack and apps too; the apply is as fast as a local deploy; the Dashboard shows the PC as usual |
| 2.30 | Same, with the site server off, then with a newer image on the content share not copied yet | First: "Site copy ... not reachable", the deploy goes on from the content share. Then: "The site copy of Images\... is not up to date", the image comes from the content share |

## 3. Features on the deployed PC

| # | Test | Pass when |
|---|------|-----------|
| 3.1 | BitLocker (TPM only) | Encrypted at first boot (used space, XTS-AES 256); the recovery key is backed up where the template says; with no backup possible, BitLocker stays off |
| 3.2 | Windows 11 on an older PC (ThinkPad X1 Yoga 1st gen, say) | No hardware check: the deploy goes through and Windows 11 starts and joins the domain |
| 3.3 | Passwords removed from unattend.xml | After the first logon (OOBE over), `C:\Windows\Panther\unattend.xml` shows `*removed*` for every password, `C:\Windows\Temp\FirstBoot.log` says "unattend.xml passwords: removed N from ...", and the `ImagingTool\ClearUnattend` task and `C:\ProgramData\ImagingTool\Clear-UnattendPasswords.ps1` are gone; OOBE still skipped the account page and the domain join worked |
| 3.4 | End-of-deploy result | `C:\Windows\Temp\DeployResult.txt` says Ready (or what failed) with one line each for drivers, applications, tasks, domain join, BitLocker and total time; the Dashboard's Result column and details say the same |
| 3.5 | FIRSTLOGON task on a PC whose first boot does not finish (stop the `ImagingTool\FirstBoot` task in Task Scheduler, sign in, wait 2 hours) | The task does not run; `C:\Windows\Temp\Task-<name>-<user>.log` says "Failed: not run, first boot had not finished after 2 hour(s)" |
| 3.6 | BitLocker on a PC where Windows 11 already started device encryption (protection off) | `FirstBoot.log` says it took over the encryption; `manage-bde -status C:` shows protection On with a TPM and a recovery password protector; the key is in AD and/or the share as `<name>_<serial>.txt` |
| 3.7 | Agent update from the console while one agent file is locked (open `ImagingAgent.psm1` in an editor that locks it) | The update job fails, the agent keeps running its old version with every file intact; once unlocked the next update works |
| 3.8 | Deploy a template with applications (Office among them) on a domain PC; watch the screen after Windows setup | "Just a moment" stays up while the applications install, then the logon screen; `FirstBoot.log` starts with "Started by the SetupComplete.cmd, before the logon screen" and every application is installed before anyone signs in |
| 3.9 | Same, and restart the PC by hand while an application installs | After the restart, the logon screen comes up; about 5 minutes later `FirstBoot.log` says "Started again by the first-boot task after a restart" and carries on after the last finished step |
| 3.10 | Template with Advanced > **Built-in Administrator** ticked, on a PC where it can't be enabled (rename or delete it by a POSTIMAGE task) | The Dashboard and `DeployResult.txt` show "Enable local Administrator: Failed"; after a restart it is not tried again and the restart limit is not given as the reason |
| 3.12 | Template with image **Windows 11 from Microsoft** (Pro, fr-CA), from a rebuilt stick, PC wired to a network with internet | Before the erase, `Deploy.log` names the file, build and size ("Windows from Microsoft: ..."); the progress window shows "Downloading Windows 11 Pro from Microsoft" then "Applying the image"; `Deploy.log` gives the download time and MB/s with "hash checked"; Windows starts in French with drivers, apps and the domain join as usual; no `C:\_ImagingDownload` folder is left. Unplug the network cable before the countdown: the deploy stops with "Nothing was erased" |
| 3.11 | PC from a maker with no pack in the library (Acer, ASUS, Surface...), with internet at first boot | It deploys and starts Windows (Intel VMD disk too: `Deploy.log` says how many WinPE drivers match this PC); `FirstBoot.log` says "Windows Update drivers: N of N installed" before the applications; Device Manager shows no unknown devices after the next restart |

## 4. Capture and image upkeep

| # | Test | Pass when |
|---|------|-----------|
| 4.1 | VMware disk file capture | Image in `Images`, VM and its snapshots unchanged |
| 4.1a | Check the disk page, sysprepped VM | Every line ticked; edition, version and size right; the capture reuses the check's copy (step says Reused) |
| 4.1b | Check the disk page, VM not sysprepped or still open | Cross on Sysprep has run or VM shut down, Next stays off |
| 4.1c | Capture progress window | Each step with its bar, the capture step shows a percent and the time left |
| 4.1d | Sysprep on each PC: capture a VM shut down with `shutdown /s /t 0`, not sysprepped | Check the disk passes with "Not sysprepped: each PC runs sysprep"; a VM shut down from the Start menu with Fast Startup gets a cross |
| 4.1e | Deploy that image to the Dell 5521, then an HP and a Lenovo | First start shows only the spinner (no logon screen, no message), restarts by itself, then setup, name, domain join, apps and tasks as usual; `C:\Windows\Temp\SysprepAtDeploy.log` ends with "Sysprep finished" |
| 4.1f | Same, with a Store app installed for one user only in the VM (or a Store-updated app with an optional package such as Microsoft.OneDrive.Photos) | Sysprep stops on it once (0x80073cf2), the package is removed for every user and sysprep runs again and finishes; with a missing Store the logon screen says sysprep failed |
| 4.3 | Update image (it always looks for the latest cumulative update) | The image's Status column shows "Downloading the latest cumulative update" with the KB, the `.msu` lands in `Updates`, then a new version in the Images tab, old one under Versions; with no internet it fails before touching the image and says to download the `.msu` by hand; run it again right after: nothing is downloaded, every step says "Image already up to date" and no new version appears; with the internet unplugged and the image already holding the last downloaded update, every step says "Catalog unreachable, used cached info", never "up to date" |
| 4.4 | Roll back a version | Templates deploy the older image |
| 4.5 | Capture with compression **Smallest (.esd)** | The capture shows a "Compressing to the smallest size" step and logs the .esd size (about 70-80 % of Maximum); the Images tab lists `Name.esd`; a stick with it deploys normally; Update image works on it |
| 4.6 | Two consoles on the same share: start Update image on one, then Update image (or Versions > Roll back) on the same image from the other | The second console shows a message "<image> is being changed: Update image on <PC> (<user>) since ..." and starts nothing; another image updates fine; when the first job ends `Images\<name>.lock` is gone |

## 5. Console pages

| # | Test | Pass when |
|---|------|-----------|
| 5.1 | Right-click a row on each tab (Images, Driver Library, Apps and Tasks, Templates, Computers, Dashboard) | The menu is about the row under the mouse; entries that do not apply are greyed out; Delete removes a row (after asking) on Driver Library, Apps and Tasks, Templates and Dashboard |
| 5.2 | Driver Library: change a cell, press Enter, close and reopen the console | The change is still there (saved without a Save button) |
| 5.3 | Driver Library: **Add a driver pack...**, From Dell, HP or Lenovo: type `Latitude 5521`, Search, Download; then One I already have, with a folder, then with a .cab | The pack downloads in its row; the import checks the model and source in one red line; both packs appear in the library |
| 5.4 | Make the console window small on Media and Deploy Settings | **Erase and build...** (or **Update USB**) and **Save** stay visible at the top right; the rest scrolls |
| 5.5 | Point at the (i) beside each page's title | The details show in a wrapped tooltip; no how-to line sits under the titles |
| 5.9 | Right-click a PC on the Computers tab: **Deploy history**; then on the Dashboard, right-click the same PC > **Deploy history** | Both open the same Details window, which lists every deployment of that PC, newest first; **Copy all** puts them on the clipboard |
| 5.12 | Template Advanced page: **Add language packs** `en-US` with `LanguagePacks\en-US\*.cab` for the image's build; deploy | The deploy log lists each .cab added; Windows offers English in Settings > Language |
| 5.14 | Computers tab: double-click a PC with an agent, type `Chrome` in Search, **Copy list** | The PC's apps with version and publisher, narrowed to Chrome; the copy pastes into Excel |
| 5.18 | Deploy a template to a PC whose disk is smaller than the image (or a VM with a 30 GB disk and a 28 GB image) | The wizard stops with "The disk is ... but this image needs at least ...", nothing erased; on a 4 GB PC the summary shows the memory warning only when it reports under 3.5 GB |
| 5.21 | Images tab with an image captured or updated more than 45 days ago | **Last updated** says "N days old: update it" in orange; after Update image... it is back to normal |
| 5.22 | Computers tab: right-click a column header, untick **IP address** and **Agent**; close and reopen the console | Those columns stay hidden; ticking them brings them back; Name cannot be hidden |
| 5.23 | Computers tab: right-click with no PC selected, **Reimage...** | Nothing happens (no pop-up) |
| 5.24 | Deploy Settings | Two cards: Content root and Network share and account (with wired sign-in); a click on a title opens or folds that card; Save stays at the top right |
| 5.25 | WinPE wizard, first page | **Erase this PC...** is in red, set apart to the right of Command prompt and Copy logs, not touching Back |
| 5.27 | Media tab open, plug in a USB stick, then pull it out; install the ADK while the console runs, open another tab and come back to Media | The USB disk list adds then drops the stick within 5 seconds, with the picked stick kept; the ADK line goes away once it is installed |
| 5.28 | Finish a deploy with the console on another tab | A notification shows and the taskbar button flashes |
| 5.26 | Deploy a Dell, HP or Lenovo model that has no pack in the library, then open the Driver Library | A **Not in library (1 PC)** row at the top; within a minute its pack downloads in that row and the row becomes a normal library row; an HP Pavilion stays Not in library, and right-click **No pack needed** removes it |
| 5.29 | Update a stick built before, with one driver pack folder in the content root made unreadable (Properties > Security > Deny List folder contents for your account) | The build warns that the folder could not be read and deletes nothing from the stick; remove the Deny and the next update works normally |
