# Small helpers for the scripts that run on their own on the deployed PC (FirstBoot.ps1, Clear-UnattendPasswords.ps1,
# Invoke-SysprepAtDeploy.ps1): the log line writer and the unattend.xml password remover. Each script is staged with
# this file next to it. Write-ScriptLog never throws: a log that can't be written must not stop the work.
# PowerShell 5.1 compatible.

function Write-ScriptLog {
    # Appends "yyyy-MM-dd HH:mm:ss <Prefix><Message>" to $Path (UTF-8), making its folder when needed.
    param([string]$Path, [AllowEmptyString()][string]$Message, [string]$Prefix)
    if (-not $Path) { return }
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        [IO.File]::AppendAllText($Path, ('{0:yyyy-MM-dd HH:mm:ss} {1}{2}' -f (Get-Date), $Prefix, $Message) + [Environment]::NewLine)
    } catch { }
}

function Remove-UnattendPasswordText([string]$Text) {
    # Every <Value> and <Password> element (local accounts, AutoLogon, AdministratorPassword, domain join Credentials)
    # keeps its tags and loses its content. Returns the new text and how many were changed.
    $found = [regex]::Matches($Text, '(?s)<(Value|Password)(\s[^>]*)?>(.*?)</\1>') | Where-Object { $_.Groups[3].Value -ne '*removed*' }
    $new = [regex]::Replace($Text, '(?s)(<(Value|Password)(\s[^>]*)?>)(.*?)(</\2>)', '$1*removed*$5')
    [pscustomobject]@{ Text = $new; Count = @($found).Count }
}

Export-ModuleMember -Function Write-ScriptLog, Remove-UnattendPasswordText
