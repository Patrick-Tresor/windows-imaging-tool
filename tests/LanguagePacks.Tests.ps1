# Plain-PowerShell tests for language packs added at deploy (Patrick, 2026-12-01): the answer file's
# regional/languagePacks, the .cab files WinPE adds from LanguagePacks\<tag>, and the stick copy.
# Run: pwsh -File tests/LanguagePacks.Tests.ps1

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'src/AnswerFile.psm1') -Force
Import-Module (Join-Path $repo 'src/MediaContent.psm1') -Force

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Assert-Equal (@(ConvertTo-LanguageList 'fr-ca; en-US,FR-CA  de-de') -join '|') 'fr-CA|en-US|de-DE' 'tags: cleaned, each once'
Assert-Equal (@(ConvertTo-LanguageList '') -join '|') '' 'tags: none'

$root = Join-Path ([IO.Path]::GetTempPath()) ("lp-" + [guid]::NewGuid())
try {
    $fr = Join-Path $root 'LanguagePacks/fr-CA'
    [void][IO.Directory]::CreateDirectory($fr)
    foreach ($n in 'Microsoft-Windows-LanguageFeatures-Speech-fr-ca-Package~31bf3856ad364e35~amd64~~.cab',
                   'Microsoft-Windows-LanguageFeatures-Basic-fr-ca-Package~31bf3856ad364e35~amd64~~.cab',
                   'Microsoft-Windows-Client-Language-Pack_x64_fr-ca.cab', 'readme.txt') { [IO.File]::WriteAllText((Join-Path $fr $n), 'x') }
    $plan = Get-LanguagePackPlan -ContentRoot $root -Languages @('fr-CA', 'de-DE')
    $names = @($plan.Packs[0].Cabs | ForEach-Object { [IO.Path]::GetFileName($_) })
    Assert-Equal "$($names.Count)|$($names[0] -like '*Client-Language-Pack*')|$($names[1] -like '*Basic*')" '3|True|True' 'plan: the language pack first, then its basic features, then the rest'
    Assert-Equal ($plan.Missing -join ',') 'de-DE' 'plan: a language without files is reported'

    # The answer file keeps the list, and the stick gets each language's folder.
    $a = Read-AnswerFile -Path (Join-Path $repo 'config/answer-files/Default.xml')
    $a | Add-Member -NotePropertyName LanguagePacks -NotePropertyValue @('fr-CA', 'de-DE') -Force
    [void][IO.Directory]::CreateDirectory((Join-Path $root 'AnswerFiles'))
    $xmlPath = Join-Path $root 'AnswerFiles/Lang.xml'
    Export-AnswerFile -Answer $a -Path $xmlPath
    Assert-Equal ((Read-AnswerFile -Path $xmlPath -SkipValidation).LanguagePacks -join ',') 'fr-CA,de-DE' 'answer file: languagePacks saved and read back'
    $bad = Read-AnswerFile -Path $xmlPath -SkipValidation
    $bad.LanguagePacks = @('french!')
    Assert-Equal (@(Test-AnswerFile $bad) -match 'Language pack' | Measure-Object).Count 1 'answer file: a bad tag is refused'
    $media = Get-MediaContent -ContentRoot $root -AnswerFiles 'Lang'
    Assert-Equal "$(@($media.Folders) -contains 'LanguagePacks\fr-CA')|$(@($media.Notes | Where-Object { $_ -like '*de-DE*' }).Count)" 'True|1' 'stick: the language folder is copied, a missing one is noted'
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests 'All language pack tests passed'
