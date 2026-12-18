# Apps and Tasks tab

[Back to the README](../../README.md)

One list of application packs and task scripts, with
when each runs. **New app or task...** asks first: **Find an app online** adds an application from the winget
catalog (see Find an app online below), **Installer files I have** opens the pack builder, **A task (script)** opens
the task editor. Double-click a row (or right-click, **Edit...**) to change it, right-click **Delete**
(or the Delete key) to delete it. The selected row's install command and detection show under the list.

## Applications

**Applications** are packs: a folder under `Applications\` with the installer
(and any files it needs) and an `app.json`. Build them on the **Apps and Tasks**
tab (**New app or task...** > **Installer files I have**), or with **New application...** in the template editor:

1. Pick the installer file, or a folder when it needs files next to it.
   The editor reads its type at once (MSI, MSIX, NSIS, Inno Setup, InstallShield, WiX
   Burn, Advanced Installer, Squirrel), name, version, publisher and MSI product
   code, and fills in the silent command and a detection rule.
   Changing the installer type changes the silent command too, unless you typed it.
   There is one **Name** box (the folder under `Applications` is made from it);
   version and publisher come from the installer and are shown, not typed.
2. There are no ready-made applications (removed 2026-12-11): for an application you don't have the
   installer of (Teams, Zoom, Chrome, Firefox, the .NET 8 Desktop Runtime...), use **New app or task...** >
   **Find an app online** instead.
3. Check the **install command**, success exit codes and timeout (3010 and 1641
   always mean "installed, restart needed").
4. Add **detection** rules: MSI product code, program name in Programs and
   Features (wildcards, optional minimum version), file (with version), registry
   key or value, MSIX package, or a `.ps1` that exits 0 when installed. Every
   rule must match; when they all do, the install is skipped (the app is already
   there). **Test on this PC** runs them on the admin PC.
5. Limit **which PCs** get it by maker and model (Dell Command Update only on
   Dell, Lenovo System Update only on Lenovo).

```json
{
  "displayName": "VLC media player", "version": "3.0.21", "installer": "vlc-3.0.21-win64.exe",
  "installerType": "nsis", "command": "\"vlc-3.0.21-win64.exe\" /L=1033 /S",
  "successCodes": [0, 3010, 1641], "rebootCodes": [3010, 1641], "timeoutMinutes": 15,
  "requirements": { "makers": [], "models": [] },
  "detection": { "match": "all", "rules": [ { "type": "file", "target": "%ProgramFiles%\\VideoLAN\\VLC\\vlc.exe" } ] }
}
```

On the PC, apps for another maker or model are skipped in WinPE and never copied.
At first boot each app is skipped when its detection already finds it, runs from
its folder as SYSTEM, is stopped after its timeout (real time, so a PC that
slept does not stretch it; the PC is kept awake until first boot ends), and is marked
failed when it exits 0 but detection still can't find it. An installer that shows
a window and does nothing (no CPU, disk or network) for 5 minutes is waiting for
a click nobody gives (a wrong silent switch, an error box): it is stopped then
instead of after its whole timeout, so the PC does not stay on "Please wait". Results go to
`C:\Windows\Temp\FirstBoot.log` and `C:\Windows\Temp\DeployResult.txt`, and
each installer's own output to `C:\Windows\Temp\App-<name>.log`, as a task's does.
Windows Setup runs first boot from `SetupComplete.cmd` and waits for it, so the logon
screen appears only once the applications and FIRSTBOOT tasks are installed. After 45 minutes on
"Just a moment" no new app is started there: the logon screen comes up and the startup task installs the
rest, so a slow app list doesn't make the PC look frozen.
The `ImagingTool\FirstBoot` startup task (five minutes after start) resumes after a
restart and also handles editions that skip `SetupComplete.cmd` with OEM keys. If someone signs in while first
boot is still running, First sign-in tasks wait for it to finish, for at most 2 hours. They depend on first boot,
so when it still has not finished after that they are not run: each one's log
(`C:\Windows\Temp\Task-<name>-<user>.log`) says **Failed: not run, first boot had not finished**, and you run
it by hand once first boot is done.
Old `app.json` files with only `command` and `successCodes` still work.

**Microsoft 365 Apps (Office)** goes in the reference image, not in an application pack: `OfficeSetup.exe`
from office.com exits 0 without installing anything at first boot.

One installer needs more than a silent switch:

- **Dell Command | Update 5** needs the .NET 8 Desktop Runtime and exits 4
  without it. Add the .NET 8 Desktop Runtime (**Find an app online**) and list it
  before Dell Command | Update in the template.

Some applications download with nothing to get first: every application added with **Find an app
online** keeps the publisher's address, and the builder's **Download from** box takes one by hand.
The PC needs internet at first boot; it tries 6 times, 20 seconds apart (about
two minutes), and a failed download marks the application failed in
`FirstBoot.log`. A link the server refuses (HTTP 403, 404...) is not tried
again, and once one download found no internet, the next applications try only
once.
A pack's details on the Apps and Tasks tab show where it downloads from. When the installer file is
in the pack folder anyway, it is used and nothing is downloaded.

**Find an app online** (**New app or task...** > **Find an app online**) is for every other
application: type its name (VLC, 7-Zip, Notepad++, Adobe Reader...), press
Enter or click **Search**, pick the right result and click **Add**. The
search uses Microsoft's winget catalog, so the console PC needs winget (App
Installer, on Windows 10 1809 and later and Windows 11). The new pack keeps
the publisher's download address, the silent switches and the file's SHA256
from the catalog; nothing big is downloaded when you add it. A PC maker's own
update tool (Dell Command Update, Lenovo System Update or Vantage, HP Image
Assistant) gets that maker in its **Makers** box, so it only installs on that
maker's PCs; a pack added before that, with an empty box, is treated the same way (its winget ID is in the notes or the pack name). The PC downloads
the installer at first boot and checks its SHA256. A "latest" link whose file
the publisher has since replaced (Chrome's MSI) gives
another SHA256: the file is still kept when it has a valid signature from the
publisher, and the log says so. The publisher is the one saved in the pack (read
from the catalog), matched loosely (Google = Google LLC, Zoom = Zoom Video
Communications, Inc.), and for well-known publishers (Google, Microsoft,
Mozilla, Zoom, Adobe, VideoLAN, Dell, HP, Lenovo, Cisco, Notepad++, Oracle) it
is also known from the download site, so older packs saved without a publisher
work too. Any other file is refused at once with one short line in the result;
the hashes and the signer are in the log. Add the application again to save
the new SHA256. A downloaded MSI is detected by its own product code, so a newer Chrome MSI is not reported as "not installed". Packs whose catalog entry gives no silent switch say so in their
notes; test those on a VM first. Every search is written to
`%LOCALAPPDATA%\ImagingConsole\winget-search.log` (winget's exit code and full
output); when winget itself fails, the window says why under the search box instead of
"Nothing found".

## Tasks

**Tasks** are scripts kept in the task library: a folder under `Tasks\` with the
script (and any files it needs) and a `task.json`. Make them on the **Apps and Tasks** tab (**New app or task...** > **A task (script)**),
or with **New task...** on the template editor's Tasks page:

1. Start from a **Ready-made** script (`config\task-templates.json`): sync the clock,
   turn on Remote Desktop, no sleep on mains power, remove consumer Store apps,
   copy the deployment logs to a share, set the wallpaper (Enterprise/Education),
   Dell Command | Update, HP Image Assistant updates and Lenovo Thin Installer updates (extract the tool
   into the task's folder first). The ones marked *verify* are best guesses to test on a VM.
   Or type the script in the editor, or import a file, or a folder when the script
   needs other files next to it. The file name says how it runs: `.ps1` with
   Windows PowerShell (`-ExecutionPolicy Bypass`), `.cmd`/`.bat` with cmd, `.exe`
   as a program.
2. Choose **when** it runs by default: **After the image** (in WinPE before the restart,
   `%OSDRIVE%` is the new Windows), **First boot** (as SYSTEM after the applications)
   or **First sign-in** (as the first user who signs in). The **Runs** column of the
   list says the same. In `task.json` they are `POSTIMAGE`, `FIRSTBOOT` and `FIRSTLOGON`.
3. Set its arguments, success exit codes, timeout, and whether a failure stops the
   deployment (After the image only; later a failure is logged and shown as a warning).
4. Limit **which PCs** run it by maker and model, as for applications.

```json
{
  "description": "School wallpaper", "script": "script.ps1", "type": "powershell",
  "arguments": "-Path C:\\Windows\\Web\\Wallpaper\\School.jpg", "phase": "FIRSTBOOT",
  "timeoutMinutes": 30, "successCodes": [0], "stopOnFailure": false,
  "requirements": { "makers": [], "models": [] }
}
```

In the template editor's **Tasks** page, pick a task under **Available** and
**Add >** (or double-click it): it goes in the **Run order**, where you set when it
runs, its order (**Up**/**Down**) and, in **Arguments**, extra arguments for that
template. A plain command saved by an older version no longer runs: it shows as
**Command**, and the template is refused until you replace it with a task. A missing or broken task stops the
deployment in WinPE before the disk is erased. USB sticks get the whole `Tasks`
folder with the templates. The deploy summary (wizard and `Deploy.log`) lists
the tasks. After the image and First boot runs are logged to
`C:\Windows\Temp\Task-<name>.log` on the PC (and `Deploy.log` or
`FirstBoot.log`), first boot results go to `C:\Windows\Temp\DeployResult.txt`,
and each First boot task is a post-deploy check on the Dashboard. First sign-in tasks
are kept in `C:\ProgramData\ImagingTool\Tasks` and run through
`Run-LogonTask.ps1` with the same timeout and success codes, logged to
`C:\Windows\Temp\Task-<name>-<user>.log`.
