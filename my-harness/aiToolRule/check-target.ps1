<#
  check-target.ps1  -  path-target hard check (read-only, UTF-8 WITH BOM).
  Purpose: before touching any file, prove the absolute target belongs to exactly
  one registered project (项目/*.md '## 真实目录'). Fail-closed: if the target is
  in no project, or ambiguously under two projects, STOP and ask the user.
  Also reports the nearest '.codex-orders' ancestor (three-way gate hint).

  Encoding: this file contains Chinese literals, so it MUST keep the UTF-8 BOM
  (EF BB BF) on the first 3 bytes, or PS5.1 reads it as ANSI and garbles output.
  Runtime path/token literals are still built from [char] code points so logic
  never depends on how a given engine decodes the file.

  Usage:
    pwsh -NoProfile -ExecutionPolicy Bypass -File check-target.ps1 -TargetPath <绝对路径>\file
  Exit: 0 PASS, 2 FAIL (not-in-any / ambiguous / bad input).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$TargetPath,
  [string]$HarnessDir = $(if ($env:MY_HARNESS) { $env:MY_HARNESS } else { '{{KB_ROOT}}\my-harness' })
)

$ErrorActionPreference = 'Stop'

$secRealDir = '## ' + [string][char]0x771F + [char]0x5B9E + [char]0x76EE + [char]0x5F55   # '## 真实目录'
$projDirName = [string][char]0x9879 + [char]0x76EE                                    # '项目'

function Get-ProjectRoots {
  param([string]$Harness)
  $map = @()  # list of @{ Root; Page }
  $pd = Join-Path $Harness $projDirName
  if (-not (Test-Path -LiteralPath $pd)) { return $map }
  Get-ChildItem -LiteralPath $pd -Filter '*.md' -File |
    Where-Object { $_.Name -ne ([char]0x6A21 + [char]0x677F + '.md') } |
    ForEach-Object {
      $page = $_.Name
      $lines = Get-Content -LiteralPath $_.FullName -Encoding UTF8
      $inSec = $false
      foreach ($ln in $lines) {
        if ($ln -match '^##\s') { $inSec = ($ln.Trim() -eq $secRealDir); continue }
        if (-not $inSec) { continue }
        foreach ($m in [regex]::Matches($ln, '`([A-Za-z]:\\[^`]+)`')) {
          $p = $m.Groups[1].Value.Trim()
          if ($p -match '^[A-Za-z]:\\') {
            $map += [pscustomobject]@{ Root = $p.TrimEnd('\'); Page = $page }
          }
        }
      }
    }
  return $map
}

function Test-Under {
  param([string]$Root, [string]$Path)
  $r = [IO.Path]::GetFullPath($Root).TrimEnd('\')
  $p = [IO.Path]::GetFullPath($Path).TrimEnd('\')
  if ($p -ieq $r) { return $true }
  return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Find-Gate {
  param([string]$Path)
  $dir = if (Test-Path -LiteralPath $Path -PathType Container) { $Path } else { Split-Path -Path $Path -Parent }
  while (-not [string]::IsNullOrWhiteSpace($dir)) {
    # .codex-orders 是项目下的子目录：向上找「哪一层目录下存在 .codex-orders」，最近一层优先，
    # 这样混合工作区根的 .codex-orders 不会连坐子项目（与 AGENTS 门禁判据一致）。
    $candidate = Join-Path $dir '.codex-orders'
    if (Test-Path -LiteralPath $candidate -PathType Container) { return $candidate }
    $parent = Split-Path -Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
  }
  return $null
}

try {
  $targetFull = [IO.Path]::GetFullPath($TargetPath).TrimEnd('\')
  Write-Output "[check-target] target=$targetFull"

  # sidecar = 临时产物落点，不是施工目标；归属由其它规则管，这里直接放行
  if ($targetFull -match '[\\/]_ai_sidecar[\\/]') {
    Write-Output '[check-target] result=PASS'
    Write-Output '[check-target] reason=SIDECAR_NOT_A_BUILD_TARGET'
    exit 0
  }

  $roots = Get-ProjectRoots -Harness $HarnessDir
  $hit = @($roots | Where-Object { Test-Under -Root $_.Root -Path $targetFull })
  $gate = Find-Gate -Path $targetFull
  if ($gate) { Write-Output "[check-target] gate=.codex-orders FOUND $gate" }
  else { Write-Output '[check-target] gate=.codex-orders NONE' }

  foreach ($h in $hit) { Write-Output ("[check-target] candidate=({0}) root={1}" -f $h.Page, $h.Root) }

  if ($hit.Count -eq 0) {
    Write-Output '[check-target] result=FAIL'
    Write-Output '[check-target] reason=TARGET_NOT_IN_ANY_PROJECT'
    Write-Output '[check-target] hint=目标不在任何项目页「真实目录」下；先确认绝对路径，别在混合工作区根目录瞎写'
    exit 2
  }

  # 取最长根（最具体）；同长且属不同项目页 = 真歧义，停。
  $maxLen = ($hit | ForEach-Object { $_.Root.Length } | Measure-Object -Maximum).Maximum
  $top = @($hit | Where-Object { $_.Root.Length -eq $maxLen })
  $pages = @($top | ForEach-Object { $_.Page } | Sort-Object -Unique)
  Write-Output ("[check-target] owner={0}" -f ($pages -join ','))

  if ($pages.Count -gt 1) {
    Write-Output '[check-target] result=FAIL'
    Write-Output '[check-target] reason=AMBIGUOUS_OWNER'
    Write-Output '[check-target] hint=同一层命中多个项目根，停下问用户归属'
    exit 2
  }

  Write-Output '[check-target] result=PASS'
  Write-Output ('[check-target] reason=OWNER=' + $pages[0])
  exit 0
} catch {
  Write-Output '[check-target] result=FAIL'
  Write-Output ('[check-target] reason=ERROR ' + $_.Exception.Message)
  exit 2
}
