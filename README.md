# Windows imaging tool

Capture one hardware-independent Windows 10/11 image and deploy it to compatible x64 UEFI PCs.
Deploys PCs from [any manufacturer](docs/console/driver-library.md#pcs-from-any-manufacturer): a model with no driver pack gets its drivers from Windows Update at first boot. [Automatically import drivers for any manufacturer](docs/console/driver-library.md#automatic-import-for-any-manufacturer) or use the built-in Dell, HP and Lenovo catalogs. Deploy from an offline USB stick or a network share (with a [copy at each site](docs/console/deploy-settings.md#site-copies), so remote sites don't pull the image over the WAN), on UEFI PCs, or
reimage PCs whose agent checks in with nobody at them. Built on the Windows ADK, WinPE and DISM with
PowerShell.

## What you need

- A Windows admin PC (the console PC) with the [Windows ADK and its WinPE add-on](https://learn.microsoft.com/windows-hardware/get-started/adk-install).
  The console's Media tab says when they are missing and has a **Download ADK** button.
- A content root: a local folder, or a share on a server (`\\server\Deploy`) when PCs deploy over the network.
- A reference Windows in a VM (VMware Workstation, or Hyper-V) to capture.
- A USB stick for USB deploys (any size; external hard drives and SSDs with files on them are never offered).

## First image, first stick, first deploy

1. **Open the console.** Download this repository (Code > Download ZIP, then extract it) and double-click
   `ImagingConsole.cmd`. On **Deploy Settings** > **Content root**, click **Change...** and pick the folder; a new
   folder gets its content folders at once. After an update, download the zip again.
2. **Capture the image.** Prepare the reference VM as [docs/REFERENCE-PC.md](docs/REFERENCE-PC.md) says, then
   on the **Images** tab click **Capture an image...** and follow the wizard
   ([Images tab](docs/console/images.md)). No golden image? A template can take **Windows 11 from Microsoft**
   instead: each PC downloads Windows from Microsoft at deploy ([Templates tab](docs/console/templates.md)).
3. **Add drivers.** On the **Driver Library** tab, **Add a driver pack...** for each model you have
   ([Driver Library tab](docs/console/driver-library.md)). Automatic downloads cover supported catalog models only.
4. **Make a template.** On the **Templates** tab click **New template...**: pick the image, the computer name,
   the domain, the applications and tasks ([Templates tab](docs/console/templates.md),
   [Apps and Tasks tab](docs/console/apps-and-tasks.md)).
5. **Build the stick.** On the **Media** tab pick the USB disk and the templates
   and click **Build media** ([Media tab](docs/console/media.md)).
6. **Deploy.** Boot the PC from the stick (Dell F12, HP F9, Lenovo F12), pick the
   template and click **Deploy** ([Deploying a PC](docs/console/deploying.md)). Follow it on the
   **Dashboard** tab when a network share is set on the **Deploy Settings** tab.

## The console, page by page

- [The console window](docs/console/overview.md): top menu, content root, version, progress, filters.
- [Images](docs/console/images.md): capture, update with Windows updates, versions and rollback.
- [Driver Library](docs/console/driver-library.md): find, import and match driver packs; newer and missing packs.
- [Apps and Tasks](docs/console/apps-and-tasks.md): application packs (and **Find an app online**) and task scripts.
- [Templates](docs/console/templates.md): deployment profiles, passwords, the target disk.
- [Media](docs/console/media.md): USB sticks (**Offline USB** or **Network USB**), **Update USB**, command line.
- [Computers](docs/console/computers.md): the PCs whose agent checks in, the agent, reimage over the network.
- [Dashboard](docs/console/dashboard.md): live deployments, results, post-deploy checks, history.
- [Deploy Settings](docs/console/deploy-settings.md): share, WinPE account, more settings; the content root's folders.

## Layout

```
ImagingConsole.cmd   double-click to open the admin console
src/                 the scripts and modules that run in WinPE, at first boot and behind the console:
                     Deploy-Image.ps1 (deploy, with its steps in Deploy-Image.<step>.ps1), FirstBoot.ps1 (first start), New-DeploymentMedia.ps1 (USB stick
                     and network boot image), Capture-VMImage.ps1 + Prepare-Reference.ps1 (capture),
                     Update-OfflineImage.ps1, Sync-SiteContent.ps1 (site copies), Start-RemoteReimage.ps1, ImagingAgent.ps1 (the agent on imaged
                     PCs), Install-RemoteAgent.ps1, Invoke-SysprepAtDeploy.ps1, Get-DriverPacks.ps1,
                     and their *.psm1 modules; Assets\ (logo)
src/Console/         ImagingConsole.ps1 (WPF GUI, MainWindow.xaml) with one file per page in Tabs\ and shared parts
                     in Common\, the capture
                     wizard, template, application and task editors, Update image, Versions and Progress
                     windows, RowProgress.ps1 (work shown in page rows), Styles.xaml (colours and button styles),
                     ConsoleData.psm1, DriverPacks.psm1 (vendor catalogs), DriverReport.psm1
config/              default deploy-settings.json, driver-catalog.json, task-templates.json,
                     templates/Default.xml (commented sample)
winpe/               startnet.cmd (auto-starts the deploy or capture in WinPE)
docs/                ARCHITECTURE.md (how it works), REQUIREMENTS.md (what it needs from Windows, the ADK and the
                     network), HARDWARE-TESTS.md, REFERENCE-PC.md, console/ (one page per tab)
tests/               Run-All.ps1 (every suite, as CI runs them), *.Tests.ps1 (pwsh -File tests/<name>.Tests.ps1), fixtures/
```

## Status

Version 1 is in use on a Dell Latitude 5521 (Intel VMD): USB deploys, the NVMe disk, domain join, the OOBE
account, applications (including downloads at first boot), tasks and sysprep at deploy have worked there.
Many newer features have not yet been tried on real hardware; [docs/HARDWARE-TESTS.md](docs/HARDWARE-TESTS.md)
lists them in order. Every pull request runs the automated tests on Windows, in Windows PowerShell 5.1 and
PowerShell 7 (`tests\Run-All.ps1`): they parse every script, load every window, start the whole console off
screen (every tab, then closed: a startup error fails the check) and run the data, matching, deploy and WinPE
layout tests, but CI has no real WinPE, USB stick, network or laptop.
