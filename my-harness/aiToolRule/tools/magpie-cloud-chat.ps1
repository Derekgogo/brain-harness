<#
.SYNOPSIS
Independent Magpie cloud-model channel for analysis and patch drafting.

.DESCRIPTION
Uses the local Magpie HTTP gateway with a non-DeepSeek model. This channel is
read-only at the repository level and must not be presented as a DeepSeek
review or as WorkBuddy construction evidence.
#>
[CmdletBinding()]
param(
  [string]$Task = '',
  [string]$Model = 'auto/minimax-m3.1-flash',
  [switch]$Probe,
  [int]$TimeoutMs = 90000,
  [int]$MaxTokens = 2048,
  [string]$StateDir = '',
  [string]$ToolsDir = ''
)

$ErrorActionPreference = 'Stop'

$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { (Resolve-Path -LiteralPath $ToolsDir).Path } else { $scriptToolsDir }
$stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { [IO.Path]::GetFullPath($StateDir) } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { [IO.Path]::GetFullPath($env:AGENT_CHANNEL_STATE_DIR) } else { Join-Path $toolsDir 'channel-state' }

. (Join-Path $toolsDir 'channel-guard.ps1')

$channel = 'magpie-cloud'
$uri = if (-not [string]::IsNullOrWhiteSpace($env:AGENT_MAGPIE_CHAT_URL)) { [string]$env:AGENT_MAGPIE_CHAT_URL } else { 'http://127.0.0.1:3425/v1/chat/completions' }
$apiKey = if (-not [string]::IsNullOrWhiteSpace($env:MAGPIE_GATEWAY_KEY)) { [string]$env:MAGPIE_GATEWAY_KEY } else { 'local' }

function Write-Marker {
  param([string]$Status, [string]$Reason = '')
  Write-Host ('[channel=' + $channel + ']')
  Write-Host ('[status=' + $Status + ']')
  if (-not [string]::IsNullOrWhiteSpace($Reason)) { Write-Host ('[reason=' + $Reason + ']') }
}

function Get-CleanText {
  param([string]$Text)
  $text = [string]$Text
  $builder = New-Object System.Text.StringBuilder
  $escape = $false
  foreach ($character in $text.ToCharArray()) {
    $code = [int]$character
    if ($escape) {
      if ([char]::IsLetter($character)) { $escape = $false }
      continue
    }
    if ($code -eq 27) { $escape = $true; continue }
    if ($code -eq 13 -or $code -eq 10 -or $code -eq 9 -or ($code -ge 32 -and $code -le 126)) {
      [void]$builder.Append($character)
    } else {
      [void]$builder.Append('?')
    }
  }
  return $builder.ToString()
}

if ($Probe) {
  $prompt = 'Reply with exactly OK.'
} else {
  if ([string]::IsNullOrWhiteSpace($Task)) { throw 'Task is required unless -Probe is used.' }
  $prompt = $Task
}

$ready = Test-ChannelReady -StateDir $stateDir -Channel $channel -IsProbe:$Probe
if (-not $ready.Allowed) {
  Write-Marker -Status $ready.Reason -Reason $ready.Detail
  exit 4
}

$lock = New-ChannelLock -StateDir $stateDir -Channel $channel -TimeoutMs $TimeoutMs
if (-not $lock.Acquired) {
  Write-Marker -Status 'BUSY' -Reason 'channel=magpie-cloud'
  exit 4
}

try {
  $bodyObject = [ordered]@{
    model = $Model
    messages = @(
      [ordered]@{ role = 'system'; content = 'You are an independent assistant. Do not claim to be DeepSeek, WorkBuddy, or a formal reviewer.' },
      [ordered]@{ role = 'user'; content = $prompt }
    )
    temperature = 0
    max_tokens = $MaxTokens
    stream = $false
  }
  $body = $bodyObject | ConvertTo-Json -Depth 8 -Compress
  $bodyBytes = [Text.Encoding]::UTF8.GetBytes($body)
  $headers = @{ Authorization = ('Bearer ' + $apiKey) }
  $text = ''
  $errorText = ''
  try {
    $response = Invoke-RestMethod -Uri $uri -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -Headers $headers -TimeoutSec ([Math]::Max(1, [int]($TimeoutMs / 1000))) -ErrorAction Stop
    if ($response.choices -and $response.choices.Count -gt 0) {
      $text = [string]$response.choices[0].message.content
    }
    if ([string]::IsNullOrWhiteSpace($text)) { $errorText = 'empty-response' }
  } catch {
    if ($_.Exception.Response) {
      $statusCode = [int]$_.Exception.Response.StatusCode
      $errorText = ('http-' + $statusCode)
    } else {
      $errorText = $_.Exception.GetType().Name
    }
  }

  if (-not [string]::IsNullOrWhiteSpace($errorText)) {
    $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason $errorText
    Write-Marker -Status 'DEGRADED' -Reason $errorText
    exit 1
  }

  $null = Set-ChannelSuccess -StateDir $stateDir -Channel $channel
  $outputText = [string]$text
  if ($Probe) {
    if ($outputText -notmatch 'OK') {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason 'PROBE_BAD_OUTPUT'
      Write-Marker -Status 'DEGRADED' -Reason 'PROBE_BAD_OUTPUT'
      exit 1
    }
    Write-Marker -Status 'OK' -Reason ('model=' + $Model)
    Write-Host 'OK'
    exit 0
  }

  Write-Marker -Status 'OK' -Reason ('model=' + $Model)
  Write-Host ('[label=magpie-cloud-assist-not-deepseek-not-workbuddy]')
  Write-Host $outputText
  exit 0
} finally {
  Release-ChannelLock -Lock $lock
}
