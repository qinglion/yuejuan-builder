# Observe the installer's own relaunch on a disposable Windows runner. Never launch the app here.
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][long]$ClickMs,
    [Parameter(Mandatory)][string]$OutputPath,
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

# Windows PowerShell has the desktop UI Automation assemblies. Bound the worker separately
# so a stalled accessibility provider cannot discard the process and first-window evidence.
$observeInput = {
    param([int]$AppId, [long]$Deadline)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $observing = 0
    $typing = 0
    function Report([string]$Status) {
        [Console]::WriteLine("$Status $([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) $observing $typing")
    }
    try {
        Add-Type -AssemblyName @('UIAutomationClient', 'UIAutomationTypes', 'System.Windows.Forms')
        Add-Type -Name Window -Namespace RestartProbe -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern System.IntPtr GetForegroundWindow();
'@
        $app = [Diagnostics.Process]::GetProcessById($AppId)
        $scope = [System.Windows.Automation.TreeScope]::Descendants
        $property = [System.Windows.Automation.AutomationElement]::ControlTypeProperty
        $edits = [System.Windows.Automation.PropertyCondition]::new($property, [System.Windows.Automation.ControlType]::Edit)
        $buttons = [System.Windows.Automation.PropertyCondition]::new($property, [System.Windows.Automation.ControlType]::Button)
        $marker = 'qc' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
        $composer = '^(发消息或创建任务|描述你想要构建的内容|描述你的任务以生成计划|Message or run a task|Describe what you want to build|Describe your task to generate plan)'
        function Read-Editor($Edit) {
            $pattern = $null
            if ($Edit.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
                if ($pattern.Current.IsReadOnly) { return $null }
                return $pattern.Current.Value.Trim()
            }
            if ($Edit.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) {
                return $pattern.DocumentRange.GetText(32).Trim()
            }
            return $null
        }
    } catch { Report 'uia-unavailable'; return }

    $observing = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $reason = 'composer-not-observed'
    $typed = $false
    while ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() -lt $Deadline) {
        $app.Refresh()
        if ($app.HasExited) { Report 'exited-after-window'; return }
        try {
            $handle = $app.MainWindowHandle
            if ($handle -ne [IntPtr]::Zero) {
                $root = [System.Windows.Automation.AutomationElement]::FromHandle($handle)
                foreach ($edit in $root.FindAll($scope, $edits)) {
                    $state = $edit.Current
                    if ($state.IsPassword -or $state.IsOffscreen) { continue }
                    if ($state.Name -match '^(选择(一个)?工作区|Choose a workspace|Choose workspace)') {
                        $reason = 'workspace-selection-required'
                    }
                    if ($state.Name -notmatch $composer) { continue }
                    if (!$state.IsEnabled -or !$state.IsKeyboardFocusable) { $reason = 'composer-disabled'; continue }
                    $text = Read-Editor $edit
                    if ($typed) {
                        if ($text -ceq $marker) { Report 'verified'; return }
                        continue
                    }
                    if ($null -eq $text) { $reason = 'composer-not-readable'; continue }
                    if ($text.Length) { $reason = 'existing-draft-preserved'; continue }
                    $edit.SetFocus()
                    if ([RestartProbe.Window]::GetForegroundWindow() -ne $handle -or !$edit.Current.HasKeyboardFocus) {
                        $reason = 'composer-not-focused'
                        continue
                    }
                    # Only alphanumerics, no submit key, clipboard use or existing draft replacement.
                    $typed = $true
                    $typing = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                    $reason = 'marker-not-read-back'
                    [System.Windows.Forms.SendKeys]::SendWait($marker)
                    if ((Read-Editor $edit) -ceq $marker) { Report 'verified'; return }
                }
                if (!$typed -and $reason -in @('composer-not-observed', 'uia-tree-unavailable')) {
                    foreach ($button in $root.FindAll($scope, $buttons)) {
                        if ($button.Current.Name -match '^(选择工作区|Choose workspace)$') { $reason = 'workspace-selection-required' }
                        if ($button.Current.Name -match '^(添加 API Key|Add API Key|登录|Sign in)$') { $reason = 'welcome-or-sign-in' }
                    }
                }
            }
        } catch {
            # Electron can replace its accessibility tree during startup.
            if ($reason -eq 'composer-not-observed') { $reason = 'uia-tree-unavailable' }
        }
        Start-Sleep -Milliseconds 80
    }
    Report $reason
}

try {
    $end = $ClickMs + $result.windowMs + 40000
    $command = "& { $observeInput } $($main.Id) $($end - 500)"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $info.Arguments = "-NoProfile -NonInteractive -STA -EncodedCommand $encoded"
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $worker = [Diagnostics.Process]::Start($info)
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
