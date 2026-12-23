<#
.SYNOPSIS
Serialized WorkBuddy dispatch queue with a single active worker.

.DESCRIPTION
Producers append JSONL requests. One worker claims the oldest eligible request
and invokes three-way-collab.ps1 -Mode workbuddy. BUSY, CIRCUIT_OPEN and
HALF_OPEN wait for the channel; split-required failures are not retried.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('enqueue','enqueue-auto','worker','status')][string]$Action,
  [string]$ProjectDir = '',
  [string]$OrderFile = '',
  [string]$RequestId = '',
  [int]$Priority = 100,
  [int]$WorkbuddyMaxTurns = 30,
  [int]$WorkbuddyTimeoutMs = 300000,
  [int]$MaxAttempts = 5,
  [switch]$SkipWorkbuddyGate,
  [string]$StateDir = '',
  [string]$ToolsDir = '',
  [int]$PollSeconds = 2,
  [int]$SinglePass = 0,
  [switch]$Resident,
  [string]$ResultFile = '',
  [string]$CloudAssistModel = 'auto/minimax-m3.1-flash',
  [int]$MaxWorkers = 2,
  [int]$IdleTimeoutSeconds = 900,
  [string]$Channel = 'workbuddy',
  [string]$DependsOn = ''
)

$ErrorActionPreference = 'Stop'

$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { (Resolve-Path -LiteralPath $ToolsDir).Path } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { (Resolve-Path -LiteralPath $env:AGENT_TOOLS_DIR).Path } else { $scriptToolsDir }
$stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { [IO.Path]::GetFullPath($StateDir) } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { [IO.Path]::GetFullPath($env:AGENT_CHANNEL_STATE_DIR) } else { Join-Path $toolsDir 'channel-state' }
$channelDir = if ($Channel -eq 'workbuddy') { 'dispatch-queue' } else { 'dispatch-queue-' + $Channel }
$queueDir = Join-Path $stateDir $channelDir
$queuePath = Join-Path $queueDir 'workbuddy.jsonl'
$workerLockPath = Join-Path $queueDir 'worker.lock'
$statePath = Join-Path $queueDir 'queue-state.json'
$queueLockPath = Join-Path $queueDir 'queue.lock'
$resultsDir = Join-Path $queueDir 'results'
$logsDir = Join-Path $queueDir 'logs'
$wrapperPath = Join-Path $toolsDir 'three-way-collab.ps1'

function New-QueueDirectories {
  foreach ($path in @($queueDir, $resultsDir, $logsDir)) {
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
      New-Item -ItemType Directory -Path $path -Force | Out-Null
    }
  }
  if (-not (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
    [IO.File]::WriteAllText($queuePath, '', [Text.UTF8Encoding]::new($false))
  }
}

function Read-JsonLines {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
  $items = @()
  foreach ($line in [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $items += ($line | ConvertFrom-Json) } catch { }
  }
  return $items
}

function Write-JsonLines {
  param([string]$Path, $Items)
  $lines = @()
  foreach ($item in $Items) { $lines += ($item | ConvertTo-Json -Depth 8 -Compress) }
  [IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
}

function Write-QueueState {
  param([string]$Status, [string]$Reason, [string]$RequestId = '', [string]$ResultPath = '')
  $payload = [ordered]@{
    status = $Status
    reason = $Reason
    requestId = $RequestId
    resultPath = $ResultPath
    updatedAt = (Get-Date -Format 'o')
  }
  $json = $payload | ConvertTo-Json -Depth 5 -Compress
  [IO.File]::WriteAllText($statePath, $json, [Text.UTF8Encoding]::new($false))
}

function Write-Result {
  param($Request, [string]$Status, [string]$Reason, [string]$Stdout, [string]$Stderr, [string]$CloudAssist = '')
  $resultName = if (-not [string]::IsNullOrWhiteSpace($Request.resultFile)) { [IO.Path]::GetFileName($Request.resultFile) } else { ([string]$Request.id) + '.result.json' }
  $resultPath = Join-Path $resultsDir $resultName
  $payload = [ordered]@{
    id = $Request.id
    projectDir = $Request.projectDir
    orderFile = $Request.orderFile
    status = $Status
    reason = $Reason
    exitCode = $Request.lastExitCode
    attempts = $Request.attempts
    stdout = $Stdout
    stderr = $Stderr
    cloudAssist = $CloudAssist
    completedAt = (Get-Date -Format 'o')
  }
  [IO.File]::WriteAllText($resultPath, ($payload | ConvertTo-Json -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
  return $resultPath
}

function Get-WorkerSlotPath {
  param([int]$Slot)
  return Join-Path $queueDir ('worker-' + $Slot + '.lock')
}

function New-WorkerSlotLock {
  param([int]$Slot)
  # 第 2 步：N worker 信号量——每个 slot 一个独立锁文件，N 个 worker 可并行
  $path = Get-WorkerSlotPath -Slot $Slot
  if (-not (Test-Path -LiteralPath $queueDir -PathType Container)) { New-QueueDirectories }
  try {
    $handle = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $bytes = [Text.Encoding]::UTF8.GetBytes(([string]$PID) + '|' + (Get-Date -Format 'o'))
    $handle.SetLength(0)
    $handle.Write($bytes, 0, $bytes.Length)
    $handle.Flush()
    return @{ Acquired = $true; Handle = $handle; Path = $path }
  } catch {
    return @{ Acquired = $false; Handle = $null; Path = $path }
  }
}

function Acquire-AnyWorkerSlot {
  param([int]$MaxWorkers)
  # 按 slot 0..N-1 尝试获取一个空闲 worker 槽位
  for ($slot = 0; $slot -lt $MaxWorkers; $slot++) {
    $lock = New-WorkerSlotLock -Slot $slot
    if ($lock.Acquired) { return $lock }
  }
  return @{ Acquired = $false; Handle = $null; Path = '' }
}

function Get-FileMutexPath {
  param([string]$File)
  # 第 2 步：文件互斥表——每个被声明的目标文件一个互斥锁，跨 worker 串行化同文件
  $hash = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($File.ToLowerInvariant())
    $digest = (($hash.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
    return Join-Path $queueDir ('flock-' + $digest.Substring(0,16) + '.lock')
  } finally { $hash.Dispose() }
}

function Acquire-FileMutex {
  param([string[]]$Files)
  # 原子获取一组文件互斥锁；任一失败则全部释放返回 false（防死锁）
  $acquired = New-Object System.Collections.Generic.List[object]
  try {
    foreach ($f in $Files) {
      $path = Get-FileMutexPath -File $f
      if (-not (Test-Path -LiteralPath $queueDir -PathType Container)) { New-QueueDirectories }
      $handle = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
      $acquired.Add(@{ Path = $path; Handle = $handle })
    }
    return @{ Acquired = $true; Handles = $acquired }
  } catch {
    foreach ($h in $acquired) { $h.Handle.Close(); $h.Handle.Dispose() }
    return @{ Acquired = $false; Handles = $null }
  }
}

function Release-FileMutex {
  param($Handles)
  if ($null -eq $Handles) { return }
  foreach ($h in $Handles) {
    try { $h.Handle.Close(); $h.Handle.Dispose() } catch { }
  }
}

function Get-ProjectMutexPath {
  param([string]$ProjectDir)
  # 项目级互斥：跨通道共享（放 toolsDir 而非每通道 queueDir），同一项目同时只允许一个 worker 施工。
  # 否则多通道同项目并行时，three-way-collab 的整仓 git status scope 校验会把对方改动误判为 SCOPE_VIOLATION。
  $hash = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($ProjectDir.ToLowerInvariant())
    $digest = (($hash.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
  } finally { $hash.Dispose() }
  $lockDir = Join-Path $toolsDir '.queue-locks'
  if (-not (Test-Path -LiteralPath $lockDir -PathType Container)) { New-Item -ItemType Directory -Path $lockDir -Force | Out-Null }
  return Join-Path $lockDir ('project-' + $digest.Substring(0,16) + '.lock')
}

function Acquire-ProjectMutex {
  param([string]$ProjectDir)
  # 空项目路径无法定位，直接放行（不误锁）。拿到返回 handle，释放由调用方对称 Release。
  if ([string]::IsNullOrWhiteSpace($ProjectDir)) { return @{ Acquired = $true; Handle = $null } }
  $path = Get-ProjectMutexPath -ProjectDir $ProjectDir
  try {
    $handle = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
    return @{ Acquired = $true; Handle = $handle }
  } catch {
    return @{ Acquired = $false; Handle = $null }
  }
}

function Release-ProjectMutex {
  param($Handle)
  if ($null -eq $Handle) { return }
  try { $Handle.Close(); $Handle.Dispose() } catch { }
}

function Get-OrderProjectDir {
  param([string]$OrderFile)
  if ([string]::IsNullOrWhiteSpace($OrderFile)) { return '' }
  try {
    $full = [IO.Path]::GetFullPath($OrderFile)
    $ordersDir = [IO.Path]::GetDirectoryName($full)
    $parent = [IO.Path]::GetDirectoryName($ordersDir)
    return $parent
  } catch { return '' }
}

function Get-OrderWriteTargets {
  param([string]$OrderFile)
  # 复用 three-way 的范围解析规则：读 ## 4 段里的绝对路径
  $content = ''
  if (Test-Path -LiteralPath $OrderFile -PathType Leaf) {
    try { $content = [IO.File]::ReadAllText($OrderFile) } catch { $content = '' }
  }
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

function New-QueueLock {
  if (-not (Test-Path -LiteralPath $queueDir -PathType Container)) { New-QueueDirectories }
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  while ([DateTime]::UtcNow -lt $deadline) {
    try {
      $handle = [IO.File]::Open($queueLockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
      return @{ Acquired = $true; Handle = $handle }
    } catch {
      Start-Sleep -Milliseconds 100
    }
  }
  return @{ Acquired = $false; Handle = $null }
}

function Test-StaleRunning {
  param($Item, [datetime]$Now)
  $updatedAt = [datetime]::MinValue
  if (-not [datetime]::TryParse([string]$Item.updatedAt, [ref]$updatedAt)) { return $true }
  $timeoutMs = 300000.0
  [double]::TryParse([string]$Item.timeoutMs, [ref]$timeoutMs) | Out-Null
  $staleAfterSeconds = [Math]::Max(60, ($timeoutMs / 1000) + 60)
  return (($Now - $updatedAt).TotalSeconds -gt $staleAfterSeconds)
}

function Test-DirectWorkbuddyMode {
  param([string[]]$Arguments)
  for ($index = 0; $index -lt $Arguments.Count; $index++) {
    $token = [string]$Arguments[$index]
    if ($token -eq '-Mode' -or $token -eq '--Mode') {
      if ($index + 1 -lt $Arguments.Count -and [string]$Arguments[$index + 1] -eq 'workbuddy') { return $true }
    }
    if ($token -like '-Mode=workbuddy' -or $token -like '--Mode=workbuddy') { return $true }
  }
  return $false
}

function Assert-DirectWorkbuddyAllowed {
  param([string[]]$Arguments)
  if (-not (Test-DirectWorkbuddyMode -Arguments $Arguments)) { return }
  $hasQueueBypass = $false
  foreach ($token in $Arguments) {
    if ([string]$token -like '*AllowDirectWorkbuddy*' -or [string]$token -like '*use-queue=false*') { $hasQueueBypass = $true }
  }
  if ($env:ALLOW_DIRECT_WORKBUDDY -eq '1' -or $env:WORKBUDDY_USE_QUEUE -eq '0') { $hasQueueBypass = $true }
  if ($hasQueueBypass) { return }
  Write-Host 'FAIL  Direct WorkBuddy dispatch is disabled. Enqueue with workbuddy-dispatch-queue.ps1 -Action enqueue.'
  Write-Host 'FAIL  Only the queue worker may call three-way-collab.ps1 -Mode workbuddy.'
  exit 3
}

function Get-DeadDependents {
  param($Items)
  $deadStates = @('FAILED_SPLIT_REQUIRED', 'CANCELLED', 'FAILED_RECOVERY', 'BLOCKED_BY_DEAD_DEP')
  $blockedIds = @{}
  $changed = $true
  while ($changed) {
    $changed = $false
    foreach ($item in $Items) {
      if ($item.state -notin @('QUEUED', 'WAIT_COOLDOWN') -or $blockedIds.ContainsKey([string]$item.id)) { continue }
      $dep = [string]$item.dependsOn
      if ([string]::IsNullOrWhiteSpace($dep)) { continue }
      if ($blockedIds.ContainsKey($dep)) {
        $blockedIds[[string]$item.id] = $dep
        $changed = $true
        continue
      }
      $depItem = @($Items | Where-Object { $_.id -eq $dep })[0]
      if ($null -eq $depItem -or $depItem.state -in $deadStates) {
        $blockedIds[[string]$item.id] = $dep
        $changed = $true
      }
    }
  }
  return @($Items | Where-Object { $blockedIds.ContainsKey([string]$_.id) })
}

function Get-DedupedItems {
  param($Items)
  return @($Items | Group-Object -Property id | ForEach-Object {
    $running = @($_.Group | Where-Object { $_.state -eq 'RUNNING' })
    if ($running.Count -gt 0) { $running[0] } else { $_.Group[0] }
  })
}

function Get-KnownChannels {
  param([string]$BaseStateDir)
  $channels = @([pscustomobject]@{ Name = 'workbuddy'; StateDir = $BaseStateDir })
  $parentDir = Split-Path -Parent $BaseStateDir
  foreach ($dir in @(Get-ChildItem -LiteralPath $parentDir -Directory -Filter 'channel-state-*' -ErrorAction SilentlyContinue)) {
    foreach ($queueDir in @(Get-ChildItem -LiteralPath $dir.FullName -Directory -Filter 'dispatch-queue-*' -ErrorAction SilentlyContinue)) {
      $channels += [pscustomobject]@{ Name = ($queueDir.Name -replace '^dispatch-queue-', ''); StateDir = $dir.FullName }
    }
  }
  return @($channels)
}

function Test-ChannelUsable {
  param([string]$ChannelStateDir, [string]$ChannelName)
  $statePath = Join-Path $ChannelStateDir ($ChannelName + '.state.json')
  if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return $true }
  try {
    $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$state.status -eq 'OPEN') {
      $until = [datetime]::MinValue
      if ([datetime]::TryParse([string]$state.cooldownUntil, [ref]$until) -and $until -gt (Get-Date)) { return $false }
    }
    if ([string]$state.status -eq 'HALF_OPEN') { return $false }
  } catch { }
  return $true
}

function Select-EnqueueChannel {
  param($Channels, [string]$DependsOn = '')
  # Dependency chains are looked up per-channel, so a dependent order must land in
  # the same channel as its dependency or dependsOn validation/dedup breaks.
  if (-not [string]::IsNullOrWhiteSpace($DependsOn)) {
    $affinity = Find-OrderChannel -Channels $Channels -OrderId $DependsOn
    if ($null -ne $affinity) { return $affinity }
  }
  $usable = @($Channels | Where-Object { Test-ChannelUsable -ChannelStateDir $_.StateDir -ChannelName $_.Name })
  if ($usable.Count -gt 0) {
    # Least-loaded usable channel first; ties fall back to main-then-B/C/D priority.
    $ordered = @()
    foreach ($preferred in @('workbuddy', 'workbuddy-b', 'workbuddy-c', 'workbuddy-d')) {
      $hit = @($usable | Where-Object { $_.Name -eq $preferred })
      if ($hit.Count -gt 0) { $ordered += $hit[0] }
    }
    foreach ($u in $usable) { if (-not @($ordered | Where-Object { $_.Name -eq $u.Name }).Count) { $ordered += $u } }
    $best = $ordered[0]
    $bestPending = Get-ChannelPendingCount -StateDir $best.StateDir -Name $best.Name
    foreach ($u in $ordered) {
      $pending = Get-ChannelPendingCount -StateDir $u.StateDir -Name $u.Name
      if ($pending -lt $bestPending) { $best = $u; $bestPending = $pending }
    }
    return $best
  }
  return $Channels[0]
}

function Get-ChannelQueuePath {
  param([string]$StateDir, [string]$Name)
  $channelDir = if ($Name -eq 'workbuddy') { 'dispatch-queue' } else { 'dispatch-queue-' + $Name }
  return (Join-Path (Join-Path $StateDir $channelDir) 'workbuddy.jsonl')
}

function Get-ChannelPendingCount {
  param([string]$StateDir, [string]$Name)
  $path = Get-ChannelQueuePath -StateDir $StateDir -Name $Name
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return 0 }
  $count = 0
  foreach ($line in [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $o = $line | ConvertFrom-Json } catch { continue }
    if ($o.state -in @('QUEUED', 'WAIT_COOLDOWN')) { $count++ }
  }
  return $count
}

function Find-OrderChannel {
  param($Channels, [string]$OrderId)
  foreach ($ch in $Channels) {
    $path = Get-ChannelQueuePath -StateDir $ch.StateDir -Name $ch.Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    foreach ($line in [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8)) {
      if ([string]::IsNullOrWhiteSpace($line)) { continue }
      try { $o = $line | ConvertFrom-Json } catch { continue }
      if ([string]$o.id -eq $OrderId) { return $ch }
    }
  }
  return $null
}

function Get-QueueBlockedReason {
  param($Items)
  if (@($Items | Where-Object { $_.state -eq 'RUNNING' }).Count -gt 0) { return '' }
  $deadDependents = @(Get-DeadDependents -Items $Items)
  if ($deadDependents.Count -gt 0) {
    return 'blocked_by=dep_dead:' + ([string]$deadDependents[0].dependsOn)
  }
  $waiting = @($Items | Where-Object { $_.state -eq 'WAIT_COOLDOWN' } | Sort-Object -Property @{
    Expression = {
      $waitUntil = [datetime]::MinValue
      if ([datetime]::TryParse([string]$_['waitUntil'], [ref]$waitUntil)) { return $waitUntil }
      return [datetime]::MaxValue
    }
  })
  foreach ($item in $waiting) {
    $waitUntil = [datetime]::MinValue
    if ([datetime]::TryParse([string]$item.waitUntil, [ref]$waitUntil)) {
      $displayUntil = if ($waitUntil.Kind -eq [DateTimeKind]::Utc) { $waitUntil.ToLocalTime() } else { $waitUntil }
      return 'cooldown_until=' + $displayUntil.ToString('HH:mm')
    }
  }
  return 'no eligible requests'
}

function Invoke-CloudAssist {
  param($Request, [string]$Reason, $DispatchOutput)
  $cloudScript = Join-Path $toolsDir 'magpie-cloud-chat.ps1'
  if (-not (Test-Path -LiteralPath $cloudScript -PathType Leaf)) { return }
  $orderText = ''
  if (Test-Path -LiteralPath ([string]$Request.orderFile) -PathType Leaf) {
    $orderText = [IO.File]::ReadAllText([string]$Request.orderFile, [Text.Encoding]::UTF8)
  }
  $scope = ''
  $scopeMatch = [regex]::Match($orderText, '(?m)^## 4\. 可改动范围\s*\r?\n(?<body>[\s\S]*?)(?=\r?\n## 5\. 验收标准)')
  if ($scopeMatch.Success) { $scope = $scopeMatch.Groups['body'].Value.Trim() }
  $tail = ''
  $dispatchText = [string]$DispatchOutput
  if ($dispatchText.Length -gt 2500) { $tail = $dispatchText.Substring(0, 2500) } else { $tail = $dispatchText }
  $prompt = @'
WorkBuddy is unavailable. Produce a minimal implementation plan only. Do not edit files.
Return four short sections in English: 1) target file, 2) minimal change, 3) local verification command, 4) smallest split if still too large.

Dispatch reason: REASON

Writable scope:
SCOPE

Dispatch output tail:
TAIL
'@
  $prompt = $prompt.Replace('REASON', $Reason).Replace('SCOPE', $scope).Replace('TAIL', $tail)
  $promptPath = Join-Path $logsDir ((([string]$Request.id) + '.cloud-prompt.txt'))
  [IO.File]::WriteAllText($promptPath, $prompt, [Text.UTF8Encoding]::new($false))
  $outputPath = Join-Path $logsDir ((([string]$Request.id) + '.cloud.out.tmp'))
  $errorPath = Join-Path $logsDir ((([string]$Request.id) + '.cloud.err.tmp'))
  try {
    $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$cloudScript,'-Task',('Read the prompt file at ' + $promptPath + ' and follow it exactly.'),'-Model',$CloudAssistModel,'-TimeoutMs','90000','-MaxTokens','1536','-StateDir',$stateDir,'-ToolsDir',$toolsDir)
    $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -RedirectStandardOutput $outputPath -RedirectStandardError $errorPath -PassThru -WindowStyle Hidden
    $process.WaitForExit() | Out-Null
    return [string](Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)
  } catch {
    return ''
  } finally {
    Remove-Item -LiteralPath $outputPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errorPath -Force -ErrorAction SilentlyContinue
  }
}

Assert-DirectWorkbuddyAllowed -Arguments $args
New-QueueDirectories

switch ($Action) {
  'enqueue-auto' {
    $channels = @(Get-KnownChannels -BaseStateDir $stateDir)
    $selected = Select-EnqueueChannel -Channels $channels -DependsOn $DependsOn
    Write-Host ('[auto-channel=' + $selected.Name + '] stateDir=' + $selected.StateDir)
    $forwardArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Action','enqueue')
    foreach ($bound in $MyInvocation.BoundParameters.Keys) {
      if ($bound -in @('Action','Channel')) { continue }
      $value = $MyInvocation.BoundParameters[$bound]
      if ($value -is [switch] -and $value.IsPresent) { $forwardArgs += ('-' + $bound) }
      elseif ($value -is [array]) { $forwardArgs += ('-' + $bound); $forwardArgs += @($value | ForEach-Object { [string]$_ }) }
      else { $forwardArgs += ('-' + $bound); $forwardArgs += [string]$value }
    }
    $forwardArgs += @('-StateDir',$selected.StateDir,'-Channel',$selected.Name)
    & powershell.exe @forwardArgs
    exit $LASTEXITCODE
  }
  'enqueue' {
    $queueLock = New-QueueLock
    if (-not $queueLock.Acquired) { throw 'Queue lock unavailable; retry enqueue.' }
    try {
    if ([string]::IsNullOrWhiteSpace($ProjectDir) -or -not [IO.Path]::IsPathRooted($ProjectDir)) {
      throw 'ProjectDir must be an absolute path.'
    }
    if ([string]::IsNullOrWhiteSpace($OrderFile) -or -not [IO.Path]::IsPathRooted($OrderFile)) {
      throw 'OrderFile must be an absolute path.'
    }
    if (-not (Test-Path -LiteralPath $OrderFile -PathType Leaf)) { throw "OrderFile not found: $OrderFile" }
    if ($Priority -lt 0 -or $Priority -gt 999) { throw 'Priority must be between 0 and 999.' }
    if ($WorkbuddyMaxTurns -lt 1 -or $WorkbuddyMaxTurns -gt 30) { throw 'WorkbuddyMaxTurns must be between 1 and 30.' }
    if (-not [string]::IsNullOrWhiteSpace($ResultFile)) {
      $resolvedResult = [IO.Path]::GetFullPath($ResultFile)
      if (-not $resolvedResult.StartsWith($resultsDir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'ResultFile must be inside the queue results directory.'
      }
    }
    $items = @(Read-JsonLines -Path $queuePath)
    $duplicate = @($items | Where-Object { $_.state -in @('QUEUED','RUNNING','WAIT_COOLDOWN') -and $_.orderFile -eq $OrderFile })
    if ($duplicate.Count -gt 0) {
      Write-Host ('[status=ALREADY_QUEUED] id=' + $duplicate[0].id + ' state=' + $duplicate[0].state)
      Write-Host ('[result-path=' + (Join-Path $resultsDir ((([string]$duplicate[0].id) + '.result.json'))) + ']')
      exit 0
    }
    $id = if ([string]::IsNullOrWhiteSpace($RequestId)) { 'wbq-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8) } else { $RequestId }
    $idExists = @($items | Where-Object { $_.id -eq $id })
    if ($idExists.Count -gt 0) {
      throw "Request id already exists in queue: $id"
    }
    $request = [ordered]@{
      id = $id
      projectDir = $ProjectDir
      orderFile = $OrderFile
      priority = $Priority
      maxTurns = $WorkbuddyMaxTurns
      timeoutMs = $WorkbuddyTimeoutMs
      skipWorkbuddyGate = [bool]$SkipWorkbuddyGate
      resultFile = if ([string]::IsNullOrWhiteSpace($ResultFile)) { '' } else { [IO.Path]::GetFileName($ResultFile) }
      state = 'QUEUED'
      reason = ''
      waitUntil = ''
      attempts = 0
      maxAttempts = $MaxAttempts
      lastExitCode = $null
      createdAt = (Get-Date -Format 'o')
      updatedAt = (Get-Date -Format 'o')
      dependsOn = if ([string]::IsNullOrWhiteSpace($DependsOn)) { '' } else { $DependsOn }
    }
    # 第 4 步：校验 dependsOn 引用的前置工单 id 真实存在，否则本单会永久卡 QUEUED
    if (-not [string]::IsNullOrWhiteSpace($DependsOn)) {
      $depExists = @($items | Where-Object { $_.id -eq $DependsOn })
      if ($depExists.Count -eq 0) {
        throw "dependsOn target not found in queue: $DependsOn"
      }
    }
    $items += $request
    Write-JsonLines -Path $queuePath -Items $items
    Write-Host ('[status=QUEUED] id=' + $id + ' order=' + $OrderFile)
    Write-Host ('[cloud-assist-model=' + $CloudAssistModel + ']')
    Write-Host ('[result-path=' + (Join-Path $resultsDir ($id + '.result.json')) + ']')
    exit 0
    } finally {
      $queueLock.Handle.Dispose()
    }
  }
  'status' {
    $items = @(Read-JsonLines -Path $queuePath)
    # 第 2 步：worker 活跃数 = 已持有的 slot 锁数（slot-N.lock 被 FileShare.None 持有）
    $activeSlots = 0
    $slotHolders = @()
    for ($slot = 0; $slot -lt 8; $slot++) {
      $slotPath = Get-WorkerSlotPath -Slot $slot
      if (-not (Test-Path -LiteralPath $slotPath -PathType Leaf)) { continue }
      $held = $false
      $holder = ''
      try {
        $stream = [IO.File]::Open($slotPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
          $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
          try { $holder = $reader.ReadToEnd().Trim() } finally { $reader.Dispose() }
          $held = $true
        } finally { $stream.Dispose() }
      } catch {
        $held = $true
        $holder = 'ACTIVE'
      }
      if ($held) { $activeSlots++; $slotHolders += ('slot' + $slot + '=' + $holder) }
    }
    Write-Host ('[workers=' + $activeSlots + ']' + $(if ($slotHolders.Count -gt 0) { ' (' + ($slotHolders -join ', ') + ')' } else { '' }))
    if (Test-Path -LiteralPath $workerLockPath -PathType Leaf) {
      try {
        $stream = [IO.File]::Open($workerLockPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
          $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
          try { $legacy = $reader.ReadToEnd().Trim() } finally { $reader.Dispose() }
          if ($legacy) { Write-Host ('[legacy-worker-lock=' + $legacy + ']') }
        } finally { $stream.Dispose() }
      } catch { }
    }
    if ($items.Count -eq 0) { Write-Host '[queue=EMPTY]' }
    foreach ($item in $items) {
      $result = if ([string]::IsNullOrWhiteSpace([string]$item.resultFile)) { ([string]$item.id) + '.result.json' } else { [string]$item.resultFile }
      Write-Host ('[id=' + $item.id + '] [state=' + $item.state + '] [priority=' + $item.priority + '] [attempts=' + $item.attempts + '] [waitUntil=' + ([string]$item.waitUntil) + '] [order=' + $item.orderFile + '] [result=' + (Join-Path $resultsDir $result) + ']')
      if (-not [string]::IsNullOrWhiteSpace([string]$item.reason)) { Write-Host ('  [reason=' + $item.reason + ']') }
    }
    $queueFlow = Get-QueueBlockedReason -Items $items
    if ([string]::IsNullOrWhiteSpace($queueFlow)) { Write-Host '[queue_flow=working]' }
    else { Write-Host ('[blocked_by=' + $queueFlow + ']') }
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
      Write-Host ('[queue-state=' + (Get-Content -LiteralPath $statePath -Raw -Encoding UTF8).Trim() + ']')
    }
    exit 0
  }
  'worker' {
    if (-not (Test-Path -LiteralPath $wrapperPath -PathType Leaf)) { throw "Wrapper not found: $wrapperPath" }
    # 第 2 步：N worker 信号量——获取任一空闲 slot（默认 2 个 worker 可并行不同项目）
    $lock = Acquire-AnyWorkerSlot -MaxWorkers $MaxWorkers
    if (-not $lock.Acquired) {
      Write-Host ('[status=WORKER_BUSY] maxWorkers=' + $MaxWorkers)
      exit 0
    }
    try {
      Write-QueueState -Status 'WORKING' -Reason 'worker-loop'
      $passes = 0
      $idleSeconds = 0
      # 因资源忙(PROJECT_BUSY/FILE_BUSY)暂跳过的单：跨轮保留，让 worker 继续试后面的单；
      # 全部都在忙时清空重试。修“队头高优先级单等锁把整队饿死”的头阻塞。
      $skipSet = @{}
      while ($true) {
        $passes++
        if ($SinglePass -gt 0 -and $passes -gt $SinglePass) { break }
        $items = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
        $running = @($items | Where-Object { $_.state -eq 'RUNNING' })
        $now = Get-Date
        $staleRunning = @($running | Where-Object { Test-StaleRunning -Item $_ -Now $now })
        if ($staleRunning.Count -gt 0) {
          $recoverLock = New-QueueLock
          if (-not $recoverLock.Acquired) { throw 'Queue lock unavailable; retry worker.' }
          try {
            $freshItems = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
            $freshStale = @($freshItems | Where-Object { $_.state -eq 'RUNNING' -and (Test-StaleRunning -Item $_ -Now $now) })
            foreach ($item in $freshStale) {
              $item.state = 'FAILED_RECOVERY'
              $item.reason = 'RUNNING_RECOVERED_AFTER_WORKER_RESTART'
              $item.updatedAt = (Get-Date -Format 'o')
              $resultPath = Write-Result -Request $item -Status 'FAILED_RECOVERY' -Reason 'stale RUNNING after worker restart' -Stdout '' -Stderr ''
              Write-QueueState -Status 'FAILED' -Reason 'stale RUNNING recovered' -RequestId ([string]$item.id) -ResultPath $resultPath
            }
            if ($freshStale.Count -gt 0) { Write-JsonLines -Path $queuePath -Items $freshItems }
          } finally {
            $recoverLock.Handle.Dispose()
          }
          continue
        }
        $deadDependents = @(Get-DeadDependents -Items $items)
        if ($deadDependents.Count -gt 0) {
          $finishLock = New-QueueLock
          if (-not $finishLock.Acquired) { throw 'Queue lock unavailable; retry worker.' }
          try {
            $freshItems = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
            $freshDead = @(Get-DeadDependents -Items $freshItems)
            foreach ($deadItem in $freshDead) {
              $deadItem.state = 'BLOCKED_BY_DEAD_DEP'
              $deadItem.reason = 'DEPENDENCY_TERMINAL:' + ([string]$deadItem.dependsOn)
              $deadItem.updatedAt = (Get-Date -Format 'o')
              $deadItem | Add-Member -NotePropertyName cloudAssist -NotePropertyValue '' -Force
              $deadItem.cloudAssist = ''
              Write-Result -Request $deadItem -Status ([string]$deadItem.state) -Reason ([string]$deadItem.reason) -Stdout '' -Stderr '' -CloudAssist '' | Out-Null
              for ($index = 0; $index -lt $freshItems.Count; $index++) {
                if ($freshItems[$index].id -eq $deadItem.id) { $freshItems[$index] = $deadItem; break }
              }
              Write-Host ('[id=' + $deadItem.id + '] [state=BLOCKED_BY_DEAD_DEP] [dep=' + $deadItem.dependsOn + ']')
            }
            if ($freshDead.Count -gt 0) { Write-JsonLines -Path $queuePath -Items $freshItems }
          } finally {
            $finishLock.Handle.Dispose()
          }
          continue
        }
        $eligible = @($items | Where-Object {
          if ($_.state -eq 'QUEUED') { return $true }
          if ($_.state -ne 'WAIT_COOLDOWN') { return $false }
          $waitUntil = [datetime]::MinValue
          if ([datetime]::TryParse([string]$_.waitUntil, [ref]$waitUntil)) { return $waitUntil -le $now }
          return $false
                            } | Where-Object {
                              # 第 4 步：dependsOn 依赖顺序——前置工单未 DONE 则本单不可执行（review 等 construction）
                              $dep = [string]$_.dependsOn
                              if ([string]::IsNullOrWhiteSpace($dep)) { return $true }
                              $depDone = @($items | Where-Object { $_.id -eq $dep -and $_.state -eq 'DONE' })
                              return $depDone.Count -gt 0
        } | Sort-Object @{Expression={[int]$_.priority}}, @{Expression={[string]$_.createdAt}})
        $allEligible = @($eligible)
        if ($allEligible.Count -gt 0 -and @($allEligible | Where-Object { -not $skipSet.ContainsKey([string]$_.id) }).Count -eq 0) {
          # 所有可选单都在等锁：回 IDLE 睡一个轮询再重试，别空转
          $skipSet = @{}
          $idleSeconds += [Math]::Max(1, $PollSeconds)
          Write-QueueState -Status 'IDLE' -Reason 'all-eligible-busy'
          Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
          continue
        }
        $eligible = @($allEligible | Where-Object { -not $skipSet.ContainsKey([string]$_.id) })
        if ($eligible.Count -gt 0) { $idleSeconds = 0 }
        if ($eligible.Count -eq 0) {
          $idleSeconds += [Math]::Max(1, $PollSeconds)
          Write-QueueState -Status 'IDLE' -Reason (Get-QueueBlockedReason -Items $items)
          if ($SinglePass -le 0 -and -not $Resident -and $idleSeconds -ge $IdleTimeoutSeconds) {
            Write-Host ('[status=WORKER_IDLE_TIMEOUT] idleSeconds=' + $idleSeconds)
            break
          }
          if ($SinglePass -gt 0) { break }
          Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
          continue
        }
        $request = $eligible[0]
        # 第 2 步：文件互斥表——声明该工单目标文件的互斥锁，与其它 worker 串行化同文件
        $claimTargets = @(Get-OrderWriteTargets -OrderFile ([string]$request.orderFile))
        if ($claimTargets.Count -eq 0) {
          $request.state = 'FAILED_SPLIT_REQUIRED'
          $request.reason = 'NO_WRITABLE_TARGET_IN_SCOPE'
          $request | Add-Member -NotePropertyName cloudAssist -NotePropertyValue '' -Force
          $request.cloudAssist = Invoke-CloudAssist -Request $request -Reason 'NO_WRITABLE_TARGET_IN_SCOPE' -DispatchOutput 'scope has no parseable file targets'
          $resultPath = Write-Result -Request $request -Status 'FAILED_SPLIT_REQUIRED' -Reason 'NO_WRITABLE_TARGET_IN_SCOPE' -Stdout '' -Stderr '' -CloudAssist ([string]$request.cloudAssist)
          Write-QueueState -Status 'FAILED' -Reason 'NO_WRITABLE_TARGET_IN_SCOPE' -RequestId ([string]$request.id) -ResultPath $resultPath
          Write-Host ('[id=' + $request.id + '] [state=FAILED_SPLIT_REQUIRED] [reason=NO_WRITABLE_TARGET_IN_SCOPE]')
          $finishLock = New-QueueLock
          if ($finishLock.Acquired) {
            try {
            $freshItems = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
              for ($index = 0; $index -lt $freshItems.Count; $index++) {
                if ($freshItems[$index].id -eq $request.id) { $freshItems[$index] = $request; break }
              }
              Write-JsonLines -Path $queuePath -Items $freshItems
            } finally { $finishLock.Handle.Dispose() }
          }
          if ($SinglePass -gt 0) { break }
          Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
          continue
        }
        $fileMutex = Acquire-FileMutex -Files $claimTargets
        if (-not $fileMutex.Acquired) {
          # 目标文件正被其它 worker 占用：本轮换别的单试，而不是回头死等同一单（防队头阻塞）
          Write-Host ('[id=' + $request.id + '] [status=FILE_BUSY] waiting on file mutex')
          $skipSet[[string]$request.id] = $true
          if ($SinglePass -gt 0) { break }
          continue
        }
        $projectMutex = Acquire-ProjectMutex -ProjectDir ([string]$request.projectDir)
        if (-not $projectMutex.Acquired) {
          # 同一项目正被其它通道施施工：本轮换别的单试（不同项目仍可并行），避免队头饿死整队
          Write-Host ('[id=' + $request.id + '] [status=PROJECT_BUSY] same project busy in another channel')
          Release-FileMutex -Handles $fileMutex.Handles
          $skipSet[[string]$request.id] = $true
          if ($SinglePass -gt 0) { break }
          continue
        }
        # shortcut: anti-stuck hard interrupt - per-order retry cap (anti-stuck: same params no more than 2 times; here 5).
        # over the cap: fail and dequeue directly, no spin-retry (once caused a single order attempts=136 triggering a false circuit trip).
        $maxAttempts = [int]$request.maxAttempts
        if ($maxAttempts -le 0) { $maxAttempts = 5 }
        if ([int]$request.attempts -ge $maxAttempts) {
          $request.state = 'FAILED_SPLIT_REQUIRED'
          $request.reason = 'MAX_ATTEMPTS_EXCEEDED'
          $request | Add-Member -NotePropertyName cloudAssist -NotePropertyValue '' -Force
          $request.cloudAssist = Invoke-CloudAssist -Request $request -Reason 'MAX_ATTEMPTS_EXCEEDED' -DispatchOutput ('attempts=' + [string]$request.attempts)
          $resultPath = Write-Result -Request $request -Status ([string]$request.state) -Reason ([string]$request.reason) -Stdout '' -Stderr '' -CloudAssist ([string]$request.cloudAssist)
          Write-QueueState -Status 'FAILED' -Reason ([string]$request.reason) -RequestId ([string]$request.id) -ResultPath $resultPath
          $finishLock = New-QueueLock
          if ($finishLock.Acquired) {
            try {
            $freshItems = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
              for ($index = 0; $index -lt $freshItems.Count; $index++) {
                if ($freshItems[$index].id -eq $request.id) { $freshItems[$index] = $request; break }
              }
              Write-JsonLines -Path $queuePath -Items $freshItems
            } finally { $finishLock.Handle.Dispose() }
          }
          Write-Host ('[id=' + $request.id + '] [state=' + $request.state + '] [reason=' + $request.reason + '] [attempts=' + $request.attempts + ']')
          if ($SinglePass -gt 0) { break }
          Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
          continue
        }
        $request.state = 'RUNNING'
        $request.reason = ''
        $request.updatedAt = (Get-Date -Format 'o')
        $claimLock = New-QueueLock
        if (-not $claimLock.Acquired) { throw 'Queue lock unavailable; retry worker.' }
        try {
          $freshItems = @(Get-DedupedItems -Items @(Read-JsonLines -Path $queuePath))
          $freshRequest = @($freshItems | Where-Object { $_.id -eq $request.id })[0]
          if ($null -eq $freshRequest) { throw 'Queued request disappeared before claim.' }
          $freshRequest.state = 'RUNNING'
          $freshRequest.reason = ''
          $freshRequest.updatedAt = (Get-Date -Format 'o')
          Write-JsonLines -Path $queuePath -Items $freshItems
          $request = $freshRequest
        } finally {
          $claimLock.Handle.Dispose()
        }

        $runningItem = $request
        $runningStartedAt = Get-Date
        try {

        $wrapperArgs = @('-ProjectDir', ([string]$request.projectDir), '-Mode', 'workbuddy', '-OrderFile', ([string]$request.orderFile), '-WorkbuddyMaxTurns', ([string]$request.maxTurns), '-WorkbuddyTimeoutMs', ([string]$request.timeoutMs), '-StateDir', $stateDir, '-ToolsDir', $toolsDir, '-AllowDirectWorkbuddy')
        if ([bool]$request.skipWorkbuddyGate) { $wrapperArgs += '-SkipWorkbuddyGate' }
        $quotedWrapperArgs = @()
        foreach ($argument in $wrapperArgs) {
          if ([string]$argument -match '\s') { $quotedWrapperArgs += ('"' + ([string]$argument).Replace('"', '\"') + '"') }
          else { $quotedWrapperArgs += [string]$argument }
        }
        $stdoutPath = Join-Path $logsDir (([string]$request.id) + '.out.tmp')
        $stderrPath = Join-Path $logsDir (([string]$request.id) + '.err.tmp')
        $stdout = ''
        $stderr = ''
        $exitCode = -1
        try {
          $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList (@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $wrapperPath + '"')) + $quotedWrapperArgs) -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -WindowStyle Hidden
          $proc.WaitForExit() | Out-Null
          # Start-Process -PassThru sometimes returns a process object whose
          # ExitCode is not populated after WaitForExit(). Refresh the object
          # before reading it, and fall back to a re-read of the handle.
          $proc.Refresh()
          $exitCode = $null
          try { $exitCode = $proc.ExitCode } catch { $exitCode = $null }
          if ($null -eq $exitCode) {
            try {
              $handle = $proc.Handle
              $exitCode = [int]$handle
            } catch {
              $exitCode = $null
            }
          }
          $stdout = [string](Get-Content -LiteralPath $stdoutPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)
          $stderr = [string](Get-Content -LiteralPath $stderrPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)
        } catch {
          $stderr = $_.Exception.Message
          $exitCode = -1
        } finally {
          Remove-Item -LiteralPath $stdoutPath -Force -ErrorAction SilentlyContinue
          Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue
        }
        $combined = $stdout + "`n" + $stderr
        $request.lastExitCode = $exitCode
        $request.attempts = [int]$request.attempts + 1
        $request.updatedAt = (Get-Date -Format 'o')

        $isBusy = $combined -match '\[status=BUSY\]' -or $combined -match 'channel BUSY'
        $isCooldown = $combined -match 'CIRCUIT_OPEN' -or $combined -match 'HALF_OPEN_REQUIRES_PROBE' -or $combined -match 'cooldown'
        # The wrapper prints this line only after the hard gate passed, the
        # target file really changed and the expected content was found. It is
        # the authoritative success signal, so it wins over the exit code:
        # a null/unknown exit code must not turn a verified success into a
        # split-required failure.
        $hasPassSignal = $combined -match 'PASS  workbuddy dispatch completed'
        # shortcut: construction-no-output / no-output / no-success-result are order problems, not channel busy/circuit.
        # no longer stuffing these into WAIT_COOLDOWN to spin-retry (once caused a single order attempts=136); fail and dequeue directly.
        $isNoOutput = $combined -match 'WORKBUDDY_NO_OUTPUT' -or $combined -match 'WORKBUDDY_NO_SUCCESS_RESULT' -or $combined -match 'NO_FILE_CHANGE' -or $combined -match 'WORKBUDDY_TIMEOUT'
        # 已验证成功必须优先判定：dispatch 成功时会先把通道从 HALF_OPEN 拉回 CLOSED，
# 同一份 stdout 里仍留着前面的 '[status=HALF_OPEN_REQUIRES_PROBE]' / 'cooldown' 标记，
# 旧顺序会把「施工成功」误记成 WAIT_COOLDOWN（工单已落地却拿不到 DONE 回执）。
        if ($hasPassSignal -and ($exitCode -eq 0 -or $null -eq $exitCode)) {
          $request.state = 'DONE'
          $request.reason = 'PASS'
          $resultPath = Write-Result -Request $request -Status 'DONE' -Reason 'PASS' -Stdout $stdout -Stderr $stderr
          Write-QueueState -Status 'DONE' -Reason 'PASS' -RequestId ([string]$request.id) -ResultPath $resultPath
        } elseif ($isNoOutput) {
          $request.state = 'FAILED_SPLIT_REQUIRED'
          $request.reason = if ($combined -match 'NO_FILE_CHANGE') { 'NO_FILE_CHANGE' } elseif ($combined -match 'WORKBUDDY_NO_SUCCESS_RESULT') { 'WORKBUDDY_NO_SUCCESS_RESULT' } elseif ($combined -match 'WORKBUDDY_TIMEOUT') { 'WORKBUDDY_TIMEOUT' } else { 'WORKBUDDY_NO_OUTPUT' }
          $request.cloudAssist = Invoke-CloudAssist -Request $request -Reason ([string]$request.reason) -DispatchOutput $combined
          $resultPath = Write-Result -Request $request -Status ([string]$request.state) -Reason ([string]$request.reason) -Stdout $stdout -Stderr $stderr -CloudAssist ([string]$request.cloudAssist)
          Write-QueueState -Status 'FAILED' -Reason ([string]$request.reason) -RequestId ([string]$request.id) -ResultPath $resultPath
        } elseif ($isBusy -or $isCooldown) {
          $request.state = 'WAIT_COOLDOWN'
          $request.reason = if ($isBusy) { 'BUSY' } else { 'CIRCUIT_OPEN_OR_HALF_OPEN' }
          $request.waitUntil = (Get-Date).AddMinutes(10).ToString('o')
          if ($isCooldown) {
            $workbuddyStatePath = Join-Path $stateDir 'workbuddy.state.json'
            if (Test-Path -LiteralPath $workbuddyStatePath -PathType Leaf) {
              try {
                $workbuddyState = Get-Content -LiteralPath $workbuddyStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
                $cooldownUntil = [datetime]::MinValue
                if ([datetime]::TryParse([string]$workbuddyState.cooldownUntil, [ref]$cooldownUntil) -and $cooldownUntil -gt (Get-Date)) {
                  $request.waitUntil = $cooldownUntil.ToString('o')
                }
              } catch { }
            }
          }
          Write-QueueState -Status 'WAITING' -Reason ([string]$request.reason) -RequestId ([string]$request.id)
          $request | Add-Member -NotePropertyName cloudAssist -NotePropertyValue '' -Force
          $request.cloudAssist = Invoke-CloudAssist -Request $request -Reason ([string]$request.reason) -DispatchOutput $combined
        } elseif ($isSplit) {
          $request.state = 'FAILED_SPLIT_REQUIRED'
          $request.reason = if ($combined -match 'MAX_TURNS_EXCEEDED|Max turns(?:\s*\(\d+\))?\s+exceeded') { 'MAX_TURNS_EXCEEDED' } elseif ($combined -match 'AUTHENTICATION_REQUIRED') { 'AUTHENTICATION_REQUIRED' } else { 'DISPATCH_FAILED_SPLIT_REQUIRED' }
          $request | Add-Member -NotePropertyName cloudAssist -NotePropertyValue '' -Force
          $request.cloudAssist = Invoke-CloudAssist -Request $request -Reason ([string]$request.reason) -DispatchOutput $combined
          $resultPath = Write-Result -Request $request -Status ([string]$request.state) -Reason ([string]$request.reason) -Stdout $stdout -Stderr $stderr -CloudAssist ([string]$request.cloudAssist)
          Write-QueueState -Status 'FAILED' -Reason ([string]$request.reason) -RequestId ([string]$request.id) -ResultPath $resultPath
        } else {
          $request.state = 'FAILED_SPLIT_REQUIRED'
          $request.reason = 'DISPATCH_FAILED'
          $resultPath = Write-Result -Request $request -Status ([string]$request.state) -Reason ([string]$request.reason) -Stdout $stdout -Stderr $stderr
          Write-QueueState -Status 'FAILED' -Reason ([string]$request.reason) -RequestId ([string]$request.id) -ResultPath $resultPath
        }
        $finishLock = New-QueueLock
        if (-not $finishLock.Acquired) { throw 'Queue lock unavailable; retry worker.' }
        try {
          $freshItems = @(Read-JsonLines -Path $queuePath)
          $replaced = $false
          for ($index = 0; $index -lt $freshItems.Count; $index++) {
            if ($freshItems[$index].id -eq $request.id -and $freshItems[$index].state -eq 'RUNNING') {
              $freshItems[$index] = $request
              $replaced = $true
              break
            }
          }
          if (-not $replaced) {
            for ($index = 0; $index -lt $freshItems.Count; $index++) {
              if ($freshItems[$index].id -eq $request.id) { $freshItems[$index] = $request; break }
            }
          }
          Write-JsonLines -Path $queuePath -Items $freshItems
        } finally {
          $finishLock.Handle.Dispose()
        }
        # 第 2 步：释放文件互斥锁，让其它 worker 可处理同文件的下一个工单
        Release-FileMutex -Handles $fileMutex.Handles
        Release-ProjectMutex -Handle $(if ($projectMutex) { $projectMutex.Handle } else { $null })
        Write-Host ('[id=' + $request.id + '] [state=' + $request.state + '] [reason=' + $request.reason + '] [exit=' + $exitCode + ']')
        $runningItem = $null
        if ($SinglePass -gt 0) { break }
        Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
        } catch {
          # worker 异常（如脚本 bug 崩溃）时把 RUNNING 终态落盘，防止下次读成 FAILED_RECOVERY 丢结果
          $runningItem.state = 'FAILED_SPLIT_REQUIRED'
          $runningItem.reason = 'WORKER_CRASHED: ' + $_.Exception.Message
          $runningItem.updatedAt = (Get-Date -Format 'o')
          Write-Result -Request $runningItem -Status 'FAILED_SPLIT_REQUIRED' -Reason ([string]$runningItem.reason) -Stdout '' -Stderr ('worker crashed after ' + [int]((Get-Date) - $runningStartedAt).TotalSeconds + 's: ' + $_.Exception.Message) | Out-Null
          $crashLock = New-QueueLock
          if ($crashLock.Acquired) {
            try {
              $crashItems = @(Read-JsonLines -Path $queuePath)
              for ($cIndex = 0; $cIndex -lt $crashItems.Count; $cIndex++) {
                if ($crashItems[$cIndex].id -eq $runningItem.id) { $crashItems[$cIndex] = $runningItem; break }
              }
              Write-JsonLines -Path $queuePath -Items $crashItems
            } finally { $crashLock.Handle.Dispose() }
          }
          Write-QueueState -Status 'FAILED' -Reason 'worker crashed' -RequestId ([string]$runningItem.id)
          Write-Host ('[id=' + $runningItem.id + '] [state=FAILED_SPLIT_REQUIRED] [reason=WORKER_CRASHED]')
          if ($null -ne $fileMutex -and $fileMutex.Acquired) { Release-FileMutex -Handles $fileMutex.Handles }
          if ($null -ne $projectMutex -and $projectMutex.Acquired) { Release-ProjectMutex -Handle $projectMutex.Handle }
          if ($SinglePass -gt 0) { break }
          Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
        }
      }
    } finally {
      if ($null -ne $lock.Handle) {
        $lock.Handle.Close()
        $lock.Handle.Dispose()
      }
      # 第 7 步：清理本 worker 持有的 slot lock 文件（handle 已关闭，文件可删）
      if (-not [string]::IsNullOrWhiteSpace($lock.Path)) {
        Remove-Item -LiteralPath $lock.Path -Force -ErrorAction SilentlyContinue
      }
      # legacy 单 worker 锁清理（保留向后兼容）
      Remove-Item -LiteralPath $workerLockPath -Force -ErrorAction SilentlyContinue
    }
    exit 0
  }
}
