# Observe the installer's own relaunch on a disposable Windows runner. Never launch the app here.
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][long]$ClickMs,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][Diagnostics.Process]$Worker,
    [int]$ProbeProcessId = 0
)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{
    clickMs = $ClickMs
    processId = $null
    processMs = $null
    windowMs = $null
    inputMs = $null
    inputVerified = $false
    status = 'updated-process-not-observed'
    earlyExits = @()
}
function ElapsedMs { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $ClickMs }
function Save-Observation { $result | ConvertTo-Json | Set-Content -LiteralPath $OutputPath -Encoding utf8NoBOM }

$name = [IO.Path]::GetFileNameWithoutExtension($Executable)
$main = $null
try {
    while ((ElapsedMs) -lt 200000) {
        if ($result.earlyExits.Count -and (ElapsedMs) -gt ($result.earlyExits[-1].timeMs + 20000)) { break }
        if (!$main) {
            foreach ($candidate in [Diagnostics.Process]::GetProcessesByName($name)) {
                try {
                    $created = ([DateTimeOffset]$candidate.StartTime).ToUnixTimeMilliseconds()
                    if ($created -lt $ClickMs -or $candidate.Path -ne $Executable) { continue }
                    $info = Get-CimInstance Win32_Process -Filter "ProcessId=$($candidate.Id)" -OperationTimeoutSec 3
                    $command = $info.CommandLine
                    if ($ProbeProcessId) {
                        if ($candidate.Id -ne $ProbeProcessId -or $env:QC_BOOT_PROBE -ne 'timeline') { continue }
                    } elseif ($command -notmatch '(?:^|\s)"?--updated"?(?:\s|$)' -or $command -match '\s"?--type=') { continue }
                    # Retain a handle before a fast exit so ExitCode remains available.
                    $null = $candidate.Handle
                    $main = $candidate
                    $result.processId = $main.Id
                    $result.parentId = $info.ParentProcessId
                    $parent = Get-Process -Id $info.ParentProcessId -ErrorAction SilentlyContinue
                    $result.parentType = if (!$parent) { 'exited' } elseif ($parent.ProcessName -eq 'explorer') {
                        'explorer'
                    } elseif ($parent.ProcessName -match 'qingclaw|installer|setup|青狮') { 'installer-or-app' } else { 'other' }
                    $result.processMs = $created - $ClickMs
                    $result.status = 'updated-window-not-observed'
                    break
                } catch { continue } # A short-lived subprocess may have disappeared.
            }
        }
        if ($main) {
            $main.Refresh()
            if ($main.HasExited) {
                $result.status = 'exited-before-window'
                $result.earlyExits += @{ timeMs = ElapsedMs; pid = $main.Id; code = $main.ExitCode }
                $main = $null
                continue
            }
            # MainWindowHandle selects a visible, unowned top-level window in this process.
            if ($main.MainWindowHandle -ne [IntPtr]::Zero) {
                $result.windowMs = ElapsedMs
                $result.status = 'awaiting-composer'
                break
            }
        }
        Start-Sleep -Milliseconds 40
    }
} finally { Save-Observation }
if ($null -eq $result.windowMs) { throw "Windows upgrade observation failed ($($result.status))" }

try {
    $end = $ClickMs + $result.windowMs + 40000
    $worker.StandardInput.WriteLine("$($main.Id) $($end - 500)")
    $worker.StandardInput.Close()
    $output = $worker.StandardOutput.ReadToEndAsync()
    $remaining = [int][Math]::Max([long]1, $end - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    if (!$worker.WaitForExit($remaining)) {
        $worker.Kill()
        $result.status = 'uia-timeout'
    } elseif ($output.GetAwaiter().GetResult().Trim() -match '^([a-z-]+) (\d+) (\d+) (\d+)$') {
        $result.status = $Matches[1]
        if ($result.status -eq 'verified') {
            $result.inputVerified = $true
            $result.inputMs = [long]$Matches[2] - $ClickMs
            $result.observerReadyMs = [long]$Matches[3] - $ClickMs
            $result.typingMs = [long]$Matches[4] - $ClickMs
        }
    } else { $result.status = 'uia-no-result' }
} catch { $result.status = 'uia-worker-unavailable' }
finally { Save-Observation }
