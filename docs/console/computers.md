# Computers tab

[Back to the README](../../README.md)

The computers in your Active Directory, to reimage them over
the network (see [Reimage computers from Active Directory](#reimage-computers-from-active-directory)).
Right-click PCs for **Reimage...**, **Cancel reimage**, **Install agent**,
**On the PC** (**Install an app...**, **Run a task...**, **Restart...**, **Rename...**, through the PC's agent, see
below), **Look up** (**Deploy history**: every deployment of that PC with date, result, answer file, image and
time; **BitLocker recovery key** and **LAPS password**, read from the PC's computer account, the newest key or
the password copied to the clipboard; your account needs the right to read them), **Delete old AD account...**,
**Open the log** and **Clear the message**. Lookups open in a Details window whose text you can select, with
**Copy all**. Right-click a column header to hide or show columns (remembered).
**Installed apps** (double-click a PC, or right-click > **Look up**) lists every app installed on that
PC with its version and publisher, a search box, **Copy list** and **Install an app...** (through its agent): from the list its agent sends every 6 hours.
Hints such as "Select one or more PCs first" show in the status bar, not in a pop-up. From the PC's agent, a **Health**
column (point at it for the details; orange when it needs a look) names the worst problem: a disk Windows calls
unhealthy or 80% worn, a battery under 60%, less than 10 GB free on C:, or **Updates behind** when the last
Windows update installed is more than 45 days old. A reimage names the PC by the
answer file, so a PC that had another name leaves its old computer account behind: its row says
**Renamed to ...: old account**, and right-click **Delete old AD account...** deletes it (with the Deploy
Settings account, which needs the right to delete computer objects).

### Reimage computers from Active Directory

The **Computers** tab lists the computers in your domain and reinstalls Windows
on the ones you pick, with nobody at the PCs.

1. The tab connects by itself the first time you open it, with the account
   and saved password from the Deploy Settings tab (or your own sign-in when
   none is set there). Not joined to the domain? Type a **Domain controller**
   in Deploy Settings, section 1 (Network share and account). The domain comes from the domain controller's
   full name (`dc01.corp.local`), the account (`user@corp.local`) or the
   console PC. If it could not connect, press Enter in the box over the list to try again.
2. One box over the list (**Name or IP**): typing keeps only the rows that contain the text. Enter asks
   Active Directory again with it: part of a name (`LAB` or `LAB-*`), an IP address, or a name
   and its IP (`GWHZLG3 10.1.2.34`) when DNS has an old address; the list then shows what it found, the box
   empties and the status line says what was searched (Enter on the empty box lists every PC again). The whole domain is searched. Servers, domain controllers and disabled accounts
   are left out. Each row shows the IP address, OU, Windows version, last
   logon and its agent. A PC with no agent checking in gets a network check on
   every search (press Enter again to check again); a PC whose agent checks in is not
   checked, since Reimage goes through the agent. The list shows right away; the **Agent** column of a PC with no agent says
   **None, checking...** while the network check runs in the background (a few seconds, however many PCs), then
   fills in. A PC with several
   addresses (a second adapter, a dock, a VPN) is tried at each, and the one that
   answers best is shown; an agent's reported address is tried first. A PC typed by IP that is
   not in Active Directory (a laptop outside the domain) is not listed: the status line says so (it can't
   have the agent, so reimage it from the USB stick). The **Agent** column says
   what each PC's agent last reported, for example **v1.35, seen 2 min ago**
   (**updating** while the console sends it the new agent, **old** when it needs
   **Install agent** once, **off** when it has not checked in for 15 minutes).
   For a PC with no agent it says how **Install agent** can reach it (point at it
   for details):
   - **None, PC online**: PowerShell remoting (WinRM) or file sharing answers.
     Without remoting, the console
     goes through the PC's admin share (`\\PC\ADMIN$`, `\\PC\C$`) and a
     one-time SYSTEM service that it deletes right after, the way Windows admin
     tools do. Some antivirus products block services that start PowerShell;
     the progress window then says the PC did not run the command.
   - **None, PC blocked**: the PC is on, but its firewall blocks both. Allow
     *File and Printer Sharing (SMB-In)*, or turn on remoting
     (`Enable-PSRemoting -Force`, or for a whole OU the Group Policy *Computer
     Configuration > Administrative Templates > Windows Components > Windows
     Remote Management > WinRM Service > Allow remote server management
     through WinRM* plus the firewall rule *Windows Remote Management (HTTP-In)*).
   - **None, name not found**: its name does not resolve from the console PC. Use a domain
     controller as the console PC's DNS server.
   - **None, PC off**: it is off or asleep, or a firewall drops everything.
3. Once: set **Network share** on the Deploy Settings tab. **Reimage...** builds
   the network boot image first when there is none, or when it is older than the
   tool, maps another share or predates the last Deploy Settings save (a few
   minutes, a card in the Progress window; the reimage starts when it is done).
   It is WinPE with the deploy tool in `Boot\` on the content root, without a
   WinPE password (nobody is there to type it).
4. Select the PCs (Ctrl+click, Shift+click), right-click and choose **Reimage...**. One window
   shows the PCs, the **Answer file** and **When** (both remembered for the next time), and what will
   happen to them; **Erase and reimage** starts it. Each PC is named by the answer file (for example its serial) and joins back into the OU it is in;
   its old computer account stays in Active Directory if the name changed.
   Reimage goes through each PC's agent only. A PC without an agent checking in
   gets it first (as with **Install agent**, while the network boot image builds
   if it needs to) and is reimaged once it checks in; one the agent can't reach
   is left as it is. A PC outside the domain can't have the agent: reimage it
   from the USB stick.
   **When** is **Now**, or a time of day (18:00 to 06:00 in the list, or type one such as 21:30): the next
   time the clock shows it, today or tomorrow. Each PC's agent gets the signed job right away, says
   **Scheduled** in its check-in (the Reimage column shows **Scheduled 20:00: <answer file>**) and
   restarts the PC at that time by itself, so the console PC need not stay on; the PCs must. A job
   whose PC was off at that time expires an hour later. **Cancel reimage** removes a scheduled one too.
   An agent from before scheduled reimages is refused (it updates itself within minutes while the
   console is open; then try again).
   **Files only on these PCs**: each agent counts, about once an hour, the files in every profile's
   Desktop, Documents and Downloads (not shortcuts, not OneDrive files or folders moved to OneDrive, not
   system profiles). The Reimage window names the PCs and users that have some, for example
   `PC-114: jdoe: 34 file(s), 120 MB`, so they can be copied first. Nothing is copied for you.

For each PC, the console (Start-RemoteReimage.ps1): checks from its agent's
check-in that it answers with its own name, starts in UEFI mode, has a BIOS
serial of its own and a network cable (WinPE has no Wi-Fi); writes
`Reimage\<serial>.json` on the share; and gives the agent a signed job. The agent
copies the network boot image to `C:\_ImagingBoot`, adds a one-time
boot entry for it (no PXE or WDS needed), suspends BitLocker for that one
restart and restarts the PC after a 60 second warning (a window with a countdown,
**Reboot now** and **Close** for whoever is signed in). WinPE maps the share,
takes the job for its serial (and UUID), and deploys that answer file with the
PC's name and OU after a 15 second countdown (a key there opens the wizard).
At the end it restarts into Windows. The progress window lists each PC until
its deploy starts; from there it is on the Dashboard.

Needs:
- The agent on the PCs (deploys put it there; **Install agent** for older PCs).
- The answer file and its image on the network share; the console checks.
- An answer file whose passwords are encrypted in it, or on the share: a
  reimaged PC never waits for someone to type one.
- Domain join of a computer account that already exists: since the October 2022
  Windows updates the join account must be the one that created it, a Domain
  Admin, or allowed by the *Domain controller: Allow computer account re-use
  during domain join* policy. Otherwise the join fails at first boot (error 0xaac).

Right-click a PC and pick **Cancel reimage** to remove its waiting job. A PC that already restarted into WinPE
then waits at the wizard for someone at its screen.

#### The agent on imaged PCs

Every PC deployed while a network share is set on the Deploy Settings tab gets
a small agent, from the share or from a USB stick (even when WinPE could not
reach the share: the agent checks in once Windows can): a SYSTEM scheduled task (`ImagingTool\Agent`, PowerShell, in
`C:\ProgramData\ImagingTool\Agent`, administrators only) that starts with
Windows and keeps running. It opens no port: everything goes through files on
the share, written as the computer account, like first boot's status.

- **Check-in**: every 5 minutes it writes `Status\Agents\<serial>.json`: name,
  serial, IP addresses, model, image and answer file, deploy result, who is
  signed in, free space on C:, and about every 6 hours the disk and battery health and the last Windows
  update (the **Health** column), plus its installed programs in
  `Status\Agents\Programs\<serial>.json` (for **Installed apps**). The Computers tab's **Agent** column says its
  version and when it last checked in (point at it for the details), and the IP column uses the agent's address when the network check
  found none. The Dashboard's **Last seen** column shows the same for each
  deployment, and a line above its list names the agents that have not checked
  in for over a day (up to two weeks): those PCs are off or their agent stopped.
- **Updates**: the **Agent** column on the Computers tab says **updating** or
  **old** after the version when the agent is not the console's. While the Computers tab or the Dashboard is open, the
  console sends each online agent whose code differs from its own the new agent
  as a signed update job; the agent checks the files, puts them in place and
  starts again. An agent from before updates (old) needs **Install agent** once.
- **Failed apps**: an hour after first boot, then hourly (up to 3 tries), the
  agent installs again the applications that failed at first boot.
- **Install an app, run a task, restart, rename**: right-click a PC whose agent is checking in, **On the PC**. **Install an app...**
  sends the pack you pick as a signed job, installed as first boot does. **Run a task...** sends a task from the
  task library the same way; the agent runs it now as SYSTEM with its timeout and success codes (a FIRSTLOGON
  task too, so not as the user; a POSTIMAGE task asks first, as it was made for WinPE). Its output goes to
  `C:\ProgramData\ImagingTool\Agent\Logs\Task-<name>.log` and the result to the Agent column. **Restart...** restarts it after
  2 minutes, with a notice to whoever is signed in. **Rename...** (the serial number is suggested) renames it
  and restarts it. A domain may refuse a rename made by the PC itself: the row then says why, and renaming the
  account in Active Directory is the way.
- **Reimage through the agent**: **Reimage...** needs an agent that checked in
  within the last 15 minutes (it installs one first on a PC that has none), and
  no WinRM or file sharing. The console writes
  the usual `Reimage\<serial>.json` job for WinPE, then puts a job it signed and
  a copy of the network boot image in `Status\Agents\Jobs\<serial>\`. The agent
  looks for a job every minute, copies the boot image, checks its SHA-256, and
  restarts into WinPE from its own disk with the same 60 second notice. If the
  agent has not taken the job within 10 minutes, that PC is not reimaged and
  its row says why.
- **Install agent** puts it on PCs imaged before it existed (over WinRM or the
  admin share, with your account as administrator), and waits for each one's
  first check-in. **Reimage...** does the same first for PCs with no agent. It is the only thing the console does over WinRM or the admin share.
- **On a PC the console can't reach** (WinRM and file sharing blocked): on that
  PC, right-click `\\<server>\<share>\Agent\Install-Agent.cmd` and pick **Run as
  administrator**. The console keeps that folder up to date (the agent files and
  `agent.json` with the status folder and its public key, nothing secret) each
  time the Computers tab opens. It runs the same installer as Install agent
  (`Install-RemoteAgent.ps1 -Here`) and waits for the first check-in.

Security: any domain PC can write in `Status`, so a job only counts when the
console signed it (RSA 3072, SHA-256) with its private key,
`config\secrets\agent-key.xml` on the content root (made at the first media
build; it never goes on a stick). The public key goes into every boot.wim and
on each PC. A job names the PC's serial, UUID and agent id (new at every
deploy, so an old job can't reimage it again), expires after an hour, and runs
once. The job's folder is readable only by administrators, the console's
account and that PC's computer account, since boot.wim holds the answer file key.

A reimage needs a network cable (or dock) on the PC: WinPE has no Wi-Fi. A PC
whose agent says it is on Wi-Fi only is not restarted. In WinPE the deploy waits
up to 90 s for an address, then tries the share by the path as set, the server's
full name and its IP addresses (recorded in `config\share-hosts.json` when the
boot image is built), again for a minute.

Needs: `Domain Computers` with modify rights on the share's `Status` folder (as
for the Dashboard), and Change on the share. When the share is on the console
PC, **Install agent** and **Reimage...** add both by themselves (never taking
anything away); on another server, set them there. A PC that installs but does
not check in shows why in its progress row, read from the agent's log over the
same way in (for example "the PC's computer account may not write to the
share"). And PCs in the domain (outside it the share can't tell who
the PC is). Rebuild the sticks and the network boot image once, so deploys put
the agent on and trust this console's key. The agent comes with each deploy,
and the console updates it after a tool update (see Updates above).
It checks in every 30 seconds. Its log on the PC:
`C:\Windows\Temp\ImagingAgent.log`. To try it by hand on a PC, as
administrator: `powershell -File C:\ProgramData\ImagingTool\Agent\ImagingAgent.ps1 -Once`.
