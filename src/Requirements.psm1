# What the imaging tool needs from Windows: the tool's dependency list, in place of a package manifest. It has no
# PowerShell module dependencies; everything it runs is part of Windows, WinPE, the Windows ADK or an optional
# download. docs/REQUIREMENTS.md explains each one; tests/Requirements.Tests.ps1 fails when src runs a .exe that is
# not listed here. Deploy-Image.ps1 checks the WinPE list before anything is erased (Assert-WinPETools).
# PowerShell 5.1 compatible.

# Where: WinPE (the deploy), Console (the admin console and the scripts it starts: capture, media build, downloads),
# Windows (the deployed PC: first boot, the agent, sysprep at deploy), Reference (the reference PC before capture).
# Kind: Tool (a program on the PATH), Command (a PowerShell command a WinPE component or Windows feature adds),
# Adk (part of the Windows ADK or its WinPE add-on, checked by AdkCheck.psm1).
# Required = $false: only one feature needs it, and that feature says what is missing when it is used.
function New-Requirement([string]$Name, [string]$Kind, [string[]]$Where, [string]$Source, [string]$Why, [bool]$Required = $true) {
    [pscustomobject]@{ Name = $Name; Kind = $Kind; Where = $Where; Source = $Source; Why = $Why; Required = $Required }
}

$script:Requirements = @(
    # The deploy in WinPE. The build adds the components in AdkCheck.psm1's Get-WinPEComponentNames.
    New-Requirement 'dism.exe'      Tool    WinPE, Console, Windows, Reference 'Windows / WinPE' 'apply and capture images, add drivers and language packs'
    New-Requirement 'diskpart.exe'  Tool    WinPE                   'WinPE'            'partition the disk Windows goes on'
    New-Requirement 'bcdboot.exe'   Tool    WinPE                   'WinPE'            'write the boot files of the new Windows'
    New-Requirement 'bcdedit.exe'   Tool    WinPE, Windows          'Windows / WinPE'  'start the new Windows on the next restart (BootNext), reimage from Windows'
    New-Requirement 'reg.exe'       Tool    WinPE, Console          'Windows / WinPE'  'set up sysprep at first start in the new Windows'' registry, read images'' registry'
    New-Requirement 'icacls.exe'    Tool    WinPE, Console, Windows 'Windows / WinPE'  'limit staged files and the agent to administrators'
    New-Requirement 'wpeutil.exe'   Tool    WinPE                   'WinPE'            'wait for the network, restart and shut down WinPE'
    New-Requirement 'drvload.exe'   Tool    WinPE                   'WinPE'            'load storage and network drivers from the stick when WinPE has none'
    New-Requirement 'net.exe'       Tool    WinPE, Windows          'Windows / WinPE'  'connect to the network share'
    New-Requirement 'cmd.exe'       Tool    WinPE, Console, Windows 'Windows / WinPE'  'run tasks, installers and the WinPE command prompt'
    New-Requirement 'powershell.exe' Tool   WinPE, Console, Windows 'WinPE-PowerShell' 'show the progress window, run first boot and the agent'
    New-Requirement 'Get-Disk'      Command WinPE, Console          'WinPE-StorageWMI' 'find the internal disk and the USB stick'
    New-Requirement 'Get-Partition' Command WinPE, Console          'WinPE-StorageWMI' 'tell the USB stick from the disk Windows goes on'
    New-Requirement 'Get-CimInstance' Command WinPE, Console, Windows 'WinPE-WMI'      'read the PC''s maker, model, serial and memory'
    New-Requirement 'netsh.exe'     Tool    WinPE                   'WinPE-Dot3Svc'    'sign in to an 802.1X wired network (only with network sign-in set)' $false

    # The admin console and the scripts it starts (capture, media build, driver and app downloads).
    New-Requirement 'Windows ADK'   Adk     Console 'Windows ADK (Deployment Tools)' 'build WinPE and the stick (copype, MakeWinPEMedia, oscdimg)'
    New-Requirement 'WinPE add-on'  Adk     Console 'Windows ADK WinPE add-on'       'the WinPE files and optional components the stick boots'
    New-Requirement 'robocopy.exe'  Tool    Console 'Windows' 'copy driver packs, copy the content to site copies'
    New-Requirement 'expand.exe'    Tool    Console 'Windows' 'open vendor driver catalogs (.cab)'
    New-Requirement 'takeown.exe'   Tool    Console 'Windows' 'put the logo wallpaper in WinPE'
    New-Requirement 'fsutil.exe'    Tool    Console 'Windows' 'make a VM disk copy mountable, turn off short names on the stick'
    New-Requirement 'mountvol.exe'  Tool    Console 'Windows' 'take off a partition an earlier capture left mounted (the deploy also asks it which volume S: is, if it can)'
    New-Requirement 'compact.exe'   Tool    Console 'Windows' 'make a compressed VM disk copy mountable'
    New-Requirement 'taskkill.exe'  Tool    Console, Windows 'Windows' 'stop an installer that timed out, or a capture the operator cancelled'
    New-Requirement 'notepad.exe'   Tool    Console 'Windows' 'Open full log in the What happened windows'
    New-Requirement 'tar.exe'       Tool    Console 'Windows 10 1803 or later' 'extract a driver pack that its own installer refuses to extract' $false
    New-Requirement 'winget.exe'    Tool    Console 'App Installer (Microsoft Store)' 'Find an app online on the Apps and Tasks page' $false
    New-Requirement 'qemu-img.exe'  Tool    Console 'QEMU for Windows (download)' 'capture a VM disk that is not a VHD/VHDX (VMDK)' $false
    New-Requirement 'nbtstat.exe'   Tool    Console 'Windows' 'name a PC on the Computers tab from its IP address' $false

    # The deployed Windows (first boot, the agent, sysprep at deploy) and the reference PC.
    New-Requirement 'schtasks.exe'  Tool    Console, Windows 'Windows' 'run first boot, the agent and sysprep at deploy as SYSTEM'
    New-Requirement 'sc.exe'        Tool    Console 'Windows' 'start a reimage through a PC''s admin share when WinRM is off'
    New-Requirement 'gpupdate.exe'  Tool    Windows 'Windows' 'fetch the domain''s BitLocker policy before saving the recovery key to AD at first boot' $false
    New-Requirement 'shutdown.exe'  Tool    Windows, Reference 'Windows' 'restart after first boot, sysprep and reimage jobs'
    New-Requirement 'sysprep.exe'   Tool    Windows, Reference 'Windows (System32\Sysprep)' 'generalize the reference PC, or the PC at its first start'
    New-Requirement 'reagentc.exe'  Tool    WinPE, Reference 'Windows (the image''s own)' 'keep Windows Recovery in the capture and put it on the Recovery partition' $false
)

function Get-ToolRequirements {
    <#
    .SYNOPSIS
        The tool's requirements (see the top of this file), all of them or those one place needs (-Where WinPE).
    #>
    param([ValidateSet('WinPE', 'Console', 'Windows', 'Reference')][string]$Where)
    @($script:Requirements | Where-Object { -not $Where -or $_.Where -contains $Where })
}

function Test-ToolRequirements {
    <#
    .SYNOPSIS
        The required tools and commands of one place that this PC does not have; nothing when all are there. ADK parts
        are left to AdkCheck.psm1. -Find (a test's stand-in) is given a requirement and returns whether it is there.
    #>
    param([Parameter(Mandatory)][ValidateSet('WinPE', 'Console', 'Windows', 'Reference')][string]$Where, [scriptblock]$Find)
    if (-not $Find) {
        $Find = {
            param($r)
            $type = if ($r.Kind -eq 'Tool') { 'Application' } else { 'Cmdlet, Function' }
            [bool](Get-Command -Name $r.Name -CommandType $type -ErrorAction SilentlyContinue)
        }
    }
    @(Get-ToolRequirements -Where $Where | Where-Object { $_.Required -and $_.Kind -ne 'Adk' -and -not (& $Find $_) })
}

Export-ModuleMember -Function Get-ToolRequirements, Test-ToolRequirements
