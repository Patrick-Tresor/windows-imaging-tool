# Saving JSON files the same way everywhere. Used by the console, the media build, the capture and WinPE; the
# modules that run on the deployed PC (DeployStatus, FirstBootState, AppPack, TaskPack...) do not depend on it,
# because only the files Deploy-Image.ps1 copies reach the PC.

function Save-JsonFile {
    <#
    .SYNOPSIS
        Writes -InputObject as JSON to -Path. Each writer stages a temporary file beside -Path and then swaps it in, so a reader
        (the console, a progress window, another PC on the share) never reads half a file. A reader that has the
        file open can block the swap for a moment, so it is tried a few times.
    .DESCRIPTION
        UTF-8 with a BOM, as Set-Content -Encoding utf8 writes it in Windows PowerShell 5.1, so 5.1's Get-Content
        reads accented letters right. -Depth is ConvertTo-Json's (2 by default, like ConvertTo-Json).
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowNull()]$InputObject,
        [int]$Depth = 2
    )
    $json = ConvertTo-Json -InputObject $InputObject -Depth $Depth
    $tmp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Path), ([IO.Path]::GetRandomFileName() + '.tmp'))
    $stream = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($true))
        try { $writer.Write($json) } finally { $writer.Dispose() }
        for ($attempt = 1; ; $attempt++) {
            try {
                if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
                else { [IO.File]::Move($tmp, $Path) }
                return
            } catch [IO.IOException] {
                if ($attempt -ge 5) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } finally {
        $stream.Dispose()
        try { [IO.File]::Delete($tmp) } catch { }
    }
}

function Read-JsonFile {
    # A JSON file as an object, or $null if it is missing or unreadable.
    param([string]$Path)
    if (-not $Path) { return $null }
    try {
        if (-not [IO.File]::Exists($Path)) { return $null }
        [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    } catch { $null }
}

Export-ModuleMember -Function Save-JsonFile, Read-JsonFile
