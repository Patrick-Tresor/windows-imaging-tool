# Admin console, the content root bar at the top (dot-sourced into ImagingConsole.ps1, so it shares its scope):
# Show progress, Open and Browse... (which makes a new folder a content root).

$ui.BtnShowProgress.Add_Click({ Invoke-Safely { Show-ProgressWindows } })

$ui.BtnOpenRoot.Add_Click({ Invoke-Safely { if (Test-RootReady) { Invoke-Item $script:root } } })

$ui.BtnBrowseRoot.Add_Click({ Invoke-Safely {
    $path = Select-Folder 'Choose the content root: a USB DEPLOY volume, a local folder, or the network share'
    if (-not $path) { return }
    # A new folder becomes a content root right away (nothing existing is overwritten).
    $created = -not (Test-ContentRoot $path)
    if ($created) { Initialize-ContentRoot -Path $path }
    # Keeps the rest of console.json (the Computers tab's Active Directory settings).
    $cfg = Get-ConsoleConfig
    $cfg | Add-Member -NotePropertyName contentRoot -NotePropertyValue $path -Force
    Save-ConsoleConfig $cfg
    if ($path -ne $script:root) {
        Stop-AdSearch
        Stop-AdOnlineCheck
        Stop-ConsoleCall $script:pendingAgentRefresh
        Stop-ConsoleCall $script:stickComparison
        $script:pendingAgentRefresh = $null
        $script:stickComparison = $null
        $script:agentRetryAt = [datetime]::MinValue
        $script:adRows = @()
        $script:adOnline = @{}
        $script:adAutoTried = $false
        $script:dashLastStates = $null
    }
    $script:root = $path
    Update-All
    Update-StickButton
    if ($created) { Set-Status "Created the content folders (Images, Drivers, AnswerFiles, Applications, Tasks, config, Logs) in $path" }
} })
