# Exercise real WPF events without opening a network connection or saving settings.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
if ($env:OS -ne 'Windows_NT') { Complete-Tests 'Skipped: WPF requires Windows.' }
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$src = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
$consoleDir = Join-Path $src 'Console'
Import-Module (Join-Path $consoleDir 'ConsoleData.psm1') -Force
Import-Module (Join-Path $consoleDir 'XamlWindow.psm1') -Force
Import-Module (Join-Path $src 'NetworkSignIn.psm1') -Force
Import-Module (Join-Path $src 'SiteCopy.psm1') -Force
$form = New-ConsoleWindow 'MainWindow.xaml'
$window = $form.Window
$ui = $form.Controls
$root = 'local test'
$selfTest = $true
function Invoke-Safely($action) { & $action }
function Test-RootReady { $true }
function Write-SelfTestLine($line) { $script:question = $line }
function Save-DeploySettingsPage { throw 'Unexpected save' }
function Start-ConsoleCall($Arguments, $Context, $TimeoutSeconds, $Work, $Done) {
    $script:request = @{ Context=$Context; Done=$Done; Timeout=$TimeoutSeconds }
}
function Invoke-Button($button) {
    $button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
}
. (Join-Path $consoleDir 'Tabs/Settings.ps1')
try {
    $ui.Tabs.SelectedItem = $ui.TabSettings
    $savedShare = @{ SharePath='\\SRV01\Deploy'; ShareUser='CORP\deploy'; PasswordSaved=$true }
    $ui.TxtSharePath.Text = $savedShare.SharePath
    $ui.TxtShareUser.Text = $savedShare.ShareUser
    Assert-Equal $sharePwSaved $true 'matching account can use the saved password'
    $ui.TxtShareUser.Text = 'CORP\new'
    Assert-Equal $sharePwSaved $false 'a changed user must enter a password'
    $ui.TxtShareUser.Text = $savedShare.ShareUser
    $ui.TxtSharePath.Text = '\\SRV02\Deploy'
    Assert-Equal $sharePwSaved $false 'a changed server must get an explicit password'
    $ui.TxtSharePath.Text = $savedShare.SharePath
    $result = @{ Output=@(@{ Ok=$true; Message='Account connected'; AccountTested=$true; Warning='Permission review' }) }
    Invoke-Button $ui.BtnShareTest
    Assert-Equal ($request.Timeout -gt 0) $true 'connection check has a timeout'
    $ui.PwdShare.Password = 'changed'
    & $request.Done $result $request.Context
    Assert-Equal $ui.TxtShareTest.Text '' 'late test with an old password cannot claim success'
    Assert-Equal $ui.BtnShareTest.IsEnabled $true 'can retry after the old test completes'
    Invoke-Button $ui.BtnShareTest
    & $request.Done $result $request.Context
    Assert-Equal $ui.TxtShareTest.Text 'Account connected' 'current result is shown'
    Assert-Equal $ui.TxtShareWarning.Text 'Permission review' 'permission warning is separate from sign-in'
    $ui.TxtShareUser.Text = 'CORP\second'
    Assert-Equal "$($ui.TxtShareTest.Text)|$($ui.TxtShareWarning.Text)" '|' 'editing clears both results'

    $ui.ChkNetworkSignIn.IsChecked = $true
    Assert-Equal ($ui.TxtWiredTrust.Text -like "*from this PC's wired network profile*") $true 'ticked: says where the RADIUS check comes from'
    function Get-LocalWiredSignInTrust { [pscustomobject]@{ Trust = $null; Problem = 'No wired profile here.' } }
    Invoke-Button $ui.BtnSettingsSave
    & $request.Done @{ Output = @(Get-LocalWiredSignInTrust) } $request.Context
    Assert-Equal $question 'ASKED: unverified wired sign-in' 'no profile on this PC: asks before saving without the server check'
    $ui.TxtShareUser.Text = ''
    $ui.PwdShare.Password = ''
    Invoke-Button $ui.BtnSettingsSave
    Assert-Equal ($ui.TxtSettingsProblem.Text -like '*needs a content share and account*') $true 'wired sign-in requires an account'
    $script:savedWiredTrust = Get-WiredSignInTrust -ServerNames 'radius1.example.org' -TrustedRootThumbprint ('AB' * 20)
    Update-WiredTrustText
    Assert-Equal ($ui.TxtWiredTrust.Text -like '*radius1.example.org*ABABABAB...*') $true 'saved check is shown in one line'
    # Saving on a PC with no wired profile (Wi-Fi, a VM) keeps the saved RADIUS check instead of turning it off.
    $ui.TxtShareUser.Text = 'CORP\second'
    $ui.PwdShare.Password = 'changed'
    $script:question = ''
    $script:request = $null
    function Save-DeploySettingsPage($ContentRoot, $SharePath, $ShareUser, $NewPassword, $Options) { $script:savedOptions = $Options; [pscustomobject]@{ MediaOutOfDate = $false } }
    function Update-Answers { }; function Update-Settings { }; function Update-Dashboard { }; function Update-Computers { }; function Update-StaleStickNote { }
    Invoke-Button $ui.BtnSettingsSave
    Assert-Equal ($null -eq $script:request) $true 'saved trust does not trigger local profile discovery'
    Assert-Equal $question '' 'saved check kept: nothing to ask'
    Assert-Equal "$(@($savedOptions.Network.serverNames) -join ',')|$($savedOptions.Network.trustedRootThumbprint)" "radius1.example.org|$('AB' * 20)" 'saved RADIUS names and root kept on Save'
    $ui.ChkNetworkSignIn.IsChecked = $false
    Assert-Equal $ui.TxtWiredTrust.Text '' 'no line when wired sign-in is off'
} finally { $window.Close() }
Complete-Tests
