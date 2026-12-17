# The console's small C# types (grid rows, taskbar calls), compiled once and kept, so the console opens faster.
# Windows PowerShell 5.1 runs the C# compiler (csc.exe) at every Add-Type, and the console has seven of them at
# start: most of a second each, every time the console opened.

function Add-CompiledType {
    <#
    .SYNOPSIS
        Add-Type, with the compiled assembly kept in %LOCALAPPDATA%\ImagingConsole\Types (named after a hash of the
        source and the PowerShell and .NET versions), so the next start loads it instead of compiling it again. A
        changed source gets a new file. When the file can't be written or loaded, it compiles in memory as before.
        -TypeDefinition, or -Namespace, -Name and -MemberDefinition, as for Add-Type.
    #>
    [CmdletBinding()]
    param([string]$TypeDefinition, [string]$Namespace, [string]$Name, [string]$MemberDefinition, [string[]]$ReferencedAssemblies = @())
    $params = if ($MemberDefinition) { @{ Namespace = $Namespace; Name = $Name; MemberDefinition = $MemberDefinition } }
              else { @{ TypeDefinition = $TypeDefinition } }
    if ($ReferencedAssemblies) { $params.ReferencedAssemblies = $ReferencedAssemblies }
    if ($env:LOCALAPPDATA) {
        try {
            $dir = [IO.Path]::Combine($env:LOCALAPPDATA, 'ImagingConsole', 'Types')
            $text = "$($PSVersionTable.PSVersion)|$([Environment]::Version)|$Namespace|$Name|$MemberDefinition|$TypeDefinition|$($ReferencedAssemblies -join ',')"
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))[0..11] | ForEach-Object { $_.ToString('x2') }) }
            finally { $sha.Dispose() }
            $dll = [IO.Path]::Combine($dir, "ConsoleTypes-$hash.dll")
            if (-not [IO.File]::Exists($dll)) {
                [void][IO.Directory]::CreateDirectory($dir)
                # Compiled under a name of its own, then moved in place: two consoles starting at once never load a
                # half-written file.
                $tmp = [IO.Path]::Combine($dir, "build-$([guid]::NewGuid().ToString('N')).dll")
                Add-Type @params -OutputAssembly $tmp -OutputType Library -ErrorAction Stop
                try { [IO.File]::Move($tmp, $dll) } catch { $dll = $tmp }   # another console made it first: use this one
            }
            Add-Type -Path $dll -ErrorAction Stop
            return
        } catch { }
    }
    Add-Type @params
}

Export-ModuleMember -Function Add-CompiledType
