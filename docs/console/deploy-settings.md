# Deploy Settings tab

[Back to the README](../../README.md)

One card, one line per setting; point at the (i) beside a setting's name for what it does. The **RADIUS servers**
and **Root CA** boxes only show while wired sign-in is ticked. **Save** is at the top right of the tab, always visible. Save refuses
the example values (`\\deploy-server`, `DOMAIN\...`), a share not written `\\server\share` and an account not
written `DOMAIN\user` or `user@domain`. After a change WinPE reads (share, account, password, wired sign-in),
the Media tab says so for a stick built before it; **Update USB** updates it.

## Content root

The folder this console works on: a local folder, the USB `DEPLOY` volume or the share (it used to sit in the
top bar). **Change...** picks another one and applies at once, without **Save** (it is kept in the console's own
`console.json`); a new folder gets the content folders. **Open** shows it in File Explorer.

## Network share and account

The lines under the content root are the server, the account and the wired network:

- **Content share**: the content root on your server, left empty for USB sticks only. The Computers tab and the
  network boot image need it; with a share, every PC, USB ones too, reports to its `Status` folder for the
  Dashboard.
- **Account** is the account WinPE uses to access the share. The console encrypts the password in
  `deploy-settings.json`. Re-enter it after changing the share path or username. For guest access, leave the
  account blank.
- **Test connection** uses a separate Windows network session for the supplied account. It leaves existing
  drive mappings alone. With a blank account the test checks the current PC's access, which may use an
  existing connection. Only a test with an account checks the supplied credentials.
- The test creates a temporary file in `Status` and deletes it on close. It checks the share and folder
  permission rules without changing them. After first boot, PCs use their computer accounts. Check that
  Domain Computers has **Change** on the share and **Modify** on `Status`, inherited by files and subfolders.
  Deny rules, custom groups or unreadable permissions can require a manual review. A warning about computer
  access can appear even when the account test passes. Confirm effective access with a deployed PC.
  The share test does not test wired authentication.
- **Wired network sign-in (802.1X)**: for switch ports that only let a PC through once it signs in (Windows
  does it with a Group Policy wired profile; a PC in WinPE gets a restricted address where only DNS answers).
  WinPE starts Wired AutoConfig (`WinPE-Dot3Svc`, in every boot image), signs in with the account above
  (PEAP with MS-CHAP v2), renews DHCP, then maps the share. Enter the exact **RADIUS servers** DNS names and the
  trusted **Root CA**'s 40-digit certificate thumbprint. The build puts that CA in the boot image (WinPE has almost no
  root certificates of its own): from `config/wired-root.cer` in the content root when it is there, otherwise from
  the building PC's Trusted Root certificates (a domain PC already has the enterprise CA). If neither has it, the
  build stops and says so. The certificate must match the thumbprint.
  If both fields are empty, WinPE cannot verify the server. An impostor could collect sign-in responses.
  The console warns before saving this configuration and defaults to **No**. Use this only for a network
  that explicitly requires it. Providing only one field blocks saving. Wired sign-in requires a share and
  an account with a password. Save the settings and rebuild existing boot media before
  using it on ports that require 802.1X. `Deploy.log` shows the sign-in results.

Removed on 2026-12-12 to keep the page short: **PCs at once** (no limit now), **Ignore devices** for the driver
check (a driver problem is only a warning), mail messages, and **Versions to keep**: each image keeps its
newest 2 earlier versions (see [Image versions and rollback](images.md#image-versions-and-rollback)). The Teams
message when a deploy fails was removed on 2026-12-14; the console still shows a Windows notification when a
deploy ends (see [Dashboard](dashboard.md)).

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
