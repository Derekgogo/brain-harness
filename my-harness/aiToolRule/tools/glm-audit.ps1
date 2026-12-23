<#
.SYNOPSIS
GLM flow-compliance audit wrapper: read-only, no production writes.

.DESCRIPTION
Calls workbuddy/glm-5.3-flash through Magpie (or deepseek-r1:8b through Ollama
with -Local), validates the bare-JSON three-state protocol, and writes the
report to <ProjectDir>\.codex-orders\<timestamp>-glm-audit-<stage>.json.
This script NEVER edits production code, never writes the ledger, and never
blocks the three-way pipeline by itself. It only audits and reports.

.PARAMETER Stage
pre-dispatch | in-progress | post-review | pre-finish | correction-review

.PARAMETER CaseId
Short audit case id.

.PARAMETER EvidenceFile
Path to a debriefed evidence pack file.

.PARAMETER EvidenceText
Inline evidence pack text. Combined with -EvidenceFile if both are given.

.PARAMETER ProjectDir
Project root where .codex-orders lives. Default: current directory.

.PARAMETER Local
Use Ollama deepseek-r1:8b instead of cloud GLM. Reference only.

.PARAMETER Probe
Minimal OK probe. No audit, no report file.

.EXAMPLE
.\glm-audit.ps1 -ProjectDir 'D:\work\demo' -CaseId 'CASE-1' -Stage 'pre-dispatch' -EvidenceFile 'D:\temp\pack.txt'
#>
param(
  [string]$Stage = 'pre-dispatch',
  [string]$CaseId = '',
  [string]$EvidenceFile = '',
  [string]$EvidenceText = '',
  [string]$ProjectDir = '',
  [string]$ToolsDir = '',
  [string]$StateDir = '',
  [string]$Model = '',
  [int]$MaxTokens = 1536,
  [int]$TimeoutMs = 120000,
  [switch]$Local,
  [switch]$Probe
)

$ErrorActionPreference = 'Stop'

$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { $ToolsDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { $env:AGENT_TOOLS_DIR } else { $scriptToolsDir }
$stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { $StateDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { $env:AGENT_CHANNEL_STATE_DIR } else { Join-Path $toolsDir 'channel-state' }
$projectDir = if (-not [string]::IsNullOrWhiteSpace($ProjectDir)) { $ProjectDir } else { (Get-Location).Path }
if (-not (Test-Path -LiteralPath $projectDir -PathType Container)) {
  "[status=FAIL]"
  "[reason=PROJECT_DIR_MISSING]"
  exit 1
}

$channelGuardPath = Join-Path $toolsDir 'channel-guard.ps1'
if (-not (Test-Path -LiteralPath $channelGuardPath -PathType Leaf)) {
  "[status=FAIL]"
  "[reason=CHANNEL_GUARD_MISSING]"
  exit 1
}
. $channelGuardPath

$glmChannel = 'glm'

function Write-ChannelMarker {
  param([string]$Status, [string]$Reason = '', [string]$Detail = '')
  "[channel=glm]"
  "[status=$Status]"
  if (-not [string]::IsNullOrWhiteSpace($Reason)) { "[reason=$Reason]" }
  if (-not [string]::IsNullOrWhiteSpace($Detail)) { "[detail=$Detail]" }
}

function Enter-GlmChannel {
  param([bool]$IsProbe = $false)
  $ready = Test-ChannelReady -StateDir $stateDir -Channel $glmChannel -IsProbe:$IsProbe
  if (-not $ready.Allowed) {
    Write-ChannelMarker -Status ([string]$ready.Reason) -Reason ([string]$ready.Detail)
    exit 4
  }
  $lock = New-ChannelLock -StateDir $stateDir -Channel $glmChannel -TimeoutMs 5000
  if (-not $lock.Acquired) {
    Write-ChannelMarker -Status 'BUSY' -Reason 'CHANNEL_LOCK_HELD'
    exit 4
  }
  return $lock
}

if ($Local) {
  $resolvedModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model } elseif (-not [string]::IsNullOrWhiteSpace($env:GLM_LOCAL_MODEL)) { $env:GLM_LOCAL_MODEL } else { 'deepseek-r1:8b' }
} else {
  $resolvedModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model } elseif (-not [string]::IsNullOrWhiteSpace($env:GLM_CLOUD_MODEL)) { $env:GLM_CLOUD_MODEL } else { 'workbuddy/glm-5.3-flash' }
}

$systemPrompt = @'
你是流程合规审计员。只依据证据包判断流程是否合规，输出裸 JSON，不要 Markdown 代码围栏、解释或前后缀。固定 JSON 字段必须且只能是：stage, case_id, verdict, checks, violations, missing_evidence, corrections, recommendation。verdict 只能是 流程合规/流程违规/证据不足 三选一；recommendation 只能是 继续/补证据/停止 三选一。CLOSED=正常，OPEN=熔断，HALF_OPEN=半开，BUSY=占用。三态定义：流程合规=证据充分且未违规；流程违规=有明确违规证据；证据不足=材料缺失但未见明确违规。证据不足不得升级为违规。corrections 只在流程违规时填写，合规或证据不足时必须为空数组 []。不得评价代码质量，不得写审查通过或验收通过，不得自行执行纠正。发现违规时只输出纠正建议，由 Codex/脚本/用户执行。当前 GLM 审计报告由调用方脚本在本次调用结束后自动落盘，属于本次输出，不是调用前必须存在的前置证据；禁止把“本次 GLM 报告待落盘/无回报证据/待生成”写入 missing_evidence。missing_evidence 只能写调用前材料缺失，例如 DeepSeek 正式报告、派单卡、工单、diff 哈希、构建、回归、服务版本等。
'@

$requiredFields = @('stage', 'case_id', 'verdict', 'checks', 'violations', 'missing_evidence', 'corrections', 'recommendation')
$verdicts = @('流程合规', '流程违规', '证据不足')
$recommendations = @('继续', '补证据', '停止')

function Write-AuditMarker {
  param([string]$Status, [string]$Reason, [string]$ReportPath = '', [string]$Detail = '')
  $backendLabel = if ($Local) { 'local' } else { 'cloud' }
  "[channel=glm-audit]"
  "[backend=$backendLabel]"
  "[model=$resolvedModel]"
  "[status=$Status]"
  "[reason=$Reason]"
  if (-not [string]::IsNullOrWhiteSpace($ReportPath)) { "[report=$ReportPath]" }
  if (-not [string]::IsNullOrWhiteSpace($Detail)) { "[detail=$Detail]" }
}

function Redact-Secrets {
  param([string]$Text)
  $value = [string]$Text
  $value = [regex]::Replace($value, 'Bearer\s+[A-Za-z0-9._\-]+', 'Bearer <redacted>')
  $value = [regex]::Replace($value, '\bsk-[A-Za-z0-9._\-]{8,}', 'sk-<redacted>')
  $value = [regex]::Replace($value, '\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}', '<jwt-redacted>')
  $value = [regex]::Replace($value, '(?im)^(cookie|authorization)\s*:\s*.*$', '$1: <redacted>')
  $value = [regex]::Replace($value, '(?i)((?:mongodb|mysql|postgres(?:ql)?|redis)://)[^\s;]+', '$1<redacted>')
  $value = [regex]::Replace($value, '(?i)\b(password|passwd|secret|api[_-]?key|token)\s*[:=]\s*[^\s,;]+', '$1=<redacted>')
  return $value
}

function Invoke-CloudGlm {
  param([string]$UserContent)
  $uri = if (-not [string]::IsNullOrWhiteSpace($env:AGENT_MAGPIE_CHAT_URL)) { $env:AGENT_MAGPIE_CHAT_URL } else { 'http://127.0.0.1:3425/v1/chat/completions' }
  $key = if (-not [string]::IsNullOrWhiteSpace($env:MAGPIE_GATEWAY_KEY)) { $env:MAGPIE_GATEWAY_KEY } else { 'local' }
  $payload = @{
    model = $resolvedModel
    messages = @(@{ role = 'system'; content = $systemPrompt }, @{ role = 'user'; content = $UserContent })
    max_tokens = $MaxTokens
    temperature = 0
    reasoning = @{ effort = 'low' }
    stream = $false
  } | ConvertTo-Json -Depth 10 -Compress
  $headers = @{ Authorization = ('Bearer ' + $key) }
  try {
    $response = Invoke-WebRequest -Uri $uri -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payload)) -ContentType 'application/json; charset=utf-8' -Headers $headers -TimeoutSec ([int]($TimeoutMs / 1000)) -ErrorAction Stop
    $rawBytes = $response.RawContentStream.ToArray()
    $responseJson = [Text.UTF8Encoding]::new($false).GetString($rawBytes)
    $responseObject = $responseJson | ConvertFrom-Json -ErrorAction Stop
    $textValue = [string]$responseObject.choices[0].message.content
    if ([string]::IsNullOrWhiteSpace($textValue)) { $textValue = [string]$responseObject.choices[0].text }
    if ([string]::IsNullOrWhiteSpace($textValue)) { return @{ Ok = $false; Text = ''; Error = 'cloud-glm empty response' } }
    return @{ Ok = $true; Text = $textValue; Error = '' }
  } catch {
    return @{ Ok = $false; Text = ''; Error = ('cloud-glm failed: ' + $_.Exception.Message) }
  }
}

function Invoke-LocalGlm {
  param([string]$UserContent)
  $hostValue = if (-not [string]::IsNullOrWhiteSpace($env:OLLAMA_HOST)) { $env:OLLAMA_HOST } else { '127.0.0.1:11434' }
  $uri = 'http://' + $hostValue + '/api/chat'
  $payload = @{
    model = $resolvedModel
    messages = @(@{ role = 'system'; content = $systemPrompt }, @{ role = 'user'; content = $UserContent })
    stream = $false
    options = @{ num_predict = $MaxTokens; temperature = 0 }
  } | ConvertTo-Json -Depth 10 -Compress
  try {
    $response = Invoke-WebRequest -Uri $uri -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payload)) -ContentType 'application/json; charset=utf-8' -TimeoutSec ([int]($TimeoutMs / 1000)) -ErrorAction Stop
    $rawBytes = $response.RawContentStream.ToArray()
    $responseJson = [Text.UTF8Encoding]::new($false).GetString($rawBytes)
    $responseObject = $responseJson | ConvertFrom-Json -ErrorAction Stop
    $textValue = [string]$responseObject.message.content
    if ([string]::IsNullOrWhiteSpace($textValue)) { $textValue = [string]$responseObject.response }
    if ([string]::IsNullOrWhiteSpace($textValue)) { return @{ Ok = $false; Text = ''; Error = 'local-glm empty response' } }
    return @{ Ok = $true; Text = $textValue; Error = '' }
  } catch {
    return @{ Ok = $false; Text = ''; Error = ('local-glm failed: ' + $_.Exception.Message) }
  }
}

function Test-AuditJson {
  param([string]$Raw)
  $clean = ([string]$Raw).Trim()
  if ([string]::IsNullOrWhiteSpace($clean)) { return @{ Ok = $false; Error = 'EMPTY_CONTENT'; Object = $null } }
  # GLM often wraps the bare JSON in a markdown fence despite the prompt.
  # Strip the fence and keep the JSON body: the fence is formatting, not a
  # protocol violation, and failing here only burns a 10 minute cooldown.
  if ($clean.StartsWith('```')) {
    $clean = [regex]::Replace($clean, '(?s)^```[a-zA-Z]*\s*', '')
    $clean = [regex]::Replace($clean, '(?s)\s*```$', '')
    $clean = $clean.Trim()
  }
  try {
    $parsed = $clean | ConvertFrom-Json -ErrorAction Stop
  } catch {
    return @{ Ok = $false; Error = 'INVALID_JSON'; Object = $null }
  }
  $names = @($parsed.PSObject.Properties.Name)
  foreach ($field in $requiredFields) {
    if ($names -notcontains $field) { return @{ Ok = $false; Error = ('MISSING_FIELD:' + $field); Object = $null } }
  }
  if ($verdicts -notcontains $parsed.verdict) { return @{ Ok = $false; Error = 'BAD_VERDICT'; Object = $null } }
  if ($recommendations -notcontains $parsed.recommendation) { return @{ Ok = $false; Error = 'BAD_RECOMMENDATION'; Object = $null } }
  $correctionCount = @($parsed.corrections).Count
  if ($parsed.verdict -ne '流程违规' -and $correctionCount -gt 0) { return @{ Ok = $false; Error = 'CORRECTIONS_NOT_EMPTY'; Object = $null } }
  if ($parsed.verdict -eq '流程违规' -and $parsed.recommendation -ne '停止') { return @{ Ok = $false; Error = 'VIOLATION_NOT_STOP'; Object = $null } }
  if ($parsed.verdict -eq '证据不足' -and $parsed.recommendation -ne '补证据') { return @{ Ok = $false; Error = 'INSUFFICIENT_NOT_SUPPLEMENT'; Object = $null } }
  if ($parsed.verdict -eq '流程合规' -and $parsed.recommendation -ne '继续') { return @{ Ok = $false; Error = 'COMPLIANT_NOT_CONTINUE'; Object = $null } }
  return @{ Ok = $true; Error = ''; Object = $parsed }
}

$channelLock = $null
try {
  $channelLock = Enter-GlmChannel -IsProbe ([bool]$Probe)

  if ($Probe) {
    $probeResult = if ($Local) { Invoke-LocalGlm -UserContent '只回复 OK' } else { Invoke-CloudGlm -UserContent '只回复 OK' }
    if (-not $probeResult.Ok) {
      Set-ChannelFailure -StateDir $stateDir -Channel $glmChannel -Reason ('PROBE_FAILED: ' + $probeResult.Error) | Out-Null
      Write-AuditMarker -Status 'DEGRADED' -Reason ('PROBE_FAILED: ' + $probeResult.Error)
      exit 1
    }
    Set-ChannelSuccess -StateDir $stateDir -Channel $glmChannel | Out-Null
    Write-AuditMarker -Status 'OK' -Reason 'PROBE_OK'
    exit 0
  }

  if ([string]::IsNullOrWhiteSpace($EvidenceFile) -and [string]::IsNullOrWhiteSpace($EvidenceText)) {
    Write-AuditMarker -Status 'FAIL' -Reason 'EVIDENCE_REQUIRED'
    exit 2
  }

  $evidence = ''
  if (-not [string]::IsNullOrWhiteSpace($EvidenceFile)) {
    if (-not (Test-Path -LiteralPath $EvidenceFile -PathType Leaf)) {
      Write-AuditMarker -Status 'FAIL' -Reason 'EVIDENCE_FILE_MISSING'
      exit 2
    }
    $evidence = Get-Content -LiteralPath $EvidenceFile -Raw -Encoding UTF8
  }
  if (-not [string]::IsNullOrWhiteSpace($EvidenceText)) {
    $evidence = if ([string]::IsNullOrWhiteSpace($evidence)) { $EvidenceText } else { $evidence + "`r`n" + $EvidenceText }
  }

  $pack = "stage：$Stage`rcase_id：$CaseId`r" + (Redact-Secrets -Text $evidence)
  $auditResult = if ($Local) { Invoke-LocalGlm -UserContent $pack } else { Invoke-CloudGlm -UserContent $pack }
  if (-not $auditResult.Ok) {
    Set-ChannelFailure -StateDir $stateDir -Channel $glmChannel -Reason ('AUDIT_FAILED: ' + $auditResult.Error) | Out-Null
    Write-AuditMarker -Status 'DEGRADED' -Reason ('AUDIT_FAILED: ' + $auditResult.Error)
    exit 1
  }

  $validation = Test-AuditJson -Raw $auditResult.Text
  if (-not $validation.Ok) {
    Set-ChannelFailure -StateDir $stateDir -Channel $glmChannel -Reason ('PROTOCOL_INVALID: ' + $validation.Error) | Out-Null
    $rawSnippet = ([string]$auditResult.Text).Trim()
    if ($rawSnippet.Length -gt 500) { $rawSnippet = $rawSnippet.Substring(0, 500) + '...' }
    $rawSnippet = (Redact-Secrets -Text $rawSnippet) -replace '[\r\n]+', ' '
    Write-AuditMarker -Status 'DEGRADED' -Reason ('PROTOCOL_INVALID: ' + $validation.Error) -Detail ('RAW=' + $rawSnippet)
    exit 1
  }

  $obj = $validation.Object
  $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $reportName = $timestamp + '-glm-audit-' + ($Stage -replace '[^a-zA-Z0-9\-]', '-') + '.json'
  $orderDir = Join-Path $projectDir '.codex-orders'
  if (-not (Test-Path -LiteralPath $orderDir -PathType Container)) {
    New-Item -ItemType Directory -Path $orderDir -Force | Out-Null
  }
  $reportPath = Join-Path $orderDir $reportName

  $report = [ordered]@{
    created_at = (Get-Date).ToString('o')
    backend = if ($Local) { 'local' } else { 'cloud' }
    model = $resolvedModel
    stage = $Stage
    case_id = $CaseId
    verdict = [string]$obj.verdict
    checks = @($obj.checks)
    violations = @($obj.violations)
    missing_evidence = @($obj.missing_evidence)
    corrections = @($obj.corrections)
    recommendation = [string]$obj.recommendation
    note = 'Read-only flow audit. GLM does not edit code, write ledger, or block production.'
  }
  $report | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $reportPath -Encoding UTF8

  $code = switch ([string]$obj.verdict) {
    '流程合规' { 0 }
    '证据不足' { 2 }
    '流程违规' { 3 }
    default { 1 }
  }
  Set-ChannelSuccess -StateDir $stateDir -Channel $glmChannel | Out-Null
  Write-AuditMarker -Status ([string]$obj.verdict) -Reason ([string]$obj.recommendation) -ReportPath $reportPath
  exit $code
} finally {
  Release-ChannelLock -Lock $channelLock
}
