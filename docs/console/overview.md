# The console window

[Back to the README](../../README.md)

Double-click `ImagingConsole.cmd` on a Windows admin PC (it asks for admin rights). Only the console window
opens: the PowerShell window behind it stays hidden. If the console stops on an error, a message says so and
the details go to `%LOCALAPPDATA%\ImagingConsole\console-error.log`.
The side bar shows the tool's version, `v1.NN`, where NN counts the pull requests merged since v1.00
(from `src\version.txt` in a downloaded zip, or git in a clone). The same number is written on every
stick and network boot image, in WinPE and at the top of `Deploy.log`. When a plugged-in stick is older than
the console, or was built before Deploy Settings last changed something WinPE reads, the Media tab's
**Check selected stick** button turns blue as **Update selected stick** and the status line says so (an older network boot image is
rebuilt by **Reimage...** itself). USB stick and network boot image builds show as cards in
one **Progress** window; captures, image updates and rollbacks show in the image's row on the Images
tab, driver downloads in the model's row on the Driver Library, and Reinstall agent and reimages in each
PC's row on the Computers tab (right-click a row for **Open the log** and **Clear the message**). A job that worked leaves it 10 seconds after it ends, and the window closes
by itself once nothing is left; a failed job, or one with a failed row (such as an application not downloaded), stays, with its log. **Show progress** in the side bar opens
it again after you close it.

The window has a dark side bar on the left: the logo and version at the top, the pages with an
icon each in three groups (Prepare, Deploy, Settings), and at the bottom the **content root** with
**Browse...** and **Open** (plus **Show progress** while a job runs). The page shows on a white card
on the right, with a status line under it. Pick a **content root** (a local folder, the USB `DEPLOY` volume, or
the share) with **Browse...**; a new folder gets the content folders right away. Each tab
reloads when you open it, so there are no Refresh buttons.
The long lists (drivers, apps and tasks, computers, the dashboard) have a **Filter rows**
search box beside the page title: type to keep only the rows that contain the text (any column, case-insensitive); empty (or Esc in the box) shows all again.
Right-click a column header on Images, Driver Library or Computers to show or hide columns; Images
**Editions** and Driver Library **Model pattern** start hidden.
Each page has a one-line intro; point at it for the details. Row actions are in each list's right-click
menu (the buttons under a list add something new or run the page's main action). The pages follow the work, top to bottom; each has its own page of documentation (see the README).
