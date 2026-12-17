# Run the real inventory query in a persistent worker. Drive completions in a
# controlled order to check root changes and edits racing a refresh.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$srcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
Import-Module (Join-Path $srcDir 'Console/ConsoleData.psm1') -DisableNameChecking
. (Join-Path $srcDir 'Console/Common/Inventory.ps1')
$base = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$root = Join-Path $base 'first'
$ui = @{ Tabs=@{ SelectedItem='Answers' }; TabHome='Home'; TabMedia='Media'
    GridAnswers=@{}; GridImages=@{}; GridLibrary=@{}; LstMediaAnswers=@{} }
function Get-ConsoleRunspace { $script:worker }
function Start-ConsoleCall($Runspace, $TimeoutSeconds, $Context, $Arguments, $Work, $Done) {
    @{ Context=$Context; Arguments=$Arguments; Work=$Work; Done=$Done }
}
function Stop-ConsoleCall($Call) { if ($Call) { $Call.Stopped=$true } }
function Show-ImageRows($rows) { $script:rowsImages = $rows }
function Show-AnswerRows($rows,$choices) { $script:rowsAnswers = $rows; $script:choices = $choices }
function Show-LibraryRows($rows) { $script:rowsLibrary = $rows }
function Show-Error($Text) { throw $Text }
function Invoke-InventoryRead($Call) {
    $ps = [powershell]::Create()
    try {
        $ps.Runspace = $script:worker
        [void]$ps.AddScript($Call.Work.ToString())
        foreach ($argument in $Call.Arguments) { [void]$ps.AddArgument($argument) }
        $output = @($ps.Invoke())
        if ($ps.HadErrors) { throw $ps.Streams.Error[0] }
        @{ Output=$output }
    } finally { $ps.Dispose() }
}

$worker = [runspacefactory]::CreateRunspace()
try {
    $worker.Open()
    Initialize-ContentRoot -Path $root
    $sample = Join-Path $root 'Templates/Default.xml'
    $copy = Join-Path $root 'Templates/Office.xml'
    $xml = (Get-Content -Raw -LiteralPath $sample).Replace('</applications>', '<application order="1">Sample</application></applications>')
    Set-Content -LiteralPath $sample -Value $xml -Encoding UTF8
    Copy-Item -LiteralPath $sample -Destination $copy
    Reset-ConsoleInventory
    $first = $inventoryCall
    Start-InventoryRefresh -Pages Answers -OnOpen
    Assert-Equal $inventoryQueue.Count 0 'opening a loading page reuses the active read'
    $data = Invoke-InventoryRead $first
    & $first.Done $data $first.Context
    Assert-Equal "$($rowsAnswers.Count)|$($choices.Count)|$inventoryLoading" '2|2|False' 'templates and media choices arrive together'
    foreach ($row in $rowsAnswers) {
        Assert-Equal ([bool]($row.Issues -like 'Application Sample has no*')) $true 'each template receives the shared validation problem'
    }
    Start-InventoryRefresh -Pages Answers
    $pending = $inventoryCall
    $data = Invoke-InventoryRead $pending
    $installer = Join-Path $root 'test.msi'
    Set-Content -LiteralPath $installer -Value 'sample'
    New-Application -ContentRoot $root -Name Sample -Source $installer -Command 'msiexec /i test.msi /qn' | Out-Null
    Set-Content -LiteralPath $copy -Value $xml.Replace('>Sample<','>Other<') -Encoding UTF8
    $rowsAnswers = @()
    Start-InventoryRefresh -Pages Answers,Library
    Start-InventoryRefresh -Pages Answers
    & $pending.Done $data $pending.Context
    Assert-Equal $rowsAnswers.Count 0 'a delayed result cannot overwrite an edit'
    $next = $inventoryCall
    Assert-Equal $next.Context.Pages.Count 2 'one follow-up per changed page'
    $data = Invoke-InventoryRead $next
    & $next.Done $data $next.Context
    Assert-Equal ([bool]($rowsAnswers[0].Issues -like 'Application Sample has no*')) $false 'a new pass detects repaired packs'
    Assert-Equal $rowsLibrary[0].UsedBy 'Default' 'a new pass reads changed templates even in a reused runspace'
    # No Windows image is mounted. A fake DISM response checks that the
    # worker which generated the cards receives the Catalog answer too.
    $setup = [powershell]::Create()
    try {
        $setup.Runspace = $worker
        [void]$setup.AddScript({
            & (Get-Module ConsoleData) {
                function script:Get-WindowsImage {
                    param($ImagePath, $Index)
                    [pscustomobject]@{ ImageIndex=1; ImageName='Windows'; Version='10.0.26200.10253'; Architecture=9 }
                }
            }
        }.ToString()).Invoke()
    } finally { $setup.Dispose() }
    Set-Content -LiteralPath (Join-Path $root 'Images/Win11-Enterprise.wim') -Value 'fixture'
    $inventoryBuilds['26200.10253'] = @{ Update=$null; Problem='offline' }
    Start-InventoryRefresh -Pages Images
    $imageCall = $inventoryCall
    $result = Invoke-InventoryRead $imageCall
    & $imageCall.Done $result $imageCall.Context
    Assert-Equal $rowsImages[0].UsedBy 'Default, Office' 'background image rows retain template usage'
    Assert-Equal "$($rowsImages[0].LookupBuild)" '' 'an unavailable build is not queried in a loop'
    Assert-Equal $rowsImages[0].UpgradeOptions[0].Target '26H2' 'background image rows keep upgrade metadata'
    Start-InventoryRefresh -Pages Answers
    $old = $inventoryCall
    $oldData = Invoke-InventoryRead $old
    $root = Join-Path $base 'second'
    Initialize-ContentRoot -Path $root
    Reset-ConsoleInventory
    & $old.Done $oldData $old.Context
    Assert-Equal "$($old.Stopped)|$($rowsAnswers.Count)" 'True|0' 'changing the root cancels work and clears old rows'
    $current = $inventoryCall
    $data = Invoke-InventoryRead $current
    & $current.Done $data $current.Context
    Assert-Equal "$($rowsAnswers.Count)|$($rowsLibrary.Count)" '1|0' 'only data from the selected root can repopulate the console'
} finally {
    $worker.Dispose()
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
Complete-Tests
