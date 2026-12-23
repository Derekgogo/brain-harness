<#
.SYNOPSIS
看门狗启动器：由计划任务每分钟调用；keeper 已在跑就跳过，否则后台拉起并写日志。
.DESCRIPTION
keeper 自身有单实例锁（keeper.lock FileShare.None）。本启动器先探锁：能被
共享打开=没在跑，就拉起并重定向日志；打不开=正在跑，直接退出。
这样每分钟一次的拉起既不会叠加双份 keeper，也不会截断在跑 keeper 的日志。
#>
param(
  # 同一项目共享一个 git 工作区时，多 worker 并行会互相把对方的改动误判成 SCOPE_VIOLATION
  # （three-way-collab 的 scope 校验用整仓 git status）。真正的并行靠“不同项目走不同通道”，
  # 同项目必须串行，故默认每通道 1 worker。要同项目并行需先做 per-worker worktree + 合并（另一件事）。
  [int]$WorkersPerChannel = 1,
  [int]$PollSeconds = 3
)
$keeper = Join-Path $PSScriptRoot 'workbuddy-kanban-keeper.ps1'
$logDir = Join-Path $PSScriptRoot 'channel-state\keeper-logs'
if (-not (Test-Path -LiteralPath $logDir -PathType Container)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$lock = Join-Path $logDir 'keeper.lock'
$running = $false
if (Test-Path -LiteralPath $lock) {
  try { $fs = [IO.File]::Open($lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite); $fs.Dispose() }
  catch { $running = $true }
}
if ($running) { exit 0 }
$pwsh = (Get-Process -Id $PID).Path
$out = Join-Path $logDir 'keeper-idle.out.log'
$err = Join-Path $logDir 'keeper-idle.err.log'
# 关键：用 WMI Win32_Process.Create 起 keeper，而不是 Start-Process。计划任务用 job
# 对象管理本启动器派生的进程；Start-Process 的 keeper 属于该 job，启动器一退出（任务
# 实例结束）keeper 就被连带杀死——表现为“每分钟一个空窗=看起来阻塞”。WMI 创建的进程
# 父级是 WmiPrvSE，不在任务 job 内，可长期存活。cmd /c 负责 >> 日志重定向。
$cmd = 'cmd.exe /c ""{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -WorkersPerChannel {2} -PollSeconds {3} >> "{4}" 2>> "{5}""' -f `
  $pwsh, $keeper, $WorkersPerChannel, $PollSeconds, $out, $err
Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } | Out-Null
