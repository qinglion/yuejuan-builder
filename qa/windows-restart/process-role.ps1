# Report only enabled administrator membership, never token contents or account details.
if (-not ('RestartProbe.Privileges' -as [type])) {
    Add-Type -Namespace RestartProbe -Name Privileges -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool OpenProcessToken(System.IntPtr process, uint access, out Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token);
'@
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
