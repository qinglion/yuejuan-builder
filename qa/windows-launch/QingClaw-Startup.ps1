param([switch]$NoPause)
# 使用当前用户已安装的正式版。仅本次启动记录耗时，不更改系统设置。
$ErrorActionPreference = 'Stop'
function Get-QingClawProcesses {
    [Diagnostics.Process]::GetProcessesByName('青狮龙虾')
}
function Get-Milliseconds {
    [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
}
function Measure-QingClawStartup {
    if (@(Get-QingClawProcesses).Count -gt 0) {
        Write-Host '青狮龙虾仍在运行，请从托盘完全退出后再测。'
        return
    }
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
    $installed = @(Get-ChildItem $key | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮龙虾|QingClaw' })
    if ($installed.Count -ne 1 -or !$installed[0].InstallLocation) {
        Write-Host '未找到唯一的青狮龙虾安装记录，未启动。'
        return
    }
    $exe = Join-Path $installed[0].InstallLocation '青狮龙虾.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { Write-Host '找不到青狮龙虾主程序，未启动。'; return }
    $run = Join-Path ([IO.Path]::GetTempPath()) ('QingClawStartup-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $run
    $old = $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR
    $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR = $run
    Write-Host '正在启动青狮龙虾。看到窗口后请暂时保持打开，稍等几秒即可查看结果。'
    try {
        $start = Get-Milliseconds
        $main = Start-Process -FilePath $exe -PassThru
    } finally {
        $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR = $old
    }
    $created = ([DateTimeOffset]$main.StartTime).ToUnixTimeMilliseconds()
    $seen = $false
    $cpu = @{}
    do {
        $main.Refresh()
        if ($main.HasExited) { Write-Host '进程提前退出，未测到新窗口。'; return }
        if ($main.MainWindowHandle -ne [IntPtr]::Zero) { $seen = $true; break }
        Start-Sleep -Milliseconds 50
    } while ((Get-Milliseconds) - $start -lt 120000)
    $now = Get-Milliseconds
    foreach ($p in @(Get-QingClawProcesses)) {
        try { $cpu[$p.Id] = [int]$p.TotalProcessorTime.TotalMilliseconds } catch { continue }
    }
    $lines = @('青狮龙虾 Win 启动计时（毫秒）')
    if ($installed[0].DisplayVersion -match '^[0-9a-zA-Z.+-]+$') { $lines += "版本  $($installed[0].DisplayVersion)" }
    $lines += "启动请求到进程创建  $($created - $start)"
    if ($seen) {
        $lines += "进程创建到窗口可见  $($now - $created)"
        $lines += "启动到首窗合计  $($now - $start)"
    } else {
        $lines += '120 秒内未检测到可见窗口'
    }
    $lines += "主进程 CPU 用时  $($cpu[$main.Id])"
    try {
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($main.Id)" -OperationTimeoutSec 5)
        $backend = $children | Where-Object { $_.CommandLine -match 'dsh-desktop-host' } | Select-Object -First 1
        if ($backend) {
            $spawned = ([DateTimeOffset]$backend.CreationDate).ToUnixTimeMilliseconds()
            $lines += "进程创建到后台启动  $($spawned - $created)"
            if ($seen) { $lines += "后台启动到窗口可见  $($now - $spawned)" }
            $lines += "后台 CPU 用时  $($cpu[[int]$backend.ProcessId])"
        }
    } catch { $lines += '未获取到后台进程信息' }
    Start-Sleep -Milliseconds 450
    try {
        foreach ($file in @(Get-ChildItem -LiteralPath $run -Filter '*.jsonl')) {
            foreach ($line in Get-Content -LiteralPath $file.FullName) {
                $record = $line | ConvertFrom-Json
                if ($record.pid -ne $main.Id) { continue }
                if ($record.event -in 'started','workspace-ready','workspace-failed') {
                    $elapsed = ([DateTimeOffset]$record.time).ToUnixTimeMilliseconds() - $created
                    $lines += "进程创建到 $($record.event)  $elapsed"
                }
            }
        }
    } catch { $lines += '未获取到应用内部计时' }
    $lines += "Windows Build  $([Environment]::OSVersion.Version.Build)    逻辑处理器数  $env:NUMBER_OF_PROCESSORS"
    $report = Join-Path $run 'timing.txt'
    $lines | Set-Content -LiteralPath $report -Encoding UTF8
    $lines | ForEach-Object { Write-Host $_ }
    Write-Host "本机结果文件  %TEMP%\$(Split-Path $run -Leaf)\timing.txt"
    Write-Host '只需分享 timing.txt。请从托盘完全退出，再运行一次作对比。'
}
try { Measure-QingClawStartup } finally {
    if (!$NoPause) { $null = Read-Host '按回车结束计时工具，青狮龙虾将继续运行' }
}
