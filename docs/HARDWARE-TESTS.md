# Hardware test checklist

Everything below passes the Windows CI tests, but CI has no real WinPE, USB stick, network or laptop.
Work through it in this order: each step needs the ones before it. When one fails, use **Copy logs** in WinPE
and send the log.

Test PC used so far: Dell Latitude 5521 (Intel VMD on). Add a second maker (HP or Lenovo) when you can.

## v1.0 pass (do this first)

The must-pass list for v1.0. Run it on **one Dell and one HP**, with the stick and the network boot image
built from the same `main` (download it fresh). Tick each line for both PCs; the numbers point to the full
test further down. When a line fails, stop, use **Copy logs** (WinPE) or send `C:\Windows\Temp\FirstBoot.log`
and `DeployResult.txt` (Windows), and note which line failed.

| Step | What to do | Pass when | Full test |
|------|------------|-----------|-----------|
| 1 | Download `main`, open the console, Media tab: build a USB stick with a WinPE password | "USB media ready"; the console header and the WinPE wizard show the same version | 1.1, 1.14 |
| 2 | Boot the PC from the stick, deploy a domain answer file with apps and tasks | The internal disk is the target (not the stick); "Join account ... signed in" before the erase; PC restarts into Windows, not WinPE | 1.2-1.5, 1.7 |
| 3 | Wait for first boot to finish | PC is in the domain; apps installed and tasks ran (`FirstBoot.log`, `Task-*.log`); `DeployResult.txt` says Ready | 1.8, 3.4 |
| 4 | Dashboard on the console PC | The PC shows with Result Ready (live if the network share is set, or after plugging the stick back in) | 2.3a or 2.3b, 3.4 |
| 5 | Network deploy: Media tab, **WinPE only** stick (content root = the server share), boot it with a cable, deploy | "Using network content at Z:\"; the same results as steps 2-4 | 1.16, 2.1 |
| 6 | Computers tab: Search, find the PC | It is listed with OU and OS; the Agent column fills in within a few minutes | 2.5, 2.11 |
| 7 | Computers tab: **Reimage...** that PC (the network boot image is built first if needed) | It restarts into WinPE by itself, deploys with no questions, keeps its OU, comes back in the domain; the Dashboard shows Ready | 2.6, 2.7 |

All 7 steps green on both PCs = v1.0. Everything below is extra and does not hold v1.0 back.

## 1. USB stick (offline)

| # | Test | Pass when |
|---|------|-----------|
| 1.1 | Build a stick on the Media tab with a WinPE password | Build ends with "USB media ready" and the boot key line; `config\secrets` is not on the DEPLOY partition |
| 1.1b | Media tab with a USB stick, a USB hard drive or SSD of 150 GB or more and the internal disk | **USB disk** lists only the stick; `New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber <big drive>` stops at once with "Disk N is ... GB, too big for a USB stick (150 GB or more). Not erased." and the drive is untouched |
| 1.2 | Boot the 5521 from it (F12) | WinPE asks for the password first; a wrong one says "tries left"; Shut down turns the PC off |
| 1.3 | Ctrl+C at the password window | WinPE restarts; no command prompt |
| 1.4 | Right password, deploy wizard | The SSD shows (Intel RST/VMD driver), the USB stick is not offered as the target disk |
| 1.4a | Deploy wizard on a PC with one internal disk, then on the Confirm page | The **Name and disk** step shows the disk as text (no drop-down); Confirm lists one line per item with no scroll bar and the ERASE line in red |
| 1.5 | Domain answer file | "Join account ... signed in" in Deploy.log, or a clear refusal **before** the disk is erased |
| 1.6 | Copy logs and Command prompt in the wizard | A `Logs\<serial>-<date>` folder appears on the stick; cmd opens |
| 1.7 | Full deploy | Progress window shows percent for apply and drivers; no clipped text; PC restarts into Windows, not WinPE |
| 1.8 | First boot | PC is in the domain, apps and tasks ran (`C:\Windows\Temp\Task-*.log`), clock right |
| 1.9 | Build media with the WinPE password box empty | One red line asks for it and nothing is erased; with it, answer file passwords typed in the editor: no Passwords page, `Deploy.log` says "encrypted password(s) decrypted"; the PC joins the domain; the answer file on the DEPLOY partition shows only `aes256:...` |
| 1.10 | Update the stick in place (Media tab) after changing one answer file | Only the changed files are copied, it is much faster than a full build, and the stick still deploys |
| 1.11 | USB copy speed | Note the MB/s the build prints for the image |
| 1.11b | Driver packs as one file each | The build's "Packing each driver pack into one file" step lists the packs (a second build says "packed before"); `Drivers\<maker>\<model>.wim` is on the DEPLOY partition, not the folder; the build prints a `Small files` MB/s line; a deploy shows "Unpacking drivers" then "Injecting drivers", and `W:\_ImagingDrivers` is gone afterwards |
| 1.12 | Pick the stick in the boot menu in legacy BIOS (CSM) mode | It does not boot (no legacy boot code); in UEFI mode it boots |
| 1.13 | Stick built with an online app (they always go on the stick), deployed with the network cable out | The build's Downloading online applications step lists the apps; `FirstBoot.log` says the installer "is already in the folder; not downloaded" and the apps install |
| 1.14 | Tool version on the stick | The console header shows the version; the WinPE wizard shows the same one at the bottom of its left band and `Deploy.log` starts with "Imaging tool version"; plugging in a stick built before an update turns the Media tab's **Check / Update the stick** button blue with "built with version ..." in the status line, and a click starts the update of that stick with the answer files and driver packs it already holds (after the confirmation) |
| 1.14b | Change the share password on Deploy Settings, Save, plug in a stick built before | The status line says the stick was built before the Deploy Settings changed and the button is blue; a click updates it and the button goes back to normal |
| 1.15 | Full screen, no console, logo background | While WinPE starts, the background is dark blue with the logo and "Deploy Windows" (not plain blue); after the WinPE password, the wizard and the progress window fill the screen with no black console behind them; Command prompt and View log open over them; after a deploy that stays in WinPE (or fails), closing the progress window shows the console with a command prompt |
| 1.16 | On another PC, console content root = the server share; Media tab, **WinPE only**, Build media | The build has no content copy step and ends with "content from \\SERVER\Share at deploy"; DEPLOY holds only `network-stick.json`, `tool-version.json` (no `Images`); booted with a cable, `Deploy.log` says the stick "is WinPE only" and "Using network content at Z:\", every answer file on the share is offered; without a cable one line says the stick loads from the share and to plug one in |

## 2. Network (LAN share)

| # | Test | Pass when |
|---|------|-----------|
| 2.1 | WinPE-only stick reaching the share | WinPE maps the share (share password decrypted with the answer file key from boot.wim or the WinPE password vault) |
| 2.3 | Dashboard | Each PC shows live progress, then the post-deploy checks |
| 2.3a | Dashboard with USB deploys, no network share set | Deploy a PC from the stick with no network, then plug the stick into the console PC with the Dashboard open: the PC appears within 10 s (state Succeeded, "applications install at first boot"), its log shows under its Dashboard row, and the stick's `Status` folder is empty |
| 2.3b | Dashboard with USB deploys, network share set (Domain Computers can write to its `Status` folder) | The PC shows live from WinPE, then first boot (apps, checks) until "Deployment complete"; unplug the network cable in WinPE before the deploy and the status goes to the stick instead (2.3a) |
| 2.4 | Deploy Settings: Network share, your AD account and password, **Test connection** | Green "Connected as ... The Dashboard folder ... can be written"; a wrong password gives one red line "wrong user name or password"; `deploy-settings.json` shows only `aes256:...` for the password, and ISO boot still maps the share |
| 2.5 | Computers tab: open it, Search | It connects by itself with the Deploy Settings account and domain controller (there is no Connect box); the domain's computers are listed with OU, OS, last logon; the Agent column says the version and last check-in for PCs with an agent, **None, PC online** for PCs that are on with WinRM or file sharing |
| 2.6 | Reimage with no network boot image yet | The confirmation says it is built first; a "Building the network boot image" card in the Progress window, then the reimage in each PC's Reimage column; `Boot\boot.wim`, `boot.json`, `tool-version.json` and `Deploy-WinPE.iso` on the content root; after updating the console or saving Deploy Settings, the next Reimage rebuilds it first |
| 2.7 | Reimage one running PC (BitLocker on) | It restarts into WinPE with no recovery key prompt, deploys without questions, is named by the answer file, keeps its OU, restarts into Windows; the Dashboard shows it |
| 2.8 | Reimage a PC that is on with no agent, and one that is off with no agent | The first gets the agent (its Agent column shows the install), checks in, then restarts into WinPE and deploys; the second is left as it was, with one line saying no agent checks in |
| 2.8a | Search `NAME 10.1.2.34` for a PC whose DNS record is old | The row shows the PC at the typed IP; Install agent reaches it there |
| 2.8c | Search the whole domain (no name) | The list shows at once with **None, checking...** for PCs with no agent; that and the IP fill in a few seconds later; a PC with two addresses in DNS (`Resolve-DnsName NAME`) shows the one that answers, the same on every Search |

| 2.9 | Search the IP of a laptop that is not in the domain | No row; the status line says it is not a computer in Active Directory, reimage it from the USB stick |
| 2.10 | Reimage notice on a PC with someone signed in | A window shows the countdown with **Reboot now** and **Close**; Reboot now restarts at once |
| 2.11 | Deploy a PC from the share (new stick or network boot image), wait 5 min | Task `ImagingTool\Agent` is running; `Status\Agents\<serial>.json` appears; the Computers tab's Agent column says "v1.x, seen just now" or "seen x min ago", the Dashboard's Last seen too |
| 2.12 | Block WinRM and file sharing on that PC (firewall), Search, Reimage; then stop its agent task and Reimage again | First the reimage goes through the agent: notice, restart into WinPE, deploy, back on the Dashboard. Then Reimage refuses it: no agent checking in |
| 2.13 | Install agent on a PC imaged before the agent | The row ends "Checked in from <IP>"; the Agent column fills in |
| 2.13b | On a PC the console cannot reach, run `\\server\share\Agent\Install-Agent.cmd` as administrator | "Done: <PC> checked in"; the Agent column fills in |
| 2.13c | Reimage a laptop on Wi-Fi only through its agent, then again with a cable | First: "on Wi-Fi only", the PC does not restart. Then: WinPE maps the share (Deploy.log "Network: ..." and "Using network content at Z:\ (...)") |
| 2.14 | Copy an old `job.json` back into `Status\Agents\Jobs\<serial>` after the reimage | The agent refuses it ("made for an earlier install"), nothing restarts |
| 2.15 | A PC whose app failed at first boot (agent installed with this version): Computers tab, right-click it, **On the PC** > **Install an app...**, pick that app | Within a minute the details show "Agent job: installapps Running", then Done; the app's line turns green, Result says Ready (or the next problem), and the log has "Agent: <app> installed" |
| 2.16 | Dashboard: click each count box, then History | The list shows only those PCs, the box is outlined; PCs listed shows them all again |
| 2.17 | Start a deploy, switch to another tab (or another window) until it ends | A Windows notification "<PC> is ready" (or "not ready", "failed"), the taskbar button flashes; clicking the notification opens the Dashboard on that PC |
| 2.18 | Deploy a PC with an app that fails (agent on), wait an hour | `ImagingAgent.log` has "Retry 1 of 3 by the agent"; once it installs, the Dashboard row and `DeployResult.txt` say Ready, BitLocker stays OK if a first-logon task turned it on; no `ImagingTool\RetryApps` task on that PC |
| 2.19 | After updating the console, open the Computers tab with a PC whose agent is from the previous version (but has automatic updates) | The Agent column says "v1.x updating, ...", then "v1.y, seen ..." within a few minutes; `ImagingAgent.log` says "Agent updated from ... to ..." and the agent checks in again |
| 2.20 | Turn a PC with the agent off for over a day, open the Dashboard | A line above the list names it ("have not checked in for over a day") |
| 2.25 | Deploy Settings, More settings: enable **Wired network sign-in**, enter the matching RADIUS names and CA thumbprint, save, rebuild the WinPE-only stick, deploy on a bench port where WinPE got a restricted address before | Deploy.log: "Network sign-in on Ethernet as ...: trusted profile added, account set", "Network sign-in succeeded", "Network after sign-in:" with a normal address, then "Using network content at Z:\" |
| 2.26 | Same, with a wrong password for the account | Deploy.log: "Network sign-in did not succeed ..."; the deploy goes on and fails on the share as before (no hang) |

## 3. Features on the deployed PC

| # | Test | Pass when |
|---|------|-----------|
| 3.1 | BitLocker (TPM only) | Encrypted at first boot (used space, XTS-AES 256); the recovery key is backed up where the answer file says; with no backup possible, BitLocker stays off |
| 3.2 | Windows 11 on an older PC (ThinkPad X1 Yoga 1st gen, say) | No hardware check: the deploy goes through and Windows 11 starts and joins the domain |
| 3.3 | Passwords removed from unattend.xml | After the first logon (OOBE over), `C:\Windows\Panther\unattend.xml` shows `*removed*` for every password, `C:\Windows\Temp\FirstBoot.log` says "unattend.xml passwords: removed N from ...", and the `ImagingTool\ClearUnattend` task and `C:\ProgramData\ImagingTool\Clear-UnattendPasswords.ps1` are gone; OOBE still skipped the account page and the domain join worked |
| 3.4 | End-of-deploy result | `C:\Windows\Temp\DeployResult.txt` says Ready (or what failed) with one line each for drivers, applications, tasks, domain join, BitLocker and total time; the Dashboard's Result column and details say the same |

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
| 4.3 | Update image (it always looks for the latest cumulative update) | The image's Status column shows "Downloading the latest cumulative update" with the KB, the `.msu` lands in `Updates`, then a new version in the Images tab, old one under Versions; with no internet it fails before touching the image and says to download the `.msu` by hand |
| 4.4 | Roll back a version | Answer files deploy the older image |
| 4.5 | Capture with compression **Smallest (.esd)** | The capture shows a "Compressing to the smallest size" step and logs the .esd size (about 70-80 % of Maximum); the Images tab lists `Name.esd`; a stick with it deploys normally; Update image works on it |

## 5. Console pages

| # | Test | Pass when |
|---|------|-----------|
| 5.1 | Right-click a row on each tab (Images, Driver Library, Apps and Tasks, Answer Files, Computers, Dashboard) | The menu is about the row under the mouse; entries that do not apply are greyed out; Delete removes a row (after asking) on Driver Library, Apps and Tasks, Answer Files and Dashboard |
| 5.2 | Driver Library: change a cell, press Enter, close and reopen the console | The change is still there (saved without a Save button) |
| 5.3 | Driver Library: **Add a pack...**, From Dell, HP or Lenovo: type `Latitude 5521`, Search, Download; then One I already have, with a folder, then with a .cab | The pack downloads in its row; the import checks the model and source in one red line; both packs appear in the library |
| 5.4 | Make the console window small on Media and Deploy Settings | **Build media** and **Save** stay visible at the bottom; the rest scrolls |
| 5.5 | Point at each page's intro (the line ending in ⓘ) | The details show in a wrapped tooltip |
| 5.6 | Computers tab with agents that checked in for 6 hours | **Health** shows the worst problem, or OK; on a PC whose last Windows update is over 45 days old it says "Updates behind" in orange; the tooltip has the disk, battery and last update |
| 5.8 | Reimage a PC whose old name was not its serial | Its new row has the serial name; the old row says **Renamed to ...: old account**; right-click **Delete old AD account...** removes it from AD |
| 5.9 | Right-click a PC on the Computers tab: **Look up** > **Deploy history**; then on the Dashboard, right-click the same PC > **Deploy history** | Both open the same Details window, which lists every deployment of that PC, newest first; **Copy all** puts them on the clipboard |
| 5.10 | Images > Versions > select a version > **Compare with current** | The image's row shows the steps; a Details window opens with the build, updates, apps and programs added or removed; comparing again is instant |
| 5.11 | Deploy Settings 4. More settings: Tell me **On this PC, and in Teams or by mail**, fill in Teams or mail, click **Send a test**, Save | The Teams channel or mailbox gets the test message |
| 5.12 | Answer file Advanced page: **Add language packs** `en-US` with `LanguagePacks\en-US\*.cab` for the image's build; deploy | The deploy log lists each .cab added; Windows offers English in Settings > Language |
| 5.13 | Computers tab, right-click a PC with BitLocker on: **Look up** > **BitLocker recovery key**; then **LAPS password** on a PC with LAPS | The key (its id matches the one on the PC's recovery screen) and the password show and are on the clipboard; an account without the rights gets a short reason |
| 5.14 | Computers tab: double-click a PC with an agent, type `Chrome` in Search, **Copy list**; then double-click a PC without an agent | The PC's apps with version and publisher, narrowed to Chrome; the copy pastes into Excel; the PC without an agent says it has no list |
| 5.15 | Right-click a PC: **On the PC** > **Install an app...** (pick Zoom), then **Restart...**, then **Rename...** | Zoom installs without a restart; the PC restarts after 2 minutes with the notice; the rename restarts it with the new name (on a domain PC: renamed, or a clear reason in the row) |
| 5.16 | Answer Files: right-click **Preview a deploy...**, pick a model in the catalog, then "Another HP model" | The model's pack, then the HP fallback; apps and tasks as in the answer file; a missing app is marked Problem |
| 5.17 | Media tab: plug in a stick built before, change an image, click **Check / Update the stick** | A Details window lists the image as older on the stick and offers to update it; after the update, Check says it matches |
| 5.18 | Deploy an answer file to a PC whose disk is smaller than the image (or a VM with a 30 GB disk and a 28 GB image) | The wizard stops with "The disk is ... but this image needs at least ...", nothing erased; on a 4 GB PC the summary shows the memory warning only when it reports under 3.5 GB |
| 5.19 | Right-click a PC: **On the PC** > **Run a task...**, pick a FIRSTBOOT task (for example one that writes a file) | The Agent column says the task succeeded; the file is there; `C:\ProgramData\ImagingTool\Agent\Logs\Task-<name>.log` has its output |
| 5.20 | Fill a test PC's C: to under 10 GB free, wait 5 minutes | Its **Health** says "C: N GB free" in orange; the tooltip says how much is free |
| 5.21 | Images tab with an image captured or updated more than 45 days ago | **Last updated** says "N days old: update it" in orange; after Update image... it is back to normal |
| 5.22 | Computers tab: right-click a column header, untick **Health** and **IP**; close and reopen the console | Those columns stay hidden; ticking them brings them back; Name cannot be hidden |
| 5.23 | Computers tab: right-click with no PC selected, **Reimage...** | The status bar says to select PCs first; no pop-up |
| 5.24 | Deploy Settings | Four sections; 4. More settings is folded (PCs at once, wired sign-in, checks, messages); a click on a title opens or folds that section; Save stays at the bottom |
| 5.25 | WinPE wizard, first page | **Erase this PC...** is in red, set apart to the right of Command prompt and Copy logs, not touching Back |
| 5.27 | Media tab open, plug in a USB stick, then pull it out; install the ADK while the console runs, open another tab and come back to Media | The USB disk list adds then drops the stick within 5 seconds, with the picked stick kept; the ADK line turns green with no button to click |
| 5.28 | Deploy Settings: Tell me **Nowhere**, Save, finish a deploy with the console on another tab; then **On this PC** | No notification and no flashing with Nowhere; with On this PC a notification shows and the taskbar button flashes; the Teams and mail boxes only show for the third choice |
| 5.26 | Deploy a Dell, HP or Lenovo model that has no pack in the library, then open the Driver Library | A **Not in library (1 PC)** row at the top; within a minute its pack downloads in that row and the row becomes a normal library row; an HP Pavilion stays Not in library, and right-click **No pack needed** removes it |
