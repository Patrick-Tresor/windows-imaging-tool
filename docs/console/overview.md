# The console window

[Back to the README](../../README.md)

Double-click `ImagingConsole.cmd` on a Windows admin PC (it asks for admin rights). Only the console window
opens: the PowerShell window behind it stays hidden. If the console stops on an error, a message says so and
the details go to `%LOCALAPPDATA%\ImagingConsole\console-error.log`.
The top menu shows the tool's version (under **Imaging Console**, beside the logo), `v1.NN`, where NN counts the pull requests merged since v1.00
(from `src\version.txt` in a downloaded zip, or git in a clone). The same number is written on every
stick and network boot image, in WinPE and at the top of `Deploy.log`. When a plugged-in stick is older than
the console, or was built before Deploy Settings last changed something WinPE reads, the Media tab's
**Check selected stick** button turns blue as **Update selected stick** and its tooltip says why (an older network boot image is
rebuilt by **Reimage...** itself). USB stick and network boot image builds show as cards in
one **Progress** window; captures, image updates and rollbacks show in the image's row on the Images
tab, driver downloads in the model's row on the Driver Library, and Reinstall agent and reimages in each
PC's row on the Computers tab (right-click a row for **What happened** and **Clear the message**). A job that worked leaves it 10 seconds after it ends, and the window closes
by itself once nothing is left; a failed job, or one with a failed row (such as an application not downloaded), stays, with its log. **Show progress** at the right of the top menu opens
it again after you close it.

The window has a dark menu across the top: the logo and version on the left, then the pages in the
order of the work (Home, then Prepare, Deploy and Settings, with a short rule between the groups) and
**Show progress** on the right while a job runs. Each page starts with a white title band that holds its name
(the same as its name in the top menu), an (i) to point at for what the page is for, and its main button at the
right (such as **Capture an image...** on Images, **Erase and build...** on Media, **Save** on Deploy Settings); there is
no status line at the bottom of the window. Images
show as cards, each with its own **Update image...**, **Versions...** and **...** (more) buttons. Pick the **content root** (a local folder,
the USB `DEPLOY` volume, or the share) on **Deploy Settings** > **Content root** with **Change...**; a new folder
gets the content folders right away. Each tab
reloads when you open it, so there are no Refresh buttons.
The long lists (drivers, apps and tasks, computers, the dashboard) have a **Filter rows**
search box beside the page title: type to keep only the rows that contain the text (any column, case-insensitive); empty (or Esc in the box) shows all again.
Right-click a column header on Images, Driver Library or Computers to show or hide columns; Images
**Editions** and Driver Library **Model pattern** start hidden.
Lists stay one line a row: text too long for its column ends with "..." and shows in full when you point at it, and
a list ends after its last row. A column that is empty in every row (Driver Library **Status**, Computers **Reimage**)
hides until a row has something in it. Row actions are in each list's right-click
menu (the buttons under a list add something new or run the page's main action). The pages follow the work, top to bottom; each has its own page of documentation (see the README).

## What happened

Nothing in the console opens a log in Notepad any more. Wherever a log is behind something (a Progress
card, the right-click menu of an image, a driver model or a PC, the Dashboard, the capture wizard's disk
check, and the progress window in WinPE), **What happened** reads the log and shows a window with:

- a verdict (Failed, Finished with warnings, No problems) and one sentence on what went wrong and where;
- one card per problem: its title, what the log says, **Why** and **What to do** for problems the tool knows
  (no storage driver in WinPE, a 403 download, a Store app blocking sysprep, a pending restart, a bad product
  key, an unreachable share, a refused password or join account, a full disk, access denied, a file in use,
  the antivirus, WinRM, Wi-Fi only, the ADK, DISM errors, the maker's catalog, Office, .NET 8, BitLocker...);
  the same message repeated (a retry loop) is one card with a count; the log lines around it are folded under
  **Log lines**;
- when the log has no problem line (a run that just stopped), its last lines;
- **Copy** (the report as text, to send to someone) and **Open full log** for the rare time every line is needed.

The rules are in `src\LogProblems.psm1` (`$KnownProblems`): add a problem there when a new one comes up.
In WinPE, a failed deploy shows the same report in the progress window's box instead of the log's last lines.
