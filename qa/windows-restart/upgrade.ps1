param(
    [Parameter(Mandatory)][string]$OldVersion,
    [Parameter(Mandatory)][string]$NewVersion,
    [ValidateSet('classic','staged')][string]$Mode
)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run only on disposable GitHub Windows runners'
}
. ./qa/windows-restart/process-role.ps1
$evidenceDir = Join-Path $PWD 'evidence'
New-Item -ItemType Directory -Force $evidenceDir | Out-Null
$summary = [ordered]@{ source = $OldVersion; target = $NewVersion; mode = $Mode; passed = $false }
function One($items, $label) {
    $all = @($items | Where-Object { $_ })
    if ($all.Count -ne 1) { throw "Expected one $label, found $($all.Count)" }
    return $all[0]
}
function Publisher($file) {
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Shenzhen Qinglion Technology') {
        throw "Unexpected publisher or signature ($($signature.Status))"
    }
    return $signature.SignerCertificate.Subject
}
function Check-Package($directory, $version) {
    $file = (One (Get-ChildItem -LiteralPath $directory -Filter *.exe -File) 'installer').FullName
    $feed = Get-Content -LiteralPath (Join-Path $directory stable.yml) -Raw
    if ($feed -notmatch '(?m)^version:\s*([^\s]+)' -or $Matches[1] -cne $version) { throw 'Feed version mismatch' }
    if ($feed -notmatch '(?m)^sha512:\s*([A-Za-z0-9+/=]+)') { throw 'Missing SHA512' }
    $digest = [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -Algorithm SHA512 -LiteralPath $file).Hash))
    if ($digest -cne $Matches[1]) { throw 'SHA512 mismatch' }
    if ($feed -match '(?im)^\s*(?:-\s*)?(?:url|path):\s*.*(?:https?:|[/\\])') { throw 'Unexpected nonlocal feed entry' }
    return @{ file = $file; hash = $digest; publisher = Publisher $file }
}
function Registration {
    $entries = Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty |
        Where-Object { $_.DisplayName -match '青狮|QingClaw' }
    return One $entries 'QingClaw registration'
}
try {
    $before = Check-Package old $OldVersion
    $after = if ($env:QC_BOOT_PROBE -eq 'timeline' -and $OldVersion -eq $NewVersion) { $before } else { Check-Package candidate $NewVersion }
    if ($before.publisher -ne $after.publisher) { throw 'Unexpected publisher change' }
    $summary.oldHash = $before.hash
    $summary.newHash = $after.hash
    $summary.elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $installer = Start-Process -FilePath $before.file -ArgumentList '/S' -PassThru
    if (!$installer.WaitForExit(300000) -or $installer.ExitCode -ne 0) { throw "Initial install failed: $($installer.ExitCode)" }
    $prior = Registration
    if ($prior.DisplayVersion -ne $OldVersion) { throw "Unexpected installed version $($prior.DisplayVersion)" }
    $env:QC_EXE = Join-Path $prior.InstallLocation '青狮龙虾.exe'
    $configPath = Join-Path $prior.InstallLocation 'resources/app-update.yml'
    $config = Get-Content -LiteralPath $configPath -Raw
    $feedURL = 'https://d.qinglion.com/qingclaw/stable/desktop/win-x64/'
    if (!$config.Contains($feedURL) -or (Publisher $env:QC_EXE) -ne $before.publisher) { throw 'Unexpected original application' }
    $data = Join-Path $env:APPDATA 'QingClaw/dsh-home'
    New-Item -ItemType Directory -Force $data | Out-Null
    $marker = Join-Path $data 'upgrade-acceptance-marker.txt'
    $nonce = [guid]::NewGuid().ToString()
    Set-Content -LiteralPath $marker -Value $nonce -NoNewline
    $url = 'http://127.0.0.1:18391/'
    $server = Start-Process python -PassThru -WorkingDirectory (Split-Path -LiteralPath $after.file) -ArgumentList '-u -m http.server 18391 --bind 127.0.0.1' -RedirectStandardError (Join-Path $env:RUNNER_TEMP 'feed-requests.log')
    $deadline = [datetime]::UtcNow.AddSeconds(30)
    while ($true) {
        try { $null = Invoke-WebRequest ($url + 'stable.yml') -Method Head -TimeoutSec 2; break }
        catch { if ([datetime]::UtcNow -gt $deadline) { throw }; Start-Sleep -Milliseconds 250 }
    }
    Set-Content -LiteralPath $configPath -Value ($config.Replace($feedURL, $url)) -Encoding utf8NoBOM -NoNewline
    # The shell fallback starts the next app with the interactive user's environment.
    $env:OPENCLACKY_API_KEY = 'offline-upgrade-test-only'
    $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR = Join-Path $env:RUNNER_TEMP 'update-journal'
    $env:DSH_DESKTOP_DIAGNOSTIC_FILE = Join-Path $env:RUNNER_TEMP 'startup-diagnostic.log'
    foreach ($key in 'OPENCLACKY_API_KEY','DSH_DESKTOP_UPDATE_JOURNAL_DIR','DSH_DESKTOP_DIAGNOSTIC_FILE') {
        [Environment]::SetEnvironmentVariable($key, [Environment]::GetEnvironmentVariable($key), 'User')
    }
    # Complete PowerShell startup and UI Automation assembly loads before either stopwatch begins.
    $inputObserver = & ./qa/windows-restart/start-input-observer.ps1
    $debugFlags = '--remote-debugging-address=127.0.0.1 --remote-debugging-port=18392'
    if ($env:QC_LAUNCH -in @('medium','restricted')) {
        # Ask Windows to run this instance with standard-user rights on the same interactive desktop.
        $launcher = Join-Path $env:RUNNER_TEMP 'start-standard.ps1'
        $started = Join-Path $env:RUNNER_TEMP 'standard.json'
        Copy-Item ./qa/windows-restart/process-role.ps1 (Join-Path $env:RUNNER_TEMP 'process-role.ps1')
        Get-Content -Raw ./qa/windows-restart/start-standard.ps1 | Set-Content $launcher -Encoding utf8BOM
        & runas.exe /trustlevel:0x20000 "powershell.exe -NoProfile -File ""$launcher"" ""$started"" $env:QC_LAUNCH"
        if ($LASTEXITCODE -ne 0) { throw 'Standard-user launch failed' }
        $launch = $null
        $deadline = [datetime]::UtcNow.AddSeconds(60)
        while (!$launch -and [datetime]::UtcNow -lt $deadline) {
            if (Test-Path -LiteralPath $started) {
                try { $launch = Get-Content $started -Raw | ConvertFrom-Json } catch { $launch = $null }
            }
            if (!$launch) { Start-Sleep -Milliseconds 100 }
        }
        if (!$launch) { throw 'No standard-user launcher result within 60 seconds' }
        if ($launch.failureLine) { throw "Launcher failed in $($launch.failureFile) at line $($launch.failureLine) ($($launch.failureType))" }
        $oldApp = Get-Process -Id $launch.processId
        if ($env:QC_LAUNCH -eq 'medium' -and (Get-ProcessIntegrity $oldApp.Id) -ne 8192) { throw 'Original app was not at medium integrity' }
        if ($oldApp.Path -ne $env:QC_EXE -or $launch.elevated) { throw 'Unexpected standard-user application' }
        $summary.elevated = $launch.elevated
        $summary.originalIntegrity = $launch.originalIntegrity
    } else {
        $oldApp = Start-Process -FilePath $env:QC_EXE -ArgumentList $debugFlags -PassThru
    }
    $null = $oldApp.Handle
    $env:QC_OWNER = $oldApp.Id
    if ($env:QC_HELPER_MODE -in @('idle','busy','legacy')) {
        $env:QC_HELPER = Join-Path $prior.InstallLocation 'resources\app.asar.unpacked\dsh\node_modules\@deepseek-ai\dsh-cua-windows\native\bin\win-x64\dsh-cua-windows.exe'
        if ($env:QC_HELPER_MODE -eq 'legacy' -and $OldVersion -eq '0.2.3-alpha.4.1') {
            # The early alpha signed the container only. Compare the installed file with its authenticated payload.
            $check = Join-Path $env:RUNNER_TEMP 'signed-reference'
            $member = [IO.Path]::GetRelativePath($prior.InstallLocation, $env:QC_HELPER)
            & '7z.exe' 'e' '-y' '-bso0' "-o$check" -- $before.file '$PLUGINSDIR\app-64.7z'
            if ($LASTEXITCODE -ne 0) { throw 'Unable to extract the signed payload' }
            & '7z.exe' 'e' '-y' '-bso0' "-o$check" -- (Join-Path $check 'app-64.7z') $member
            if ($LASTEXITCODE -ne 0 -or (Get-FileHash $env:QC_HELPER).Hash -ne (Get-FileHash (Join-Path $check 'dsh-cua-windows.exe')).Hash) {
                throw 'Installed legacy helper differs from the signed payload'
            }
        } elseif ((Publisher $env:QC_HELPER) -ne $before.publisher) { throw 'Unexpected helper publisher' }
    }
    $clickPath = Join-Path $evidenceDir 'updater.json'
    $resultPath = Join-Path $evidenceDir 'relaunch.json'
    if ($env:QC_BOOT_PROBE -eq 'timeline') {
        if ($OldVersion -ne $NewVersion) { throw 'Expected a stationary feed' }
        $startMs = ([DateTimeOffset]$oldApp.StartTime).ToUnixTimeMilliseconds()
        $driver = Start-Process node -ArgumentList @('./qa/windows-restart/updater-ui.mjs', $NewVersion, 'evidence/updater.json') -PassThru -NoNewWindow
        & ./qa/windows-restart/observe.ps1 -Executable $env:QC_EXE -ClickMs $startMs -ProbeProcessId $oldApp.Id -OutputPath $resultPath -Worker $inputObserver
        if (!$driver.WaitForExit(40000) -or $driver.ExitCode -ne 0) { throw 'Cannot measure renderer phases' }
        $boot = (Get-Content $clickPath -Raw | ConvertFrom-Json).boot
        $timing = Get-Content $resultPath -Raw | ConvertFrom-Json
        if (!$timing.inputVerified -or $timing.processId -ne $oldApp.Id) { throw 'Input check failed' }
        $summary.probe = 'timeline'
        $summary.windowMs = $timing.windowMs
        $summary.inputMs = $timing.inputMs
        $summary.domMs = $boot.originMs + $boot.marks.uncovered - $startMs
        $documents = [Environment]::GetFolderPath('MyDocuments')
        $summary.defaultWorkspace = Test-Path -LiteralPath (Join-Path $documents 'qingclaw\default-workspace') -PathType Container
        if (!$summary.defaultWorkspace) { throw 'Expected the first workspace under Windows Documents' }
        $summary.passed = $true
        return
    }
    if ($env:QC_BOOT_PROBE -in @('control','preload')) {
        if ($OldVersion -ne $NewVersion) { throw 'Boot probes require a stationary feed' }
        node ./qa/windows-restart/updater-ui.mjs $NewVersion $clickPath
        if ($LASTEXITCODE -ne 0) { throw 'No usable startup sample' }
        $boot = (Get-Content $clickPath -Raw | ConvertFrom-Json).boot
        $summary.probe = $env:QC_BOOT_PROBE
        $summary.handoffToComposerMs = $boot.marks.composer - $boot.marks.handoff
        $summary.handoffToUncoveredMs = $boot.marks.uncovered - $boot.marks.handoff
        $summary.passed = $true
        return
    }
    # The busy probe can outlive the old Host. Start observing immediately after the click.
    $driver = Start-Process node -ArgumentList @('./qa/windows-restart/updater-ui.mjs', $NewVersion, 'evidence/updater.json') -PassThru -NoNewWindow
    $deadline = [datetime]::UtcNow.AddMinutes(14)
    while ($true) {
        if (Test-Path $clickPath) {
            try { $click = Get-Content $clickPath -Raw | ConvertFrom-Json } catch { $click = $null }
            if ($click.clickMs) { break }
        }
        if ($driver.HasExited -or [datetime]::UtcNow -gt $deadline) {
            if ($driver.HasExited -and $driver.ExitCode -eq 0) {
                $click = Get-Content $clickPath -Raw | ConvertFrom-Json
                if ($click.clickMs) { break }
            }
            throw 'Application update prompt failed'
        }
        Start-Sleep -Milliseconds 80
    }
    if ($click.helper) {
        $service = Get-Process -Id $click.helper.pid -ErrorAction SilentlyContinue
        if ($service) {
            $null = $service.Handle
            if ($service.Path -ne $env:QC_HELPER) { throw 'Helper path mismatch' }
        }
    }
    $summary.stageObserved = $click.staged
    $summary.preparationMs = $click.openToPromptMs
    & ./qa/windows-restart/observe.ps1 -Executable $env:QC_EXE -ClickMs $click.clickMs -OutputPath $resultPath -Worker $inputObserver
    if (!$driver.WaitForExit(5000) -or $driver.ExitCode -ne 0) { throw 'Update driver did not finish' }
    $click = Get-Content $clickPath -Raw | ConvertFrom-Json
    $timing = Get-Content $resultPath -Raw | ConvertFrom-Json
    $summary.exitMs = if ($oldApp.HasExited) { ([DateTimeOffset]$oldApp.ExitTime).ToUnixTimeMilliseconds() - $click.clickMs }
    $summary.processMs = $timing.processMs
    $summary.windowMs = $timing.windowMs
    $summary.inputMs = $timing.inputMs
    $summary.underEightSeconds = $timing.inputVerified -and $timing.inputMs -lt 8000
    $summary.inputStatus = $timing.status
    $summary.earlyExits = $timing.earlyExits.Count
    $summary.directParent = $timing.parentId -in $click.stage.stagePids
    $summary.appAdmin = $click.stage.appAdmin
    $summary.stageAdmin = $click.stage.stageAdmin
    $summary.updatedAdmin = Get-ProcessAdminFlag $timing.processId
    $summary.appIntegrity = $click.stage.appIntegrity
    $summary.stageIntegrity = $click.stage.stageIntegrity
    $summary.updatedIntegrity = Get-ProcessIntegrity $timing.processId
    $summary.parentType = $timing.parentType
    if ($env:QC_HELPER) {
        $summary.helper = $click.helper.mode
        $summary.helperCalls = $click.helper.calls
        $summary.helperExited = !$service -or $service.HasExited
        if ($service -and $service.HasExited) { $summary.helperExitMs = ([DateTimeOffset]$service.ExitTime).ToUnixTimeMilliseconds() - $click.clickMs }
        if (!$summary.helperExited) { throw 'Previous helper still running' }
        if ($env:QC_HELPER_MODE -eq 'busy' -and ($summary.helperCalls -lt 2 -or $click.helper.lastCallMs -lt $click.clickMs)) {
            throw 'No active helper traffic during restart'
        }
    }
    $reg = Registration
    $summary.installed = $reg.DisplayVersion
    $summary.samePath = $reg.InstallLocation -eq $prior.InstallLocation
    $summary.preserved = (Get-Content -LiteralPath $marker -Raw) -ceq $nonce
    $summary.restoredFeed = (Get-Content -LiteralPath $configPath -Raw).Contains($feedURL)
    $summary.signed = (Publisher $env:QC_EXE) -eq $after.publisher
    $summary.alive = (Get-Process -Id $timing.processId).Path -eq $env:QC_EXE
    if (!$oldApp.HasExited -or $reg.DisplayVersion -ne $NewVersion -or !$summary.samePath -or !$summary.preserved -or !$summary.signed -or !$summary.restoredFeed -or !$summary.alive) {
        throw 'Post-install checks failed'
    }
    if ($click.staged -ne ($Mode -eq 'staged')) { throw 'Unexpected updater handoff path' }
    if ($env:QC_LAUNCH -eq 'medium' -and ($summary.appAdmin -or $summary.appIntegrity -ne 8192)) {
        throw 'Expected a non-administrator source application at medium integrity'
    }
    if ($Mode -eq 'staged') {
        if ($env:QC_LAUNCH -eq 'admin' -and (!$summary.appAdmin -or !$summary.stageAdmin -or $summary.stageIntegrity -lt 12288)) {
            throw 'Expected an elevated installer'
        }
        if ($env:QC_LAUNCH -eq 'restricted' -and ($summary.appAdmin -or $summary.stageAdmin)) {
            throw 'Expected disabled administrator membership'
        }
        if ($env:QC_LAUNCH -eq 'medium') {
            if ($summary.appAdmin -or $summary.stageAdmin -or $summary.updatedAdmin -or
                $summary.appIntegrity -ne 8192 -or $summary.stageIntegrity -ne 8192 -or $summary.updatedIntegrity -ne 8192) {
                throw 'Expected an end-to-end medium integrity update'
            }
            if (!$summary.directParent) { throw 'Expected a direct launch by the running stage installer' }
        } elseif ($summary.stageIntegrity -ge 12288) {
            if ($summary.directParent -or $summary.parentType -ne 'explorer') { throw 'Expected shell launch from High integrity' }
        } elseif (!$summary.directParent) { throw 'Expected direct launch at standard integrity' }
    }
    if ($timing.earlyExits.Count) { throw 'Relaunch contained an early process exit' }
    if (!$timing.inputVerified) { throw "Input was not verified ($($timing.status))" }
    $summary.passed = $true
} finally {
    if ($inputObserver) {
        if (!$inputObserver.HasExited) { Stop-Process -Id $inputObserver.Id -ErrorAction SilentlyContinue }
        $inputObserver.Dispose()
    }
    if ($driver -and !$driver.HasExited) { Stop-Process -Id $driver.Id -ErrorAction SilentlyContinue }
    if ($click.clickMs -and !$summary.passed) {
        $summary.observedVersion = (Registration).DisplayVersion
        $running = @(Get-Process -Name '青狮龙虾' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $env:QC_EXE })
        $summary.remainingProcesses = $running.Count
        $summary.visible = @($running | Where-Object { $_.MainWindowHandle -ne 0 }).Count
        if (!$running.Count -and $summary.observedVersion -eq $NewVersion -and (Publisher $env:QC_EXE) -eq $after.publisher) {
            # A manual retry is diagnostic only. It cannot satisfy the relaunch assertion.
            $stderrFile = Join-Path $env:RUNNER_TEMP 'startup-stderr.log'
            $retry = Start-Process $env:QC_EXE -PassThru -RedirectStandardError $stderrFile
            $summary.retryExited = $retry.WaitForExit(20000)
            $summary.retryCode = $retry.ExitCode
            $summary.retryWindow = $retry.MainWindowHandle -ne 0
        }
        $diagnostics = @(Get-ChildItem (Join-Path $env:APPDATA QingClaw) -File -Recurse -Filter 'crash-*.log' -ErrorAction SilentlyContinue | ForEach-Object FullName)
        foreach ($log in @($env:DSH_DESKTOP_DIAGNOSTIC_FILE, $stderrFile) + $diagnostics) {
            if ($log -and (Test-Path $log)) {
                Get-Content $log -TotalCount 70 | Where-Object { $_ -match 'Error:|Exception:|^[A-Z_]+:|^ *at .+\.js|^ *at .+\.mjs|^ *at .+\.cjs' -and $_ -notmatch 'token|cookie|secret|password|key|https?://' } |
                    Select-Object -First 8 | ForEach-Object { Write-Host ('Diagnostic: ' + $_.Substring(0, [Math]::Min(220, $_.Length))) }
            }
        }
    }
    if ($server -and !$server.HasExited) { Stop-Process -Id $server.Id -ErrorAction SilentlyContinue }
    if ($env:DSH_DESKTOP_UPDATE_JOURNAL_DIR -and (Test-Path $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR)) {
        $events = @(Get-ChildItem $env:DSH_DESKTOP_UPDATE_JOURNAL_DIR -Filter '*.jsonl' | ForEach-Object {
            Get-Content -LiteralPath $_.FullName | Where-Object { $_ } | ConvertFrom-Json | Select-Object -Property @('time','pid','version','event','phase','errorCode')
        })
        $events | ConvertTo-Json | Set-Content (Join-Path $evidenceDir 'milestones.json')
        $ready = $events | Where-Object { $_.version -eq $NewVersion -and $_.pid -eq $timing.processId -and $_.event -eq 'workspace-ready' } | Select-Object -First 1
        if ($ready -and $click.clickMs) { $summary.hostMarkerMs = ([DateTimeOffset]$ready.time).ToUnixTimeMilliseconds() - $click.clickMs }
    }
    $summary | ConvertTo-Json | Tee-Object -FilePath (Join-Path $evidenceDir 'summary.json')
}
