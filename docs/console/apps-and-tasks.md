# Apps and Tasks tab

[Back to the README](../../README.md)

One list of application packs and task scripts, with
when each runs. **Find an app online** (at the top) adds an application from the winget catalog
(see Applications and Tasks below). **New application...** opens the pack builder, **New task...**
the task editor; double-click a row (or right-click, **Edit...**) to change it, right-click **Delete**
(or the Delete key) to delete it. The selected row's install command and detection show under the list.

## Applications

**Applications** are packs: a folder under `Applications\` with the installer
(and any files it needs) and an `app.json`. Build them on the **Apps and Tasks**
tab, or with **New application...** in the answer file editor:

1. Pick the installer file, or a folder when it needs files next to it.
   The editor reads its type at once (MSI, MSIX, NSIS, Inno Setup, InstallShield, WiX
   Burn, Advanced Installer, Squirrel), name, version, publisher and MSI product
   code, and fills in the silent command and a detection rule.
   Changing the installer type changes the silent command too, unless you typed it.
   There is one **Name** box (the folder under `Applications` is made from it);
   version and publisher come from the installer and are shown, not typed.
2. Or pick a **template** from `config\app-templates.json` (it fills the form in at once,
   and an installer that matches one picks it by itself). There are templates
   for Lenovo System Update, Dell Command Update, Teams (new Teams, offline MSIX),
   Zoom, VLC, Lansweeper LsAgent, MirrorOp and a generic softphone. The ones marked
   *verify* are best guesses to test on a VM first.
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
instead of after its whole timeout, so the PC does not stay on "Please wait"
(Office's setup is left to its timeout). Results go to
`C:\Windows\Temp\FirstBoot.log` and `C:\Windows\Temp\DeployResult.txt`, and
each installer's own output to `C:\Windows\Temp\App-<name>.log`, as a task's does.
First boot starts from `SetupComplete.cmd`. Windows skips that script when it
activates with an OEM product key (Dell, HP and Lenovo PCs have one in the
firmware) on editions other than Enterprise, so the unattend also creates a
startup task, `ImagingTool\FirstBoot`, that starts it five minutes after boot.
Only the first of the two runs it; the first line of `FirstBoot.log` says which.
Old `app.json` files with only `command` and `successCodes` still work.

Two installers need more than a silent switch:

- **Microsoft 365 Apps (Office).** `OfficeSetup.exe` from office.com exits 0
  without installing anything. Use the Office Deployment Tool's `setup.exe`
  with a `configuration.xml` next to it (template `Microsoft-365-Apps`, sample in
  `config\office-configuration.xml`). Each USB build and each reimage first
  downloads the Office files into the pack on the console PC (`setup.exe
  /download`, refreshed every 14 days or when `configuration.xml` changes, older
  versions removed), so every PC installs Office from its own copy instead of
  downloading 2-3 GB from Microsoft; the internet stays as a backup. On the PC,
  the pack's own `configuration.xml` is used (found by name in the pack folder),
  made silent (no Office window, EULA accepted), and a `SourcePath` the PC can't
  reach is dropped, as is a `Logging` or `DownloadPath` folder from the console
  PC. Office writes its own log to `C:\Windows\Temp`. Office gets at least 60 minutes.
- **Dell Command | Update 5** needs the .NET 8 Desktop Runtime and exits 4
  without it. Add the `DotNet-Desktop-Runtime-8` application and list it
  before Dell Command | Update in the answer file.

Some applications are ready to download with nothing to get first, because
`config\app-templates.json` has a `download` address for them: .NET 8 Desktop
Runtime, Microsoft 365 Apps (Office Deployment Tool plus
`config\office-configuration.xml`), Teams, Zoom, Google Chrome and Firefox.
The PC needs internet at first boot; it tries 6 times, 20 seconds apart (about
two minutes), and a failed download marks the application failed in
`FirstBoot.log`. A link the server refuses (HTTP 403, 404...) is not tried
again, and once one download found no internet, the next applications try only
once.
To make one, click **New application...** on the Apps and Tasks tab and pick the
template with the installer left empty: the pack gets the publisher's
link (and, for Office, `configuration.xml`). A pack's details on the Apps and
Tasks tab show where it downloads from, and the builder's **Download from**
box takes any other address. When the installer file is
in the pack folder anyway, it is used and nothing is downloaded.

**Find an app online** (on the Apps and Tasks tab) is for any other
application: type its name (VLC, 7-Zip, Notepad++, Adobe Reader...), press
Enter or click **Search**, pick the right result and click **Add**. The
search uses Microsoft's winget catalog, so the console PC needs winget (App
Installer, on Windows 10 1809 and later and Windows 11). The new pack keeps
the publisher's download address, the silent switches and the file's SHA256
from the catalog; nothing big is downloaded when you add it. The PC downloads
the installer at first boot and checks its SHA256. A "latest" link whose file
the publisher has since replaced (Chrome's MSI, Office's `setup.exe`) gives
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
output); when winget itself fails, the status line says why instead of
"Nothing found".

## Tasks

**Tasks** are scripts kept in the task library: a folder under `Tasks\` with the
script (and any files it needs) and a `task.json`. Make them on the **Apps and Tasks** tab (**New task...**),
or with **New task...** on the answer file editor's Tasks page:

1. Start from a **template** (`config\task-templates.json`): sync the clock,
   turn on Remote Desktop, no sleep on mains power, remove consumer Store apps,
   copy the deployment logs to a share, set the wallpaper (Enterprise/Education),
   Dell Command | Update, HP Image Assistant updates and Lenovo Thin Installer updates (extract the tool
   into the task's folder first). The ones marked *verify* are best guesses to test on a VM.
   Or type the script in the editor, or import a file, or a folder when the script
   needs other files next to it. The file name says how it runs: `.ps1` with
   Windows PowerShell (`-ExecutionPolicy Bypass`), `.cmd`/`.bat` with cmd, `.exe`
   as a program.
2. Choose **when** it runs by default: `POSTIMAGE` (in WinPE before the restart,
   `%OSDRIVE%` is the new Windows), `FIRSTBOOT` (as SYSTEM after the applications)
   or `FIRSTLOGON` (as the first user who logs on).
3. Set its arguments, success exit codes, timeout, and whether a failure stops the
   deployment (POSTIMAGE only; later a failure is logged and shown as a warning).
4. Limit **which PCs** run it by maker and model, as for applications.

```json
{
  "description": "School wallpaper", "script": "script.ps1", "type": "powershell",
  "arguments": "-Path C:\\Windows\\Web\\Wallpaper\\School.jpg", "phase": "FIRSTBOOT",
  "timeoutMinutes": 30, "successCodes": [0], "stopOnFailure": false,
  "requirements": { "makers": [], "models": [] }
}
```

In the answer file editor's **Tasks** page, pick a task under **Available** and
**Add >** (or double-click it): it goes in the **Run order**, where you set when it
runs, its order (**Up**/**Down**) and, in **Arguments**, extra arguments for that
answer file. A plain command saved by an older version still runs and shows as
**Command**; for a new one, make a task. A missing or broken task stops the
deployment in WinPE before the disk is erased. USB sticks get the whole `Tasks`
folder with the answer files. The deploy summary (wizard and `Deploy.log`) lists
the tasks. POSTIMAGE and FIRSTBOOT runs are logged to
`C:\Windows\Temp\Task-<name>.log` on the PC (and `Deploy.log` or
`FirstBoot.log`), first boot results go to `C:\Windows\Temp\DeployResult.txt`,
and each FIRSTBOOT task is a post-deploy check on the Dashboard. FIRSTLOGON tasks
are kept in `C:\ProgramData\ImagingTool\Tasks` and run through
`Run-LogonTask.ps1` with the same timeout and success codes, logged to
`C:\Windows\Temp\Task-<name>-<user>.log`. A plain command in the list runs the
same way in every phase (`cmd /c`, exit code 0 is success, 60 minute timeout,
its own log named after the command); a POSTIMAGE command that fails stops the
deployment, and a FIRSTBOOT one is a post-deploy check like the library tasks.
