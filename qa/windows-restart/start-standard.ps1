param([string]$Output, [string]$Method)
$ErrorActionPreference = 'Stop'
trap {
    $file = [IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
    @{ failureFile = $file; failureLine = $_.InvocationInfo.ScriptLineNumber; failureType = $_.Exception.GetType().Name } | ConvertTo-Json | Set-Content $Output
    exit 1
}
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Expected disposable runner' }
$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($elevated) { throw 'Expected a standard-user process' }
. (Join-Path $PSScriptRoot 'process-role.ps1')
$originalIntegrity = Get-ProcessIntegrity $PID
if ($Method -eq 'medium' -and $originalIntegrity -gt 8192) {
    # runas can disable the administrator group but retain the High label.
    # Lower only this disposable, already restricted launcher to Medium.
    Add-Type -Namespace RestartProbe -Name Launcher -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool SetTokenInformation(Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token, int type, System.IntPtr buffer, int length);
'@
    $self = [Diagnostics.Process]::GetCurrentProcess()
    $token = $null
    $medium = [Security.Principal.SecurityIdentifier]::new('S-1-16-8192')
    $header = 2 * [IntPtr]::Size
    $length = $header + $medium.BinaryLength
    $buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal($length)
    try {
        if (![RestartProbe.Privileges]::OpenProcessToken($self.Handle, 128, [ref]$token)) { throw 'Cannot restrict launcher' }
        $bytes = [byte[]]::new($medium.BinaryLength)
        $medium.GetBinaryForm($bytes, 0)
        $sid = [IntPtr]::Add($buffer, $header)
        [Runtime.InteropServices.Marshal]::Copy($bytes, 0, $sid, $bytes.Length)
        [Runtime.InteropServices.Marshal]::WriteIntPtr($buffer, $sid)
        [Runtime.InteropServices.Marshal]::WriteInt32($buffer, [IntPtr]::Size, 32)
        if (![RestartProbe.Launcher]::SetTokenInformation($token, 25, $buffer, $length)) { throw 'Unable to lower launcher integrity' }
    } finally {
        if ($token) { $token.Dispose() }
        $self.Dispose()
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)
    }
}
# The parent verifies the actual application and installer roles independently.
$reg = Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match 'QingClaw|青狮' }
$info = [Diagnostics.ProcessStartInfo]::new()
$info.FileName = Join-Path $reg.InstallLocation '青狮龙虾.exe'
$info.Arguments = '--remote-debugging-address=127.0.0.1 --remote-debugging-port=18392'
$info.UseShellExecute = $false
$app = [Diagnostics.Process]::Start($info)
@{ processId = $app.Id; elevated = $elevated; originalIntegrity = $originalIntegrity } | ConvertTo-Json | Set-Content $Output
