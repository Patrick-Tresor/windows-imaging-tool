# Plain-PowerShell tests for the media build's step-by-step progress (src/BuildSteps.psm1), the steps
# New-DeploymentMedia.ps1 reports, and the console's Build progress window (WPF part on Windows only).
# Run: powershell -File tests\BuildSteps.Tests.ps1; exits non-zero when a check fails.

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/BuildSteps.psm1') -Force
Import-Module (Join-Path $repo 'src/DeployStatus.psm1') -Function Format-Duration

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Save-JsonFile (JsonFile.psm1): every JSON file the console, the build and WinPE write goes through it.
Import-Module (Join-Path $repo 'src/JsonFile.psm1') -Force
$jsonDir = Join-Path ([IO.Path]::GetTempPath()) ("jsonfile-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $jsonDir | Out-Null
try {
    $jf = Join-Path $jsonDir 'a.json'
    Save-JsonFile -Path $jf -InputObject ([ordered]@{ name = "Andr$([char]0xE9)"; list = @(1) })
    Save-JsonFile -Path $jf -InputObject ([ordered]@{ name = "Andr$([char]0xE9)"; list = @(1, 2) })
    $bytes = [IO.File]::ReadAllBytes($jf)
    Assert-Equal "$($bytes[0]),$($bytes[1]),$($bytes[2])" '239,187,191' 'JSON files are UTF-8 with a BOM, as 5.1 reads them'
    $back = Get-Content -Raw -LiteralPath $jf -Encoding UTF8 | ConvertFrom-Json
    Assert-Equal "$($back.name)|$($back.list -join ',')" "Andr$([char]0xE9)|1,2" 'a second save replaces the file'
    Assert-Equal (Test-Path "$jf.tmp") $false 'no .tmp file is left behind'
    Save-JsonFile -Path $jf -InputObject @(@{ x = 1 })
    Assert-Equal ((Get-Content -Raw -LiteralPath $jf).Trim().StartsWith('[')) $true 'a one-item list stays a list'
} finally { Remove-Item $jsonDir -Recurse -Force -ErrorAction SilentlyContinue }
$epoch = [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
function ConvertTo-Ms([DateTime]$Time) { [int64]($Time.ToUniversalTime() - $epoch).TotalMilliseconds }

Assert-Equal (Format-Duration 0) '0s' 'elapsed: zero'
Assert-Equal (Format-Duration 82.4) '1m 22s' 'elapsed: minutes and seconds'
Assert-Equal (Format-Duration 3725) '1h 02m' 'elapsed: over an hour'

Assert-Equal (Format-TimeLeft -ElapsedSeconds 10 -Percent 50) '' 'time left: nothing in the first 15 seconds'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 60 -Percent 1) '' 'time left: nothing below 2%'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 30 -Percent 60) 'under 1 min left' 'time left: under a minute'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 120 -Percent 25) 'about 6 min left' 'time left: minutes, rounded up'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 1800 -Percent 25) 'about 1 h 30 min left' 'time left: over an hour'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 600 -Percent 100) '' 'time left: nothing at 100%'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 300 -Percent 4 -FromPercent 1) 'about 2 h 40 min left' 'time left: from the first percent, not from 0'
Assert-Equal (Format-TimeLeft -ElapsedSeconds 300 -Percent 3 -FromPercent 2.5) '' 'time left: nothing until it moved 1% since the first percent'

$dir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-steps-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    # Without a progress file every call is a no-op (the build run by hand).
    Start-BuildProgress -Path '' -Title 'x' -Steps @(, @('a', 'A'))
    Start-BuildStep 'a'; Set-BuildStepProgress 'a' -Percent 50; Complete-BuildStep 'a'; Stop-BuildProgress
    Assert-Equal (@(Get-ChildItem -LiteralPath $dir).Count) 0 'no progress file without -ProgressFile'

    $file = Join-Path $dir 'build.json'
    Start-BuildProgress -Path $file -Title 'Creating USB stick (disk 2)' -LogPath 'C:\log.txt' -Steps @(
        , @('stick', 'Partitioning the USB stick')
        , @('copy', 'Copying images and content')
        , @('packs', 'Copying WinPE driver packs')
    )
    $data = Read-BuildProgress -Path $file
    Assert-Equal @($data.steps).Count 3 'every step is listed from the start'
    Assert-Equal (@($data.steps | ForEach-Object state) -join ',') 'pending,pending,pending' 'all steps start pending'
    Assert-Equal $data.title 'Creating USB stick (disk 2)' 'title saved'
    Assert-Equal (@(Get-ChildItem -LiteralPath $dir -Filter '*.tmp').Count) 0 'no temporary file left behind'

    Start-BuildStep 'stick' -Detail 'WINPE and DEPLOY'
    Complete-BuildStep 'stick'
    Start-BuildStep 'copy'
    Set-BuildStepProgress 'copy' -Percent 42.9 -Detail '2 GB of 5 GB'
    Start-Sleep -Milliseconds 350   # progress writes are throttled
    Set-BuildStepProgress 'copy' -Percent 43.2 -Detail '2.1 GB of 5 GB'
    Complete-BuildStep 'nope'       # an id the list does not have is ignored
    $data = Read-BuildProgress -Path $file
    Assert-Equal (@($data.steps | ForEach-Object state) -join ',') 'done,running,pending' 'states as the build goes'
    Assert-Equal $data.steps[1].percent 43 'percent rounded down'
    Assert-Equal $data.steps[1].detail '2.1 GB of 5 GB' 'detail saved'
    Assert-Equal $data.steps[1].rateFromPercent 42 'the first percent above 0 is kept for the time left'
    Assert-Equal ([int64]$data.steps[1].rateFrom -gt 0) $true 'and when it was seen'

    $view = Get-BuildStepView -Data $data
    Assert-Equal $view.Rows[0].Status 'Complete' 'a done step says Complete'
    Assert-Equal $view.Rows[0].Percent 100 'a done step has a full bar'
    Assert-Equal $view.Rows[1].Status '43%' 'a running step shows its percent'
    Assert-Equal $view.Rows[1].Indeterminate $false 'a step with a percent has a real bar'
    Assert-Equal $view.Rows[2].Time '' 'a pending step has no time'
    Assert-Equal $view.Summary 'Copying images and content...' 'the summary names the running step'
    Assert-Equal $view.Finished $false 'not finished yet'
    Assert-Equal $view.Log 'C:\log.txt' 'log path for Open log'

    # Fixed times: step and total elapsed.
    $t0 = [DateTime]::new(2026, 11, 10, 20, 0, 0, [DateTimeKind]::Utc)
    $fixed = [pscustomobject]@{
        title = 't'; started = (ConvertTo-Ms $t0); finished = 0; error = ''; log = ''
        steps = @(
            [pscustomobject]@{ id = 'a'; name = 'A'; state = 'done'; percent = 100; detail = ''; started = (ConvertTo-Ms $t0); ended = (ConvertTo-Ms $t0.AddSeconds(22)) }
            [pscustomobject]@{ id = 'b'; name = 'B'; state = 'running'; percent = -1; detail = ''; started = (ConvertTo-Ms $t0.AddSeconds(22)); ended = 0 }
        )
    }
    $view = Get-BuildStepView -Data $fixed -Now $t0.AddSeconds(88)
    Assert-Equal $view.Rows[0].Time '22s' 'a done step keeps its own time'
    Assert-Equal $view.Rows[1].Time '1m 06s' 'a running step counts up'
    Assert-Equal $view.Rows[1].Indeterminate $true 'a step without a percent shows a busy bar'
    Assert-Equal $view.Elapsed '1m 28s' 'total elapsed'
    $fixed.steps[1].percent = 25
    $view = Get-BuildStepView -Data $fixed -Now $t0.AddSeconds(142)
    Assert-Equal $view.Rows[1].Status '25%, about 6 min left' 'a running step with a percent says how long it still needs'
    # DISM sat at 0% for 30 min while it scanned files, then went from 1% to 4% in 3 min: about 1.5 h left, not 13 h.
    $fixed.steps[1] | Add-Member -NotePropertyName rateFrom -NotePropertyValue (ConvertTo-Ms $t0.AddMinutes(30))
    $fixed.steps[1] | Add-Member -NotePropertyName rateFromPercent -NotePropertyValue 1
    $fixed.steps[1].percent = 4
    $view = Get-BuildStepView -Data $fixed -Now $t0.AddMinutes(33)
    Assert-Equal $view.Rows[1].Status '4%, about 1 h 36 min left' 'time left ignores the wait before the first percent'

    # An error: the running step fails, with only the first line of the message.
    Stop-BuildProgress -Message "Copying Images\W11.wim to the USB stick failed: device not ready.`nAt line 12 char 3"
    $view = Get-BuildStepView -Data (Read-BuildProgress -Path $file)
    Assert-Equal (@($view.Rows | ForEach-Object State) -join ',') 'done,failed,pending' 'the running step is marked failed'
    Assert-Equal $view.Rows[1].Status 'Failed' 'failed step says Failed'
    Assert-Equal $view.Summary 'Failed: Copying Images\W11.wim to the USB stick failed: device not ready.' 'one line error'
    Assert-Equal $view.Failed $true 'failed'
    Assert-Equal $view.Finished $true 'a failed build is finished'

    # Success: steps the build never reached are shown as not needed.
    Start-BuildProgress -Path $file -Title 'ISO' -Steps @(@('a', 'A'), @('b', 'B'), @('c', 'C'))
    Complete-BuildStep 'a' -State reused -Detail 'From the build of 2026-11-09'
    Start-BuildStep 'b'
    Complete-BuildStep 'b'
    Stop-BuildProgress
    $view = Get-BuildStepView -Data (Read-BuildProgress -Path $file)
    Assert-Equal (@($view.Rows | ForEach-Object Status) -join ',') 'Reused,Complete,Not needed' 'reused, done and not needed'
    Assert-Equal $view.Rows[2].Time '' 'a step not needed has no time'
    Assert-Equal ($view.Summary -like 'Done in *') $true 'summary says done'

    Assert-Equal (Read-BuildProgress -Path (Join-Path $dir 'missing.json')) $null 'missing file reads as nothing'
    Set-Content -LiteralPath (Join-Path $dir 'half.json') -Value '{"title": "x", "ste'
    Assert-Equal (Read-BuildProgress -Path (Join-Path $dir 'half.json')) $null 'half a file reads as nothing'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

# New-DeploymentMedia.ps1: every step it starts or completes is in its step list, and every listed step is reported.
$buildText = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/New-DeploymentMedia.ps1')
$stepBlock = $buildText.Substring($buildText.IndexOf('$steps = @('), $buildText.IndexOf('Start-BuildProgress -Path') - $buildText.IndexOf('$steps = @('))
$listed = @([regex]::Matches($stepBlock, "@\('(\w+)',\s*[\$']") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
$used = @([regex]::Matches($buildText, "(?:Start-BuildStep|Set-BuildStepProgress|Complete-BuildStep)\s+'(\w+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
Assert-Equal ($listed.Count -ge 12) $true "the build lists its steps ($($listed -join ', '))"
Assert-Equal (@($used | Where-Object { $_ -notin $listed }) -join ',') '' 'every reported step is in the list'
Assert-Equal (@($listed | Where-Object { $_ -notin $used }) -join ',') '' 'every listed step is reported'
Assert-Equal ($buildText -match 'trap \{\s*Stop-BuildProgress -Message') $true 'an error marks the build failed'
Assert-Equal ($buildText -match '(?m)^Stop-BuildProgress\s*$') $true 'the end marks the build done'

# The console: the build gets a progress file and a log, and the window is loaded the console's way.
$consoleText = (Get-ConsoleCode)
$progressText = Get-Content -Raw -LiteralPath (Join-Path $repo 'src/Console/BuildProgress.ps1')
Assert-Equal ($consoleText -match "Start-ConsoleJob -Name 'media-build'") $true 'the console starts the build with Start-ConsoleJob'
Assert-Equal ($progressText -match "'-ProgressFile'") $true 'Start-ConsoleJob passes -ProgressFile'
Assert-Equal ($consoleText -match 'Show-BuildProgress ') $true 'the console opens the Build progress window'
# No PowerShell window for any job (Patrick 2026-11-26: the network boot build left one open).
Assert-Equal ($progressText -match "Start-Process powershell\.exe -ArgumentList \(@\('-WindowStyle', 'Hidden'\) \+ \`$runArgs\) -WindowStyle Hidden") $true 'every console job runs hidden'
Assert-Equal ($progressText -match "else { 'Minimized' }") $false 'no console job runs minimized'
$jobCallers = @(Get-ConsoleCode) + @('src/Console/CaptureWizard.ps1', 'src/Console/ConsoleData.psm1', 'src/Console/ConsoleData/ImageUpkeep.ps1', 'src/Console/ConsoleData/DeploySettingsPage.ps1' | ForEach-Object { Get-Content -Raw -LiteralPath (Join-Path $repo $_) })
Assert-Equal (($jobCallers -join "`n") -match "'-NoExit'") $false 'no console job keeps its PowerShell open (-NoExit)'
$allSrc = @(Get-ChildItem (Join-Path $repo 'src') -Recurse -Include *.ps1, *.psm1 | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }) -join "`n"
Assert-Equal ($allSrc -match 'Start-ConsoleJob [^\n]*-Hidden') $false 'no caller passes -Hidden to Start-ConsoleJob (it has no such parameter: always hidden)'
foreach ($name in @('network-boot', 'media-build')) {
    Assert-Equal ($consoleText -match "Start-ConsoleJob -Name '$name' ") $true "$name runs as a console job (always hidden)"
}
Assert-Equal ($consoleText -match 'BtnShowProgress\.Add_Click\(\{ Invoke-Safely \{ Show-ProgressWindows') $true 'Show progress button reopens the windows'
Assert-Equal ($consoleText -match '\$window\.Add_Closing\(\{ \$script:ConsoleClosing = \$true') $true 'closing the console closes the hidden progress windows'

# Image updates and versions run hidden like the builds, but show in the image's row instead of the Progress window.
foreach ($pair in @(@('Update-OfflineImage.ps1', 'Console/UpdateImage.ps1'), @('Invoke-ImageVersion.ps1', 'Console/ImageVersions.ps1'))) {
    $script = Get-Content -Raw -LiteralPath (Join-Path $repo "src/$($pair[0])")
    $dialog = Get-Content -Raw -LiteralPath (Join-Path $repo "src/$($pair[1])")
    $stepIds = @([regex]::Matches($script, "@\('(\w+)', ") | ForEach-Object { $_.Groups[1].Value })
    $reported = @([regex]::Matches($script, "(?:Start-BuildStep|Complete-BuildStep)\s+'(\w+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    Assert-Equal ($script -match 'Start-BuildProgress -Path \$ProgressFile' -and $script -match 'Stop-BuildProgress -Message') $true "$($pair[0]) writes its progress"
    Assert-Equal (@($reported | Where-Object { $_ -notin $stepIds }) -join ',') '' "$($pair[0]): every reported step is listed"
    # Shown in the image's row on the Images tab (Patrick, 2026-11-27), read the same way (tests/RowProgress.Tests.ps1).
    Assert-Equal ($dialog -match 'Start-ConsoleJob ' -and $dialog -match 'Start-RowJob ' -and $dialog -notmatch 'Start-Process powershell') $true "$($pair[1]) runs it hidden, shown in the image's row"
}

$sta = [Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'
if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
    Write-Host 'SKIP Build progress window: WPF needs Windows' -ForegroundColor Yellow
} elseif (-not $sta) {
    Write-Host 'SKIP Build progress window: WPF needs an STA thread' -ForegroundColor Yellow
} else {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Import-Module (Join-Path $repo 'src/Console/XamlWindow.psm1') -Force
    . (Join-Path $repo 'src/Console/BuildProgress.ps1')
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-steps-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $dir | Out-Null
    $owner = New-Object Windows.Window -Property @{ Left = -10000; Top = -10000; Width = 100; Height = 100; ShowInTaskbar = $false }
    try {
        $file = Join-Path $dir 'build.json'
        Start-BuildProgress -Path $file -Title 'Creating USB stick' -Steps @(@('a', 'Mounting boot.wim'), @('b', 'Copying images and content'))
        Complete-BuildStep 'a'
        Start-BuildStep 'b'
        Set-BuildStepProgress 'b' -Percent 30 -Detail '1 GB of 3 GB'
        Start-Sleep -Milliseconds 350
        Set-BuildStepProgress 'b' -Percent 30 -Detail '1 GB of 3 GB'
        $owner.Show()
        Show-BuildProgress -Owner $owner -ProgressFile $file -Title 'Building USB stick'
        $dlg = $script:ProgressHub.Window
        Assert-Equal $dlg.Owner $null 'window: not owned by the console, so the taskbar can always bring it up'
        $dlg.Left = -10000; $dlg.Top = -10000
        $dlg.Dispatcher.Invoke([action]{}, 'Background')
        $ctx = $script:ProgressWindows[0]
        $v = $ctx.View
        $rows = @($v.Rows)
        Assert-Equal $rows.Count 2 'window: a row per step'
        Assert-Equal $rows[0].Status "$([char]0x2713) Complete" 'window: done step has a tick and Complete'
        Assert-Equal $rows[1].Percent 30 'window: running step bar at its percent'
        Assert-Equal $v.Title 'Building USB stick' 'window: title'
        Assert-Equal $v.Summary 'Copying images and content...' 'window: summary'
        Assert-Equal @($dlg.FindName('LstJobs').ItemsSource).Count 1 'window: one card'

        # A second job goes into the same window as a second card (Patrick: one window, not one per reimage).
        $file2 = Join-Path $dir 'reimage.json'
        Copy-Item -LiteralPath $file -Destination $file2   # a second job's progress file, still running
        Show-BuildProgress -Owner $owner -ProgressFile $file2 -Title 'Downloading the Dell Latitude 5531 driver pack' -Noun 'download' -RemoveWhenDoneSeconds 5
        $dlg.Dispatcher.Invoke([action]{}, 'Background')
        Assert-Equal ($script:ProgressHub.Window -eq $dlg) $true 'window: still one window for two jobs'
        Assert-Equal @($dlg.FindName('LstJobs').ItemsSource).Count 2 'window: two cards'
        Assert-Equal $script:ProgressWindows.Count 2 'window: both jobs listed for Show progress'
        Assert-Equal $dlg.FindName('TxtCount').Text '2 running' 'window: count'

        # Closing while work runs only hides it; Show progress brings it back.
        $dlg.Close()
        $dlg.Dispatcher.Invoke([action]{}, 'Background')
        Assert-Equal $dlg.IsVisible $false 'window: closing while running hides it'
        Assert-Equal $script:ProgressWindows.Count 2 'window: hidden jobs stay listed'
        Show-ProgressWindows
        Assert-Equal $dlg.IsVisible $true 'window: Show progress shows it again'
        Assert-Equal ($dlg.Left -gt -1000 -and $dlg.Top -gt -1000) $true 'window: Show progress moves it back on screen'
        $dlg.WindowState = 'Minimized'
        Show-ProgressWindows
        Assert-Equal "$($dlg.WindowState)" 'Normal' 'window: Show progress restores it when minimized'

        Complete-BuildStep 'b'
        Stop-BuildProgress
        Update-BuildProgressWindow $ctx
        Assert-Equal ($v.Summary -like 'Done in *') $true 'window: done'
        Assert-Equal "$($v.SummaryState)|$($v.Finished)" 'success|True' 'window: a finished card is green and can be removed'
        Assert-Equal $ctx.Timer.IsEnabled $false 'window: stops reading when the build is done'
        Assert-Equal "$($ctx.RemoveTimer.IsEnabled)|$($ctx.RemoveTimer.Interval.TotalSeconds)" 'True|10' 'window: a build that worked takes its card off after 10 seconds, so the window closes itself'
        Assert-Equal $dlg.FindName('TxtCount').Text '1 running, 1 finished' 'window: count after one finished'
        Remove-ProgressJob -Ctx $ctx
        Assert-Equal "$($script:ProgressWindows.Count)|$(@($dlg.FindName('LstJobs').ItemsSource).Count)" '1|1' 'window: Remove takes the finished card off'
        Remove-ProgressJob -Ctx $script:ProgressWindows[0]
        Assert-Equal $script:ProgressWindows.Count 1 'window: a running job cannot be removed'

        Copy-Item -LiteralPath $file -Destination $file2 -Force   # the second job finishes too
        $ctx2 = $script:ProgressWindows[0]
        Update-BuildProgressWindow $ctx2
        Assert-Equal "$($ctx2.RemoveTimer.IsEnabled)|$($ctx2.RemoveTimer.Interval.TotalSeconds)" 'True|5' 'window: a download that worked takes its card off after 5 seconds'
        $ctx2.RemoveTimer.Stop(); Remove-ProgressJob -Ctx $ctx2.RemoveTimer.Tag   # what the timer does
        Assert-Equal "$($script:ProgressWindows.Count)|$($null -eq $script:ProgressHub)" '0|True' 'window: the last card gone closes the window'

        # A failed download keeps its card, for its log.
        $file3 = Join-Path $dir 'download.json'
        Start-BuildProgress -Path $file3 -Title 'x' -Steps @(, @('pack1', 'HP EliteBook 840 G9'))
        Start-BuildStep 'pack1'; Complete-BuildStep 'pack1' -State failed -Detail 'hash check failed'
        Stop-BuildProgress -Message '1 of 1 packs failed.'
        Show-BuildProgress -Owner $owner -ProgressFile $file3 -Title 'Downloading the HP driver pack' -Noun 'download' -RemoveWhenDoneSeconds 5
        $ctx3 = $script:ProgressWindows[0]
        Assert-Equal "$($ctx3.View.SummaryState)|$($null -eq $ctx3.RemoveTimer)" 'error|True' 'window: a failed download stays listed'

        # A job that ended without an error but with a failed row (reimage: Office not downloaded) stays listed too.
        $file4 = Join-Path $dir 'partial.json'
        Start-BuildProgress -Path $file4 -Title 'x' -Steps @(@('office', 'Office files'), @('pc1', 'PC-01'))
        Start-BuildStep 'office'; Complete-BuildStep 'office' -State failed -Detail 'Not downloaded'
        Start-BuildStep 'pc1'; Complete-BuildStep 'pc1'
        Stop-BuildProgress
        Show-BuildProgress -Owner $owner -ProgressFile $file4 -Title 'Reimaging 1 PC(s)'
        $ctx4 = @($script:ProgressWindows | Where-Object { $_.ProgressFile -eq $file4 })[0]
        Update-BuildProgressWindow $ctx4
        Assert-Equal "$($ctx4.View.SummaryState)|$($null -eq $ctx4.RemoveTimer)" 'success|True' 'window: a finished job with a failed row keeps its card'
        Remove-ProgressJob -Ctx $ctx4
        Remove-ProgressJob -Ctx $ctx3
        Assert-Equal "$($script:ProgressWindows.Count)|$($null -eq $script:ProgressHub)" '0|True' 'window: Remove on the last card closes the window'

        # -NoWindow (driver downloads, shown in the Driver library rows): read the same way, no Progress window.
        $file5 = Join-Path $dir 'pagedl.json'
        Start-BuildProgress -Path $file5 -Title 'x' -Steps @(, @('pack1', 'Lenovo ThinkPad T14 Gen 6'))
        Start-BuildStep 'pack1'; Set-BuildStepProgress 'pack1' -Percent 40 -Detail 'Downloading 900 MB'
        Start-Sleep -Milliseconds 350   # progress writes are spaced out: the second one is written
        Set-BuildStepProgress 'pack1' -Percent 40 -Detail 'Downloading 900 MB'
        $script:updates = 0
        $ctx5 = Show-BuildProgress -Owner $owner -ProgressFile $file5 -Title 'Downloading' -Noun 'download' -RemoveWhenDoneSeconds 5 -NoWindow -OnUpdate { param($j) $script:updates++ }
        Assert-Equal "$($null -eq $script:ProgressHub)|$($script:ProgressWindows.Count)|$($script:WindowlessJobs.Contains($ctx5))" 'True|0|True' 'no window: no Progress window, the job is tracked'
        Assert-Equal "$($script:updates -ge 1)|$(@($ctx5.Rows)[0].Percent)" 'True|40' 'no window: OnUpdate runs after each read, rows have the percent'
        Complete-BuildStep 'pack1'; Stop-BuildProgress
        Update-BuildProgressWindow $ctx5
        Assert-Equal "$($ctx5.View.SummaryState)|$($ctx5.RemoveTimer.Interval.TotalSeconds)" 'success|5' 'no window: done after 5 s when it worked'
        $ctx5.RemoveTimer.Stop(); Remove-ProgressJob -Ctx $ctx5
        Assert-Equal "$($script:WindowlessJobs.Contains($ctx5))|$($null -eq $script:ProgressHub)" 'False|True' 'no window: let go, still no Progress window'
    } finally {
        $owner.Close()
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# A run over several PCs (Install agent, Reimage): one failed row, and the end message.
$pcDir = Join-Path ([IO.Path]::GetTempPath()) ("pcrun-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $pcDir | Out-Null
try {
    $pf = Join-Path $pcDir 'p.json'
    $pcs = @([pscustomobject]@{ Id = 'pc0'; Name = 'PC1'; State = 'Done' }, [pscustomobject]@{ Id = 'pc1'; Name = 'PC2'; State = 'Pending' })
    Start-BuildProgress -Path $pf -Title 'PCs' -Steps @(@('pc0', 'PC1'), @('pc1', 'PC2'))
    Stop-PcStep -Pc $pcs[1] -Message "Not reached`nsecond line" 6>$null
    $d = Read-BuildProgress -Path $pf
    Assert-Equal "$($pcs[1].State)|$($d.steps[1].state)|$($d.steps[1].detail)" 'Failed|failed|Not reached' 'a failed PC: its row shows the first line'
    $n = Complete-PcRun -Pcs $pcs -DoneState 'Done' -DoneText 'PCs checked in' -OneFailed 'one' -ManyFailed '{0} of {1} PCs failed' 6>$null
    Assert-Equal "$n|$((Read-BuildProgress -Path $pf).error)" '1|1 of 2 PCs failed' 'the end message counts the failed PCs'
    Start-BuildProgress -Path $pf -Title 'PCs' -Steps @(, @('pc0', 'PC1'))
    $n = Complete-PcRun -Pcs @($pcs[0]) -DoneState 'Done' -DoneText 'x' -OneFailed 'one' -ManyFailed 'many' 6>$null
    Assert-Equal "$n|$((Read-BuildProgress -Path $pf).error)" '0|' 'all done: no error'
    Start-BuildProgress -Path ''
} finally { Remove-Item $pcDir -Recurse -Force -ErrorAction SilentlyContinue }
Assert-Equal (Start-BuildLog -LogPath '') '' 'no log path: no transcript'

Complete-Tests 'All build step checks passed.'
