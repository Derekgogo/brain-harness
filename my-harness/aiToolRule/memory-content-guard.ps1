[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$Path,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'

$fullPath = [IO.Path]::GetFullPath($Path)
if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
  Write-Output "[memory-content-guard] BLOCK reason=FILE_NOT_FOUND path=$fullPath"
  if ($Json) { '{"result":"BLOCK","reason":"FILE_NOT_FOUND"}' }
  exit 2
}

$text = [IO.File]::ReadAllText($fullPath)
$blocks = @()

if ($text -notmatch '(?m)核对日期[：:]\s*\d{4}-\d{2}-\d{2}') {
  $blocks += 'MISSING_VERIFIED_AT'
}
if ($text.Contains('待上线') -or $text.Contains('待验收') -or $text.Contains('待拍板')) {
  $blocks += 'STATUS_WORD'
}
if ($text.Contains('更新小节')) {
  $blocks += 'UPDATE_SECTION'
}
foreach ($line in ($text -split "`r?`n")) {
  if ([Text.Encoding]::UTF8.GetByteCount($line) -gt 4096) {
    $blocks += 'LINE_OVER_4KB'
    break
  }
}

if ($blocks.Count -gt 0) {
  $reason = $blocks -join ','
  Write-Output "[memory-content-guard] BLOCK reason=$reason path=$fullPath"
  if ($Json) { "{`"result`":`"BLOCK`",`"reason`":`"$reason`"}" }
  exit 2
}

Write-Output "[memory-content-guard] ALLOW reason=CONTENT_OK path=$fullPath"
if ($Json) { "{`"result`":`"ALLOW`",`"reason`":`"CONTENT_OK`"}" }
