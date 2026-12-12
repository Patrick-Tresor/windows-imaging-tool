# Deploy Settings tab

[Back to the README](../../README.md)

Three sections; click a section's title to fold it. **Save** stays at the bottom of the tab. Save refuses
the example values (`\\deploy-server`, `DOMAIN\...`), a share not written `\\server\share` and an account not
written `DOMAIN\user` or `user@domain`. After a change WinPE reads (share, account, password, wired sign-in),
the Media tab's **Check selected stick** button turns blue as **Update selected stick** for a stick built before it.

## Content root

The folder this console works on: a local folder, the USB `DEPLOY` volume or the share (it used to sit in the
top bar). **Change...** picks another one and applies at once, without **Save** (it is kept in the console's own
`console.json`); a new folder gets the content folders. **Open** shows it in File Explorer.

## 1. Network share and account

One card for the server and the account:

- **Share**: the content root on your server, left empty for USB sticks only. The Computers tab and the
  network boot image need it; with a share, every PC, USB ones too, reports to its `Status` folder for the
  Dashboard.
- **Account** and **Password**: the account WinPE signs in with (Reinstall agent on the Computers tab uses it
  too): type its password in the console (saved encrypted in `deploy-settings.json`, like the answer files'
  passwords, no password file) and click **Test connection** to check the sign-in and that the Dashboard's
  `Status` folder can be written.

## 2. More settings

Folded by default: settings most sites never change.

- **PCs at once**: how many PCs may copy the image from the share at the same time (empty = no limit). The
  others wait their turn in WinPE (**Waiting for its turn** on the PC and the Dashboard), so a big batch does
  not overload the network; a turn held over 2 hours (a PC that lost power) is freed. USB deploys never wait.
- **Wired network sign-in (802.1X)**: for switch ports that only let a PC through once it signs in (Windows
  does it with a Group Policy wired profile; a PC in WinPE gets a restricted address where only DNS answers).
  WinPE starts Wired AutoConfig (`WinPE-Dot3Svc`, in every boot image), signs in with the section 1 account
  (PEAP with MS-CHAP v2), renews DHCP, then maps the share. Enter the exact RADIUS server DNS names and the
  trusted root CA's 40-digit certificate thumbprint. The build puts that CA in the boot image (WinPE has almost no
  root certificates of its own): from `config/wired-root.cer` in the content root when it is there, otherwise from
  the building PC's Trusted Root certificates (a domain PC already has the enterprise CA). If neither has it, the
  build stops and says so. The certificate must match the thumbprint.
  Leave both boxes empty to sign in without checking the server, the same as the network's Group Policy wired
  profile; filling only one of them is refused. Save the settings and rebuild existing boot media before
  using it on ports that require 802.1X. `Deploy.log` shows the sign-in results.
- **Earlier image versions**: **Versions to keep** is how many of the newest earlier versions each image keeps
  in `Images\Previous` (empty = keep them all). Older ones are deleted when a capture, update or rollback next
  replaces the image; versions an answer file is pinned to are never deleted (see
  [Image versions and rollback](images.md#image-versions-and-rollback)).
- **Checks after deploy**: they always run; only the devices to ignore are set here (see
  [Post-deploy checks](dashboard.md#post-deploy-checks)).
- **Message when a deploy ends**: one **Tell me** setting for every message about a finished deploy.
  **On this PC** (the default): a Windows notification and a flashing taskbar button while the console is
  open and not showing the Dashboard; click it to open the Dashboard on that PC. **Nowhere** turns that off
  (a choice of this console PC only, kept in `console.json`). **On this PC, and in Teams or by mail** also
  shows the boxes below: each PC sends one message to a Teams channel (a Workflows "Post to a
  channel when a webhook request is received" link) and/or by mail (a relay that takes mail from the PCs
  without a password, `server` or `server:587`), for **Problems only** (failed, not ready, warnings) or
  **Every deploy**. The message is the first lines of `DeployResult.txt`: the PC, the verdict and one line per
  part. First boot sends it; a deploy that fails in WinPE sends its error from there. **Send a test** sends
  one from the console PC. A message that can't be sent is a line in the log, never a failed deploy.

## The content root

Content root (USB `DEPLOY` partition or `\\server\Deploy`):

```
Images\        Win11-24H2-Enterprise.wim or .esd (+ .updates.json history)
               Previous\Win11-24H2-Enterprise_20261015-1430\  (earlier versions)
Updates\       .msu / .cab packages from the Microsoft Update Catalog
LanguagePacks\ fr-CA\*.cab, ...: language packs an answer file adds at deploy (Regional page)
Drivers\       Dell\Latitude 5440\...  HP\EliteBook 840 G9\...  Lenovo\ThinkPad T14 Gen 4\...
AnswerFiles\   Default.xml, W11-Office-FR.xml, ...
Applications\  Zoom\app.json + installer, Teams\app.json + installer, ...
Tasks\         Set-Wallpaper\task.json + script.ps1, ... (scripts answer files run)
config\        deploy-settings.json, driver-catalog.json, secrets\ (answer-key.txt)
Logs\          one log per deployed PC or capture; Erase\ the erase reports
Reports\       Drivers\<serial>.json: which drivers each deployed PC got (for the Driver Library)
Status\        <serial>.json + <serial>.log per PC, for the Dashboard; Slots\ for PCs at once
Boot\          boot.wim + boot.json: the network boot image
Reimage\       <serial>.json per PC waiting to be reimaged, Started\ for the ones WinPE took
```
