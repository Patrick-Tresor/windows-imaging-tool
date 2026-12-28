# Requirements

The imaging tool has no package manifest and no PowerShell module dependencies. Everything it runs is part of
Windows, WinPE or the Windows ADK, plus a few optional downloads. This page lists them. The machine-readable list
is `src/Requirements.psm1` (`Get-ToolRequirements`). `tests/Requirements.Tests.ps1` fails in CI when a script in
`src` runs a program that is not in that list, or when an entry is missing from this page.

## Admin console PC

- Windows 10 or 11 x64, run as administrator (the console relaunches itself elevated).
- Windows PowerShell 5.1 and .NET Framework 4.7.2 or later (WPF). Both come with Windows 10 and 11.
- **Windows ADK** (Deployment Tools) and its **WinPE add-on**, the same version. The console's Media tab and
  `New-DeploymentMedia.ps1` check them (`src/AdkCheck.psm1`) and say what is missing before a build starts.

| Program | Needed to |
| --- | --- |
| dism.exe | capture images, add updates, build WinPE, pack driver folders |
| reg.exe | read a captured image's registry |
| robocopy.exe | copy driver packs, copy the content to site copies |
| expand.exe | open vendor driver catalogs (.cab) |
| takeown.exe, icacls.exe | put the logo wallpaper in WinPE, limit files to administrators |
| fsutil.exe, compact.exe, mountvol.exe | make a VM disk copy mountable for capture, turn off short names on the stick |
| taskkill.exe | stop an installer that timed out, or a capture the operator cancelled |
| sc.exe, schtasks.exe | start a reimage through a PC's admin share when WinRM is off |
| notepad.exe | open logs |
| cmd.exe, powershell.exe | run the build, capture and download scripts |
| Get-Disk, Get-Partition, Get-CimInstance | find USB sticks and disks, read PC models |

Optional, each for one feature (the feature says what is missing when it is used):

| Program | Where it comes from | Needed for |
| --- | --- | --- |
| winget.exe | App Installer (Microsoft Store) | **Find an app online** on the Apps and Tasks page |
| qemu-img.exe | QEMU for Windows (download, add to PATH) | capturing a VM disk that is not VHD/VHDX (VMDK) |
| tar.exe | Windows 10 1803 or later | extracting a driver pack its own installer refuses to extract |
| nbtstat.exe | Windows | naming a PC on the Computers tab from its IP address |

## WinPE (the stick or network boot image)

Built by the console from the ADK. The build adds these optional components (`Get-WinPEComponentNames` in
`src/AdkCheck.psm1`): WinPE-WMI, WinPE-NetFX, WinPE-Scripting, WinPE-PowerShell, WinPE-StorageWMI,
WinPE-DismCmdlets, WinPE-SecureStartup and WinPE-Dot3Svc.

Before the wizard opens and before anything is erased, the deploy checks that WinPE has everything it runs
(`Assert-WinPETools` in `src/Deploy-Image.Plan.ps1`). If one is missing it stops with one line, "This WinPE is
missing ...", and the log says what each is for. Rebuild the stick or boot image from the console to fix it.

| Program or command | From | Needed to |
| --- | --- | --- |
| dism.exe | WinPE | apply the image, add drivers and language packs |
| diskpart.exe | WinPE | partition the disk Windows goes on |
| bcdboot.exe | WinPE | write the new Windows' boot files |
| bcdedit.exe | WinPE | start the new Windows on the next restart (BootNext) |
| reg.exe | WinPE | set up sysprep at first start in the new Windows' registry |
| icacls.exe | WinPE | limit staged files and the agent to administrators |
| wpeutil.exe | WinPE | wait for the network, restart and shut down |
| drvload.exe | WinPE | load storage and network drivers from the stick when WinPE has none |
| net.exe | WinPE | connect to the network share |
| cmd.exe | WinPE | run tasks and the command prompt |
| powershell.exe | WinPE-PowerShell | show the progress window |
| Get-Disk, Get-Partition | WinPE-StorageWMI | find the internal disk and tell it from the USB stick |
| Get-CimInstance | WinPE-WMI | read the PC's maker, model, serial and memory |
| netsh.exe | WinPE-Dot3Svc | 802.1X wired sign-in, only when network sign-in is set (optional) |

## Deployed Windows and the reference PC

All part of Windows: schtasks.exe (first boot, the agent and sysprep at deploy run as SYSTEM tasks), gpupdate.exe
(fetches the domain's BitLocker policy before first boot saves the recovery key to AD), shutdown.exe,
bcdedit.exe (reimage from Windows), icacls.exe, cmd.exe, powershell.exe, taskkill.exe, dism.exe sysprep.exe
(`C:\Windows\System32\Sysprep`) and reagentc.exe (keeps Windows Recovery in the capture; the deploy runs the image's
own copy to set it up on the Recovery partition).

## Network and outside services

- **Network share** (SMB, TCP 445) for the content root, with the share account in Deploy Settings. The Status
  folder must let the PCs' computer accounts (Domain Computers) write, so first boot and the agent can report.
- **Computers tab**: only the share (the agents' check-ins); no Active Directory. **Reinstall agent** uses WinRM (TCP 5985)
  or, when WinRM is off, the PC's admin share (`ADMIN$`) and the service control manager.
- **Downloads from the console PC** (only when those features are used): Dell (downloads.dell.com), HP
  (hpia.hpcloud.hp.com, ftp.ext.hp.com) and Lenovo (download.lenovo.com) driver catalogs and packs; the
  Microsoft Update Catalog (www.catalog.update.microsoft.com) for image updates; winget's package list
  (raw.githubusercontent.com/microsoft/winget-pkgs).
- **Downloads at first boot**: an application pack with a download link fetches its installer from the publisher.
  A PC without internet access needs the installer inside the pack instead.

## What the automated tests cover, and what only hardware can

Every pull request runs on a Windows runner, in Windows PowerShell 5.1 (as WinPE and the console) and
PowerShell 7: every script parses and every window loads, the console starts and opens every page, the unit
suites run, each deploy step's failure paths run with stand-ins for WinPE, the disks and the native tools
(`tests/DeploySteps.Tests.ps1`), and a whole deployment runs from WinPE through first boot with stand-ins for
diskpart, DISM, bcdboot and the hardware (`tests/DeployEndToEnd.Tests.ps1`).

The runner cannot boot WinPE, apply a real image, inject real drivers, change firmware boot order, write a USB
stick, sign in to 802.1X, run vendor installers, or join a real domain. Those are checked by hand, in order, with
[HARDWARE-TESTS.md](HARDWARE-TESTS.md). After a change to the deploy or the build, rebuild (or update) the stick
before testing: an old stick runs the old code. The deploy log's first line gives the tool version that built it.
