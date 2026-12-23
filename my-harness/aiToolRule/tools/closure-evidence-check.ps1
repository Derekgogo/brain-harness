<#
.SYNOPSIS
  Closure evidence checker for three-way collaboration.
.DESCRIPTION
  Validates that a case has one bound evidence chain: work order, changed hunk hash,
  WorkBuddy log, DeepSeek report, GLM report, build, service version and regression log.
  This script never generates a PASS; it only checks evidence consistency.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ProjectDir,
  [Parameter(Mandatory = $true)][string]$CaseId,
  [Parameter(Mandatory = $true)][string]$OrderFile,
  [Parameter(Mandatory = $true)][string]$DiffHunkFile,
  [Parameter(Mandatory = $true)][string]$DiffHash,
  [Parameter(Mandatory = $true)][string]$DeepseekReport,
  [Parameter(Mandatory = $true)][string]$GlmReport,
  [Parameter(Mandatory = $true)][string]$RegressionLog,
  [Parameter(Mandatory = $true)][string]$BuildResult,
  [string]$BuildLog = '',
  [Parameter(Mandatory = $true)][string]$ServicePid,
  [Parameter(Mandatory = $true)][string]$ServiceStartTime,
  [string]$ServiceCommandLinePattern = '',
  [Parameter(Mandatory = $true)][string]$TestDataScope,
  [Parameter(Mandatory = $true)][string]$DeepseekStatus,
  [string]$WorkbuddyLog = '',
  [string]$ManifestFile = '',
  [string]$AllowedRuleFiles = '',
  [switch]$NoProcessCheck
)

$ErrorActionPreference = 'Continue'
$issues = @()
$checks = @()

function Add-Check {
  param([string]$Name, [bool]$Ok, [string]$Detail)
  $script:checks += [pscustomobject]@{ name = $Name; result = $(if ($Ok) { 'PASS' } else { 'FAIL' }); detail = $Detail }
  if (-not $Ok) { $script:issues += "$Name :: $Detail" }
}

function Test-PathUnderDir {
  param([string]$Path, [string]$Root)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  $resolvedPath = (Resolve-Path -LiteralPath $Path).Path
  $resolvedRoot = (Resolve-Path -LiteralPath $Root).Path.TrimEnd([IO.Path]::DirectorySeparatorChar)
  if ($resolvedPath.StartsWith($resolvedRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  return $false
}

function Test-PathAmongRoots {
  param([string]$Path, [string[]]$Roots)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  try { $resolvedPath = (Resolve-Path -LiteralPath $Path).Path } catch { return $false }
  foreach ($root in $Roots) {
    if ([string]::IsNullOrWhiteSpace($root)) { continue }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
    if (Test-PathUnderDir -Path $resolvedPath -Root $root) { return $true }
  }
  return $false
}

function Get-RawOutputSection {
  param([string]$Text)
  $match = [regex]::Match($Text, '(?s)--- BEGIN RAW OUTPUT \(verbatim\) ---\s*(.*?)\s*--- END RAW OUTPUT ---')
  if ($match.Success) { return $match.Groups[1].Value }
  return $Text
}

$project = (Resolve-Path -LiteralPath $ProjectDir -ErrorAction Stop).Path
$ordersDir = Join-Path $project '.codex-orders'
Add-Check 'project-orders-dir' (Test-Path -LiteralPath $ordersDir -PathType Container) $ordersDir

$manifest = $null
$manifestPath = ''
if ($ManifestFile) {
  if (Test-Path -LiteralPath $ManifestFile -PathType Leaf) {
    $manifestPath = (Resolve-Path -LiteralPath $ManifestFile).Path
    Add-Check 'manifest-in-project' (Test-PathUnderDir -Path $ManifestFile -Root $ordersDir) $manifestPath
    try {
      $manifestRaw = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8
      $manifest = $manifestRaw | ConvertFrom-Json
      $manifestKeys = @('case_id','order_file','diff_hunk_file','diff_hash','deepseek_report','glm_report','regression_log','build_result','service_pid','service_start_time','test_data_scope','deepseek_status')
      $missingManifestKeys = @($manifestKeys | Where-Object { -not ($manifest.PSObject.Properties.Name -contains $_) })
      Add-Check 'manifest-required-fields' ($missingManifestKeys.Count -eq 0) "missing=$($missingManifestKeys -join ',')"
      Add-Check 'manifest-case-bound' ($manifest.case_id -eq $CaseId) "case_id=$($manifest.case_id) expected=$CaseId"
      $manifestBindings = @(
        @{ Name = 'manifest-order-bound'; Value = $manifest.order_file; Supplied = $OrderFile },
        @{ Name = 'manifest-diff-hunk-bound'; Value = $manifest.diff_hunk_file; Supplied = $DiffHunkFile },
        @{ Name = 'manifest-diff-hash-bound'; Value = $manifest.diff_hash; Supplied = $DiffHash },
        @{ Name = 'manifest-deepseek-report-bound'; Value = $manifest.deepseek_report; Supplied = $DeepseekReport },
        @{ Name = 'manifest-glm-report-bound'; Value = $manifest.glm_report; Supplied = $GlmReport },
        @{ Name = 'manifest-regression-log-bound'; Value = $manifest.regression_log; Supplied = $RegressionLog },
        @{ Name = 'manifest-build-result-bound'; Value = $manifest.build_result; Supplied = $BuildResult },
        @{ Name = 'manifest-service-pid-bound'; Value = [string]$manifest.service_pid; Supplied = $ServicePid },
        @{ Name = 'manifest-service-start-bound'; Value = $manifest.service_start_time; Supplied = $ServiceStartTime },
        @{ Name = 'manifest-test-data-scope-bound'; Value = $manifest.test_data_scope; Supplied = $TestDataScope },
        @{ Name = 'manifest-deepseek-status-bound'; Value = $manifest.deepseek_status; Supplied = $DeepseekStatus }
      )
      foreach ($binding in $manifestBindings) {
        Add-Check $binding.Name ([string]$binding.Value -eq [string]$binding.Supplied) "manifest=$($binding.Value) supplied=$($binding.Supplied)"
      }
    } catch {
      Add-Check 'manifest-json-valid' $false $_.Exception.Message
    }
  } else {
    Add-Check 'manifest-exists' $false $ManifestFile
  }
}

if ($AllowedRuleFiles) {
  $ruleRoots = @($AllowedRuleFiles -split '\|' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  $ruleHunks = @((Get-Content -LiteralPath $DiffHunkFile -Raw -Encoding UTF8) -split "`n" | Where-Object { $_ -match '^\+\+\+ b/' -or $_ -match '^--- a/' })
  foreach ($line in $ruleHunks) {
    $candidate = ($line -replace '^\+\+\+ b/', '' -replace '^--- a/', '').Trim()
    Add-Check 'rule-file-boundary' (Test-PathAmongRoots -Path $candidate -Roots $ruleRoots) "file=$candidate roots=$($ruleRoots -join '|')"
  }
}

$order = ''
if (Test-Path -LiteralPath $OrderFile -PathType Leaf) {
  $order = (Resolve-Path -LiteralPath $OrderFile).Path
  Add-Check 'order-in-project' (Test-PathUnderDir -Path $OrderFile -Root $ordersDir) $order
} else {
  Add-Check 'order-exists' $false $OrderFile
}

$hunkHash = ''
if (Test-Path -LiteralPath $DiffHunkFile -PathType Leaf) {
  $bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $DiffHunkFile).Path)
  $hunkHash = (Get-FileHash -InputStream ([IO.MemoryStream]::new($bytes)) -Algorithm SHA256).Hash.ToLowerInvariant()
  Add-Check 'diff-hash-match' ($hunkHash -eq $DiffHash.Trim().ToLowerInvariant()) "computed=$hunkHash expected=$($DiffHash.Trim().ToLowerInvariant())"
} else {
  Add-Check 'diff-hunk-exists' $false $DiffHunkFile
}

if ($WorkbuddyLog) {
  Add-Check 'workbuddy-log-exists' (Test-Path -LiteralPath $WorkbuddyLog -PathType Leaf) $WorkbuddyLog
}

$deepseekText = ''
$deepseekPath = ''
if (Test-Path -LiteralPath $DeepseekReport -PathType Leaf) {
  $deepseekPath = (Resolve-Path -LiteralPath $DeepseekReport).Path
  $deepseekText = Get-Content -LiteralPath $deepseekPath -Raw -Encoding UTF8
  $deepseekRaw = Get-RawOutputSection -Text $deepseekText
  Add-Check 'deepseek-report-in-project' (Test-PathUnderDir -Path $DeepseekReport -Root $ordersDir) $deepseekPath
  Add-Check 'deepseek-clean-output' ($deepseekRaw -match '\[status=OK\]' -and $deepseekRaw -notmatch '502 \(Bad Gateway\)|status=DEGRADED|Max turns exceeded|CIRCUIT_OPEN|BUSY') 'status=OK and no channel failure markers in RAW OUTPUT'
  Add-Check 'deepseek-case-bound' ($deepseekText -match [regex]::Escape($CaseId)) "case_id=$CaseId"
  $usableMatch = [regex]::Match($deepseekRaw, '是否可用于验收[：:]\s*(是|否)')
  Add-Check 'deepseek-usable-for-acceptance' ($usableMatch.Success -and $usableMatch.Groups[1].Value -eq '是') 'RAW OUTPUT 是否可用于验收=是'
  $conclusionMatch = [regex]::Match($deepseekRaw, '(?:^|\r?\n)\s*结论[：:]\s*(PASS|FAIL)')
  if ($conclusionMatch.Success) {
    Add-Check 'deepseek-status-matches-conclusion' ($conclusionMatch.Groups[1].Value.ToUpperInvariant() -eq $DeepseekStatus.Trim().ToUpperInvariant()) "report=$($conclusionMatch.Groups[1].Value) supplied=$DeepseekStatus"
  }
} else {
  Add-Check 'deepseek-report-exists' $false $DeepseekReport
}

$deepseekStatusUpper = $DeepseekStatus.Trim().ToUpperInvariant()
Add-Check 'deepseek-status-value' ($deepseekStatusUpper -in @('PASS', 'FAIL')) "DeepseekStatus=$DeepseekStatus"

$glm = $null
$glmPath = ''
if (Test-Path -LiteralPath $GlmReport -PathType Leaf) {
  $glmPath = (Resolve-Path -LiteralPath $GlmReport).Path
  $glmRaw = Get-Content -LiteralPath $glmPath -Raw -Encoding UTF8
  Add-Check 'glm-report-in-project' (Test-PathUnderDir -Path $GlmReport -Root $ordersDir) $glmPath
  Add-Check 'glm-report-today' ((Get-Item -LiteralPath $glmPath).LastWriteTime.Date -eq (Get-Date).Date) "lastWrite=$((Get-Item -LiteralPath $glmPath).LastWriteTime)"
  try {
    $glm = $glmRaw | ConvertFrom-Json
    Add-Check 'glm-case-bound' ($glm.case_id -eq $CaseId) "case_id=$($glm.case_id) expected=$CaseId"
    $requiredFields = @('stage','case_id','verdict','checks','violations','missing_evidence','corrections','recommendation')
    $missingFields = @($requiredFields | Where-Object { -not ($glm.PSObject.Properties.Name -contains $_) })
    Add-Check 'glm-eight-fields' ($missingFields.Count -eq 0) "missing=$($missingFields -join ',')"
    Add-Check 'glm-stage' ($glm.stage -in @('pre-dispatch','post-review','pre-finish')) "stage=$($glm.stage)"
    Add-Check 'glm-stage-pre-finish' ($glm.stage -eq 'pre-finish') "stage=$($glm.stage) expected=pre-finish"
    Add-Check 'glm-not-degraded' ($glm.verdict -ne 'DEGRADED' -and $glm.recommendation -ne 'DEGRADED' -and $glm.PSObject.Properties.Name -notcontains 'status') 'no top-level DEGRADED status'
    Add-Check 'glm-verdict' ($glm.verdict -eq '流程合规') "verdict=$($glm.verdict)"
    Add-Check 'glm-recommendation' ($glm.recommendation -eq '继续') "recommendation=$($glm.recommendation)"
  } catch {
    Add-Check 'glm-json-valid' $false $_.Exception.Message
  }
} else {
  Add-Check 'glm-report-exists' $false $GlmReport
}

$regressionText = ''
if (Test-Path -LiteralPath $RegressionLog -PathType Leaf) {
  $regressionText = Get-Content -LiteralPath $RegressionLog -Raw -Encoding UTF8
  Add-Check 'regression-log-exists' $true $RegressionLog
  $summary = [regex]::Match($regressionText, 'SUMMARY\s+PASS=(\d+)\s+FAIL=(\d+)')
  Add-Check 'regression-summary' $summary.Success $(if ($summary.Success) { $summary.Value } else { 'SUMMARY not found' })
  if ($summary.Success) {
    Add-Check 'regression-pass-positive' ([int]$summary.Groups[1].Value -gt 0) $summary.Value
    Add-Check 'regression-zero-fail' ([int]$summary.Groups[2].Value -eq 0) $summary.Value
  }
} else {
  Add-Check 'regression-log-exists' $false $RegressionLog
}

Add-Check 'build-pass' ($BuildResult.Trim().ToUpperInvariant() -eq 'PASS') "BuildResult=$BuildResult"
if ($BuildLog) {
  if (Test-Path -LiteralPath $BuildLog -PathType Leaf) {
    $buildText = Get-Content -LiteralPath $BuildLog -Raw -Encoding UTF8
    Add-Check 'build-log-pass' ($buildText -match '(?i)build\s*succeeded|npm run build[^\r\n]*PASS|PASS') $BuildLog
  } else {
    Add-Check 'build-log-exists' $false $BuildLog
  }
}
Add-Check 'service-pid' ($ServicePid.Trim() -match '^\d+$') "ServicePid=$ServicePid"
$parsedStart = [datetime]::MinValue
Add-Check 'service-start-time' ([datetime]::TryParse($ServiceStartTime, [ref]$parsedStart)) "ServiceStartTime=$ServiceStartTime"

if (-not $NoProcessCheck -and $ServicePid.Trim() -match '^\d+$') {
  try {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$($ServicePid.Trim())" -ErrorAction Stop
    Add-Check 'service-process-running' ($null -ne $proc) "pid=$($ServicePid.Trim())"
    if ($null -ne $proc -and $parsedStart -ne [datetime]::MinValue) {
      Add-Check 'service-start-match' ([math]::Abs(($proc.CreationDate - $parsedStart).TotalMinutes) -le 2) "actual=$($proc.CreationDate) expected=$parsedStart"
    }
    if ($null -ne $proc -and $ServiceCommandLinePattern) {
      Add-Check 'service-command-line' ($proc.CommandLine -like "*$ServiceCommandLinePattern*") "pattern=$ServiceCommandLinePattern"
    }
  } catch {
    Add-Check 'service-process-running' $false $_.Exception.Message
  }
}

$scope = $TestDataScope.Trim()
Add-Check 'test-data-scope' ($scope.Length -ge 10 -and $scope -match '(?i)cleanup|seed' -and $scope -match '(?i)prefix|残留|residual|count') "TestDataScope=$scope"

$status = '未闭环'
$exitCode = 1
if ($glm -and $glm.verdict -eq '流程违规') {
  $status = '停止'
  $exitCode = 3
} elseif ($issues.Count -gt 0) {
  $status = '未闭环'
  $exitCode = 1
} elseif ($deepseekStatusUpper -eq 'FAIL') {
  $status = '流程闭环但技术不通过'
  $exitCode = 2
} elseif ($deepseekStatusUpper -eq 'PASS') {
  $status = '可收工'
  $exitCode = 0
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$report = Join-Path $ordersDir ($stamp + '-closure-check.json')
$payload = [pscustomobject]@{
  created_at = Get-Date -Format o
  case_id = $CaseId
  status = $status
  evidence_result = $(if ($issues.Count -eq 0) { 'PASS' } else { 'FAIL' })
  closure_state = $status
  checks = $checks
  issues = $issues
  evidence = [pscustomobject]@{
    order_file = $order
    diff_hunk_file = (Resolve-Path -LiteralPath $DiffHunkFile -ErrorAction SilentlyContinue).Path
    diff_hash = $hunkHash
    deepseek_report = $deepseekPath
    deepseek_status = $deepseekStatusUpper
    glm_report = $glmPath
    regression_log = $RegressionLog
    workbuddy_log = $WorkbuddyLog
    manifest_file = $manifestPath
    allowed_rule_files = $AllowedRuleFiles
    service_pid = $ServicePid
    service_start_time = $ServiceStartTime
    service_command_line_pattern = $ServiceCommandLinePattern
    test_data_scope = $TestDataScope
    build_log = $BuildLog
  }
  note = 'Evidence checker only. It does not produce DeepSeek or GLM conclusions.'
}
[IO.File]::WriteAllText($report, ($payload | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))

Write-Host "[closure-check] case_id=$CaseId"
Write-Host "[closure-check] status=$status"
Write-Host "[closure-check] checks=$($checks.Count) issues=$($issues.Count)"
if ($issues.Count -gt 0) {
  $issues | ForEach-Object { Write-Host "FAIL $_" }
}
Write-Host "[closure-check] report=$report"
exit $exitCode
