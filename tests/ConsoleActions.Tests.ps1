# Plain-PowerShell tests for the console's Apps and Tasks actions (Tabs/AppsAndTasks.ps1) and the Computers tab's
# reimage and agent actions (Tabs/ComputersActions.ps1). Their functions are loaded without WPF: every window,
# job and share call is a stand-in. Run: pwsh -File tests/ConsoleActions.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }

function Import-TabFunctions([string]$File) {
    # The tab's functions and its $script: tables, without the lines that wire up WPF controls.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo $File), [ref]$null, [ref]$null)
    foreach ($s in $ast.EndBlock.Statements) {
        $keep = $s -is [Management.Automation.Language.FunctionDefinitionAst] -or
            ($s -is [Management.Automation.Language.AssignmentStatementAst] -and $s.Left.Extent.Text -like '$script:*')
        if ($keep) { . ([scriptblock]::Create($s.Extent.Text)) }
    }
}
$script:calls = [Collections.Generic.List[string]]::new()
$script:errors = [Collections.Generic.List[string]]::new()
function Show-Error([string]$Message) { $script:errors.Add($Message) }
function Invoke-Safely([scriptblock]$Block) { & $Block }
function Reset-Calls { $script:calls.Clear(); $script:errors.Clear() }

# --- Apps and Tasks ---------------------------------------------------------------------------------------------------
. Import-TabFunctions 'src/Console/Tabs/AppsAndTasks.ps1'
$script:root = 'C:\Content'
$window = $null
$script:confirm = $false
function Confirm-Action([string]$Message) { $script:calls.Add("confirm:$Message"); $script:confirm }
function Remove-LibraryItem { param($Kind, $ContentRoot, $Name) $script:calls.Add("remove:$Kind|$Name") }
function Update-Library { $script:calls.Add('refresh') }
function Update-Answers { $script:calls.Add('answers') }
$script:saved = $null
function Show-TaskEditor { param($Owner, $ContentRoot, $Name) $script:calls.Add("task:$Name"); $script:saved }
function Show-AppPackEditor { param($Owner, $ContentRoot, $Name) $script:calls.Add("app:$Name"); $script:saved }

Reset-Calls
Remove-LibraryRow ([pscustomobject]@{ Kind = 'Task'; Name = 'Wallpaper' })
Assert-Equal ($script:calls -join ',') 'confirm:Delete Tasks\Wallpaper and its script files?' 'delete: asks first, naming the folder and what goes with it'
Reset-Calls
$script:confirm = $true
Remove-LibraryRow ([pscustomobject]@{ Kind = 'Application'; Name = '7-Zip' })
Assert-Equal ($script:calls -join ',') 'confirm:Delete Applications\7-Zip and its installer files?,remove:Application|7-Zip,refresh' 'delete: removes the item, then refreshes the list'
Reset-Calls
Remove-LibraryRow $null
Assert-Equal $script:calls.Count 0 'delete: no row selected, nothing happens'

Reset-Calls
Edit-LibraryItem -Kind Task -Name 'Wallpaper'
Assert-Equal ($script:calls -join ',') 'task:Wallpaper' 'edit: a task opens the task editor; closed without saving, nothing is refreshed'
Reset-Calls
$script:saved = $true
Edit-LibraryRow ([pscustomobject]@{ Kind = 'Application'; Name = 'Zoom' })
Assert-Equal ($script:calls -join ',') 'app:Zoom,refresh,answers' 'edit: an application opens the app builder; saved, the list and templates refresh'

# --- Computers: reimage and agent ------------------------------------------------------------------------------------
. Import-TabFunctions 'src/Console/Tabs/ComputersActions.ps1'
$srcDir = Join-Path $repo 'src'
function ConvertTo-Arg([string]$Value) { $Value }
function Get-DashboardFolder { '\\SRV\Deploy\Status' }
function Get-ConfiguredShare { '\\SRV\Deploy' }
function Get-NetworkBootImage { param($ContentRoot) [pscustomobject]@{ Path = '\\SRV\Deploy\Boot\boot.wim' } }
function Format-ReimageStartTime($When) { "$When" }
function Show-ComputerRows { }
$script:jobArgs = $null
function Start-ConsoleJob { param($Name, $ArgumentList) $script:calls.Add("job:$Name"); $script:jobArgs = $ArgumentList; [pscustomobject]@{ Name = $Name } }
function Start-RowJob { param($Job, $Title, $Grid, $Column, $Keys, $Noun, $Owner, $OnFinished) $script:calls.Add("row:$($Keys -join '+')") }
$script:rebuildWhy = $null
function Get-NetworkBootRebuild { $script:rebuildWhy }
$script:online = @()
function Get-ConsoleAgentCheckIns { @($script:online | ForEach-Object { [pscustomobject]@{ ComputerName = $_ } }) }
function Find-AgentCheckIn { param($CheckIns, $ComputerName) $c = @($CheckIns | Where-Object ComputerName -eq $ComputerName); if ($c) { [pscustomobject]@{ Online = $true; serial = "SER-$ComputerName"; uuid = "ID-$ComputerName" } } }
function Save-JsonFile { param($Path, $InputObject) $script:targets = @($InputObject) }

$pcs = @([pscustomobject]@{ Name = 'PC1'; Address = 'PC1'; JoinOU = 'OU=A' }, [pscustomobject]@{ Name = 'PC2'; Address = 'PC2'; JoinOU = 'OU=B' })
foreach ($pc in $pcs) { $pc | Add-Member Serial "SER-$($pc.Name)"; $pc | Add-Member Uuid "ID-$($pc.Name)" }
$pending = { [pscustomobject]@{ Root = $script:root; Status = Get-DashboardFolder; SourceStamp = 'TEST'; Rows = $pcs; Answer = 'Lab'; Share = '\\SRV\Deploy'; WaitingAgent = $false; StartAt = $null } }

Reset-Calls
$script:pendingReimage = & $pending
$script:bootBuilding = $true
Start-PendingReimage
Assert-Equal "$($script:calls.Count)|$($null -ne $script:pendingReimage)" '0|True' 'reimage: waits while the network boot image builds'
$script:bootBuilding = $false
$script:pendingReimage.WaitingAgent = $true
Start-PendingReimage
Assert-Equal "$($script:calls.Count)|$($null -ne $script:pendingReimage)" '0|True' 'reimage: waits while the agent is installed'

Reset-Calls
$script:pendingReimage = & $pending
$script:rebuildWhy = 'it is older than the tool'
Start-PendingReimage
Assert-Equal "$($script:calls.Count)|$($script:errors[0] -like '*did not start*older than the tool*')|$($null -eq $script:pendingReimage)" '0|True|True' 'reimage: a boot image build that did not finish stops it, with the reason'
$script:rebuildWhy = $null

Reset-Calls
$script:pendingReimage = & $pending
$script:online = @()
Start-PendingReimage
Assert-Equal "$($script:calls.Count)|$($script:errors[0] -like '*no agent checks in from PC1, PC2*')" '0|True' 'reimage: no agent checking in, nothing starts and the PCs are named'

Reset-Calls
$script:pendingReimage = & $pending
$script:online = @('PC2')
Start-PendingReimage
Assert-Equal ($script:calls -join ',') 'job:reimage,row:PC2' 'reimage: only the PCs whose agent checks in get the job'
Assert-Equal "$($script:targets.Count)|$($script:targets[0].name)|$($script:targets[0].ou)" '1|PC2|OU=B' 'reimage: each PC keeps its OU'
Assert-Equal "$($script:errors.Count)|$($script:errors[0] -like '*skipped them. PC1')" '1|True' 'reimage: the PCs left out are named'
Assert-Equal (($script:jobArgs -join ' ') -like '*-AnswerFile Lab*-StatusFolder \\SRV\Deploy\Status -KeyRoot C:\Content*') $true 'reimage: the template, the Dashboard folder and the signing key are passed'

Reset-Calls
$script:pendingReimage = & $pending
$script:pendingReimage.Root = 'Other'
Start-PendingReimage
Assert-Equal $script:calls.Count 0 'a different root cancels a waiting reimage'
Reset-Calls
$script:online = @('PC1')
$script:pendingReimage = & $pending
$pcs[0].Serial = 'REPLACED'
Start-PendingReimage
Assert-Equal $script:calls.Count 0 'a reused computer name cannot redirect a reimage'
Reset-Calls
function Get-ConfiguredShare { $null }
Assert-Equal "$(Start-AgentInstall -Rows $pcs)|$($script:errors[0] -like 'Set Network share*')|$($script:calls.Count)" 'False|True|0' 'agent: with no network share it does not start, and says why'

Reset-Calls
function Test-ContentRoot($Root) { $true }
function Get-ConsoleDeploymentRows { [pscustomobject]@{ Live = @(); History = @() } }
function Get-PcDeployHistory { param($Rows, $Serial, $ComputerName) @() }
Show-PcDeployHistory -Serial '' -Name 'PC1'
Assert-Equal ($script:errors[0] -like 'No deployment of PC1*only its name was looked for.') $true 'history: none found, and with no serial it says only the name was looked for'

# --- Background calls (BackgroundWork.ps1): WPF's dispatcher, so Windows only -----------------------------------------
if ($env:OS -eq 'Windows_NT') {
    Add-Type -AssemblyName WindowsBase
    $script:problems = [Collections.Generic.List[string]]::new()
    function Show-RefreshProblem([string]$Message) { $script:problems.Add($Message) }
    . (Join-Path $repo 'src/Console/BackgroundWork.ps1')
    function Wait-ConsoleCalls([int]$Seconds = 20) {
        # Runs the dispatcher (the console's message loop) until every call has finished.
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($script:consoleCalls.Count -and $clock.Elapsed.TotalSeconds -lt $Seconds) {
            Start-Sleep -Milliseconds 50
            [Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([action] { }, [Windows.Threading.DispatcherPriority]::ContextIdle)
        }
    }
    $script:results = [Collections.Generic.List[object]]::new()
    $done = { param($r, $c) $script:results.Add([pscustomobject]@{ Output = @($r.Output); Error = $r.Error; Context = $c }) }

    $null = Start-ConsoleCall -Work { param($a) $a * 2 } -Arguments @(21) -Done $done -Context 'double'
    Wait-ConsoleCalls
    Assert-Equal "$($script:results[0].Output[0])|$($script:results[0].Error)|$($script:results[0].Context)" '42||double' 'background: the result and its context reach Done on the console thread'

    $script:results.Clear()
    $null = Start-ConsoleCall -Work { throw 'share offline' } -Done $done
    Wait-ConsoleCalls
    Assert-Equal ($script:results[0].Error -like '*share offline*') $true 'background: an error reaches Done as text'

    $script:results.Clear()
    $rs = Get-ConsoleRunspace -Name 'test'
    $null = Start-ConsoleCall -Work { Start-Sleep -Seconds 30 } -Done $done -Runspace $rs -TimeoutSeconds 1
    Wait-ConsoleCalls
    Assert-Equal "$($script:results[0].Error)|$($script:consoleRunspaces.ContainsKey('test'))" 'Refresh timed out. Check the connection.|False' 'background: a call over its time is given up and its runspace replaced'

    $script:results.Clear()
    $call = Start-ConsoleCall -Work { Start-Sleep -Seconds 1; 'late' } -Done $done
    Stop-ConsoleCall $call
    Wait-ConsoleCalls
    Assert-Equal "$($script:results.Count)|$($script:problems.Count)" '0|0' 'background: a stopped call never reaches Done'
    Close-ConsoleCalls
}

Complete-Tests 'All console action tests passed.'
