# Deploying a PC

[Back to the README](../../README.md)

Boot the target PC from the USB stick (boot menu key: Dell F12, HP F9, Lenovo F12). The deploy wizard opens
and shows the detected maker, model and serial. Pick the answer file, check
or change the computer name, OU and target disk, tick the applications, then
review the summary (one line per item, the disk to erase in red, no scrolling), tick the erase
confirmation and click **Deploy**. The
tool wipes the disk, applies the image, injects the
drivers, and reboots. BitLocker, if set, starts at first boot.
While it works, a progress window shows the current step, a progress bar,
the elapsed time and the end of the log. At the end it shows the result, with
**Restart**, **Shut down**, **What happened** and **Command prompt** buttons; a
failure names the step and the error.
To retire a PC instead, click **Erase this PC...** in the wizard (in red, apart from Command prompt and Copy logs): it wipes every internal disk
(diskpart clean all) and saves an erase report under `Logs\Erase` on the stick or share as proof.
`Unattended` answer files skip the wizard after their
countdown (the progress window's **Change settings** button, or any key on the
console, opens it instead), and `Deploy-Image.ps1 -AnswerFile <name> -NoPrompt` skips it
entirely.
