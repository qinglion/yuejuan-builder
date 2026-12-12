$ErrorActionPreference = 'Stop'
$version = '0.2.3-alpha.4.1'
$expected = 'xWuv6Yqf+9CR5wygi4iwIemTSlcl6Z3JM4Ex5yo2iuPsgabWZiThSEYBTg4fb2ZBYUl1x3KcFMGbVrdd05FhhA=='
$installer = Join-Path $env:RUNNER_TEMP 'public-setup.exe'
curl.exe -fsSL --max-time 260 --retry 1 "https://d.qinglion.com/qingclaw/stable/desktop/qingclaw-$version-windows-x64.exe" -o $installer
if ($LASTEXITCODE) { throw 'Download failed' }
$actual = [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -Algorithm SHA512 -LiteralPath $installer).Hash))
if ($actual -cne $expected) { throw 'Installer content mismatch' }
if ((Get-AuthenticodeSignature -LiteralPath $installer).Status -ne 'Valid') { throw 'Signature not verified' }
$watch = [Diagnostics.Stopwatch]::StartNew()
$proc = Start-Process $installer -ArgumentList '/S' -PassThru
if (-not $proc.WaitForExit(240000) -or $proc.ExitCode -ne 0) { throw 'Installer failed' }
Write-Host "Verified $version setup ms=$($watch.ElapsedMilliseconds) CPUs=$env:NUMBER_OF_PROCESSORS"
$reg = @(Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' })
if ($reg.Count -ne 1 -or $reg[0].DisplayVersion -ne $version) { throw 'Unexpected version' }
$exe = Join-Path $reg[0].InstallLocation '青狮龙虾.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw 'Executable missing' }
if (Get-Process -Name '青狮龙虾' -ErrorAction SilentlyContinue) { throw 'Already running' }
"QC_EXE=$exe" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
try { Write-Host "RealtimeProtection=$((Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled)" } catch { Write-Host 'RealtimeProtection unknown' }
