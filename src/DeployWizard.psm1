# Graphical deploy wizard shown in WinPE before a deployment: answer file, the passwords that are not on the
# media (all at once, never later), computer name, OU, target disk, applications, then a summary to confirm. WinForms, because WinPE-NetFX has no WPF.
# Deploy-Image.ps1 passes in the hardware and two script blocks that read an answer file and prepare its
# plan (map shares, find the image, driver pack and applications), so all deploy logic stays there.

# Steps listed down the left of the wizard and of the progress window (DeployProgress.psm1).
$script:DeploySteps = 'Template', 'Passwords', 'Name and disk', 'Applications', 'Confirm', 'Install Windows', 'Finish'

function Get-DeploySteps { $script:DeploySteps }

function Get-DeployWizardStepIndexes {
    # The fixed indexes also name the panels; optional steps are removed from the display and navigation.
    # TemplateOnly: the template is the only question, the rest comes from it.
    param([switch]$NeedsPasswords, [switch]$CustomizeApps, [switch]$TemplateOnly)
    0
    if ($TemplateOnly) { 5; 6; return }
    if ($NeedsPasswords) { 1 }
    2
    if ($CustomizeApps) { 3 }
    4; 5; 6
}

# Its parts: the colours, sidebar and layout helpers (DeployWizard.Look.ps1), and which disks Windows may go on (DeployWizard.Disks.ps1).
foreach ($part in 'Look', 'Disks') { . ([IO.Path]::Combine($PSScriptRoot, "DeployWizard.$part.ps1")) }

function Get-AppChoices {
    # The answer file's applications first, in its order and ticked, then the rest of the library unticked.
    param([string[]]$Selected = @(), [string[]]$Available = @())
    foreach ($name in $Selected) { [pscustomobject]@{ Name = $name; Checked = $true } }
    foreach ($name in $Available | Sort-Object) {
        if ($name -notin $Selected) { [pscustomobject]@{ Name = $name; Checked = $false } }
    }
}

function Get-DeploySummary {
    # The lines shown before the disk is wiped, in the wizard and on the console.
    param(
        [Parameter(Mandatory)]$Answer,
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)]$Disk,
        [string[]]$Applications = @()
    )
    $join = if ($Answer.Membership -eq 'Domain') {
        # The account Windows will sign in as (AnswerFile.psm1), so a wrong one shows before the disk is wiped and in Deploy.log.
        $as = if (Get-Command Resolve-JoinAccount -ErrorAction SilentlyContinue) { (Resolve-JoinAccount -Answer $Answer).Account }
        "domain $($Answer.Domain)$(if ($Answer.OrganizationalUnit) { " ($($Answer.OrganizationalUnit))" })$(if ($as) { " as $as" })"
    } else { "workgroup $($Answer.Workgroup)" }
    "Template:     $($Answer.Name)"
    if ($Plan.PSObject.Properties['MicrosoftImage'] -and $Plan.MicrosoftImage) { "Image:        $($Plan.MicrosoftImage.Text)" }
    else { "Image:        $($Plan.ImagePath) (index $($Answer.ImageIndex))" }
    "Drivers:      $(if ($Plan.DriverPack) { $Plan.DriverPack } else { 'inbox only' })"
    "Applications: $(if ($Applications) { $Applications -join ', ' } else { 'none' })"
    # Tasks from the Tasks tab by name and when they run.
    $named = @($Answer.Tasks | Where-Object { $_ -and $_.PSObject.Properties['Script'] -and $_.Script } | ForEach-Object { "$($_.Script) ($($_.Phase))" })
    if ($named) { "Tasks:        $($named -join ', ')" }
    "Name:         $ComputerName"
    "Joins:        $join"
    # Deploy-Image adds its own lines (BitLocker) to the plan.
    if ($Plan.PSObject.Properties['Details']) { @($Plan.Details) }
    # Recalculate for the selected disk every time the operator returns to Confirm.
    if ($Plan.PSObject.Properties['ImageBytes']) {
        $check = Get-DeployHardwareCheck -DiskBytes $Disk.Size -ImageBytes $Plan.ImageBytes -RamBytes $Plan.RamBytes
        if ($check.Stop) { throw $check.Stop }
        "Hardware:     $($check.Summary)"
        foreach ($warning in $check.Warnings) { "Warning:      $warning" }
    }
    "ERASE disk:   $(Format-DiskChoice $Disk)"
}

function Show-DeployWizard {
    <#
    .SYNOPSIS
        Shows the wizard and returns the operator's choices, or $null when they cancel.
    .OUTPUTS
        Answer (with DiskNumber, OrganizationalUnit and Applications set to the choices), Plan, ComputerName.
        Or, from Troubleshooting > Maintenance: Erase = $true and Disks (every internal disk, to wipe instead of deploying).
        With -TemplateOnly: TemplateName, as soon as a template is picked (the deploy takes everything else from it).
    #>
    param(
        [Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][string[]]$AnswerFiles,
        [string]$Default,
        [string]$ComputerName,                              # from the command line; replaces the suggested name
        [Parameter(Mandatory)][scriptblock]$ReadAnswer,     # { param($Name) } -> answer object, throws when invalid
        [Parameter(Mandatory)][scriptblock]$PreparePlan,    # { param($Answer) } -> ImagePath, DriverPack, AvailableApps, DefaultName
        [scriptblock]$MissingSecrets = { @() },             # { param($Answer) } -> Key, Label of each password to type now
        [scriptblock]$SaveSecrets = { },                    # { param($Values, $Secrets) } keeps the typed passwords (Key -> text)
        [object[]]$Disks = (Get-TargetDisks),
        [string]$Notice,                                    # one line shown on the first page, such as why there was no countdown
        [switch]$TemplateOnly,                              # only the template page, its Next button starts the deploy
        [switch]$TemplatePicked                             # -Default was just picked on the template page: start past it
    )
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()

    # Event handlers run outside this function's scope, so everything they share lives here.
    $script:wiz = @{
        Page = 0; Answer = $null; Plan = $null; Disks = $Disks; Result = $null; TemplateOnly = [bool]$TemplateOnly
        ReadAnswer = $ReadAnswer; PreparePlan = $PreparePlan; ComputerName = $ComputerName
        MissingSecrets = $MissingSecrets; SaveSecrets = $SaveSecrets; Secrets = @(); SecretRows = @()
    }
    $w = $script:wiz
    $font = New-Object Drawing.Font('Segoe UI', 10)

    $form = New-Object Windows.Forms.Form -Property @{
        Text = 'Deploy Windows'; ClientSize = New-Object Drawing.Size(920, 540); Font = $font
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false
        BackColor = (Get-ThemeColor 'Window')
    }
    # The whole screen, so WinPE shows the wizard and nothing else (the console behind is hidden, see
    # Set-DeployConsoleWindow). Not TopMost: Command prompt and the log open over it.
    Set-FullScreen -Form $form
    $title = New-Object Windows.Forms.Label -Property @{
        Location = (New-Object Drawing.Point(224, 16)); Size = (New-Object Drawing.Size(672, 32)); Font = New-Object Drawing.Font('Segoe UI Semibold', 15)
    }
    $hwText = "$($Hardware.Maker) $($Hardware.Model)   Serial $($Hardware.Serial)$(if ($Hardware.Sku) { "   SKU $($Hardware.Sku)" })"
    $hwLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 50)); Size = (New-Object Drawing.Size(672, 22)); Text = $hwText; ForeColor = (Get-ThemeColor 'Muted') }
    # One or two short lines; the details of a problem go to the deploy log. AutoEllipsis ends anything longer
    # with "..." instead of cutting a line in half or needing a scroll bar.
    $err = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(224, 410)); Size = (New-Object Drawing.Size(672, 42)); ForeColor = (Get-ThemeColor 'Bad'); AutoEllipsis = $true }
    $back   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(584, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Back' }
    $next   = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(690, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Next' }
    $cancel = New-Object Windows.Forms.Button -Property @{ Location = (New-Object Drawing.Point(796, 456)); Size = (New-Object Drawing.Size(100, 32)); Text = 'Cancel'; DialogResult = 'Cancel' }
    $tools = New-Object Windows.Forms.Button -Property @{ Text = 'Troubleshooting' }
    $toolsMenu = New-Object Windows.Forms.ContextMenuStrip
    $cmdItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Command prompt' }
    $logsItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Copy logs' }
    $maintenance = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Maintenance' }
    $eraseItem = New-Object Windows.Forms.ToolStripMenuItem -Property @{ Text = 'Erase this PC...'; ForeColor = (Get-ThemeColor 'Bad') }
    [void]$maintenance.DropDownItems.Add($eraseItem)
    $toolsMenu.Items.AddRange(@($cmdItem, $logsItem, $maintenance))
    $eraseItem.add_Click({
        $w = $script:wiz
        if (-not $w.Disks) { $w.Error.Text = 'This PC has no internal disk to erase.'; return }
        $w.EraseConfirm.Checked = $false
        $w.Page = 5; & $w.Show
    })
    $cmdItem.add_Click({ Start-Process -FilePath 'cmd.exe' })
    $logsItem.add_Click({
        $r = try { Copy-DeployLogs -Serial $script:wiz.Serial } catch { $null }
        $script:wiz.Error.Text = if ($r) { "Logs copied to $($r.Path) ($($r.Count) file(s))." } else { 'No USB stick or share to copy the logs to.' }
    })
    $tools.add_Click({ $w = $script:wiz; $w.ToolsMenu.Show($w.Tools, 0, $w.Tools.Height) })
    $form.CancelButton = $cancel
    # Layout: the page sits on a white card on the warm window, the buttons on a footer band, and the
    # header says which step of how many this is. Update-DeployWizardLayout places them.
    $stepText = New-Object Windows.Forms.Label -Property @{ TextAlign = 'MiddleRight'; ForeColor = (Get-ThemeColor 'Muted') }
    $cardEdge = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Line') }
    $card = New-Object Windows.Forms.Panel -Property @{ BackColor = [Drawing.Color]::White }
    $footer = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Subtle') }
    $footerLine = New-Object Windows.Forms.Panel -Property @{ BackColor = (Get-ThemeColor 'Line'); Height = 1 }
    $form.Controls.AddRange(@($title, $stepText, $hwLabel, $err, $back, $next, $cancel, $tools, $footerLine, $footer, $card, $cardEdge))
    foreach ($c in $footerLine, $footer, $card, $cardEdge) { $c.SendToBack() }
    $w.Sidebar = New-DeploySidebar -Form $form

    $pages = foreach ($i in 0..5) {
        $p = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(224, 84)); Size = (New-Object Drawing.Size(672, 320)); Visible = $false; BackColor = [Drawing.Color]::White }
        $form.Controls.Add($p); $p.BringToFront(); $p
    }

    # Page 0: the templates (the title says "Choose a template", so the list has no label of its own). The list sits
    # flush on the card with a 1-pixel divider on its right (no box inside the card; its own border was Windows blue).
    $w.ListEdge = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(300, 314))
        Padding = (New-Object Windows.Forms.Padding(0, 0, 1, 0)); BackColor = (Get-ThemeColor 'Line'); Tag = 'Edge' }
    $w.List = New-Object Windows.Forms.ListBox -Property @{ Dock = 'Fill'; BorderStyle = 'None'; IntegralHeight = $false }
    $w.List.Items.AddRange([object[]]$AnswerFiles)
    $w.ListEdge.Controls.Add($w.List)
    # What the picked template does: its name, then one name / value row per setting (Set-KeyValueRows).
    $w.About = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(316, 0)); Size = (New-Object Drawing.Size(356, 314)); BackColor = [Drawing.Color]::White }
    $pages[0].Controls.AddRange(@($w.ListEdge, $w.About))

    # Page 1: the passwords that are not on the media, one box each (filled in by Set-SecretRows). Skipped when
    # none is missing, such as from the network share.
    $w.SecretIntro = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 44))
        Text = 'These passwords are not on this USB stick. Type them once here: they are kept in memory for this deployment only, and nothing else is asked once Windows starts installing.' }
    $pages[1].AutoScroll = $true
    $pages[1].Controls.Add($w.SecretIntro)

    # Page 2: computer name, OU, disk.
    $w.NameBox = New-Object Windows.Forms.TextBox -Property @{ Location = (New-Object Drawing.Point(0, 24)); Size = (New-Object Drawing.Size(300, 26)); MaxLength = 15; CharacterCasing = 'Upper' }
    # The hint goes under the box: beside it, a second line had no room and was cut off.
    $w.NameHint = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 54)); Size = (New-Object Drawing.Size(672, 22)); ForeColor = (Get-ThemeColor 'Muted') }
    $w.JoinLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 70)); Size = (New-Object Drawing.Size(672, 22)) }
    $w.OuLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 100)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Organizational unit (empty for the default Computers container)' }
    $w.OuBox = New-Object Windows.Forms.TextBox -Property @{ Location = (New-Object Drawing.Point(0, 124)); Size = (New-Object Drawing.Size(672, 26)) }
    $w.DiskBox = New-Object Windows.Forms.ComboBox -Property @{ Location = (New-Object Drawing.Point(0, 194)); Size = (New-Object Drawing.Size(672, 26)); DropDownStyle = 'DropDownList' }
    $w.NameLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Computer name' }
    $w.DiskLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 170)); Size = (New-Object Drawing.Size(672, 22)) }
    # One internal disk: shown as text, there is nothing to pick.
    $w.DiskText = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 194)); Size = (New-Object Drawing.Size(672, 22)); Font = New-Object Drawing.Font('Segoe UI Semibold', 10) }
    $w.CustomizeApps = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Customize applications for this PC'; Visible = $false }
    $pages[2].Controls.AddRange(@($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.OuBox, $w.DiskLabel, $w.DiskBox, $w.DiskText, $w.CustomizeApps))

    # Page 3: applications.
    $w.Apps = New-Object Windows.Forms.CheckedListBox -Property @{ Location = (New-Object Drawing.Point(0, 24)); Size = (New-Object Drawing.Size(672, 290)); CheckOnClick = $true; IntegralHeight = $false }
    $w.AppsLabel = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 22)); Text = 'Applications installed at first boot (ticked ones, top to bottom)' }
    $pages[3].Controls.AddRange(@($w.AppsLabel, $w.Apps))

    # Page 4: summary and confirmation. The summary is one label pair per line (Set-SummaryRows), sized to fit: no
    # scroll bar.
    $w.Summary = New-Object Windows.Forms.Panel -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 260)); BackColor = [Drawing.Color]::White }
    $w.Confirm = New-Object Windows.Forms.CheckBox -Property @{ Location = (New-Object Drawing.Point(0, 276)); Size = (New-Object Drawing.Size(672, 26)); ForeColor = (Get-ThemeColor 'Bad') }
    $pages[4].Controls.AddRange(@($w.Summary, $w.Confirm))

    # Page 5: Erase this PC, instead of deploying. Every internal disk (not the USB stick) is overwritten.
    $w.EraseIntro = New-Object Windows.Forms.Label -Property @{ Location = (New-Object Drawing.Point(0, 0)); Size = (New-Object Drawing.Size(672, 66))
        Text = 'For a PC that leaves the company (given away, sold or recycled): every sector of these disks is overwritten with zeros, so nothing on them can be recovered. No Windows is installed. An erase report is saved in Logs\Erase on the USB stick or share. An SSD takes minutes, a hard disk can take hours.' }
    $w.EraseDisks = New-Object Windows.Forms.TextBox -Property @{ ReadOnly = $true; Multiline = $true; ScrollBars = "Vertical"; Location = (New-Object Drawing.Point(0, 76)); Size = (New-Object Drawing.Size(672, 80)); Font = New-Object Drawing.Font('Segoe UI Semibold', 10) }
    $w.EraseConfirm = New-Object Windows.Forms.CheckBox -Property @{ Location = (New-Object Drawing.Point(0, 170)); Size = (New-Object Drawing.Size(672, 26)); ForeColor = (Get-ThemeColor 'Bad')
        Text = 'Erase every disk listed above. Nothing on them can be recovered.' }
    Set-WizardDiskChoices -Wiz $w -Disks $Disks -External @(Get-ExternalDiskNumbers)
    $pages[5].Controls.AddRange(@($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm))
    $w.EraseConfirm.add_CheckedChanged({ if ($script:wiz.Page -eq 5) { $script:wiz.Next.Enabled = $script:wiz.EraseConfirm.Checked } })

    $w.Pages = $pages; $w.Title = $title; $w.Error = $err; $w.Back = $back; $w.Next = $next; $w.Cancel = $cancel; $w.Form = $form
    $w.StepText = $stepText; $w.Card = $card; $w.CardEdge = $cardEdge; $w.Footer = $footer; $w.FooterLine = $footerLine
    $w.HwLabel = $hwLabel; $w.IsDomain = $true; $w.Tools = $tools; $w.ToolsMenu = $toolsMenu; $w.Maintenance = $maintenance; $w.Serial = $Hardware.Serial
    $w.Layout = { Update-DeployWizardLayout -Wiz $script:wiz }
    Set-ModernLook -Root $form -Primary $next
    $w.UpdateSteps = {
        $w = $script:wiz
        $visible = @(if ($w.Page -ne 5) { Get-DeployWizardStepIndexes -NeedsPasswords:([bool]$w.SecretRows.Count) -CustomizeApps:$w.CustomizeApps.Checked -TemplateOnly:$w.TemplateOnly })
        Set-DeploySidebarStep -Labels $w.Sidebar -Current $w.Page -VisibleIndexes $visible
        # "Step 2 of 5" in the header: the same steps the side list shows (Install Windows and Finish included), so
        # the two never disagree.
        $w.StepText.Text = if ($w.Page -in $visible) { 'Step {0} of {1}' -f ([array]::IndexOf([int[]]$visible, [int]$w.Page) + 1), $visible.Count } else { '' }
    }
    $w.CustomizeApps.add_CheckedChanged({ & $script:wiz.UpdateSteps })

    $w.Show = {
        $w = $script:wiz
        for ($i = 0; $i -lt $w.Pages.Count; $i++) { $w.Pages[$i].Visible = $i -eq $w.Page }
        $w.Title.Text = @('Choose a template', 'Type the passwords', $(if ($w.OneDisk) { 'Name this computer' } else { 'Name this computer and pick the disk' }), 'Choose applications', 'Ready to deploy', 'Erase this PC')[$w.Page]
        & $w.UpdateSteps
        $w.Back.Enabled = $w.Page -gt 0
        $w.Next.Text = if ($w.Page -eq 4 -or ($w.Page -eq 0 -and $w.TemplateOnly)) { 'Deploy' } elseif ($w.Page -eq 5) { 'Erase' } else { 'Next' }
        $w.Next.Enabled = if ($w.Page -eq 4) { $w.Confirm.Checked } elseif ($w.Page -eq 5) { $w.EraseConfirm.Checked } else { $true }
        $w.Maintenance.Visible = $w.Page -eq 0
        $w.Error.Text = ''
        & $w.Layout
        if ($w.Page -eq 1) {
            $first = @($w.SecretRows | Where-Object { -not $_.Box.Text } | Select-Object -First 1)
            if ($first) { [void]$first[0].Box.Focus() }
        }
    }

    # After the answer file (and its passwords): map its shares, check the image, fill in the next pages.
    $w.Prepare = {
        $w = $script:wiz
        $w.Plan = & $w.PreparePlan $w.Answer -ChoosingDisk
        $a = $w.Answer
        $w.NameBox.Text = if ($w.ComputerName) { $w.ComputerName } else { $w.Plan.DefaultName }
        $w.NameHint.Text = switch ($a.NamingMode) {
            'WMI'    { 'Suggested from the hardware. You can change it.' }
            'Custom' { "Suggested from the scheme $($a.CustomScheme). You can change it." }
            'Prompt' { 'Type the name for this PC.' }
        }
        $isDomain = $a.Membership -eq 'Domain'
        $w.JoinLabel.Text = if ($isDomain) { "Joins the domain $($a.Domain)" } else { "Joins the workgroup $($a.Workgroup)" }
        $w.OuLabel.Visible = $isDomain; $w.OuBox.Visible = $isDomain; $w.IsDomain = $isDomain
        $w.OuBox.Text = "$($a.OrganizationalUnit)"
        if ($w.Plan.PSObject.Properties['TargetDisks']) { $w.Disks = $w.Plan.TargetDisks }
        # Disks that can't be told apart: none preselected, the operator picks.
        $sameLooking = $w.Plan.PSObject.Properties['SameLookingDisks'] -and @($w.Plan.SameLookingDisks).Count
        $external = @($w.Plan.ExternalDisks | Where-Object { $null -ne $_ })
        $sameLooking = $sameLooking -or $a.DiskNumber -in $external
        Set-WizardDiskChoices -Wiz $w -Disks $w.Disks -Requested $a.DiskNumber -NoDefault:$sameLooking -External $external
        if (-not $w.Disks) { throw 'This PC has no internal disk that Windows can be installed on.' }
        $w.Apps.Items.Clear()
        foreach ($c in Get-AppChoices -Selected $a.Applications -Available $w.Plan.AvailableApps) {
            [void]$w.Apps.Items.Add($c.Name, $c.Checked)
        }
        $w.HasApps = $w.Apps.Items.Count -gt 0
        $w.CustomizeApps.Checked = $false
        $w.CustomizeApps.Visible = $w.HasApps
    }

    $w.PrepareSummary = {
        $w = $script:wiz
        $w.Disk = $w.Disks[$w.DiskBox.SelectedIndex]
        $a = $w.Answer.PSObject.Copy()
        $a.DiskNumber = $w.Disk.Number
        # Picked here by the operator: Assert-DeployTarget then accepts a disk that looks like another one.
        $a | Add-Member -NotePropertyName DiskPicked -NotePropertyValue $true -Force
        $a.OrganizationalUnit = $w.OuBox.Text.Trim()
        if ($w.CustomizeApps.Checked) { $a.Applications = @($w.Apps.CheckedItems | ForEach-Object { "$_" }) }
        $lines = @(Get-DeploySummary -Answer $a -Plan $w.Plan -ComputerName $w.NameBox.Text.Trim() -Disk $w.Disk -Applications $a.Applications)
        $w.Plan.TargetDisk = $w.Disk
        $w.Chosen = $a
        Set-SummaryRows -Wiz $w -Lines $lines
        $w.Confirm.Checked = $false
        $w.Confirm.Text = "Erase disk $($w.Disk.Number) and everything on it, then deploy"
    }

    $w.List.add_SelectedIndexChanged({
        $w = $script:wiz
        $w.Answer = $null; $w.Plan = $null
        $w.Secrets = @()
        Set-SecretRows -Wiz $w
        $w.CustomizeApps.Checked = $false
        & $w.UpdateSteps
        try {
            $a = & $w.ReadAnswer $w.List.SelectedItem
            $w.Answer = $a
            Set-KeyValueRows -Panel $w.About -Heading "$($w.List.SelectedItem)" -Lines @(
                $(if ($a.PSObject.Properties['ImageSource'] -and $a.ImageSource -eq 'Microsoft') { "Image: Windows 11 $($a.ImageEdition), downloaded from Microsoft" } else { "Image: $($a.ImageFile) (index $($a.ImageIndex))" }),
                "Naming: $($a.NamingMode)$(if ($a.Prefix) { ", prefix $($a.Prefix)" })",
                $(if ($a.Membership -eq 'Domain') { "Joins: domain $($a.Domain)" } else { "Joins: workgroup $($a.Workgroup)" }),
                "Applications: $(if ($a.Applications) { $a.Applications.Count } else { 'none' })",
                "Tasks: $(if (@($a.Tasks).Count) { @($a.Tasks).Count } else { 'none' })",
                "Regional: $($a.UILanguage), $($a.TimeZone)",
                "When done: $(if ($a.Shutdown) { 'shut down' } elseif ($a.Reboot) { 'restart' } else { 'stay in WinPE' })"
            )
        }
        catch {
            # A template with a problem: its name, then the problem in red.
            Set-KeyValueRows -Panel $w.About -Heading "$($w.List.SelectedItem)" -Lines @($_.Exception.Message) -Bad
        }
    })

    $w.Confirm.add_CheckedChanged({ $script:wiz.Next.Enabled = $script:wiz.Confirm.Checked })

    $back.add_Click({
        $w = $script:wiz
        # Back from Erase this PC: the first page.
        if ($w.Page -eq 5) { $w.Page = 0; & $w.Show; return }
        $w.Page--
        # The Passwords page only when the answer file needed some.
        if ($w.Page -eq 1 -and -not $w.SecretRows) { $w.Page = 0 }
        if ($w.Page -eq 3 -and -not $w.CustomizeApps.Checked) { $w.Page = 2 }
        & $w.Show
    })

    # Kept in $w.GoNext too: -TemplatePicked runs it when the window opens.
    $w.GoNext = {
        $w = $script:wiz
        $w.Error.Text = ''
        $w.Form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        try {
            switch ($w.Page) {
                0 {
                    if (-not $w.Answer) { throw 'Pick a template that has no problems.' }
                    if ($w.TemplateOnly) {
                        $w.Result = [pscustomobject]@{ TemplateName = "$($w.List.SelectedItem)" }
                        $w.Form.DialogResult = 'OK'
                        return
                    }
                    # Passwords that are not on the media: asked for on the next page, all at once.
                    $w.Secrets = @(& $w.MissingSecrets $w.Answer)
                    Set-SecretRows -Wiz $w -Secrets $w.Secrets
                    if ($w.Secrets) { $w.Page = 1; & $w.Show; return }
                    # Maps the answer file's shares and checks the image before going further.
                    & $w.Prepare
                    $w.Page = 1
                }
                1 {
                    $values = @{}
                    foreach ($r in $w.SecretRows) {
                        if (-not $r.Box.Text) { [void]$r.Box.Focus(); throw "Type every password. Still empty: $($r.Label.Text)." }
                        $values[$r.Key] = $r.Box.Text
                    }
                    & $w.SaveSecrets $values $w.Secrets
                    # Signs in with the join account and maps the shares: a refused password shows here, on this page.
                    & $w.Prepare
                }
                2 {
                    $problem = Test-UnattendComputerName $w.NameBox.Text.Trim()   # AnswerFile.psm1: the same rules as the unattend
                    if ($problem) { [void]$w.NameBox.Focus(); throw $problem }
                    if ($w.DiskBox.SelectedIndex -lt 0) { throw 'Pick the disk to install Windows on.' }
                    if (-not $w.CustomizeApps.Checked) { & $w.PrepareSummary; $w.Page = 3 }
                }
                3 {
                    & $w.PrepareSummary
                }
                4 {
                    $w.Result = [pscustomobject]@{ Answer = $w.Chosen; Plan = $w.Plan; ComputerName = $w.NameBox.Text.Trim() }
                    $w.Form.DialogResult = 'OK'
                    return
                }
                5 {
                    if (-not $w.EraseConfirm.Checked) { return }
                    $w.Result = [pscustomobject]@{ Erase = $true; Disks = @($w.EraseTargets) }
                    $w.Form.DialogResult = 'OK'
                    return
                }
            }
            $w.Page++
            & $w.Show
        }
        catch {
            $w.Error.Text = Get-WizardErrorText -Exception $_.Exception
            & $w.Layout
        }
        finally { $w.Form.Cursor = [Windows.Forms.Cursors]::Default }
    }
    $next.add_Click({ & $script:wiz.GoNext })

    $start = [Array]::IndexOf($AnswerFiles, $Default)
    $w.List.SelectedIndex = if ($start -ge 0) { $start } else { 0 }
    & $w.Show
    $w.Notice = $Notice
    if ($Notice) { $w.Error.Text = $Notice; Set-FittedHeight -Control $w.Error -MinLines 2 -MaxLines 2 }
    # TopMost for a moment brings it to the front; leaving it on would hide Command prompt and Notepad.
    $form.Add_Shown({ $f = $script:wiz.Form; $f.TopMost = $true; $f.Activate(); $f.TopMost = $false })
    if ($TemplatePicked -and $w.Answer) {
        # The technician picked the template a moment ago (Show-DeployWizard -TemplateOnly): not asked again. Next
        # runs as if clicked (passwords, then the shares and image); a problem leaves the template page shown with it.
        $form.Add_Shown({
            $w = $script:wiz
            & $w.GoNext
            if ($w.Page -ne 0 -and $w.Notice -and -not $w.Error.Text) { $w.Error.Text = $w.Notice; Set-FittedHeight -Control $w.Error -MinLines 2 -MaxLines 2 }
        })
    }
    $null = $form.ShowDialog()
    $result = $w.Result
    $toolsMenu.Dispose()
    $form.Dispose()
    $script:wiz = $null
    $result
}

function Set-SecretRows {
    <#
    .SYNOPSIS
        Puts one label and one password box per missing password on the wizard's Passwords page (Wiz.Pages[1]),
        replacing the previous answer file's. Wiz.SecretRows holds Key, Label and Box of each.
    #>
    param([Parameter(Mandatory)][hashtable]$Wiz, [object[]]$Secrets = @())
    $page = $Wiz.Pages[1]
    foreach ($r in @($Wiz.SecretRows)) { $page.Controls.Remove($r.Label); $page.Controls.Remove($r.Box); $r.Label.Dispose(); $r.Box.Dispose() }
    $Wiz.SecretRows = @(foreach ($s in @($Secrets | Where-Object { $_ })) {
        $label = New-Object Windows.Forms.Label -Property @{ Text = $s.Label; Size = (New-Object Drawing.Size(400, 22)) }
        $box = New-Object Windows.Forms.TextBox -Property @{ UseSystemPasswordChar = $true; Size = (New-Object Drawing.Size(400, 26)) }
        $page.Controls.AddRange(@($label, $box))
        $box.BorderStyle = 'FixedSingle'
        [pscustomobject]@{ Key = $s.Key; Label = $label; Box = $box }
    })
}

function Get-WizardErrorText {
    <#
    .SYNOPSIS
        The short line the wizard shows for an error.
    #>
    param([Parameter(Mandatory)][Exception]$Exception)
    $Exception.Message
}

function Update-DeployWizardLayout {
    <#
    .SYNOPSIS
        Sizes every label, check box and button of the wizard to its text in the font WinPE really has, and
        stacks them so nothing overlaps or is clipped. Run again whenever texts change (each page).
    #>
    param([Parameter(Mandatory)][hashtable]$Wiz)
    $w = $Wiz
    $client = $w.Form.ClientSize
    $left = $w.Title.Left; $width = $client.Width - $left - 24
    foreach ($c in $w.Title, $w.HwLabel, $w.Error) { $c.Left = $left; $c.Width = $width }
    if ($w.StepText) { $w.Title.Width = $width - 150 }
    Set-FittedHeight -Control $w.Title -MaxLines 1
    Set-FittedHeight -Control $w.HwLabel -MaxLines 1
    $headerBottom = Set-StackLayout -Controls @($w.Title, $w.HwLabel) -Top 12 -Gap 2
    if ($w.StepText) { $w.StepText.SetBounds($left + $width - 140, $w.Title.Top, 140, $w.Title.Height) }

    $buttonsTop = Set-ButtonRow -Buttons @($w.Back, $w.Next, $w.Cancel) -Right ($client.Width - 24) -Bottom ($client.Height - 12)
    if ($w.Tools) { [void](Set-ButtonRow -Buttons @($w.Tools) -Right $left -Bottom ($client.Height - 12) -FromLeft) }
    Set-FittedHeight -Control $w.Error -MinLines 2 -MaxLines 2
    $w.Error.Top = $buttonsTop - 6 - $w.Error.Height
    $pagesBottom = $w.Error.Top

    $pageTop = $headerBottom + 10
    $pageHeight = [Math]::Max(120, $pagesBottom - 6 - $pageTop)
    # The footer band behind the buttons, from the side bar to the right edge.
    if ($w.Footer) {
        $sideWidth = [Math]::Max(0, $left - 24)
        $footTop = $buttonsTop - 12
        $w.Footer.SetBounds($sideWidth, $footTop, $client.Width - $sideWidth, $client.Height - $footTop)
        $w.FooterLine.SetBounds($sideWidth, $footTop - 1, $client.Width - $sideWidth, 1)
        $w.Error.Top = [Math]::Min($w.Error.Top, $footTop - 4 - $w.Error.Height)
        $pageHeight = [Math]::Max(120, $w.Error.Top - 6 - $pageTop)
    }
    # The white card the page sits on: the page goes inside it with room around (the step's controls use $width).
    if ($w.Card) {
        $w.CardEdge.SetBounds($left, $pageTop, $width, $pageHeight)
        $w.Card.SetBounds($left + 1, $pageTop + 1, $width - 2, $pageHeight - 2)
        $left += 22; $width -= 44; $pageTop += 18; $pageHeight -= 36
    }
    foreach ($p in $w.Pages) { $p.SetBounds($left, $pageTop, $width, $pageHeight) }

    # Page 0: the list and what the template does side by side.
    $w.ListEdge.SetBounds(0, 0, [int]($width * 0.45), $pageHeight)
    $w.About.SetBounds($w.ListEdge.Right + 24, 0, $width - $w.ListEdge.Right - 24, $pageHeight)
    if ($w.About -is [Windows.Forms.Panel]) { Update-KeyValueRows -Panel $w.About }

    # Page 1 (Passwords): the note, then a label and a box per password.
    if ($w.SecretIntro) {
        $w.SecretIntro.Width = $width - 20; Set-FittedHeight -Control $w.SecretIntro -MaxLines 3
        $rows = @($w.SecretIntro)
        $gaps = @{ $w.SecretIntro = 12 }
        foreach ($r in @($w.SecretRows)) {
            $r.Label.Width = $width - 20; Set-FittedHeight -Control $r.Label -MaxLines 2
            $r.Box.Width = [Math]::Min(420, $width - 20)
            $rows += $r.Label, $r.Box
            $gaps[$r.Box] = 10
        }
        [void](Set-StackLayout -Controls $rows -Top 0 -Gap 2 -GapAfter $gaps)
    }

    # Page 2: one field under the other; the OU only for a domain join.
    foreach ($c in $w.NameLabel, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.DiskLabel) { $c.Width = $width; Set-FittedHeight -Control $c -MaxLines 2 }
    $w.OuBox.Width = $width; $w.DiskBox.Width = $width
    $rows = @($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel)
    if ($w.IsDomain) { $rows += $w.OuLabel, $w.OuBox }
    if ($w.OneDisk -and $w.DiskText) {
        $w.DiskText.Width = $width; Set-FittedHeight -Control $w.DiskText -MaxLines 1
        $rows += $w.DiskLabel, $w.DiskText
    } else { $rows += $w.DiskLabel, $w.DiskBox }
    if ($w.HasApps) {
        $w.CustomizeApps.Width = $width
        Set-FittedHeight -Control $w.CustomizeApps -MaxLines 2
        $rows += $w.CustomizeApps
    }
    $gaps = @{}; foreach ($c in $w.NameHint, $w.JoinLabel, $w.OuBox) { $gaps[$c] = 12 }
    [void](Set-StackLayout -Controls $rows -Top 0 -Gap 2 -GapAfter $gaps)

    # Page 3: label, then the list.
    $w.AppsLabel.Width = $width; Set-FittedHeight -Control $w.AppsLabel -MaxLines 2
    $w.Apps.SetBounds(0, $w.AppsLabel.Bottom + 2, $width, $pageHeight - $w.AppsLabel.Bottom - 2)

    # Page 4: summary above the confirmation box.
    $w.Confirm.Width = $width; Set-FittedHeight -Control $w.Confirm -MaxLines 2
    $w.Confirm.Top = $pageHeight - $w.Confirm.Height
    $w.Summary.SetBounds(0, 0, $width, $w.Confirm.Top - 8)
    Update-SummaryLayout -Wiz $w

    # Page 5 (Erase this PC): the note, the disks, the confirmation.
    if ($w.EraseIntro) {
        foreach ($c in $w.EraseIntro, $w.EraseDisks, $w.EraseConfirm) { $c.Width = $width }
        Set-FittedHeight -Control $w.EraseIntro -MaxLines 5
        Set-FittedHeight -Control $w.EraseConfirm -MaxLines 2
        $w.EraseDisks.Height = [Math]::Max(40, $pageHeight - $w.EraseIntro.Height - $w.EraseConfirm.Height - 30)
        [void](Set-StackLayout -Controls @($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm) -Top 0 -Gap 12)
    }
}

function Set-KeyValueRows {
    <#
    .SYNOPSIS
        Fills a panel with one row per "Name: value" line: the name small and grey in a column, the value beside it,
        a thin line between rows, an optional heading on top. ERASE rows (and every row with -Bad) are red. Replaces
        the previous rows and returns them (Key, Value). The rows live in the panel's Tag for Update-KeyValueRows.
    #>
    param([Parameter(Mandatory)][Windows.Forms.Panel]$Panel, [string[]]$Lines = @(), [string]$Heading, [switch]$Bad)
    foreach ($c in @($Panel.Controls)) { $c.Dispose() }
    $Panel.Controls.Clear()
    $font = $Panel.Font
    $hooked = $Panel.Tag -is [hashtable] -and $Panel.Tag.Hooked
    $head = $null
    if ($Heading) {
        $head = New-Object Windows.Forms.Label -Property @{ Text = $Heading; AutoEllipsis = $true; Font = New-Object Drawing.Font('Segoe UI Semibold', ($font.Size * 1.25)) }
        $Panel.Controls.Add($head)
    }
    $rows = @(foreach ($line in @($Lines | Where-Object { $_ })) {
        $i = $line.IndexOf(':')
        $k = if ($i -gt 0) { $line.Substring(0, $i).Trim() } else { '' }
        $v = if ($i -gt 0) { $line.Substring($i + 1).Trim() } else { $line.Trim() }
        $red = $Bad -or $k -like 'ERASE*'
        $key = New-Object Windows.Forms.Label -Property @{ Text = $k; AutoEllipsis = $true; ForeColor = (Get-ThemeColor 'Muted') }
        $value = New-Object Windows.Forms.Label -Property @{ Text = $v; AutoEllipsis = $true; ForeColor = (Get-ThemeColor 'Text') }
        if ($red) { foreach ($c in $key, $value) { $c.ForeColor = Get-ThemeColor 'Bad' }; $value.Font = New-Object Drawing.Font('Segoe UI Semibold', $font.Size) }
        $Panel.Controls.AddRange(@($key, $value))
        [pscustomobject]@{ Key = $key; Value = $value }
    })
    $Panel.Tag = @{ Heading = $head; Rows = $rows; Lines = @(); Hooked = $true }
    if (-not $hooked) {
        # The lines between rows, drawn on the panel (a 1-pixel panel per row would be one more control to place).
        $Panel.add_Paint({
            param($s, $e)
            $t = $s.Tag
            if (-not ($t -is [hashtable]) -or -not $t.Lines) { return }
            $pen = New-Object Drawing.Pen (Get-ThemeColor 'Line')
            try { foreach ($y in $t.Lines) { $e.Graphics.DrawLine($pen, 0, $y, $s.ClientSize.Width, $y) } } finally { $pen.Dispose() }
        })
    }
    Update-KeyValueRows -Panel $Panel
    $rows
}

function Update-KeyValueRows {
    # Lays out Set-KeyValueRows' rows: names in one column as wide as the widest (a third of the panel at most), each
    # value beside its name, two lines at most then "..." (the full plan is in Deploy.log). Never scrolls.
    param([Parameter(Mandatory)][Windows.Forms.Panel]$Panel)
    $t = $Panel.Tag
    if (-not ($t -is [hashtable])) { return }
    $width = $Panel.ClientSize.Width
    $y = 0
    if ($t.Heading) {
        $t.Heading.SetBounds(0, 0, $width, 10); Set-FittedHeight -Control $t.Heading -MaxLines 1
        $y = $t.Heading.Bottom + 6
    }
    $rows = @($t.Rows | Where-Object { $_ })
    $keyW = 0
    foreach ($r in $rows) { $keyW = [Math]::Max($keyW, [Windows.Forms.TextRenderer]::MeasureText($r.Key.Text, $r.Key.Font).Width + 6) }
    $keyW = [Math]::Min($keyW, [int]($width * 0.35))
    # Room above and below each row: 7 px when everything fits, less (down to 1) on a small screen or a big font.
    $need = $y
    foreach ($r in $rows) {
        $r.Value.Width = [Math]::Max(40, $width - $keyW - 16); Set-FittedHeight -Control $r.Value -MaxLines 2
        $need += $r.Value.Height
    }
    $padY = if ($rows.Count) { [Math]::Max(1, [Math]::Min(7, [int][Math]::Floor(($Panel.ClientSize.Height - $need) / (2 * $rows.Count)))) } else { 7 }
    $lines = New-Object Collections.Generic.List[int]
    foreach ($r in $rows) {
        # A line above every row but the first one (the first one too under a heading).
        if (-not [object]::ReferenceEquals($r, $rows[0]) -or $t.Heading) { $lines.Add($y) }
        $top = $y + $padY
        $r.Key.SetBounds(0, $top, $keyW, 10); Set-FittedHeight -Control $r.Key -MaxLines 1
        $r.Value.SetBounds($keyW + 16, $top, [Math]::Max(40, $width - $keyW - 16), 10)
        Set-FittedHeight -Control $r.Value -MaxLines 2
        $y = [Math]::Max($r.Key.Bottom, $r.Value.Bottom) + $padY
    }
    $t.Lines = $lines.ToArray()
    $Panel.Invalidate()
}

function Set-SummaryRows {
    # Fills the Confirm page's summary (Wiz.Summary) from Get-DeploySummary's lines, the ERASE line in red.
    param([Parameter(Mandatory)][hashtable]$Wiz, [string[]]$Lines = @())
    $Wiz.SummaryRows = @(Set-KeyValueRows -Panel $Wiz.Summary -Lines $Lines)
}

function Update-SummaryLayout {
    # Lays out the Confirm page's summary rows again (the page was resized).
    param([Parameter(Mandatory)][hashtable]$Wiz)
    if ($Wiz.Summary -is [Windows.Forms.Panel]) { Update-KeyValueRows -Panel $Wiz.Summary }
}

# What Copy logs saves: WinPE's own logs and, once Windows is on the disk (W:), its setup and join logs.
$script:DeployLogSources = @(
    'X:\Windows\Temp\*.log', 'X:\Windows\Temp\*.json', 'X:\Windows\Logs\DISM\dism.log',
    'W:\Windows\Panther\setupact.log', 'W:\Windows\Panther\setuperr.log', 'W:\Windows\Panther\UnattendGC\*.log',
    'W:\Windows\Debug\NetSetup.LOG', 'W:\Windows\Temp\*.log'
)

function Get-LogCopyTarget {
    # Where Copy logs writes: the USB stick's DEPLOY volume, else the mapped content share (Z:), else any other
    # removable volume with a drive letter. $null when there is none.
    param([object[]]$Volumes)
    if ($null -eq $Volumes) { $Volumes = @(try { Get-Volume } catch { }) }
    $deploy = $Volumes | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -eq 'DEPLOY' } | Select-Object -First 1
    if ($deploy) { return "$($deploy.DriveLetter):\Logs" }
    if ([IO.Directory]::Exists('Z:\')) { return 'Z:\Logs' }
    $usb = $Volumes | Where-Object { $_.DriveLetter -and "$($_.DriveLetter)" -notin 'X', 'W' -and $_.DriveType -eq 'Removable' } | Select-Object -First 1
    if ($usb) { return "$($usb.DriveLetter):\Logs" }
    $null
}

function Copy-DeployLogs {
    <#
    .SYNOPSIS
        Copies the deploy logs to <target>\<serial>-<date-time> (Get-LogCopyTarget) and returns Path and Count.
        The WinPE wizard's and progress window's Copy logs button; Sources and Destination are for tests.
    #>
    param([string]$Serial, [string]$Destination, [string[]]$Sources = $script:DeployLogSources)
    if (-not $Destination) { $Destination = Get-LogCopyTarget }
    if (-not $Destination) { throw 'No USB stick or share to copy the logs to.' }
    if (-not $Serial) { $Serial = try { "$((Get-CimInstance Win32_BIOS).SerialNumber)".Trim() } catch { '' } }
    $name = "$(if ($Serial) { $Serial -replace '[^A-Za-z0-9._-]', '_' } else { 'PC' })-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
    # .NET calls only: a stick plugged in after WinPE started may have no PowerShell drive, and Join-Path,
    # Test-Path or Copy-Item then fail with "A drive with the name 'E' does not exist".
    $folder = [IO.Path]::Combine($Destination, $name)
    [void][IO.Directory]::CreateDirectory($folder)
    $count = 0
    foreach ($src in $Sources) {
        $dir = [IO.Path]::GetDirectoryName($src); $pattern = [IO.Path]::GetFileName($src)
        $files = @(try { if ([IO.Directory]::Exists($dir)) { [IO.Directory]::GetFiles($dir, $pattern) | Sort-Object } } catch { })
        foreach ($f in $files) {
            # Same names from two places (X: and W: both have Windows\Temp\Deploy.log): keep both.
            $leaf = [IO.Path]::GetFileName($f)
            $target = [IO.Path]::Combine($folder, $leaf)
            if ([IO.File]::Exists($target)) { $target = [IO.Path]::Combine($folder, ("{0}-{1}" -f $f.Substring(0, 1), $leaf)) }
            try { [IO.File]::Copy($f, $target, $true); $count++ } catch { }
        }
    }
    [pscustomobject]@{ Path = $folder; Count = $count }
}

Export-ModuleMember -Function Get-DeploySteps, Show-SidebarStepMarker, Set-KeyValueRows, Update-KeyValueRows, Get-DeployWizardStepIndexes, New-DeploySidebar, Set-SummaryRows, Update-SummaryLayout, Set-FullScreen, Set-FittingFont, Get-TextHeight, Set-FittedHeight, Set-FittedButton, Set-StackLayout, Set-ButtonRow, Update-DeployWizardLayout, Get-WizardErrorText, Set-DeploySidebarStep, Format-DiskChoice, Select-TargetDisks, Get-TargetDisks, Get-ExternalDiskNumbers, Get-DiskModelKey, Test-DiskHasId, Get-DiskLookalikes, Get-DiskChangeReason, Format-SameLookingDisks, Get-SameLookingDisksWaitStep, Resolve-TargetDisk, Get-AppChoices, Get-DeploySummary,
    Show-DeployWizard, Get-ThemeColor, Get-LogoImage, New-WinPEWallpaper, Set-ThemeButton, Set-ModernLook, Set-SecretRows, Get-LogCopyTarget, Copy-DeployLogs
