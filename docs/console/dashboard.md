# Dashboard tab

[Back to the README](../../README.md)

Every PC being deployed, live: computer name, model, IP,
when it was last heard from, one **Status** column (the current step and a progress bar while it runs,
then the result in its colour: Ready in green, Not ready or Failed in red), start time and duration. The selected PC's details (one line per application,
task and check) show underneath, with **What happened** next to its name. Right-click a PC for **Deploy history**
(every deployment of that PC, the same window as on the Computers tab), **Open in Computers**, and **Remove from the Dashboard** (or the Delete key). An entry
that does not apply to that PC is greyed out. At the end, the **Status**
column says whether the PC is ready (see [Deployment states](#deployment-states)). Refreshes every 10 seconds while it is open.
**Current** shows all live records. Select **Deploying**, **Succeeded**, **Warnings**, or **Needs attention** to narrow the list. Use **Filter deployments** to search within the selected view.
Esc in the search box clears it (as on every tab). **Status folder** opens the status location in File Explorer. **History**
lists the final log of each deployment cleared from the Dashboard; capture and
image update logs open from an image's right-click **What happened** on the Images tab.
**Export CSV** saves every deployment, on the Dashboard and in History, to a CSV file that opens in
Excel (computer, serial, model, state, result, template, image, driver pack, date, duration,
addresses, tool version, log), for an inventory or an audit.

### Deployment states

Each PC writes `Status\<serial>.json` (and a live copy of its log) at every step:
checking the template, partitioning, applying the image (with DISM's
percentage, updated every 15 seconds), drivers, settings, applications, boot
files. The console reads the folder and shows (the window refreshes every 10 seconds):

| State | Meaning |
|---|---|
| Running | Deploying now. |
| Succeeded | Finished. |
| Warning | Finished, but something needs a look: no driver pack matched, an application failed, or a post-deploy check did not pass. |
| Failed | Stopped with an error; the error and the log are shown underneath. |
| Cancelled | The operator cancelled at the prompt. |
| Stalled | Running, but nothing heard for 45 minutes: powered off, network lost, hung, or (at first boot) unable to reach the share. |

At the end of first boot each PC gets one **Result**: Ready, Ready with warnings,
Not ready or Failed, with one line each for the image, drivers (pack, drivers
added, device errors), applications, tasks, computer name, domain join,
BitLocker, total time and tool version. The Dashboard's Status column and the
PC's details show it, and the PC keeps it in `C:\Windows\Temp\DeployResult.txt`
(and `FirstBoot.log`). An application that failed at first boot is installed again silently by the
PC's agent an hour later, then hourly (up to 3 tries); a PC without the agent (deployed with no network
share) is not retried. To install one again at once, right-click the PC on the Computers
tab, **On the PC** > **Install an app...**. Either way, and when a first-logon task turns
BitLocker on, the result, the Dashboard and the Computers tab are updated together.

After WinPE the PC restarts into Windows, and `FirstBoot.ps1` carries on from
90 % while the applications install, then marks it Succeeded. That part needs
a UNC path, so it works when the PC deployed from the share (or a status share
is set), and it writes **as the computer account**: give `Domain Computers`
modify rights on the `Status` folder. Without that, the PC shows as Stalled
after first boot even though it finished; its `C:\Windows\Temp\FirstBoot.log`
has the result. With a network share on the Deploy Settings tab, USB
deployments report to its `Status` folder too (WinPE maps it as `R:` with the
share account), falling back to the stick's `Status` folder when the share can't
be reached; the console reads the stick's records when it is plugged in.

#### Post-deploy checks

At the end of first boot, after the applications and First boot tasks, the PC
checks itself and reports each result to the dashboard (the **Checks** column,
with every check listed under the PC's details):

| Check | Passes when |
|---|---|
| Computer name | Windows has the name the template gave it. |
| Domain join | The PC is in the template's domain and a domain controller answers (secure channel). Workgroup templates check the PC stayed in a workgroup. |
| Device drivers | No device in Device Manager has an error (no driver, cannot start). Disabled devices are ignored. |
| App: *name* | The app pack installed (or was already there): a success exit code and, when the pack has detection rules, the app is really there. |
| BitLocker | The Windows drive is encrypted with protection on (or encrypting with a protector in place). |

Any failed check turns the deployment into Warning, with the failed checks
named. BitLocker and device driver problems are warnings only. The checks always
run. Devices to leave out of the driver check can still be listed by hand in
`deploy-settings.json` (`checks.ignoreDevices`, wildcards such as `*Smart Card*`);
the console no longer has a box for it.

The application pack's detection rules (set on the Apps and Tasks tab) catch
installers that exit 0 without installing anything: first boot checks them after
each install, and the check reports what it found.

The checks stay on the PC in `C:\ProgramData\ImagingTool`. While one did not pass, the
PC's agent runs them all again once a day (the first time an hour after it starts),
so after fixing something (adding a missing driver, re-joining the domain) the
Dashboard row updates by itself within a day, and the warning clears when everything
passes. BitLocker is checked every 5 minutes while it is off. A PC that ended
**Not ready** keeps that verdict; its checks still update.

**Remove** takes one PC off the dashboard; succeeded, warning and cancelled PCs
leave by themselves 7 days after their last report. Their final logs stay under the **History** filter. A PC
that is redeployed replaces its earlier entry. PCs with a placeholder serial
(common on white boxes) are listed by MAC address.
