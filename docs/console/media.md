# Media tab

[Back to the README](../../README.md)

Build a USB stick in one click. The tab shows
whether the Windows ADK and its WinPE add-on are installed (and their version),
with a **Download ADK** button when they aren't. Media builds and the capture
wizard refuse to start until both are there. There are no Refresh or Check again buttons: the tab looks
at the ADK and the USB sticks each time it opens, and the stick list updates by itself within 5 seconds
when a stick with a drive letter is plugged in or pulled out (a blank stick with no drive letter shows
the next time you open the tab).
A USB stick gets the answer files you check in the list, the image each one
names (its pinned version when it has one), drivers, applications and config.
The build stops before erasing the stick when an answer file's image is missing.
Pick the **USB disk** (only USB sticks under 150 GB are listed, never an internal disk or a big
external drive, and the build refuses those even from the command line; a stick this tool built
before is updated in place, any other is erased; the tab says which), check the **Driver packs on USB** you need (the packs for the
models you have, from the Dashboard and the agents' check-ins, start checked), type the
**WinPE password** (twice the first time; the console remembers it for your Windows
account on this PC, encrypted) and click **Build media** (it stays at the bottom of the tab).
**What goes on the stick** picks the kind of stick: **Everything** (above, deploys without a network)
or **WinPE only**: no images, drivers or apps on it, so it builds in a few minutes on any PC. At deploy
WinPE maps the share from Deploy Settings and shows every answer file there, like the network boot
image, so the PC needs a network cable. To build sticks on another PC from your server, run the console
there with the server's share (`\\SERVER\Share`, never a mapped letter) as the content root: either
kind of stick then takes everything from the server. **Check selected stick** compares the selected
stick this tool built with the content root, for the answer files and driver packs it holds,
and shows the list in a Details window (select or **Copy all**): files missing on the stick, older or different there, and left over (a driver
pack on the stick as one `.wim` counts as there; its contents are not compared), then offers to update it.
When the selected stick was built with an older version of the tool or before the last change to a setting WinPE
reads (share, account, password, wired sign-in), the button becomes **Update selected stick** and the status line
explains why. The update keeps the stick's existing selection of answer files and driver packs.
**Show build folders**, at the bottom of the page, lists the local folders builds and captures write many files to.
The console does not change Microsoft Defender's settings: an administrator can add these folders to the exclusions
under the organization's endpoint protection policy, which makes builds and captures faster.

## Building from the command line

**Build media** (admin PC with the ADK + WinPE add-on) from the console's
Media tab, or from the command line:
`.\src\New-DeploymentMedia.ps1 -Target Usb -UsbDiskNumber 2 -ContentSource D:\DeployShare`
(`-Target Wim -OutputPath <root>\Boot` builds the network boot image;
`-ContentFromShare` instead of `-ContentSource` builds a WinPE-only stick that loads everything from the share in
`-SettingsPath`, and turns a full stick into one with `-UpdateOnly`, deleting its old content).
Add `-AnswerFiles Staff-W11,Lab` to put only those answer files and their images on the stick.
On the Media tab, uncheck the driver packs for models the stick won't image to keep it small
(`-DriverPacks 'Dell\Latitude 5440|Dell\_Generic WinPE-Storage-Net'`, or `-NoDriverPacks`). A PC whose
pack is left off gets its maker's fallback pack if that is on the stick, otherwise Windows inbox drivers.
A stick you built before (it has WINPE and DEPLOY partitions) is refreshed without erasing it
(`-UpdateOnly`); to start one fresh, format it in File Explorer first. WinPE is replaced, only files whose size or date changed are copied, and
files the new content no longer has are deleted from `AnswerFiles`, `Images`, `Drivers`,
`Applications`, `Tasks`, `Tools` and `config` (the stick's `Logs` folder is kept). The boot menu key
is printed when the stick is ready: Dell F12, HP F9, Lenovo F12 or the Novo button, Surface: hold
Volume down while it starts.
From the console, the build is a card in the **Progress** window: it lists every step (checking the content, copying WinPE,
mounting boot.wim, adding components and drivers, configuring WinPE, unmounting, partitioning the
stick, copying WinPE and the content) with its own bar, elapsed time and a tick when it is complete;
steps taken from the WinPE build cache say Reused. If a step fails it is marked Failed with one line;
**Open log** shows the whole build (`%LOCALAPPDATA%\ImagingConsole\Logs\media-build-*.log`); the
build's own PowerShell window stays minimized on the taskbar. Closing the Progress window does not stop the
build (**Show progress** brings it back). From the command line, `-ProgressFile` and `-LogPath` do the same.
In WinPE, **Copy logs** (wizard and progress window) saves Deploy.log, DISM's log and, once Windows is
on the disk, its Panther and NetSetup logs to `Logs\<serial>-<date>` on the stick (or the share).
