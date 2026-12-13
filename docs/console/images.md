# Images tab

[Back to the README](../../README.md)

See captured images, their size and editions, and which answer
files use them. **Capture new image...** opens the capture wizard (below).
Right-click an image for **Update image...**, which adds Windows updates to it (see
[Updating an image](#updating-an-image)), **Versions...** (or double-click the image), which lists its
earlier versions (see [Image versions and rollback](#image-versions-and-rollback)) and compares one with the
current image, and **What happened**
for its capture or update log (or the log of what runs on it now). **Last updated** is the image's one date: its
last update with the KBs it added, or **Captured** and the date when it was never updated (the file's own date is in
its tooltip). It turns orange when the image's
last update (or its capture, if it was never updated) is more than 45 days old: Update image... adds the
latest cumulative update, so new PCs don't start a month or more behind.

## Build the reference and capture it

**Build the reference** in a VM (VMware Workstation, or Hyper-V for a VHDX): install Windows,
apps and updates, no OEM drivers. Step by step, including audit mode and keeping the Microsoft Store
in the image: [docs/REFERENCE-PC.md](../REFERENCE-PC.md).

**Capture** with the console's capture wizard (Images > Capture new image...):
1. Choose the reference VM's disk file on this PC (see below).
2. Run the prepare command the wizard shows on the reference machine
   (`Tools\Prepare-Reference.ps1 -RemoveUserApps`), then click Next (no tick box: the next page
   checks that sysprep ran). It checks for a pending reboot, BitLocker, removes
   Store apps installed for a user only (the Store stays) and refuses a missing Microsoft Store, frees space so the image is smaller
   (Windows Update downloads, Delivery Optimization cache, temp folders, recycle bin, and DISM
   component cleanup with `/ResetBase`, 10-30 minutes), then runs sysprep and shuts down.
   Or tick **Skip sysprep here: each PC runs sysprep at its first start**: the wizard then shows the
   prepare command with `-CleanupOnly -ShutDown` (frees space, no sysprep, then `shutdown /s /t 0`).
   Each deployed PC then runs these checks and sysprep itself
   (5-10 minutes and one restart more per PC; see [docs/REFERENCE-PC.md](../REFERENCE-PC.md)).
3. **Check the disk**: each line gets a tick or a cross. The quick checks (the
   disk is on a drive in this PC, the VM is shut down, the snapshot that will be read, qemu-img,
   free space for the temporary copy) come first, then the wizard reads the Windows on the disk
   and shows its edition, version, size and whether sysprep has run. Next stays off until every
   line has a tick, so a disk that was not generalized is caught here, not after the capture
   started. A VMDK is copied to a temporary VHD for this; the capture reuses that copy.
4. Name the image, choose compression (**Maximum**, or **Smallest**: an `.esd` about a quarter
   smaller, slower to capture) and **Save to**: the content root's
   `Images` folder by default, or **Browse...** to any folder on this PC
   or a server share (`\\server\share\Images`). An image saved outside the open content root
   shows on the Images tab when the console opens that folder's content root.
5. Review and click Start. The capture shows on top of the Images list with its step (copy,
   read, capture, save), its bar and the time left, until the image is there.
Every capture leaves out files Windows makes again by itself: the page file, hibernation file,
recycle bin, Windows Update downloads, Delivery Optimization cache, `Windows.old` and upgrade
leftovers, and crash dumps (the list is `Get-CaptureExclusionList` in `src\ImageVersions.psm1`).
The image is saved to the Save to folder, and right-clicking it on the Images tab, **What happened** shows its `CAPTURE-VM-<name>` log.
Without the console: run `Prepare-Reference.ps1` in the VM, then
`src\Capture-VMImage.ps1 -DiskPath <disk file> -Name <name> -ContentRoot <content root>` on this PC.

**A VM's disk file (VMware VMDK, or VHD and VHDX).** The simplest way
to capture a VM. In the wizard pick the VM's disk. On the next page the wizard shows the
prepare command: run it in the VM as administrator (turn BitLocker off first, and don't
capture while updates are installing), and sysprep shuts the VM down. Then the tool runs
`src\Capture-VMImage.ps1 -DiskPath <disk file>` on the admin PC. VHD and VHDX files are
mounted directly. A VMDK is first converted to a temporary VHD of the whole disk with qemu-img,
so the admin PC needs free space for it. Other disk formats (VDI, qcow2, raw) are refused.
For a VMware disk with snapshots, the newest snapshot of the chain is read, whichever
.vmdk you pick, and the capture refuses to start while VMware still has the VM open. No
password or ISO is needed, and the VM, its disk and its snapshots are left alone.
Afterwards revert the VM to a snapshot taken before sysprep if you want to keep working
on it. VMDK capture from VMware Workstation has worked.

### Image versions and rollback

Earlier copies of an image are kept in `Images\Previous\<name>_<yyyyMMdd-HHmm>\`,
so a bad capture or update never leaves you without a working image:

- **Recapture** under the same name: the old image always moves to `Previous`,
  only once the new capture has succeeded.
- **Offline updates** keep the image they replace in the same place.
- **Roll back to selected** makes an earlier version current again for every
  answer file that doesn't name a version. It links the file rather than copying
  it, so it is quick and uses no extra space. The image you roll away from is kept
  as a version too, so a rollback can itself be undone.
- Each image keeps its **newest 2 earlier versions**: the oldest unpinned ones are
  deleted after a rollback, a capture or an update. The version you just rolled
  back to is never deleted by this.
- **Pin an answer file** to a version on its *Image and disk* page (the
  `<image><version>` element). Use it to keep a lab or a pilot group on a
  known-good build while the current image moves on, or the other way round.
- **Delete selected** frees space. It refuses a version an answer file is
  pinned to.

- **Compare with current** lists what changed between the selected version and the current image: the
  Windows build, the updates, the Store apps and the installed programs, each added (+) or removed (-). Each
  image is mounted read-only once (a few minutes, shown in its row on the Images tab); what it holds is kept as
  `<image>.inventory.json` next to it, so comparing again is instant. The list opens in a Details window (select or **Copy all**) and stays in
  `Logs\COMPARE-<name>_<date>.txt`.

Rollbacks run in their own window (`src\Invoke-ImageVersion.ps1`)
and write a `VERSION-<name>` log. Each version takes as much space as the image.

### Updating an image

Patch Tuesday does not need a new capture. Right-click the image on the Images tab and
pick **Update image...**. It always looks for the latest cumulative update first: the
update reads the image's Windows build, finds the newest x64 cumulative update for
that version (not a preview) in the
[Microsoft Update Catalog](https://www.catalog.update.microsoft.com) and downloads
it into the content root's `Updates` folder (both files for a Windows 11 24H2
checkpoint update; Windows 11 26H2 uses the cumulative update it shares with 25H2), then applies it. The catalog has no official interface, so this
can stop working when Microsoft changes the site, and it needs internet: when the
catalog can't be reached, the update downloaded last time for that Windows release is used
(`Updates\latest-<build>.json` remembers it) and the image's row says "Catalog unreachable: using KB...".
With none, the packages in the list are still added (the row says so too), and with no packages the update stops before touching the image and
says to download the `.msu` by hand into `Updates`. Every `.msu`/`.cab` in `Updates` (the dialog lists them; move one out of the
folder to leave it out: the .NET cumulative update, or one downloaded by hand) is applied after it, in a fixed order: a standalone
servicing stack update (`ssu` in its name) first, then Windows, then .NET,
oldest KB first. A Windows 11 checkpoint update (KB5043080 for 24H2 and later) is not added on its own: DISM gets only the newest cumulative update and reads the checkpoint from the same folder, as Microsoft documents (adding it alone fails with 0x80070228).

When the update worked and the new image is saved, the update files it added are deleted from `Updates` (with their `latest-<build>.json`), so the folder is empty for next month and they are not added again. Files you keep elsewhere are not touched. A failed update keeps them for the next try.

Each image's card shows its Windows release and build, read from the image (for example *Windows 11 25H2, build 26200.8037*; 26200 is 25H2, 26300 is 26H2); it changes after an update.

It runs `Update-OfflineImage.ps1` in the background on this PC, shown on the image's card on the Images tab: the step (Step 3 of 5), a bar for the whole update that keeps moving while DISM works, what it is on (the edition and the KB being added, with DISM's own percent, read every 2 seconds) and the time left. The copy to the work folder shows how many GB are copied. A failure stays on the card until **More... > Clear the message**. For each edition
it mounts the image, adds the packages, cleans up the replaced
components, and commits. It then exports the result to a fresh file (which drops
the space the old components took), moves the old version to
`Images\Previous\<name>_<date>\` and puts the new one in its place, under the same
name, so answer files pick it up without changes. An `.esd` image is exported to a
.wim, updated and exported back. The Images tab shows when each image was last updated and
with which KBs, and right-clicking it, **What happened** shows its `SERVICE-<name>` log.

It needs about three times the image size free on the system drive (or pass
`-WorkDir`). A package that does not apply to the image is logged and skipped; any
other failure discards the changes and leaves the image as it was. The console
never resets the base, so the updates can still be uninstalled on deployed PCs
(`-ResetBase` from the command line does). Without the console:

```powershell
.\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim `
    -PackagePath D:\DeployShare\Updates\windows11.0-kb5044284-x64.msu -Cleanup
.\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim -LatestUpdate -Cleanup
```

This updates Windows itself, not the applications in the image or its recovery
environment (`winre.wim`); refresh those with a new capture from time to time.
