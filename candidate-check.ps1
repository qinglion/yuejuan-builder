param([string] $Mode)
$ErrorActionPreference = 'Stop'
function Run-Installer($file, $parameters) {
    $p = Start-Process $file -PassThru -ArgumentList $parameters
    if (-not $p.WaitForExit(240000)) { throw 'Timed out waiting for NSIS' }
    Write-Host "$file $parameters returned $($p.ExitCode)"
    if ($p.ExitCode -ne 0) { throw "NSIS returned $($p.ExitCode)" }
}
function Read-Registration {
    Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' }
}
whoami /groups | Select-String 'S-1-16|S-1-5-32-544'
Get-Process -Id $PID | Select-Object Id,SessionId
Get-Process explorer -ErrorAction SilentlyContinue | Select-Object Id,SessionId
$old = (Get-ChildItem old -Filter *.exe -Recurse).FullName
$target = (Get-ChildItem $(if ($Mode -eq 'original') { 'target' } else { 'candidate' }) -Filter *.exe -File).FullName
Run-Installer $old '/S'
$prior = Read-Registration
$prior | Format-List DisplayName,DisplayVersion,InstallLocation
$installedExe = Join-Path $prior.InstallLocation '青狮龙虾.exe'
if (-not (Test-Path $installedExe)) { throw "Missing installed executable $installedExe" }
$programs = [Environment]::GetFolderPath('Programs')
$link = Get-ChildItem $programs -Filter '青狮龙虾.lnk' -Recurse | Select-Object -First 1
if (-not $link) { throw 'Cannot find original application shortcut' }
$shell = New-Object -ComObject WScript.Shell
$workLink = Join-Path $env:RUNNER_TEMP 'shortcut-check.lnk'
Copy-Item -LiteralPath $link.FullName -Destination $workLink
$shortcut = $shell.CreateShortcut($workLink)
Write-Host "Original shortcut target=$($shortcut.TargetPath)"
$sinkDir = Join-Path $env:RUNNER_TEMP 'other-application'
New-Item -ItemType Directory $sinkDir | Out-Null
$sinkExe = Join-Path $sinkDir 'OtherApplication.exe'
$sinkSource = Join-Path $sinkDir 'OtherApplication.cs'
@'
using System;
using System.IO;
class OtherApplication {
    [STAThread] static void Main(string[] args) {
        File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "started.txt"), Environment.CommandLine);
    }
}
'@ | Set-Content -Encoding utf8 $sinkSource
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe "/out:$sinkExe" $sinkSource
if ($LASTEXITCODE -ne 0) { throw 'Could not compile alternative application marker' }
$shortcut.TargetPath = $sinkExe
$shortcut.Save()
Copy-Item -LiteralPath $workLink -Destination $link.FullName -Force
Run-Installer $target '--updated /S --force-run'
$deadline = [Diagnostics.Stopwatch]::StartNew()
do {
    $app = Get-CimInstance Win32_Process -Filter "Name = '青狮龙虾.exe'" | Where-Object { $_.ExecutablePath -eq $installedExe -and $_.CommandLine -notmatch '--type=' }
    if ($app) {
        $windows = foreach ($processInfo in $app) { (Get-Process -Id $processInfo.ProcessId -ErrorAction SilentlyContinue) | Where-Object MainWindowHandle -ne 0 }
        if ($windows) { break }
    }
    Start-Sleep -Milliseconds 500
} while ($deadline.Elapsed.TotalSeconds -lt 50)
Read-Registration | Format-List DisplayName,DisplayVersion,InstallLocation
$app | Select-Object ProcessId,ExecutablePath,CommandLine,SessionId | Format-List
$windows | Select-Object Id,MainWindowHandle,MainWindowTitle | Format-List
Copy-Item -LiteralPath $link.FullName -Destination $workLink -Force
Write-Host "Final shortcut target=$($shell.CreateShortcut($workLink).TargetPath)"
$marker = Join-Path $sinkDir 'started.txt'
if ($shell.CreateShortcut($workLink).TargetPath -ne $sinkExe) { throw 'Test shortcut was not preserved' }
if ($Mode -eq 'original') {
    if ($app -or (Read-Registration).DisplayVersion -ne '0.2.3-alpha.2.5' -or -not (Test-Path $marker)) { throw 'Original installer did not exhibit the expected misdirected relaunch' }
    Write-Host "Reproduced on original package: $(Get-Content $marker)"
    return
}
if ((Test-Path $marker)) { throw 'Candidate launched the shortcut target' }
if (-not $app -or -not $windows -or -not ($app.CommandLine -match '\s--updated(?:\s|$)') -or (Read-Registration).DisplayVersion -ne '0.2.3-alpha.2.5') { throw 'Upgrade did not relaunch the installed version with a visible window and --updated' }
