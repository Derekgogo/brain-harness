<#
.SYNOPSIS
One-command three-way dispatch wrapper: precheck -> WorkBuddy -> DeepSeek -> summary.

.DESCRIPTION
Changes the current location to -ProjectDir before any dispatch (never silently
falls back to another project). Supports precheck, workbuddy, deepseek, glm-audit and all.
precheck verifies the WorkBuddy CLI file, Magpie 127.0.0.1:3425 listening,
and that the group/never-stuck entry in models.json has non-empty url/apiKey.
DSH bin is diagnostic-only and is reported as WARN when missing. deepseek
calls the existing dsh-deepseek.ps1 through Magpie HTTP and writes its REAL
output to <ProjectDir>\.codex-orders\<timestamp>-deepseek-review-findings.md;
no conclusion text is pre-set or fabricated. workbuddy uses the fixed CLI path
with --model custom-local:group/never-stuck and a prompt that requires reading
the absolute -OrderFile first. all runs the four stages in order and stops on
the first failure. Per-channel hard locks and cooldown state prevent stacked
dispatches. No real key is stored; MAGPIE_GATEWAY_KEY uses 'local'.

.PARAMETER ProjectDir
Mandatory absolute path of the target project directory. Must exist.

.PARAMETER OrderFile
Absolute path of the work order. Required for workbuddy and all modes.

.PARAMETER Mode
precheck | workbuddy | deepseek | glm-audit | all. Default: precheck.

.PARAMETER NoGlm
In Mode all, a read-only GLM flow audit runs by default after DeepSeek. Use
-NoGlm only for diagnostics to skip that audit. In Mode all the GLM verdict
gates the final result; in Mode glm-audit the wrapper preserves GLM's own exit code.

.PARAMETER GlmEvidenceFile
Optional UTF-8 evidence file passed to glm-audit.ps1 -EvidenceFile. Use it to
supply the three parties gate card, the real diff and Codex local acceptance
results that the wrapper cannot collect by itself. When supplied, the
auto-generated placeholders are marked as covered by this file instead of
"needs Codex supplement".

.PARAMETER DeepseekTask
Task text passed to dsh-deepseek.ps1 -Task.

.PARAMETER DeepseekModel
Model passed to dsh-deepseek.ps1 -Model. Default: auto/deepseek-v4.1-flash.

.PARAMETER DeepseekTimeoutMs
Single bounded wait for DeepSeek probe, in milliseconds. Default: 90000.

.PARAMETER DeepseekReviewTimeoutMs
Hard timeout for one formal DeepSeek review task, in milliseconds. Default: 300000.

.PARAMETER DeepseekMaxTokens
MaxTokens passed to dsh-deepseek.ps1 -MaxTokens for formal review. Default: 1024.

.PARAMETER WorkbuddyMaxTurns
--max-turns value for the WorkBuddy CLI. Default: 30.

.PARAMETER WorkbuddyTimeoutMs
Hard process timeout for one WorkBuddy dispatch, in milliseconds. Default: 300000.

.PARAMETER SkipWorkbuddyGate
Skip the WorkBuddy order hard gate. Intended for probes and diagnostics only;
formal workbuddy/all dispatches should keep the gate enabled.

.PARAMETER Probe
Run a minimal OK probe for the selected channel instead of dispatch work.

.PARAMETER FallbackWorkbuddy
When deepseek main review fails, run one WorkBuddy micro-review and label it
as degraded micro-review, never as DeepSeek PASS.

.PARAMETER StateDir
Directory for per-channel lock and cooldown state files. Defaults to
<ToolsDir>\channel-state; override with -StateDir or AGENT_CHANNEL_STATE_DIR.

.PARAMETER AutoDeepseekChannel
Pick a DeepSeek channel before review instead of always using magpie. The pool
is magpie-2..magpie-(1+DeepseekChannelPool), chosen by a stable hash of
ProjectDir so one project keeps one channel. Only CLOSED channels with no live
lock are picked. This is a pre-dispatch choice only: when a channel returns
BUSY / CIRCUIT_OPEN / 400 / timeout the wrapper does NOT switch channels or
retry. Ignored when -DeepseekChannel is passed explicitly.

.PARAMETER DeepseekChannelPool
Number of channels used by -AutoDeepseekChannel. Default: 3 (magpie-2,3,4).

.PARAMETER ToolsDir
Directory containing dsh-deepseek.ps1 and channel-guard.ps1. Defaults to the
script directory; override with -ToolsDir or AGENT_TOOLS_DIR.

.PARAMETER WbCliPath
WorkBuddy CLI entry file. Override with -WbCliPath or WB_CLI_PATH.

.PARAMETER NodeExePath
Node executable. Override with -NodeExePath or NODE_EXE_PATH.

.PARAMETER ModelsFilePath
WorkBuddy models.json. Override with -ModelsFilePath or WB_MODELS_FILE.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\three-way-collab.ps1 -ProjectDir 'D:\work\demo' -Mode precheck

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\three-way-collab.ps1 -ProjectDir 'D:\work\demo' -OrderFile 'D:\work\demo\order.md' -Mode workbuddy -WorkbuddyMaxTurns 30

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\three-way-collab.ps1 -ProjectDir 'D:\work\demo' -Mode deepseek -DeepseekTask 'Reply with OK only' -DeepseekTimeoutMs 90000

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\three-way-collab.ps1 -ProjectDir 'D:\work\demo' -OrderFile 'D:\work\demo\order.md' -Mode all -DeepseekTask 'Review the changes'
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ProjectDir,
  [string]$OrderFile,
  [ValidateSet('precheck', 'workbuddy', 'deepseek', 'glm-audit', 'all')][string]$Mode = 'precheck',
  [string]$DeepseekTask = '',
  [string]$DeepseekModel = 'auto/deepseek-v4.1-flash',
  [int]$DeepseekTimeoutMs = 90000,
  [int]$DeepseekReviewTimeoutMs = 300000,
  [int]$DeepseekMaxTokens = 1024,
  [int]$WorkbuddyMaxTurns = 30,
  [int]$WorkbuddyTimeoutMs = 300000,
  [switch]$SkipWorkbuddyGate,
  [switch]$Probe,
  [switch]$FallbackWorkbuddy,
  [switch]$NoGlm,
  [string]$GlmEvidenceFile = '',
  [ValidateSet('pre-dispatch', 'post-review', 'pre-finish')][string]$GlmStage = 'post-review',
  [string]$StateDir = '',
  [string]$ToolsDir = '',
  [string]$DeepseekRecoveryPhase = '',
  [string]$DeepseekChannel = 'magpie',
  [switch]$AutoDeepseekChannel,
  [int]$DeepseekChannelPool = 3,
  [string]$WbCliPath = '',
  [string]$NodeExePath = '',
  [string]$ModelsFilePath = '',
  [switch]$AllowDirectWorkbuddy
)

$ErrorActionPreference = 'Continue'

. (Join-Path $PSScriptRoot 'channel-guard.ps1')

$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { $ToolsDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { $env:AGENT_TOOLS_DIR } else { $scriptToolsDir }
$stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { $StateDir } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { $env:AGENT_CHANNEL_STATE_DIR } else { Join-Path $toolsDir 'channel-state' }
$wbCli = if (-not [string]::IsNullOrWhiteSpace($WbCliPath)) { $WbCliPath } elseif (-not [string]::IsNullOrWhiteSpace($env:WB_CLI_PATH)) { $env:WB_CLI_PATH } else { Join-Path $toolsDir 'workbuddy-cli\codebuddy-lite-wb.mjs' }
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
$nodeExe = if (-not [string]::IsNullOrWhiteSpace($NodeExePath)) { $NodeExePath } elseif (-not [string]::IsNullOrWhiteSpace($env:NODE_EXE_PATH)) { $env:NODE_EXE_PATH } elseif ($nodeCmd) { $nodeCmd.Source } else { 'node' }
$dshScript = Join-Path $toolsDir 'dsh-deepseek.ps1'
$glmScript = Join-Path $toolsDir 'glm-audit.ps1'
$dshBin = Join-Path $toolsDir 'dsh-runtime\node_modules\@deepseek-ai\dsh\lib\bin.js'
$modelsFile = if (-not [string]::IsNullOrWhiteSpace($ModelsFilePath)) { $ModelsFilePath } elseif (-not [string]::IsNullOrWhiteSpace($env:WB_MODELS_FILE)) { $env:WB_MODELS_FILE } else { Join-Path $env:USERPROFILE '.workbuddy\models.json' }
$modelId = 'group/never-stuck'
$wbModel = 'custom-local:group/never-stuck'
$magpieChatUrl = if (-not [string]::IsNullOrWhiteSpace($env:AGENT_MAGPIE_CHAT_URL)) { $env:AGENT_MAGPIE_CHAT_URL } else { 'http://127.0.0.1:3425/v1/chat/completions' }
$magpieUri = [uri]$magpieChatUrl
$magpieHost = $magpieUri.Host
$magpiePort = $magpieUri.Port
$script:DeepseekReport = ''
$script:FallbackReport = ''
$script:GlmCaseId = 'glm-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
$script:GlmExitCode = 1
$script:WorkbuddyGateChecked = $false
$script:WorkbuddyGatePassed = $false
$script:DeepseekChannelExplicit = $PSBoundParameters.ContainsKey('DeepseekChannel')

function Assert-WorkbuddyQueueUse {
  if ($AllowDirectWorkbuddy) { return }
  if ($env:ALLOW_DIRECT_WORKBUDDY -eq '1' -or $env:WORKBUDDY_USE_QUEUE -eq '0') { return }
  if ($Probe) { return }
  if ($Mode -notin @('workbuddy', 'all')) { return }
  $directArgs = @()
  if ($MyInvocation.PSCommandPath) { $directArgs = @($args) }
  for ($index = 0; $index -lt $directArgs.Count; $index++) {
    $token = [string]$directArgs[$index]
    if ($token -eq '-AllowDirectWorkbuddy' -or $token -eq '--AllowDirectWorkbuddy' -or $token -like '*-AllowDirectWorkbuddy*') { return }
  }
  Write-Host 'FAIL  Direct WorkBuddy dispatch is disabled. Enqueue with workbuddy-dispatch-queue.ps1 -Action enqueue.'
  Write-Host 'FAIL  Only the queue worker may call three-way-collab.ps1 -Mode workbuddy.'
  exit 3
}

Assert-WorkbuddyQueueUse

function Resolve-ChannelPath {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
  return [IO.Path]::GetFullPath($Path)
}

$toolsDir = Resolve-ChannelPath -Path $toolsDir
$stateDir = Resolve-ChannelPath -Path $stateDir
$wbCli = Resolve-ChannelPath -Path $wbCli
$nodeExe = if ($nodeExe -eq 'node') { $nodeExe } else { Resolve-ChannelPath -Path $nodeExe }
$dshScript = Resolve-ChannelPath -Path $dshScript
$dshBin = Resolve-ChannelPath -Path $dshBin
$modelsFile = Resolve-ChannelPath -Path $modelsFile

function Write-ChannelMarker {
  param([string]$Status, [string]$Reason)
  "[status=$Status]"
  "[reason=$Reason]"
}

function Select-DeepseekChannel {
  param([string]$ProjectDir, [int]$Pool)
  $recovery = Join-Path $stateDir 'deepseek-recovery-state'
  if ($Pool -lt 1) { return '' }
  $bytes = [Text.Encoding]::UTF8.GetBytes(([string]$ProjectDir).ToLowerInvariant())
  $hash = 0
  foreach ($b in $bytes) { $hash = (($hash * 31) + $b) % 1000003 }
  $start = $hash % $Pool
  for ($offset = 0; $offset -lt $Pool; $offset++) {
    $slot = $start + $offset
    if ($slot -ge $Pool) { $slot -= $Pool }
    $name = 'magpie-' + ($slot + 2)
    $statePath = Join-Path $recovery ($name + '.state.json')
    $ready = $true
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
      try {
        $saved = (Get-Content -LiteralPath $statePath -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($saved.status -eq 'OPEN') { $ready = $false }
        elseif ($saved.status -eq 'HALF_OPEN') { $ready = $false }
        if ($null -ne $saved.cooldownUntil -and [datetime]$saved.cooldownUntil -gt (Get-Date)) { $ready = $false }
      } catch { $ready = $false }
    }
    $lockPath = Join-Path $recovery ($name + '.lock')
    if (Test-Path -LiteralPath $lockPath -PathType Leaf) {
      # A lock older than 15 min is almost certainly left by a crashed run; don't exclude the channel forever.
      if (((Get-Date) - (Get-Item -LiteralPath $lockPath).LastWriteTime).TotalMinutes -lt 15) { $ready = $false }
    }
    if ($ready) { return $name }
  }
  return ''
}

function Get-CleanOutput {
  param([string]$Text)
  $text = [string]$Text
  $builder = New-Object System.Text.StringBuilder
  $escape = $false
  foreach ($ch in $text.ToCharArray()) {
    $code = [int]$ch
    if ($escape) {
      if ([char]::IsLetter($ch)) { $escape = $false }
      continue
    }
    if ($code -eq 27) { $escape = $true; continue }
    if ($code -eq 13 -or $code -eq 10 -or $code -eq 9 -or ($code -ge 32 -and $code -le 126)) {
      [void]$builder.Append($ch)
    } else {
      [void]$builder.Append('?')
    }
  }
  return $builder.ToString()
}

function Get-WorkbuddyWriteTargets {
  param([string]$OrderPath)
  $content = [IO.File]::ReadAllText($OrderPath)
  $match = [regex]::Match($content, '(?m)^## 4\. 可改动范围\s*\r?\n(?<body>[\s\S]*?)(?=\r?\n## 5\. 验收标准)')
  if (-not $match.Success) { return @() }
  $body = $match.Groups['body'].Value
  $found = @()
  foreach ($m in [regex]::Matches($body, '(?:[A-Za-z]:\\[^\r\n`"<>|*?]+)')) {
    $candidate = ($m.Value -replace '[`,.;，。；]+$', '').Trim()
    if ($candidate.Length -gt 3) { $found += $candidate }
  }
  $targets = @()
  foreach ($candidate in ($found | Select-Object -Unique)) {
    if (Test-Path -LiteralPath $candidate -PathType Container) { continue }
    $targets += $candidate
  }
  return @($targets)
}

function Get-WorkbuddyExpectedWrite {
  param([string]$OrderPath)
  $content = [IO.File]::ReadAllText($OrderPath)
  $values = @()
  foreach ($match in [regex]::Matches($content, '(?m)^expectedWriteContains:\s*(?<value>.+?)\s*$')) {
    $values += $match.Groups['value'].Value
  }
  return @($values)
}

function Get-WorkbuddyForbiddenWrite {
  param([string]$Path)
  $content = [IO.File]::ReadAllText($Path)
  $match = [regex]::Match($content, '(?m)^forbiddenWriteContains:\s*(?<value>.+?)\s*$')
  if ($match.Success) { return $match.Groups['value'].Value }
  return ''
}

function Get-WriteTargetSnapshot {
  param([string[]]$Paths)
  $snapshot = @{}
  foreach ($path in $Paths) {
    if (Test-Path -LiteralPath $path -PathType Leaf) {
      $sha256 = [System.Security.Cryptography.SHA256]::Create()
      try {
        $hash = $sha256.ComputeHash([IO.File]::ReadAllBytes($path))
        $snapshot[$path] = (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
      } finally {
        $sha256.Dispose()
      }
    } else {
      $snapshot[$path] = 'MISSING'
    }
  }
  return $snapshot
}

function Get-WorktreeSnapshot {
  param([string]$ProjectDir)
  $snapshot = @{}
  try {
    Push-Location -LiteralPath $ProjectDir -ErrorAction Stop
    # git status --porcelain lists modified, staged AND untracked files, so a
    # newly created file outside the order scope is caught too (git diff HEAD
    # would silently skip untracked files).
    $names = @(git status --porcelain 2>$null | ForEach-Object { $_.Substring(3) })
    Pop-Location
    foreach ($name in $names) {
      if ([string]::IsNullOrWhiteSpace($name)) { continue }
      $abs = [IO.Path]::GetFullPath((Join-Path $ProjectDir $name))
      # Skip directories and non-files (git status lists untracked dirs as a single entry);
      # only files can be edited out of scope.
      if (-not (Test-Path -LiteralPath $abs -PathType Leaf)) { continue }
      $sha = [System.Security.Cryptography.SHA256]::Create()
      try {
        $hash = $sha.ComputeHash([IO.File]::ReadAllBytes($abs))
        $snapshot[$abs] = (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
      } finally { $sha.Dispose() }
    }
  } catch {
    return @{}
  }
  return $snapshot
}
function Test-WriteTargetChanged {
  param($Before, $After)
  foreach ($key in $Before.Keys) {
    if (-not $After.ContainsKey($key)) { return $true }
    if ($Before[$key] -ne $After[$key]) { return $true }
  }
  return $false
}

function Test-WorkbuddyOrderGate {
  param([string]$OrderPath)

  Write-Host 'WorkBuddy dispatch gate:'
  $checks = New-Object System.Collections.Generic.List[object]
  $addCheck = { param($List, [string]$Name, [bool]$Passed, [string]$Detail)
    $List.Add([pscustomobject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
  }

  $ordersDir = Join-Path $ProjectDir '.codex-orders'
  $inOrdersDir = $false
  try {
    $orderFull = [IO.Path]::GetFullPath($OrderPath)
    $ordersFull = [IO.Path]::GetFullPath($ordersDir)
    $inOrdersDir = $orderFull.StartsWith($ordersFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
  } catch {
    $inOrdersDir = $false
  }
  & $addCheck $checks '工单在项目 .codex-orders 内' $inOrdersDir $OrderPath

  $content = ''
  if (Test-Path -LiteralPath $OrderPath -PathType Leaf) {
    try { $content = [IO.File]::ReadAllText($OrderPath) } catch { $content = '' }
  }
  $requiredSections = @(
    '## 1. 目标',
    '## 2. 背景',
    '## 3. 调研小记',
    '## 4. 可改动范围',
    '## 5. 验收标准',
    '## 6. 禁止事项',
    '## 7. 回报格式'
  )
  $missingSections = @($requiredSections | Where-Object { $content -notmatch [regex]::Escape($_) })
  & $addCheck $checks '七段工单结构齐全' ($missingSections.Count -eq 0) $(if ($missingSections.Count -eq 0) { '7/7' } else { 'missing: ' + ($missingSections -join ', ') })

  $scopeLine = ''
  $match = [regex]::Match($content, '(?m)^## 4\. 可改动范围\s*\r?\n(?<body>[\s\S]*?)(?=\r?\n## 5\. 验收标准)')
  if ($match.Success) { $scopeLine = $match.Groups['body'].Value.Trim() }
  $paths = @()
  foreach ($item in [regex]::Matches($scopeLine, '(?:[A-Za-z]:\\[^\r\n`"<>|*?]+|(?<![A-Za-z0-9:])/(?<!/)[^\r\n`"<>|*?]+)')) {
    $candidate = $item.Value.Trim(' ', '.', '，', '。', '；', ';')
    if ($candidate.Length -gt 3) { $paths += $candidate }
  }
  $uniquePaths = @($paths | Select-Object -Unique)
  & $addCheck $checks '可改动范围唯一' ($uniquePaths.Count -eq 1) $(if ($uniquePaths.Count -eq 1) { $uniquePaths[0] } else { "count=$($uniquePaths.Count)" })

  $acceptanceLine = ''
  $match = [regex]::Match($content, '(?m)^## 5\. 验收标准\s*\r?\n(?<body>[\s\S]*?)(?=\r?\n## 6\. 禁止事项)')
  if ($match.Success) { $acceptanceLine = $match.Groups['body'].Value }
  $hasLocalVerify = $acceptanceLine -match '(npm run build|git diff --check|pytest|go test|dotnet build|tsc|eslint|node --check|-param|脚本)'
  & $addCheck $checks '验收命令明确' $hasLocalVerify $(if ($hasLocalVerify) { 'found' } else { 'missing build/test/check command' })

  $forbidden = @('不提交 Git', '不推送', '.env')
  $missingForbidden = @($forbidden | Where-Object { $content -notlike ('*' + $_ + '*') })
  & $addCheck $checks '禁止事项完整' ($missingForbidden.Count -eq 0) $(if ($missingForbidden.Count -eq 0) { '3/3' } else { 'missing: ' + ($missingForbidden -join ', ') })

  if ($content -match '代码改动|代码|修改|修复|新增函数|接口') {
    $hasReview = $content -match 'DeepSeek.*审查|审查报告'
    & $addCheck $checks '代码改动含 DeepSeek 审查要求' $hasReview $(if ($hasReview) { 'found' } else { 'missing' })
  } else {
    & $addCheck $checks '代码改动含 DeepSeek 审查要求' $true 'not a code change'
  }

  $turnsOk = ($WorkbuddyMaxTurns -gt 0 -and $WorkbuddyMaxTurns -le 30)
  & $addCheck $checks 'max-turns <= 30' $turnsOk ([string]$WorkbuddyMaxTurns)

  foreach ($check in $checks) {
    $status = if ($check.Passed) { 'PASS' } else { 'FAIL' }
    Write-Host ("- {0}: {1} :: {2}" -f $check.Name, $status, $check.Detail)
  }
  $failedChecks = @($checks | Where-Object { -not $_.Passed })
  if ($failedChecks.Count -gt 0) {
    Write-Host "GATE: FAIL (blocked; split or fix the order before dispatch)"
    return $false
  }
  Write-Host 'GATE: PASS'
  return $true
}

# Location first. No silent fallback to another project.
function Get-OrderDependsOn {
  param([string]$OrderPath)
  $content = ''
  if (Test-Path -LiteralPath $OrderPath -PathType Leaf) {
    try { $content = [IO.File]::ReadAllText($OrderPath) } catch { $content = '' }
  }
  $match = [regex]::Match($content, '(?m)^dependsOn:\s*(?<value>.+?)\s*$')
  if (-not $match.Success) { return @() }
  $raw = $match.Groups['value'].Value.Trim()
  if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
  $ids = @($raw -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
  return @($ids)
}

function Get-OrderProjectDir {
  param([string]$OrderPath)
  if ([string]::IsNullOrWhiteSpace($OrderPath)) { return '' }
  try {
    $full = [IO.Path]::GetFullPath($OrderPath)
    $ordersDir = [IO.Path]::GetDirectoryName($full)
    $parent = [IO.Path]::GetDirectoryName($ordersDir)
    if ([string]::IsNullOrWhiteSpace($parent)) { return '' }
    return $parent
  } catch { return '' }
}

function Test-ScopeViolation {
  param([string]$OrderPath, [string[]]$DeclaredTargets, [hashtable]$BeforeSnapshot)
  $projectDir = Get-OrderProjectDir -OrderPath $OrderPath
  if ([string]::IsNullOrWhiteSpace($projectDir) -or -not (Test-Path -LiteralPath $projectDir -PathType Container)) {
    return @{ Violated = $false; Reason = 'projectDir-not-found-skipped'; ActualFiles = @(); OutsideFiles = @() }
  }
  $declared = @($DeclaredTargets | ForEach-Object { [IO.Path]::GetFullPath($_) } | Select-Object -Unique)
  $outside = @()
  $changed = @()
  try {
    Push-Location -LiteralPath $projectDir -ErrorAction Stop
    # Same as Get-WorktreeSnapshot: status --porcelain catches untracked files
    # that git diff HEAD would silently skip.
    $names = @(git status --porcelain 2>$null | ForEach-Object { $_.Substring(3) })
    Pop-Location
    foreach ($name in $names) {
      if ([string]::IsNullOrWhiteSpace($name)) { continue }
      $abs = [IO.Path]::GetFullPath((Join-Path $projectDir $name))
      # A file counts as changed by this dispatch when it is new (absent from
      # the before snapshot) or its content differs from the before snapshot.
      # Files already dirty before this order ran and unchanged now are
      # skipped, so unrelated pre-existing work is not flagged as a violation.
      $after = $null
      # Skip directories from git status; only files can violate scope.
      if (-not (Test-Path -LiteralPath $abs -PathType Leaf)) { continue }
      $sha = [System.Security.Cryptography.SHA256]::Create()
      try {
        $hash = $sha.ComputeHash([IO.File]::ReadAllBytes($abs))
        $after = (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
      } finally { $sha.Dispose() }
      $beforeHash = $null
      if ($null -ne $BeforeSnapshot -and $BeforeSnapshot.ContainsKey($abs)) { $beforeHash = $BeforeSnapshot[$abs] }
      # unchanged since before => not touched by this dispatch, skip
      if ($null -ne $beforeHash -and $beforeHash -eq $after) { continue }
      # already missing before and still missing now => untouched by this dispatch
      if ($beforeHash -eq 'MISSING' -and $null -eq $after) { continue }
      $changed += $abs
    }
  } catch {
    return @{ Violated = $false; Reason = 'git-diff-failed-skipped'; ActualFiles = @(); OutsideFiles = @() }
  }
  foreach ($file in $changed) {
    $inScope = $false
    foreach ($d in $declared) {
      if ([string]::Equals($file, $d, [StringComparison]::OrdinalIgnoreCase)) { $inScope = $true; break }
    }
    if (-not $inScope) { $outside += $file }
  }
  return @{ Violated = ($outside.Count -gt 0); Reason = $(if ($outside.Count -gt 0) { 'SCOPE_VIOLATION' } else { 'OK' }); ActualFiles = $changed; OutsideFiles = @($outside) }
}
function Assert-ScopeExists {
  param([string]$OrderPath)
  $targets = @(Get-WorkbuddyWriteTargets -OrderPath $OrderPath)
  if ($targets.Count -eq 0) {
    return @{ Passed = $false; Reason = 'NO_WRITABLE_TARGET_IN_SCOPE'; Missing = @() }
  }
  $content = ''
  try { $content = [IO.File]::ReadAllText($OrderPath) } catch { }
  $scopeSection = [regex]::Match($content, '(?s)## 4\..*?## 5\.').Value
  $allowsNewFile = $scopeSection -match '新增|新建'
  $missing = @()
  foreach ($t in $targets) {
    if (Test-Path -LiteralPath $t -PathType Leaf) { continue }
    if ($allowsNewFile -and (Test-Path -LiteralPath ([IO.Path]::GetDirectoryName($t)) -PathType Container)) { continue }
    $missing += $t
  }
  if ($missing.Count -gt 0) {
    return @{ Passed = $false; Reason = 'SCOPE_PATH_MISSING'; Missing = $missing }
  }
  return @{ Passed = $true; Reason = ('all ' + $targets.Count + ' target(s) exist'); Missing = @() }
}

function Save-OrderDiff {
  param([string]$ProjectDir, [string]$OrderId)
  $stateDir = Join-Path $ProjectDir '.codex-orders'
  if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $stateDir -Force -ErrorAction SilentlyContinue | Out-Null
  }
  $diffPath = Join-Path $stateDir ('diff-' + $OrderId + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.patch')
  try {
    Push-Location -LiteralPath $ProjectDir -ErrorAction Stop
    $patch = git diff HEAD 2>$null
    Pop-Location
    if ([string]::IsNullOrWhiteSpace($patch)) { return '' }
    [IO.File]::WriteAllText($diffPath, $patch, [Text.UTF8Encoding]::new($false))
    return $diffPath
  } catch { return '' }
}

# Location first. No silent fallback to another project.
if ([string]::IsNullOrWhiteSpace($ProjectDir) -or -not [IO.Path]::IsPathRooted($ProjectDir)) {
  Write-Error "ProjectDir must be a non-empty absolute path: '$ProjectDir'"
  exit 2
}
if (-not (Test-Path -LiteralPath $ProjectDir -PathType Container)) {
  Write-Error "ProjectDir does not exist: '$ProjectDir'"
  exit 2
}
if ($DeepseekMaxTokens -gt 1024) {
  Write-Error 'DeepseekMaxTokens must be <= 1024'
  exit 2
}
try {
  Set-Location -LiteralPath $ProjectDir -ErrorAction Stop
} catch {
  Write-Error "Cannot Set-Location to ProjectDir '$ProjectDir': $($_.Exception.Message)"
  exit 2
}

function Invoke-Precheck {
  $ok = $true

  if (Test-Path -LiteralPath $wbCli -PathType Leaf) {
    Write-Host "PASS  WorkBuddy CLI: $wbCli"
  } else {
    Write-Host "FAIL  WorkBuddy CLI not found: $wbCli"
    $ok = $false
  }

  if (Test-Path -LiteralPath $dshBin -PathType Leaf) {
    Write-Host "WARN  DSH bin present (diagnostic only): $dshBin"
  } else {
    Write-Host "WARN  DSH bin not found (diagnostic only): $dshBin"
  }

  $listeners = @(Get-NetTCPConnection -LocalAddress $magpieHost -LocalPort $magpiePort -State Listen -ErrorAction SilentlyContinue)
  if ($listeners.Count -gt 0) {
    Write-Host "PASS  Magpie listening: ${magpieHost}:$magpiePort ($magpieChatUrl)"
  } else {
    Write-Host "FAIL  Magpie not listening on ${magpieHost}:$magpiePort ($magpieChatUrl)"
    $ok = $false
  }

  if (Test-Path -LiteralPath $dshScript -PathType Leaf) {
    Write-Host "PASS  dsh-deepseek.ps1: $dshScript"
  } else {
    Write-Host "FAIL  dsh-deepseek.ps1 not found: $dshScript"
    $ok = $false
  }

  if (Test-Path -LiteralPath $glmScript -PathType Leaf) {
    Write-Host "PASS  glm-audit.ps1: $glmScript"
  } else {
    Write-Host "FAIL  glm-audit.ps1 not found: $glmScript"
    $ok = $false
  }

  $probeRaw = ''
  $probeExit = 0
  $cleanProbeRaw = ''
  try {
    $probeRaw = & $dshScript -Probe -TimeoutMs $DeepseekTimeoutMs -StateDir (Join-Path $stateDir 'deepseek-recovery-state') -ToolsDir $toolsDir -Model $DeepseekModel 2>&1 | Out-String
    $probeExit = $LASTEXITCODE
  } catch {
    $probeExit = 1
    $probeRaw = 'EXCEPTION: ' + $_.Exception.Message
  }
  $cleanProbeRaw = Get-CleanOutput -Text $probeRaw
  if ($probeExit -eq 0 -and $cleanProbeRaw -match '\[status=OK\]' -and $cleanProbeRaw -match '\[probe=OK\]') {
    Write-Host 'PASS  Magpie HTTP probe: OK'
  } else {
    Write-Host ('FAIL  Magpie HTTP probe: ' + $cleanProbeRaw.Trim())
    $ok = $false
  }

  try {
    $models = @(Get-Content -LiteralPath $modelsFile -Raw -ErrorAction Stop | ConvertFrom-Json)
    $entry = $models | Where-Object { $_.id -eq $modelId } | Select-Object -First 1
    if ($null -eq $entry) {
      Write-Host "FAIL  models.json has no entry with id '$modelId': $modelsFile"
      $ok = $false
    } else {
      $urlOk = -not [string]::IsNullOrWhiteSpace([string]$entry.url)
      $keyOk = -not [string]::IsNullOrWhiteSpace([string]$entry.apiKey)
      if ($urlOk -and $keyOk) {
        Write-Host "PASS  models.json '$modelId': url and apiKey present (values not printed)"
      } else {
        $missing = @()
        if (-not $urlOk) { $missing += 'url' }
        if (-not $keyOk) { $missing += 'apiKey' }
        Write-Host ("FAIL  models.json '$modelId': empty " + ($missing -join ', '))
        $ok = $false
      }
    }
  } catch {
    Write-Host "FAIL  models.json unreadable/invalid: $modelsFile ($($_.Exception.Message))"
    $ok = $false
  }

  if ($ok) { Write-Host 'PASS  precheck: all checks passed' }
  else { Write-Host 'FAIL  precheck: one or more checks failed' }
  return $ok
}

function Invoke-WorkbuddyProbeOnce {
  $ready = Test-ChannelReady -StateDir $stateDir -Channel 'workbuddy' -IsProbe
  if (-not $ready.Allowed) {
    Write-ChannelMarker -Status $ready.Reason -Reason ('channel=workbuddy; ' + $ready.Detail)
    Write-Host ('FAIL  WorkBuddy channel not ready: ' + $ready.Reason + ' (' + $ready.Detail + ')')
    return $false
  }
  $lock = New-ChannelLock -StateDir $stateDir -Channel 'workbuddy' -TimeoutMs 60000
  if (-not $lock.Acquired) {
    Write-ChannelMarker -Status 'BUSY' -Reason 'channel=workbuddy'
    return $false
  }
  try {
    $env:MAGPIE_GATEWAY_KEY = 'local'
    $raw = & $nodeExe $wbCli -p -y --output-format json --model $wbModel --max-turns 4 '只回复 OK' 2>&1 | Out-String
    $probeOk = ($raw -match '"subtype"\s*:\s*"success"') -and ($raw -match '"is_error"\s*:\s*false') -and ($raw -match '"result"\s*:\s*"OK"')
    if (-not $probeOk) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'WORKBUDDY_PROBE_FAILED'
      Write-ChannelMarker -Status 'DEGRADED' -Reason 'WORKBUDDY_PROBE_FAILED'
      return $false
    }
    $null = Set-ChannelSuccess -StateDir $stateDir -Channel 'workbuddy'
    Write-Host '[channel=workbuddy-cli]'
    Write-Host '[status=OK]'
    Write-Host '[probe=OK]'
    return $true
  } finally {
    Release-ChannelLock -Lock $lock
  }
}

function Invoke-Workbuddy {
  if ($Probe) {
    return (Invoke-WorkbuddyProbeOnce)
  }

  if ([string]::IsNullOrWhiteSpace($OrderFile) -or -not [IO.Path]::IsPathRooted($OrderFile)) {
    Write-Host "FAIL  OrderFile must be an absolute path for mode workbuddy/all: '$OrderFile'"
    return $false
  }
  if (-not (Test-Path -LiteralPath $OrderFile -PathType Leaf)) {
    Write-Host "FAIL  OrderFile not found: '$OrderFile'"
    return $false
  }
  # 第 3 步：dependsOn 依赖顺序——前置工单未 DONE 则不放行（零依赖工单直接过）
  $deps = @(Get-OrderDependsOn -OrderPath $OrderFile)
  if ($deps.Count -gt 0) {
    $queuePath = Join-Path (Join-Path $stateDir 'dispatch-queue') 'workbuddy.jsonl'
    $queueItems = @()
    if (Test-Path -LiteralPath $queuePath -PathType Leaf) { $queueItems = @(Read-JsonLines -Path $queuePath) }
    foreach ($dep in $deps) {
      $depDone = @($queueItems | Where-Object { $_.id -eq $dep -and $_.state -eq 'DONE' })
      if ($depDone.Count -eq 0) {
        Write-Host ('FAIL  dependsOn: dependency not DONE: ' + $dep + '; this order waits.')
        return $false
      }
    }
    Write-Host ('dependsOn: ' + ($deps -join ', ') + ' all DONE')
  }
  if (-not $SkipWorkbuddyGate) {
    $script:WorkbuddyGateChecked = $true
    $script:WorkbuddyGatePassed = Test-WorkbuddyOrderGate -OrderPath $OrderFile
    if (-not $script:WorkbuddyGatePassed) { return $false }
  }
  # 防范围写错：施工前校验声明范围路径真实存在（补 Test-WorkbuddyOrderGate 只数路径数的缺口）
  $scopeCheck = Assert-ScopeExists -OrderPath $OrderFile
  if (-not $scopeCheck.Passed) {
    Write-Host ('FAIL  scope check: ' + $scopeCheck.Reason + '; order scope is wrong, fix the order before dispatch.')
    if ($scopeCheck.Missing.Count -gt 0) {
      foreach ($m in $scopeCheck.Missing) { Write-Host ('  missing: ' + $m) }
    }
    return $false
  }
  if (-not (Test-Path -LiteralPath $wbCli -PathType Leaf)) {
    Write-Host "FAIL  WorkBuddy CLI not found: $wbCli"
    return $false
  }

  $ready = Test-ChannelReady -StateDir $stateDir -Channel 'workbuddy'
  if (-not $ready.Allowed -and $ready.Reason -eq 'HALF_OPEN_REQUIRES_PROBE') {
    # 半开自愈：冷却到期后通道进 HALF_OPEN，正式任务会被拒绝。以前没人补探针，
    # 订单就一直在 WAIT_COOLDOWN 里空转（表现为“又阻塞了”）。这里自动补跑最多 2 次
    # 最小探针（Set-ChannelSuccess 需 2 次成功才回 CLOSED），再重判就绪。
    for ($probe = 0; $probe -lt 2 -and -not $ready.Allowed; $probe++) {
      if (-not (Invoke-WorkbuddyProbeOnce)) { break }
      $ready = Test-ChannelReady -StateDir $stateDir -Channel 'workbuddy'
    }
  }
  if (-not $ready.Allowed) {
    Write-ChannelMarker -Status $ready.Reason -Reason ('channel=workbuddy; ' + $ready.Detail)
    Write-Host ('FAIL  WorkBuddy channel not ready: ' + $ready.Reason + ' (' + $ready.Detail + ')')
    return $false
  }
  # 第 5 步：通道准入只锁状态机读改写（state.lock），不锁 CLI——CLI 可并行，状态机仍串行。
  # shortcut: workbuddy.lock 全局串行已移除；若未来 CLI 会话互相污染，升级为 per-order 锁。
  $stateLock = New-ChannelStateLock -StateDir $stateDir -Channel 'workbuddy' -TimeoutMs ($WorkbuddyMaxTurns * 10000)
  if (-not $stateLock.Acquired) {
    Write-ChannelMarker -Status 'BUSY' -Reason 'channel=workbuddy state lock'
    return $false
  }

  try {
    $writeTargets = @(Get-WorkbuddyWriteTargets -OrderPath $OrderFile)
    $expectedWrites = @(Get-WorkbuddyExpectedWrite -OrderPath $OrderFile)
    if ($writeTargets.Count -eq 0) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'NO_WRITE_TARGET'
      Write-Host 'FAIL  No writable file target parsed from order scope; stop.'
      return $false
    }
    $beforeSnapshot = Get-WriteTargetSnapshot -Paths $writeTargets
    Write-Host ('WorkBuddy write targets: ' + $writeTargets.Count + ' file(s)')
    # Snapshot every file the worktree already has modified, so the scope
    # check can tell apart "this order changed it" from "it was already
    # dirty before this order ran".
    $scopeBeforeSnapshot = Get-WorktreeSnapshot -ProjectDir $ProjectDir

    $prompt = 'You are the executor. Read this work order only: ' + $OrderFile + ' Read the full work order first. Then read the single target file listed under 「可改动范围」 and make only the smallest local edit required by that work order; if that target does not exist and the work order explicitly requires creating it, create only that file. Preserve all existing unrelated content and encoding. Never rebuild the file from git HEAD and never overwrite the whole file unless the work order explicitly requires an exact byte-for-byte restore. Do not read other files, do not load skills, do not write memory, do not explain, do not run tests, do not perform DeepSeek review. When done reply DONE only.'
    if (-not (Test-Path -LiteralPath $stateDir)) {
      New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }
    $stdoutPath = Join-Path $stateDir ('workbuddy-' + [guid]::NewGuid().ToString('N') + '.out.tmp')
    $stderrPath = Join-Path $stateDir ('workbuddy-' + [guid]::NewGuid().ToString('N') + '.err.tmp')
    $logPath = Join-Path $stateDir ('workbuddy-' + [guid]::NewGuid().ToString('N') + '.log')
    $raw = ''
    $exitCode = -1
    $escapedPrompt = $prompt.Replace('"', '\"')
    try {
      $env:MAGPIE_GATEWAY_KEY = 'local'
    $argList = @('"' + $wbCli.Replace('"', '\"') + '"', '-p', '--output-format', 'json', '--model', '"' + $wbModel + '"', '-y', '--max-turns', [string]$WorkbuddyMaxTurns, '"' + $escapedPrompt + '"')
      $proc = Start-Process -FilePath $nodeExe -ArgumentList $argList -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -WindowStyle Hidden -WorkingDirectory $ProjectDir
      $timedOut = -not $proc.WaitForExit($WorkbuddyTimeoutMs)
      if ($timedOut) {
        & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        # Best-effort persist pre-kill output; the write must never disturb timeout classification, so it is guarded.
        try {
          $timeoutRaw = ([string](Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue)) + ([string](Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue))
          [IO.File]::WriteAllText($logPath, $timeoutRaw, [System.Text.UTF8Encoding]::new($false))
        } catch { }
        # A timeout is the order's fault (too big / hung task), NOT a broken channel.
        # Circuit-tripping on one hang blocked every queued order for 10-20 min (the
        # recurring "one task jams the whole channel"). Record it as an order-level
        # no-circuit failure so the channel stays usable for the next order.
        $null = Set-ChannelNoCircuitFailure -StateDir $stateDir -Channel 'workbuddy' -Reason ('WORKBUDDY_TIMEOUT_' + $WorkbuddyTimeoutMs + 'MS;LOG=' + $logPath)
        Write-ChannelMarker -Status 'TIMEOUT' -Reason ('WORKBUDDY_TIMEOUT after ' + $WorkbuddyTimeoutMs + ' ms')
        Write-Host "FAIL  WorkBuddy timeout after $WorkbuddyTimeoutMs ms; order failed; channel stays usable. Log: $logPath"
        return $false
      }
      $proc.WaitForExit() | Out-Null
      $exitCode = $proc.ExitCode
      $raw = ([string](Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue)) + ([string](Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue))
      [IO.File]::WriteAllText($logPath, $raw, [System.Text.UTF8Encoding]::new($false))
    } catch {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'WORKBUDDY_CLI_THREW'
      Write-Host "FAIL  WorkBuddy CLI threw: $($_.Exception.Message)"
      return $false
    } finally {
      Remove-Item -LiteralPath $stdoutPath -Force -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue
    }

    if ([string]::IsNullOrWhiteSpace($raw)) {
      # Same as timeout: no-output is an order-level failure, not a broken channel.
      $null = Set-ChannelNoCircuitFailure -StateDir $stateDir -Channel 'workbuddy' -Reason ('WORKBUDDY_NO_OUTPUT;LOG=' + $logPath)
      Write-ChannelMarker -Status 'NO_OUTPUT' -Reason ('log=' + $logPath)
      Write-Host "FAIL  WorkBuddy returned no output; order failed; channel stays usable. Log: $logPath"
      return $false
    }
    $cleanRaw = Get-CleanOutput -Text $raw
    if ($raw -match '(?m)^\s*(FAIL|ERROR)?\s*Authentication required\s*$') {
      Write-Host $raw
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'AUTHENTICATION_REQUIRED'
      Write-Host 'FAIL  Authentication required: open the WorkBuddy authorization page (section 9, authorization page) to authorize this CLI, then retry. This script does NOT silently retry.'
      return $false
    }
    if ($cleanRaw -match 'Max turns(?:\s*\(\d+\))?\s+exceeded') {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'MAX_TURNS_EXCEEDED'
      Write-Host 'FAIL  Max turns exceeded: stop; do not add turns or continue.'
      return $false
    }
    $hasJsonSuccess = ($cleanRaw -match '"subtype"\s*:\s*"success"') -and ($cleanRaw -match '"is_error"\s*:\s*false')
    $hasDoneSignal = $cleanRaw -match '(?m)^\s*DONE\s*$'
    if (-not $hasJsonSuccess -and -not $hasDoneSignal) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'WORKBUDDY_NO_SUCCESS_RESULT'
      Write-ChannelMarker -Status 'NO_SUCCESS_RESULT' -Reason ('log=' + $logPath)
      Write-Host "FAIL  WorkBuddy output has no successful final result; stop. Log: $logPath"
      return $false
    }
    if ($exitCode -ne 0 -and -not $hasJsonSuccess -and -not $hasDoneSignal) {
      Write-Host $raw
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason ('WORKBUDDY_EXIT_' + $exitCode)
      Write-Host "FAIL  WorkBuddy CLI exited with code $exitCode"
      return $false
    }
    $afterSnapshot = Get-WriteTargetSnapshot -Paths $writeTargets
    if (-not (Test-WriteTargetChanged -Before $beforeSnapshot -After $afterSnapshot)) {
      $null = Set-ChannelNoCircuitFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'NO_FILE_CHANGE'
      Write-ChannelMarker -Status 'NO_FILE_CHANGE' -Reason ('targets unchanged; log=' + $logPath)
      Write-Host "FAIL  WorkBuddy returned success but no target file changed; stop. Log: $logPath"
      return $false
    }
    foreach ($target in $writeTargets) {
      if ($beforeSnapshot[$target] -ne $afterSnapshot[$target]) {
        Write-Host ('  changed: ' + $target)
      }
    }
    foreach ($expectedWrite in $expectedWrites) {
      if ([string]::IsNullOrWhiteSpace($expectedWrite)) { continue }
      $matched = $false
      foreach ($target in $writeTargets) {
        if ((Test-Path -LiteralPath $target -PathType Leaf) -and ([IO.File]::ReadAllText($target) -match [regex]::Escape($expectedWrite))) {
          $matched = $true
          break
        }
      }
      if (-not $matched) {
        $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'WRITE_CONTENT_MISMATCH'
        Write-ChannelMarker -Status 'WRITE_CONTENT_MISMATCH' -Reason ('expected=' + $expectedWrite)
        Write-Host "FAIL  WorkBuddy changed target file(s) but expected content was not found; stop."
        return $false
      }
    }
    $forbiddenWrite = Get-WorkbuddyForbiddenWrite $OrderFile
    if (-not [string]::IsNullOrWhiteSpace($forbiddenWrite)) {
      $forbiddenFound = $false
      foreach ($target in $writeTargets) {
        if ((Test-Path -LiteralPath $target -PathType Leaf) -and ([IO.File]::ReadAllText($target) -match [regex]::Escape($forbiddenWrite))) {
          $forbiddenFound = $true
          break
        }
      }
      if ($forbiddenFound) {
        $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'FORBIDDEN_WRITE_CONTENT_FOUND'
        Write-ChannelMarker -Status 'FORBIDDEN_WRITE_CONTENT_FOUND' -Reason ('forbidden=' + $forbiddenWrite)
        Write-Host "FAIL  WorkBuddy changed target file(s) but forbidden content was found; stop."
        return $false
      }
    }
    # 防范围写错：施工后比对 git diff 实际改动 vs 工单声明范围，越界判 SCOPE_VIOLATION 不发 PASS
    $diffPath = Save-OrderDiff -ProjectDir $ProjectDir -OrderId ([string]([IO.Path]::GetFileNameWithoutExtension($OrderFile)))
    if (-not [string]::IsNullOrWhiteSpace($diffPath)) { Write-Host ('  order diff saved: ' + $diffPath) }
    $scopeResult = Test-ScopeViolation -OrderPath $OrderFile -DeclaredTargets $writeTargets -BeforeSnapshot $scopeBeforeSnapshot
    if ($scopeResult.Violated) {
      $null = Set-ChannelFailure -StateDir $stateDir -Channel 'workbuddy' -Reason 'SCOPE_VIOLATION'
      Write-ChannelMarker -Status 'SCOPE_VIOLATION' -Reason ('outside=' + ($scopeResult.OutsideFiles -join '; '))
      Write-Host 'FAIL  SCOPE_VIOLATION: WorkBuddy changed files outside the declared order scope; stop. No PASS issued.'
      foreach ($o in $scopeResult.OutsideFiles) { Write-Host ('  outside scope: ' + $o) }
      return $false
    }
    Write-Host ('WorkBuddy dispatch log: ' + $logPath)
    $null = Set-ChannelSuccess -StateDir $stateDir -Channel 'workbuddy'
    Write-Host $raw
    if ($hasJsonSuccess) {
      Write-Host 'PASS  workbuddy dispatch completed'
    } else {
      Write-Host 'PASS  workbuddy dispatch completed (DONE + verified file change)'
    }
    return $true
  } finally {
    Release-ChannelStateLock -Lock $stateLock
  }
}

function Invoke-Deepseek {
  # Hard limit: formal DeepSeek reviews must stay within 1024 tokens (deepseek-review.md).
  # Reject before any probe or formal call so no network request is produced.
  if ($DeepseekMaxTokens -gt 1024) {
    Write-Host 'FAIL  DeepseekMaxTokens must be <= 1024'
    return $false
  }
  if (-not $Probe -and [string]::IsNullOrWhiteSpace($DeepseekTask)) {
    Write-Host 'FAIL  -DeepseekTask is required for mode deepseek/all'
    return $false
  }
  if (-not (Test-Path -LiteralPath $dshScript -PathType Leaf)) {
    Write-Host "FAIL  dsh-deepseek.ps1 not found: $dshScript"
    return $false
  }

  $ordersDir = Join-Path $ProjectDir '.codex-orders'
  if (-not (Test-Path -LiteralPath $ordersDir -PathType Container)) {
    try {
      New-Item -ItemType Directory -Path $ordersDir -Force -ErrorAction Stop | Out-Null
    } catch {
      Write-Host "FAIL  cannot create report directory '$ordersDir': $($_.Exception.Message)"
      return $false
    }
  }
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
  $report = Join-Path $ordersDir ($stamp + '-deepseek-review-findings.md')

  if ($AutoDeepseekChannel -and -not $script:DeepseekChannelExplicit) {
    $picked = Select-DeepseekChannel -ProjectDir $ProjectDir -Pool $DeepseekChannelPool
    if ([string]::IsNullOrWhiteSpace($picked)) {
      Write-Host 'FAIL  no DeepSeek channel is CLOSED and free (pool exhausted); stop instead of bypassing cooldown'
      return $false
    }
    $DeepseekChannel = $picked
    Write-Host ('deepseek-channel: ' + $DeepseekChannel + ' (auto by ProjectDir hash)')
  }

  # Placeholder only. Never write a real key into the script or the report.
  $env:MAGPIE_GATEWAY_KEY = 'local'

  $raw = ''
  $dshErrors = @()
  $exitCode = 0
  try {
    if ($Probe) {
      $raw = & $dshScript -Probe -PermissionMode 'read-only' -TimeoutMs $DeepseekTimeoutMs -StateDir (Join-Path $stateDir 'deepseek-recovery-state') -ToolsDir $toolsDir -Model $DeepseekModel -Channel $DeepseekChannel -DeepseekRecoveryPhase $DeepseekRecoveryPhase -ErrorVariable dshErrors 2>&1 | Out-String
    } else {
      $raw = & $dshScript -Task $DeepseekTask -PermissionMode 'read-only' -TimeoutMs $DeepseekReviewTimeoutMs -StateDir (Join-Path $stateDir 'deepseek-recovery-state') -ToolsDir $toolsDir -Model $DeepseekModel -MaxTokens $DeepseekMaxTokens -Channel $DeepseekChannel -DeepseekRecoveryPhase $DeepseekRecoveryPhase -ErrorVariable dshErrors 2>&1 | Out-String
    }
    $exitCode = $LASTEXITCODE
  } catch {
    $dshErrors += $_
    $raw = 'EXCEPTION: ' + $_.Exception.Message
  }

  $cleanRaw = Get-CleanOutput -Text $raw
  $fallbackRaw = ''
  $fallbackClean = ''
  $fallbackResult = ''
  $taskFingerprint = if ($Probe) { '<probe: OK>' } else {
    $taskHash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$DeepseekTask))).Replace('-', '').ToLowerInvariant()
    '<len=' + $DeepseekTask.Length + ' sha256=' + $taskHash + '>'
  }

  $header = @(
    '# DeepSeek review - raw output',
    '',
    ('Generated: ' + (Get-Date -Format 'o')),
    ('Task: ' + $taskFingerprint),
    ('Invocation: dsh-deepseek.ps1 ' + $(if ($Probe) { '-Probe' } else { '-Task <text>' }) + ' -PermissionMode read-only -TimeoutMs ' + $(if ($Probe) { $DeepseekTimeoutMs } else { $DeepseekReviewTimeoutMs }) + ' -StateDir ' + (Join-Path $stateDir 'deepseek-recovery-state') + ' -ToolsDir ' + $toolsDir + ' -Model ' + $DeepseekModel + ' -MaxTokens ' + $DeepseekMaxTokens + ' -Channel ' + $DeepseekChannel + ' -DeepseekRecoveryPhase ' + $DeepseekRecoveryPhase),
    '',
    '--- BEGIN RAW OUTPUT (verbatim) ---',
    ''
  ) -join "`r`n"
  $footer = "`r`n--- END RAW OUTPUT ---`r`n"

  if ($exitCode -ne 0 -and $FallbackWorkbuddy -and -not $Probe) {
    $microPrompt = '降级微审：只读这份审查输入，只检查问题所问的一点，输出 PASS 或 FAIL 或 无法判定，最多2行。不要解释，不要改文件，不要跑构建。' + "`n" + $DeepseekTask
    try {
      $env:MAGPIE_GATEWAY_KEY = 'local'
      $fallbackRaw = & $nodeExe $wbCli -p -y --output-format json --model $wbModel --max-turns 4 $microPrompt 2>&1 | Out-String
    } catch {
      $fallbackRaw = 'EXCEPTION: ' + $_.Exception.Message
    }
    $fallbackClean = Get-CleanOutput -Text $fallbackRaw
    $resultMatch = [regex]::Match($fallbackClean, '"result"\s*:\s*"([^"]*)"')
    if ($resultMatch.Success) { $fallbackResult = $resultMatch.Groups[1].Value.Trim() }
    if ([string]::IsNullOrWhiteSpace($fallbackResult)) {
      $lines = @($fallbackClean -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      if ($lines.Count -gt 0) { $fallbackResult = $lines[-1].Trim() }
    }
    if ($fallbackResult.Length -gt 500) { $fallbackResult = $fallbackResult.Substring(0, 500) + '...' }
    $fallbackBlock = @(
      '--- BEGIN DEGRADED MICRO-REVIEW (WorkBuddy) ---',
      'Label: WorkBuddy degraded micro-review; not a DeepSeek PASS.',
      ('Result: ' + $fallbackResult),
      'Raw output omitted from report.',
      '--- END DEGRADED MICRO-REVIEW ---'
    ) -join "`r`n"
    $footer = "`r`n" + $fallbackBlock + "`r`n" + $footer
  }

  try {
    [IO.File]::WriteAllText($report, $header + [string]$raw + $footer, [System.Text.UTF8Encoding]::new($false))
  } catch {
    Write-Host "FAIL  cannot write report '$report': $($_.Exception.Message)"
    return $false
  }

  $script:DeepseekReport = $report
  Write-Host "DeepSeek raw output written to: $report"
  Write-Host $cleanRaw

  $probeOk = $Probe -and $cleanRaw -match '\[status=OK\]' -and $cleanRaw -match '\[probe=OK\]'
  $formalOk = (-not $Probe) -and $exitCode -eq 0 -and $cleanRaw -match '\[channel=magpie-http\]' -and $cleanRaw -match '\[status=OK\]'
  if ($probeOk -or $formalOk) {
    Write-Host 'PASS  deepseek dispatch completed'
    return $true
  }

  if ($FallbackWorkbuddy -and -not $Probe -and -not [string]::IsNullOrWhiteSpace($fallbackRaw)) {
    Write-Host 'FAIL  DeepSeek main review failed; WorkBuddy degraded micro-review written to report. Not a DeepSeek PASS.'
    return $false
  }
  Write-Host 'FAIL  deepseek dispatch did not return a clean final output'
  return $false
}

function Get-GlmLatestWorkbuddyLog {
  param([string]$StatePath)
  if ([string]::IsNullOrWhiteSpace($StatePath) -or -not (Test-Path -LiteralPath $StatePath -PathType Container)) { return '缺失' }
  $log = Get-ChildItem -LiteralPath $StatePath -Filter 'workbuddy-*.log' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($null -eq $log) { return '缺失' }
  return $log.FullName
}

function Get-GlmChannelStatus {
  param([string]$StatePath, [string]$Channel)
  if ([string]::IsNullOrWhiteSpace($StatePath)) { return '缺失' }
  $stateFile = Join-Path $StatePath ($Channel + '.state.json')
  if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) { return '缺失' }
  try {
    $state = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($null -ne $state -and -not [string]::IsNullOrWhiteSpace([string]$state.status)) { return [string]$state.status }
  } catch {
    return '缺失'
  }
  return '缺失'
}

function Get-GlmEvidencePack {
  param(
    [string]$OrderPath,
    [string[]]$WriteTargets,
    [string]$StatePath,
    [string]$DeepseekReport,
    [string]$EvidenceFile
  )
  $evidenceFileText = if ([string]::IsNullOrWhiteSpace($EvidenceFile)) { '缺失' } elseif (Test-Path -LiteralPath $EvidenceFile -PathType Leaf) { [IO.Path]::GetFullPath($EvidenceFile) } else { ('指定但不存在：' + $EvidenceFile) }
  $evidenceProvided = $evidenceFileText -ne '缺失' -and $evidenceFileText -notlike '指定但不存在*'
  $evidenceBody = if ($evidenceProvided) { Get-Content -LiteralPath $EvidenceFile -Raw -Encoding UTF8 } else { '' }
  $orderText = if ([string]::IsNullOrWhiteSpace($OrderPath) -or -not (Test-Path -LiteralPath $OrderPath -PathType Leaf)) { '缺失' } else { [IO.Path]::GetFullPath($OrderPath) }
  $scopeText = if ($null -eq $WriteTargets -or $WriteTargets.Count -eq 0) { '缺失' } else { ($WriteTargets -join '; ') }
  $gateText = if (-not $script:WorkbuddyGateChecked) { '缺失' } elseif ($script:WorkbuddyGatePassed) { '脚本已检查：PASS' } else { '脚本已检查：FAIL' }
  $deepseekText = if ([string]::IsNullOrWhiteSpace($DeepseekReport)) { '缺失' } else { $DeepseekReport }
  $channelText = 'magpie=' + (Get-GlmChannelStatus -StatePath $StatePath -Channel 'magpie') +
    '; magpie-2=' + (Get-GlmChannelStatus -StatePath $StatePath -Channel 'magpie-2') +
    '; workbuddy=' + (Get-GlmChannelStatus -StatePath $StatePath -Channel 'workbuddy') +
    '; glm=' + (Get-GlmChannelStatus -StatePath $StatePath -Channel 'glm')
  $gateCardText = if ($evidenceProvided) { '见下方 -GlmEvidenceFile 原文' } else { '脚本未自动采集，需 Codex 补证' }
  $diffText = if ($evidenceProvided) { '见下方 -GlmEvidenceFile 原文' } else { '脚本未自动采集，需 Codex 补证' }
  $acceptText = if ($evidenceProvided) { '见下方 -GlmEvidenceFile 原文' } else { '缺失，需 Codex 补证' }
  $lines = @(
    ('stage：' + $GlmStage),
    ('case_id：' + $script:GlmCaseId),
    ('工单路径：' + $orderText),
    ('协作门禁卡原文：' + $gateCardText),
    ('派单前检查卡：' + $(if ($evidenceProvided -and -not $script:WorkbuddyGateChecked) { '见下方 -GlmEvidenceFile 原文' } else { $gateText })),
    ('允许改动范围：' + $scopeText),
    ('实际 diff：' + $diffText),
    ('WorkBuddy 日志：' + (Get-GlmLatestWorkbuddyLog -StatePath $StatePath)),
    ('Codex 本地验收：' + $acceptText),
    ('DeepSeek 报告：' + $(if ($evidenceProvided -and [string]::IsNullOrWhiteSpace($DeepseekReport)) { '见下方 -GlmEvidenceFile 原文' } else { $deepseekText })),
    ('通道状态：' + $channelText + '；CLOSED=正常'),
    '收件箱/台账拟写内容：无，GLM 不写台账'
  )
  if ($evidenceProvided) {
    $lines += ''
    $lines += ('--- -GlmEvidenceFile 原文开始（' + $evidenceFileText + '）---')
    $lines += $evidenceBody
    $lines += '--- -GlmEvidenceFile 原文结束 ---'
  } elseif (-not [string]::IsNullOrWhiteSpace($EvidenceFile)) {
    $lines += ('-GlmEvidenceFile：' + $evidenceFileText)
  }
  return ($lines -join "`r`n")
}

function Invoke-GlmAudit {
  if (-not (Test-Path -LiteralPath $glmScript -PathType Leaf)) {
    Write-Host "FAIL  glm-audit.ps1 not found: $glmScript"
    return $false
  }
  $glmWriteTargets = @()
  if (-not [string]::IsNullOrWhiteSpace($OrderFile) -and (Test-Path -LiteralPath $OrderFile -PathType Leaf)) {
    $glmWriteTargets = @(Get-WorkbuddyWriteTargets -OrderPath $OrderFile)
  }
  $ordersDir = Join-Path $ProjectDir '.codex-orders'
  if (-not (Test-Path -LiteralPath $ordersDir -PathType Container)) {
    try { New-Item -ItemType Directory -Path $ordersDir -Force -ErrorAction Stop | Out-Null }
    catch {
      Write-Host "FAIL  cannot create report directory '$ordersDir': $($_.Exception.Message)"
      return $false
    }
  }

  $glmErrors = @()
  $glmRaw = ''
  $glmExit = 0
  try {
    if ($Probe) {
      $glmRaw = & $glmScript -Probe -ToolsDir $toolsDir -StateDir $stateDir -ErrorVariable glmErrors 2>&1 | Out-String
    } else {
      $pack = Get-GlmEvidencePack -OrderPath $OrderFile -WriteTargets $glmWriteTargets -StatePath $stateDir -DeepseekReport $script:DeepseekReport -EvidenceFile $GlmEvidenceFile
      $glmRaw = & $glmScript -ProjectDir $ProjectDir -CaseId $script:GlmCaseId -Stage $GlmStage -EvidenceText $pack -ToolsDir $toolsDir -StateDir $stateDir -ErrorVariable glmErrors 2>&1 | Out-String
    }
    $glmExit = $LASTEXITCODE
  } catch {
    $glmErrors += $_
    $glmRaw = 'EXCEPTION: ' + $_.Exception.Message
  }

  $trimmedGlmRaw = ([string]$glmRaw).Trim()
  if (-not [string]::IsNullOrWhiteSpace($trimmedGlmRaw)) { Write-Host $trimmedGlmRaw }
  if ($glmErrors.Count -gt 0) {
    $detail = @($glmErrors | ForEach-Object { $_.Exception.Message }) -join '; '
    Write-Host ('WARN  GLM audit stderr: ' + $detail)
  }

  if ($Probe) { return ($glmExit -eq 0) }
  $script:GlmExitCode = $glmExit
  if ($glmExit -eq 0) { Write-Host 'GLM audit verdict: 流程合规 / 继续'; return $true }
  if ($glmExit -eq 2) { Write-Host 'GLM audit verdict: 证据不足 / 补证据; pipeline blocked'; return $false }
  if ($glmExit -eq 3) { Write-Host 'GLM audit verdict: 流程违规 / 停止; pipeline blocked'; return $false }
  if ($glmExit -eq 1) { Write-Host 'GLM audit degraded; pipeline blocked'; return $false }
  if ($glmExit -eq 4) { Write-Host 'GLM audit channel BUSY/OPEN; pipeline blocked'; return $false }
  return $false
}

function Write-GlmNextStep {
  param([int]$Code, [string]$Rerun)
  switch ($Code) {
    2 { Write-Host ('NEXT: GLM verdict = evidence insufficient. Supply the missing evidence (e.g. run -Mode deepseek), then re-run: ' + $Rerun + ' -Mode all') }
    3 { Write-Host ('NEXT: GLM verdict = process violation. Fix the violation, then re-run: ' + $Rerun + ' -Mode all') }
    4 { Write-Host ('NEXT: GLM channel BUSY/OPEN. Wait for cooldown, then re-run: ' + $Rerun + ' -Mode glm-audit') }
    default { Write-Host ('NEXT: GLM audit degraded (protocol/channel). Re-run: ' + $Rerun + ' -Mode glm-audit') }
  }
}

$rerunBase = "three-way-collab.ps1 -ProjectDir '$ProjectDir'" + $(if ([string]::IsNullOrWhiteSpace($OrderFile)) { '' } else { " -OrderFile '$OrderFile'" })

switch ($Mode) {
  'precheck' {
    if (Invoke-Precheck) { exit 0 } else { exit 1 }
  }
  'workbuddy' {
    if (Invoke-Workbuddy) { exit 0 } else { exit 1 }
  }
  'deepseek' {
    if (Invoke-Deepseek) { exit 0 } else { exit 1 }
  }
  'glm-audit' {
    if (Invoke-GlmAudit) { exit 0 }
    elseif ($script:GlmExitCode -in @(2,3,4)) { Write-GlmNextStep -Code $script:GlmExitCode -Rerun $rerunBase; exit $script:GlmExitCode }
    else { Write-GlmNextStep -Code 1 -Rerun $rerunBase; exit 1 }
  }
  'all' {
    if (-not (Invoke-Precheck)) {
      Write-Host 'SUMMARY: FAIL (stopped at precheck)'
      Write-Host ('NEXT: precheck gate failed. Fix gate issues, then re-run: ' + $rerunBase + ' -Mode all')
      exit 1
    }
    if (-not (Invoke-Workbuddy)) {
      Write-Host 'SUMMARY: FAIL (stopped at workbuddy)'
      Write-Host ('NEXT: WorkBuddy step failed. Re-run just that step: ' + $rerunBase + ' -Mode workbuddy  (then ' + $rerunBase + ' -Mode all)')
      exit 1
    }
    if (-not (Invoke-Deepseek)) {
      Write-Host 'SUMMARY: FAIL (stopped at deepseek)'
      Write-Host ('NEXT: DeepSeek step failed. Check channel, re-run: ' + $rerunBase + ' -Mode deepseek  (then ' + $rerunBase + ' -Mode all)')
      exit 1
    }
    if (-not $NoGlm -and -not (Invoke-GlmAudit)) {
      Write-Host 'SUMMARY: FAIL (stopped at glm-audit)'
      Write-GlmNextStep -Code $script:GlmExitCode -Rerun $rerunBase
      exit 1
    }
    Write-Host '=== SUMMARY ==='
    Write-Host 'precheck: PASS'
    Write-Host 'workbuddy: PASS'
    Write-Host ('deepseek: PASS ; report: ' + $script:DeepseekReport)
    if (-not $NoGlm) { Write-Host 'glm-audit: PASS (hard gate)' }
    Write-Host 'RESULT: PASS'
    exit 0
  }
}
