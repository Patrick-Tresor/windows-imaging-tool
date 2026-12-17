# Deploy Settings only. Loaded by ConsoleData.psm1, compiled on the first test in a worker.
# LOGON32_LOGON_NEW_CREDENTIALS creates a fresh outbound session. It does NOT
# validate a password. Connect explicitly and do the file test inside that
# session, without touching the console's mappings or exposing a command line.
function Invoke-ShareProbe([string]$Path, [string]$Root, [string]$User, [string]$Password) {
    if (-not ('ImagingTool.ShareProbe' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace ImagingTool {
    public sealed class ShareProbe {
        public bool HasImages;
        public byte[] ShareSecurity;
        public byte[] FolderSecurity;

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool LogonUser(string user, string domain, string password, int type, int provider,
                                     out SafeAccessTokenHandle token);
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        class Resource {
            public int Scope, Type, DisplayType, Usage;
            public string LocalName, RemoteName, Comment, Provider;
        }
        [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
        static extern int WNetAddConnection2(Resource resource, string password, string user, int flags);
        [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
        static extern int WNetCancelConnection2(string name, int flags, bool force);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int GetNamedSecurityInfo(string name, int type, int info, IntPtr owner, IntPtr group,
                                              IntPtr dacl, IntPtr sacl, out IntPtr descriptor);
        [DllImport("advapi32.dll")]
        static extern int GetSecurityDescriptorLength(IntPtr descriptor);
        [DllImport("kernel32.dll")]
        static extern IntPtr LocalFree(IntPtr memory);

        // DACL_SECURITY_INFORMATION. A server may permit a write but prohibit
        // reading its security descriptor. Report that separately from sign-in.
        static byte[] ReadAccess(string path, int type) {
            IntPtr sd;
            if (GetNamedSecurityInfo(path, type, 4, IntPtr.Zero, IntPtr.Zero,
                                     IntPtr.Zero, IntPtr.Zero, out sd) != 0 || sd == IntPtr.Zero) return null;
            try {
                byte[] bytes = new byte[GetSecurityDescriptorLength(sd)];
                Marshal.Copy(sd, bytes, 0, bytes.Length);
                return bytes;
            } finally { LocalFree(sd); }
        }

        static ShareProbe CheckFiles(string path, string root) {
            if (!Directory.Exists(path)) throw new IOException("Cannot open the content folder. Check the path and read access.");
            string status = Path.Combine(path, "Status");
            Directory.CreateDirectory(status);
            string file = Path.Combine(status, ".write-test-" + Guid.NewGuid().ToString("N") + ".tmp");
            using (FileStream probe = new FileStream(file, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                                                     4096, FileOptions.DeleteOnClose)) {
                probe.WriteByte(1);
            }
            ShareProbe result = new ShareProbe();
            result.HasImages = Directory.Exists(Path.Combine(path, "Images"));
            result.FolderSecurity = ReadAccess(status, 1); // SE_FILE_OBJECT
            if (!String.IsNullOrEmpty(root)) result.ShareSecurity = ReadAccess(root, 5); // SE_LMSHARE
            return result;
        }

        public static ShareProbe Check(string path, string root, string user, string password) {
            if (String.IsNullOrEmpty(user)) return CheckFiles(path, root);
            int slash = user.IndexOf('\\');
            string domain = slash < 0 ? null : user.Substring(0, slash);
            string name = slash < 0 ? user : user.Substring(slash + 1);
            SafeAccessTokenHandle token;
            if (!LogonUser(name, domain, password, 9, 3, out token))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            using (token) {
                return WindowsIdentity.RunImpersonated(token, delegate {
                    int error = WNetAddConnection2(new Resource { Type = 1, RemoteName = root }, password, user, 0);
                    if (error != 0) throw new Win32Exception(error);
                    try { return CheckFiles(path, root); }
                    finally { WNetCancelConnection2(root, 0, false); }
                });
            }
        }
    }
}
'@
    }
    [ImagingTool.ShareProbe]::Check($Path, $Root, $User, $Password)
}

function Get-ConsoleComputersSid {
    # The console's machine domain, independent of who launched the console.
    try {
        $pc = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if (-not $pc.PartOfDomain) { return }
        $account = [Security.Principal.NTAccount]::new($pc.Domain, "$($pc.Name)$")
        $sid = $account.Translate([Security.Principal.SecurityIdentifier]).Value
        Import-Module (Join-Path $script:RepoRoot 'src/ImagingAgent.psm1') -Function Get-DomainComputersSid -ErrorAction Stop
        Get-DomainComputersSid -DomainAccountSid $sid
    } catch { return }
}

function Get-StatusAccessRule {
    # Look for the standard direct grants, never infer effective access of
    # an individual machine. SMB Change includes the same bits as NTFS Modify.
    param([byte[]]$Descriptor, [string]$ComputersSid, [switch]$Folder)
    if (-not $Descriptor) { return 'Unknown' }
    try { $acl = [Security.AccessControl.RawSecurityDescriptor]::new($Descriptor, 0).DiscretionaryAcl }
    catch { return 'Unknown' }
    if ($null -eq $acl) { return 'Unknown' }
    $modify = [int][Security.AccessControl.FileSystemRights]::Modify
    $rights = 0
    foreach ($ace in $acl) {
        # Denies can also apply through group memberships we cannot inspect.
        if ($ace.AceType -ne 'AccessAllowed') { return 'Review' }
        if ($ace.SecurityIdentifier.Value -notin @($ComputersSid, 'S-1-1-0', 'S-1-5-11')) { continue }
        # AceFlags is byte-backed. Windows PowerShell 5.1 needs integer operands for -band.
        $flags = [int]$ace.AceFlags
        if ($flags -band [int][Security.AccessControl.AceFlags]::InheritOnly) { continue }
        if ($Folder) {
            $inherit = [int][Security.AccessControl.AceFlags]'ContainerInherit, ObjectInherit'
            if (($flags -band $inherit) -ne $inherit -or
                ($flags -band [int][Security.AccessControl.AceFlags]::NoPropagateInherit)) { continue }
        }
        $rights = $rights -bor $ace.AccessMask
    }
    if (($rights -band $modify) -eq $modify) { return 'Found' }
    if (-not $ComputersSid) { return 'Unknown' }
    'Review'
}

function Get-ComputerAccessNote($Probe, [string]$ComputersSid) {
    $share = Get-StatusAccessRule -Descriptor $Probe.ShareSecurity -ComputersSid $ComputersSid
    $folder = Get-StatusAccessRule -Descriptor $Probe.FolderSecurity -ComputersSid $ComputersSid -Folder
    $checks = @(
        if ($share -ne 'Found') { 'Change on the share' }
        if ($folder -ne 'Found') { 'Modify on the Status folder and its contents' }
    )
    if (-not $checks) { return }
    if ($share -eq 'Unknown' -or $folder -eq 'Unknown') {
        "Could not verify $($checks -join ' and ') for Domain Computers."
    } else {
        "Review the Domain Computers rules for $($checks -join ' and ')."
    }
}

function Test-ShareConnection {
    param([Parameter(Mandatory)][string]$SharePath, [string]$User, [string]$Password)
    $SharePath = $SharePath.Trim().TrimEnd('\')
    $root = Get-UncRoot $SharePath
    $User = $User.Trim()
    $fail = { param($m) [pscustomobject]@{ Ok = $false; Message = $m; Warning = '' } }
    if ($User) {
        if (-not $root) { return & $fail 'Enter the network share to test this account.' }
        if (-not $Password) { return & $fail "No password for $User. Type it first." }
        # WinPE still uses net use. Reject passwords it cannot pass.
        try { $null = ConvertTo-NetUsePassword -Password $Password } catch { return & $fail $_.Exception.Message }
    }
    try { $probe = Invoke-ShareProbe -Path $SharePath -Root $root -User $User -Password $Password }
    catch {
        $e = $_.Exception.GetBaseException()
        if ($e -is [ComponentModel.Win32Exception]) {
            return & $fail "Connection to $root failed ($(Get-ShareErrorText $e.NativeErrorCode))."
        }
        return & $fail "Share or Status write test failed. $($e.Message)"
    }
    $message = if ($User) { "Connected as $User. Status is writable." }
               else { 'Status is writable from this PC. No account password was tested.' }
    $warnings = @(
        if (-not $probe.HasImages) { 'The Images folder is missing or inaccessible.' }
        if ($root) { Get-ComputerAccessNote $probe (Get-ConsoleComputersSid) }
    )
    if ($root -and -not $warnings) { $message += ' Standard computer permission rules found.' }
    [pscustomobject]@{ Ok = $true; AccountTested = [bool]$User; Message = $message; Warning = $warnings -join ' ' }
}
