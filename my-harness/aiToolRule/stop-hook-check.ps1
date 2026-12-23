[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

try {
  $raw = [Console]::In.ReadToEnd()
  $payload = $null
  if (-not [string]::IsNullOrWhiteSpace($raw)) {
    try { $payload = $raw | ConvertFrom-Json } catch { $payload = $null }
  }

  # 已经因本钩子续过一轮就放行，避免死循环（2026-12-11）
  if ($payload -and $payload.stop_hook_active) { exit 0 }

  # 只在本回合动过 my-harness 时才校验；别的项目干活不受影响（2026-12-11）
  # 2026-12-11 修：原来的 `my-harness` AND 写入关键词写法会漏掉只读规则、只改文档的回合；
  # 现在命中 `my-harness` 即校验，由 structure-check 自己判 CLEAN。
  $touched = $true
  $transcriptText = ''
  if ($payload -and -not [string]::IsNullOrWhiteSpace($payload.transcript_path)) {
      $touched = $false
    $path = $payload.transcript_path
    if (Test-Path -LiteralPath $path) {
      # 会话文件被 Codex 占用，用 FileShare.ReadWrite 读尾部，避免 1 秒级开销（2026-12-11）
      $fs = $null
      try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $len = $fs.Length
        $take = [int][Math]::Min(200000, $len)
        if ($take -gt 0) {
          $fs.Seek($len - $take, [IO.SeekOrigin]::Begin) | Out-Null
          $buf = New-Object byte[] $take
          $n = $fs.Read($buf, 0, $take)
          $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
          $transcriptText = $txt
          if ($txt -match 'my-harness') { $touched = $true }
        }
      } finally {
        if ($fs) { $fs.Dispose() }
      }
    }
  }
  if (-not $touched) { exit 0 }

  $check = Join-Path $PSScriptRoot 'harness-structure-check.ps1'
  if (-not (Test-Path -LiteralPath $check)) { exit 0 }

  $ps = Join-Path $env:LOCALAPPDATA '..\.cache\codex-runtimes\codex-primary-runtime\dependencies\native\powershell\pwsh.exe'
  if (-not (Test-Path -LiteralPath $ps)) { $ps = (Get-Process -Id $PID).Path }
  $hd = if ($env:MY_HARNESS) { $env:MY_HARNESS } else { '{{KB_ROOT}}\my-harness' }
  $guard = Join-Path $PSScriptRoot 'memory-content-guard.ps1'
  if ($transcriptText -and (Test-Path -LiteralPath $guard)) {
    $memoryTargets = @()
    foreach ($match in [regex]::Matches($transcriptText, '(?i)[A-Za-z]:[\\/][^"''\s]*?\.md')) {
      $memoryTargets += ($match.Value -replace '/','\')
    }
    foreach ($match in [regex]::Matches($transcriptText, '(?i)(?<![\w\\/])记忆[\\/][^"''\s]+\.md')) {
      $candidate = $match.Value -replace '/','\'
      $memoryTargets += (Join-Path $hd $candidate)
    }
    $memoryTargets = @($memoryTargets | Where-Object { $_ -match '记忆' } | Select-Object -Unique)
    $memoryBlock = $null
    foreach ($target in $memoryTargets) {
      if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $hd ($target -replace '^\\','') }
      if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { continue }
      $guardOut = & $ps -NoProfile -ExecutionPolicy Bypass -File $guard -Path $target -Json 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0) {
        $memoryBlock = ('记忆内容体检未通过：' + $target + '。' + $guardOut.Trim())
        break
      }
    }
  }
  $output = & $ps -NoProfile -ExecutionPolicy Bypass -File $check -HarnessDir $hd -Json 2>&1 | Out-String
  $checkExit = $LASTEXITCODE
  # 施工类回合若未读记忆页，收工打印一行提醒（只读提示，不拦截、不写文件）
  if ($transcriptText -and $transcriptText -match '(?i)my-harness' -and $transcriptText -match '(?i)(apply_patch|ai-artifact-guard|\.codex-orders|Set-Content|Out-File|Add-Content)') {
    if ($transcriptText -notmatch 'memory\.md|记忆[\\/]') {
      [Console]::Error.Write('提醒：本回合是施工类但未读 记忆/memory.md；按 AGENTS 开工第1条执行类应列「本次加载」，涉及长期偏好/决策/纠正需带 memory.md。')
    }
  }
  if ($memoryBlock) {
    $json = @{ decision = 'block'; reason = $memoryBlock } | ConvertTo-Json -Compress
    [Console]::Out.Write($json)
    [Console]::Out.Flush()
    exit 0
  }
  if ($checkExit -eq 0) { exit 0 }

  # 台账卡片字段重复属于“文档整理债”，可以下一轮再修：
  # 只在仅此项失败时提醒、不强制退回，避免把正在干活的回合打断（2026-12-11）
  $checkJson = $null
  try {
    $jsonLine = ($output -split "\r?\n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1)
    if ($jsonLine) { $checkJson = $jsonLine | ConvertFrom-Json }
  } catch { $checkJson = $null }

  if ($checkJson -and $checkJson.fail -eq 1 -and @($checkJson.ledgerFail).Count -gt 0) {
    $ids = (@($checkJson.ledgerFail) -join ', ')
    $notice = ('提醒：台账 {0} 项目卡的「停在哪 / 下一步」有重复，按规则应各留 1 条。' -f $ids) +
              '本轮不拦截，但下次收工前必须压缩（旧条已进收件箱流水，可删）。'
    $noticeJson = @{ decision = 'block'; reason = $notice } | ConvertTo-Json -Compress
    [Console]::Out.Write($noticeJson)
    [Console]::Out.Flush()
    exit 0
  }

  $reason = @(
    '规则中枢结构校验未通过，收工被拦截。'
    '请先修复下列问题，再重跑 harness-structure-check.ps1；全 CLEAN 才能收工。'
    ''
    $output.Trim()
  ) -join "`n"

  $json = @{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress
  [Console]::Out.Write($json)
  [Console]::Out.Flush()
  exit 0
} catch {
  [Console]::Error.Write($_.Exception.Message)
  exit 0
}
