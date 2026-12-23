[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ProjectDir,
  [datetime]$Since = (Get-Date).Date,
  # 默认只扫项目根一层（旧行为，Stop 钩子等沿用）；-Recurse 才进子目录（2026-12-11）
  [switch]$Recurse,
  # 递归最大深度，防止在深层仓库里跑太久；1 = 仅根目录
  [int]$MaxDepth = 6
)

$ErrorActionPreference = 'Stop'

function Get-TempPattern {
  param([string]$Name)
  if ($Name -match '^(_tmp|tmp_|temp_|_preview|preview[_-])') { return 'PREFIX' }
  if ($Name -match '^(_probe|probe[_-]|_verify|verify[_-])') { return 'PROBE' }
  if ($Name -match '^_[^_]+_probe') { return 'PROBE' }
  if ($Name -match '[_-](probe|diag|draft|scratch|verify)[_-]') { return 'KEYWORD' }
  if ($Name -match '\.(log|tmp|bak|orig)$') { return 'EXTENSION' }
  if ($Name -match '\.(png|jpg|jpeg|gif|webp)$' -and $Name -match '(tmp|preview|snap|probe|verify)') { return 'IMAGE' }
  return ''
}

# 目录名也算：_tmp\draft.md 这类“文件名干净、父目录是临时目录”的产物必须拦住（2026-12-11）
function Get-TempPatternInPath {
  param([string]$RelativePath)
  foreach ($seg in ($RelativePath -split '[\\/]')) {
    if ([string]::IsNullOrWhiteSpace($seg)) { continue }
    $p = Get-TempPattern -Name $seg
    if (-not [string]::IsNullOrWhiteSpace($p)) { return ($p + ':' + $seg) }
  }
  return ''
}

# 归档目录不进违规统计：`.codex-orders-archive-*` 是门禁卡的合法归档位（2026-12-11）
function Test-ArchiveDirName {
  param([string]$Name)
  return ($Name -match '^\.codex-orders-archive-')
}

# 递归时的固定例外：工具自身运行时目录、依赖、版本库、构建产物、旁路目录（2026-12-11）
# 这些目录里的 .log/.bak 是工具正常工作产物，不是 AI 临时垃圾
function Test-ExcludedDirName {
  param([string]$Name)
  if (Test-ArchiveDirName -Name $Name) { return $true }
  return ($Name -match '^(node_modules|\.git|dist|build|\.cache|__pycache__|\.venv|venv|channel-state|\.playwright-cli|\.sandbox|visualizations)$') -or
         ($Name -eq '_ai_sidecar') -or
         ($Name -eq '.codex-orders') -or
         ($Name -in @('归档', '备份'))
}

# 剪枝递归：遇到例外目录直接不进，不在 node_modules 里白跑几分钟（2026-12-11）
# 相对路径：PowerShell 5.1 没有 [IO.Path]::GetRelativePath（.NET Core 才有），按前缀裁剪兜底
function Get-RelPath {
  param([string]$Base, [string]$Full)
  $prefix = $Base.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
  if ($Full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
    return $Full.Substring($prefix.Length)
  }
  return $Full
}

function Test-RuntimeLog {
  param([string]$RelativePath)
  $segs = $RelativePath -split '[\\/]'
  $name = $segs[-1]
  # 只认“常规日志名”：<任意>.log、<服务>.err.log、<服务>.out.log；带 _tmp/_probe/-draft- 的一律不算
  if ($name -notmatch '^[A-Za-z0-9_.-]+\.log$') { return $false }
  $pattern = Get-TempPattern -Name $name
  if ($pattern -ne 'EXTENSION') { return $false }
  if ($segs.Count -ge 2) {
    $parent = $segs[-2]
    if ($parent -match '^(logs|log)$') { return $true }
  }
  # 启动脚本的重定向日志：<服务>.err.log / <服务>.out.log 放在服务目录下
  return ($name -match '^[A-Za-z0-9_-]+\.(err|out)\.log$')
}

function Get-ScannedFile {
  param([string]$Root, [int]$Depth)

  $stack = New-Object System.Collections.Stack
  $stack.Push([pscustomobject]@{ Dir = $Root; Level = 0 })

  while ($stack.Count -gt 0) {
    $cur = $stack.Pop()
    $children = Get-ChildItem -LiteralPath $cur.Dir -Force -ErrorAction SilentlyContinue
    foreach ($item in $children) {
      if ($item.PSIsContainer) {
        if ($cur.Level + 1 -gt $Depth) { continue }
        if (Test-ExcludedDirName -Name $item.Name) { continue }
        $stack.Push([pscustomobject]@{ Dir = $item.FullName; Level = ($cur.Level + 1) })
      } else {
        $item
      }
    }
  }
}

try {
  $projectFull = [IO.Path]::GetFullPath($ProjectDir).TrimEnd('\', '/')
  Write-Output "[ai-artifact-audit] project=$projectFull"
  Write-Output ("[ai-artifact-audit] since={0:yyyy-MM-dd HH:mm:ss}" -f $Since)

  $violations = @()
  $scanDepth = if ($Recurse) { [Math]::Max(1, $MaxDepth) } else { 0 }
  Write-Output ("[ai-artifact-audit] mode={0} depth={1}" -f ($(if ($Recurse) { 'RECURSE' } else { 'ROOT_ONLY' })), $scanDepth)

  $files = @(Get-ScannedFile -Root $projectFull -Depth $scanDepth) |
    Where-Object { $_.LastWriteTime -ge $Since }
  foreach ($file in $files) {
    # 递归模式下把相对路径一起纳入判断：_tmp\draft.md 这类“目录是临时名”的也要抓（2026-12-11）
    $rel = Get-RelPath -Base $projectFull -Full $file.FullName
    $pattern = if ($Recurse) { Get-TempPatternInPath -RelativePath $rel } else { Get-TempPattern -Name $file.Name }
    # 运行时日志按「工具自身状态」保留原路径，不算 AI 临时产物（细则判断顺序第 3 条，2026-12-11）
    if ($Recurse -and $pattern -ne '' -and (Test-RuntimeLog -RelativePath $rel)) {
      Write-Output ('[ai-artifact-audit] SKIP runtime-log path=' + $rel)
      continue
    }
    if (-not [string]::IsNullOrWhiteSpace($pattern)) {
      $violations += [pscustomobject]@{ Relative = $rel; Pattern = $pattern; Kind = 'FILE' }
    }
  }

  # 空目录（如 _tmp\ 建了却没放文件）也要算；例外目录一律不判（2026-12-11）
  $dirs = @(Get-ChildItem -LiteralPath $projectFull -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object {
      $_.LastWriteTime -ge $Since -and
      -not (Test-ExcludedDirName -Name $_.Name)
    })
  foreach ($dir in $dirs) {
    $pattern = Get-TempPattern -Name $dir.Name
    if (-not [string]::IsNullOrWhiteSpace($pattern)) {
      $violations += [pscustomobject]@{ Relative = $dir.Name; Pattern = $pattern; Kind = 'DIR' }
    }
  }

  if ($violations.Count -eq 0) {
    # 规则中枢额外做结构校验：防止“只改模板、不回填存量项目页”（2026-12-11）
    $structureScript = Join-Path $PSScriptRoot 'harness-structure-check.ps1'
    if ((Test-Path -LiteralPath (Join-Path $projectFull '规则.md')) -and (Test-Path -LiteralPath $structureScript)) {
      & $structureScript -HarnessDir $projectFull
      if ($LASTEXITCODE -ne 0) {
        Write-Output '[ai-artifact-audit] result=FAIL structure=FAIL'
        exit 1
      }
    }
    Write-Output '[ai-artifact-audit] result=CLEAN'
    exit 0
  }

  # 递归模式按相对路径去重排序；根模式保持旧输出形态
  foreach ($item in $violations) {
    $depth = if ($item.Relative -match '[\\/]') { ($item.Relative -split '[\\/]').Count - 1 } else { 0 }
    Write-Output ('[ai-artifact-audit] VIOLATION pattern={0} kind={1} depth={2} path={3}' -f $item.Pattern, $item.Kind, $depth, $item.Relative)
  }
  Write-Output ("[ai-artifact-audit] result=FAIL count={0}" -f $violations.Count)
  exit 1
} catch {
  Write-Output '[ai-artifact-audit] result=ERROR'
  Write-Output ('[ai-artifact-audit] reason=' + $_.Exception.Message)
  exit 1
}
