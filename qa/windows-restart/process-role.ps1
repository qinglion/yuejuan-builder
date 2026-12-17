# Record enabled administrator membership and the mandatory integrity level separately.
if (-not ('RestartProbe.Privileges' -as [type])) {
    Add-Type -Namespace RestartProbe -Name Privileges -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool OpenProcessToken(System.IntPtr process, uint access, out Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token);
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool GetTokenInformation(Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token, int type, System.IntPtr buffer, int length, out int needed);
'@
}
function Get-ProcessIntegrity([int]$ProcessId) {
    $process = Get-Process -Id $ProcessId
    $token = $null
    $buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal(256)
    try {
        $size = 0
        # After dropping our own integrity, reopening this process with full access can fail.
        $handle = if ($ProcessId -eq $PID) { [IntPtr]::new(-1) } else { $process.Handle }
        if (![RestartProbe.Privileges]::OpenProcessToken($handle, 8, [ref]$token)) { throw 'Cannot query integrity' }
        if (![RestartProbe.Privileges]::GetTokenInformation($token, 25, $buffer, 256, [ref]$size)) { throw 'Cannot read integrity label' }
        $sid = [Security.Principal.SecurityIdentifier]::new([Runtime.InteropServices.Marshal]::ReadIntPtr($buffer))
        if ($sid.Value -notmatch '^S-1-16-(\d+)$') { throw 'Unexpected integrity label' }
        return [int]$Matches[1]
    } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)
        if ($token) { $token.Dispose() }
        $process.Dispose()
    }
}
function Get-ProcessAdminFlag([int]$ProcessId) {
    $process = Get-Process -Id $ProcessId
    $token = $null
    $identity = $null
    try {
        if (![RestartProbe.Privileges]::OpenProcessToken($process.Handle, 10, [ref]$token)) { throw 'Cannot check launch role' }
        $identity = [Security.Principal.WindowsIdentity]::new($token.DangerousGetHandle())
        return [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally {
        if ($identity) { $identity.Dispose() }
        if ($token) { $token.Dispose() }
        $process.Dispose()
    }
}
