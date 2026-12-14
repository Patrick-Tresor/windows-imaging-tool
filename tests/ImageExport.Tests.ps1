# Simulate DISM's metadata and export calls. No mounts, administrator access or image files required.
$ErrorActionPreference = 'Stop'
$src = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
Import-Module (Join-Path $src 'ImageVersions.psm1') -Force
Import-Module (Join-Path $src 'Format.psm1') -Force   # Format-ByteSize, which Update-OfflineImage.ps1 imports
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('image-export-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $wim = Join-Path $root 'work.wim'
    $esd = Join-Path $root 'work.esd'
    [IO.File]::WriteAllText($wim, 'work')
    $editions = @(
        [pscustomobject]@{ ImageIndex = 1; ImageName = 'Pro' }
        [pscustomobject]@{ ImageIndex = 2; ImageName = 'Enterprise' }
    )
    $mock = @{ Source = $editions; Result = $editions; Calls = @(); Progress = @() }
    & (Get-Module ImageVersions) {
        param($state)
        $script:state = $state
        function script:Get-WindowsImage {
            [CmdletBinding()]
            param($ImagePath)
            if ($ImagePath -like '*.esd') { $script:state.Result }
            elseif ($script:state.NoMetadata) { throw 'Cannot read source metadata' }
            else { $script:state.Source }
        }
        function script:Invoke-Native {
            param($FilePath, $ArgumentList)
            $script:state.Calls += @($ArgumentList | Where-Object { $_ -like '/SourceIndex:*' })
            $path = ($ArgumentList | Where-Object { $_ -like '/DestinationImageFile:*' }) -replace '^/DestinationImageFile:', ''
            [IO.File]::AppendAllText($path, 'index')
        }
        function script:Invoke-NativeWithProgress {
            param($FilePath, $ArgumentList, $OnProgress)
            Invoke-Native -FilePath $FilePath -ArgumentList $ArgumentList
            & $OnProgress 50
        }
    } $mock

    $mock.NoMetadata = $true
    Assert-Throws { Convert-ImageToEsd $wim } '*Cannot read source metadata*' 'no one-index fallback when metadata cannot be read'
    $mock.NoMetadata = $false
    $mock.Source = @()
    Assert-Throws { Convert-ImageToEsd $wim } '*No editions*' 'an empty metadata result stops conversion'
    Assert-Equal $mock.Calls.Count 0 'unreadable metadata stops before export'
    $mock.Source = $editions
    $mock.Result = @($editions[0])
    Assert-Throws { Convert-ImageToEsd $wim } '*Expected 2 editions*' 'a truncated ESD stops publication'
    Assert-Equal ([IO.File]::ReadAllText($wim)) 'work' 'the WIM remains available on verification failure'
    [IO.File]::Delete($esd)
    $mock.Result = @($editions[0], [pscustomobject]@{ ImageIndex = 2; ImageName = 'Pro' })
    Assert-Throws { Convert-ImageToEsd $wim } '*does not match*' 'same edition count with a wrong name is rejected'
    [IO.File]::Delete($esd)

    $mock.Result = $editions
    $mock.Calls = @()
    $converted = Convert-ImageToEsd $wim -Expected $editions -OnProgress {
        param($percent, $number)
        $mock.Progress += "$number=$percent"
    }
    Assert-Equal ($mock.Calls -join ',') '/SourceIndex:1,/SourceIndex:2' 'each edition is exported once in order'
    Assert-Equal ($mock.Progress -join ',') '1=0,1=25,2=50,2=75' 'recompression progress spans both indexes'
    Assert-Equal "$converted|$([IO.File]::Exists($wim))" "$esd|False" 'verified ESD replaces working WIM'

    # Run only the streaming copy helper from the administrator script.
    $code = Get-Content -LiteralPath (Join-Path $src 'Update-OfflineImage.ps1') -Raw
    $ast = [Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$null)
    $copy = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Copy-ImageFileLive' }, $true)
    . ([scriptblock]::Create($copy.Extent.Text))
    function Set-BuildStepProgress {
        param($Id, $Percent, $Detail)
        $mock.LastCopy = "$Id|$Percent|$Detail"
    }
    $stage = Join-Path $root '.serviced-test.tmp'
    Copy-ImageFileLive -Source $esd -Destination $stage -StepId save
    Assert-Equal ($mock.LastCopy -like 'save|99|* of *') $true 'staging reserves completion for publication'
    Assert-Equal ([IO.File]::ReadAllText($stage)) 'indexindex' 'all bytes are staged'
    Assert-Throws { Copy-ImageFileLive $esd $stage save } 'a copy never overwrites an existing file'
    Assert-Equal ([IO.File]::ReadAllText($stage)) 'indexindex' 'a staging conflict preserves the existing file'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Complete-Tests 'All export and staging checks passed.'
