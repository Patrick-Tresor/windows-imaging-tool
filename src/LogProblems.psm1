# Reads a log and tells what went wrong in plain words, so nobody has to open the log in Notepad. Used by the
# console's What happened window (src\Console\ProblemWindow.ps1) and by WinPE's What happened button (DeployProgress.psm1).
# Knows the log formats of this tool: Write-DeployLog ("2026-12-13 10:00:00 [ERROR] ..."), Write-ScriptLog
# ("2026-12-13 10:00:00 ..." with FAILED / WARNING: in the text) and PowerShell transcripts of the console's jobs
# ("WARNING: ...", "ERROR: ...", "PS>TerminatingError(...): ..."). PowerShell 5.1 compatible, no WPF.

# Problems this tool has met before (see the project's notes), each with why it happens and what to do. The first
# rule whose Match finds the problem line (or the lines just before it) explains it. Keep Fix to one or two short
# sentences a technician can act on.
$script:KnownProblems = @(
    @{ Match = 'Microsoft Update Catalog|Catalog unreachable: (using KB|only the chosen packages)'; Generic = $true
       Title = 'The Microsoft Update Catalog lookup failed'
       Cause = 'The Windows update lookup or download could not finish.'
       Fix   = 'Check which cached or manual packages were used. Check connectivity and retry if you need the latest Windows update.' }
    @{ Match = 'No internal disk found|no (fixed|internal) disk|Resolve-TargetDisk.*(none|no disk)'
       Title = "WinPE can't see the PC's disk"
       Cause = 'WinPE has no storage driver for this PC (Intel RST/VMD on many Dell and HP laptops).'
       Fix   = 'Add the maker''s WinPE driver pack on the Media tab, rebuild or update the stick, or turn off RAID/VMD in the firmware.' }
    @{ Match = 'HTTP\s*403|\(403\)|403 Forbidden'
       Title = 'The download was refused (403)'
       Cause = 'The publisher''s server refuses scripted downloads (Dell does this for Dell Command Update).'
       Fix   = 'Download the installer by hand and put it in the app''s folder under Applications; the PC then uses that file.' }
    @{ Match = '0x80073cf2'
       Title = 'A Store app blocked sysprep'
       Cause = 'An app updated by the Microsoft Store for one user (often an optional package) is not provisioned for all users.'
       Fix   = 'Run the deploy again: the tool removes the app and retries. If it keeps failing, remove that app on the reference PC and capture again.' }
    @{ Match = 'reboot is pending|pending reboot|PendingFileRenameOperations'
       Title = 'Windows is waiting for a restart'
       Cause = 'An update or install left a restart pending, and sysprep refuses to run until it is done.'
       Fix   = 'Restart the PC once, then run it again.' }
    @{ Match = 'could not parse.*unattend|0x80070057.*ProductKey|ProductKey.*0x80070057|Shell-Setup.*ProductKey'
       Title = 'Windows setup refused the template'
       Cause = 'A value in the template is not valid, most often the Product key box (it must be empty or a 5x5 key).'
       Fix   = 'Open the template on the Templates tab, fix or empty the Product key, then update the stick.' }
    @{ Match = '\berror 53\b|network path was not found|System error 53|0x80070035'
       Title = "The network share can't be reached"
       Cause = 'The PC has no network path to the server (cable, VLAN, firewall or TCP 445 blocked).'
       Fix   = 'Check the cable and that the PC can reach the server on port 445, or deploy from a stick that holds everything.' }
    @{ Match = 'System error 86|error 86\b|\b1326\b|unknown user name or bad password|logon failure|password is incorrect'
       Title = 'The user name or password was refused'
       Cause = 'The account or password saved for the share or the domain join is wrong or expired.'
       Fix   = 'Type the account and password again on Deploy Settings or in the template, then update the stick.' }
    @{ Match = 'refused the join account|0x0000052e|domain.*(not be contacted|could not be contacted)|\b1355\b'
       Title = "The PC can't join the domain"
       Cause = 'The join account was refused, or no domain controller answered.'
       Fix   = 'Check the join account and its password in the template, and that the PC is on the domain network.' }
    @{ Match = 'not enough space|disk is full|0x80070070|There is not enough space'
       Title = 'A disk ran out of space'
       Cause = 'The target disk, the stick or the temporary folder is full.'
       Fix   = 'Free some space (or use a bigger stick), then run it again.' }
    @{ Match = 'Access (is|to the path .* is) denied|UnauthorizedAccess|0x80070005'
       Title = 'Access was denied'
       Cause = 'The account running this has no right to that file, folder or share, or another program holds it.'
       Fix   = 'Run the console as administrator, check the folder or share permissions, and close anything using the file.' }
    @{ Match = 'being used by another process|0x80070020'
       Title = 'A file is in use'
       Cause = 'Another program (Explorer, an antivirus scan or another build) has the file open.'
       Fix   = 'Close the other window or build, wait a minute, then run it again.' }
    @{ Match = 'volume.*externally altered|0x80070466'
       Title = 'The stick changed while it was being written'
       Cause = 'Two builds wrote to the same stick, or the stick was unplugged or reformatted during the copy.'
       Fix   = 'Run one build at a time and leave the stick plugged in, then build it again.' }
    @{ Match = 'contains malicious content|blocked by your antivirus|ScriptContainedMaliciousContent|Operation did not complete successfully because the file contains a virus'
       Title = 'The antivirus blocked a script'
       Cause = 'Windows Defender (or another antivirus) stopped one of the tool''s scripts.'
       Fix   = 'Allow the tool''s folder in the antivirus, then run it again.' }
    @{ Match = 'WinRM|WS-Management|PSRemoting|TrustedHosts'
       Title = "The console can't talk to that PC"
       Cause = 'PowerShell remoting (WinRM) is off on that PC, or this console PC is not trusted by it.'
       Fix   = 'Install the agent on it again, or turn on remoting there (Enable-PSRemoting -Force).' }
    @{ Match = 'Wi-?Fi only|no wired|needs a network cable'
       Title = 'The PC is on Wi-Fi only'
       Cause = 'WinPE has no Wi-Fi, so a network reimage needs a cable or a dock.'
       Fix   = 'Plug in a network cable or a dock, then start it again.' }
    @{ Match = 'copype (failed|is not recognized|was not found)|(ADK|Assessment and Deployment Kit)\b[^.]*(not installed|missing|incomplete)|(Windows ?PE|WinPE) add-on[^.]*(not installed|missing|too old)|Check the Windows ADK|Missing or incomplete boot file'
       Title = 'The Windows ADK is missing or incomplete'
       Cause = 'Building WinPE needs the Windows ADK and its WinPE add-on on this PC.'
       Fix   = 'Install the Windows ADK and the WinPE add-on (same version), then build again.' }
    @{ Match = '0x800f081f|source files could not be found'
       Title = 'Windows could not find the files it needed'
       Cause = 'The update or feature needs files that are not in the image or the given source.'
       Fix   = 'Use an update package that matches the image''s Windows version, or update from a newer image.' }
    @{ Match = '0x800f0922|0x800f0988|0x800f0823'
       Title = 'An update could not be added'
       Cause = 'The package does not fit this image (wrong version or a newer update is already in).'
       Fix   = 'Check that the update is for this Windows version and build, or skip it.' }
    @{ Match = 'dism\.exe exited with code (53|59|64|67|121|1231|1236|2250)\b|network to the share dropped'
       Title = 'The network to the share dropped'
       Cause = 'The PC lost the share while DISM was copying the image from it (DISM 53: network path not found).'
       Fix   = 'Use a gigabit network adapter and cable that stay connected (USB adapters can drop), then run it again.' }
    @{ Match = 'Dism.*(error|exit(ed)?( with)? code)\s*:?\s*(2|5|50|87|112|1392|1726)\b|dism\.exe exited with code'
       Title = 'DISM stopped with an error'
       Cause = 'DISM could not finish this step; the lines above it in the log say what it was doing.'
       Fix   = 'Check that the image file is not damaged and the disk has room, then run it again.' }
    @{ Match = 'catalog.*(unreachable|could not|failed)|Could not download the catalog|catalog cab'
       Title = "The maker's driver catalog could not be read"
       Cause = 'The download of the Dell, HP or Lenovo catalog failed or its file was empty.'
       Fix   = 'Check the internet connection on this PC and try again; already downloaded packs still work.' }
    @{ Match = 'OfficeSetup\.exe|Office Deployment Tool|setup\.exe /configure'
       Title = 'Microsoft 365 Apps did not install'
       Cause = 'Office needs the Office Deployment Tool (setup.exe /configure with a configuration file), not OfficeSetup.exe.'
       Fix   = 'Install it with the Office Deployment Tool: setup.exe /configure with a configuration file.' }
    @{ Match = '(requires|needs|missing|install)[^.]{0,30}\.NET (8|Desktop Runtime) first|\.NET (8|Desktop Runtime)[^.]{0,30}(is required|is missing|is not installed)|exit (code )?4\b.*Command Update|Command Update.*exit(ed)?( with)?( code)? 4\b'
       Title = 'An app needs the .NET 8 Desktop Runtime'
       Cause = 'The app (for example Dell Command Update) needs .NET 8 installed first.'
       Fix   = 'Add the .NET 8 Desktop Runtime app to the template, before this app.' }
    @{ Match = 'drive .* does not exist|Cannot find drive'
       Title = 'A drive letter was not there'
       Cause = 'The stick, share or Windows partition was not at the letter the tool expected.'
       Fix   = 'Check the stick or share is connected, then run it again. Send this window''s text if it keeps happening.' }
    @{ Match = '(Answer file|Template) .* not found|No (answer file|template)'
       Title = 'The template is missing'
       Cause = 'The template named for this deploy is not on the stick or the share.'
       Fix   = 'Update the stick (or the share) so it has the template, then deploy again.' }
    @{ Match = 'driver pack .*(not found|missing)|no driver pack|Unknown model'
       Title = 'No driver pack for this model'
       Cause = 'The Driver Library has no pack that matches this PC''s model.'
       Fix   = 'Find the model on the Driver Library tab (Find a model online), download its pack, then update the stick.' }
    @{ Match = 'BitLocker (NOT enabled|FAILED|protection is still off)'
       Title = 'BitLocker was not turned on'
       Cause = 'BitLocker needs a working TPM and, when required, a place to back up the recovery key.'
       Fix   = 'Check the TPM is on in the firmware and that the recovery key folder or Active Directory backup works.' }
    @{ Match = 'timed? ?out|did not answer|no response'; Generic = $true
       Title = 'Something did not answer in time'
       Cause = 'A server, a download or a program took too long.'
       Fix   = 'Check the network and try again.' }
    @{ Match = 'exit(ed)? (with )?code -?[1-9]\d*|exit -?[1-9]\d*|\bFAILED\b'; Generic = $true
       Title = 'A program reported a failure'
       Cause = 'A program run by the tool ended with an error code.'
       Fix   = 'The log lines below show which program. Run it by hand on the PC to see its own message.' }
)

# A line of a PowerShell transcript's header block (Start-Transcript writes these before the script's output).
$script:TranscriptHeaderLine = '^(Start time|End time|Username|RunAs User|Configuration Name|Machine|Host Application|Process ID|PSVersion|PSEdition|GitCommitId|OS|Platform|PSCompatibleVersions|PSRemotingProtocolVersion|SerializationVersion|WSManStackVersion|BuildVersion|CLRVersion):\s'

function Get-LogLineTime {
    # The time at the start of a "2026-12-13 10:00:00 ..." line, or $null.
    param([string]$Line)
    if ($Line -match '^(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})') {
        $t = [datetime]::MinValue
        if ([datetime]::TryParse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$t)) { return $t }
    }
    $null
}

function Get-LogLineKind {
    <#
    .SYNOPSIS
        Is one log line a problem? Returns @{ Severity = 'Error'|'Warning'; Text = the message alone } or $null.
    .DESCRIPTION
        Indented lines are a tool's own output (DISM, robocopy...) and never a problem by themselves: they show up
        as the lines around the problem instead. Transcript headers and the commands the tool ran ("> dism ...")
        are skipped too.
    #>
    param([string]$Line)
    if (-not $Line -or $Line -match '^\s') { return $null }
    $text = $Line.Trim()
    $text = $text -replace '^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(\.\d+)?\s*', ''
    if ($text -match '^>\s' -or $text -match '^\*{5,}' -or $text -match '^(Windows )?PowerShell transcript') { return $null }
    # PowerShell's own notice when a module has a function name with an unusual verb: noise, never the problem.
    if ($text -match 'unapproved verbs|names of some imported commands') { return $null }
    $sev = $null; $leveled = $false
    if ($text -match '^\[ERROR\]\s*(.*)$') { $sev = 'Error'; $text = $Matches[1]; $leveled = $true }
    elseif ($text -match '^\[WARN(ING)?\]\s*(.*)$') { $sev = 'Warning'; $text = $Matches[2]; $leveled = $true }
    elseif ($text -match '^\[INFO\]\s*(.*)$') { $text = $Matches[1]; $leveled = $true }
    # Sysprep at deploy writes "[LEVEL] [Stage] message": the stage tag goes too.
    $text = $text -replace '^\[[A-Za-z]+\]\s*', ''
    # A line with its own level is taken at its word; plain lines (first boot, transcripts) are read for words.
    if (-not $sev -and -not $leveled) {
        if ($text -match '^PS>TerminatingError\([^)]*\):\s*"?(.*?)"?$') { $sev = 'Error'; $text = $Matches[1] }
        elseif ($text -cmatch '^(ERROR|Error|FAILED|Failed):\s*(.+)$') { $sev = 'Error'; $text = $Matches[2] }
        elseif ($text -cmatch '^(WARNING|Warning):\s*(.+)$') { $sev = 'Warning'; $text = $Matches[2] }
        elseif ($text -cmatch '\bFAILED\b|\b[Ff]ailed: |[Ee]xception\b') { $sev = 'Error' }
        elseif ($text -cmatch '^Could not |\b[Cc]ould not\b|\bNOT (enabled|installed|joined|reimaged)\b|^Not reimaged') { $sev = 'Warning' }
    }
    if (-not $sev -or -not $text.Trim()) { return $null }
    # A step that says it tried and is trying again is not the problem yet: the last attempt is.
    if ($text -match 'attempt \d+ failed|will retry|retrying|retries in') { $sev = 'Warning' }
    @{ Severity = $sev; Text = $text.Trim() }
}

function Find-KnownProblem {
    # The KnownProblems rule that explains -Text, or $null. -Context: the failed program's output just before the problem, read
    # only when the message itself matches nothing, and then only for the specific rules (a "timed out" three lines
    # up says nothing about this problem).
    param([string]$Text, [string[]]$Context = @())
    foreach ($rule in $script:KnownProblems) { if ($Text -match $rule.Match) { return $rule } }
    $around = @($Context) -join "`n"
    if ($around) { foreach ($rule in $script:KnownProblems) { if (-not $rule.Generic -and $around -match $rule.Match) { return $rule } } }
    $null
}

function Read-LogLines {
    # The log's lines (shared read, so a log still being written can be read); empty when it can't be read.
    param([string]$Path)
    if (-not $Path) { return @() }
    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $fs = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        try {
            $reader = New-Object IO.StreamReader($fs, $true)
            $text = $reader.ReadToEnd()
        } finally { $fs.Dispose() }
        $lines = @($text -split "`r?`n")
        # A Dashboard status file (Status\<id>.log): summary lines and the record come before '--- log ---'.
        $start = [Array]::IndexOf(@($lines | Select-Object -First 40), '--- log ---')
        if ($start -ge 0) { $lines = @($lines | Select-Object -Skip ($start + 1)) }
        return $lines
    } catch { return @() }
}

function Get-LogProblems {
    <#
    .SYNOPSIS
        What a log says went wrong: a verdict, a one-line headline and one item per different problem.
    .DESCRIPTION
        -Path or -Lines gives the log. -Failed / -FailedStep / -ErrorMessage come from the job itself (the Progress
        window knows it failed and where, even when the log says little). Returns:
          Verdict   Failed | Running | Warnings | Ok | NoLog
          Headline  one plain sentence
          Problems  items: Severity, Title, Message, Cause, Fix, Time, Count, Lines (the log lines around it)
          LastLines the end of the log (shown when nothing in it looks like a problem)
          Started, Ended  first and last time stamp found
        The same message seen again (a retry loop) is one item with a Count. Errors come first, then warnings, each
        in the order they happened; at most -MaxProblems items.
    #>
    param([string]$Path, [string[]]$Lines, [switch]$Failed, [string]$FailedStep, [string]$ErrorMessage,
        [string]$Noun = 'job', [int]$MaxProblems = 12, [int]$ContextLines = 6,
        # The job still runs: no "went fine" before it ended (an update at 96% said it went fine).
        [switch]$Running)
    if (-not $PSBoundParameters.ContainsKey('Lines')) { $Lines = Read-LogLines -Path $Path }
    $all = @($Lines | ForEach-Object { "$_" })
    while ($all.Count -and -not $all[-1].Trim()) { $all = @($all | Select-Object -First ($all.Count - 1)) }
    $items = New-Object Collections.ArrayList
    $byKey = @{}
    $started = $null; $ended = $null
    for ($i = 0; $i -lt $all.Count; $i++) {
        $line = $all[$i]
        $t = Get-LogLineTime $line
        if ($t) { if (-not $started) { $started = $t }; $ended = $t }
        $k = Get-LogLineKind $line
        if (-not $k) { continue }
        # Numbers and paths change between retries of the same thing; the rest of the message is its key.
        $key = $k.Severity + '|' + (($k.Text -replace '\d+', '#') -replace '\s+', ' ').ToLowerInvariant()
        if ($byKey.ContainsKey($key)) {
            $it = $byKey[$key]; $it.Count++; $it.Time = $t
            continue
        }
        $from = [math]::Max(0, $i - $ContextLines)
        # Not the transcript header ("PSRemotingProtocolVersion: 2.3", "WSManStackVersion: 3.0"...): it names
        # WinRM in every transcript and made the console say remoting was off when it had nothing to do with it.
        $around = @($all[$from..$i] | Where-Object { $_.Trim() -and $_ -notmatch $script:TranscriptHeaderLine })
        # A rule is taken from the lines around only when they are the output of the program that failed (the
        # indented block right above the problem line), never from the tool's own step lines: "Checking WinRM..."
        # or "Running copype" above an unrelated error must not explain it.
        $toolOutput = New-Object Collections.ArrayList
        for ($j = $i - 1; $j -ge $from -and $all[$j] -match '^\s+\S'; $j--) { [void]$toolOutput.Insert(0, $all[$j]) }
        $rule = Find-KnownProblem -Text $k.Text -Context @($toolOutput)
        $it = [pscustomobject]@{
            Severity = $k.Severity
            Title    = $(if ($rule) { $rule.Title } else { Get-ProblemTitle -Text $k.Text })
            Message  = $k.Text
            Cause    = $(if ($rule) { $rule.Cause } else { '' })
            Fix      = $(if ($rule) { $rule.Fix } else { '' })
            Time     = $t
            Count    = 1
            Lines    = $around
            Index    = $i
        }
        $byKey[$key] = $it
        [void]$items.Add($it)
    }
    # A warning about a step that later worked again (a retry) is still listed, but an error is what matters most.
    $errors = @($items | Where-Object Severity -eq 'Error')
    $warnings = @($items | Where-Object Severity -eq 'Warning')

    # The job's own error (from its progress file) is the main problem when the log has nothing like it.
    if ($ErrorMessage -and -not @($errors | Where-Object { $_.Message -like "*$($ErrorMessage.Trim())*" -or $ErrorMessage -like "*$($_.Message)*" })) {
        $rule = Find-KnownProblem -Text $ErrorMessage
        $errors = @([pscustomobject]@{
            Severity = 'Error'; Title = $(if ($rule) { $rule.Title } else { Get-ProblemTitle -Text $ErrorMessage })
            Message = $ErrorMessage.Trim(); Cause = $(if ($rule) { $rule.Cause } else { '' }); Fix = $(if ($rule) { $rule.Fix } else { '' })
            Time = $ended; Count = 1; Lines = @($all | Select-Object -Last $ContextLines); Index = $all.Count
        }) + $errors
    }
    $failedRun = $Failed -or [bool]$ErrorMessage -or [bool]$FailedStep
    # The last error is usually the one that stopped the run: it goes first, then the others as they happened.
    if ($errors.Count -gt 1 -and $failedRun) {
        $last = $errors[-1]
        $errors = @($last) + @($errors | Select-Object -First ($errors.Count - 1))
    }
    $problems = @(@($errors) + @($warnings) | Select-Object -First $MaxProblems)
    # Not DISM's progress bar redraws ("[=====  96.3%  ]"): the lines that say what it did.
    $tail = @($all | Where-Object { $_.Trim() -and $_ -notmatch '^\s*\[[=\s]*\d{1,3}(?:[.,]\d+)?\s?%[=\s]*\]\s*$' } | Select-Object -Last 15)

    $verdict = if (-not $all.Count -and -not $failedRun) { 'NoLog' }
               elseif ($failedRun -or $errors.Count) { 'Failed' }
               elseif ($Running) { 'Running' }
               elseif ($warnings.Count) { 'Warnings' }
               else { 'Ok' }
    $headline = switch ($verdict) {
        'NoLog'    { "There is no log for this $Noun yet." }
        'Failed'   {
            $where = if ($FailedStep) { " while: $FailedStep" } else { '' }
            if ($errors.Count) { "The $Noun failed$where. $($errors[0].Title)." }
            else { "The $Noun stopped before the end$where. The log does not say why; its last lines are below." }
        }
        'Running'  { "The $Noun is still running$(if ($warnings.Count) { " ($($warnings.Count) warning$(if ($warnings.Count -ne 1) { 's' }) so far)" } else { ': no problems so far' })." }
        'Warnings' { "The $Noun finished with $($warnings.Count) warning$(if ($warnings.Count -ne 1) { 's' })." }
        default    { "No problems found: the $Noun went fine." }
    }
    [pscustomobject]@{
        Path      = $Path
        Verdict   = $verdict
        Headline  = ($headline -replace '\.\.$', '.')
        Problems  = $problems
        Errors    = $errors.Count
        Warnings  = $warnings.Count
        LastLines = $tail
        Started   = $started
        Ended     = $ended
    }
}

function Get-ProblemTitle {
    # A short title from a message nobody has a rule for: its first sentence, cut at 80 letters.
    param([string]$Text)
    $t = ("$Text" -split '(?<=[.!?])\s+|:\s+|\r?\n')[0].Trim().TrimEnd('.')
    if (-not $t) { $t = "$Text".Trim() }
    if ($t.Length -gt 80) { $t = $t.Substring(0, 77).TrimEnd() + '...' }
    if ($t) { $t.Substring(0, 1).ToUpperInvariant() + $t.Substring(1) } else { 'Something went wrong' }
}

function Format-LogProblemsText {
    # The report as plain text, for Copy (to send to someone) and for WinPE's simple window.
    param([Parameter(Mandatory)]$Report, [string]$Title)
    $nl = [Environment]::NewLine
    $out = New-Object Collections.ArrayList
    if ($Title) { [void]$out.Add($Title) }
    [void]$out.Add($Report.Headline)
    if ($Report.Path) { [void]$out.Add("Log: $($Report.Path)") }
    $n = 0
    foreach ($p in $Report.Problems) {
        $n++
        [void]$out.Add('')
        $times = if ($p.Count -gt 1) { " (seen $($p.Count) times)" } else { '' }
        [void]$out.Add("$n. $(if ($p.Severity -eq 'Error') { 'Problem' } else { 'Warning' }): $($p.Title)$times")
        if ($p.Message -ne $p.Title) { [void]$out.Add("   The log says: $($p.Message)") }
        if ($p.Cause) { [void]$out.Add("   Why: $($p.Cause)") }
        if ($p.Fix) { [void]$out.Add("   What to do: $($p.Fix)") }
    }
    if (-not $Report.Problems.Count -and $Report.LastLines.Count -and $Report.Verdict -ne 'Ok') {
        [void]$out.Add('')
        [void]$out.Add('Last lines of the log:')
        foreach ($l in $Report.LastLines) { [void]$out.Add("   $l") }
    }
    $out -join $nl
}

Export-ModuleMember -Function Get-LogProblems, Get-LogLineKind, Find-KnownProblem, Format-LogProblemsText, Read-LogLines, Get-ProblemTitle
