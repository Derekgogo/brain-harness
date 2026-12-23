<#
.SYNOPSIS
常驻守护：给每个 dispatch-queue 通道保活一个 worker。

.DESCRIPTION
每个通道有独立 queue 目录和 worker-N.lock 槽位。worker 运行时持有 slot0；
它一旦退出（正常收工、崩溃或压根没起），该通道就会留下 QUEUED 工单却无人消费
——这就是“没人在消费/又阻塞了”的根因。

本守护每隔 PollSeconds 扫一遍通道：某通道持有中的 slot 数少于目标值，就补起
一个常驻 worker（workbuddy-dispatch-queue.ps1 -Action worker -Resident）。
常驻 worker 永不因空闲退出，所以退掉/崩溃的 worker 会被自动补上。

单实例：keeper.lock 以 FileShare.None 持有本进程生命周期，重复启动直接退出，
不会叠加出双份 worker。
#>
[CmdletBinding()]
param(
  [string]$ToolsDir = '',
  [string]$StateDir = '',
  [string[]]$Channels = @('workbuddy', 'workbuddy-b', 'workbuddy-c', 'workbuddy-d'),
  [int]$WorkersPerChannel = 1,
  [int]$PollSeconds = 3,
  [int]$MinSpawnIntervalSeconds = 10,
  # 某通道连续无工单超过该秒数就停掉它的常驻 worker，空闲省内存；来单后下次轮询自动补起。0=不降频。
  [int]$IdleStopSeconds = 1800,
  [int]$IdleStopSlotWaitSeconds = 20,
  [switch]$SelfTest,
  [switch]$Once
)

$ErrorActionPreference = 'Stop'
$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { (Resolve-Path -LiteralPath $ToolsDir).Path } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TOOLS_DIR)) { (Resolve-Path -LiteralPath $env:AGENT_TOOLS_DIR).Path } else { $scriptToolsDir }
$baseStateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { [IO.Path]::GetFullPath($StateDir) } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { [IO.Path]::GetFullPath($env:AGENT_CHANNEL_STATE_DIR) } else { Join-Path $toolsDir 'channel-state' }
$dispatchScript = Join-Path $toolsDir 'workbuddy-dispatch-queue.ps1'
if (-not (Test-Path -LiteralPath $dispatchScript -PathType Leaf)) { throw "dispatch script not found: $dispatchScript" }
$hostExe = (Get-Process -Id $PID).Path
$keeperLogDir = Join-Path $baseStateDir 'keeper-logs'
if (-not (Test-Path -LiteralPath $keeperLogDir -PathType Container)) { New-Item -ItemType Directory -Path $keeperLogDir -Force | Out-Null }

# 单实例：keeper.lock 全程 FileShare.None 持有，第二个 keeper 起不来
$guardPath = Join-Path $keeperLogDir 'keeper.lock'
try {
  $guard = [IO.File]::Open($guardPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
  $guardBytes = [Text.Encoding]::UTF8.GetBytes(([string]$PID) + '|' + (Get-Date -Format 'o'))
  $guard.SetLength(0); $guard.Write($guardBytes, 0, $guardBytes.Length); $guard.Flush()
} catch {
  Write-Host '[status=KEEPER_ALREADY_RUNNING]'
  exit 0
}

function Get-ChannelLocation {
  param([string]$Name, [string]$BaseStateDir)
  # 与 workbuddy-dispatch-queue.ps1 的 channelDir 规则保持一致：
  # 主通道 = <base>\dispatch-queue；workbuddy-x = <base父>\channel-state-x\dispatch-queue-workbuddy-x
  if ($Name -eq 'workbuddy') {
    return [pscustomobject]@{ StateDir = $BaseStateDir; QueueDir = (Join-Path $BaseStateDir 'dispatch-queue') }
  }
  $suffix = $Name -replace '^workbuddy-', ''
  $chStateDir = Join-Path (Split-Path -Parent $BaseStateDir) ('channel-state-' + $suffix)
  return [pscustomobject]@{ StateDir = $chStateDir; QueueDir = (Join-Path $chStateDir ('dispatch-queue-' + $Name)) }
}

function Get-LiveSlotCount {
  param([string]$QueueDir)
  # worker 持有 slot 时以 FileShare.None 打开 worker-N.lock；我们以 ReadWrite 共享尝试打开，
  # 抛异常 = 正被占用（活跃），能打开 = 陈旧空锁（不计活跃，交给 keeper 补）。
  if (-not (Test-Path -LiteralPath $QueueDir -PathType Container)) { return 0 }
  $live = 0
  for ($slot = 0; $slot -lt 8; $slot++) {
    $slotPath = Join-Path $QueueDir ('worker-' + $slot + '.lock')
    if (-not (Test-Path -LiteralPath $slotPath -PathType Leaf)) { continue }
    try {
      $stream = [IO.File]::Open($slotPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
      $stream.Dispose()
    } catch {
      $live++
    }
  }
  return $live
}

function Test-ChannelPending {
  param([string]$QueuePath)
  # 与 dispatch 的终态一致：非终态即“有活”。缺文件/读失败一律当“有活”，宁可多起一个 worker 也不挂起待命通道。
  if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) { return $false }
  try {
    $terminal = @('DONE','FAILED_SPLIT_REQUIRED','FAILED_RECOVERY','CANCELLED','SKIPPED_SUPERSEDED','BLOCKED_BY_DEAD_DEP')
    # ReadAllLines 立即读完并关句柄；ReadLines 惰性枚举会在提前 return 时漏关句柄、卡住后续写入。
    foreach ($line in [IO.File]::ReadAllLines($QueuePath)) {
      if ([string]::IsNullOrWhiteSpace($line)) { continue }
      $o = $line | ConvertFrom-Json
      if ($terminal -notcontains [string]$o.state) { return $true }
    }
    return $false
  } catch {
    return $true
  }
}

function Stop-IdleChannelWorkers {
  param([string]$ChannelName, [string]$StateDirPath, [string]$QueueDir, [int]$WaitSeconds)
  # worker 以 FileShare.None 持 worker-N.lock，读不到里面的 PID；改按命令行精确定位本通道 worker 进程再结束。
  $dispatchPat = 'workbuddy-dispatch-queue\.ps1'
  $chanPat = '-Channel\s+' + [regex]::Escape($ChannelName) + '(?=\s|$)'
  $statePat = '-StateDir\s+"?' + [regex]::Escape($StateDirPath.TrimEnd('\')) + '"?'
  $procs = Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match $dispatchPat -and $_.CommandLine -match $chanPat -and $_.CommandLine -match $statePat }
  foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  # force-kill 后锁文件仍在盘上但已释放；等到没有“持有中”的 slot 再返回，避免刚停就被下一轮当缺人又补起。
  $deadline = (Get-Date).AddSeconds($WaitSeconds)
  while ((Get-Date) -lt $deadline) {
    if ((Get-LiveSlotCount -QueueDir $QueueDir) -eq 0) { return }
    Start-Sleep -Milliseconds 250
  }
}

if ($SelfTest) {
  # 只测“有活/没活”判定，不动真进程。返回 'SELFTEST OK n' 或 'SELFTEST FAIL ...'（供 _test_keeper.ps1 断言）。
  $tmpq = Join-Path ([IO.Path]::GetTempPath()) ('keeper-selftest-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $tmpq -Force | Out-Null
  $qf = Join-Path $tmpq 'workbuddy.jsonl'
  $fails = @()
  if (Test-ChannelPending -QueuePath $qf) { $fails += 'missing-file-should-be-false' }
  Set-Content -LiteralPath $qf -Encoding UTF8 -Value '{"id":"a","state":"DONE"}'
  if (Test-ChannelPending -QueuePath $qf) { $fails += 'only-DONE-should-be-false' }
  Add-Content -LiteralPath $qf -Encoding UTF8 -Value '{"id":"b","state":"QUEUED"}'
  if (-not (Test-ChannelPending -QueuePath $qf)) { $fails += 'QUEUED-should-be-true' }
  Set-Content -LiteralPath $qf -Encoding UTF8 -Value @('{"id":"a","state":"DONE"}','{"id":"c","state":"RUNNING"}')
  if (-not (Test-ChannelPending -QueuePath $qf)) { $fails += 'RUNNING-should-be-true' }
  Set-Content -LiteralPath $qf -Encoding UTF8 -Value @('{"id":"a","state":"BLOCKED_BY_DEAD_DEP"}','{"id":"d","state":"CANCELLED"}')
  if (Test-ChannelPending -QueuePath $qf) { $fails += 'terminal-only-should-be-false' }
  Remove-Item -LiteralPath $tmpq -Recurse -Force -ErrorAction SilentlyContinue
  if ($fails.Count -gt 0) { Write-Host ('SELFTEST FAIL ' + ($fails -join ',')); exit 1 }
  Write-Host 'SELFTEST OK 5'
  exit 0
}

try {
  # 每通道一串最近 spawn 时间：若刚 spawn 的 worker 还没拿到 slot，冷却期内按“在启动”计入，
  # 避免每轮都重复 spawn（worker 启动慢时形成进程风暴）；按时间戳计数，兼容 WorkersPerChannel>1。
  $lastSpawn = @{}
  # 每通道“连续空闲起始时间”：有 activity/刚 spawn 就清空，持续空闲累计到 IdleStopSeconds 即降频停 worker。
  $idleSince = @{}
  # 已降频（空转停 worker）的通道：停后保持停机省内存，直到该通道 again 有 pending 才唤醒重起。
  $dormant = @{}
  while ($true) {
    foreach ($name in $Channels) {
      try {
      $loc = Get-ChannelLocation -Name $name -BaseStateDir $baseStateDir
      $live = Get-LiveSlotCount -QueueDir $loc.QueueDir
      $hasPending = Test-ChannelPending -QueuePath (Join-Path $loc.QueueDir 'workbuddy.jsonl')
      if ($dormant.ContainsKey($name)) {
        if ($hasPending) {
          $dormant.Remove($name)
          if ($lastSpawn.ContainsKey($name)) { $lastSpawn.Remove($name) }
          Write-Host ('[channel=' + $name + '] [wake] pending work -> resume worker')
        } else {
          Write-Host ('[channel=' + $name + '] [dormant] idle-stopped; no pending, worker stays off')
          continue
        }
      }
      $recent = @()
      if ($lastSpawn.ContainsKey($name)) {
        # 就地裁剪成 ArrayList：若写回 @(...) 的定长数组，下面 [void]$lastSpawn[$name].Add() 会抛
        # “集合大小固定”异常（每轮刷屏且 spawn 节流失效）。
        $trimmed = New-Object System.Collections.ArrayList
        foreach ($stamp in $lastSpawn[$name]) { if ((((Get-Date) - [datetime]$stamp).TotalSeconds) -lt $MinSpawnIntervalSeconds) { [void]$trimmed.Add($stamp) } }
        $lastSpawn[$name] = $trimmed
        $recent = @($trimmed)
      }
      $starting = $recent.Count
      $need = $WorkersPerChannel - ($live + $starting)
      if ($need -le 0 -and $IdleStopSeconds -gt 0 -and -not $hasPending -and $live -gt 0) {
        if (-not $idleSince.ContainsKey($name)) { $idleSince[$name] = Get-Date }
        $idleSec = ((Get-Date) - [datetime]$idleSince[$name]).TotalSeconds
        if ($idleSec -ge $IdleStopSeconds) {
          Stop-IdleChannelWorkers -ChannelName $name -StateDirPath $loc.StateDir -QueueDir $loc.QueueDir -WaitSeconds $IdleStopSlotWaitSeconds
          $idleSince.Remove($name)
          if ($lastSpawn.ContainsKey($name)) { $lastSpawn.Remove($name) }
          $dormant[$name] = $true
          Write-Host ('[channel=' + $name + '] [idle-stop] idleSec=' + [int]$idleSec + ' -> workers stopped')
          continue
        }
        Write-Host ('[channel=' + $name + '] ok live=' + $live + ' idleSec=' + [int]$idleSec + ' (stop at ' + $IdleStopSeconds + ')')
        continue
      }
      $idleSince.Remove($name)
      if ($need -gt 0) {
        if (-not $lastSpawn.ContainsKey($name)) { $lastSpawn[$name] = New-Object System.Collections.ArrayList }
        for ($k = 0; $k -lt $need; $k++) {
          $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
          $outLog = Join-Path $keeperLogDir ($name + '-' + $stamp + '.out.log')
          $errLog = Join-Path $keeperLogDir ($name + '-' + $stamp + '.err.log')
          $argList = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $dispatchScript + '"'),
            '-Action', 'worker', '-StateDir', ('"' + $loc.StateDir + '"'), '-Channel', $name,
            '-Resident', '-PollSeconds', [string]$PollSeconds, '-MaxWorkers', [string]$WorkersPerChannel
          )
          Start-Process -FilePath $hostExe -ArgumentList $argList -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden | Out-Null
          [void]$lastSpawn[$name].Add((Get-Date))
          Write-Host ('[channel=' + $name + '] [spawn-worker] live=' + $live + ' starting=' + $starting + ' target=' + $WorkersPerChannel + ' log=' + $outLog)
        }
      } else {
        Write-Host ('[channel=' + $name + '] ok live=' + $live + ' target=' + $WorkersPerChannel)
      }
      } catch {
        # 单通道单轮异常(瞬态 CIM/文件竞态/启动失败)不终结整个守护，记录后继续守护其它通道
        Write-Host ('[channel=' + $name + '] [error] ' + $_.Exception.Message)
      }
    }
    if ($Once) { break }
    Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
  }
} finally {
  if ($guard) { $guard.Dispose() }
}
