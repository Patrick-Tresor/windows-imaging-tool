# The console's two looks: Light (the default; the colours of Styles.xaml) and Dark. Every window names its colours
# as brushes used with {DynamicResource ...}, so switching the look is setting each brush's Color on the window's
# resources and every binding follows at once. The choice is saved in console.json ("theme"); windows opened later
# get it in New-ConsoleWindow (XamlWindow.psm1), the main window's button toggles it at once (ImagingConsole.ps1).
# PowerShell 5.1 compatible, ASCII only.

Import-Module (Join-Path $PSScriptRoot 'ConsoleData.psm1') -Force

$script:ConsoleThemes = @('Light', 'Dark')

# Every brush key of Styles.xaml with its colour in each look. Keep the keys in step with Styles.xaml:
# tests/ConsoleTheme.Tests.ps1 checks that the two lists match.
$script:ThemeBrushColors = @{
    Light = [ordered]@{
        AccentBrush             = '#2563EB'; AccentHoverBrush        = '#1D4ED8'; AccentPressedBrush      = '#1E40AF'
        AccentSoftBrush         = '#EAF1FE'; WindowBrush            = '#F3F5F9'; SurfaceBrush          = '#FFFFFF'
        SubtleBrush             = '#F8FAFC'; TextBrush              = '#1E293B'; BodyBrush             = '#334155'
        MutedBrush              = '#64748B'; FaintBrush             = '#94A3B8'; LineBrush             = '#E2E8F0'
        ControlBorderBrush      = '#CBD5E1'; ControlBorderHoverBrush = '#94A3B8'; ControlHoverBrush    = '#F1F5F9'
        ControlPressedBrush     = '#E2E8F0'; TrackBrush             = '#E2E8F0'; SidebarBrush          = '#0F172A'
        SidebarTextBrush        = '#CBD5E1'; SidebarMutedBrush      = '#64748B'; SidebarHoverBrush     = '#1E293B'
        SidebarSelectedBrush    = '#1E3A8A'; SuccessBrush           = '#15803D'; WarningBrush        = '#B45309'
        ErrorBrush              = '#B91C1C'; SuccessSoftBrush       = '#F0FDF4'; WarningSoftBrush      = '#FFFBEB'
        ErrorSoftBrush          = '#FEF2F2'; InfoSoftBrush          = '#EFF6FF'; SuccessLineBrush      = '#A6F4C5'
        WarningLineBrush        = '#FCD34D'; ErrorLineBrush         = '#FECACA'; InfoLineBrush         = '#93C5FD'
    }
    Dark = [ordered]@{
        AccentBrush             = '#3B82F6'; AccentHoverBrush        = '#60A5FA'; AccentPressedBrush      = '#2563EB'
        AccentSoftBrush         = '#1E3A8A'; WindowBrush            = '#0B1220'; SurfaceBrush          = '#141F31'
        SubtleBrush             = '#101A2C'; TextBrush              = '#E2E8F0'; BodyBrush             = '#CBD5E1'
        MutedBrush              = '#94A3B8'; FaintBrush             = '#64748B'; LineBrush             = '#24334D'
        ControlBorderBrush      = '#334155'; ControlBorderHoverBrush = '#475569'; ControlHoverBrush    = '#1E293B'
        ControlPressedBrush     = '#2A3A55'; TrackBrush             = '#1E293B'; SidebarBrush          = '#020617'
        SidebarTextBrush        = '#CBD5E1'; SidebarMutedBrush      = '#64748B'; SidebarHoverBrush     = '#1E293B'
        SidebarSelectedBrush    = '#1E3A8A'; SuccessBrush           = '#22C55E'; WarningBrush        = '#F59E0B'
        ErrorBrush              = '#EF4444'; SuccessSoftBrush       = '#14532D'; WarningSoftBrush      = '#451A03'
        ErrorSoftBrush          = '#450A0A'; InfoSoftBrush          = '#172554'; SuccessLineBrush      = '#166534'
        WarningLineBrush        = '#854D0E'; ErrorLineBrush         = '#7F1D1D'; InfoLineBrush         = '#1E40AF'
    }
}

function Get-ThemeBrushColors {
    # Brush key -> colour for one look. Throws on another name than Light or Dark.
    param([string]$Theme = 'Light')
    if ($Theme -notin $script:ConsoleThemes) { throw "Unknown theme '$Theme' (Light or Dark)." }
    $script:ThemeBrushColors[$Theme]
}

function Get-ConsoleTheme {
    # The saved look from console.json; 'Light' when none is saved or it is not a known one.
    $t = "$(Get-ConsoleConfig).theme"
    if ($t -in $script:ConsoleThemes) { $t } else { 'Light' }
}

function Set-ConsoleTheme {
    # Saves the look in console.json. Returns the theme saved.
    param([Parameter(Mandatory)][string]$Theme)
    if ($Theme -notin $script:ConsoleThemes) { throw "Unknown theme '$Theme' (Light or Dark)." }
    $c = Get-ConsoleConfig
    $c | Add-Member -NotePropertyName theme -NotePropertyValue $Theme -Force
    Save-ConsoleConfig -Config $c
    $Theme
}

function Apply-ConsoleTheme {
    # Replaces every theme brush in the window's resources with a new one in the look's colour. The brushes come from
    # XAML, so they are frozen (their Color cannot be set); the windows reference brushes with {DynamicResource ...},
    # so swapping the resource re-themes every binding at once.
    param([Parameter(Mandatory)][System.Windows.Window]$Window, [string]$Theme = (Get-ConsoleTheme))
    $colors = Get-ThemeBrushColors -Theme $Theme
    foreach ($key in @($colors.Keys)) {
        if ($Window.Resources.Contains($key)) {
            $hex = "$($colors[$key])".Trim().TrimStart('#')   # RRGGBB
            $b = New-Object System.Windows.Media.SolidColorBrush   # made in code, so not frozen: Color can be set
            $b.Color = [System.Windows.Media.Color]::FromRgb([Convert]::ToByte($hex.Substring(0, 2), 16), [Convert]::ToByte($hex.Substring(2, 2), 16), [Convert]::ToByte($hex.Substring(4, 2), 16))
            $Window.Resources[$key] = $b
        }
    }
}

Export-ModuleMember -Function Get-ThemeBrushColors, Get-ConsoleTheme, Set-ConsoleTheme, Apply-ConsoleTheme
