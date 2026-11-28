# Private state for the companion contains signing keys, grants, admission receipts and the APNs key.
# Works in Windows PowerShell 5.1 (.NET Framework) and PowerShell 7 (.NET), which keep the ACL calls in different places.
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
$full = [IO.Path]::GetFullPath($Path)
if ($full -eq [IO.Path]::GetPathRoot($full)) { throw 'Specify a dedicated companion state directory.' }
if ([IO.Directory]::Exists($full) -and ((Get-Item -LiteralPath $full -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Use the physical path of the private directory.'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
$security = New-Object Security.AccessControl.DirectorySecurity
$security.SetOwner($identity)
$security.SetAccessRuleProtection($true,$false)
foreach ($sid in @($identity, [Security.Principal.SecurityIdentifier]'S-1-5-18', [Security.Principal.SecurityIdentifier]'S-1-5-32-544')) {
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
    $security.AddAccessRule($rule)
}
# PowerShell 7 (.NET) has neither [IO.Directory]::SetAccessControl nor CreateDirectory(path, security): it has the
# FileSystemAclExtensions class instead. Windows PowerShell 5.1 (.NET Framework) has only the former.
$ext = 'System.IO.FileSystemAclExtensions' -as [type]
if ([IO.Directory]::Exists($full)) {
    if ($ext) { $ext::SetAccessControl((New-Object IO.DirectoryInfo $full), $security) }
    else { [IO.Directory]::SetAccessControl($full, $security) }
} elseif ($ext) {
    [void]$ext::CreateDirectory($security, $full)   # created private, never briefly inheriting the parent's ACL
} else {
    [void][IO.Directory]::CreateDirectory($full, $security)
}
