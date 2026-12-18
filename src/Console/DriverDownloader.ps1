# Driver pack downloads. Dot-sourced by ImagingConsole.ps1, which provides ConvertTo-Arg and imports
# DriverPacks.psm1. The downloads run hidden through Get-DriverPacks.ps1 so the console stays usable. Their progress
# shows in the Driver library itself: the model's row appears at once and its Status says it is downloading
# (show the download in the driver library instead of opening another window).

# A driver library row. C# so the grid redraws a row's Status and bar when a download moves on, and still a plain
# type the editable grid can add rows of and bind two-way.
Import-Module (Join-Path $PSScriptRoot 'CompiledType.psm1')   # Add-CompiledType: compiled once, not at every start
if (-not ('ImagingTool.DriverRow' -as [type])) {
    Add-CompiledType -TypeDefinition @'
using System.ComponentModel;
namespace ImagingTool {
    public class DriverRow : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        void Changed(string p) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(p)); }
        string maker, model, sku, machineType, modelPattern, path, status, statusTip;
        double percent; bool busy, indeterminate, failed;
        public string Maker { get { return maker; } set { if (maker != value) { maker = value; Changed("Maker"); } } }
        public string Model { get { return model; } set { if (model != value) { model = value; Changed("Model"); } } }
        public string Sku { get { return sku; } set { if (sku != value) { sku = value; Changed("Sku"); } } }
        public string MachineType { get { return machineType; } set { if (machineType != value) { machineType = value; Changed("MachineType"); } } }
        public string ModelPattern { get { return modelPattern; } set { if (modelPattern != value) { modelPattern = value; Changed("ModelPattern"); } } }
        public string Path { get { return path; } set { if (path != value) { path = value; Changed("Path"); } } }
        public string Status { get { return status; } set { if (status != value) { status = value; Changed("Status"); } } }
        public string StatusTip { get { return statusTip; } set { if (statusTip != value) { statusTip = value; Changed("StatusTip"); } } }
        public double Percent { get { return percent; } set { if (percent != value) { percent = value; Changed("Percent"); } } }
        public bool Busy { get { return busy; } set { if (busy != value) { busy = value; Changed("Busy"); } } }
        public bool Indeterminate { get { return indeterminate; } set { if (indeterminate != value) { indeterminate = value; Changed("Indeterminate"); } } }
        public bool Failed { get { return failed; } set { if (failed != value) { failed = value; Changed("Failed"); } } }
        // Download bookkeeping, not shown: the row only exists for a download (not in the catalog yet), the job and
        // pack it shows, and the Status the library gave it before the download.
        public bool IsDownloadEntry { get; set; }
        public object DownloadJob { get; set; }
        public int DownloadIndex { get; set; }
        public string LibraryStatus { get; set; }
        // A model PCs were deployed with (or check in with) that has no driver pack in the library (Get-UnknownModels):
        // shown as a "Not in library" row until its pack is downloaded or it is marked No pack needed.
        public object UnknownModel { get; set; }
    }
}
'@
}

function Start-DriverPackDownload {
    # Hands the packs to Get-DriverPacks.ps1 through a job file. It runs hidden, in its own process so the console
    # stays usable, and each pack's row in the Driver library shows it: download percent, time left, then checking,
    # extracting and adding it to the library (no PowerShell window with the BITS bar).
    # When it ends the driver library refreshes by itself. Used by Add a pack..., the Update bar and the Not in library rows.
    param(
        [Parameter(Mandatory)][object[]]$Packs,
        [Parameter(Mandatory)][string]$ContentRoot,
        [Parameter(Mandatory)][string]$SrcDir,
        [Parameter(Mandatory)]$Owner
    )
    $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $job = Join-Path ([IO.Path]::GetTempPath()) "driverpacks-$stamp-$tag.json"
    Save-JsonFile -Path $job -InputObject @($Packs) -Depth 4
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (ConvertTo-Arg (Join-Path $SrcDir 'Get-DriverPacks.ps1')),
        '-ContentRoot', (ConvertTo-Arg $ContentRoot), '-JobFile', (ConvertTo-Arg $job))
    $run = Start-ConsoleJob -Name 'driverpacks' -ArgumentList $runArgs
    $title = if (@($Packs).Count -eq 1) { "$(Format-DriverPackName @($Packs)[0]) driver pack" } else { "$(@($Packs).Count) driver packs" }
    # No Progress window: each pack shows in its library row (Update-DriverDownloadRows). A download that worked
    # leaves after 5 seconds, its row then shows its drivers; a failed one stays with its reason until Remove row.
    $ctx = Show-BuildProgress -Owner $Owner -ProgressFile $run.ProgressFile -LogPath $run.LogPath -Process $run.Process -Title "Downloading the $title" `
        -Noun 'download' -RemoveWhenDoneSeconds 5 -NoWindow -OnFinished { try { Update-Drivers } catch { Write-ConsoleNote $_ } } `
        -OnUpdate { param($job) Update-DriverDownloadRows }
    $ctx.Packs = @($Packs)
    # The shared right-click menu (Add-RowJobMenu): What happened, Clear the message; one key per pack.
    $ctx.RowTarget = @{ Grid = 'drivers'; Keys = @(0..(@($Packs).Count - 1)) }
    $ctx.Dismissed = @{}
    Update-DriverDownloadRows
    $ctx
}

function Get-DriverDownloadStatus {
    # What a pack's library row says while it downloads, from its step row in the job (Get-BuildStepView: State,
    # Percent, Status '40%, under 1 min left', Detail 'Downloading 812 MB', Indeterminate) and the job's view
    # (SummaryState, Summary, Finished). $null once the pack is in the library: the row then shows its drivers.
    # Read like every other row (Get-JobRowStatus, RowProgress.ps1); only the words are the download's own.
    param($Step, $Job)
    $state = if ($Step) { "$($Step.State)" } else { '' }
    if ($state -in 'done', 'reused') { return $null }
    $st = Get-JobRowStatus -Steps @($Step) -Job $Job -FailedWord 'Download failed' -UseDetail
    $failed = { param($t) [pscustomobject]@{ Text = $t; Percent = 0; Busy = $false; Indeterminate = $false; Failed = $true } }
    # Not in the library and the job is over: it failed (the worker ended without saying why for this pack).
    if (-not $st) { return (& $failed 'Download failed') }
    if ($st.Failed) {
        if ($state -ne 'failed') { return (& $failed 'Download failed: it stopped before the end') }
        if (-not "$($Step.Detail)".Trim()) { $st.Text = 'Download failed' }
        return $st
    }
    $detail = "$($Step.Detail)"
    if ($state -eq 'pending') { $st.Text = 'Waiting to download'; $st.Indeterminate = $false }
    elseif ($state -ne 'running' -or $detail -in '', 'Starting') { $st.Text = 'Starting the download' }
    elseif ($detail -like 'Downloading*') { $st.Text = if (-not $st.Indeterminate -and "$($Step.Status)") { "Downloading $($Step.Status)" } else { 'Downloading' } }
    else { $st.Text = $detail -replace '\s*\(.*\)$', '' }
    $st
}

function Test-DriverRowForPack {
    # True when a library row is the pack's model: same maker and the same model, or a SKU / machine type they share.
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)]$Pack)
    if ("$($Row.Maker)" -ne "$($Pack.Maker)") { return $false }
    if ($Row.Model -and "$($Row.Model)" -eq "$($Pack.Model)") { return $true }
    $split = { param($v) @("$v" -split '\s*[,;]\s*' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $ids = @(@($Pack.Skus) + @($Pack.MachineTypes) | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    [bool](@(@(& $split $Row.Sku) + @(& $split $Row.MachineType) | Where-Object { $_ -in $ids }).Count)
}

function Update-DriverDownloadRows {
    # Puts every download on its row of the Driver library ($script:drivers): the model's row when it is there
    # already (a re-download), else a new row on top. Rows whose download ended get their library Status back, and
    # rows that only existed for a download go.
    $rows = $script:drivers
    if ($null -eq $rows) { return }
    $shown = New-Object Collections.ArrayList
    foreach ($job in @($script:WindowlessJobs | Where-Object { $_.Packs })) {
        $packs = @($job.Packs)
        for ($i = 0; $i -lt $packs.Count; $i++) {
            if ($job.Dismissed -and $job.Dismissed.ContainsKey($i)) { continue }
            $step = if ($i -lt $job.Rows.Count) { $job.Rows[$i] } else { $null }
            $st = Get-DriverDownloadStatus -Step $step -Job $job.View
            if (-not $st) { continue }
            $p = $packs[$i]
            $row = @($rows | Where-Object { $_.DownloadJob -eq $job -and $_.DownloadIndex -eq $i })[0]
            if (-not $row) { $row = @($rows | Where-Object { -not $_.DownloadJob -and (Test-DriverRowForPack -Row $_ -Pack $p) })[0] }
            if (-not $row) {
                $row = New-Object ImagingTool.DriverRow
                $row.Maker = $p.Maker; $row.Model = $p.Model; $row.IsDownloadEntry = $true
                $row.Sku = @($p.Skus | Where-Object { $_ }) -join ', '
                $row.MachineType = @($p.MachineTypes | Where-Object { $_ }) -join ', '
                $rows.Insert(0, $row)
            }
            if (-not $row.DownloadJob) { $row.LibraryStatus = $row.Status }
            $row.DownloadJob = $job; $row.DownloadIndex = $i
            $row.Status = $st.Text; $row.Percent = $st.Percent; $row.Busy = $st.Busy; $row.Indeterminate = $st.Indeterminate; $row.Failed = $st.Failed
            $row.StatusTip = if ($st.Failed) { "$($st.Text)`nRight-click the row: What happened, Clear the message." } else { "$(Format-DriverPackName $p): $($st.Text)" }
            [void]$shown.Add($row)
        }
    }
    foreach ($row in @($rows | Where-Object { $_.DownloadJob -and -not $shown.Contains($_) })) {
        if ($row.IsDownloadEntry) { [void]$rows.Remove($row); continue }
        Clear-DriverRowDownload $row
    }
    # The Status column shows once a row has a status (a download starting), and hides when none has.
    if ($script:ui -and (Get-Command Update-EmptyColumns -ErrorAction SilentlyContinue)) { Update-EmptyColumns $script:ui.GridDrivers }
}

function Clear-DriverRowDownload {
    # A library row back to its own Status, without its download.
    param([Parameter(Mandatory)]$Row)
    $Row.Status = $Row.LibraryStatus; $Row.StatusTip = $null
    $Row.Busy = $false; $Row.Indeterminate = $false; $Row.Failed = $false; $Row.Percent = 0
    $Row.DownloadJob = $null; $Row.LibraryStatus = $null
}
