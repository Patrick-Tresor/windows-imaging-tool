# Media tab

[Back to the README](../../README.md)

Build a USB stick in one click. The tab shows
whether the Windows ADK and its WinPE add-on are installed (and their version),
with a **Download ADK** button when they aren't. Media builds and the capture
wizard refuse to start until both are there. There are no Refresh or Check again buttons: the tab looks
at the ADK and the USB sticks each time it opens, and the stick list updates by itself within 5 seconds
when a stick with a drive letter is plugged in or pulled out (a blank stick with no drive letter shows
the next time you open the tab).
A USB stick gets the templates you check in the list, the image each one
names (its pinned version when it has one), drivers, applications and config.
The build stops before erasing the stick when a template's image is missing.
Pick the **USB disk** (only USB sticks are listed, never an internal disk or an external hard drive or
SSD with files on it, and the build refuses those even from the command line. A stick is told apart by
what the device reports, removable media, not by its size; a fast stick that reports itself as a fixed
drive is listed once its partitions are deleted in Disk Management; a stick this tool built
before is updated in place, any other is erased), check the **Driver packs** you need (the packs for the
models you have, from the Dashboard and the agents' check-ins, start checked), type the
**WinPE password** (twice the first time; the console remembers it for your Windows
account on this PC, encrypted). The title band says in a few words what happens to the selected disk (**Disk 2 will be erased**, or **will be updated**; point at it for the stick's name) and holds **Update USB** or **Erase and build...** at its right. The ADK line shows only when the ADK or its WinPE add-on is missing or needs a look.
Choose **Offline USB** to copy images, drivers, and apps. **Network USB** contains WinPE and loads deployment content from the share. At deploy
WinPE maps the share from Deploy Settings and shows every template there, like the network boot
image, so the PC needs a network cable. To build sticks on another PC from your server, run the console
there with the server's share (`\\SERVER\Share`, never a mapped letter) as the content root: either
kind of stick then takes everything from the server. **Check selected stick** compares the selected
stick this tool built with the content root, for the templates and driver packs it holds,
and shows the list in a Details window (select or **Copy all**): files missing on the stick, older or different there, and left over (a driver
pack on the stick as one `.wim` counts as there, but only for the folders a build packs; its contents are not compared;
parts of the content root that could not be read are listed and the stick is never called up to date), then offers to update it.
When the selected stick was built with an older version of the tool or before the last change to a setting WinPE
reads (share, account, password, wired sign-in), the button becomes **Update selected stick** and its tooltip
explains why. The update keeps the stick's existing selection of templates and driver packs.

## Building from the command line

Use the console's Media tab on a PC with the ADK and WinPE add-on, or build from the command line:
`.\src\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare`
(`-Target Wim -OutputPath <root>\Boot` builds the network boot image;
`-ContentFromShare` instead of `-ContentSource` builds a WinPE-only stick that loads everything from the share in
`-SettingsPath`, and turns a full stick into one with `-UpdateOnly`, deleting its old content).
Add `-AnswerFiles Staff-W11,Lab` to put only those templates and their images on the stick.
On the Media tab, uncheck the driver packs for models the stick won't image to keep it small
(`-DriverPacks 'Dell\Latitude 5440|Dell\_Generic WinPE-Storage-Net'`, or `-NoDriverPacks`). A PC whose
pack is left off gets its maker's fallback pack if that is on the stick, otherwise Windows inbox drivers.
A stick you built before (it has WINPE and DEPLOY partitions) is refreshed without erasing it
(`-UpdateOnly`); to start one fresh, format it in File Explorer first. WinPE is replaced, only files whose size or date changed are copied, and
files the new content no longer has are deleted from `Templates` (and `AnswerFiles` on a stick built before the rename), `Images`, `Drivers`,
`Applications`, `Tasks`, `Tools` and `config` (the stick's `Logs` folder is kept). When part of the content root
could not be read (access denied, a path too long, a share that dropped), the build warns and deletes nothing
from the stick that time; a folder the content root lacks keeps its copy on the stick. Each changed file is
copied next to the old one first, so a stopped update leaves the old file working; when the stick is too full
for that, the build warns and overwrites in place, and a stopped update then needs another Update. The boot menu key
is printed when the stick is ready: Dell F12, HP F9, Lenovo F12 or the Novo button, Surface: hold
Volume down while it starts.
From the console, the build is a card in the **Progress** window: it lists every step (checking the content, copying WinPE,
mounting boot.wim, adding components and drivers, configuring WinPE, unmounting, partitioning the
stick, copying WinPE and the content) with its own bar, elapsed time and a tick when it is complete;
steps taken from the WinPE build cache say Reused. If a step fails it is marked Failed with one line;
**What happened** reads the build's log (`%LOCALAPPDATA%\ImagingConsole\Logs\media-build-*.log`) and
shows each problem in plain words, with why it happens and what to do (see [What happened](overview.md#what-happened)). Closing the Progress window does not stop the
build (**Show progress** brings it back). From the command line, `-ProgressFile` and `-LogPath` do the same.
In WinPE, **Copy logs** (wizard and progress window) saves Deploy.log, DISM's log and, once Windows is
on the disk, its Panther and NetSetup logs to `Logs\<serial>-<date>` on the stick (or the share).
