# Run from a standalone, non-publishing windows-2022 job in qinglion/yuejuan-builder.
[CmdletBinding()]
param([ValidateSet('Controller','Install','OldBoot','Upgrade','Boot')][string]$Phase='Controller')
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if (!$IsWindows -or $PSVersionTable.PSVersion.Major -lt 7 -or
    $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ine 'qinglion/yuejuan-builder' -or $env:RUNNER_OS -ne 'Windows' -or
    !$env:RUNNER_TEMP -or !$env:GITHUB_WORKSPACE -or !$env:GITHUB_RUN_ID) {
    throw 'Only an ephemeral GitHub-hosted Windows job in the builder repository may run this probe.'
}
$oldVersion='0.3.0-rc.5'
$expectedBuild=ConvertFrom-Json -AsHashtable -InputObject ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'target.json')))
$newVersion=$expectedBuild.version
$oldDigest='YLk/P3+NoV4Gmj2kJjCQhUTTsFS31YKh2wm0yIaNUFLu/dXN8i/ir9ljJP1qdliBRrQnimp5KIPUuysbqYyrWQ=='
$client=$expectedBuild.client
$builder=$expectedBuild.builder
$sourceRun=$expectedBuild.windows
$publisher='Shenzhen Qinglion Technology Co., Ltd.'
$work=$env:GITHUB_WORKSPACE
$tempRoot=Join-Path $env:RUNNER_TEMP "qc-accept-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
$oldFile=Join-Path $work "old\qingclaw-$oldVersion-windows-x64.exe"
$candidate=Join-Path $work 'candidate'
$baseName="qingclaw-$newVersion-windows-x64.exe"
$newFile=Join-Path $candidate $baseName
$journal=Join-Path $tempRoot 'journal'
$project=Join-Path $tempRoot '测试工作区 A'
$qcData=Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'QingClaw'
$dshRoot=Join-Path $qcData 'dsh-home'
$store=Join-Path $dshRoot 'storages'
$copyDir=Join-Path $dshRoot 'pre-v3-backups'
$sentinel=Join-Path $dshRoot 'upgrade-acceptance-marker.txt'
$evidence=Join-Path $work 'evidence'
$report=[ordered]@{phase=$Phase; stage='start'; passed=$false}
$admin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
function Require([bool]$Ok,[string]$Reason) {
    if (!$Ok) { $script:report.reason=$Reason; throw $Reason }
}
function Hash256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Hash512([string]$Path) {
    return [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -LiteralPath $Path -Algorithm SHA512).Hash))
}
function Write-JsonFile($Data,[string]$Path) {
    $text=ConvertTo-Json -InputObject $Data -Compress -Depth 20
    [IO.File]::WriteAllText($Path,$text,[Text.UTF8Encoding]::new($false))
}
function Read-JsonFile([string]$Path) {
    $flags=@{}
    if ($PSVersionTable.PSVersion -ge [version]'7.5') { $flags.DateKind='String' }
    return (ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path)) -AsHashtable -Depth 30 @flags)
}
function Check-Signature([string]$Path) {
    $s=Get-AuthenticodeSignature -LiteralPath $Path
    Require ($s.Status -eq 'Valid' -and $s.SignatureType -eq 'Authenticode' -and $null -ne $s.TimeStamperCertificate) 'Invalid signature or missing timestamp'
    Require ($s.SignerCertificate.GetNameInfo('SimpleName',$false) -ieq $publisher) 'Unexpected publisher'
    return $s.SignerCertificate.Thumbprint
}
function Registrations {
    Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
        Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮龙虾|QingClaw' }
}
function Installed([string]$Expected) {
    $rows=@(Registrations)
    Require ($rows.Count -eq 1 -and $rows[0].DisplayVersion -ceq $Expected) 'Unexpected registration or version'
    $root=[IO.Path]::GetFullPath($rows[0].InstallLocation)
    $local=[Environment]::GetFolderPath('LocalApplicationData')
    Require ($root.StartsWith(($local+'\'),[StringComparison]::OrdinalIgnoreCase)) 'Expected per-user installation'
    $exe=Join-Path $root '青狮龙虾.exe'
    Require (Test-Path -LiteralPath $exe -PathType Leaf) 'Missing installed application'
    $config=[IO.File]::ReadAllText((Join-Path $root 'resources\app-update.yml'))
    Require ($config.Contains('https://d.qinglion.com/qingclaw/stable/desktop/win-x64/')) 'Unexpected installed feed'
    Require ($config -match '(?m)^channel:\s*stable\s*$') 'Installed channel mismatch'
    return $exe
}
function Verify-Payloads {
    $script:report.stage='verify-receipt'
    $receipt=Read-JsonFile (Join-Path $candidate 'acceptance.json')
    Require ($receipt.version -ceq $newVersion -and $receipt.target -ceq 'win-x64' -and
             $receipt.client -ceq $client -and $receipt.builder -ceq $builder -and
             $receipt.run -ceq $sourceRun -and $receipt.ocr -ceq $expectedBuild.ocr) 'Unexpected candidate receipt'
    $expected=@($baseName,($baseName+'.blockmap'),'stable.yml')
    Require ($receipt.files.Count -eq 3) 'Incorrect payload count'
    foreach ($name in $expected) {
        $path=Join-Path $candidate $name
        Require ($receipt.files[$name] -cmatch '^[0-9a-f]{64}$' -and (Hash256 $path) -ceq $receipt.files[$name]) 'Candidate SHA256 mismatch'
    }
    $feed=[IO.File]::ReadAllText((Join-Path $candidate 'stable.yml'))
    foreach ($key in @('version','path','sha512')) {
        $rows=[regex]::Matches($feed,('(?m)^'+$key+':\s*(\S+)\s*$'))
        Require ($rows.Count -eq 1) 'Missing or duplicate feed field'
        $value=$rows[0].Groups[1].Value
        if ($key -eq 'version') { Require ($value -ceq $newVersion) 'Wrong feed version' }
        if ($key -eq 'path') { Require ($value -ceq $baseName) 'Wrong feed file' }
        if ($key -eq 'sha512') { Require ((Hash512 $newFile) -ceq $value) 'Candidate SHA512 mismatch' }
    }
    $script:report.receipt=$receipt
    $script:report.stage='verify-old'
    $script:report.oldSource='artifact-51370176891'
    if (!(Test-Path -LiteralPath $oldFile -PathType Leaf)) {
        Require (@(Get-ChildItem -LiteralPath (Split-Path $oldFile) -Recurse -Filter '*.exe' -ErrorAction SilentlyContinue).Count -eq 0) 'Ambiguous old package'
        [void][IO.Directory]::CreateDirectory((Split-Path $oldFile))
        $script:report.oldSource='fixed-public-archive'
        Invoke-WebRequest -Uri 'https://d.qinglion.com/qingclaw/stable/desktop/qingclaw-0.3.0-rc.5-windows-x64.exe' -MaximumRedirection 0 -OutFile $oldFile
    }
    Require ((Get-Item -LiteralPath $oldFile).Length -eq 329493976 -and (Hash512 $oldFile) -ceq $oldDigest) 'Old package differs from archived stable feed'
    $script:report.oldSha512=$oldDigest
    $script:report.stage='verify-signatures'
    $script:report.oldSigner=Check-Signature $oldFile
    $script:report.newSigner=Check-Signature $newFile
    $script:report.publisher=$publisher
}
function Invoke-InstalledProcess([string]$File,[string]$Arguments,[string]$JournalPath='') {
    $spec=[Diagnostics.ProcessStartInfo]::new()
    $spec.FileName=$File
    $spec.WorkingDirectory=Split-Path -LiteralPath $File
    $spec.Arguments=$Arguments
    $spec.UseShellExecute=$false
    $spec.Environment.Clear()
    foreach ($k in @('SystemRoot','WINDIR','SystemDrive','ComSpec','PATHEXT','Path','ProgramData','APPDATA','LOCALAPPDATA','TEMP','TMP','PUBLIC','USERNAME','USERDOMAIN','HOMEDRIVE','HOMEPATH','USERPROFILE','ProgramFiles','ProgramFiles(x86)','ProgramW6432','CommonProgramFiles','CommonProgramFiles(x86)','CommonProgramW6432','ALLUSERSPROFILE','PROCESSOR_ARCHITECTURE','NUMBER_OF_PROCESSORS','OS')) {
        $value=[Environment]::GetEnvironmentVariable($k)
        if ($value) { $spec.Environment[$k]=$value }
    }
    $spec.Environment['DSH_TELEMETRY_DISABLED']='1'
    $spec.Environment['QINGCLAW_AUTO_DIAGNOSTICS']='0'
    $spec.Environment['NO_PROXY']='localhost,127.0.0.1,::1'
    $spec.Environment['HTTP_PROXY']='http://127.0.0.1:1'
    $spec.Environment['HTTPS_PROXY']='http://127.0.0.1:1'
    if ($JournalPath) { $spec.Environment['DSH_DESKTOP_UPDATE_JOURNAL_DIR']=$JournalPath }
    return [Diagnostics.Process]::Start($spec)
}
function Install-Silent([string]$Path,[string]$Flags) {
    $p=Invoke-InstalledProcess $Path $Flags
    Require ($p.WaitForExit(300000) -and $p.ExitCode -eq 0) 'NSIS failed or timed out'
}
# Match session-persistence-jsonl/src/format.ts projectKey. Each UTF-16
# code unit is encoded independently, including each half of a surrogate pair.
function Get-SessionProjectKey([string]$Cwd) {
    $slug=''
    $separator=$false
    foreach ($c in $Cwd.ToCharArray()) {
        if ($c -in @('/','\',':')) {
            if (!$separator) { $slug+='-' }
            $separator=$true
        } else {
            if ($c -cmatch '^[A-Za-z0-9._-]$') { $slug+=$c }
            else { $slug+='~'+([int]$c).ToString('X4') }
            $separator=$false
        }
    }
    $slug=$slug.TrimStart('-')
    if (!$slug) { $slug='root' }
    return '--'+$slug.Substring(0,[Math]::Min(251,$slug.Length))+'--'
}
# Native Node 24 codec. First frame must contain the header line only.
# Pipe synthetic bytes through stdin. No project names or message text in arguments.
function Convert-SessionFrames([byte[]]$Bytes,[ValidateSet('encode','decode')][string]$Mode) {
    $codec=@'
const {readFileSync}=require('node:fs')
const {constants,zstdCompressSync,zstdDecompressSync}=require('node:zlib')
const input=Buffer.from(readFileSync(0,'utf8').trim(),'base64')
const frame=b=>zstdCompressSync(b,{params:{[constants.ZSTD_c_checksumFlag]:1}})
let output
if (process.argv[1]==='encode') {
  const pos=input.indexOf(10)+1
  if (pos<2 || pos>=input.length || input.at(-1)!==10) throw Error('Invalid synthetic framing')
  const header=input.subarray(0,pos), body=input.subarray(pos)
  const first=frame(header), second=frame(body)
  if (!zstdDecompressSync(first).equals(header) || !zstdDecompressSync(second).equals(body)) throw Error('Frame verification failed')
  output=Buffer.concat([first,second])
} else {
  output=zstdDecompressSync(input)
}
process.stdout.write(output.toString('base64'))
'@
    $result=[Convert]::ToBase64String($Bytes) | & node --input-type=commonjs -e $codec $Mode 2>$null
    Require ($LASTEXITCODE -eq 0 -and $result) 'Zstandard session conversion failed'
    return ,([Convert]::FromBase64String($result))
}
function Test-SyntheticSessions([string]$Step,$Legacy) {
    $script:report.stage='sessions-'+$Step
    $templates=Join-Path $PSScriptRoot 'sessions'
    if (Test-Path -LiteralPath (Join-Path $templates 'templates') -PathType Container) {
        $templates=Join-Path $templates 'templates'
    }
    $summary=[ordered]@{count=0;prefixMatches=0;messageMatches=0;passed=$false}
    $script:report['sessions'+$Step]=$summary
    $seen=[Collections.Generic.HashSet[string]]::new()
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    foreach ($row in $Legacy.tables.workspaces.Values) {
        $dir=[IO.Path]::GetFileName($row.path)
        Require ($dir -cin @('草拟-副本','案件📁','案卷 A') -and $row.path -ceq (Join-Path $project $dir)) 'Unexpected synthetic workspace'
        $projectKey=Get-SessionProjectKey $row.path
        $escaped=ConvertTo-Json -Compress -InputObject $row.path
        foreach ($sid in $row.sessionIds) {
            Require ($sid -cmatch '^sess-[0-2]-[0-2]$' -and $seen.Add($sid)) 'Unexpected synthetic session identity'
            $name=Join-Path $sid 'session.v4.jsonl'
            $raw=[IO.File]::ReadAllText((Join-Path $templates $name),$utf8)
            # Replace the entire quoted cwd, including the final slash in the template.
            $raw=$raw.Replace(('"@@ROOT@@/'+$dir+'"'),$escaped)
            Require (!$raw.Contains('@@ROOT@@')) 'Unresolved path in session template'
            $raw=($raw -replace '\r\n?',([string][char]10)).TrimEnd([char]10)+[char]10
            $lines=@($raw -split '\r?\n' | Where-Object { $_.Length -gt 0 })
            Require ($lines.Count -eq 4) 'Unexpected template row count'
            $header=ConvertFrom-Json -InputObject $lines[0] -AsHashtable
            $message=ConvertFrom-Json -InputObject $lines[2] -AsHashtable
            Require ($header.type -ceq 'session' -and $header.version -eq 4 -and $header.id -ceq $sid -and $header.cwd -ceq $row.path -and
                     $message.type -ceq 'user/message' -and $message.data.role -ceq 'user' -and $message.data.id -and
                     $message.data.content.Count -eq 1 -and $message.data.content[0].type -ceq 'text' -and
                     $message.data.content[0].text -ceq ('升级测试 · '+$sid)) 'Unexpected synthetic session content'
            $file=Join-Path (Join-Path (Join-Path $dshRoot 'sessions') $projectKey) ($name+'.zstd')
            $expected=Convert-SessionFrames ($utf8.GetBytes($raw)) 'encode'
            if ($Step -ceq 'Seeded') {
                $folder=[IO.Path]::GetDirectoryName($file)
                Require (!(Test-Path -LiteralPath $folder)) 'Existing session folder in fresh fixture'
                [void][IO.Directory]::CreateDirectory($folder)
                $stream=[IO.File]::Open($file,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
                try { $stream.Write($expected,0,$expected.Length); $stream.Flush($true) }
                finally { $stream.Dispose() }
            }
            $actual=[IO.File]::ReadAllBytes($file)
            $prefix=$actual.Length -ge $expected.Length -and
                [Convert]::ToBase64String($actual,0,$expected.Length) -ceq [Convert]::ToBase64String($expected)
            if ($Step -cne 'AfterLaunch') {
                Require ($prefix -and $actual.Length -eq $expected.Length) 'Session bytes changed before launch'
            }
            $plaintext=Convert-SessionFrames $actual 'decode'
            $events=@($utf8.GetString($plaintext) -split '\r?\n' | Where-Object { $_.Length -gt 0 })
            $meta=ConvertFrom-Json -InputObject $events[0] -AsHashtable
            Require ($meta.type -ceq 'session' -and $meta.version -eq 4 -and $meta.id -ceq $sid -and $meta.cwd -ceq $row.path) 'Session header mismatch'
            $found=$false
            foreach ($line in $events) {
                $event=ConvertFrom-Json -InputObject $line -AsHashtable
                if ($event.type -ceq 'user/message' -and $event.data.id -ceq $message.data.id -and $event.data.role -ceq 'user' -and
                    $event.data.content.Count -eq 1 -and $event.data.content[0].type -ceq 'text' -and
                    $event.data.content[0].text -ceq $message.data.content[0].text) { $found=$true; break }
            }
            Require $found 'Expected original user message not found'
            if ($prefix) { $summary.prefixMatches++ }
            $summary.messageMatches++
            $summary.count++
        }
    }
    Require ($seen.Count -eq 9 -and $summary.count -eq 9 -and $summary.messageMatches -eq 9) 'Expected nine original session messages'
    $summary.passed=$true
}
function Write-Fixture {
    [void][IO.Directory]::CreateDirectory($store)
    $hashes=@{}
    $fixtureRoot=Join-Path $PSScriptRoot 'fixtures'
    $dirs=@('草拟-副本','案件📁','案卷 A','未加入的项目')
    foreach ($dir in $dirs) { [void][IO.Directory]::CreateDirectory((Join-Path $project $dir)) }
    foreach ($unit in @('workspace','schedule')) {
        $raw=[IO.File]::ReadAllText((Join-Path $fixtureRoot ($unit+'.json')))
        foreach ($dir in $dirs) {
            $escaped=ConvertTo-Json -Compress -InputObject (Join-Path $project $dir)
            $raw=$raw.Replace(('"@@ROOT@@/'+$dir+'"'),$escaped)
        }
        Require (!$raw.Contains('@@ROOT@@')) 'Unresolved path in fixture'
        $file=Join-Path $store ($unit+'.json')
        [IO.File]::WriteAllText($file,$raw,[Text.UTF8Encoding]::new($false))
        $data=Read-JsonFile $file
        Require ($data.unit.version -eq 2 -and $data.unit.name -ceq $unit) 'Unexpected fixture version'
        if ($unit -eq 'schedule') {
            Require ($data.tables.tasks.Count -eq 4) 'Wrong fixture task count'
            foreach ($task in $data.tables.tasks.Values) {
                Require (([datetimeoffset]$task.record.scheduledAt).Year -eq 2099 -and $task.record.prompt -cmatch '^synthetic [0-3]$') 'Unexpected scheduled fixture'
            }
        } else {
            Require ($data.tables.workspaces.Count -eq 3) 'Wrong fixture workspace count'
        }
        $hashes[$unit]=Hash256 $file
    }
    [IO.File]::WriteAllText($sentinel,[guid]::NewGuid().ToString())
    Test-SyntheticSessions 'Seeded' (Read-JsonFile (Join-Path $store 'workspace.json'))
    $hashes.marker=Hash256 $sentinel
    return $hashes
}
function Check-Migration($Hashes) {
    $script:report.stage='verify-marker'
    Require ((Hash256 $sentinel) -ceq $Hashes.marker) 'Changed marker'
    $script:report.markerPreserved=$true
    $before=@{}
    foreach ($unit in @('workspace','schedule')) {
        $script:report.stage='verify-backup-'+$unit
        $file=Join-Path $copyDir ($unit+'-'+$Hashes[$unit]+'.json')
        $match=(Test-Path -LiteralPath $file -PathType Leaf) -and ((Hash256 $file) -ceq $Hashes[$unit])
        $script:report[$unit+'BackupExact']=$match
        if ($match) { $before[$unit]=Read-JsonFile $file }
    }
    Require ($before.Count -eq 2) 'Missing or changed pre-migration backup'
    Test-SyntheticSessions 'AfterLaunch' $before.workspace
    $script:report.stage='check-workspace'
    $current=Read-JsonFile (Join-Path $store 'workspace.json')
    Require ($current.unit.name -ceq 'workspace' -and $current.unit.version -eq 3) 'Workspace migration missing'
    foreach ($key in @('workspaceIds','pinnedSessionIds','archivedSessionIds')) {
        Require (($current.global[$key] -join ',') -ceq ($before.workspace.global[$key] -join ',')) 'Workspace order, pins or archive changed'
    }
    $byDir=@{}
    $n=0
    foreach ($id in $before.workspace.global.workspaceIds) {
        $initial=$before.workspace.tables.workspaces[$id]
        $row=$current.tables.workspaces[$id]
        Require ($row.title -ceq $initial.title -and ($row.sessionIds -join ',') -ceq ($initial.sessionIds -join ',')) 'Workspace or session mapping changed'
        $n+=$row.sessionIds.Count
        $resource=$current.tables.environments[$row.defaultEnvironmentId].resources[0]
        Require ($resource.kind -ceq 'dir' -and $resource.path -ieq $initial.path) 'Workspace directory changed'
        $byDir[$initial.path]=$id
    }
    Require ($byDir.Count -eq 3 -and $n -eq 9) 'Workspace or session count mismatch'
    $script:report.workspaceCount=$byDir.Count
    $script:report.sessionReferences=$n
    $script:report.orderPinsArchivePreserved=$true
    $script:report.stage='check-schedule'
    $current=Read-JsonFile (Join-Path $store 'schedule.json')
    Require ($current.unit.name -ceq 'schedule' -and $current.unit.version -in @(2,3) -and $current.tables.tasks.Count -eq 4) 'Schedule store missing'
    $script:report.scheduleVersion=$current.unit.version
    $converted=0
    foreach ($id in $before.schedule.tables.tasks.Keys) {
        $initial=$before.schedule.tables.tasks[$id]
        $row=$current.tables.tasks[$id]
        Require ($row.status -ceq $initial.status -and $row.target.kind -ceq $initial.target.kind -and
                 $row.target.sessionId -ceq $initial.target.sessionId -and
                 $row.target.create.agentPreset -ceq $initial.target.create.agentPreset) 'Changed task status, kind or session target'
        foreach ($key in @('id','kind','title','prompt','rrule','scheduledAt')) {
            Require ($row.record[$key] -ceq $initial.record[$key]) 'Changed task record'
        }
        $dir=$initial.target.create.cwd
        if ($dir) {
            if ($row.target.create.destination) {
                $dest=$row.target.create.destination
                Require ($byDir.ContainsKey($dir) -and $dest.kind -ceq 'workspace' -and $dest.workspaceId -ceq $byDir[$dir]) 'Misrouted scheduled task'
                $converted++
            } else {
                Require ($row.target.create.cwd -ieq $dir) 'Changed scheduled directory'
            }
        }
    }
    $script:report.taskCount=4
    $script:report.tasksConverted=$converted
    $script:report.scheduleMigrationComplete=($current.unit.version -eq 3 -and $converted -eq 2)
    if ($current.unit.version -eq 2) {
        Require ((Hash256 (Join-Path $store 'schedule.json')) -ceq $Hashes.schedule) 'Unmigrated schedule changed'
    }
}
function Install-Test {
    $script:report.stage='install-old'
    Require (@(Registrations).Count -eq 0 -and !(Test-Path -LiteralPath $qcData)) 'Runner is not clean'
    Install-Silent $oldFile '/S'
    $exe=Installed $oldVersion
    Require ((Check-Signature $exe) -ceq (Check-Signature $oldFile)) 'Old signer differs from installer'
    $script:report.oldInstalled=$oldVersion
}
function Upgrade-Test {
    $script:report.stage='seed'
    $exe=Installed $oldVersion
    Require (@(Get-Process -Name '青狮龙虾' -ErrorAction SilentlyContinue).Count -eq 0) 'Application still active after old launch'
    Require (!(Test-Path -LiteralPath $copyDir)) 'Unexpected prior backup on disposable runner'
    $hashes=Write-Fixture
    $script:report.before=$hashes
    $script:report.stage='upgrade'
    Install-Silent $newFile '--updated /S'
    $updated=Installed $newVersion
    Require ($updated -ieq $exe -and (Check-Signature $exe) -ceq (Check-Signature $newFile)) 'Install location or new signer mismatch'
    $script:report.installed=$newVersion
    $script:report.sameLocation=$true
    foreach ($unit in @('workspace','schedule')) {
        Require ((Hash256 (Join-Path $store ($unit+'.json'))) -ceq $hashes[$unit]) 'Installer changed legacy fixture'
    }
    Require ((Hash256 $sentinel) -ceq $hashes.marker) 'Installer changed marker'
    Test-SyntheticSessions 'AfterInstall' (Read-JsonFile (Join-Path $store 'workspace.json'))
    $script:report.legacyBytesPreserved=$true
}
function Launch-Test([bool]$New) {
    $version=if ($New) { $newVersion } else { $oldVersion }
    $exe=Installed $version
    $script:report.stage='launch'
    $logPath=Join-Path $journal $Phase
    $flags=if ($New) { '--updated' } else { '' }
    $p=Invoke-InstalledProcess $exe $flags $logPath
    $script:report.visibleWindow=$false
    $script:report.workspaceReady=$false
    $script:report.workspaceFailed=$false
    $script:report.journalStarted=$false
    $watch=[Diagnostics.Stopwatch]::StartNew()
    try {
        while ($watch.Elapsed.TotalSeconds -lt 150 -and !$p.HasExited) {
            $p.Refresh()
            if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $script:report.visibleWindow=$true }
            foreach ($log in @(Get-ChildItem -LiteralPath $logPath -File -Filter '*.jsonl' -ErrorAction SilentlyContinue)) {
                foreach ($line in [IO.File]::ReadAllLines($log.FullName)) {
                    try { $row=ConvertFrom-Json -InputObject $line } catch { continue }
                    if ($row.pid -ne $p.Id -or $row.version -cne $version) { continue }
                    if ($row.event -ceq 'started') { $script:report.journalStarted=$true }
                    if ($row.event -ceq 'workspace-ready') { $script:report.workspaceReady=$true }
                    if ($row.event -ceq 'workspace-failed') { $script:report.workspaceFailed=$true }
                }
            }
            if ($script:report.workspaceFailed -or ($script:report.workspaceReady -and $script:report.visibleWindow)) { break }
            Start-Sleep -Milliseconds 500
        }
        $script:report.waitMs=$watch.ElapsedMilliseconds
        if ($script:report.workspaceReady) { Start-Sleep -Seconds 5 }
        $script:report.survived=!$p.HasExited
        if ($New) {
            $initial=Read-JsonFile (Join-Path $tempRoot 'Upgrade.json')
            Check-Migration $initial.before
        }
        $script:report.stage='check-launch'
        Require ($script:report.journalStarted -and $script:report.workspaceReady -and !$script:report.workspaceFailed -and $script:report.survived -and $script:report.visibleWindow) 'Window and readiness not both observed'
    } finally {
        if (!$p.HasExited) {
            [void]$p.CloseMainWindow()
            $script:report.exitedOnClose=$p.WaitForExit(12000)
            if (!$script:report.exitedOnClose) { $p.Kill($true); [void]$p.WaitForExit(15000) }
        }
        for ($i=0;$i -lt 40;$i++) {
            if (@(Get-Process -Name '青狮龙虾' -ErrorAction SilentlyContinue).Count -eq 0) { break }
            Start-Sleep -Milliseconds 500
        }
        $script:report.processesExited=(@(Get-Process -Name '青狮龙虾' -ErrorAction SilentlyContinue).Count -eq 0)
        Require $script:report.processesExited 'Disposable application did not stop'
    }
}
# Reuse the repository's Windows test launcher (verify/windows-restart-1217).
# Only lower this worker's own privileges. No password, other user, or login session.
function Set-StandardWorker {
    Require (!$admin) 'Worker must not be an administrator'
# Record enabled administrator membership and the mandatory integrity level separately.
if (-not ('RestartProbe.Privileges' -as [type])) {
    Add-Type -Namespace RestartProbe -Name Privileges -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool OpenProcessToken(System.IntPtr process, uint access, out Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token);
[System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError=true)]
public static extern bool GetTokenInformation(Microsoft.Win32.SafeHandles.SafeAccessTokenHandle token, int type, System.IntPtr buffer, int length, out int needed);
'@
}
function Get-ProcessIntegrity([int]$ProcessId) {
    $process = Get-Process -Id $ProcessId
    $token = $null
    $buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal(256)
    try {
        $size = 0
        # After dropping our own integrity, reopening this process with full access can fail.
        $handle = if ($ProcessId -eq $PID) { [IntPtr]::new(-1) } else { $process.Handle }
        if (![RestartProbe.Privileges]::OpenProcessToken($handle, 8, [ref]$token)) { throw 'Cannot query integrity' }
        if (![RestartProbe.Privileges]::GetTokenInformation($token, 25, $buffer, 256, [ref]$size)) { throw 'Cannot read integrity label' }
        $sid = [Security.Principal.SecurityIdentifier]::new([Runtime.InteropServices.Marshal]::ReadIntPtr($buffer))
        if ($sid.Value -notmatch '^S-1-16-(\d+)$') { throw 'Unexpected integrity label' }
        return [int]$Matches[1]
    } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer)
        if ($token) { $token.Dispose() }
        $process.Dispose()
    }
}
$originalIntegrity = Get-ProcessIntegrity $PID
if ($originalIntegrity -gt 8192) {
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
    $script:report.integrity=Get-ProcessIntegrity $PID
    Require ($script:report.integrity -eq 8192) 'Expected medium integrity'
    $script:report.nonAdmin=$true
}
function Invoke-Worker([string]$Name,[int]$TimeoutSeconds) {
    $script:report.stage=$Name
    $file=Join-Path $tempRoot ($Name+'.json')
    Require (!(Test-Path -LiteralPath $file)) 'Existing result from another worker'
    $pi=[Diagnostics.ProcessStartInfo]::new()
    $pi.FileName=Join-Path $env:SystemRoot 'System32\runas.exe'
    $pi.UseShellExecute=$false
    $pi.ArgumentList.Add('/trustlevel:0x20000')
    $pi.ArgumentList.Add(('pwsh.exe -NoLogo -NoProfile -NonInteractive -File "{0}" -Phase {1}' -f $PSCommandPath,$Name))
    $launcher=[Diagnostics.Process]::Start($pi)
    Require ($launcher.WaitForExit(30000) -and $launcher.ExitCode -eq 0) 'Could not start standard-user worker'
    $deadline=[datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while (!(Test-Path -LiteralPath $file)) {
        Require ([datetime]::UtcNow -lt $deadline) 'No worker result before timeout'
        Start-Sleep -Milliseconds 400
    }
    $r=Read-JsonFile $file
    $script:report[$Name]=$r
    Require ($r.phase -ceq $Name -and $r.nonAdmin -and $r.integrity -eq 8192) 'Worker did not confirm ordinary-user execution'
    # A missing desktop surface must not obscure the independent install/data checks.
    if (!$r.passed -and $Name -eq 'OldBoot' -and $r.processesExited) { return }
    Require $r.passed 'Worker reported a failed check'
}
function Protect-Paths([string[]]$Paths) {
    foreach ($path in $Paths) {
        if (!$script:blocked.Add($path)) { continue }
        $id='QC-accept-'+[guid]::NewGuid().ToString()
        [void](New-NetFirewallRule -Name $id -DisplayName $id -Program $path -Action Block -Direction Outbound -Profile Any -Enabled True -ErrorAction Stop)
        $script:rules.Add($id)
        $active=Get-NetFirewallRule -PolicyStore ActiveStore -Name $id -ErrorAction Stop
        Require ($active.Enabled -eq 'True' -and $active.Action -eq 'Block') 'Outbound isolation not applied'
    }
}
function Protect-App([string]$Version) {
    $script:report.stage='isolate-'+$Version
    $exe=Installed $Version
    $files=@(Get-ChildItem -LiteralPath (Split-Path -LiteralPath $exe) -Filter '*.exe' -File -Recurse | ForEach-Object FullName)
    Require ($files -contains $exe) 'Application not present in isolated list'
    Protect-Paths $files
    $script:report.isolatedPrograms=$script:blocked.Count
}
if ($Phase -ne 'Controller') {
    $output=Join-Path $tempRoot ($Phase+'.json')
    try {
        $report.stage='restricted-launch'
        Set-StandardWorker
        switch ($Phase) {
            'Install' { Install-Test }
            'OldBoot' { Launch-Test $false }
            'Upgrade' { Upgrade-Test }
            'Boot' { Launch-Test $true }
        }
        $report.passed=$true
    } catch {
        $report.errorType=$_.Exception.GetType().Name
        $report.line=$_.InvocationInfo.ScriptLineNumber
    } finally {
        Write-JsonFile $report ($output+'.tmp')
        [IO.File]::Move(($output+'.tmp'),$output)
    }
    if (!$report.passed) { exit 1 }
    exit 0
}
$rules=[Collections.Generic.List[string]]::new()
$blocked=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
[void][IO.Directory]::CreateDirectory($evidence)
try {
    Require ($admin -and !(Test-Path -LiteralPath $tempRoot)) 'Expected fresh hosted runner controller'
    [void][IO.Directory]::CreateDirectory($tempRoot)
    Verify-Payloads
    $report.stage='firewall'
    $profiles=@(Get-NetFirewallProfile -PolicyStore ActiveStore)
    Require ($profiles.Count -gt 0 -and @($profiles | Where-Object { $_.Enabled -ne 'True' }).Count -eq 0) 'Expected enabled Windows firewall'
    Protect-Paths @($oldFile,$newFile)
    Invoke-Worker 'Install' 390
    Protect-App $oldVersion
    Invoke-Worker 'OldBoot' 250
    Invoke-Worker 'Upgrade' 390
    Protect-App $newVersion
    $report.stage='verify-installed-archive'
    $installedExe=Installed $newVersion
    $resources=Join-Path (Split-Path -LiteralPath $installedExe) 'resources'
    $identity=(& node (Join-Path $PSScriptRoot 'inspect.mjs') $resources win-x64)
    Require ($LASTEXITCODE -eq 0) 'Installed application verification failed'
    $report.installed=ConvertFrom-Json -AsHashtable -InputObject $identity
    Require ($report.installed.sha256 -ceq $expectedBuild.ocr) 'Installed OCR plugin mismatch'
    Write-Host ('Verified installed OCR plugin ' + $report.installed.sha256)
    Invoke-Worker 'Boot' 250
    $report.stage='final'
    Require $report.OldBoot.passed 'Old desktop did not meet its launch checks'
    $report.passed=$true
} catch {
    $report.errorType=$_.Exception.GetType().Name
    $report.line=$_.InvocationInfo.ScriptLineNumber
} finally {
    # Never remove the outbound protection while a test application may still be alive.
    if ($report.passed -and $report.Boot.processesExited) {
        foreach ($id in $rules) { Remove-NetFirewallRule -Name $id -ErrorAction SilentlyContinue }
    }
    Write-JsonFile $report (Join-Path $evidence 'result.json')
    Write-Host ('QingClaw offline acceptance, stage={0} passed={1}' -f $report.stage,$report.passed)
}
if (!$report.passed) { exit 1 }
