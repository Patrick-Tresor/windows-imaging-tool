# The console window

[Back to the README](../../README.md)

Double-click `ImagingConsole.cmd` on a Windows admin PC (it asks for admin rights). Only the console window
opens: the PowerShell window behind it stays hidden. If the console stops on an error, a message says so and
the details go to `%LOCALAPPDATA%\ImagingConsole\console-error.log`.
Errors the console carries on after (a list that could not refresh, a check that could not run) are written
there too, one line each with the time and the file and line they came from, so a click that seems to do nothing
leaves a trace.
The navigation menu shows the tool's version (under **Imaging Console**, beside the logo), `v1.NN`, where NN counts the pull requests merged since v1.00
(from `src\version.txt` in a downloaded zip, or git in a clone). The same number is written on every
stick and network boot image, in WinPE and at the top of `Deploy.log`. When a plugged-in stick is older than
the console, or was built before Deploy Settings last changed something WinPE reads, the Media tab's title band
says why and **Update USB** updates it (an older network boot image is
rebuilt by **Reimage...** itself). USB stick and network boot image builds show as cards in
one **Progress** window; captures, image updates and rollbacks show in the image's row on the Images
tab, driver downloads in the model's row on the Driver Library, and Reinstall agent and reimages in each
PC's row on the Computers tab (right-click a row for **What happened** and **Clear the message**). A job that worked leaves it 10 seconds after it ends, and the window closes
by itself once nothing is left; a failed job, or one with a failed row (such as an application not downloaded), stays, with its log. **Show progress** in the navigation menu opens
it again after you close it.

## Getting around

The menu groups pages by task. At 1200 by 660 or larger, the menu runs down the left side. In narrower or shorter windows it moves above the page, keeping the current selection. **Home** summarizes the library and recent deployments.
While the console checks driver folders, Home shows **Checking driver packs**. If a folder is missing,
empty or unreadable, open **Driver Library** to see which pack needs attention.

To change where the console stores content, open **Deploy Settings** > **Content root** > **Change...**.
Choose a local folder, the USB `DEPLOY` volume or a network share. The console creates the content folders
when you choose a new location. Each tab reloads when you open it.

## Working with lists

- Search in the header of **Driver Library**, **Apps and Tasks**, **Computers** or **Dashboard**.
  Search ignores capitalization. Press **Esc** in the box to clear it. Lists keep your sort order when
  you search or refresh.
- Right-click a column header on **Images**, **Driver Library** or **Computers** to choose columns.
  **Editions** and **Model pattern** start hidden. The driver **Status** and computer **Reimage**
  columns hide when they have no values.
- Point at truncated text to read it in full. Right-click a row for its actions.
  In the **Images** card view, use **Update image...**, **Versions...** or **...** on the card.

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
