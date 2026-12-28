# Templates tab

[Back to the README](../../README.md)

Create, edit and check deployment profiles.
**New template...** and double-click (or right-click, **Edit...**) open the template editor, where every
setting is a form field: General, Image and disk, Applications (pick and order
them, or add a new installer), Windows settings, Computer name (with a live example),
Domain or workgroup, Tasks, BitLocker and Advanced (the product key, language packs and built-in
Administrator, which most templates leave empty). Passwords are typed into password
boxes and saved in the template, encrypted (see Passwords below). Right-click **Delete**
(or the Delete key) deletes one after asking. A red box under the list shows only while the selected
template has a problem.


A template (`Templates\<name>.xml`) is one deployment profile (it used to be called an answer file). Edit it in
the console; the format is documented in the commented
[config/templates/Default.xml](../../config/templates/Default.xml). It sets:

- **mode**: `Unattended` (the default: start after a 10 second countdown, a key
  pressed during it opens the wizard; with several templates only the template is
  asked) or `Interactive` (the wizard asks for the name, disk and applications,
  then Confirm).
- **image** and index (the first internal disk is always erased and partitioned again; drivers come from `Drivers`).
  Or **Windows 11 from Microsoft (downloaded at deploy)**, with an **Edition** (Pro, Education, Enterprise or Home):
  no golden image. After the disk is partitioned, the PC downloads the newest Windows 11 of that edition (about
  5 GB) from Microsoft's download servers, in the template's system language (English if Microsoft has none),
  checks its SHA-256 against Microsoft's catalog (the one the Media Creation Tool uses), applies it and deletes
  the download. Before anything is erased the deploy checks that the PC can reach Microsoft, so a PC with no
  internet in WinPE (or behind a proxy) stops with nothing erased. Each media build puts a copy of the catalog in
  the boot image, for a WinPE that can't read the live one. Drivers, applications, tasks and settings come from
  the template as for any image; nothing is copied to the stick for it.
- **applications** installed in order at first boot (see below).
- **product key**, **user information**, **regional** settings (time zone and
  locales such as `fr-CA`), and **Add language packs** (`fr-CA; en-US`): WinPE adds each language's `.cab`
  files from `LanguagePacks\<tag>\` (the language pack and its Features on Demand, for the image's Windows
  build, from Microsoft's Languages and Optional Features ISO) to Windows before first boot; the stick gets
  those folders. A language with no files there is a warning, not a failed deploy.
- **computer naming**: a WMI query (for example the serial from
  `Win32_SystemEnclosure`) with a prefix, a custom scheme like `A########`
  (`#` = random digit, `{SERIAL}` = BIOS serial), or ask the technician (the
  deploy wizard asks for the name; an unattended deploy uses the WMI value).
  The editor shows the name this PC would get as you type, with a note when it
  is cut to 15 characters, gets `PC-` added or the query returns nothing.
  When the query gives nothing or a maker's filler text (HP Pavilion laptops answer
  `Chassis Serial Number` for the case serial), the serial is found by itself: the first real one
  from the BIOS, the case, the product or the motherboard.
- **domain or workgroup**, with OU and join account.
- **tasks** by when they run: **After the image** (`POSTIMAGE`, in WinPE, `%OSDRIVE%` is the new Windows
  drive, `%DEPLOYROOT%` the content root), **First boot** (`FIRSTBOOT`, as SYSTEM after the
  applications), **First sign-in** (`FIRSTLOGON`, when the first user signs in). A task is a
  command or a script from the task library (`<task script="name">`).
- extra **shares** to map in WinPE, **options** (enable
  the built-in Administrator). The PC restarts into Windows when the deploy is
  done; the result screen in WinPE still has **Shut down**. (An older template
  with `<shutdown>` or `<reboot>false` keeps doing that until it is saved again.)
- **BitLocker** on the Windows drive at first boot (TPM only, XTS-AES 256, used
  space only), with the recovery key backed up to AD and/or a share first.

**BitLocker** needs a TPM that is on and ready, or it is skipped (see
`C:\Windows\Temp\FirstBoot.log`). Backing the recovery key up to Active
Directory needs a domain join and permission to write recovery information on
the computer object. Check the effective computer policy under **Windows Components >
BitLocker Drive Encryption > Operating System Drives > Choose how BitLocker-protected
operating system drives can be recovered**. Enable saving recovery information to
AD DS. When that policy has not reached the PC yet at first boot (it still gets
"Group Policy does not permit the storage of recovery information" after fetching
its policy), first boot allows the AD backup in the PC's own policy and tries
again; a policy that says no is left alone. Use one task to manage encryption
and confirm the matching recovery key ID in AD before handing over the PC.
A required backup failure stays in the deployment record even if a later task
turns on protection. A recovery key folder (`\\server\share\BitLocker`)
needs create and write permissions for computer accounts. Restrict read access to
recovery administrators and prevent computers from modifying other records.
The first file uses the computer name and optional serial. If that name exists,
first boot adds a unique suffix instead of overwriting the previous key. Match
the recovery key ID inside the file to the protector on the device. BitLocker always
stays off when no backup worked, so no PC is encrypted without a saved key.
There is no startup PIN: the TPM unlocks the drive. When Windows 11 already
started its own device encryption (protection off, key not saved anywhere),
first boot takes it over: recovery password, backup, TPM protector, then
protection on. Recovery key files are named `<PC name>_<serial>.txt`, or
`<PC name>.txt` when the firmware has no serial.

#### Windows on any PC, and the target disk

There is no Windows 11 hardware check: Windows is installed on any PC, whatever
its processor, TPM or Secure Boot state (DISM does not enforce the
requirements). Before anything is erased, the deploy checks only that the target disk can hold the
image (its size once applied, the boot and recovery partitions and 4 GB for Windows to start): a disk too
small stops the deploy with nothing erased. A disk that leaves less than 20 GB free, or less than 4 GB of
memory, is a warning in the summary and the log. Microsoft does not support Windows 11 on older PCs (Intel 7th
gen and earlier, such as a ThinkPad X1 Yoga 1st gen) and may not offer them
feature updates through Windows Update.

The target disk is the first internal disk (NVMe, then SATA), never the USB
stick or the disk holding the content (WinPE often numbers the stick disk 0).
A disk Windows reports as external media (a Thunderbolt or USB4 NVMe drive) comes
last, and the log line for it is a warning. A disk picked in the wizard that is
gone or no longer an internal disk stops the deploy before anything is erased; it
is never swapped for another disk.
Templates have no disk number; the technician can pick another internal disk
in the deploy wizard (its **Name and disk** step; a PC with one internal disk shows it as text, with nothing to pick). The Disk line in
the log names the disk it measured. When WinPE sees no internal disk at all
(Intel RST/VMD, on by default on Dell 11th gen and later and many other
laptops, hides the SSD from plain WinPE), the wizard says so in one line and
the log has the details.

To avoid that, every media build adds the vendors' WinPE driver packs (storage
such as Intel RST/VMD, and network) to boot.wim: Dell's (WinPE 11, from its
catalog) and HP's (WinPE 10/11, one pack for its business PCs). Each is
downloaded once into the console's cache
(`%LOCALAPPDATA%\ImagingConsole\VendorCatalogs\WinPE`) and reused; the same
driver in two packs goes in once. Lenovo publishes no single WinPE pack, but the
Intel storage drivers in Dell's pack match the controller, so they cover Lenovo
and other PCs with VMD too. Both are always added; other drivers WinPE itself
needs go in `Drivers\_WinPE`. Each pack makes boot.wim bigger. Adding the components and drivers
takes many minutes, so the result is kept in
`%LOCALAPPDATA%\ImagingConsole\WinPEBuilds` (the last two builds) and the next
build reuses it while the ADK, the components and every driver .inf stay the
same; `-NoWinPECache` adds them again. Only the packs' x64 drivers are copied
to the stick, and an update copies only the files that changed.
Drivers in `<content root>\Drivers\_WinPE` are also added to boot.wim and, from
the stick or share, loaded with drvload when WinPE starts, so a new storage
driver can be added without rebuilding WinPE.

## Passwords and the join account

**Passwords are kept in the template, encrypted.** The join account, share
and local Administrator passwords typed in the template editor
are saved in the XML as `aes256:<key id>:<base64>` (AES-256-CBC with an
HMAC-SHA256, next to each `passwordFile`, which now only names the password). The
key is random, made once in `config\secrets\answer-key.txt` on the content root,
and never copied to the stick. Each media build puts it inside the boot image,
so WinPE decrypts the passwords itself and **the deploy asks for nothing**.
Plain password files are not used: a password that only sits in a text file
under `config\secrets` is not read, so type it once in the editor. Use a join account that can only join computers to one OU.
The console limits `config\secrets` to Administrators, SYSTEM and the account
running it (nothing inherited from the share's folder) the first time it reads or
makes a key there.

How far that protects them, honestly: the templates on the stick, or a copy
mailed or left on a share, give nothing away without the key. The key goes
inside the boot image as it is, so a stick starts and deploys without anyone
typing a password; someone with the whole stick could take the key out of
`boot.wim`, so keep sticks safe. When the share in Deploy Settings has its own
key (`<share>\config\secrets\answer-key.txt`, templates saved by a console that
used the share as its content root), the build puts that key in too, so the
share's templates open on a WinPE-only stick. The network boot image's key sits in
`Boot\boot.wim` on the share, so keep that folder readable only by the share
account.

If a password can't be found or decrypted (a template copied from another
content root with another key), the deploy wizard shows a **Passwords** page
right after the template, with one box for each missing password. A
template that needs one opens the wizard instead of counting
down, and a reimage from the console stops with the name of the missing
password. That page is the only place a password is typed. Nothing under
`config\secrets` is ever copied to the stick.

The Templates tab marks such a template **Problem** ("saved with another
console's key"). The Media tab refuses to build or update a stick, before
anything is erased, while a template the stick will deploy has a password that is
not saved or was saved with a key the stick doesn't carry (for a WinPE-only
stick: the templates on the share). Open the answer
file, type those passwords again and **Save**: they are then encrypted with this
content root's key, and the stick reads them again.

**The join account is checked before the disk is wiped.** When WinPE can reach
the domain, it signs in once with the join account (`net use \\<domain>\IPC$`).
A wrong password, or a locked, disabled or expired account, stops the deploy
with the reason; otherwise Windows would retry it for 15 minutes after the
restart and the PC would stay out of the domain. If WinPE can't reach the
domain, the check is skipped and noted in `Deploy.log`.
