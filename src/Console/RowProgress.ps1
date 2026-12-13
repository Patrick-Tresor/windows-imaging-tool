# Work shown in the row it is about instead of the Progress window (Patrick, 2026-11-27: show the entry, and in front
# of it that it is downloading; then the same on every page that opened the Progress window, except the USB stick
# and network boot builds, which keep their step list there). Dot-sourced by ImagingConsole.ps1 after
# BuildProgress.ps1.
#   Images tab: a capture (a new row on top until the image is there), an update, a rollback: the image's Status.
#   Computers tab: Reinstall agent in each PC's Agent column, Reimage in its Reimage column.
#   Driver library: driver pack downloads (DriverDownloader.ps1 puts them on the rows, in its own words; the
#   right-click menu and Clear the message are these).
# The job runs and is read as before (Start-ConsoleJob, Show-BuildProgress -NoWindow); a job that worked lets go
# 5 s after it ends and the page reloads; a failed one keeps its message on the row until Clear the message (right-
# click), and What happened (right-click) has the details.
# The image cards show it as a progress panel (Patrick, 2026-12-12: "a well-made progress bar"): the step, Step N of
# M, the whole job's percent, what DISM is on and the time left, in an ImagingTool.CardProgress on each row (Progress)
# that changes in place, so the bar's motion never restarts.

if (-not ('ImagingTool.CardProgress' -as [type])) {
    Add-Type -TypeDefinition @'
using System.ComponentModel;
namespace ImagingTool {
    public class CardProgress : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        bool active, failed, indeterminate; double percent; string percentText, title, stepText, detail, timeText, message;
        void Changed(string p) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(p)); }
        public bool Active { get { return active; } set { if (active != value) { active = value; Changed("Active"); } } }
        public bool Failed { get { return failed; } set { if (failed != value) { failed = value; Changed("Failed"); } } }
        public bool Indeterminate { get { return indeterminate; } set { if (indeterminate != value) { indeterminate = value; Changed("Indeterminate"); } } }
        public double Percent { get { return percent; } set { if (percent != value) { percent = value; Changed("Percent"); } } }
        public string PercentText { get { return percentText; } set { if (percentText != value) { percentText = value; Changed("PercentText"); } } }
        public string Title { get { return title; } set { if (title != value) { title = value; Changed("Title"); } } }
        public string StepText { get { return stepText; } set { if (stepText != value) { stepText = value; Changed("StepText"); } } }
        public string Detail { get { return detail; } set { if (detail != value) { detail = value; Changed("Detail"); } } }
        public string TimeText { get { return timeText; } set { if (timeText != value) { timeText = value; Changed("TimeText"); } } }
        public string Message { get { return message; } set { if (message != value) { message = value; Changed("Message"); } } }
    }
}
'@
}

# How long each step of an image update takes, roughly, for the card's one percent for the whole job (adding the
# updates is most of it). Steps not named count 1.
$script:ImageUpdateStepWeights = @{ download = 4; copy = 8; update = 70; export = 15; save = 3 }

function Start-RowJob {
    # Follows a Start-ConsoleJob job in rows of -Grid ('images' or 'computers'). -Keys: the image name (file name or base
    # name) or the PC names. -Column: the Computers column to write in ('Agent' or 'Reimage'). -FailedWord starts an
    # image's failure message ('Capture failed'). Returns the job.
    param(
        [Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][ValidateSet('images', 'computers')][string]$Grid,
        [Parameter(Mandatory)][string[]]$Keys,
        [string]$Column,
        [string]$FailedWord = 'Failed',
        [string]$Noun = 'job',
        # Step id -> its share of the whole job, for the image card's percent ($script:ImageUpdateStepWeights).
        [hashtable]$StepWeights,
        [scriptblock]$OnFinished,
        $Owner = $script:window
    )
    # A new attempt supersedes any failure left on the card by the previous job.
    if ($Grid -eq 'images') {
        foreach ($key in $Keys) { [void](Clear-RowJobMessage -Grid images -Row ([pscustomobject]@{ Name = $key })) }
    }
    $ctx = Show-BuildProgress -Owner $Owner -ProgressFile $Job.ProgressFile -LogPath $Job.LogPath -Process $Job.Process -Title $Title `
        -Noun $Noun -RemoveWhenDoneSeconds 5 -NoWindow -OnFinished $OnFinished -OnUpdate { param($j) Update-RowJobs -Grid $j.RowTarget.Grid }
    $ctx.RowTarget = @{ Grid = $Grid; Keys = @($Keys); Column = $Column; FailedWord = $FailedWord; Weights = $StepWeights }
    $ctx.Dismissed = @{}
    Update-RowJobs -Grid $Grid
    $ctx
}

function Get-JobRowStatus {
    # What one row says, from its steps (Get-BuildStepView rows: Name, State, Percent, Status, Detail, Indeterminate)
    # and the job's view (SummaryState, Summary, Finished). $null once its work is done: the row shows itself again.
    # -UseDetail: the text is the step's detail (PC rows, whose step is named after the PC).
    param([object[]]$Steps, $Job, [string]$FailedWord = 'Failed', [switch]$UseDetail)
    $steps = @($Steps | Where-Object { $_ })
    $failedText = { param($why) $why = "$why".Trim(); if (-not $FailedWord) { $why } elseif ($why) { "${FailedWord}: $why" } else { $FailedWord } }
    $bad = @($steps | Where-Object { "$($_.State)" -eq 'failed' })[0]
    if ($bad) {
        return [pscustomobject]@{ Text = (& $failedText $(if ($bad.Detail) { $bad.Detail } else { $bad.Name })); Percent = 0; Busy = $false; Indeterminate = $false; Failed = $true }
    }
    $jobFailed = $Job -and "$($Job.SummaryState)" -eq 'error'
    $open = @($steps | Where-Object { "$($_.State)" -in 'running', 'pending' })
    if ($jobFailed -and ($open -or -not $steps)) {
        $why = "$($Job.Summary)" -replace '^Failed:\s*', ''
        if ($why -match 'Open log|What happened' -or -not $why) { $why = 'it stopped before the end' }
        return [pscustomobject]@{ Text = (& $failedText $why); Percent = 0; Busy = $false; Indeterminate = $false; Failed = $true }
    }
    if ($steps -and -not $open) { return $null }
    if ($Job -and $Job.Finished) { return $null }
    $run = @($steps | Where-Object { "$($_.State)" -eq 'running' })[0]
    if ($run) {
        $label = if ($UseDetail) { $(if ("$($run.Detail)") { "$($run.Detail)" } else { 'Working' }) } else { "$($run.Name)" }
        if ("$($run.Status)" -and -not $run.Indeterminate) {
            return [pscustomobject]@{ Text = "$label $($run.Status)"; Percent = [double]$run.Percent; Busy = $true; Indeterminate = $false; Failed = $false }
        }
        return [pscustomobject]@{ Text = $label; Percent = 0; Busy = $true; Indeterminate = $true; Failed = $false }
    }
    [pscustomobject]@{ Text = $(if ($steps) { 'Waiting' } else { 'Starting' }); Percent = 0; Busy = $true; Indeterminate = $true; Failed = $false }
}

function Get-CardProgressValues {
    # What an image card's progress panel shows, from Get-RowJobState (-State: Job, Status) or $null (no work on it):
    # Active, Failed, Indeterminate, Percent (whole job, steps weighted by -Weights or the job's), PercentText, Title
    # (the running step), StepText ('Step 3 of 5'), Detail (what the step is on), TimeText ('about 12 min left', else
    # the time so far) and Message (a failure). -Now (UTC) is for the tests.
    param($State, [hashtable]$Weights, [DateTime]$Now = [DateTime]::UtcNow)
    $v = [ordered]@{ Active = $false; Failed = $false; Indeterminate = $false; Percent = [double]0; PercentText = ''; Title = ''; StepText = ''; Detail = ''; TimeText = ''; Message = '' }
    if (-not $State -or -not $State.Status) { return $v }
    $st = $State.Status
    if ($st.Failed) { $v.Failed = $true; $v.Message = "$($st.Text)"; return $v }
    $job = $State.Job
    if (-not $Weights -and $job -and $job.RowTarget -and $job.RowTarget.Weights) { $Weights = $job.RowTarget.Weights }
    $steps = @(if ($job) { @($job.Rows) | Where-Object { $_ } })
    $v.Active = $true
    $total = 0.0; $done = 0.0; $runIndex = -1; $run = $null
    for ($i = 0; $i -lt $steps.Count; $i++) {
        $s = $steps[$i]
        $w = 1.0
        if ($Weights -and "$($s.Id)" -and $Weights.ContainsKey("$($s.Id)")) { $w = [double]$Weights["$($s.Id)"] }
        $total += $w
        switch ("$($s.State)") {
            { $_ -in 'done', 'reused', 'skipped' } { $done += $w }
            'running' {
                if (-not $run) { $run = $s; $runIndex = $i }
                if (-not $s.Indeterminate) { $done += $w * [Math]::Max(0, [Math]::Min(100, [double]$s.Percent)) / 100 }
            }
        }
    }
    if (-not $steps -or $total -le 0) {
        $v.Indeterminate = $true; $v.Title = "$($st.Text)"
    } else {
        $pct = [Math]::Min(99, [Math]::Floor(100 * $done / $total))
        $v.Percent = [double]$pct; $v.PercentText = "$pct%"
        if ($run) {
            $v.Title = "$($run.Name)"; $v.Detail = "$($run.Detail)"
            $v.StepText = "Step $($runIndex + 1) of $($steps.Count)"
        } else { $v.Title = "$($st.Text)" }
    }
    $started = if ($job -and $job.Started) { [DateTime]$job.Started } else { $null }
    if ($started) {
        $secs = ($Now - $started.ToUniversalTime()).TotalSeconds
        $left = if (-not $v.Indeterminate -and (Get-Command Format-TimeLeft -ErrorAction SilentlyContinue)) { Format-TimeLeft -ElapsedSeconds $secs -Percent $v.Percent } else { '' }
        $v.TimeText = if ($left) { $left } elseif (Get-Command Format-BuildElapsed -ErrorAction SilentlyContinue) { "$(Format-BuildElapsed $secs) so far" } else { '' }
    }
    $v
}

function Set-CardProgress {
    # Puts Get-CardProgressValues on the row's Progress (an ImagingTool.CardProgress, added once), in place.
    param([Parameter(Mandatory)]$Row, $Values)
    $p = $Row.PSObject.Properties['Progress']
    # ::new(), not New-Object: New-Object's object is wrapped in a PSObject, which the card's binding reads once and
    # never hears change (the card showed nothing while an update ran, 2026-12-13).
    if (-not $p -or -not ($p.Value -is [ImagingTool.CardProgress])) { $Row | Add-Member -NotePropertyName Progress -NotePropertyValue ([ImagingTool.CardProgress]::new()) -Force }
    $card = $Row.Progress
    if (-not $Values) { $Values = Get-CardProgressValues -State $null }
    foreach ($k in @($Values.Keys)) { $card.$k = $Values[$k] }
}

function Get-RowJobKeyMatch {
    # True when a row key is one of the job's keys: images by name without the extension (a capture knows only
    # the name), PCs by name.
    param([string]$Key, [string[]]$Keys, [string]$Grid)
    if ($Grid -eq 'images') { $Key = [IO.Path]::GetFileNameWithoutExtension($Key); $Keys = @($Keys | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) }) }
    [bool](@($Keys | Where-Object { $_ -eq $Key }).Count)
}

function Test-ImageActionReady {
    # Use the worker state even before the card refreshes or when the last visible step is already done.
    param($Row)
    if (-not $Row -or ($Row.PSObject.Properties['IsJobEntry'] -and $Row.IsJobEntry)) { return $false }
    foreach ($job in $script:WindowlessJobs) {
        if ($job.RowTarget.Grid -ne 'images' -or $job.View.Finished) { continue }
        if (Get-RowJobKeyMatch -Key $Row.Name -Keys $job.RowTarget.Keys -Grid images) { return $false }
    }
    $true
}

function Get-RowJobState {
    # The latest job of -Grid on the row -Key (optionally only those writing -Column) and its status, or $null.
    param([string]$Grid, [string]$Key, [string]$Column)
    $jobs = @($script:WindowlessJobs | Where-Object { $_.RowTarget -and $_.RowTarget.Grid -eq $Grid -and (-not $Column -or $_.RowTarget.Column -eq $Column) })
    [array]::Reverse($jobs)
    foreach ($job in $jobs) {
        $t = $job.RowTarget
        $k = @($t.Keys | Where-Object { Get-RowJobKeyMatch -Key $Key -Keys @($_) -Grid $Grid })[0]
        if (-not $k -or $job.Dismissed.ContainsKey($k)) { continue }
        if ($Grid -eq 'computers') {
            # The PC's own step; while it waits, a shared step before it (Getting the Office files ready).
            $own = @($job.Rows | Where-Object { $_.Name -eq $k })
            $shared = @($job.Rows | Where-Object { $_.Name -notin $t.Keys -and $_.State -eq 'running' })
            $st = if ($own -and $own[0].State -eq 'pending' -and $shared) { Get-JobRowStatus -Steps $shared -Job $job.View -FailedWord '' }
                  else { Get-JobRowStatus -Steps $own -Job $job.View -FailedWord '' -UseDetail }
        } else {
            $st = Get-JobRowStatus -Steps @($job.Rows) -Job $job.View -FailedWord $t.FailedWord
        }
        if ($st) { return [pscustomobject]@{ Job = $job; Key = $k; Status = $st } }
    }
    $null
}

function Update-RowJobs {
    # Writes the jobs onto the rows of -Grid; redraws only when something changed.
    param([Parameter(Mandatory)][string]$Grid)
    if ($Grid -eq 'drivers') { Update-DriverDownloadRows; return }   # its rows are $script:drivers, not a grid's
    if (-not $script:ui) { return }
    if ($Grid -eq 'images') { Update-ImageRowJobs } else { Update-ComputerRowJobs }
}

function Set-RowStatusValues {
    # The Status, bar and tip of a row (a PSObject); $true when anything changed.
    param([Parameter(Mandatory)]$Row, $State)
    $st = if ($State) { $State.Status } else { $null }
    $values = [ordered]@{
        Status = $(if ($st) { $st.Text } else { '' }); Percent = $(if ($st) { $st.Percent } else { 0 })
        Busy = $(if ($st) { $st.Busy } else { $false }); Indeterminate = $(if ($st) { $st.Indeterminate } else { $false })
        Failed = $(if ($st) { $st.Failed } else { $false })
        StatusTip = $(if ($st -and $st.Failed) { "$($st.Text)`nRight-click the row: What happened, Clear the message." } elseif ($st) { $st.Text } else { $null })
    }
    $changed = $false
    foreach ($k in $values.Keys) {
        $p = $Row.PSObject.Properties[$k]
        if (-not $p) { $Row | Add-Member -NotePropertyName $k -NotePropertyValue $values[$k]; $changed = $true }
        elseif ("$($p.Value)" -ne "$($values[$k])") { $p.Value = $values[$k]; $changed = $true }
    }
    $changed
}

function Update-ImageRowJobs {
    # Images tab: each image's Status; a capture's image not in the list yet gets a row on top until it is there.
    $g = $script:ui.GridImages
    # The full row list, not the grid's (the "Filter rows" box may have narrowed what it shows). $null outside the
    # console (the tests): then the grid's own list is the full one.
    $rows = @(if ($null -ne $script:rowsImages) { $script:rowsImages | Where-Object { $_ } } else { $g.ItemsSource | Where-Object { $_ } })
    $changed = $false
    # Captures (and anything else) whose image has no row yet.
    $extra = @()
    foreach ($job in @($script:WindowlessJobs | Where-Object { $_.RowTarget -and $_.RowTarget.Grid -eq 'images' })) {
        foreach ($k in @($job.RowTarget.Keys)) {
            if (@($rows | Where-Object { Get-RowJobKeyMatch -Key $_.Name -Keys @($k) -Grid 'images' }).Count) { continue }
            if (Get-RowJobState -Grid 'images' -Key $k) { $extra += [pscustomobject]@{ Name = $k; IsJobEntry = $true } }
        }
    }
    $keep = @($rows | Where-Object { -not ($_.PSObject.Properties['IsJobEntry'] -and $_.IsJobEntry) -or (Get-RowJobState -Grid 'images' -Key $_.Name) })
    if ($extra -or $keep.Count -ne $rows.Count) {
        $rows = @($extra) + @($keep)
        if ($null -ne $script:rowsImages) { $script:rowsImages = $rows }
        $g.ItemsSource = $rows
        $changed = $true
    }
    foreach ($r in $rows) {
        $state = Get-RowJobState -Grid 'images' -Key $r.Name
        if (Set-RowStatusValues -Row $r -State $state) { $changed = $true }
        Set-CardProgress -Row $r -Values (Get-CardProgressValues -State $state)
    }
    # The cards follow their Progress by themselves; the list (whose rows the cards show) is redrawn only when shown,
    # as a redraw remakes the cards and restarts their bars (twice a second while a job runs).
    if ($changed -and "$($g.Visibility)" -eq 'Visible') { try { $g.Items.Refresh() } catch { } }
}

function Update-ComputerRowJobs {
    # Computers tab: Reinstall agent in the Agent column, Reimage in the Reimage column. What the column said before
    # (<Column>Base) comes back when the job lets go, unless the tab refreshed the column meanwhile
    # (<Column>Shown is what was written, so a refreshed value is seen as the new base).
    $g = $script:ui.GridComputers
    # No Reinstall agent or Reimage running and none shown: nothing to write (saves a look per row and column on every
    # refresh, Patrick 2026-12-01: the Computers tab was slow with many PCs).
    $anyJob = @($script:WindowlessJobs | Where-Object { $_.RowTarget -and $_.RowTarget.Grid -eq 'computers' }).Count -gt 0
    if (-not $anyJob -and -not $script:computerRowJobsShown) { return }
    $changed = $false
    $script:computerRowJobsShown = $anyJob
    foreach ($r in @($g.ItemsSource | Where-Object { $_ })) {
        foreach ($col in 'Agent', 'Reimage') {
            $base = $r.PSObject.Properties["${col}Base"]
            $shown = $r.PSObject.Properties["${col}Shown"]
            $state = Get-RowJobState -Grid 'computers' -Key "$($r.Name)" -Column $col
            if ($state) {
                $text = $state.Status.Text
                if (-not $shown -or "$($r.$col)" -ne "$($shown.Value)") {
                    $r | Add-Member -NotePropertyName "${col}Base" -NotePropertyValue $r.$col -Force
                }
                $r | Add-Member -NotePropertyName "${col}Shown" -NotePropertyValue $text -Force
                if ("$($r.$col)" -ne $text) { $r | Add-Member -NotePropertyName $col -NotePropertyValue $text -Force; $changed = $true }
            } elseif ($shown) {
                if ("$($r.$col)" -eq "$($shown.Value)") { $r | Add-Member -NotePropertyName $col -NotePropertyValue $(if ($base) { $base.Value } else { '' }) -Force; $changed = $true }
                $r.PSObject.Properties.Remove("${col}Shown")
                if ($base) { $r.PSObject.Properties.Remove("${col}Base") }
            }
        }
    }
    if ($changed) {
        try { $g.Items.Refresh() } catch { }
        # The Reimage column shows while a reimage writes in it (it hides when every row is empty).
        if (Get-Command Update-EmptyColumns -ErrorAction SilentlyContinue) { Update-EmptyColumns $g }
    }
}

function Get-RowJobsOn {
    # The jobs shown on a row (for its right-click menu).
    param([string]$Grid, $Row)
    if (-not $Row) { return @() }
    # Driver library (DriverDownloader.ps1): the row holds its download's job and pack index.
    if ($Grid -eq 'drivers') {
        if (-not ($Row.PSObject.Properties['DownloadJob'] -and $Row.DownloadJob)) { return @() }
        return @([pscustomobject]@{ Job = $Row.DownloadJob; Key = $Row.DownloadIndex; Status = [pscustomobject]@{ Busy = $Row.Busy } })
    }
    @(foreach ($col in $(if ($Grid -eq 'computers') { 'Agent', 'Reimage' } else { '' })) { Get-RowJobState -Grid $Grid -Key "$($Row.Name)" -Column $col }) | Where-Object { $_ }
}

function Clear-RowJobMessage {
    # Clear the message: the row's failed jobs let go of it (a running one stays). Returns how many were cleared.
    param([string]$Grid, $Row)
    $n = 0
    foreach ($s in @(Get-RowJobsOn -Grid $Grid -Row $Row)) {
        if ($s.Status.Busy) { continue }
        $s.Job.Dismissed[$s.Key] = $true
        $n++
        if ($s.Job.Dismissed.Count -ge @($s.Job.RowTarget.Keys).Count) { Remove-ProgressJob -Ctx $s.Job }
    }
    Update-RowJobs -Grid $Grid
    $n
}

function Add-RowMenu {
    <#
    .SYNOPSIS
        A right-click menu on the rows of a grid: the page's row actions, so the page needs no button for them.
        -Items: @{ Header; Click } (Click gets the grid), optionally When = { param($row) ... } (the entry is greyed
        out when it gives $false; without it the entry needs a selected row), Text = { param($row) ... } (the
        entry's text for that row), ToolTip, Items (a submenu of such entries), Data (passed last to When, Text and Click) and Separator = $true (a line).
        Right-click selects the row under the mouse first.
        Returns the menu.
    #>
    param([Parameter(Mandatory)]$DataGrid, [object[]]$Items = @())
    $menu = New-Object Windows.Controls.ContextMenu
    $menu.Tag = @{ DataGrid = $DataGrid; Entries = (New-Object Collections.ArrayList) }
    foreach ($i in @($Items | Where-Object { $_ })) { Add-RowMenuItem -Menu $menu -Item $i }
    $menu.Add_Opened({
        param($sender)
        $t = $sender.Tag
        $row = $t.DataGrid.SelectedItem
        foreach ($e in $t.Entries) {
            $m = $e.MenuItem
            $m.Visibility = if ($e.VisibleWhen -and -not [bool]$(try { & $e.VisibleWhen $t.DataGrid $row $e.Data } catch { $false })) { 'Collapsed' } else { 'Visible' }
            $m.IsEnabled = if ($e.When) { [bool]$(try { & $e.When $row $e.Data } catch { $false }) } else { [bool]$row }
            if ($e.Text) { $m.Header = try { & $e.Text $row $e.Data } catch { $e.Header } }
        }
    })
    $DataGrid.Add_PreviewMouseRightButtonDown({
        param($sender, $e)
        try {
            $dep = $e.OriginalSource
            while ($dep -and -not ($dep -is [Windows.Controls.DataGridRow])) {
                $dep = if ($dep -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($dep) } else { $dep.Parent }
            }
            if ($dep -and -not $sender.SelectedItems.Contains($dep.Item)) { $sender.SelectedItem = $dep.Item }
        } catch { }
    })
    $DataGrid.ContextMenu = $menu
    $menu
}

function Add-RowMenuItem {
    # One entry of an Add-RowMenu menu (see there for -Item). Item.Data goes to When, Text and Click as their last
    # argument (no closures: they would not see the console's functions). Item.Items makes a submenu of those entries
    # (Computers tab: On the PC, Look up); -Parent is the menu item they go under.
    param([Parameter(Mandatory)]$Menu, [Parameter(Mandatory)]$Item, $Parent)
    # Not "$into = if (...) { ...Items }": an if statement unrolls a collection, so an empty menu gave $null and the
    # console stopped at start (2026-12-01, "Impossible d'appeler une methode dans une expression Null").
    $into = $Menu.Items
    if ($Parent) { $into = $Parent.Items }
    if ($Item.Separator) { [void]$into.Add((New-Object Windows.Controls.Separator)); return }
    $m = New-Object Windows.Controls.MenuItem -Property @{ Header = $Item.Header }
    if ($Item.ToolTip) { $m.ToolTip = $Item.ToolTip; [Windows.Controls.ToolTipService]::SetShowOnDisabled($m, $true) }
    [void]$into.Add($m)
    [void]$Menu.Tag.Entries.Add(@{ MenuItem = $m; Header = $Item.Header; When = $Item.When; VisibleWhen = $Item.VisibleWhen; Text = $Item.Text; Data = $Item.Data })
    if ($Item.Items) {
        foreach ($c in @($Item.Items | Where-Object { $_ })) { Add-RowMenuItem -Menu $Menu -Item $c -Parent $m }
        return
    }
    $m.Tag = @{ DataGrid = $Menu.Tag.DataGrid; Click = $Item.Click; Data = $Item.Data }
    $m.Add_Click({ param($sender, $e) $e.Handled = $true; Invoke-Safely { & $sender.Tag.Click $sender.Tag.DataGrid $sender.Tag.Data } })
}

function Get-HiddenColumns {
    # The column headers hidden on a grid (-Key, such as 'ad'), from console.json's hiddenColumns; -Default until
    # the grid's columns were chosen once.
    param([Parameter(Mandatory)][string]$Key, $Config, [string[]]$Default = @())
    if (-not $Config -or -not $Config.PSObject.Properties['hiddenColumns'] -or -not $Config.hiddenColumns) { return @($Default) }
    $h = $Config.hiddenColumns
    if ($h.PSObject.Properties[$Key]) { @($h.$Key | Where-Object { $_ }) } else { @($Default) }
}

function Set-HiddenColumns {
    # Stores the hidden column headers of grid -Key in -Config (console.json); the caller saves it.
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Config, [string[]]$Headers = @())
    if (-not $Config.PSObject.Properties['hiddenColumns'] -or -not $Config.hiddenColumns) {
        $Config | Add-Member -NotePropertyName hiddenColumns -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $Config.hiddenColumns | Add-Member -NotePropertyName $Key -NotePropertyValue @($Headers) -Force
}

$script:ColumnChooserKeys = @{}
function Add-ColumnChooser {
    <#
    .SYNOPSIS
        Right-click a column header of the grid: a menu with a tick per column, to hide the ones you do not use (the
        first column always stays). The choice is kept in console.json under -Key and comes back at the next start.
        -DefaultHidden: the columns hidden until the first choice (rarely used ones).
    #>
    param([Parameter(Mandatory)]$DataGrid, [Parameter(Mandatory)][string]$Key, [string[]]$DefaultHidden = @())
    $script:ColumnChooserKeys[$DataGrid.Name] = $Key
    $hidden = @(Get-HiddenColumns -Key $Key -Config (Get-ConsoleConfig) -Default $DefaultHidden)
    foreach ($c in @($DataGrid.Columns | Select-Object -Skip 1)) { if ("$($c.Header)" -in $hidden) { $c.Visibility = 'Collapsed' } }
    $DataGrid.Add_ContextMenuOpening({
        param($sender, $e)
        $dep = $e.OriginalSource
        while ($dep -and -not ($dep -is [Windows.Controls.Primitives.DataGridColumnHeader]) -and -not ($dep -is [Windows.Controls.DataGridRow])) {
            $dep = if ($dep -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($dep) } else { $dep.Parent }
        }
        if (-not ($dep -is [Windows.Controls.Primitives.DataGridColumnHeader])) { return }
        $e.Handled = $true
        $grid = $sender
        $menu = New-Object Windows.Controls.ContextMenu
        $head = New-Object Windows.Controls.MenuItem -Property @{ Header = 'Columns to show'; IsEnabled = $false }
        [void]$menu.Items.Add($head)
        foreach ($c in @($grid.Columns | Select-Object -Skip 1)) {
            $m = New-Object Windows.Controls.MenuItem -Property @{ Header = "$($c.Header)"; IsCheckable = $true; IsChecked = ($c.Visibility -eq 'Visible'); StaysOpenOnClick = $true }
            $m.Tag = @{ Column = $c; Grid = $grid }
            $m.Add_Click({
                param($item)
                Invoke-Safely {
                    $t = $item.Tag
                    $t.Column.Visibility = if ($item.IsChecked) { 'Visible' } else { 'Collapsed' }
                    $cfg = Get-ConsoleConfig
                    # Columns hidden only because they are empty (Update-EmptyColumns) are not the user's choice.
                    $auto = $null
                    if ($script:EmptyHidden -and $script:EmptyHidden.ContainsKey($t.Grid.Name)) { $auto = $script:EmptyHidden[$t.Grid.Name] }
                    if ($item.IsChecked -and $auto -and $auto.Contains($t.Column)) { [void]$auto.Remove($t.Column) }
                    $off = @($t.Grid.Columns | Where-Object { $_.Visibility -ne 'Visible' -and -not ($auto -and $auto.Contains($_)) } | ForEach-Object { "$($_.Header)" })
                    Set-HiddenColumns -Key $script:ColumnChooserKeys[$t.Grid.Name] -Config $cfg -Headers $off
                    Save-ConsoleConfig $cfg
                    try { Update-DataGridFit $t.Grid } catch { }
                }
            })
            [void]$menu.Items.Add($m)
        }
        $menu.PlacementTarget = $dep
        $menu.IsOpen = $true
    })
}

$script:RowDeleteActions = @{}
function Add-RowDeleteKey {
    # The Delete key on a grid runs -Action (it gets the grid), the same as the menu's Remove or Delete. Not while
    # a cell is being typed in, where Delete deletes a letter.
    param([Parameter(Mandatory)]$DataGrid, [Parameter(Mandatory)][scriptblock]$Action)
    $DataGrid.CanUserDeleteRows = $false
    $script:RowDeleteActions[$DataGrid.Name] = $Action
    $DataGrid.Add_PreviewKeyDown({
        param($sender, $e)
        if ($e.Key -ne [Windows.Input.Key]::Delete -or $e.OriginalSource -is [Windows.Controls.Primitives.TextBoxBase]) { return }
        if (-not $sender.SelectedItem) { return }
        $e.Handled = $true
        $grid = $sender
        Invoke-Safely { & $script:RowDeleteActions[$grid.Name] $grid }
    })
}

function Add-RowJobMenu {
    # Add-RowMenu with, after -Items, the entries for the jobs shown on a row of -Grid: What happened (the log read
    # for problems, ProblemWindow.ps1), Clear the
    # message. -FallbackLog: a script block that gives the row's own log when no job is on it (the Images tab:
    # its last capture or update log), so the page needs no log button.
    param([Parameter(Mandatory)]$DataGrid, [Parameter(Mandatory)][string]$Grid, [scriptblock]$FallbackLog, [object[]]$Items = @())
    $t = @{ Grid = $Grid; FallbackLog = $FallbackLog }
    $log = @{
        Header = 'What happened'; Data = $t
        When = {
            param($row, $t)
            $on = @(Get-RowJobsOn -Grid $t.Grid -Row $row)
            [bool]($on -or ($row -and $t.FallbackLog -and (& $t.FallbackLog $row)))
        }
        Click = {
            param($grid, $t)
            $row = $grid.SelectedItem
            $on = @(Get-RowJobsOn -Grid $t.Grid -Row $row)
            foreach ($s in $on) { Invoke-ProgressJobButton -Ctx $s.Job -Action 'log' }
            if (-not $on -and $row -and $t.FallbackLog) {
                $path = & $t.FallbackLog $row
                if ($path) { Show-LogReport -Owner $script:window -Path $path -Title "$($row.Name)" -Noun 'last run' }
            }
        }
    }
    $clear = @{
        Header = 'Clear the message'; Data = $t
        When = { param($row, $t) [bool](@(Get-RowJobsOn -Grid $t.Grid -Row $row | Where-Object { -not $_.Status.Busy }).Count) }
        Click = { param($grid, $t) [void](Clear-RowJobMessage -Grid $t.Grid -Row $grid.SelectedItem) }
    }
    $all = @($Items | Where-Object { $_ })
    if ($all) { $all += @{ Separator = $true } }
    [void](Add-RowMenu -DataGrid $DataGrid -Items ($all + @($log, $clear)))
}
