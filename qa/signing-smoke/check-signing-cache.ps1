param([Parameter(Mandatory)][string]$DesktopPath)
$ErrorActionPreference='Stop'
$area=Join-Path $env:RUNNER_TEMP ('integrity-qa-'+[guid]::NewGuid().ToString('N'))
$fixture=Join-Path $area runtime
$pristine=Join-Path $area pristine
$cache=Join-Path $area cache
New-Item -ItemType Directory $fixture,$pristine,$cache | Out-Null
$src=Join-Path $area 'fixture.dll'
Add-Type -TypeDefinition 'public static class QACacheFixture {public static int Value() {return 1;}}' -OutputAssembly $src
$bytes=[IO.File]::ReadAllBytes($src)
$stamp=[BitConverter]::ToInt32($bytes,0x3c)+8
foreach ($i in 1..101) {
  [Array]::Copy([BitConverter]::GetBytes($i),0,$bytes,$stamp,4)
  [IO.File]::WriteAllBytes((Join-Path $fixture "$i.dll"),$bytes)
}
Copy-Item (Join-Path $fixture '42.dll') (Join-Path $fixture 'repeated.node')
Copy-Item "$env:SystemRoot/System32/where.exe" (Join-Path $fixture 'existing.exe')
$preserved=(Get-FileHash (Join-Path $fixture 'existing.exe')).Hash
Copy-Item "$fixture/*" $pristine
$tool=Join-Path $env:GITHUB_WORKSPACE 'scripts/qingclaw/windows-runtime-signing.mjs'
$argsForStage=@('--desktop',$DesktopPath,'--runtime',$fixture,'--thumbprint',$env:QA_THUMB,'--cache',$cache)
$work=Join-Path $area first
& node $tool plan @argsForStage --work $work
if ($LASTEXITCODE) {throw 'First runtime plan failed'}
$plan=Get-Content (Join-Path $work 'plan.json') -Raw | ConvertFrom-Json
$s=$plan.summary
if ($s.unsignedCopies -ne 102 -or $s.uniqueUnsigned -ne 101 -or $s.preserved -ne 1 -or $s.cacheHits -ne 0 -or $s.signaturesRequested -ne 101) {throw "Unexpected initial plan: $($s|ConvertTo-Json -Compress)"}
if ($s.batches.Count -ne 2 -or $s.batches[0].count -ne 100 -or $s.batches[1].count -ne 1) {throw 'Expected batches of 100 and 1'}
foreach ($batch in $plan.batches) {
  $inDir=Join-Path $work "input/$batch"
  $outDir=Join-Path $work "output/$batch"
  New-Item -ItemType Directory $outDir | Out-Null
  Copy-Item "$inDir/*" $outDir
  $files=@(Get-ChildItem $outDir -File | ForEach-Object {$_.FullName})
  & $env:QA_PYTHON $env:QA_TSA_SCRIPT $env:QA_OPENSSL $env:QA_TS_AREA @files 2>&1 | Out-File -Append "$area/fixture-sign.log"
  if ($LASTEXITCODE) {Get-Content "$area/fixture-sign.log" -Tail 20; throw "Local signature failed: $batch"}
  & node $tool checkpoint @argsForStage --work $work --batch $batch
  if ($LASTEXITCODE) {throw "Checkpoint failed: $batch"}
}
& node $tool apply @argsForStage --work $work
if ($LASTEXITCODE) {throw 'First runtime application failed'}
if ((Get-FileHash (Join-Path $fixture '42.dll')).Hash -ne (Get-FileHash (Join-Path $fixture 'repeated.node')).Hash) {throw 'Deduplicated copies diverged'}
if ((Get-FileHash (Join-Path $fixture 'existing.exe')).Hash -ne $preserved) {throw 'Vendor signature changed'}
Copy-Item "$pristine/*" $fixture -Force
$work=Join-Path $area replay
& node $tool plan @argsForStage --work $work
if ($LASTEXITCODE) {throw 'Cache replay plan failed'}
$s=(Get-Content (Join-Path $work 'plan.json') -Raw|ConvertFrom-Json).summary
if ($s.cacheHits -ne 101 -or $s.signaturesRequested -ne 0 -or $s.batches.Count -ne 0) {throw 'Cached inputs requested fresh signatures'}
& node $tool apply @argsForStage --work $work
if ($LASTEXITCODE) {throw 'Cache-only application failed'}
Write-Host 'PASS: 102 unsigned copies, 101 unique hashes, 100+1 split, preserved vendor signature, 101 cache hits on a pristine second build, zero new signatures'
