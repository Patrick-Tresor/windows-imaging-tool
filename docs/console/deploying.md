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
requires a verified image size and enough disk capacity. It checks the confirmed disk's identity and
eligibility again (a disk that reports no ID and no serial number, such as some RAID/VMD volumes, is
checked by its model, bus and size, with a warning in the log). When two or more internal disks report no ID and
no serial number and have the same model, bus and size, the tool can't tell them apart and never guesses: the wizard
preselects none of them and asks you to pick (an `Unattended` template opens the wizard instead of counting down,
and a reimage from the console waits in the wizard too: its status on the Dashboard says "Waiting for the operator: disks 0 and 1 look the same, pick the disk at this PC", and nothing is erased until someone there picks). A missing or replaced target, an unverifiable index or insufficient space
stops deployment. If S: or W: is in use, it must belong to the target disk.
After partitioning, the tool verifies that both letters point to separate partitions on that disk.
DISM applies the image with `/CheckIntegrity /Verify`. The tool checks for the Windows kernel,
UEFI loader and the SYSTEM and SOFTWARE registry hives before injecting drivers and rebooting. BitLocker, if set, starts at first boot.
While it works, a progress window shows the current step, a progress bar,
the elapsed time and the end of the log. At the end it shows the result, with
**Restart**, **Shut down**, **What happened** and **Command prompt** buttons; a
failure names the step and the error.
To retire a PC instead, click **Erase this PC...** in the wizard (in red, apart from Command prompt and Copy logs): it wipes every internal disk
(diskpart clean all) and saves an erase report under `Logs\Erase` on the stick or share as proof. Right before the
erase it runs the same final disk check as a deploy on every disk you confirmed: a disk that is gone, now removable,
holds the stick or share content, or is no longer the same disk stops the erase with nothing erased. A disk that
appeared after you confirmed is left alone, with a warning in the log.
`Unattended` templates skip the wizard after their
countdown (the progress window's **Change settings** button, or any key on the
console, opens it instead), and `Deploy-Image.ps1 -AnswerFile <name> -NoPrompt` skips it
entirely.
