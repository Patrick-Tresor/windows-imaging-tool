# Deploying a PC

[Back to the README](../../README.md)

Boot the target PC from the USB stick (boot menu key: Dell F12, HP F9, Lenovo F12). The deploy wizard opens
and shows the detected maker, model and serial. Pick the template, check
or change the computer name, OU and target disk, tick the applications, then
review the summary. Confirm shows the disk to erase in red. Review RAM, applied image size,
minimum space and any warnings. Changing the disk recalculates the checks. If the image size
is unknown, the summary says that capacity was not checked.

When you pick the template, the wizard checks the WIM or ESD header, edition and resource bounds.
It samples the first, middle and last chunks when checksums are available.

Before erasing, the tool checks every available chunk checksum while holding the image open
for reading through DISM application. This may take several minutes over USB or a network.
For images without an integrity table, the tool reads the entire file to detect read failures.
Without checksums it cannot detect every change to the contents.

Tick the erase confirmation and click **Deploy**. Immediately before erasing, the tool
requires a verified image size and enough disk capacity. It rechecks the model, bus, size and
available identifiers. The tool excludes removable storage, iSCSI, Fibre Channel and unknown
bus types from deployment and bulk erase. It ignores placeholder IDs such as 0000. When
disks share identifiers or lack IDs and have the same model, bus and size, the wizard
preselects none of them and asks you to pick (an `Unattended` template opens the wizard instead of counting down,
and a reimage from the console waits in the wizard too: its status on the Dashboard says "Waiting for the operator: disks 0 and 1 look the same, pick the disk at this PC", and nothing is erased until someone there picks). A missing or replaced target, an unverifiable index or insufficient space
stops deployment. If S: or W: is in use, it must belong to the target disk.
After partitioning, the tool verifies that both letters point to separate partitions on that disk.
Right before partitioning, the tool checks every chunk of the image against its integrity table ("Verifying the image"),
so DISM then applies it with `/Verify` only, without reading the whole image a second time. The tool checks for the Windows kernel,
UEFI loader and the SYSTEM and SOFTWARE registry hives before injecting drivers and rebooting. Windows Recovery
(`Winre.wim` from the image) goes on the Recovery partition; an image without it only gives a warning.
BitLocker, if set, starts at first boot.
Cancel in the wizard ends the deploy with nothing changed and opens a command prompt (exit code 2); Erase this PC
ends the same way as a deploy, with its result.
While it works, a progress window shows the current step, a progress bar,
the elapsed time and the end of the log. At the end it shows the result, with
**Restart**, **Shut down**, **What happened** and **Command prompt** buttons; a
failure names the step and the error.
To retire a PC instead, click **Erase this PC...** in the wizard (in red, apart from Command prompt and Copy logs): it wipes every internal disk
(diskpart clean all) and saves a report under `Logs\Erase` on the stick or share. It checks the
whole list before starting, then verifies each disk again immediately before erasing it.
If a disk changes, disappears or holds deployment content, the tool skips it and all remaining
disks. The report keeps the results of completed erases. A disk added after confirmation is left alone.
`Unattended` templates skip the wizard after their
countdown (the progress window's **Change settings** button, or any key on the
console, opens it instead), and `Deploy-Image.ps1 -AnswerFile <name> -NoPrompt` skips it
entirely.
