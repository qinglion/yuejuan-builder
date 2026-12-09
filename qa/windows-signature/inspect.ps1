param([Parameter(Mandatory)][string]$Version)
$ErrorActionPreference = 'Stop'
$seven = (Get-Command 7z.exe).Source
$result = New-Item -ItemType Directory -Path audit-results
$work = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP 'signature-work')
$rows = [Collections.Generic.List[object]]::new()
$cache = @{}
function Inspect([string]$section, [string]$file, [string]$relative) {
    $digest = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    if (-not $cache.ContainsKey($digest)) {
        $sign = Get-AuthenticodeSignature -LiteralPath $file
        $cache[$digest] = [PSCustomObject]@{
            state = $sign.Status.ToString()
            type = $sign.SignatureType.ToString()
            signer = $sign.SignerCertificate.Subject
            timestamp = $sign.TimeStamperCertificate.Subject
        }
    }
    $sig = $cache[$digest]
    $rows.Add([PSCustomObject]@{
        section=$section; path=$relative; ext=[IO.Path]::GetExtension($relative).ToLowerInvariant()
        bytes=(Get-Item -LiteralPath $file).Length; sha256=$digest; status=$sig.state
        type=$sig.type; signer=$sig.signer; timestampSigner=$sig.timestamp
    })
}
function Scan([string]$section, [string]$root) {
    Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object Extension -in '.dll','.node','.exe' | ForEach-Object {
        Inspect $section $_.FullName ([IO.Path]::GetRelativePath($root, $_.FullName))
    }
}
$exe = (Get-ChildItem existing -Recurse -File -Filter '*.exe' | Select-Object -First 1).FullName
$feed = Get-Content (Get-ChildItem existing -Recurse -File -Filter 'stable.yml' | Select-Object -First 1).FullName -Raw
if ($feed -notmatch '(?m)^sha512:\s*([^\s]+)') { throw 'Feed has no SHA512' }
$hash = [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -Algorithm SHA512 -LiteralPath $exe).Hash))
if ($hash -cne $Matches[1]) { throw 'Artifact feed digest mismatch' }
Inspect 'outer' $exe ([IO.Path]::GetFileName($exe))
Write-Host ('Outer '+($rows[0] | ConvertTo-Json -Compress))
if($rows[0].status -ne 'Valid'){throw 'Invalid installer signature'}
$native = New-Item -ItemType Directory -Path (Join-Path $work 'nsis')
& $seven l -slt $exe > (Join-Path $result 'archive-list.txt')
& $seven x -y -aou "-o$native" $exe '-ir!*.dll' '-ir!*.node' '-ir!*.exe'
Write-Host "7z extractor exit $LASTEXITCODE"
$global:LASTEXITCODE=0
Scan 'nsis' $native.FullName
$transient = New-Item -ItemType Directory -Path (Join-Path $work 'observed')
$installer = Start-Process -FilePath $exe -ArgumentList '/S' -PassThru
$seen = @{}
$deadline = (Get-Date).AddMinutes(3)
do {
    foreach($dir in @(Get-ChildItem $env:TEMP -Filter 'ns*.tmp' -Directory -ErrorAction SilentlyContinue)) {
        $target = Join-Path $dir.FullName 'window-frame.dll'
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            try {
                $digest = (Get-FileHash -LiteralPath $target -Algorithm SHA256 -ErrorAction Stop).Hash
                if (-not $seen.ContainsKey($digest)) {
                    $copy = Join-Path $transient "$digest.dll"
                    Copy-Item -LiteralPath $target -Destination $copy -ErrorAction Stop
                    $seen[$digest] = $true
                    Inspect 'observed-installer-temp' $copy "$($dir.Name)/window-frame.dll"
                }
            } catch { Write-Verbose "Temporary file unavailable: $_" }
        }
    }
    if ((Get-Date) -gt $deadline) { throw 'Installer timed out' }
    Start-Sleep -Milliseconds 100
} until ($installer.HasExited)
if($installer.ExitCode -ne 0){throw "Install exited $($installer.ExitCode)"}
$reg = @(Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall | Get-ItemProperty | Where-Object { $_.DisplayName -match '青狮|QingClaw' })
if($reg.Count -ne 1 -or $reg[0].DisplayVersion -ne $Version){throw 'Unexpected installed version'}
$app = $reg[0].InstallLocation
Scan 'installed' $app
foreach ($uninstaller in @(Get-ChildItem $app -File -Filter 'Uninstall*.exe')) {
    $unpacked = New-Item -ItemType Directory -Path (Join-Path $work 'nsis-uninstaller')
    & $seven l -slt $uninstaller.FullName > (Join-Path $result 'uninstaller-list.txt')
    & $seven x -y -aou "-o$unpacked" $uninstaller.FullName '-ir!*.dll'
    Write-Host "Uninstaller 7z exit $LASTEXITCODE"
    $global:LASTEXITCODE=0
    Scan 'nsis-uninstaller' $unpacked.FullName
}
$asarRoot=Join-Path $work 'archives'
node qa/windows-signature/read-archives.cjs $app $asarRoot (Join-Path $result 'archive-members.json')
if($LASTEXITCODE -ne 0){throw 'Asar inventory failed'}
if(Test-Path $asarRoot){ Scan 'packed-asar' $asarRoot }
foreach ($archive in @(Get-ChildItem $app -Recurse -File | Where-Object Extension -in '.zip','.whl','.nupkg','.7z')) {
    $relative = [IO.Path]::GetRelativePath($app,$archive.FullName)
    $container = New-Item -ItemType Directory -Path (Join-Path $work ("container-"+[guid]::NewGuid().ToString()))
    & $seven l -slt $archive.FullName >> (Join-Path $result 'nested-archive-list.txt')
    if($LASTEXITCODE -ne 0){throw "Archive list failed: $relative"}
    & $seven x -y "-o$container" $archive.FullName '-ir!*.dll' '-ir!*.node' '-ir!*.exe'
    if($LASTEXITCODE -ne 0){throw "Archive extraction failed: $relative"}
    Scan "nested:$relative" $container.FullName
}
$rows | ConvertTo-Json -Depth 4 > (Join-Path $result 'signatures.json')
$report = [ordered]@{
    version=$Version
    groups=@($rows | Group-Object section,ext,status | ForEach-Object { @{ group=$_.Name; count=$_.Count } })
    target=@($rows | Where-Object { $_.path -match 'window-frame(?:_\d+)?\.dll$' })
    embeddedArchives=@(Get-ChildItem $app -File -Recurse | Where-Object Extension -in '.zip','.whl','.7z','.nupkg','.cat','.asar' | ForEach-Object { [IO.Path]::GetRelativePath($app,$_.FullName) })
}
$report | ConvertTo-Json -Depth 6 | Tee-Object -FilePath (Join-Path $result 'report.json')
if ($report.target.Count -eq 0) {throw 'No copy of window-frame.dll found'}
