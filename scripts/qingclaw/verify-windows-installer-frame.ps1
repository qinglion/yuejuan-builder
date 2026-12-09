# Verify the release artifacts without installing or running the package.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Installer,
  [Parameter(Mandatory)][string]$FrameLibrary,
  [Parameter(Mandatory)][string]$RuntimeDirectory,
  [Parameter(Mandatory)][string]$ExpectedPublisher
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-VerifiedSigner([string]$Path) {
  $signature = Get-AuthenticodeSignature -LiteralPath $Path
  if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or
      $null -eq $signature.SignerCertificate -or $null -eq $signature.TimeStamperCertificate) {
    throw "Expected a valid timestamped Authenticode signature on '$Path'; got $($signature.Status) ($($signature.SignatureType))."
  }
  $certificate = $signature.SignerCertificate
  $publisher = $certificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($publisher, $ExpectedPublisher)) {
    throw "Unexpected publisher '$publisher' on '$Path' (expected '$ExpectedPublisher')."
  }
  return $certificate
}

function Expand-InstallerMembers([string]$Archive, [string]$Destination, [string[]]$Members) {
  # Keep duplicate entries separately so the checks below cannot silently accept an overwritten copy.
  & $sevenZip x -y -aou "-o$Destination" -- $Archive @Members
  if ($LASTEXITCODE -ne 0) { throw "7-Zip failed to extract '$Archive' (exit $LASTEXITCODE)." }
}

function Assert-MatchingSigner([string]$Path) {
  $certificate = Get-VerifiedSigner $Path
  if ([Convert]::ToBase64String($certificate.RawData) -cne $expectedCertificate) {
    throw "Signing certificate of '$Path' differs from the prepared frame library."
  }
}

function Assert-EmbeddedFrame([string]$Root, [string]$Label) {
  $pluginDirectory = Join-Path $Root '$PLUGINSDIR'
  $path = Join-Path $pluginDirectory 'window-frame.dll'
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    throw "$Label is missing the expected NSIS member: $frameMember"
  }
  if (@(Get-ChildItem -LiteralPath $pluginDirectory -Filter '*.dll' -File).Count -ne 1) {
    throw "$Label contains ambiguous copies of '$frameMember'."
  }
  Assert-MatchingSigner $path
  $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
  if ($hash -cne $expectedHash) { throw "$Label embeds a different '$frameMember' ($hash)." }
  Write-Host "Verified $Label $frameMember SHA256 $hash"
}

$installerPath = (Resolve-Path -LiteralPath $Installer).ProviderPath
$framePath = (Resolve-Path -LiteralPath $FrameLibrary).ProviderPath
$referenceSigner = Get-VerifiedSigner $framePath
$expectedCertificate = [Convert]::ToBase64String($referenceSigner.RawData)
$updateCert = [Security.Cryptography.X509Certificates.X509Certificate]::CreateFromCertFile($env:QINGCLAW_SIGNING_CERT_FILE)
if ([Convert]::ToBase64String($updateCert.GetRawCertData()) -cne $expectedCertificate) {
  throw 'The configured updater certificate differs from the certificate that signed the frame library.'
}
$expectedHash = (Get-FileHash -LiteralPath $framePath -Algorithm SHA256).Hash
Assert-MatchingSigner $installerPath

$sevenZip = (Get-Command 7z.exe -CommandType Application).Source
$frameMember = '$PLUGINSDIR\window-frame.dll'
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$scratch = Join-Path $tempRoot ("qc-" + [guid]::NewGuid().ToString('N').Substring(0,12))
$null = New-Item -ItemType Directory -Path $scratch
try {
  $outer = Join-Path $scratch 'installer'
  # Pre-compressed media, when present, are stored as separate NSIS members.
  Expand-InstallerMembers $installerPath $outer @($frameMember, 'Uninstall *.exe', '$PLUGINSDIR\dsh-7za.exe',
    '$PLUGINSDIR\app-64.7z', 'resources', '$INSTDIR\resources')
  Assert-EmbeddedFrame $outer 'installer'

  $uninstallers = @(Get-ChildItem -LiteralPath $outer -Filter 'Uninstall *.exe' -File)
  if ($uninstallers.Count -ne 1) {
    throw "Expected one embedded NSIS uninstaller; found $($uninstallers.Count)."
  }
  $uninstaller = $uninstallers[0].FullName
  Assert-MatchingSigner $uninstaller
  $inner = Join-Path $scratch 'uninstaller'
  Expand-InstallerMembers $uninstaller $inner @($frameMember)
  Assert-EmbeddedFrame $inner 'uninstaller'
  $plugins = Join-Path $outer '$PLUGINSDIR'
  foreach ($member in @('dsh-7za', 'app-64')) {
    if (@(Get-ChildItem -LiteralPath $plugins -Filter "$member*" -File).Count -ne 1) {
      throw "Expected exactly one embedded $member in the installer."
    }
  }
  Assert-MatchingSigner (Join-Path $plugins 'dsh-7za.exe')
  $archive = Join-Path $plugins 'app-64.7z'
  $payload = Join-Path $scratch 'app'
  Expand-InstallerMembers $archive $payload @()
  Remove-Item -LiteralPath $archive
  Assert-MatchingSigner (Join-Path $payload 'resources/elevate.exe')
  node (Join-Path $PSScriptRoot 'verify-windows-payload.mjs') $RuntimeDirectory $payload $outer
  if ($LASTEXITCODE -ne 0) { throw 'The final Windows application payload failed verification.' }
  Write-Host "Verified installer and uninstaller publisher: $($referenceSigner.Subject)"
} finally {
  Remove-Item -LiteralPath $scratch -Recurse -Force
}
