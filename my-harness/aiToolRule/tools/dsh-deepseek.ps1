param(
  [string]$Task = '',
  [string]$PermissionMode = "read-only",
  [int]$TimeoutMs = 90000,
  [switch]$Probe,
  [switch]$DiagnosticNativeDsh,
  [string]$StateDir = '',
  [string]$ToolsDir = '',
  [string]$Model = 'auto/deepseek-v4.1-flash',
  [int]$MaxTokens = 1024,
  [string]$DeepseekRecoveryPhase = '',
  [string]$Channel = 'magpie'
)

. (Join-Path $PSScriptRoot 'channel-guard.ps1')

$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { $ToolsDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { $env:AGENT_TOOLS_DIR } else { $scriptToolsDir }
$dshHome = Join-Path $toolsDir 'dsh-runtime\home'
$dshBin = Join-Path $toolsDir 'dsh-runtime\node_modules\@deepseek-ai\dsh\lib\bin.js'

function Resolve-ChannelPath {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
  return [IO.Path]::GetFullPath($Path)
}

$toolsDir = Resolve-ChannelPath -Path $toolsDir
$dshHome = Resolve-ChannelPath -Path $dshHome
$dshBin = Resolve-ChannelPath -Path $dshBin

# DeepSeek recovery must use one fixed magpie state directory. Switching directories
# would reset the circuit-breaker state to CLOSED and bypass the cooldown.
$recoveryStateDir = Resolve-ChannelPath -Path (Join-Path $toolsDir 'channel-state\deepseek-recovery-state')
$requestedStateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { $StateDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { $env:AGENT_CHANNEL_STATE_DIR } else { '' }
if (-not [string]::IsNullOrWhiteSpace($requestedStateDir)) {
  $resolvedRequested = Resolve-ChannelPath -Path $requestedStateDir
  $trimmedRequested = $resolvedRequested.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  $trimmedRecovery = $recoveryStateDir.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  if (-not [string]::Equals($trimmedRequested, $trimmedRecovery, [StringComparison]::OrdinalIgnoreCase)) {
    'FAIL  DeepSeek recovery StateDir is fixed; StateDir override is not allowed'
    exit 5
  }
}
$stateDir = $recoveryStateDir

$env:DSH_HOME = $dshHome
$env:MAGPIE_GATEWAY_KEY = "local"
$env:DSH_DEFAULT_MODEL = $Model
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
$nodeExe = if (-not [string]::IsNullOrWhiteSpace($env:NODE_EXE_PATH)) { $env:NODE_EXE_PATH } elseif ($nodeCmd) { $nodeCmd.Source } else { 'node' }

function Write-ChannelMarker {
  param([string]$Status, [string]$Reason)
  "[status=$Status]"
  "[reason=$Reason]"
}

function Invoke-NativeDshOnce {
  $out = Join-Path $env:TEMP ("dsh-task-out-" + [guid]::NewGuid().ToString("N") + ".txt")
  $err = Join-Path $env:TEMP ("dsh-task-err-" + [guid]::NewGuid().ToString("N") + ".txt")
  $argList = @(
    "`"$dshBin`"", "--profile", "headless", "--json", "--permission-mode", $PermissionMode,
    "--approval-policy", "never", "--", $Task
  )
  $p = Start-Process -FilePath $nodeExe -ArgumentList $argList -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
  $timedOut = -not $p.WaitForExit($TimeoutMs)
  if ($timedOut) {
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    return @{ TimedOut = $true; Text = ""; StdOut = ""; StdErr = (Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue) }
  }
  $stdout = (Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue)
  $stderr = (Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue)
  $text = ""
  foreach ($line in ($stdout -split "`r?`n")) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try {
      $evt = $line | ConvertFrom-Json -ErrorAction Stop
      if ($evt.type -eq "final" -and $evt.text) { $text = [string]$evt.text }
    } catch { }
  }
  if ([string]::IsNullOrWhiteSpace($text)) { $text = $stdout.Trim() }
  return @{ TimedOut = $false; Text = $text; StdOut = $stdout; StdErr = $stderr }
}

function Invoke-MagpieHttp {
  param([string]$Text, [int]$MaxTokens = 1024)
  $uri = if (-not [string]::IsNullOrWhiteSpace($env:AGENT_MAGPIE_CHAT_URL)) { $env:AGENT_MAGPIE_CHAT_URL } else { "http://127.0.0.1:3425/v1/chat/completions" }
  $payload = @{
    model = $env:DSH_DEFAULT_MODEL
    messages = @(@{ role = "user"; content = $Text })
    max_tokens = $MaxTokens
    stream = $false
  }
  $json = $payload | ConvertTo-Json -Depth 6 -Compress
  $headers = @{ Authorization = ("Bearer " + $env:MAGPIE_GATEWAY_KEY) }
  $httpTimeoutSec = [Math]::Max(90, [int]([double]$TimeoutMs / 1000 * 2))
  try {
    # Windows PowerShell 5.1 sends a string body as single-byte text and corrupts CJK
    # payloads (Magpie then answers 400). Send UTF-8 bytes and decode the response the
    # same way so Chinese review output survives both directions.
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $resp = Invoke-WebRequest -Uri $uri -Method Post -Body $bodyBytes -ContentType "application/json; charset=utf-8" -Headers $headers -TimeoutSec $httpTimeoutSec -UseBasicParsing -ErrorAction Stop
    $bodyText = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
    $parsed = $bodyText | ConvertFrom-Json
    $text = $parsed.choices[0].message.content
    if ([string]::IsNullOrWhiteSpace($text)) { $text = $parsed.choices[0].text }
    # 推理型模型（DeepSeek V4.x 等）max_tokens 偏小时会先吐 reasoning_content，
    # content 为 null 但通道其实正常；探活/降级判定要把推理内容也算作有响应。
    if ([string]::IsNullOrWhiteSpace($text)) { $text = $parsed.choices[0].message.reasoning_content }
    if ([string]::IsNullOrWhiteSpace($text)) {
      return @{ Ok = $false; Text = ''; Error = 'magpie-http empty response' }
    }
    return @{ Ok = $true; Text = [string]$text; Error = '' }
  } catch {
    $errorText = $_.Exception.Message
    return @{ Ok = $false; Text = ''; Error = ('magpie-http failed: ' + $errorText) }
  }
}

if (-not $Probe -and [string]::IsNullOrWhiteSpace($Task)) {
  Write-ChannelMarker -Status 'INVALID' -Reason 'TASK_REQUIRED'
  exit 2
}

$channel = if ($DiagnosticNativeDsh) { 'native-dsh' } else { $Channel }
# Channel name becomes a state/lock file name; reject path or wildcard characters.
if ($channel -notmatch '^[A-Za-z0-9\-]{1,32}$') {
  Write-ChannelMarker -Status 'INVALID' -Reason ('channel=' + $channel + '; invalid channel name')
  exit 2
}
$lock = New-ChannelLock -StateDir $stateDir -Channel $channel -TimeoutMs $TimeoutMs
if (-not $lock.Acquired) {
  Write-ChannelMarker -Status 'BUSY' -Reason ('channel=' + $channel)
  exit 3
}

try {
  $ready = Test-ChannelReady -StateDir $stateDir -Channel $channel -IsProbe:$Probe -DeepseekRecoveryPhase $DeepseekRecoveryPhase
  if (-not $ready.Allowed) {
    Write-ChannelMarker -Status $ready.Reason -Reason ('channel=' + $channel + '; ' + $ready.Detail)
    exit 4
  }

  if ($DiagnosticNativeDsh) {
    if (-not (Test-Path -LiteralPath $dshBin -PathType Leaf)) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason 'DSH_BIN_MISSING'
      Write-ChannelMarker -Status 'DEGRADED' -Reason 'DSH_BIN_MISSING; diagnostic only'
      exit 1
    }
    $result = Invoke-NativeDshOnce
    if ($result.TimedOut) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason ('NATIVE_DSH_TIMEOUT after ' + $TimeoutMs + ' ms')
      Write-ChannelMarker -Status 'DEGRADED' -Reason 'NATIVE_DSH_TIMEOUT; diagnostic only'
      exit 1
    }
    if ([string]::IsNullOrWhiteSpace($result.Text)) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason 'NATIVE_DSH_NO_OUTPUT'
      Write-ChannelMarker -Status 'DEGRADED' -Reason 'NATIVE_DSH_NO_OUTPUT; diagnostic only'
      exit 1
    }
    $null = Set-ChannelSuccess -StateDir $stateDir -Channel $channel
    "[channel=native-dsh-diagnostic]"
    "[status=OK]"
    $result.Text.Trim()
    exit 0
  }

  # Keep newlines: ConvertTo-Json escapes them, and flattening destroys diff structure.
  $requestText = if ($Probe) { '只回复 OK' } else { $Task.Trim() }
  $maxTokens = if ($Probe) { 16 } else { $MaxTokens }
  $result = Invoke-MagpieHttp -Text $requestText -MaxTokens $maxTokens
  if (-not $result.Ok) {
    $null = Set-ChannelFailure -StateDir $stateDir -Channel $channel -Reason $result.Error -DeepseekRecoveryPhase $DeepseekRecoveryPhase
    Write-ChannelMarker -Status 'DEGRADED' -Reason $result.Error
    exit 1
  }

  $null = Set-ChannelSuccess -StateDir $stateDir -Channel $channel
  "[channel=magpie-http]"
  "[status=OK]"
  if ($Probe) { "[probe=OK]" }
  $result.Text.Trim()
  exit 0
} finally {
  Release-ChannelLock -Lock $lock
}
