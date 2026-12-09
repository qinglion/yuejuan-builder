param([ValidateSet('updater','installer','missing-shortcut-target')][string] $Scenario)
$ErrorActionPreference = 'Stop'
$oldVersion = '0.2.3-alpha.2.5'
$newVersion = '0.2.3-alpha.4.1'
$evidence = [ordered]@{ scenario = $Scenario; oldVersion = $oldVersion; candidateVersion = $newVersion; source = 'a4e7af337f3316ab86ab3b7596eb1d762b49c075' }

function Find-One($items, $label) {
    $all = @($items | Where-Object { $_ })
    if ($all.Count -ne 1) { throw "Expected one $label, found $($all.Count)" }
    return $all[0]
}
function Check-Signature($file) {
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne 'Valid') { throw "$file signature status $($signature.Status)" }
    Write-Host "Valid signature on $(Split-Path $file -Leaf): $($signature.SignerCertificate.Subject)"
    return $signature.SignerCertificate.Subject
}
function Confirm-Hash($file,$expected) {
    $hex = (Get-FileHash -Algorithm SHA512 -LiteralPath $file).Hash
    $actual = [Convert]::ToBase64String([Convert]::FromHexString($hex))
    if ($actual -cne $expected) { throw "SHA512 mismatch for $(Split-Path $file -Leaf)" }
    return $actual
}
function Run-Installer($file,$flags) {
    $proc = Start-Process -FilePath $file -ArgumentList $flags -PassThru
    if (-not $proc.WaitForExit(300000)) { throw "Installer timed out for $flags" }
    if ($proc.ExitCode -ne 0) { throw "Installer exited $($proc.ExitCode) for $flags" }
}
function Registration {
    $items = Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty |
        Where-Object { $_.DisplayName -match '青狮|QingClaw' }
    return Find-One $items 'QingClaw installation'
}

try {
    $old = (Find-One (Get-ChildItem old -File -Filter *.exe -Recurse) 'old installer').FullName
    $new = (Find-One (Get-ChildItem candidate -File -Filter *.exe -Recurse) 'candidate installer').FullName
    $feedPath = (Find-One (Get-ChildItem candidate -File -Filter stable.yml -Recurse) 'candidate feed').FullName
    $feed = Get-Content $feedPath -Raw
    if ($feed -notmatch '(?m)^version:\s*([^\s]+)' -or $Matches[1] -ne $newVersion) { throw 'Unexpected candidate feed version' }
    if ($feed -notmatch '(?m)^sha512:\s*([A-Za-z0-9+/=]+)') { throw 'Missing candidate feed SHA512' }
    $evidence.candidateHash = Confirm-Hash $new $Matches[1]
    $evidence.oldHash = Confirm-Hash $old 'yvOVskA8jfZ4KShofXi2/3bC3NwDk+3G8yKGBa9V3LMYBcKeS6MAzAItv6Lb6ac3A1tVuRjGq1kSikRGdD1+0Q=='
    $evidence.oldSigner = Check-Signature $old
    $evidence.candidateSigner = Check-Signature $new
    if ($evidence.oldSigner -ne $evidence.candidateSigner) { throw 'The two installers have different publishers' }

    Run-Installer $old '/S'
    $prior = Registration
    if ($prior.DisplayVersion -ne $oldVersion) { throw "Unexpected initial version $($prior.DisplayVersion)" }
    $executable = Join-Path $prior.InstallLocation '青狮龙虾.exe'
    $configPath = Join-Path $prior.InstallLocation 'resources/app-update.yml'
    $config = Get-Content $configPath -Raw
    $feedURL = 'https://d.qinglion.com/qingclaw/stable/desktop/win-x64/'
    if (-not $config.Contains($feedURL)) { throw 'Installed original has unexpected update URL' }
    $dataFolder = Join-Path $env:APPDATA 'QingClaw/dsh-home'
    New-Item -ItemType Directory -Force $dataFolder | Out-Null
    $marker = Join-Path $dataFolder 'upgrade-acceptance-marker.txt'
    $markerValue = [guid]::NewGuid().ToString()
    Set-Content $marker $markerValue -NoNewline

    if ($Scenario -eq 'missing-shortcut-target') {
        $folder = [Environment]::GetFolderPath('Programs')
        $link = Find-One (Get-ChildItem $folder -Filter '青狮龙虾.lnk' -Recurse) 'start menu shortcut'
        $shell = New-Object -ComObject WScript.Shell
        # On an en-US runner WSH cannot save a shortcut with a Chinese filename.
        # Edit a copy at an ASCII path, then copy its contents to the existing Start menu entry.
        $editPath = Join-Path $env:RUNNER_TEMP 'qingclaw-menu-fixture.lnk'
        Copy-Item -LiteralPath $link.FullName -Destination $editPath
        $shortcut = $shell.CreateShortcut($editPath)
        # WSH validates the path when assigning a shortcut. Delete this inert file after saving it.
        $missingPath = Join-Path $env:RUNNER_TEMP 'retired-qingclaw-shortcut-test.txt'
        New-Item -ItemType File -Path $missingPath -ErrorAction Stop | Out-Null
        $shortcut.TargetPath = $missingPath
        $shortcut.Save()
        Copy-Item -LiteralPath $editPath -Destination $link.FullName -Force
        if ((Get-FileHash -LiteralPath $editPath).Hash -ne (Get-FileHash -LiteralPath $link.FullName).Hash) { throw 'Installed shortcut differs from the fixture' }
        Remove-Item -LiteralPath $missingPath
        $evidence.missingTarget = $shell.CreateShortcut($editPath).TargetPath
        if ((Test-Path -LiteralPath $missingPath) -or ($evidence.missingTarget -ne $missingPath)) { throw 'Missing-target fixture unavailable' }
    }
    if ($Scenario -eq 'updater') {
        $dir = Split-Path $new -Parent
        $server = Start-Process python -PassThru -WorkingDirectory $dir -ArgumentList '-u -m http.server 18391 --bind 127.0.0.1' -RedirectStandardError (Join-Path $pwd feed-requests.log)
        $url = 'http://127.0.0.1:18391/'
        $deadline = [datetime]::UtcNow.AddSeconds(30)
        while ($true) {
            try { $null = Invoke-WebRequest ($url + 'stable.yml') -Method Head -TimeoutSec 2; break }
            catch { if ([datetime]::UtcNow -gt $deadline) { throw }; Start-Sleep -Milliseconds 300 }
        }
        Set-Content $configPath ($config.Replace($feedURL, $url)) -Encoding utf8NoBOM -NoNewline
        if ($feed -match '(?m)^\s*- url:\s*https?://') { throw 'Feed points outside runner' }
        # Open the normal workspace on a clean runner with a test-only provider setting. No model request is sent.
        $env:OPENCLACKY_API_KEY = 'offline-upgrade-test-only'
        Start-Process $executable -ArgumentList '--remote-debugging-address=127.0.0.1 --remote-debugging-port=18392'
        node qa/windows-upgrade/updater-ui.mjs
        if ($LASTEXITCODE -ne 0) { throw 'Updater UI did not hand off the requested update' }
    } else {
        Run-Installer $new '--updated /S --force-run'
    }

    $wait = [Diagnostics.Stopwatch]::StartNew()
    do {
        $reg = @(Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' }) | Select-Object -First 1
        $proc = Get-CimInstance Win32_Process -Filter "Name = '青狮龙虾.exe'" | Where-Object {
            $_.ExecutablePath -eq $executable -and $_.CommandLine -notmatch '--type=' -and $_.CommandLine -match '\s--updated(?:\s|$)'
        } | Select-Object -First 1
        $window = if ($proc) { Get-Process -Id $proc.ProcessId -ErrorAction SilentlyContinue }
        if ($reg.DisplayVersion -eq $newVersion -and $window.MainWindowHandle) { break }
        Start-Sleep -Milliseconds 750
    } while ($wait.Elapsed.TotalSeconds -lt 150)
    $evidence.installedVersion = $reg.DisplayVersion
    $evidence.sameInstallLocation = $reg.InstallLocation -eq $prior.InstallLocation
    $evidence.userDataPreserved = (Get-Content $marker -Raw) -ceq $markerValue
    $evidence.relaunched = [bool]$proc
    $evidence.visibleWindow = [bool]$window.MainWindowHandle
    $evidence.installedSigner = Check-Signature $executable
    $evidence.productionFeedRestored = (Get-Content $configPath -Raw).Contains($feedURL)
    if ($evidence.installedVersion -ne $newVersion -or -not $evidence.sameInstallLocation -or -not $evidence.userDataPreserved -or -not $evidence.productionFeedRestored -or $evidence.installedSigner -ne $evidence.candidateSigner) {
        throw 'Installed package identity, feed, or data mismatch'
    }
    if (-not $evidence.relaunched -or -not $evidence.visibleWindow) { throw 'Installed version did not relaunch with --updated and a visible top-level window' }
} finally {
    if ($prior -and -not $evidence.installedVersion) {
        $observed = Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall -ErrorAction SilentlyContinue | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' } | Select-Object -First 1
        $evidence.installedVersion = $observed.DisplayVersion
        $evidence.sameInstallLocation = $observed.InstallLocation -eq $prior.InstallLocation
        if ($marker -and (Test-Path $marker)) { $evidence.userDataPreserved = (Get-Content $marker -Raw) -ceq $markerValue }
    }
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -ErrorAction SilentlyContinue }
    $evidence | ConvertTo-Json | Tee-Object -FilePath upgrade-evidence.json
}
