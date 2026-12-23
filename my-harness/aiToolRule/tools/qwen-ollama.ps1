param(
  [string]$Task = '',
  [int]$TimeoutMs = 120000,
  [switch]$Probe,
  [switch]$PullModel,
  [switch]$SkipPull,
  [string]$Model = '',
  [string]$OllamaExe = '',
  [string]$OllamaHost = '',
  [string]$ModelsDir = '',
  [string]$StateDir = '',
  [string]$ToolsDir = ''
)

. (Join-Path $PSScriptRoot 'channel-guard.ps1')

$resolvedToolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { $ToolsDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { $env:AGENT_TOOLS_DIR } else { (Resolve-Path -LiteralPath $PSScriptRoot).Path }
$resolvedStateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { $StateDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { $env:AGENT_CHANNEL_STATE_DIR } else { Join-Path $resolvedToolsDir 'channel-state' }
$resolvedExe = if (-not [string]::IsNullOrWhiteSpace($OllamaExe)) { $OllamaExe } elseif (-not [string]::IsNullOrWhiteSpace($env:OLLAMA_EXE_PATH)) { $env:OLLAMA_EXE_PATH } else { 'ollama.exe' }
$resolvedHost = if (-not [string]::IsNullOrWhiteSpace($OllamaHost)) { $OllamaHost } elseif (-not [string]::IsNullOrWhiteSpace($env:OLLAMA_HOST)) { $env:OLLAMA_HOST } else { '127.0.0.1:11434' }
$resolvedModelsDir = if (-not [string]::IsNullOrWhiteSpace($ModelsDir)) { $ModelsDir } elseif (-not [string]::IsNullOrWhiteSpace($env:OLLAMA_MODELS)) { $env:OLLAMA_MODELS } else { Join-Path $env:USERPROFILE '.ollama\models' }
$resolvedModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model } elseif (-not [string]::IsNullOrWhiteSpace($env:QWEN_OLLAMA_MODEL)) { $env:QWEN_OLLAMA_MODEL } else { 'qwen2.5:7b' }
$channel = 'qwen-ollama'
$uri = 'http://' + $resolvedHost + '/api/chat'

function Write-ChannelMarker {
  param([string]$Status, [string]$Reason)
  "[status=$Status]"
  "[reason=$Reason]"
}

function Get-OllamaExePath {
  if ($resolvedExe -eq 'ollama.exe') {
    $command = Get-Command ollama.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
  }
  return $resolvedExe
}

function Test-PortListening {
  param([string]$HostValue)
  $parts = $HostValue -split ':'
  if ($parts.Count -lt 2) { return $false }
  $port = 0
  if (-not [int]::TryParse($parts[-1], [ref]$port)) { return $false }
  return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -in @('127.0.0.1','0.0.0.0','::1','::') })
}

function Invoke-OllamaApi {
  param([string]$Text, [int]$MaxTokens)
  $payload = @{
    model = $resolvedModel
    messages = @(@{ role = 'user'; content = $Text })
    stream = $false
    options = @{ num_predict = $MaxTokens; temperature = 0 }
  } | ConvertTo-Json -Depth 8 -Compress
  try {
    $response = Invoke-RestMethod -Uri $uri -Method Post -Body $payload -ContentType 'application/json' -TimeoutSec ([int]($TimeoutMs / 1000)) -ErrorAction Stop
    $textValue = [string]$response.message.content
    if ([string]::IsNullOrWhiteSpace($textValue)) { $textValue = [string]$response.response }
    if ([string]::IsNullOrWhiteSpace($textValue)) {
      return @{ Ok = $false; Text = ''; Error = 'ollama-api empty response' }
    }
    return @{ Ok = $true; Text = $textValue; Error = '' }
  } catch {
    return @{ Ok = $false; Text = ''; Error = ('ollama-api failed: ' + $_.Exception.Message) }
  }
}

if (-not $Probe -and -not $PullModel -and [string]::IsNullOrWhiteSpace($Task)) {
  Write-ChannelMarker -Status 'INVALID' -Reason 'TASK_REQUIRED'
  exit 2
}

$exePath = Get-OllamaExePath
if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
  Write-ChannelMarker -Status 'DEGRADED' -Reason 'OLLAMA_EXE_MISSING'
  exit 1
}
if (-not (Test-Path -LiteralPath $resolvedModelsDir -PathType Container)) {
  Write-ChannelMarker -Status 'DEGRADED' -Reason 'OLLAMA_MODELS_DIR_MISSING'
  exit 1
}

if ($PullModel -and -not $SkipPull) {
  $env:OLLAMA_MODELS = $resolvedModelsDir
  $env:OLLAMA_HOST = $resolvedHost
  $pullOut = & $exePath pull $resolvedModel 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) {
    Write-ChannelMarker -Status 'DEGRADED' -Reason ('MODEL_PULL_FAILED: ' + ($pullOut -replace "[\r\n]+", ' ').Trim())
    exit 1
  }
  if (-not $Probe -and [string]::IsNullOrWhiteSpace($Task)) {
    "[channel=$channel]"
    "[model=$resolvedModel]"
    '[status=OK]'
    '[pull=OK]'
    exit 0
  }
}

$processExe = if ($IsWindows) { 'ollama.exe' } else { 'ollama' }
$process = Get-Process -Name $processExe -ErrorAction SilentlyContinue
if (-not $process -and -not (Test-PortListening -HostValue $resolvedHost)) {
  $env:OLLAMA_MODELS = $resolvedModelsDir
  $env:OLLAMA_HOST = $resolvedHost
  if (-not (Test-Path -LiteralPath $resolvedStateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $resolvedStateDir -Force | Out-Null
  }
  $serveOut = Join-Path $resolvedStateDir ('qwen-ollama-serve-' + [guid]::NewGuid().ToString('N') + '.log')
  $serveErr = Join-Path $resolvedStateDir ('qwen-ollama-serve-' + [guid]::NewGuid().ToString('N') + '.err')
  $serveProcess = Start-Process -FilePath $exePath -ArgumentList @('serve') -RedirectStandardOutput $serveOut -RedirectStandardError $serveErr -WindowStyle Hidden -PassThru
  $ready = $false
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $deadline) {
    if (Test-PortListening -HostValue $resolvedHost) {
      try {
        $null = Invoke-RestMethod -Uri ('http://' + $resolvedHost + '/api/tags') -Method Get -TimeoutSec 3 -ErrorAction Stop
        $ready = $true
        break
      } catch {
        Start-Sleep -Milliseconds 500
      }
    }
    Start-Sleep -Milliseconds 500
  }
  if (-not $ready) {
    if ($serveProcess -and -not $serveProcess.HasExited) { Stop-Process -Id $serveProcess.Id -Force -ErrorAction SilentlyContinue }
    Write-ChannelMarker -Status 'DEGRADED' -Reason ('OLLAMA_SERVE_NOT_READY; log=' + $serveOut)
    exit 1
  }
}

$lock = New-ChannelLock -StateDir $resolvedStateDir -Channel $channel -TimeoutMs $TimeoutMs
if (-not $lock.Acquired) {
  Write-ChannelMarker -Status 'BUSY' -Reason ('channel=' + $channel)
  exit 3
}

try {
  $ready = Test-ChannelReady -StateDir $resolvedStateDir -Channel $channel -IsProbe:$Probe
  if (-not $ready.Allowed) {
    Write-ChannelMarker -Status $ready.Reason -Reason ('channel=' + $channel + '; ' + $ready.Detail)
    exit 4
  }

  $requestText = if ($Probe) { '只回复 OK' } else { ($Task -replace "[\r\n]+", ' ').Trim() }
  $maxTokens = if ($Probe) { 16 } else { 2048 }
  $result = Invoke-OllamaApi -Text $requestText -MaxTokens $maxTokens
  if (-not $result.Ok) {
    $null = Set-ChannelFailure -StateDir $resolvedStateDir -Channel $channel -Reason $result.Error
    Write-ChannelMarker -Status 'DEGRADED' -Reason $result.Error
    exit 1
  }

  $null = Set-ChannelSuccess -StateDir $resolvedStateDir -Channel $channel
  "[channel=$channel]"
  "[model=$resolvedModel]"
  "[status=OK]"
  if ($Probe) { '[probe=OK]' }
  $result.Text.Trim()
  exit 0
} finally {
  Release-ChannelLock -Lock $lock
}
