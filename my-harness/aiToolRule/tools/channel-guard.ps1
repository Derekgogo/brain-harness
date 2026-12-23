function Get-ChannelStatePath {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel
  )
  return (Join-Path $StateDir ($Channel + '.state.json'))
}

function Get-ChannelLockPath {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel
  )
  return (Join-Path $StateDir ($Channel + '.lock'))
}


# 第 5 步：状态机原子锁——只包熔断状态读改写，不包 CLI 执行。
# 与 New-ChannelLock（workbuddy.lock，包整段 CLI）分离，使 N 个 worker 可并行跑 CLI，
# 而熔断状态机读写仍串行，避免 concurrentFailures / noCircuitCount 丢计数。
function Get-ChannelStateLockPath {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel
  )
  return (Join-Path $StateDir ($Channel + '.state.lock'))
}

function New-ChannelStateLock {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [int]$TimeoutMs = 30000
  )
  if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction SilentlyContinue | Out-Null
  }
  $path = Get-ChannelStateLockPath -StateDir $StateDir -Channel $Channel
  $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
  do {
    try {
      $handle = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
      return @{ Acquired = $true; Path = $path; Handle = $handle }
    } catch {
      Start-Sleep -Milliseconds 50
    }
  } while ((Get-Date) -lt $deadline)
  return @{ Acquired = $false; Path = $path; Handle = $null }
}

function Release-ChannelStateLock {
  param($Lock)
  if ($null -eq $Lock) { return }
  if ($null -ne $Lock.Handle) {
    try { $Lock.Handle.Close(); $Lock.Handle.Dispose() } catch { }
  }
  if (-not [string]::IsNullOrWhiteSpace([string]$Lock.Path)) {
    try { Remove-Item -LiteralPath $Lock.Path -Force -ErrorAction Stop } catch { }
  }
}

function New-ChannelState {
  $now = Get-Date -Format 'o'
  return [pscustomobject]@{
    status = 'CLOSED'
    reason = ''
    failedAt = $null
    cooldownUntil = $null
    consecutiveFailures = 0
    halfOpenSuccesses = 0
    originalRetryCount = 0
    fallbackRetryCount = 0
    updatedAt = $now
    noCircuitReason = ''
    noCircuitCount = 0
    escalated = $false
  }
}

function Read-ChannelState {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel
  )
  $path = Get-ChannelStatePath -StateDir $StateDir -Channel $Channel
  $state = New-ChannelState
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $state }
  try {
    $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($raw)) { return $state }
    $saved = $raw | ConvertFrom-Json -ErrorAction Stop
    foreach ($property in $state.PSObject.Properties.Name) {
      if ($saved.PSObject.Properties.Name -contains $property) {
        $state.$property = $saved.$property
      }
    }
  } catch {
    return (New-ChannelState)
  }
  return $state
}

function Write-ChannelState {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [Parameter(Mandatory = $true)]$State
  )
  if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction SilentlyContinue | Out-Null
  }
  $path = Get-ChannelStatePath -StateDir $StateDir -Channel $Channel
  $State.updatedAt = (Get-Date -Format 'o')
  $json = $State | ConvertTo-Json -Depth 5 -Compress
  [IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
}

function New-ChannelLock {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [int]$TimeoutMs = 90000
  )
  if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction SilentlyContinue | Out-Null
  }
  $path = Get-ChannelLockPath -StateDir $StateDir -Channel $Channel
  $handle = $null
  for ($attempt = 0; $attempt -lt 2; $attempt++) {
    try {
      $handle = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
      $content = ([string]$PID) + '|' + (Get-Date -Format 'o') + '|' + $TimeoutMs
      $bytes = [Text.Encoding]::UTF8.GetBytes($content)
      $handle.SetLength(0)
      $handle.Write($bytes, 0, $bytes.Length)
      $handle.Flush()
      return @{ Acquired = $true; Path = $path; Handle = $handle; Channel = $Channel }
    } catch {
      $handle = $null
      Start-Sleep -Milliseconds 100
    }
  }
  return @{ Acquired = $false; Path = $path; Handle = $null; Channel = $Channel }
}

function Release-ChannelLock {
  param($Lock)
  if ($null -eq $Lock) { return }
  if ($null -ne $Lock.Handle) {
    try {
      $Lock.Handle.Close()
      $Lock.Handle.Dispose()
    } catch { }
  }
  if (-not [string]::IsNullOrWhiteSpace([string]$Lock.Path)) {
    try {
      Remove-Item -LiteralPath $Lock.Path -Force -ErrorAction Stop
    } catch { }
  }
}

function Convert-ChannelDateTime {
  param($Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [datetime]) { return $Value }
  $parsed = [datetime]::MinValue
  if ([datetime]::TryParse([string]$Value, [ref]$parsed)) { return $parsed }
  return $null
}

function Get-ChannelCooldownMinutes {
  param([int]$ConsecutiveFailures)
  if ($ConsecutiveFailures -le 1) { return 10 }
  if ($ConsecutiveFailures -eq 2) { return 20 }
  return 30
}

function Resolve-ChannelRecoveryPhase {
  param(
    [string]$Reason = '',
    [string]$ExplicitPhase = ''
  )
  if (-not [string]::IsNullOrWhiteSpace($ExplicitPhase)) {
    $candidate = ([string]$ExplicitPhase).Trim().ToLowerInvariant()
    if ($candidate -eq 'original' -or $candidate -eq 'fallback') { return $candidate }
    return ''
  }
  if (-not [string]::IsNullOrWhiteSpace($Reason)) {
    $matched = [regex]::Match(
      ([string]$Reason),
      '(?:^|[;,\s])DeepseekRecoveryPhase\s*=\s*(original|fallback)\b',
      [Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    if ($matched.Success) { return $matched.Groups[1].Value.ToLowerInvariant() }
  }
  if (-not [string]::IsNullOrWhiteSpace([string]$env:DeepseekRecoveryPhase)) {
    $candidate = ([string]$env:DeepseekRecoveryPhase).Trim().ToLowerInvariant()
    if ($candidate -eq 'original' -or $candidate -eq 'fallback') { return $candidate }
  }
  return ''
}

function Test-ChannelReady {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [switch]$IsProbe,
    [string]$DeepseekRecoveryPhase = ''
  )
  $state = Read-ChannelState -StateDir $StateDir -Channel $Channel
  $now = Get-Date

  if (-not $IsProbe) {
    $recoveryPhase = Resolve-ChannelRecoveryPhase -ExplicitPhase $DeepseekRecoveryPhase
    if ($recoveryPhase -eq 'original' -and [int]$state.originalRetryCount -ge 1) {
      return @{
        Allowed = $false
        Reason = 'RECOVERY_ORIGINAL_RETRY_LIMIT'
        Detail = 'original model recovery retry already used for current failure batch'
        State = $state
      }
    }
    if ($recoveryPhase -eq 'fallback' -and [int]$state.fallbackRetryCount -ge 1) {
      return @{
        Allowed = $false
        Reason = 'RECOVERY_FALLBACK_RETRY_LIMIT'
        Detail = 'fallback model recovery retry already used for current failure batch'
        State = $state
      }
    }
  }

  if ($state.status -eq 'OPEN') {
    $until = Convert-ChannelDateTime -Value $state.cooldownUntil
    if ($null -ne $until -and $until -gt $now) {
      return @{
        Allowed = $false
        Reason = 'CIRCUIT_OPEN'
        Detail = ('cooldown until ' + $until.ToString('o'))
        State = $state
      }
    }
    $state.status = 'HALF_OPEN'
    $state.cooldownUntil = $null
    $state.halfOpenSuccesses = 0
    Write-ChannelState -StateDir $StateDir -Channel $Channel -State $state
  }

  if ($state.status -eq 'HALF_OPEN' -and -not $IsProbe) {
    return @{
      Allowed = $false
      Reason = 'HALF_OPEN_REQUIRES_PROBE'
      Detail = 'send one minimal OK probe before formal work'
      State = $state
    }
  }

  return @{ Allowed = $true; Reason = 'READY'; Detail = ''; State = $state }
}

function Set-ChannelSuccess {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel
  )
  $state = Read-ChannelState -StateDir $StateDir -Channel $Channel
  if ($state.status -eq 'HALF_OPEN') {
    $state.halfOpenSuccesses = [int]$state.halfOpenSuccesses + 1
    if ($state.halfOpenSuccesses -ge 2) {
      $state.status = 'CLOSED'
      $state.reason = ''
      $state.consecutiveFailures = 0
      $state.halfOpenSuccesses = 0
      $state.cooldownUntil = $null
    }
  } else {
    $state.status = 'CLOSED'
    $state.reason = ''
    $state.consecutiveFailures = 0
    $state.halfOpenSuccesses = 0
    $state.cooldownUntil = $null
  }
  Write-ChannelState -StateDir $StateDir -Channel $Channel -State $state
  return $state
}

function Set-ChannelFailure {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [string]$Reason = 'CHANNEL_FAILURE',
    [string]$DeepseekRecoveryPhase = ''
  )
  $state = Read-ChannelState -StateDir $StateDir -Channel $Channel
  $recoveryPhase = Resolve-ChannelRecoveryPhase -Reason $Reason -ExplicitPhase $DeepseekRecoveryPhase
  $retryField = ''
  if ($recoveryPhase -eq 'original') { $retryField = 'originalRetryCount' }
  if ($recoveryPhase -eq 'fallback') { $retryField = 'fallbackRetryCount' }

  if (-not [string]::IsNullOrEmpty($retryField)) {
    if ([int]$state.$retryField -ge 1) {
      $state.RecoveryRejected = $true
      $state.RecoveryRejectReason = 'RECOVERY_PHASE_RETRY_LIMIT:' + $recoveryPhase
      return $state
    }
  } else {
    # A failure without a recovery phase starts a new failure batch.
    # Retry counters are isolated per batch and do not use consecutiveFailures.
    $state.originalRetryCount = 0
    $state.fallbackRetryCount = 0
  }

  $cleanReason = ([string]$Reason -replace "[\r\n]+", ' ').Trim()
  if ($cleanReason.Length -gt 300) { $cleanReason = $cleanReason.Substring(0, 300) + '...' }
  $state.consecutiveFailures = [int]$state.consecutiveFailures + 1
  $minutes = Get-ChannelCooldownMinutes -ConsecutiveFailures ([int]$state.consecutiveFailures)
  $now = Get-Date
  $state.status = 'OPEN'
  $state.reason = $cleanReason
  $state.failedAt = $now.ToString('o')
  $state.cooldownUntil = $now.AddMinutes($minutes).ToString('o')
  $state.halfOpenSuccesses = 0
  if (-not [string]::IsNullOrEmpty($retryField)) {
    $state.$retryField = [int]$state.$retryField + 1
  }
  Write-ChannelState -StateDir $StateDir -Channel $Channel -State $state
  return $state
}
function Set-ChannelNoCircuitFailure {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [string]$Reason = 'NO_FILE_CHANGE'
  )
  $state = Read-ChannelState -StateDir $StateDir -Channel $Channel
  $cleanReason = ([string]$Reason).Trim()
  if ($cleanReason.Length -gt 300) { $cleanReason = $cleanReason.Substring(0, 300) + '...' }
  $persisted = 0
  if ($null -ne $state.noCircuitCount) { $persisted = [int]$state.noCircuitCount }
  $noCircuitCount = $persisted + 1
  $newStatus = [string]$state.status
  $newReason = [string]$state.reason
  $newCooldownUntil = $state.cooldownUntil
  $newHalfOpen = $state.halfOpenSuccesses
  $escalated = $false
  $newState = [ordered]@{
    status = $newStatus
    reason = $newReason
    failedAt = (Get-Date -Format 'o')
    cooldownUntil = $newCooldownUntil
    consecutiveFailures = $state.consecutiveFailures
    halfOpenSuccesses = $newHalfOpen
    originalRetryCount = $state.originalRetryCount
    fallbackRetryCount = $state.fallbackRetryCount
    updatedAt = (Get-Date -Format 'o')
    noCircuitReason = $cleanReason
    noCircuitCount = $noCircuitCount
    escalated = $escalated
  }
  Write-ChannelState -StateDir $StateDir -Channel $Channel -State $newState
  return [pscustomobject]$newState
}

function Reset-ChannelOpen {
  param(
    [Parameter(Mandatory = $true)][string]$StateDir,
    [Parameter(Mandatory = $true)][string]$Channel,
    [string]$Reason = 'MANUAL_RESET'
  )
  $newState = [ordered]@{
    status = 'CLOSED'
    reason = ([string]$Reason).Trim()
    failedAt = (Get-Date -Format 'o')
    cooldownUntil = $null
    consecutiveFailures = 0
    halfOpenSuccesses = 0
    originalRetryCount = 0
    fallbackRetryCount = 0
    updatedAt = (Get-Date -Format 'o')
    noCircuitReason = ''
    noCircuitCount = 0
    escalated = $false
  }
  Write-ChannelState -StateDir $StateDir -Channel $Channel -State $newState
  return [pscustomobject]$newState
}
