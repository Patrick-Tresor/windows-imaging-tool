# Shared staged download transport for the workstation's driver and Windows update libraries.

function Save-StagedDownload {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [string]$DisplayName,
        [scriptblock]$BitsTransfer,
        [object[]]$BitsArguments = @(),
        [switch]$WarnOnBitsFailure
    )
    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
    $part = "$dest.$([guid]::NewGuid().ToString('N')).part"
    if (-not $DisplayName) { $DisplayName = [IO.Path]::GetFileName($dest) }
    $downloaded = $false
    try {
        if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
            try {
                if ($BitsTransfer) { & $BitsTransfer $Url $part $DisplayName @BitsArguments }
                else { Start-BitsTransfer -Source $Url -Destination $part -DisplayName $DisplayName -ErrorAction Stop }
                $downloaded = $true
            } catch {
                if ($WarnOnBitsFailure) { Write-Warning "BITS download failed ($($_.Exception.Message)), retrying with Invoke-WebRequest." }
            }
        }
        if (-not $downloaded) {
            $previousProgress = $ProgressPreference
            $ProgressPreference = 'SilentlyContinue'
            try { Invoke-WebRequest -Uri $Url -OutFile $part -UseBasicParsing -ErrorAction Stop }
            finally { $ProgressPreference = $previousProgress }
        }
        Move-Item -LiteralPath $part -Destination $dest -Force -ErrorAction Stop
    } finally {
        try { [IO.File]::Delete($part) } catch { }
    }
}

Export-ModuleMember -Function Save-StagedDownload
