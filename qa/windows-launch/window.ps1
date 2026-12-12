param([ValidateSet('fresh','upgrade','relaunch')] [string] $Scenario)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or !$IsWindows) { throw 'Disposable Windows runner only' }
$current = '0.2.3-alpha.4.1'
$previous = '0.2.3-alpha.2.5'
$hashes = @{
  $current = 'xWuv6Yqf+9CR5wygi4iwIemTSlcl6Z3JM4Ex5yo2iuPsgabWZiThSEYBTg4fb2ZBYUl1x3KcFMGbVrdd05FhhA=='
  $previous = 'yvOVskA8jfZ4KShofXi2/3bC3NwDk+3G8yKGBa9V3LMYBcKeS6MAzAItv6Lb6ac3A1tVuRjGq1kSikRGdD1+0Q=='
}
function Get-Setup($version) {
  $file = Join-Path $env:RUNNER_TEMP "QingClaw-$version.exe"
  curl.exe -fsSL --max-time 300 --retry 1 "https://d.qinglion.com/qingclaw/stable/desktop/qingclaw-$version-windows-x64.exe" -o $file
  if ($LASTEXITCODE) { throw "Download failed $version" }
  $actual = [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -Algorithm SHA512 -LiteralPath $file).Hash))
  if ($actual -cne $hashes[$version]) { throw "Installer hash mismatch $version" }
  if ((Get-AuthenticodeSignature -LiteralPath $file).Status -ne 'Valid') { throw 'Signature invalid' }
  return $file
}
function Get-Installation($version) {
  $reg = @(Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' })
  if ($reg.Count -ne 1 -or $reg[0].DisplayVersion -ne $version) { throw "Expected $version" }
  return Join-Path $reg[0].InstallLocation '青狮龙虾.exe'
}
function Install-Release($file) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $installer = Start-Process $file -ArgumentList '/S' -PassThru
  if (-not $installer.WaitForExit(300000) -or $installer.ExitCode -ne 0) { throw 'Install failed' }
  Write-Host "DETAIL setupMs=$($sw.ElapsedMilliseconds)"
}
function Get-Running { [Diagnostics.Process]::GetProcessesByName('青狮龙虾') }
function Measure-Window($version, $tag, $setup = '') {
  if (@(Get-Running).Count -gt 0) { throw 'Existing app detected' }
  $folder = Join-Path $env:RUNNER_TEMP "stamps-$tag"
  $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR = $folder
  $kind = 'start-menu'
  if ($setup) {
    $kind = 'nsis-auto'
    $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $updater = Start-Process $setup -ArgumentList '--updated /S --force-run' -PassThru
  } else {
    $exe = Get-Installation $version
    $lnk = Get-ChildItem ([Environment]::GetFolderPath('Programs')) -Filter '青狮龙虾.lnk' -Recurse | Select-Object -First 1
    $path = if ($lnk) { $lnk.FullName } else { $kind = 'exe'; $exe }
    $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    Start-Process -FilePath $path
  }
  $until = $t0 + $(if ($setup) { 330000 } else { 90000 })
  $window = $null
  $snap = @{}
  do {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $running = @(Get-Running)
    foreach ($p in $running) {
      try {
        $snap[$p.Id] = [ordered]@{at=([DateTimeOffset]$p.StartTime).ToUnixTimeMilliseconds(); cpu=[int]$p.TotalProcessorTime.TotalMilliseconds}
        if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $window = $p }
      } catch { continue }
    }
    if (!$window) { Start-Sleep -Milliseconds $(if ($running.Count) { 45 } else { 80 }) }
  } while (!$window -and $now -lt $until)
  if (!$window) { throw "No visible top-level window $tag" }
  $show = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $start = $snap[$window.Id].at
  $summary = [ordered]@{tag=$tag; version=$version; launch=$kind; beforeProcess=$start-$t0; processToWindow=$show-$start; total=$show-$t0}
  $rows = @(Get-CimInstance Win32_Process -Filter "Name = '青狮龙虾.exe'")
  foreach ($row in $rows) {
    $role = if ($row.ProcessId -eq $window.Id) { 'main' } elseif ($row.CommandLine -match 'dsh-desktop-host') { 'host' } elseif ($row.CommandLine -match '--type=renderer') { 'renderer' } else { continue }
    $sample = $snap[[int]$row.ProcessId]
    if (!$sample -or $summary.Contains($role)) { continue }
    $summary[$role] = @{start=$sample.at-$start; cpuToWindow=$sample.cpu; reads=$row.ReadOperationCount; readMB=[math]::Round($row.ReadTransferCount/1MB,1)}
    if ($role -eq 'main') { $summary.updated = $row.CommandLine -match '--updated' }
  }
  if ((Get-Installation $version) -ne $window.Path) { throw 'Unexpected visible executable' }
  Start-Sleep -Milliseconds 1100
  if (Test-Path $folder) {
    Get-ChildItem $folder -Filter '*.jsonl' | Get-Content | ForEach-Object {
      $item = ConvertFrom-Json $_
      if ($item.pid -eq $window.Id -and $item.event -in 'started','workspace-ready','workspace-failed') {
        $summary[$item.event] = ([DateTimeOffset]$item.time).ToUnixTimeMilliseconds()-$start
      }
    }
  }
  Write-Host ('WINDOW ' + ($summary | ConvertTo-Json -Depth 4 -Compress))
  if ($setup -and (-not $updater.WaitForExit(60000) -or $updater.ExitCode -ne 0)) { throw 'Installer exit' }
  Start-Sleep -Seconds 5
  # In a clean profile, closing Welcome terminates the entire application.
  $window.Refresh()
  $closed = $window.CloseMainWindow() -and $window.WaitForExit(12000)
  if (!$closed) { throw "Welcome did not exit normally $tag" }
  for ($n=0; $n -lt 100 -and @(Get-Running).Count; $n++) { Start-Sleep -Milliseconds 100 }
  if (@(Get-Running).Count) { throw 'Unexpected surviving app process' }
  Start-Sleep -Seconds 1
}
try { Write-Host "RealtimeProtection=$((Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled) CPUs=$env:NUMBER_OF_PROCESSORS" } catch { Write-Host 'RealtimeProtection unknown' }
$new = Get-Setup $current
if ($Scenario -ne 'fresh') {
  $old = Get-Setup $previous
  Install-Release $old
  Measure-Window $previous old-first
  Measure-Window $previous old-repeat
}
if ($Scenario -eq 'relaunch') {
  Measure-Window $current auto-first $new
} else {
  Install-Release $new
  Measure-Window $current new-first
}
Measure-Window $current new-repeat
Measure-Window $current new-again
