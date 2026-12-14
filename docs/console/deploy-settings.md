# Deploy Settings tab

[Back to the README](../../README.md)

Three sections; click a section's title to fold it. **Save** is at the top right of the tab, always visible. Save refuses
the example values (`\\deploy-server`, `DOMAIN\...`), a share not written `\\server\share` and an account not
written `DOMAIN\user` or `user@domain`. After a change WinPE reads (share, account, password, wired sign-in),
the Media tab's **Check selected stick** button turns blue as **Update selected stick** for a stick built before it.

## Content root

The folder this console works on: a local folder, the USB `DEPLOY` volume or the share (it used to sit in the
top bar). **Change...** picks another one and applies at once, without **Save** (it is kept in the console's own
`console.json`); a new folder gets the content folders. **Open** shows it in File Explorer.

## 1. Network share and account

One card for the server, the account and the wired network:

- **Content share**: the content root on your server, left empty for USB sticks only. The Computers tab and the
  network boot image need it; with a share, every PC, USB ones too, reports to its `Status` folder for the
  Dashboard.
- **Account** (**User name** and **Password**): the account WinPE signs in with (Reinstall agent on the Computers tab uses it
  too): type its password in the console (saved encrypted in `deploy-settings.json`, like the templates'
  passwords, no password file) and click **Test connection** to check the sign-in and that the Dashboard's
  `Status` folder can be written.
- **Wired network sign-in (802.1X)**: for switch ports that only let a PC through once it signs in (Windows
  does it with a Group Policy wired profile; a PC in WinPE gets a restricted address where only DNS answers).
  WinPE starts Wired AutoConfig (`WinPE-Dot3Svc`, in every boot image), signs in with the account above
  (PEAP with MS-CHAP v2), renews DHCP, then maps the share. Enter the exact **RADIUS servers** DNS names and the
  trusted **Root CA**'s 40-digit certificate thumbprint. The build puts that CA in the boot image (WinPE has almost no
  root certificates of its own): from `config/wired-root.cer` in the content root when it is there, otherwise from
  the building PC's Trusted Root certificates (a domain PC already has the enterprise CA). If neither has it, the
  build stops and says so. The certificate must match the thumbprint.
  Leave both boxes empty to sign in without checking the server, the same as the network's Group Policy wired
  profile; filling only one of them is refused. Save the settings and rebuild existing boot media before
  using it on ports that require 802.1X. `Deploy.log` shows the sign-in results.

## 2. More settings

Folded by default.

- **Message when a deploy fails**: this console PC always shows a Windows notification and flashes its taskbar
  button when a deploy ends while the console is open and not showing the Dashboard; click it to open the
  Dashboard on that PC. Add a **Teams webhook** (a Workflows "Post to a channel when a webhook request is
  received" link) and each PC also sends one message to that channel when its deploy fails, is not ready or has
  warnings. The message is the first lines of `DeployResult.txt`: the PC, the verdict and one line per part.
  First boot sends it; a deploy that fails in WinPE sends its error from there. **Send a test** sends one from
  the console PC. A message that can't be sent is a line in the log, never a failed deploy.

Removed on 2026-12-12 to keep the page short: **PCs at once** (no limit now), **Ignore devices** for the driver
check (a driver problem is only a warning), mail messages, and **Versions to keep**: each image keeps its
newest 2 earlier versions (see [Image versions and rollback](images.md#image-versions-and-rollback)).

## The content root

Content root (USB `DEPLOY` partition or `\\server\Deploy`):

```
Images\        Win11-24H2-Enterprise.wim or .esd (+ .updates.json history)
               Previous\Win11-24H2-Enterprise_20261015-1430\  (earlier versions)
Updates\       .msu / .cab packages from the Microsoft Update Catalog
LanguagePacks\ fr-CA\*.cab, ...: language packs a template adds at deploy (Regional page)
Drivers\       Dell\Latitude 5440\...  HP\EliteBook 840 G9\...  Lenovo\ThinkPad T14 Gen 4\...
Templates\     Default.xml, W11-Office-FR.xml, ... (AnswerFiles\ before 2026-12-13)
Applications\  Zoom\app.json + installer, Teams\app.json + installer, ...
Tasks\         Set-Wallpaper\task.json + script.ps1, ... (scripts templates run)
config\        deploy-settings.json, driver-catalog.json, secrets\ (answer-key.txt)
Logs\          one log per deployed PC or capture; Erase\ the erase reports
Reports\       Drivers\<serial>.json: which drivers each deployed PC got (for the Driver Library)
Status\        <serial>.json + <serial>.log per PC, for the Dashboard
Boot\          boot.wim + boot.json: the network boot image
Reimage\       <serial>.json per PC waiting to be reimaged, Started\ for the ones WinPE took
```
