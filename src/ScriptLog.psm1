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
    # Match XML local names even with namespace prefixes, CDATA or whitespace in end tags.
    # Never copy malformed input or put XML parser diagnostics (possibly secrets) in the log.
    $doc = [Xml.XmlDocument]::new()
    $doc.PreserveWhitespace = $true
    $doc.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create([IO.StringReader]::new($Text))
    try { $doc.Load($reader) }
    catch { throw 'Cannot safely redact invalid answer file XML.' }
    finally { $reader.Dispose() }
    $count = 0
    # Snapshot before replacing a parent element detaches its children.
    foreach ($node in @($doc.SelectNodes('//*'))) {
        if ($node.LocalName -notin 'Password','Value' -or -not $node.ParentNode -or $node.InnerXml -eq '*removed*') { continue }
        $node.InnerText = '*removed*'
        $count++
    }
    [pscustomobject]@{ Text = $doc.OuterXml; Count = $count }
}

Export-ModuleMember -Function Write-ScriptLog, Remove-UnattendPasswordText
