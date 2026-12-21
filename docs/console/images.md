# Images tab

[Back to the README](../../README.md)

Each card shows an image's size, Windows release, editions and the templates that use it.
Select **Compact list** to see more images at once, one row each (Name, Windows, Used by, Size, Versions,
Updated; right-click a header to show Editions). Right-click in either view to
[update an image](#updating-an-image), restore [earlier versions](#image-versions-and-rollback),
or open the job log with **What happened**. Double-click an idle image for **Versions...**.

## Checking an image for damage

Every capture and every **Update image** reads the whole new image file before it is saved in `Images`: each chunk
is compared with the checksums DISM stored, and each edition must open (step **Checking the image**). A damaged
file is never published. The deploy does not read the image again before applying it, so copying starts right away.
The card shows the last check: **Checked 2026-12-17, no damage**, **Check failed ...** (orange),
**Not checked since it changed** or **Not checked yet**. To check an image again later, for example after it was
copied to another server or disk, right-click it and choose **Check image** (it reads the whole file, so it takes a
few minutes; the image can't be updated or rolled back meanwhile). Its log is `CHECK-<name>` under **What happened**.
Without the console: `src\Test-GoldenImage.ps1 -ImagePath <image file>`. A USB stick build warns (it still builds) when a template's image
was never checked or changed since its last check, because the deploy erases the disk before it reads the image.

The update date tracks the latest Windows cumulative update recorded for every edition.
When editions received the same update on different days, the oldest installation date counts.
The date turns orange after 45 days or when the tool cannot confirm matching coverage.
When coverage is unknown, the card shows the capture date if known. Installing only .NET,
a servicing stack or an enablement package leaves the Windows update date unchanged.

An image the tool never updated (a fresh capture) has no update history, so the console tells its monthly
cumulative update from its Windows build: it looks the build (for example 26300.10253) up once in the Microsoft
Update Catalog, whose update titles end with the build, and the card then shows, for example,
**December 2026 update (KB5143899)** (hover for the build). The answer is kept in
`%LOCALAPPDATA%\ImagingConsole\UpdateBuilds.json`, so the catalog is asked once per build. When the catalog can't
be reached, or has no update titled with that build (Windows 10 titles have none), the tooltip says so and the
console asks again the next time it starts.

## Build the reference and capture it

**Build the reference** in a VM (VMware Workstation, or Hyper-V for a VHDX): install Windows,
apps and updates, no OEM drivers. Step by step, including audit mode and keeping the Microsoft Store
in the image: [docs/REFERENCE-PC.md](../REFERENCE-PC.md).

**Capture** with the console's capture wizard (Images > Capture an image...):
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
   read, capture, check, save), its bar and the time left, until the image is there.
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
When Windows Recovery is still turned on in the VM (`reagentc /disable` did not run), the
capture copies `Winre.wim` from the disk's Recovery partition into `Windows\System32\Recovery`, so
the image carries it and deployed PCs get Windows Recovery. The VM's disk is never changed: a VMDK
is read from the temporary VHD, and a VHD or VHDX through a temporary differencing disk on top of
it (in TEMP, deleted after the capture).
Only one check or capture can use the mount folder at a time. Reuse requires a matching
source chain and a nonempty temporary VHD with the recorded path, size and modification time.
For a VMware disk with snapshots, select the disk descriptor. The tool looks for a single
active disk named by a readable `.vmx` in the same directory on the selected branch. If
none matches, the branch must have a single end point. For ambiguous branches, select
the active snapshot's `.vmdk` explicitly. File dates do not determine which snapshot is active.
Check the resolved path before capture. A locked disk or incomplete chain stops capture.
The VM and its snapshots are left alone.
Afterwards revert the VM to a snapshot taken before sysprep if you want to keep working
on it. VMDK capture from VMware Workstation has worked.

### Image versions and rollback

Earlier copies of an image are kept in `Images\Previous\<name>_<yyyyMMdd-HHmm>\`,
so a bad capture or update never leaves you without a working image:

- **Recapture** under the same name: the old image always moves to `Previous`,
  only once the new capture has succeeded.
- **Offline updates** keep the image they replace in the same place.
- **Roll back to selected** makes an earlier version current again for every
  template that doesn't name a version. It links the file rather than copying
  it, so it is quick and uses no extra space. The image you roll away from is kept
  as a version too, so a rollback can itself be undone.
- Each image keeps its **newest 2 earlier versions**: the oldest unpinned ones are
  deleted after a rollback, a capture or an update. The version you just rolled
  back to is never deleted by this.
- **Pin a template** to a version on its *Image and disk* page (the
  `<image><version>` element). Use it to keep a lab or a pilot group on a
  known-good build while the current image moves on, or the other way round.
- **Delete selected** frees space. It refuses a version a template is
  pinned to.

Rollbacks run in their own window (`src\Invoke-ImageVersion.ps1`)
and write a `VERSION-<name>` log. Each version takes as much space as the image.

### One console at a time

Two consoles can share one content root. So that they never change the same image at once, Update image, a
capture saved under an image's name, a rollback and deleting versions each hold a lock file,
`Images\<name>.lock`, while they run. It names the PC, the user, what runs and since when. A second job on that
image stops at once with that line (the console shows it in a message too, before starting anything), and other
images can still be changed. A lock whose job is gone is taken over with a warning in the log: on the same PC as
soon as its process has ended, from another PC after 24 hours. While a lock is held, the image's card says
**Locked:** with that line. Versions still opens, to look; a rollback or delete started there waits for the lock
like any job. To clear a lock sooner (its console was closed or crashed), check that nothing runs on that PC, then
right-click the image and choose **Remove lock...**: after you confirm, only the lock you saw is removed, never one
another job took since.

### Updating an image

Select **Update image...**. By default the tool looks up the latest non-preview x64
cumulative update for the Windows build in the [Microsoft Update Catalog](https://www.catalog.update.microsoft.com).
Automatic downloads go in `Updates\Catalog\<build>`. The tool checks each saved file against its recorded SHA-256.
It downloads changed files and older files without recorded checksums again when online.
If lookup fails, the job warns and tries a verified saved bundle for that build.
With no usable cache it uses only the listed manual files. With no
packages it stops before changing the image. Cached info never makes an image "up to date": when the
catalog can't be reached and the image already has the last downloaded update, every step and the log say
**Catalog unreachable, used cached info**, because a newer update may be out. Run it again once the catalog answers.

Place manual `.msu` and `.cab` files directly in `Updates`. Move unwanted files out before
starting. With the lookup on, a Windows cumulative update left in `Updates` (for example by an earlier
update that failed) is left out with a warning in the log, because the catalog's update replaces it; delete it
from the folder. A file with the same name as a downloaded one is only taken for a copy when its SHA-256 matches;
one with the same name but different content (even at the same size) still stops the job. For manual-only servicing, clear the lookup checkbox under **Advanced update sources**.
An update an earlier job installed in every selected edition is not downloaded or added again; when nothing
is left, the image is left as it is. The tool knows this from the image's update history
(`Images\<name>.updates.json`), which belongs to that one image file: a new capture starts with no history (the old
one goes into the replaced image's version folder), and history for a file replaced by hand is ignored. If the
history is ever wrong, tick **Add updates again even if this image already has them** under **Advanced update sources**.

Use the original filenames and one Windows cumulative update for the image's architecture.
The console and PowerShell both install standalone servicing stack updates first,
followed by Windows, enablement packages, .NET and other packages.
Known enablement packages in the shared folder are skipped unless you explicitly select their target release.

#### Upgrading the Windows release

**Cumulative updates** shows the monthly patch status. **Upgrade Windows to** is a separate choice
and starts unchecked. For example, Windows 11 25H2 build 26200.10253 meets the minimum for 26H2
and can already have the latest monthly update. To change the release, check **Upgrade Windows to**,
select **26H2 (KB5121794)** and review the packages before choosing **Start update**.

- The available releases depend on the image's build and editions. Windows 11 24H2 and 25H2 require
  [KB5124010 or later](https://support.microsoft.com/help/5121794) (revision 9546 or higher) for 26H2.
  The job can apply a cumulative update first. If that update needs a restart to qualify, service it separately,
  boot and restart a reference machine, then recapture the updated image.
- The job first looks for the matching local package. Otherwise it checks the servicing PC's Windows Update
  or WSUS service. Microsoft distributes KB5121794 there under Windows 11 **Upgrades**.
  The public Update Catalog does not offer it. The service may offer a full upgrade or nothing for this PC.
  Only a single matching standalone download with accepted license terms is eligible.
- If automatic retrieval fails, place the original Microsoft-signed CAB or MSU from your approved update
  source in `Updates`. Keep its original name, including the KB, architecture and any digest.
  The job checks the signature, verifies any filename digest and preserves this file for reuse.
  If no supported package is available, use a reference PC to upgrade through Windows Update and recapture.
- The job services a copy of the existing image, checks each selected edition and saves the previous
  image under **Versions**. An incompatible upgrade or unverifiable result stops publication.
  If the new history cannot be written, the tool restores the previous image when it can still verify
  ownership of the lock and the published file. You can also restore it from **Versions**.
- **Pending first boot** means DISM recorded the enablement package while the image still reports the old
  release. Deploy to a test PC, restart it and check `winver` before wider deployment. For 26H2 the expected
  build is 26300. The image file on the share will not change when the deployed PC boots.

To request the same upgrade from an elevated PowerShell prompt, run

```powershell
.\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-20261213.wim -LatestUpdate -UpgradeTo 26H2 -Cleanup
```

To supply a local package on the command line, pass its path with `-PackagePath` alongside
`-UpgradeTo 26H2`. Omit `-LatestUpdate` for manual-only servicing. Leave `-ResetBase` off for upgrades.

#### Checkpoints and saving the updated image

For Windows 11 24H2, 25H2 and 26H2, include KB5043080 alongside the target update when
required. The job stages the bundle in a private directory and passes only the target
cumulative update to DISM, which can read the checkpoint there. The catalog identifies
the target by KB and bundle membership. Duplicate copies, a lone checkpoint and ambiguous
manual targets stop the job. If some editions install the update and others report it as
inapplicable, the tool keeps the bundle and its checkpoints for an offline retry.

Follow copy, per-edition servicing, export and save progress on the Images tab. For an
`.esd`, the job first exports all editions to a temporary WIM and shows compression
progress when converting back. It checks the edition indexes and names before publishing.
Use **View details** on a failure or open **What happened** for the log. Right-click and
choose **Clear the message** to dismiss it.

Before replacing the original, the job compares the SHA-256 of the local output with the copy
in the destination folder. The saved image keeps its name so templates continue to work. The previous version
goes to `Images\Previous`. After saving the replacement, the job removes a package and
its checkpoints only if every selected edition recorded a successful installation.
Unrelated files, packages that did not apply and files outside those folders stay in place.
When nothing applies the job records the attempt, leaves the image untouched and creates
no backup. A failure before publication preserves the original and the package files.

Before copying, the job checks the work drive for three times the image size plus 10 GB
and space for the cumulative update and its checkpoints. Use `-WorkDir` to select another drive.
Ordinary packages that do not apply are logged and skipped. The console
never resets the base, so the updates can still be uninstalled on deployed PCs
(`-ResetBase` from the command line does). Without the console:

```powershell
.\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim `
    -PackagePath D:\DeployShare\Updates\windows11.0-kb5044284-x64.msu -Cleanup
.\src\Update-OfflineImage.ps1 -ImagePath D:\DeployShare\Images\Win11-24H2-Enterprise.wim -LatestUpdate -Cleanup
```

This updates Windows itself, not the applications in the image or its recovery
environment (`winre.wim`); refresh those with a new capture from time to time.
