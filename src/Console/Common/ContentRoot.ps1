# Admin console: the top bar's Show progress, and the content root on Deploy Settings (dot-sourced into
# ImagingConsole.ps1, so it shares its scope): Open and Change... (which makes a new folder a content root).

$ui.BtnShowProgress.Add_Click({ Invoke-Safely { Show-ProgressWindows } })

function Update-TemplateFolder {
    if (-not (Test-ContentRoot $script:root)) { return }
    try { [void](Move-LegacyTemplateFolder -Root $script:root) }
    catch { Show-Error "Template migration needs attention. $($_.Exception.Message)" }
}

$ui.BtnOpenRoot.Add_Click({ Invoke-Safely { if (Test-RootReady) { Invoke-Item $script:root } } })

$ui.BtnBrowseRoot.Add_Click({ Invoke-Safely {
    $path = Select-Folder 'Choose the content root: a USB DEPLOY volume, a local folder, or the network share'
    if (-not $path) { return }
    # A new folder becomes a content root right away (nothing existing is overwritten).
    $created = -not (Test-ContentRoot $path)
    if ($created) { Initialize-ContentRoot -Path $path }
    # Keeps the rest of console.json (the console's own settings).
    $cfg = Get-ConsoleConfig
    $cfg | Add-Member -NotePropertyName contentRoot -NotePropertyValue $path -Force
    Save-ConsoleConfig $cfg
    if ($path -ne $script:root) {
        Stop-ConsoleCall $script:pendingAgentRefresh
        Stop-ConsoleCall $script:stickComparison
        $script:pendingAgentRefresh = $null
        $script:stickComparison = $null
        $script:agentRetryAt = [datetime]::MinValue
        $script:dashLocation = $null
        $script:agentCache = $null
        $script:computerSnapshot = $null
        $script:dashboardLive = @()
        $script:dashboardHistory = @()
        $script:computerRows = @()
        Show-DashboardRows
        $script:dashLastStates = $null
    }
    $script:root = $path
    Update-TemplateFolder
    Update-All
    Update-StickButton
} })
