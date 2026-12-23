[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ProjectDir,
  [string]$TargetPath
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($TargetPath)) {
  $TargetPath = $ProjectDir
}

function Test-PathUnder {
  param([string]$Root, [string]$Path)
  $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
  $pathFull = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
  $rootPrefix = $rootFull + [IO.Path]::DirectorySeparatorChar
  if ($pathFull -ieq $rootFull) { return $true }
  return $pathFull.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
}

# 只认“文件名像临时产物”，不再判“能不能改生产代码”（2026-12-11）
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

# 目标自身向上找规则中枢，不依赖传入的 -ProjectDir（2026-12-11）
function Find-RuleHub {
  param([string]$Path)
  $dir = if (Test-Path -LiteralPath $Path -PathType Container) { $Path } else { Split-Path -Path $Path -Parent }
  while (-not [string]::IsNullOrWhiteSpace($dir)) {
    if ((Test-Path -LiteralPath (Join-Path $dir '规则.md')) -and (Test-Path -LiteralPath (Join-Path $dir 'aiToolRule'))) {
      return [IO.Path]::GetFullPath($dir)
    }
    $parent = Split-Path -Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
  }
  return $null
}

try {
  $projectFull = [IO.Path]::GetFullPath($ProjectDir).TrimEnd('\', '/')
  $targetFull = [IO.Path]::GetFullPath($TargetPath).TrimEnd('\', '/')
  $projectParent = Split-Path -Path $projectFull -Parent
  $projectName = Split-Path -Path $projectFull -Leaf
  $sidecarRoot = Join-Path (Join-Path $projectParent '_ai_sidecar') $projectName

  Write-Output "[ai-artifact-guard] project=$projectFull"
  Write-Output "[ai-artifact-guard] target=$targetFull"

  # 两种旁路公式都认：<项目父目录>\_ai_sidecar\<项目名>（旧）与 <项目>\_ai_sidecar\<项目名>（现场在用，2026-12-11）
  $inSidecar = (Test-PathUnder -Root $sidecarRoot -Path $targetFull) -or
               (Test-PathUnder -Root (Join-Path $projectFull '_ai_sidecar') -Path $targetFull)
  if ($inSidecar) {
    Write-Output '[ai-artifact-guard] result=ALLOW'
    Write-Output '[ai-artifact-guard] reason=SIDECAR_PATH'
    Write-Output "[ai-artifact-guard] sidecar=$sidecarRoot"
    exit 0
  }

  $ruleHub = Find-RuleHub -Path $targetFull
  if ($ruleHub) {
    $rel = $targetFull.Substring($ruleHub.Length).TrimStart('\', '/')
    $top = ($rel -split '[\\/]')[0]
    $name = Split-Path -Path $targetFull -Leaf
    $inDocDir = (@('aiToolRule','技能','项目','记忆','收件箱','归档','tools') -contains $top) -or
                (($rel -notmatch '[\\/]') -and $name -match '\.(md|txt)$')
    $looksTemp = -not [string]::IsNullOrWhiteSpace((Get-TempPatternInPath -RelativePath $rel))
    if ($inDocDir -and -not $looksTemp) {
      Write-Output '[ai-artifact-guard] result=ALLOW'
      Write-Output '[ai-artifact-guard] reason=RULE_HUB_DOC'
      exit 0
    }
  }

  if (Test-PathUnder -Root $projectFull -Path $targetFull) {
    $relProject = $targetFull.Substring($projectFull.Length).TrimStart('\', '/')
    $tempPattern = Get-TempPatternInPath -RelativePath $relProject
    if ([string]::IsNullOrWhiteSpace($tempPattern)) {
      Write-Output '[ai-artifact-guard] result=ALLOW'
      Write-Output '[ai-artifact-guard] reason=PRODUCTION_OR_DELIVERABLE'
      Write-Output '[ai-artifact-guard] note=本脚本不授权生产代码改动；源码与交付物由施工协作门禁或用户当次授权判断'
      exit 0
    }
    Write-Output '[ai-artifact-guard] result=BLOCK'
    Write-Output ('[ai-artifact-guard] reason=TEMP_ARTIFACT_INSIDE_PROJECT pattern=' + $tempPattern)
    Write-Output "[ai-artifact-guard] sidecar=$sidecarRoot\<YYYYMMDD 或主题>\"
    exit 2
  }

  Write-Output '[ai-artifact-guard] result=BLOCK'
  Write-Output '[ai-artifact-guard] reason=OUTSIDE_SIDECAR'
  Write-Output "[ai-artifact-guard] sidecar=$sidecarRoot\<YYYYMMDD 或主题>\"
  exit 2
} catch {
  Write-Output '[ai-artifact-guard] result=ERROR'
  Write-Output ('[ai-artifact-guard] reason=' + $_.Exception.Message)
  exit 1
}
