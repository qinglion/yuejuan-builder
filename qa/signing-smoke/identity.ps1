$ErrorActionPreference='Stop'
$area=Join-Path $env:RUNNER_TEMP 'qa-timestamp'
New-Item -ItemType Directory $area | Out-Null
$openssl=Join-Path $env:ProgramFiles 'Git/usr/bin/openssl.exe'
if (!(Test-Path $openssl)) { $openssl=(Get-Command openssl.exe).Source }
$python=(Get-Command python.exe).Source
$tsaScript=Join-Path $PSScriptRoot 'tsa.py'
Write-Host 'Starting localhost timestamp authority'
$server=Start-Process -FilePath $python -ArgumentList @('-u',"`"$tsaScript`"","`"$openssl`"","`"$area`"") -RedirectStandardError "$area/tsa-stderr.log" -RedirectStandardOutput "$area/tsa-out.log" -PassThru -WindowStyle Hidden
for($i=0;$i -lt 45 -and !(Test-Path "$area/port");$i++){
  if($server.HasExited){Get-Content "$area/tsa-stderr.log"; throw "Local TSA startup failed"}
  Start-Sleep -Seconds 1
}
if(!(Test-Path "$area/port")){throw 'Local TSA did not become ready'}
Write-Host 'Adding the public test certificate to the machine trust store'
Import-Certificate -FilePath "$area/root.cer" -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
$cert=New-SelfSignedCertificate -Subject 'CN=QingClaw Installer QA, O=QingClaw QA, C=CN' -Type CodeSigningCert -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy NonExportable -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(2)
Export-Certificate -Cert $cert -FilePath "$area/signer.cer" | Out-Null
Write-Host 'Adding the public test certificate to the machine trust store'
$pem=[Security.Cryptography.PemEncoding]::WriteString('CERTIFICATE',$cert.RawData)
[IO.File]::WriteAllText("$area/signer.pem",$pem)
"QINGCLAW_SIGNING_CERT_FILE=$area/signer.pem" >> $env:GITHUB_ENV
Import-Certificate -FilePath "$area/signer.cer" -CertStoreLocation Cert:\LocalMachine\Root | Out-Null
$signtool=Get-ChildItem "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/signtool.exe" | Sort-Object FullName -Descending | Select-Object -First 1
if (!$signtool) {throw 'Windows SDK SignTool is missing'}
$tsa="http://127.0.0.1:$(Get-Content "$area/port")/"
"QA_TS_AREA=$area" >> $env:GITHUB_ENV
"QA_OPENSSL=$openssl" >> $env:GITHUB_ENV
"QA_PYTHON=$python" >> $env:GITHUB_ENV
"QA_TSA_SCRIPT=$tsaScript" >> $env:GITHUB_ENV
"QA_SIGNTOOL=$($signtool.FullName)" >> $env:GITHUB_ENV
"QA_THUMB=$($cert.Thumbprint)" >> $env:GITHUB_ENV
"QA_TSA=$tsa" >> $env:GITHUB_ENV
$proof="$area/check.dll"
Add-Type -TypeDefinition 'public static class LocalQaSignatureProbe { public static int Value() { return 1; } }' -OutputAssembly $proof
Write-Host 'Verifying the local code signing and timestamp certificate'
& $signtool.FullName sign /fd SHA256 /sha1 $cert.Thumbprint /tr $tsa /td SHA256 $proof
if ($LASTEXITCODE) {Get-Content "$area/tsa-stderr.log";throw 'Local signing and timestamp preflight failed'}
$s=Get-AuthenticodeSignature $proof
Write-Host "QA identity preflight: $($s.Status); $($s.SignerCertificate.Subject); $($s.TimeStamperCertificate.Subject)"
if ($s.Status -ne 'Valid' -or $s.SignerCertificate.Thumbprint -ne $cert.Thumbprint -or !$s.TimeStamperCertificate) {throw 'Untrusted QA identity'}
