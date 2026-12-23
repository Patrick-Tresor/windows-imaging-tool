# Tests for picking the template (answer file) in Deploy-Image.ps1 when the media holds a single one: the list must
# stay an array, or $names[0] is the first letter of the name ("Answer file W not found in E:\\AnswerFiles", 2026-11-20).
# Run: powershell -File tests/DeployAnswerNames.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$script = Join-Path $repo 'src/Deploy-Image.ps1'
$planPart = Join-Path $repo 'src/Deploy-Image.Plan.ps1'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
# The script needs WinPE and admin rights, so load only the function under test.
$ast = [Management.Automation.Language.Parser]::ParseFile($planPart, [ref]$null, [ref]$null)
foreach ($fnName in 'Read-DeployAnswer') {
    $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("AnswerNames-" + [guid]::NewGuid().ToString('N'))
$dir = Join-Path $root 'Templates'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
try {
    Set-Content -LiteralPath (Join-Path $dir 'W11-Staff.xml') -Value '<x/>'

    # One answer file.
    $one = @(Get-AnswerFileNames -ContentRoot $root -Required)
    Assert-Equal ($one -is [array]) $true 'one answer file, wrapped in @(), is an array'
    Assert-Equal $one.Count 1 'one answer file: one name'
    Assert-Equal $one[0] 'W11-Staff' 'one answer file: [0] is the whole name, not its first letter'

    # The selection Deploy-Image does without -AnswerFile or a reimage job: the only answer file.
    $names = @(Get-AnswerFileNames -ContentRoot $root -Required)
    $AnswerFile = $null
    if ($names.Count -eq 1) { $AnswerFile = $names[0] }
    Assert-Equal $AnswerFile 'W11-Staff' 'the only answer file is chosen by its full name'

    # Several answer files, sorted.
    Set-Content -LiteralPath (Join-Path $dir 'A-Lab.xml') -Value '<x/>'
    $two = @(Get-AnswerFileNames -ContentRoot $root)
    Assert-Equal ($two -join ',') 'A-Lab,W11-Staff' 'several answer files come back sorted'
    Assert-Equal "$($two.Count)|$($two[1])" '2|W11-Staff' 'several answer files: one item each (the wizard lists them)'
    $names = @(Get-AnswerFileNames -ContentRoot $root -Required)
    Assert-Equal ('W11-Staff' -in $names) $true 'an answer file is found among several'

    # A content root at the top of a drive (E:\) must not give E:\\Templates in the message.
    $driveRoot = [IO.Path]::GetPathRoot($root)
    $missing = 'NoSuch-' + [guid]::NewGuid().ToString('N')
    $expectedDir = Get-TemplateFolder -Root $driveRoot
    Assert-Throws { Read-DeployAnswer -Root $driveRoot -Name $missing } "Template $missing not found in $expectedDir." 'missing answer file message has one separator after the drive'
    Assert-Equal ($expectedDir -match '[\\/]{2}') $false 'answer file folder on a drive root has no doubled separator'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

# Deploy-Image.ps1 keeps the list an array where it calls the function.
$text = [IO.File]::ReadAllText($script)
Assert-Equal ($text -match '\$names = @\(Get-AnswerFileNames -ContentRoot \$root -Required\)') $true 'Deploy-Image wraps Get-AnswerFileNames in @()'
Assert-Throws { Get-AnswerFileNames -ContentRoot (Join-Path $root 'none') -Required } 'No templates in *' 'the deploy says how to fix media without answer files'
Assert-Equal @(Get-AnswerFileNames -ContentRoot (Join-Path $root 'none')).Count 0 'the console gets an empty list'

# The folder's old name (AnswerFiles, before 2026-12-13) is no longer read (2026-12-23 list, item 3).
$old = Join-Path ([IO.Path]::GetTempPath()) ("OldTemplates-" + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path (Join-Path $old 'AnswerFiles') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $old 'AnswerFiles/Staff.xml') -Value '<x/>'
    Assert-Equal (Get-TemplateFolder -Root $old) ([IO.Path]::Combine($old, 'Templates')) 'the templates are always in Templates'
    Assert-Equal @(Get-AnswerFileNames -ContentRoot $old).Count 0 'an AnswerFiles folder is not read'
} finally {
    Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
