$ErrorActionPreference = 'Stop'
# Windows PowerShell has the desktop UI Automation assemblies. Bound the worker separately
# so a stalled accessibility provider cannot discard the process and first-window evidence.
$observeInput = {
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

    # No UI access before the parent has verified the process and seen its window.
    [Console]::WriteLine('ready')
    $request = [Console]::ReadLine()
    if ($request -match '^(\d+) (\d+)$') {
        $app = [Diagnostics.Process]::GetProcessById([int]$Matches[1])
        $Deadline = [long]$Matches[2]
    } else { Report 'invalid-observer-request'; return }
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

$command = "& { $observeInput }"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$info = [Diagnostics.ProcessStartInfo]::new()
$info.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$info.Arguments = "-NoProfile -NonInteractive -STA -EncodedCommand $encoded"
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
$info.RedirectStandardOutput = $true
$info.RedirectStandardInput = $true
$worker = [Diagnostics.Process]::Start($info)
try {
    $ready = $worker.StandardOutput.ReadLineAsync()
    if (!$ready.Wait(45000) -or $ready.Result -ne 'ready') { throw 'UI Automation worker did not initialize' }
    return $worker
} catch {
    if (!$worker.HasExited) { $worker.Kill() }
    $worker.Dispose()
    throw
}
