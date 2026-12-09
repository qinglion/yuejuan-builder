$ErrorActionPreference='Stop'
$items=Get-Content -LiteralPath pe-raw.json -Raw | ConvertFrom-Json
$known=@{}
$i=0
foreach ($item in $items) {
  $key=$item.sha256+'|'+$item.extension
  if (!$known.ContainsKey($key)) {
    $i++
    $src=$item.actual
    if ($src.Length -gt 235) {
      $short="C:/qa/sign$i$([IO.Path]::GetExtension($src))"
      Copy-Item -LiteralPath $src -Destination $short
      $src=$short
    }
    $sig=Get-AuthenticodeSignature -LiteralPath $src
    $known[$key]=[PSCustomObject]@{status=$sig.Status.ToString();type=$sig.SignatureType.ToString();publisher=$sig.SignerCertificate.Subject;timestamp=[bool]$sig.TimeStamperCertificate}
  }
  $item | Add-Member -NotePropertyName signature -NotePropertyValue $known[$key]
  $item.PSObject.Properties.Remove('actual')
}
$items | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 pe-inventory.json
function Measure-Group($group) {
  $unique=@($group | Sort-Object -Property sha256 -Unique)
  $largest=$group | Sort-Object -Property size -Descending | Select-Object -First 1 -Property path,size
  return [ordered]@{count=@($group).Count;unique=$unique.Count;bytes=[long](($group|Measure-Object size -Sum).Sum);uniqueBytes=[long](($unique|Measure-Object size -Sum).Sum);largest=$largest}
}
$summary=[ordered]@{}
foreach ($part in @('runtime-all','runtime','runtime-asar-packed','installer-members','uninstaller-members','installer-exe')) {
  $rows=@($items|Where-Object {if($part -eq 'runtime-all') {$_.scope -like 'runtime*'} else {$_.scope -eq $part}})
  if (!$rows.Count) {continue}
  $statuses=[ordered]@{}
  foreach($category in $rows|Group-Object -Property {$_.signature.status}) {
    $extensions=[ordered]@{}
    foreach($e in $category.Group|Group-Object extension) {$extensions[$e.Name]=Measure-Group $e.Group}
    $stats=Measure-Group $category.Group
    $stats.extensions=$extensions
    $statuses[$category.Name]=$stats
  }
  $summary[$part]=[ordered]@{overall=Measure-Group $rows;byStatus=$statuses}
}
$summary | ConvertTo-Json -Depth 10 | Set-Content pe-summary.json
$summary | ConvertTo-Json -Depth 10
