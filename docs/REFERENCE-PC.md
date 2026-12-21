# Prepare and capture the reference PC

Step by step, from an empty VM to a new image on the Images tab. The reference is a VM
(VMware Workstation here) captured from its disk file with the console's capture wizard.

## Why the Store went missing

Before PR #77, `Prepare-Reference.ps1 -RemoveUserApps` removed every Store app whose installed
version was not the provisioned one, with `-AllUsers`. Once the Store had updated itself (or
Notepad, Photos, Terminal...), that removal also took the app out of the image. Now
`-RemoveUserApps` only removes apps that were never part of Windows, and the script refuses
to run sysprep when the Store is not provisioned.

`wsreset -i` puts the Store back for the signed-in user only. That fixes one PC, but it does not put
the Store back in the image: sysprep would fail on it and new users would still not get it. A
reference that lost the Store has to be reverted or reinstalled (step 1).

## 1. Start from a clean Windows

Pick one:

- **Revert the VM** to a snapshot taken before `Prepare-Reference -RemoveUserApps` first ran on it
  (VM > Snapshot > Snapshot Manager). Only a snapshot from before that run still has the Store.
- **Install Windows fresh** in the VM from the Windows ISO (same edition as before). At the first
  OOBE screen (region), press **Ctrl+Shift+F3**: Windows restarts in **audit mode**, signed in as
  the built-in Administrator, with no user account and no Microsoft account. Stay in audit mode
  for every step below; close the System Preparation Tool window each time it opens.

Audit mode is the cleanest: no user ever signs in, so no app gets installed for one user only.

## 2. Keep the Store from changing apps while you build

The Store updating Windows apps for a user is what breaks sysprep and the image. Until capture:

- Do not sign in to the Store or with a Microsoft account.
- Do not open the Store, and don't install anything from it.

## 3. Update and set up Windows

1. Run Windows Update until it finds nothing, rebooting each time.
2. Install only what must be in the image. Applications are better as app packs (Apps and Tasks
   tab): they install at first boot and you never recapture to update them.
3. No OEM drivers: the deploy injects the right pack for each model.

## 4. Check BitLocker

In an elevated prompt: `manage-bde -status C:`. If it is not **Fully Decrypted**, run
`manage-bde -off C:` and wait until it is.

## 5. Take a snapshot

Shut the VM down and take a snapshot named **Before sysprep**. You come back to it for the next
image, since a sysprepped Windows should not be sysprepped again and again.

## 6. Run the check

Start the VM. In an elevated PowerShell, run the command the capture wizard shows, with
`-CheckOnly` first:

```
powershell -ExecutionPolicy Bypass -File "<share>\Tools\Prepare-Reference.ps1" -CheckOnly
```

It prints `PROBLEM:` lines (must fix) and `WARNING:` lines (read them):

| Message | What to do |
| --- | --- |
| The Microsoft Store is missing | Go back to step 1. |
| A reboot is pending | Reboot, run the check again. |
| BitLocker is ... | Step 4. |
| Store apps installed for a user but not provisioned | Run again with `-RemoveUserApps` (it never removes the Store or a Windows app). |
| The Store updated these Windows apps | Fine as long as sysprep succeeds. If sysprep fails on one of them, revert to **Before sysprep**, then go back to step 2. |
| The Store policy ... is set | Delete it, unless every deployed PC should have it. |
| This looks like physical hardware | Expected only on a physical reference. |

## 7. Sysprep

Run the command the capture wizard shows: the same one without `-CheckOnly`, with `-RemoveUserApps`
(it removes Store apps installed for a user only, never the Store or a Windows app). It first
frees space so the image is smaller: it empties the Windows Update download folder, the Delivery
Optimization cache, the temp folders and the recycle bin, then runs DISM component cleanup with
`/ResetBase` (10-30 minutes; updates already installed can no longer be uninstalled, which an image
doesn't need). It prints how much it freed. It runs `reagentc /disable` so the Windows Recovery image
(`Winre.wim`) is inside Windows for the capture; each deploy puts it on the PC's Recovery partition and
turns Windows Recovery on again. If it was not run (or Windows Recovery was turned back on), a VMDK
capture copies `Winre.wim` from the VM's Recovery partition into the image by itself (into the
temporary copy of the disk; the VM is not changed). A VHD or VHDX is only read, so there run
`reagentc /disable` first. Then sysprep
runs and the VM **shuts down by itself**. Don't start it again: it would run OOBE and the disk would
no longer be generalized.

If the VM does not shut down and sysprep shows an error, the next `-CheckOnly` run shows the first
error line from `C:\Windows\System32\Sysprep\Panther\setuperr.log`.

### Or: sysprep on each PC instead (optional, tried on a Dell Latitude 5521)

On the capture wizard's second page, **Skip sysprep here: each PC runs sysprep at its first start**
lets you capture the VM without sysprep. The wizard then shows the prepare command with
`-CleanupOnly -ShutDown`: it frees space (the same clean-up as step 7, without sysprep), then runs
`shutdown /s /t 0` (the Start menu's
Shut down only hibernates Windows when Fast Startup is on, and the check refuses that disk).

Each PC deployed from that image then:

1. applies the image and drivers in WinPE as usual, and WinPE sees the image is not sysprepped;
2. starts the VM's Windows once, without its logon screen (the startup spinner stays on);
3. runs the `-CheckOnly -RemoveUserApps` checks and `sysprep /generalize /oobe /quit` with the
   deploy's template, as SYSTEM;
4. restarts into Windows setup: name, domain join, account, apps and tasks as with a sysprepped image.

When sysprep stops on a Store app installed for a user but not provisioned (error 0x80073cf2, for
example an optional package such as Microsoft.OneDrive.Photos), that package is removed for every user
and sysprep runs again; the provisioned copy stays.

It costs 5-10 minutes and one restart per PC. If the checks or sysprep fail, the PC stays a copy of
the reference VM and its logon screen says why; the full log is `C:\Windows\Temp\SysprepAtDeploy.log`.
Fix the VM, capture again and redeploy. Try a new image on one PC of each model before using it widely.

## 8. Capture

On the admin PC, in the console: **Images > Capture an image...**

1. **The VM's disk file on this PC**: pick the VM's .vmdk and verify the [resolved snapshot](console/images.md) before capture.
2. Run the prepare command it shows in the VM, then click Next.
3. **Check the disk**: wait until every line has a tick. A cross on "Sysprep has run" means the VM
   was not generalized: boot it, run the prepare command again, and click **Check again**.
4. Name the image and pick the compression (**Maximum**, or **Smallest** for an `.esd` about a
   quarter smaller but slower to capture). To replace the current image, keep the same name: the
   old one is always kept in `Images\Previous`.
5. Start. The progress window shows each step and the time left. DISM first scans every file at 0%,
   so the time left shows once the percent starts moving. A
   content root on a USB drive or a network share gets the image written on this PC's disk first and
   copied over at the end. The capture skips DISM's slower /Verify checks; the image
   keeps its checksums, and the tool then reads the whole new file against them (**Checking the image**) before it
   saves it. The log ends the capture with its time and speed in MB/s.

## 9. Put the VM back

Revert the VM to **Before sysprep**, ready for the next image.

## 10. Test the new image

1. Update the stick (Media tab, **Build media** on the stick you built before; it is updated in place).
2. Deploy one test PC. On it, in an elevated PowerShell:

   ```
   Get-AppxProvisionedPackage -Online | Where-Object DisplayName -like '*Store*'
   Get-AppxPackage -AllUsers Microsoft.WindowsStore
   ```

   Both should list the Store, and the Store should open from the Start menu.
