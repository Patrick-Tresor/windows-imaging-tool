# Answer file editor window: every setting of an answer file as a form.
# Dot-sourced by ImagingConsole.ps1, which loads WPF, ConsoleData.psm1 and AnswerFile.psm1.

# Real .NET types so the editable grids can bind two-way.
class TaskRow {
    [string]$Phase
    [string]$Script
    [string]$Command
    [string]$Task      # what the Task column shows: the library task (Command: an older answer file's plain command, refused on save)
}

function Show-AnswerEditor {
    <#
    .SYNOPSIS
        Opens the editor for an existing answer file (-Path) or a new one (-NewName). Returns $true when saved.
    #>
    param(
        [Parameter(Mandatory)]$Owner,
        [Parameter(Mandatory)][string]$ContentRoot,
        [string]$Path,
        [string]$NewName
    )
    $isNew = -not $Path
    $a = if ($isNew) { Get-NewAnswer -Name $NewName } else { Read-AnswerFile -Path $Path -SkipValidation }

    $form = New-ConsoleWindow 'AnswerEditor.xaml' -Owner $Owner
    $win = $form.Window
    $e = $form.Controls
    $win.Title = if ($isNew) { 'New template' } else { "Template: $($a.Name)" }
    $state = @{ Saved = $false }

    # --- Choices -------------------------------------------------------------------------------------------
    $images = @(Get-ImageList -ContentRoot $ContentRoot -SkipRelease)
    # Windows from Microsoft (no golden image) is the first choice; the Images folder's images follow.
    $msChoice = 'Windows 11 from Microsoft (downloaded at deploy)'
    $e.CmbImage.ItemsSource = @(@($msChoice) + @($images | ForEach-Object { "Images\$($_.Name)" }))
    $e.CmbMsEdition.ItemsSource = @(Get-MicrosoftEditions)
    $e.CmbTimeZone.ItemsSource = @([TimeZoneInfo]::GetSystemTimeZones() | ForEach-Object Id)
    $cultures = @([Globalization.CultureInfo]::GetCultures('SpecificCultures') | Sort-Object Name | ForEach-Object Name)
    foreach ($c in 'CmbLanguage', 'CmbFallback') { $e[$c].ItemsSource = $cultures }
    $e.GridTasks.Columns[0].ItemsSource = @(Get-TaskPhaseChoices)   # shows First boot, keeps FIRSTBOOT
    $refreshTaskLibrary = {
        # Available: the library's tasks (a task missing from the library still shows in the run order, and
        # Get-AnswerFileIssues reports it).
        $e.LstTaskLibrary.ItemsSource = @(Get-TaskList -ContentRoot $ContentRoot)
    }

    $showIndex = {
        # One edition (every capture of this tool): it is the one, so the Edition row is hidden. Several editions,
        # or an image the console can't read (a number is typed): the row shows.
        $one = $e.CmbIndex.Items.Count -eq 1 -and "$($e.CmbIndex.Items[0])" -match '^[1-9]\d*:'
        if ($one) { $e.CmbIndex.Text = "$($e.CmbIndex.Items[0])" }
        foreach ($c in $e.LblIndex, $e.CmbIndex) { $c.Visibility = if ($one) { 'Collapsed' } else { 'Visible' } }
    }
    $showSource = {
        # Windows from Microsoft has an edition, no version and no index.
        $ms = $e.CmbImage.Text -eq $msChoice
        foreach ($c in $e.LblMsEdition, $e.CmbMsEdition, $e.TxtMsHint) { $c.Visibility = if ($ms) { 'Visible' } else { 'Collapsed' } }
        if ($ms) { foreach ($c in $e.LblVersion, $e.CmbVersion, $e.LblIndex, $e.CmbIndex) { $c.Visibility = 'Collapsed' } }
        else { foreach ($c in $e.LblVersion, $e.CmbVersion) { $c.Visibility = 'Visible' } }
    }
    $updateIndexes = {
        # Editions from the selected image, as "index: name". A pinned version lists that copy's editions.
        # Falls back to typing a number.
        $img = $images | Where-Object { "Images\$($_.Name)" -eq $e.CmbImage.Text } | Select-Object -First 1
        $pinned = if ($e.CmbVersion.SelectedItem) { $e.CmbVersion.SelectedItem.Version } else { '' }
        $previous = $e.CmbIndex.Text
        if ($img -and $pinned) {
            $editions = @()
            try { $editions = @(Get-ImageEditions -ImagePath (Get-ImageVersionPath -ImagePath (Join-Path (Join-Path $ContentRoot 'Images') $img.Name) -Version $pinned)) } catch { Write-ConsoleNote $_ }
            $e.CmbIndex.ItemsSource = $editions
        } else {
            $e.CmbIndex.ItemsSource = @(if ($img) { $img.EditionChoices })
        }
        if (-not $e.CmbIndex.Items.Count -and $previous -match '^\s*(\d+)') { $e.CmbIndex.Text = $Matches[1] }
        & $showIndex
        & $showSource
    }
    $updateVersions = {
        # Current plus the versions kept in Images\Previous for an image in the Images folder, with $Want selected.
        param([string]$Want)
        $state.VersionsFor = $e.CmbImage.Text
        $items = @([pscustomobject]@{ Version = ''; Display = 'Current (follows recaptures, updates and rollbacks)' })
        $img = $images | Where-Object { "Images\$($_.Name)" -eq $e.CmbImage.Text } | Select-Object -First 1
        if ($img) {
            $items += @(Get-ImageVersionRows -ContentRoot $ContentRoot -ImageName $img.Name | Where-Object Version | ForEach-Object {
                [pscustomobject]@{ Version = $_.Version; Display = ('{0}   {1}{2}' -f $_.Version, $_.Reason, $(if ($_.Note) { " - $($_.Note)" })) }
            })
        }
        if ($Want -and -not ($items | Where-Object Version -eq $Want)) {
            $items += [pscustomobject]@{ Version = $Want; Display = "$Want   (missing from Images\Previous)" }
        }
        $e.CmbVersion.ItemsSource = $items
        $e.CmbVersion.SelectedItem = $items | Where-Object Version -eq $Want | Select-Object -First 1
        & $updateIndexes
    }
    $e.CmbVersion.Add_SelectionChanged({ & $updateIndexes })
    $e.CmbImage.Add_SelectionChanged({ $win.Dispatcher.BeginInvoke([Action]{ if ($e.CmbImage.Text -ne $state.VersionsFor) { & $updateVersions '' } else { & $updateIndexes } }) | Out-Null })

    # --- Load ------------------------------------------------------------------------------------------------
    $e.TxtName.Text = $a.Name
    $e.TxtName.IsEnabled = $isNew
    $e.RbUnattended.IsChecked = $a.Mode -ne 'Interactive'
    $e.RbInteractive.IsChecked = $a.Mode -eq 'Interactive'

    $fromMicrosoft = $a.PSObject.Properties['ImageSource'] -and $a.ImageSource -eq 'Microsoft'
    $e.CmbImage.Text = if ($fromMicrosoft) { $msChoice } else { $a.ImageFile }
    $edition = if ($a.PSObject.Properties['ImageEdition'] -and $a.ImageEdition) { $a.ImageEdition } else { 'Professional' }
    $e.CmbMsEdition.SelectedItem = @($e.CmbMsEdition.ItemsSource | Where-Object Edition -eq $edition) | Select-Object -First 1
    if (-not $e.CmbMsEdition.SelectedItem) { $e.CmbMsEdition.SelectedIndex = 0 }
    & $updateVersions "$($a.ImageVersion)"
    $e.CmbIndex.Text = $a.ImageIndex
    & $showIndex
    & $showSource

    $selected = [Collections.ObjectModel.ObservableCollection[string]]::new()
    foreach ($n in $a.Applications) { $selected.Add($n) }
    $e.LstSelected.ItemsSource = $selected
    $refreshAvailable = {
        $e.LstAvailable.ItemsSource = @(Get-ApplicationList -ContentRoot $ContentRoot | Where-Object { $selected -notcontains $_.Name })
    }
    & $refreshAvailable

    $e.TxtFullName.Text = $a.FullName
    $e.TxtOrg.Text = $a.Organization
    $e.TxtProductKey.Text = $a.ProductKey
    $e.CmbTimeZone.Text = $a.TimeZone
    # Two languages only; keyboards, formats and locales follow from them (Get-RegionalSettings).
    $e.CmbLanguage.Text = if ($a.UILanguage) { $a.UILanguage } else { $a.SystemLocale }
    $e.CmbFallback.Text = $a.UILanguageFallback
    $e.TxtLanguagePacks.Text = @($(if ($a.PSObject.Properties['LanguagePacks']) { $a.LanguagePacks })) -join '; '
    $e.ChkAdmin.IsChecked = $a.EnableAdministrator
    $pwState = { param($enc) if ((Test-SavedPassword -Encrypted $enc)) { 'A password is saved (encrypted in the template). Leave empty to keep it.' } else { 'No password saved yet.' } }
    $e.TxtAdminPwState.Text = & $pwState $a.AdminPasswordEncrypted

    $e.RbNameWmi.IsChecked = $a.NamingMode -eq 'WMI'
    $e.RbNameCustom.IsChecked = $a.NamingMode -eq 'Custom'
    $e.RbNamePrompt.IsChecked = $a.NamingMode -eq 'Prompt'
    $e.TxtPrefix.Text = $a.Prefix
    $e.CmbWmi.Text = $a.WmiQuery
    $e.TxtScheme.Text = $a.CustomScheme

    $e.RbDomain.IsChecked = $a.Membership -eq 'Domain'
    $e.RbWorkgroup.IsChecked = $a.Membership -ne 'Domain'
    $e.TxtDomain.Text = $a.Domain
    $e.TxtOU.Text = $a.OrganizationalUnit
    $e.TxtJoinUser.Text = $a.JoinUser
    $e.TxtJoinDomain.Text = $a.JoinDomain
    $e.TxtWorkgroup.Text = $a.Workgroup
    $e.TxtJoinPwState.Text = & $pwState $a.JoinPasswordEncrypted

    $tasks = [Collections.ObjectModel.ObservableCollection[TaskRow]]::new()
    foreach ($t in $a.Tasks) {
        $r = [TaskRow]::new(); $r.Phase = $t.Phase; $r.Command = $t.Command
        $r.Script = if ($t.PSObject.Properties['Script']) { $t.Script } else { '' }
        # An older answer file's plain command no longer runs: it shows as Command, and saving says to replace it.
        $r.Task = if ($r.Script) { $r.Script } else { 'Command' }
        $tasks.Add($r)
    }
    $e.GridTasks.ItemsSource = $tasks
    & $refreshTaskLibrary



    $bl = $a.BitLocker
    $e.ChkBitLocker.IsChecked = $bl.Enabled
    $e.ChkBlAD.IsChecked = $bl.BackupToAD
    $e.TxtBlFolder.Text = $bl.RecoveryKeyFolder

    # --- Behaviour -------------------------------------------------------------------------------------------
    $syncEnabled = {
        $e.PwdAdmin.IsEnabled = [bool]$e.ChkAdmin.IsChecked
        foreach ($c in 'LblWmi', 'PnlWmi') { $e[$c].IsEnabled = -not $e.RbNameCustom.IsChecked }
        foreach ($c in 'LblScheme', 'TxtScheme') { $e[$c].IsEnabled = [bool]$e.RbNameCustom.IsChecked }
        $dom = [bool]$e.RbDomain.IsChecked
        foreach ($c in 'TxtDomain', 'TxtOU', 'TxtJoinUser', 'TxtJoinDomain', 'PwdJoin') { $e[$c].IsEnabled = $dom }
        $e.TxtWorkgroup.IsEnabled = -not $dom
        $on = [bool]$e.ChkBitLocker.IsChecked
        $e.TxtBlFolder.IsEnabled = $on
        # Recovery keys only go to AD from a domain-joined PC.
        $e.ChkBlAD.IsEnabled = $on -and $dom
        if (-not $dom) { $e.ChkBlAD.IsChecked = $false }
    }
    foreach ($c in 'RbInteractive', 'RbUnattended', 'RbNameWmi', 'RbNameCustom', 'RbNamePrompt', 'RbDomain', 'RbWorkgroup') { $e[$c].Add_Checked($syncEnabled) }
    foreach ($c in 'ChkAdmin', 'ChkBitLocker') { $e[$c].Add_Click($syncEnabled) }
    & $syncEnabled

    # Applications
    $e.BtnAppAdd.Add_Click({ $app = $e.LstAvailable.SelectedItem; if ($app) { $selected.Add($app.Name); & $refreshAvailable } })
    $e.LstAvailable.Add_MouseDoubleClick({ $app = $e.LstAvailable.SelectedItem; if ($app) { $selected.Add($app.Name); & $refreshAvailable } })
    $e.BtnAppRemove.Add_Click({ $n = $e.LstSelected.SelectedItem; if ($n) { [void]$selected.Remove($n); & $refreshAvailable } })
    $e.BtnAppUp.Add_Click({ $i = $e.LstSelected.SelectedIndex; if ($i -gt 0) { $selected.Move($i, $i - 1); $e.LstSelected.SelectedIndex = $i - 1 } })
    $e.BtnAppDown.Add_Click({ $i = $e.LstSelected.SelectedIndex; if ($i -ge 0 -and $i -lt $selected.Count - 1) { $selected.Move($i, $i + 1); $e.LstSelected.SelectedIndex = $i + 1 } })
    $e.BtnNewApp.Add_Click({
        # With a missing app selected in the install order (e.g. from an answer file import), build that one.
        $sel = $e.LstSelected.SelectedItem
        $missing = if ($sel -and -not (Test-Path -LiteralPath (Join-Path $ContentRoot "Applications\$sel\app.json"))) { $sel }
        $name = if ($missing) { Show-AppPackEditor -Owner $win -ContentRoot $ContentRoot -SuggestedName $missing }
                else { Show-AppPackEditor -Owner $win -ContentRoot $ContentRoot }
        if ($name -and $selected -notcontains $name) { $selected.Add($name) }
        if ($name) { & $refreshAvailable }
    })

    # Tasks: picked from the library like the applications (the same task can run twice, e.g. with other arguments).
    $addTask = {
        # A library task, at the time it is set to run by default.
        param($Row)
        if (-not $Row) { return }
        $r = [TaskRow]::new(); $r.Script = $Row.Name; $r.Task = $Row.Name; $r.Command = ''
        $r.Phase = if ($Row.Definition -and $Row.Definition.phase) { $Row.Definition.phase } else { 'FIRSTBOOT' }
        $tasks.Add($r); $e.GridTasks.SelectedItem = $r
    }
    $e.BtnTaskAdd.Add_Click({ & $addTask $e.LstTaskLibrary.SelectedItem })
    $e.LstTaskLibrary.Add_MouseDoubleClick({ & $addTask $e.LstTaskLibrary.SelectedItem })
    $e.BtnTaskNew.Add_Click({
        $name = Show-TaskEditor -Owner $win -ContentRoot $ContentRoot
        if (-not $name) { return }
        & $refreshTaskLibrary
        & $addTask (@($e.LstTaskLibrary.ItemsSource) | Where-Object Name -eq $name | Select-Object -First 1)
    })
    $e.BtnTaskRemove.Add_Click({ $r = $e.GridTasks.SelectedItem; if ($r -is [TaskRow]) { [void]$tasks.Remove($r) } })
    $e.BtnTaskUp.Add_Click({ $i = $e.GridTasks.SelectedIndex; if ($i -gt 0) { $tasks.Move($i, $i - 1); $e.GridTasks.SelectedIndex = $i - 1 } })
    $e.BtnTaskDown.Add_Click({ $i = $e.GridTasks.SelectedIndex; if ($i -ge 0 -and $i -lt $tasks.Count - 1) { $tasks.Move($i, $i + 1); $e.GridTasks.SelectedIndex = $i + 1 } })


    # --- Collect and save ------------------------------------------------------------------------------------
    $collect = {
        $e.GridTasks.CommitEdit('Row', $true) | Out-Null
        $a.Name          = $e.TxtName.Text.Trim()
        $a.Mode          = if ($e.RbInteractive.IsChecked) { 'Interactive' } else { 'Unattended' }
        # The PC always restarts into Windows when the deploy is done (the result screen still has Shut down).
        $a.Reboot        = $true
        $a.Shutdown      = $false
        if ($e.CmbImage.Text -eq $msChoice) {
            $a | Add-Member -NotePropertyName ImageSource -NotePropertyValue 'Microsoft' -Force
            $a | Add-Member -NotePropertyName ImageEdition -NotePropertyValue $(if ($e.CmbMsEdition.SelectedItem) { $e.CmbMsEdition.SelectedItem.Edition } else { 'Professional' }) -Force
            $a.ImageFile = ''; $a.ImageIndex = 1; $a.ImageVersion = ''
        } else {
            $a | Add-Member -NotePropertyName ImageSource -NotePropertyValue 'Library' -Force
            $a.ImageFile     = $e.CmbImage.Text.Trim()
            $a.ImageIndex    = if ($e.CmbIndex.Text -match '^\s*(\d+)') { [int]$Matches[1] } else { 0 }
            $a.ImageVersion  = if ($e.CmbVersion.SelectedItem) { $e.CmbVersion.SelectedItem.Version } else { '' }
        }
        $a.Applications  = @($selected)
        $a.FullName      = $e.TxtFullName.Text.Trim()
        $a.Organization  = $e.TxtOrg.Text.Trim()
        $a.ProductKey    = $e.TxtProductKey.Text.Trim()
        $a.TimeZone      = $e.CmbTimeZone.Text.Trim()
        $regional = Get-RegionalSettings $e.CmbLanguage.Text $e.CmbFallback.Text
        foreach ($n in 'InputLocale', 'SystemLocale', 'UILanguage', 'UILanguageFallback', 'UserLocale') { $a.$n = $regional.$n }
        $a | Add-Member -NotePropertyName LanguagePacks -NotePropertyValue @(ConvertTo-LanguageList $e.TxtLanguagePacks.Text) -Force
        $a.EnableAdministrator  = [bool]$e.ChkAdmin.IsChecked
        $a.NamingMode    = if ($e.RbNameCustom.IsChecked) { 'Custom' } elseif ($e.RbNamePrompt.IsChecked) { 'Prompt' } else { 'WMI' }
        $a.Prefix        = $e.TxtPrefix.Text.Trim()
        $a.WmiQuery      = $e.CmbWmi.Text.Trim()
        $a.CustomScheme  = $e.TxtScheme.Text.Trim()
        $a.Membership    = if ($e.RbDomain.IsChecked) { 'Domain' } else { 'Workgroup' }
        $a.Domain        = $e.TxtDomain.Text.Trim()
        $a.OrganizationalUnit = $e.TxtOU.Text.Trim()
        $join = Split-JoinAccount -User $e.TxtJoinUser.Text -Domain $e.TxtJoinDomain.Text
        $a.JoinUser      = $join.User
        $a.JoinDomain    = $join.Domain
        $a.Workgroup     = $e.TxtWorkgroup.Text.Trim()
        $a.Tasks         = @($tasks | Where-Object { $_.Command -or $_.Script } | ForEach-Object {
            [pscustomobject]@{ Phase = $_.Phase; Script = "$($_.Script)".Trim(); Command = "$($_.Command)".Trim() }
        })
        $a.BitLocker.Enabled           = [bool]$e.ChkBitLocker.IsChecked
        $a.BitLocker.UsedSpaceOnly     = $true
        $a.BitLocker.BackupToAD        = [bool]$e.ChkBlAD.IsChecked
        $a.BitLocker.RecoveryKeyFolder = $e.TxtBlFolder.Text.Trim()
        $a.BitLocker.RequireBackup     = $true
    }

    # The example updates by itself as the choice, prefix, query or scheme change. This PC's serial is read once and
    # each WMI query's value is kept, so typing does not run WMI again for a query already read.
    $wmiMeaning = @{
        'SELECT SerialNumber FROM Win32_BIOS'                       = 'The serial number (service tag) from the BIOS. Best for most PCs. If a PC has none, its serial is found in another place by itself.'
        'SELECT SerialNumber FROM Win32_SystemEnclosure'            = 'The serial number printed on the case. If a PC has none (HP Pavilion), its serial is found in another place by itself.'
        'SELECT IdentifyingNumber FROM Win32_ComputerSystemProduct' = 'The product serial number.'
        'SELECT SMBIOSAssetTag FROM Win32_SystemEnclosure'          = 'The asset tag set in the BIOS. Empty on PCs without one.'
    }
    $state.WmiValues = @{}
    $updateNamePreview = {
        $query = $e.CmbWmi.Text.Trim()
        $known = $wmiMeaning.Keys | Where-Object { $_ -eq $query } | Select-Object -First 1
        $e.TxtWmiMeaning.Text = if ($known) { $wmiMeaning[$known] } else { 'Your own query: its first value names the PC.' }
        if ($null -eq $state.Serial) {
            $state.Serial = try { Get-PcSerial } catch { '' }
        }
        $mode = if ($e.RbNameCustom.IsChecked) { 'Custom' } elseif ($e.RbNamePrompt.IsChecked) { 'Prompt' } else { 'WMI' }
        $wmiValue = ''
        $failed = ''
        if ($mode -ne 'Custom' -and $query) {
            if (-not $state.WmiValues.ContainsKey($query)) {
                $state.WmiValues[$query] = try { [pscustomobject]@{ Value = "$(Get-WmiNamingValue -Query $query)"; Error = '' } }
                                           catch { [pscustomobject]@{ Value = ''; Error = $_.Exception.Message } }
            }
            $wmiValue = $state.WmiValues[$query].Value
            $failed = $state.WmiValues[$query].Error
        }
        $sample = [pscustomobject]@{ NamingMode = $mode; Prefix = $e.TxtPrefix.Text.Trim(); WmiQuery = $query; CustomScheme = $e.TxtScheme.Text.Trim() }
        if ($mode -eq 'Custom' -and -not $sample.CustomScheme) {
            $e.TxtNamePreview.Text = ''
            $e.TxtNamePreviewNote.Text = 'Type a scheme, for example LAB-####.'
            return
        }
        if ($failed) {
            $e.TxtNamePreview.Text = ''
            $e.TxtNamePreviewNote.Text = "The WMI query does not work on this PC: $failed"
            return
        }
        $example = Get-ComputerNameExample -Answer $sample -WmiValue $wmiValue -Serial $state.Serial
        $e.TxtNamePreview.Text = $example.Name
        $e.TxtNamePreviewNote.Text = @($example.Notes) -join ' '
    }
    # Only while the page shows, so opening the editor does not wait for WMI.
    $queueNamePreview = { if ($e.NavComputerName.IsSelected) { $win.Dispatcher.BeginInvoke([Action]{ & $updateNamePreview }) | Out-Null } }
    foreach ($c in 'RbNameWmi', 'RbNameCustom', 'RbNamePrompt') { $e[$c].Add_Checked($queueNamePreview) }
    foreach ($c in 'TxtPrefix', 'TxtScheme') { $e[$c].Add_TextChanged($queueNamePreview) }
    $e.CmbWmi.Add_SelectionChanged($queueNamePreview)
    $e.CmbWmi.Add_LostKeyboardFocus($queueNamePreview)
    $e.LstSections.Add_SelectionChanged($queueNamePreview)

    $e.BtnCancel.Add_Click({ $win.Close() })
    $e.BtnSave.Add_Click({
        try {
            & $collect
            # A domain join or Administrator password is required the first time; later it can stay as saved.
            $joinPwSaved = Test-SavedPassword -Encrypted $a.JoinPasswordEncrypted
            $joinProblem = Get-DomainJoinProblem -Answer $a -PasswordTyped ([bool]$e.PwdJoin.Password) -PasswordSaved $joinPwSaved
            if ($joinProblem) {
                # Show the page and put the cursor in the field that is missing.
                $e.LstSections.SelectedItem = $e.NavDomain
                $win.UpdateLayout()
                [void]$e[$joinProblem.Control].Focus()
                throw $joinProblem.Message
            }
            # Windows Setup reads these at Getting ready, after the disk is erased: a password typed in the product
            # key box stopped a deploy there (specialize, Microsoft-Windows-Shell-Setup).
            $settingProblem = @((Test-ProductKeyValue $a.ProductKey), (Test-TimeZoneId $a.TimeZone)) | Where-Object { $_ } | Select-Object -First 1
            if ($settingProblem) {
                $e.LstSections.SelectedItem = if (Test-ProductKeyValue $a.ProductKey) { $e.NavAdvanced } else { $e.NavWindows }
                $win.UpdateLayout()
                if (Test-ProductKeyValue $a.ProductKey) { [void]$e.TxtProductKey.Focus() } else { [void]$e.CmbTimeZone.Focus() }
                throw $settingProblem
            }
            if ($a.EnableAdministrator -and -not $e.PwdAdmin.Password -and -not (Test-SavedPassword -Encrypted $a.AdminPasswordEncrypted)) {
                throw 'Enter the Administrator password (Advanced).'
            }
            Save-AnswerFromEditor -ContentRoot $ContentRoot -Answer $a -JoinPassword $e.PwdJoin.Password `
                -AdminPassword $e.PwdAdmin.Password -IsNew:$isNew | Out-Null
            $state.Saved = $true
            $win.Close()
        } catch {
            $e.TxtProblems.Text = $_.Exception.Message
        }
    })

    [void]$win.ShowDialog()
    $state.Saved
}
