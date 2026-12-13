# Contributing

Bug reports and pull requests are welcome. The tool itself is documented in
[README.md](README.md); how it works is in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Running the tests

Every pull request runs them in CI on Windows, in Windows PowerShell 5.1 and
PowerShell 7. Locally:

- Windows: `tests\Run-All.ps1` (runs every `tests\*.Tests.ps1` in its own process)
- Any OS with PowerShell 7: `TESTS_SHELL=pwsh ./tests/Run-All.ps1`
- One suite only: `pwsh -File tests\<name>.Tests.ps1`

CI parses every script and loads every XAML window in parallel with the two
runtime suites. The aggregate Windows check requires all three jobs to pass.
It also fails on a function that is defined but never called: when you remove a
feature, remove the helpers it leaves behind too.

Some suites need Windows (paths, WPF, CIM) and fail on Linux PowerShell 7 even
when the code is right. Treat the Windows CI run, in both shells, as the result.

## Code rules

- **PowerShell 5.1 compatible** in everything under `src/`: WinPE and the
  console run Windows PowerShell 5.1. No PowerShell 7-only syntax or cmdlets.
- **ASCII only in `src/` and `tests/` script and XAML files, unless the file
  has a UTF-8 BOM.** Windows PowerShell 5.1 reads a file without a BOM as ANSI,
  so an accented letter in a BOM-less file changes meaning. CI checks this.
- Line endings are set by `.gitattributes` (CRLF for `.ps1`, `.psm1`, `.cmd`,
  `.xml`, `.json`, `.xaml`, `.csv`); do not convert them by hand.
- **Keep logic in `*.psm1` modules** with no WinPE or WPF dependencies, so it is
  unit-testable; scripts and windows stay thin. New tests go in a plain
  `tests\<name>.Tests.ps1` file using `tests\TestHelpers.ps1`, and are picked up
  by `Run-All.ps1` automatically.
- A big script is split into files it dot-sources, named `<script>.<step>.ps1` next to it (`Deploy-Image.Plan.ps1`)
  or in `src/Console/Tabs` and `src/Console/Common`. Each part only defines functions (and the `$script:` state
  they own), so a test can dot-source it alone with stand-ins (`tests/DeploySteps.Tests.ps1`). Text checks read
  the whole script through `Get-DeployImageCode` / `Get-ConsoleCode` in `tests/TestHelpers.ps1`.
- **A new Windows program** run from `src` (`& tool.exe`, `-FilePath 'tool.exe'`) goes in `src/Requirements.psm1`
  and `docs/REQUIREMENTS.md`; CI fails otherwise. One the deploy runs in WinPE is checked before anything is erased.
- **Never read or write plain password files.** Secrets are typed once and
  stored encrypted (see `src/SecretVault.psm1` and the answer files).
- Do not edit `src/version.txt`: it is a git `export-subst` placeholder filled
  in when main is downloaded as a zip.

## Versioning

The version users see is `v1.NN`, where NN counts the pull requests merged into
`main` since v1.00 (PR #143). It is derived from the merge commit's subject, so
do not bump any version by hand; merging the pull request is the bump.

After Windows checks pass on a push to `main`, download the release candidate from the
**Tests** run's **Artifacts** section. Its name includes the version (or `dev` for a
direct commit) and short commit ID. Extract the artifact and compare
`Get-FileHash .\Windows-Imaging-Tool-*.zip -Algorithm SHA256` with the accompanying
`.sha256` file before unpacking the tool. The package includes the default configuration.
Keep the workflow's file list current when adding distribution files. Run the
[hardware checks](docs/HARDWARE-TESTS.md) before rollout. CI does not publish a GitHub release.

## Pull requests

- One focused change per pull request; CI must pass (script parse, XAML load,
  and the test suites in both shells).
- Changes that need real hardware (WinPE, USB stick, network, a laptop) are
  listed in order in [docs/HARDWARE-TESTS.md](docs/HARDWARE-TESTS.md); say in
  the pull request which of them you ran.
