# Dashboard tab

[Back to the README](../../README.md)

The Dashboard reads the status folder every 5 seconds while open; the "Updated" time at the top counts the seconds since the last read, so you can see it is live. **Status** shows the current step and progress
during deployment, then the result. Select a PC to see its template, last check and individual results
below the list. Select **What happened** to review the log and troubleshooting guidance.

If the checks cannot run, **Deployment verification** shows a failure and the PC stays
**Not ready**. A successful retry clears that failure. An installer that requests a restart
without confirming installation shows a warning. The agent checks again using the saved
detection rules. Apps without a detection rule can require manual verification.

## Finding a deployment

- **Current** shows every deployment still on the dashboard. Select **Deploying**, **Succeeded**,
  **Warnings** or **Needs attention** to narrow the list. **Needs attention** includes failed,
  stalled and not ready deployments.
- **History** shows final logs for deployments removed from the dashboard. The **Computer** column
  uses the serial number when a name is unavailable. To review a capture or
  image update, right-click the image on **Images** and choose **What happened**.
- Use **Filter deployments** in the header to search the selected view. Press **Esc** to clear the
  search. Click a column heading to sort the list. The order survives automatic refreshes.

## Actions

Right-click a PC to open **Deploy history**, **Open in Computers** or **Remove from the Dashboard**.
The Delete key also removes a record from the dashboard. Its final log stays in **History** when available.

**Status folder** opens the reporting folder in File Explorer.

When a deploy ends while the console is open but not showing the Dashboard, the console shows a Windows
notification and flashes its taskbar button; click it to open the Dashboard on that PC.

## Deployment states

Each PC updates `Status\<serial>.json` and a live copy of its log as it works. During image application,
DISM progress is reported every 15 seconds.

| State | Meaning |
|---|---|
| Running | Deployment is in progress. |
| Succeeded | The PC finished deployment and passed its checks. |
| Warning | Deployment finished with a warning, such as a missing driver pack. |
| Not ready | Deployment finished but a required check failed. Select the PC to review the results. |
| Failed | Deployment stopped with an error. |
| Cancelled | The operator cancelled at the prompt. |
| Stalled | The PC stopped reporting for 45 minutes (2 hours on "Windows setup on the PC", which sends nothing until it ends). Check power, networking and access to the share. |

At the end of first boot each PC gets one **Result**: Ready, Ready with warnings,
Not ready or Failed, with one line each for the image, drivers (pack, drivers
added, device errors), applications, tasks, computer name, domain join,
BitLocker, total time and tool version. The Dashboard's Status column and the
PC's details show it, and the PC keeps it in `C:\Windows\Temp\DeployResult.txt`
(and `FirstBoot.log`). An application that failed at first boot is installed again silently by the
PC's agent an hour later, then hourly (up to 3 tries); a PC without the agent (deployed with no network
share) is not retried. When a retry works, and when a first-logon task turns
BitLocker on, the result, the Dashboard and the Computers tab are updated together.

After WinPE the PC restarts into Windows. The row says **Windows setup on the PC; applications
install next** at 90 % while Windows sets itself up (and runs sysprep first when the image was
captured without it); nothing on the PC can report during that part. Before the logon screen,
`FirstBoot.ps1` takes over: **Windows setup done; installing applications**, then each application
and task by name, then it marks it Succeeded. That part needs
a UNC path, so it works when the PC deployed from the share (or a status share
is set), and it writes **as the computer account**: give `Domain Computers`
modify rights on the `Status` folder. Without that, the PC shows as Stalled
after first boot even though it finished; its `C:\Windows\Temp\FirstBoot.log`
has the result. With a network share on the Deploy Settings tab, USB
deployments report to its `Status` folder too (WinPE maps it as `R:` with the
share account), falling back to the stick's `Status` folder when the share can't
be reached; the console reads the stick's records when it is plugged in.

## Post-deploy checks

At the end of first boot, after the applications and First boot tasks, the PC
checks itself and reports each result to the dashboard (the **Checks** column,
with every check listed under the PC's details):

| Check | Passes when |
|---|---|
| Computer name | Windows has the name the template gave it. |
| Domain join | The PC is in the template's domain and a domain controller answers (secure channel). Workgroup templates check the PC stayed in a workgroup. |
| Device drivers | No device in Device Manager has an error (no driver, cannot start). Disabled devices are ignored. |
| App: *name* | The app pack installed (or was already there): a success exit code and, when the pack has detection rules, the app is really there. |
| BitLocker | The Windows drive is encrypted with protection on, or still encrypting with protection already on (TPM and recovery key in place). |

Any failed check turns the deployment into Warning, with the failed checks
named. BitLocker and device driver problems are warnings only. The checks always
run. Devices to leave out of the driver check can still be listed by hand in
`deploy-settings.json` (`checks.ignoreDevices`, wildcards such as `*Smart Card*`);
the console no longer has a box for it.

The application pack's detection rules (set on the Apps and Tasks tab) catch
installers that exit 0 without installing anything: first boot checks them after
each install, and the check reports what it found.

The checks stay on the PC in `C:\ProgramData\ImagingTool`. While one did not pass, the
PC's agent runs them all again once a day (the first time an hour after it starts), and
every 10 minutes while BitLocker has not passed in the first day after the deploy (the first time 10 minutes after
it starts), so the "Encrypting, N % done" seen at first boot, or BitLocker turned on by a first-logon task, turns to
Passed within about 10 minutes of the drive being done (a PC where it can never pass, with no TPM, goes back to once a
day). After fixing something else (adding a missing driver, re-joining
the domain) the Dashboard row updates by itself within a day, and
the warning clears when everything passes. A PC that ended
**Not ready** keeps that verdict; its checks still update.

**Remove** takes one PC off the dashboard; succeeded, warning and cancelled PCs
leave by themselves 7 days after their last report. Their final logs stay under the **History** filter. A PC
that is redeployed replaces its earlier entry. PCs with a placeholder serial
(common on white boxes) are listed by MAC address.
