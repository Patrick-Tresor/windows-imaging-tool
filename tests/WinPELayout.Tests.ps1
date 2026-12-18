# Tests that the WinPE windows (deploy wizard, progress window) fit their text: WinPE's fonts are taller than
# Segoe UI on a desktop, and fixed heights cut off the bottom of lines, the name hint and "Command prompt".
# Every window is laid out with fonts 40 % bigger than designed, then each label, check box and button must be
# tall and wide enough for its text, inside the window and not overlapping its neighbours.
# Run: powershell -File tests/WinPELayout.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/DeployWizard.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployProgress.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# The log box shows short entries: time and message, no tool output or command lines.
Assert-Equal (Format-LogTailLine '2026-11-02 12:01:05 [INFO] Partitioning disk 0') '12:01:05 Partitioning disk 0' 'log entry: time and message'
Assert-Equal (Format-LogTailLine '2026-11-02 12:01:09 [WARN] No driver pack') '12:01:09 Warning: No driver pack' 'log entry: warning'
Assert-Equal (Format-LogTailLine '2026-11-02 12:01:05 [INFO] > dism.exe /Apply-Image /ImageFile:E:\Images\Win11.wim') '' 'log entry: commands are left out'
Assert-Equal (Format-LogTailLine '  DiskPart successfully assigned the drive letter or mount point.') '' 'log entry: tool output is left out'
Assert-Equal (Format-LogTailLine '') '' 'log entry: blank line is left out'

if ($env:OS -ne 'Windows_NT') { Write-Host 'SKIP WinForms layout (not Windows)'; if ($failures) { exit 1 }; exit 0 }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

function Test-Fits($Control, [string]$Where) {
    $text = "$($Control.Text)"
    if (-not $text -or -not $Control.Visible -or $Control -is [Windows.Forms.TextBoxBase]) { return }
    $font = $Control.Font
    if ($Control -is [Windows.Forms.Button]) {
        $need = [Windows.Forms.TextRenderer]::MeasureText($text, $font)
        Assert-Equal ($Control.Width -ge $need.Width -and $Control.Height -ge $need.Height) $true "$Where button '$text' fits its text"
        return
    }
    if ($Control -is [Windows.Forms.Label] -and $Control.AutoEllipsis) { $need = [Windows.Forms.TextRenderer]::MeasureText('Ag', $font).Height }
    else {
        $room = $Control.Width - $(if ($Control -is [Windows.Forms.CheckBox]) { 24 } else { 2 })
        $need = Get-TextHeight -Text $text -Font $font -Width $room
    }
    Assert-Equal ($Control.Height -ge $need) $true "$Where '$text' is tall enough ($($Control.Height) >= $need)"
}

function Test-NoOverlap([object[]]$Controls, [string]$Where) {
    $shown = @($Controls | Where-Object { $_.Height -gt 0 } | Sort-Object Top)
    for ($i = 1; $i -lt $shown.Count; $i++) {
        $a = $shown[$i - 1]; $b = $shown[$i]
        $overlap = $a.Bounds.IntersectsWith($b.Bounds)
        Assert-Equal $overlap $false "$Where '$($a.Text)' and '$($b.Text)' do not overlap"
    }
}

# Progress window with big fonts and long texts.
$ui = New-DeployProgressForm -FontScale 1.4
$ui.Form.StartPosition = 'Manual'; $ui.Form.Location = New-Object Drawing.Point(-3000, -3000); $ui.Form.ShowInTaskbar = $false
$ui.Form.Show()
try {
    $record = [pscustomobject]@{
        state = 'Running'; step = 'Applying the image: 6 %'; percent = 14; maker = 'Dell Inc.'; model = 'Latitude 5521'; serial = 'GWHZLG3'
        computerName = 'GWHZLG3'; answerFile = 'Win11-Staff'; image = 'Images\Win11-Staff.wim'; driverPack = 'Dell\Latitude 5521'
        started = (Get-Date).AddMinutes(-2).ToString('o'); warnings = @('No BIOS settings for this model')
    }
    Update-DeployProgressForm -Ui $ui -View (Get-ProgressView -Record $record) -LogLines '12:00:01 Partitioning disk 0', ('12:00:05 ' + ('a long line ' * 20))
    foreach ($c in $ui.Form.Controls | Where-Object { $_ -isnot [Windows.Forms.Panel] }) {
        Test-Fits $c 'progress:'
        Assert-Equal ($c.Left -ge 200 -and $c.Right -le $ui.Form.ClientSize.Width -and $c.Bottom -le $ui.Form.ClientSize.Height) $true "progress: '$($c.Text)' is inside the window"
    }
    Test-NoOverlap @($ui.Title, $ui.Hardware, $ui.Facts, $ui.Detail, $ui.Bar, $ui.Percent, $ui.Message, $ui.LogTitle, $ui.Log, $ui.ViewLog) 'progress:'
    foreach ($t in $ui.FactTiles | Where-Object { $_.Key.Visible }) { Test-Fits $t.Key 'progress tile:'; Test-Fits $t.Value 'progress tile:'; Assert-Equal ($t.Value.Bottom -le $ui.Facts.Height) $true "progress: tile '$($t.Key.Text)' is inside its row" }
    Assert-Equal ($ui.Cmd.Left -gt $ui.ViewLog.Right) $true 'progress: Command prompt is right of What happened'
    Assert-Equal $ui.Log.WordWrap $true 'progress: log lines wrap instead of scrolling sideways'
    Assert-Equal $ui.Percent.Text.StartsWith('Overall 14 %') $true 'progress: overall percent is labelled'
}
finally { $ui.Form.Close(); $ui.Form.Dispose() }

# Wizard layout with big fonts: the same controls Show-DeployWizard builds, laid out by Update-DeployWizardLayout.
$big = New-Object Drawing.Font('Segoe UI', 14)
$form = New-Object Windows.Forms.Form -Property @{ ClientSize = New-Object Drawing.Size(920, 540); Font = $big; StartPosition = 'Manual'; Location = New-Object Drawing.Point(-3000, -3000); ShowInTaskbar = $false }
$lbl = { param($t) New-Object Windows.Forms.Label -Property @{ Location = New-Object Drawing.Point(224, 0); Size = New-Object Drawing.Size(672, 22); Text = $t } }
$w = @{
    Form = $form; IsDomain = $true
    Title = (& $lbl 'Name this computer'); HwLabel = (& $lbl 'Dell Latitude 5521   Serial GWHZLG3   SKU 0A67')
    Error = (& $lbl 'This PC has no internal disk that Windows can be installed on.')
    Back = New-Object Windows.Forms.Button -Property @{ Text = 'Back' }
    Next = New-Object Windows.Forms.Button -Property @{ Text = 'Next' }
    Cancel = New-Object Windows.Forms.Button -Property @{ Text = 'Cancel' }
    Tools = New-Object Windows.Forms.Button -Property @{ Text = 'Troubleshooting' }
    ListEdge = New-Object Windows.Forms.Panel -Property @{ Padding = (New-Object Windows.Forms.Padding(1)); Tag = 'Edge' }; List = New-Object Windows.Forms.ListBox -Property @{ Dock = 'Fill'; IntegralHeight = $false }; About = (& $lbl '')
    NameLabel = (& $lbl 'Computer name'); NameBox = New-Object Windows.Forms.TextBox
    NameHint = (& $lbl 'Suggested from the hardware. You can change it.'); JoinLabel = (& $lbl 'Joins the domain Borealc.on.ca')
    OuLabel = (& $lbl 'Organizational unit (empty for the default Computers container)'); OuBox = New-Object Windows.Forms.TextBox
    DiskLabel = (& $lbl 'Disk to erase and install Windows on'); DiskBox = New-Object Windows.Forms.ComboBox
    HasApps = $true
    CustomizeApps = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Customize applications for this PC' }
    AppsLabel = (& $lbl 'Applications installed at first boot (ticked ones, top to bottom)'); Apps = New-Object Windows.Forms.CheckedListBox
    Summary = New-Object Windows.Forms.Panel
    DiskText = (& $lbl '0: NVMe SSD (512 GB, NVMe)'); OneDisk = $false
    Confirm = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Erase disk 0 and everything on it, then deploy' }
    SecretIntro = (& $lbl 'These passwords are not on this USB stick. Type them once here: they are kept in memory for this deployment only, and nothing else is asked once Windows starts installing.')
    SecretRows = @()
    EraseIntro = (& $lbl 'For a PC that leaves the company (given away, sold or recycled): every sector of these disks is overwritten with zeros, so nothing on them can be recovered. No Windows is installed. An erase report is saved in Logs\Erase on the USB stick or share. An SSD takes minutes, a hard disk can take hours.')
    EraseDisks = (& $lbl "0: NVMe SSD (512 GB, NVMe)`n1: ST1000LM035 (932 GB, SATA)")
    EraseConfirm = New-Object Windows.Forms.CheckBox -Property @{ Text = 'Erase every disk listed above. Nothing on them can be recovered.' }
}
$w.Title.Font = New-Object Drawing.Font('Segoe UI', 20)
$w.Pages = foreach ($i in 0..5) { New-Object Windows.Forms.Panel }
$form.Controls.AddRange(@($w.Title, $w.HwLabel, $w.Error, $w.Back, $w.Next, $w.Cancel, $w.Tools) + $w.Pages)
$w.ListEdge.Controls.Add($w.List)
$w.Pages[0].Controls.AddRange(@($w.ListEdge, $w.About))
$w.Pages[1].Controls.Add($w.SecretIntro)
$w.Pages[2].Controls.AddRange(@($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.OuBox, $w.DiskLabel, $w.DiskBox, $w.DiskText, $w.CustomizeApps))
$w.Pages[3].Controls.AddRange(@($w.AppsLabel, $w.Apps))
$w.Pages[4].Controls.AddRange(@($w.Summary, $w.Confirm))
$w.Pages[5].Controls.AddRange(@($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm))
Set-SecretRows -Wiz $w -Secrets @(
    [pscustomobject]@{ Key = 'config\secrets\admin.txt'; Label = 'Local Administrator password' },
    [pscustomobject]@{ Key = 'config\secrets\join.txt'; Label = 'Join account password (CORP\svc-join)' })
$form.Show()
try {
    Update-DeployWizardLayout -Wiz $w
    foreach ($c in $w.Title, $w.HwLabel, $w.Error, $w.Back, $w.Next, $w.Cancel, $w.Tools, $w.NameLabel, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.DiskLabel, $w.CustomizeApps, $w.AppsLabel, $w.Confirm) {
        Test-Fits $c 'wizard:'
    }
    Test-NoOverlap @($w.Title, $w.HwLabel) 'wizard header:'
    # Template page: the list (in its theme-coloured edge) and what the template does, side by side in the page.
    Test-NoOverlap @($w.ListEdge, $w.About) 'wizard template page:'
    Assert-Equal ($w.ListEdge.Bottom -le $w.Pages[0].Height -and $w.List.Height -eq $w.ListEdge.Height - 2) $true 'wizard template page: the list fills its 1-pixel edge, inside the page'
    Test-NoOverlap @($w.NameLabel, $w.NameBox, $w.NameHint, $w.JoinLabel, $w.OuLabel, $w.OuBox, $w.DiskLabel, $w.DiskBox, $w.CustomizeApps) 'wizard name page:'
    Assert-Equal ($w.CustomizeApps.Bottom -le $w.Pages[2].Height) $true 'wizard name page: application customization is inside the page'
    Assert-Equal ($w.Tools.Right -lt $w.Back.Left) $true 'wizard: troubleshooting has room left of Back'
    Test-NoOverlap @($w.Summary, $w.Confirm) 'wizard confirm page:'
    # Erase this PC: the note, the disks and the confirmation box, one under the other, inside the page.
    Test-NoOverlap @($w.EraseIntro, $w.EraseDisks, $w.EraseConfirm) 'wizard erase page:'
    Test-Fits $w.EraseConfirm 'wizard erase:'
    Assert-Equal ($w.EraseConfirm.Bottom -le $w.Pages[5].Height) $true 'wizard erase: the confirmation box is inside the page'
    Assert-Equal ($w.DiskBox.Bottom -le $w.Pages[2].Height) $true 'wizard: the disk box is inside the page'
    Assert-Equal ($w.Pages[2].Top -ge $w.HwLabel.Bottom) $true 'wizard: pages start under the header'
    Assert-Equal ($w.Pages[2].Bottom -le $w.Error.Top -and $w.Error.Bottom -le $w.Next.Top) $true 'wizard: page, error and buttons stack'
    Assert-Equal ($w.Cancel.Right -le $form.ClientSize.Width -and $w.Back.Left -ge 224) $true 'wizard: buttons are inside the window'
    # Passwords page: the note, then a label and a box per password, all on the page and none overlapping.
    Assert-Equal @($w.SecretRows).Count 2 'wizard passwords: one row per password'
    Assert-Equal (@($w.SecretRows | Where-Object { $_.Box.UseSystemPasswordChar }).Count) 2 'wizard passwords: the boxes hide what is typed'
    $secretControls = @($w.SecretIntro) + @($w.SecretRows | ForEach-Object { $_.Label; $_.Box })
    Test-NoOverlap $secretControls 'wizard passwords page:'
    foreach ($r in $w.SecretRows) { Test-Fits $r.Label 'wizard passwords:' }
    Assert-Equal ($w.SecretRows[-1].Box.Bottom -le $w.Pages[1].Height) $true 'wizard passwords: the last box is inside the page'
    # Another answer file replaces the rows instead of adding to them.
    Set-SecretRows -Wiz $w -Secrets @([pscustomobject]@{ Key = 'config\secrets\pin.txt'; Label = 'BitLocker PIN' })
    Assert-Equal "$(@($w.SecretRows).Count)|$($w.Pages[1].Controls.Count)" '1|3' 'wizard passwords: rows replaced for the next answer file'
    Set-SecretRows -Wiz $w -Secrets @()
    Assert-Equal "$(@($w.SecretRows).Count)|$($w.Pages[1].Controls.Count)" '0|1' 'wizard passwords: none missing leaves only the note'
    Update-DeployWizardLayout -Wiz $w


    $domainDiskTop = $w.DiskLabel.Top; $ouTop = $w.OuLabel.Top
    $w.IsDomain = $false; $w.OuLabel.Visible = $false; $w.OuBox.Visible = $false
    Update-DeployWizardLayout -Wiz $w
    Assert-Equal ($w.DiskLabel.Top -eq $ouTop -and $w.DiskLabel.Top -lt $domainDiskTop) $true 'wizard: a workgroup moves the disk up into the OU rows'

    # One internal disk: its name as text in place of the drop-down, inside the page.
    $w.OneDisk = $true; $w.DiskBox.Visible = $false
    Update-DeployWizardLayout -Wiz $w
    Assert-Equal ($w.DiskText.Top -gt $w.DiskLabel.Top -and $w.DiskText.Bottom -le $w.Pages[2].Height) $true 'wizard: one disk shows as text under its label'
    Test-Fits $w.DiskText 'wizard one disk:'

    # Confirm page: one label pair per summary line, no scroll bar, every row inside the panel, the ERASE line red.
    $lines = @(
        'Template:     Win11-Standard', 'Image:        E:\Images\Win11.wim (index 1)', 'Drivers:      Dell\Latitude 5521',
        "Applications: $((1..30 | ForEach-Object { "App number $_" }) -join ', ')", 'Name:         LAB-01',
        'Joins:        domain corp.example.com as CORP\svc-join', 'Firmware:     UEFI (GPT disk)', 'ERASE disk:   0: NVMe SSD (512 GB, NVMe)')
    Set-SummaryRows -Wiz $w -Lines $lines
    Update-DeployWizardLayout -Wiz $w
    Assert-Equal @($w.SummaryRows).Count 8 'wizard confirm: one row per summary line'
    Assert-Equal ($w.Summary -is [Windows.Forms.ScrollableControl] -and -not $w.Summary.AutoScroll) $true 'wizard confirm: the summary never scrolls'
    Test-NoOverlap @($w.SummaryRows | ForEach-Object Value) 'wizard confirm values:'
    Test-NoOverlap @($w.SummaryRows | ForEach-Object Key) 'wizard confirm keys:'
    Assert-Equal (@($w.SummaryRows | Where-Object { $_.Key.Right -gt $_.Value.Left }).Count) 0 'wizard confirm: each value is beside its key'
    Assert-Equal ($w.SummaryRows[-1].Value.Bottom -le $w.Summary.Height) $true 'wizard confirm: the last row (ERASE) is inside the panel'
    Assert-Equal ($w.SummaryRows[3].Value.AutoEllipsis -and $w.SummaryRows[3].Value.Height -lt 4 * $big.Height) $true 'wizard confirm: a long line is cut to two lines with ...'
    Assert-Equal "$($w.SummaryRows[-1].Key.Text)|$($w.SummaryRows[-1].Value.ForeColor.ToArgb() -eq (Get-ThemeColor 'Bad').ToArgb())" 'ERASE disk|True' 'wizard confirm: the ERASE line is red'
}
finally { $form.Close(); $form.Dispose() }

# Full screen: the windows fill the screen with no title bar, and the layout fills the bigger window.
$ui = New-DeployProgressForm
try {
    Set-FullScreen -Form $ui.Form
    Update-DeployProgressLayout -Ui $ui
    $screen = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    Assert-Equal "$($ui.Form.FormBorderStyle)|$($ui.Form.Bounds)" "None|$screen" 'full screen: no title bar, the whole screen'
    Assert-Equal ($ui.Restart.Right -eq $ui.Form.ClientSize.Width - 24 -and $ui.Restart.Bottom -eq $ui.Form.ClientSize.Height - 12) $true 'full screen: Restart in the bottom right corner'
    Assert-Equal ($ui.LogEdge.Right -eq $ui.Restart.Right -and $ui.StatusEdge.Right -eq $ui.Restart.Right) $true 'full screen: the cards are as wide as the window'
    Assert-Equal ($ui.LogEdge.Bottom -lt $ui.Footer.Top -and $ui.Log.Bottom -le $ui.LogEdge.Bottom -and $ui.Log.Top -gt $ui.StatusEdge.Bottom) $true 'full screen: the log sits in its card above the footer'
}
finally { $ui.Form.Dispose() }
$wizSrc = Get-Content -Raw (Join-Path $repo 'src/DeployWizard.psm1')
$progSrc = Get-Content -Raw (Join-Path $repo 'src/DeployProgress.psm1')
Assert-Equal ($wizSrc -match 'Set-FullScreen -Form \$form' -and $progSrc -match 'Set-FullScreen -Form \$ui\.Form') $true 'wizard and progress window are full screen'
$wizForm = [regex]::Match($wizSrc, "(?s)Text = 'Deploy Windows'; ClientSize.*?\}").Value
Assert-Equal ($wizForm -match 'TopMost = \$true') $false 'the full-screen wizard is not TopMost (Command prompt opens over it)'

# WinPE's desktop background: the logo and the caption on dark blue, put in boot.wim by the stick build.
$jpg = [IO.Path]::Combine([IO.Path]::GetTempPath(), "winpe-wallpaper-$PID.jpg")
try {
    [void](New-WinPEWallpaper -Path $jpg)
    $img = New-Object Drawing.Bitmap($jpg)
    try {
        Assert-Equal "$($img.Width)x$($img.Height)" '1920x1080' 'wallpaper: full HD'
        $corner = $img.GetPixel(10, 10)
        Assert-Equal ($corner.B -gt $corner.R -and $corner.R -lt 60) $true 'wallpaper: dark blue background'
        $changed = 0
        foreach ($dx in -60, -30, 0, 30, 60) { foreach ($dy in -120, -90, -60, -30) {
            $p = $img.GetPixel(960 + $dx, 540 + $dy)
            if ([Math]::Abs($p.R - $corner.R) + [Math]::Abs($p.G - $corner.G) + [Math]::Abs($p.B - $corner.B) -gt 60) { $changed++ }
        } }
        Assert-Equal ($changed -gt 0) $true 'wallpaper: the logo is drawn in the middle'
    }
    finally { $img.Dispose() }
}
finally { Remove-Item -LiteralPath $jpg -ErrorAction SilentlyContinue }
$mediaSrc = Get-Content -Raw (Join-Path $repo 'src/New-DeploymentMedia.ps1')
Assert-Equal ($mediaSrc -match "New-WinPEWallpaper" -and $mediaSrc -match "Windows\\System32\\winpe\.jpg") $true 'the stick build replaces winpe.jpg'

# Show-DeployWizard lays the wizard out on each page.
$src = Get-Content -Raw (Join-Path $repo 'src/DeployWizard.psm1')
Assert-Equal ($src -match '\$w\.Layout = \{ Update-DeployWizardLayout') $true 'Show-DeployWizard uses Update-DeployWizardLayout'

Complete-Tests 'All WinPE layout tests passed.'
