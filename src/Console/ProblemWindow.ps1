# The What happened window: what a log says went wrong, in plain words, instead of the log in Notepad (Patrick,
# 2026-12-13: "make everything that needs a log show like a GUI version of the problem"). Every place that used to
# open a log calls Show-LogReport: the Progress window's cards, the Images and Driver Library rows, the Dashboard,
# the Capture wizard's disk check. Open full log stays in the window for the rare time every line is needed.
# Dot-sourced by ImagingConsole.ps1; Get-LogProblems is in src\LogProblems.psm1.

$script:ProblemDot = '  ' + [char]0x00B7 + '  '

function ConvertTo-ProblemCard {
    # One Get-LogProblems item as the card's bindings (plain strings, so the XAML needs no converters).
    param([Parameter(Mandatory)]$Problem)
    $said = if ($Problem.Message -and $Problem.Message -ne $Problem.Title) { "The log says: $($Problem.Message)" } else { '' }
    $times = if ($Problem.Count -gt 1) { "Seen $($Problem.Count) times" } else { '' }
    $when = if ($Problem.Time) { ([datetime]$Problem.Time).ToString('HH:mm:ss') } else { '' }
    $lines = @($Problem.Lines)
    [pscustomobject]@{
        Tone            = $(if ($Problem.Severity -eq 'Error') { 'Error' } else { 'Warning' })
        Tag             = (@($(if ($Problem.Severity -eq 'Error') { 'Problem' } else { 'Warning' }), $times, $when) | Where-Object { $_ }) -join $script:ProblemDot
        Title           = $Problem.Title
        Said            = $said
        SaidVisibility  = $(if ($said) { 'Visible' } else { 'Collapsed' })
        Cause           = $Problem.Cause
        CauseVisibility = $(if ($Problem.Cause) { 'Visible' } else { 'Collapsed' })
        Fix             = $(if ($Problem.Fix) { $Problem.Fix } else { '' })
        FixVisibility   = $(if ($Problem.Fix) { 'Visible' } else { 'Collapsed' })
        LinesHeader     = "Log lines ($($lines.Count))"
        LogText         = ($lines -join [Environment]::NewLine)
    }
}

function Get-ProblemVerdictView {
    # The tag over the headline: its words and tone.
    param([Parameter(Mandatory)]$Report)
    switch ($Report.Verdict) {
        'Failed'   { [pscustomobject]@{ Tone = 'Error';   Text = 'Failed' } }
        'Warnings' { [pscustomobject]@{ Tone = 'Warning'; Text = 'Finished with warnings' } }
        'Ok'       { [pscustomobject]@{ Tone = 'Success'; Text = 'No problems' } }
        'Running'  { [pscustomobject]@{ Tone = '';        Text = 'Still running' } }
        default    { [pscustomobject]@{ Tone = '';        Text = 'No log yet' } }
    }
}

function Show-LogReport {
    <#
    .SYNOPSIS
        Reads -Path and shows what went wrong (Show-ProblemWindow), or says there is no log yet.
    .DESCRIPTION
        -Title names what ran ("Building USB stick DEPLOY", "PC-0042"); -Noun is the word in the headline
        ("USB stick build", "deployment"). -Failed / -FailedStep / -ErrorMessage come from the job's progress, when
        the caller has it.
    #>
    param($Owner, [string]$Path, [string]$Title = 'What happened', [string]$Noun = 'job',
        [switch]$Failed, [string]$FailedStep, [string]$ErrorMessage, [switch]$Running)
    $report = Get-LogProblems -Path $Path -Noun $Noun -Failed:$Failed -FailedStep $FailedStep -ErrorMessage $ErrorMessage -Running:$Running
    Show-ProblemWindow -Owner $Owner -Report $report -Title $Title
}

function Show-ProblemWindow {
    param($Owner, [Parameter(Mandatory)]$Report, [string]$Title = 'What happened')
    if (-not $Owner) { $Owner = $script:window }
    $form = New-ProblemWindow -Owner $Owner -Report $Report -Title $Title
    [void]$form.Window.ShowDialog()
}

function New-ProblemWindow {
    # The window filled from a Get-LogProblems report, not shown yet (tests show it themselves). Its buttons find
    # what they need on the window's Tag, so they work whoever shows it.
    param($Owner, [Parameter(Mandatory)]$Report, [string]$Title = 'What happened')
    $form = New-ConsoleWindow 'ProblemWindow.xaml' -Owner $Owner
    $dlg = $form.Window
    $c = $form.Controls
    $dlg.Title = "What happened - $Title"
    $verdict = Get-ProblemVerdictView -Report $Report
    $c.TagVerdict.DataContext = $verdict
    $c.TxtVerdict.Text = $verdict.Text
    $c.TxtHeadline.Text = $Report.Headline
    $sub = @($Title)
    if ($Report.Started -and $Report.Ended) {
        $sub += '{0:yyyy-MM-dd HH:mm} to {1:HH:mm}' -f $Report.Started, $Report.Ended
    }
    if ($Report.Path) { $sub += [IO.Path]::GetFileName($Report.Path) }
    $c.TxtSubtitle.Text = (@($sub | Where-Object { $_ }) -join $script:ProblemDot)
    $c.LstProblems.ItemsSource = @($Report.Problems | ForEach-Object { ConvertTo-ProblemCard -Problem $_ })
    # No problem line: the end of the log says what it was doing (a run that stopped), or that it went fine.
    if (-not @($Report.Problems).Count -and @($Report.LastLines).Count) {
        $c.PnlLastLines.Visibility = 'Visible'
        $c.TxtLastLinesHeading.Text = switch ($Report.Verdict) { 'Ok' { 'How it ended' } 'Running' { 'What it is doing now' } default { 'The last thing it did' } }
        $c.TxtLastLines.Text = @($Report.LastLines) -join [Environment]::NewLine
    }
    $c.BtnOpenLog.IsEnabled = [bool]($Report.Path -and (Test-Path -LiteralPath $Report.Path))
    $dlg.Tag = @{ Controls = $c; Text = (Format-LogProblemsText -Report $Report -Title $Title); Path = $Report.Path }
    $c.BtnCopy.Add_Click({
        param($sender)
        $t = [Windows.Window]::GetWindow($sender).Tag
        try { [Windows.Clipboard]::SetText($t.Text); $t.Controls.TxtNote.Text = 'Copied to the clipboard.' }
        catch { $t.Controls.TxtNote.Text = 'Could not copy: the clipboard is busy. Try again.' }
    })
    $c.BtnOpenLog.Add_Click({
        param($sender)
        $path = [Windows.Window]::GetWindow($sender).Tag.Path
        if ($path -and (Test-Path -LiteralPath $path)) { Start-Process -FilePath notepad.exe -ArgumentList ('"{0}"' -f $path) }
    })
    $c.BtnClose.Add_Click({ param($sender) [Windows.Window]::GetWindow($sender).Close() })
    $form
}
