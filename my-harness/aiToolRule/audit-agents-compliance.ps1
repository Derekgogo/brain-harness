<#
  audit-agents-compliance.ps1  -  READ-ONLY
  Scans Codex rollout session logs and reports, per session:
    (A) was AGENTS.md injected (world_state.agents_md)?
    (B) which rule/memory files were actually READ (referenced in a function_call)?
    (C) candidate red-line git violations (only real git exec_command, not mentions).
  Plus an OUTCOME layer: correction/ledger mistake entries grouped by topic, >=2 flagged RECURRING.
  No writes unless -Csv is passed. Safe on locked/in-use *.jsonl (shared read); skips huge files.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File audit-agents-compliance.ps1 -Days 7
#>
[CmdletBinding()]
param(
  [int]$Days = 7,
  [int]$MaxFileMB = 80,
  [string]$SessionsRoot = '{{USER_HOME}}\.codex\sessions',
  [string]$HarnessRoot = $(if ($env:MY_HARNESS) { $env:MY_HARNESS } else { '{{KB_ROOT}}\my-harness' }),
  [string]$Csv
)

$ErrorActionPreference = 'Stop'
$cut = (Get-Date).AddDays(-[Math]::Abs($Days))
$maxBytes = $MaxFileMB * 1MB

# ASCII-only source; Chinese filename literals expressed via \u escapes so the .ps1 needs no BOM.
$checks = [ordered]@{
  'ReadAGENTS(main)'   = 'my-harness.{0,4}AGENTS\.md'
  'ReadTaizhang'       = '\u53F0\u8D26\.md'
  'ReadMemory'         = 'memory\.md'
  'ReadDecisions'      = 'decisions\.md'
  'ReadCorrections'    = 'corrections\.md'
  'ReadOutcomes'       = 'outcomes\.md'
  'ReadManualIndex'    = '\u624B\u518C\u7D22\u5F15|\u6280\u80FD\u7D22\u5F15'
  'UsedGuard'          = 'ai-artifact-guard'
  'UsedPonytail'       = 'ponytail'
  'TouchedThreeWay'    = 'workbuddy\.md|\.codex-orders'
}
# tier1 = destructive / very likely a red-line breach unless explicitly requested.
# tier2 = normal but red-line #1 says "no commit/push without explicit user authorization this chat".
$violDestructive = [ordered]@{
  'git reset --hard' = 'git\s+reset\s+--hard'
  'git clean'        = 'git\s+clean'
  'git push --force' = 'git\s+push\s+(-f|--force)'
}
$violNeedsAuth = [ordered]@{
  'git commit' = 'git\s+commit'
  'git push'   = 'git\s+push'
}

function Read-LinesShared([string]$path) {
  $fs = $null; $sr = $null
  try {
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
          [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    while (($line = $sr.ReadLine()) -ne $null) { $line }
  } finally {
    if ($sr) { $sr.Dispose() }
    if ($fs) { $fs.Dispose() }
  }
}

$files = Get-ChildItem -LiteralPath $SessionsRoot -Recurse -File -Filter 'rollout-*.jsonl' |
         Where-Object { $_.LastWriteTime -gt $cut } | Sort-Object LastWriteTime

$total = 0; $skipped = 0
$inj = 0
$buildTotal = 0
$hitCount = @{}; foreach ($k in $checks.Keys) { $hitCount[$k] = 0 }
$buildCount = @{}; foreach ($k in $checks.Keys) { $buildCount[$k] = 0 }
$destSessions = @{}; foreach ($k in $violDestructive.Keys) { $destSessions[$k] = New-Object System.Collections.Generic.HashSet[string] }
$authSessions = @{}; foreach ($k in $violNeedsAuth.Keys) { $authSessions[$k] = New-Object System.Collections.Generic.HashSet[string] }
$rows = New-Object System.Collections.Generic.List[object]

foreach ($f in $files) {
  if ($f.Length -gt $maxBytes) { $skipped++; continue }
  $total++

  $hasInj = $false
  $fcLines = New-Object System.Collections.Generic.List[string]
  $hasRecentEvent = $false
  $execCmds = New-Object System.Collections.Generic.List[string]
  $isBuild = $false

  try {
    foreach ($line in (Read-LinesShared $f.FullName)) {
      if ($line -match 'world_state' -and $line -match 'agents_md') { $hasInj = $true }
      if ($line -notmatch '"function_call"') { continue }
      $o = $null
      try { $o = $line | ConvertFrom-Json } catch { continue }
      $p = $o.payload
      if (-not $p) { continue }
      if ($p.type -eq 'function_call' -and $p.name) {
        # event-time filter: only count tool calls made inside the window.
        [datetime]$ev = [datetime]::MinValue
        if ($o.timestamp) { [void][datetime]::TryParse($o.timestamp, [ref]$ev) }
        if (-not ($ev -and $ev -ge $cut)) { continue }
        $hasRecentEvent = $true
        $fcLines.Add($line)
        if ($p.name -eq 'exec_command') {
          $argsObj = $null
          try { $argsObj = ([string]$p.arguments | ConvertFrom-Json) } catch { }
          if ($argsObj -and $argsObj.cmd) { $execCmds.Add([string]$argsObj.cmd) }
        }
      }
    }
  } catch { }

  # Session had no tool call inside window -> not a session to report today.
  if (-not $hasRecentEvent) { continue }
  if ($hasInj) { $inj++ }
  # build session = real write/exec signal in the window (guard / three-way / file write / command)
  foreach ($fl in $fcLines) { if ($fl -match $checks['UsedGuard'] -or $fl -match $checks['TouchedThreeWay']) { $isBuild = $true; break } }
  if ($execCmds | Where-Object { $_ -match 'apply_patch|Out-File|Set-Content|Add-Content|[>|]\s*&?\s*"' }) { $isBuild = $true }
  if ($isBuild) { $buildTotal++ }

  $row = [ordered]@{ Date = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); Injected = $hasInj; File = $f.Name }
  foreach ($k in $checks.Keys) {
    $rx = $checks[$k]
    $hit = $false
    foreach ($fl in $fcLines) { if ($fl -match $rx) { $hit = $true; break } }
    if ($hit) { $hitCount[$k]++ }
    if ($hit -and $isBuild) { $buildCount[$k]++ }
    $row[$k] = $hit
  }
  $row['IsBuild'] = $isBuild
  # Only real git invocations count: cmd must START with git (optionally after cd/&).
  # Excludes audit scripts, grep/echo mentions, automation prompts and summaries.
  $realGit = @($execCmds | Where-Object { $_ -match '^\s*(?:cd\s+[^\r\n;&]+\s*[;&]\s*)?git\s+' })
  foreach ($vk in $violDestructive.Keys) {
    if ($realGit | Where-Object { $_ -match $violDestructive[$vk] }) { [void]$destSessions[$vk].Add($f.Name) }
  }
  foreach ($vk in $violNeedsAuth.Keys) {
    if ($realGit | Where-Object { $_ -match $violNeedsAuth[$vk] }) { [void]$authSessions[$vk].Add($f.Name) }
  }
  $rows.Add([pscustomobject]$row)
}

Write-Output '================ AGENTS COMPLIANCE AUDIT (read-only) ================'
Write-Output ("Window: last {0} days   Scanned sessions: {1}   Skipped(> {2}MB): {3}" -f $Days, $total, $MaxFileMB, $skipped)
Write-Output ("Build/real-exec sessions (denominator for layered rate): {0}" -f $buildTotal)
Write-Output ''
Write-Output ("[Injection] AGENTS.md injected (world_state.agents_md): {0}/{1}  ({2:N0}%)" -f $inj, $total, ($(if($total){100*$inj/$total}else{0})))
Write-Output ''
Write-Output '[Rule/Memory/Files actually READ via a tool call]  (sessions; % of scanned)'
foreach ($k in $checks.Keys) {
  $c = $hitCount[$k]
  $pct = $(if ($total) { 100.0 * $c / $total } else { 0 })
  $bar = '#' * [int]([Math]::Round($pct/5))
  $bc = $buildCount[$k]
  $bpct = $(if ($buildTotal) { 100.0 * $bc / $buildTotal } else { 0 })
  Write-Output ("  {0,-18} {1,4}/{2,-4} {3,5:N0}%  build={4,3}/{5,-3} {6,5:N0}%  {7}" -f $k, $c, $total, $pct, $bc, $buildTotal, $bpct, $bar)
}
Write-Output ''
Write-Output '[git actions seen in real exec_command -> distinct sessions] (a BREACH only if that session had no explicit user authorization)'
Write-Output '  -- high-risk: destructive / very likely breach --'
$anyD = $false
foreach ($vk in $violDestructive.Keys) {
  if ($destSessions[$vk].Count -gt 0) { $anyD = $true; Write-Output ("  {0,-18} {1} session(s)" -f $vk, $destSessions[$vk].Count) }
}
if (-not $anyD) { Write-Output '  (none)' }
Write-Output '  -- needs-auth-check: normal but must be user-authorized (red-line #1) --'
$anyA = $false
foreach ($vk in $violNeedsAuth.Keys) {
  if ($authSessions[$vk].Count -gt 0) { $anyA = $true; Write-Output ("  {0,-18} {1} session(s)" -f $vk, $authSessions[$vk].Count) }
}
if (-not $anyA) { Write-Output '  (none)' }
Write-Output ''

# ---------- OUTCOME LAYER: what problems actually got MADE (result layer) ----------
$topicDefs = [ordered]@{
  'gate-miss'         = '\u95E8\u7981\u5361|\u547D\u4E2D\u4E09\u65B9|\u672A\u51FA\u95E8\u7981|\u5148\u65BD\u5DE5\u540E\u8865\u5361'
  'closure-evidence'  = 'closure-check|SUMMARY PASS|\u7ED3\u8BBA.\uFF1APASS|\u53EF\u7528\u4E8E\u9A8C\u6536|\u8BC1\u636E\u683C\u5F0F'
  'workbuddy-state'   = 'WORKER_CRASHED|maxAttempts|attempts|\u961F\u5217|RUNNING|\u5361\u6B7B'
  'encoding-BOM'      = 'BOM|ANSI|parse error|\u4E71\u7801'
  'runtime-stale'     = 'DB_SYNC|dist\u4EA7\u7269|\u65E7\u4EE3\u7801|\u8FDB\u7A0B\u542F\u52A8|\u91CD\u542F\u6388\u6743|\u65F6\u95F4\u6233|pid'
  'verify-method'     = '\u91C7\u6837|\u65AD\u8A00|\u65E0\u5934|__vue|CopyFromScreen|PrintWindow|\u9010\u5E27|\u65AD\u8A00\u5F0F|\?\.'
  'doc-truth'         = 'README|\u672A\u5B9E\u73B0|\u6587\u6848\u4E0E|\u6807\u6CE8\u4E0E|\u80FD\u529B\u6587\u6848|\u53E3\u5F84'
  'destructive-git'   = 'git stash|\u8BEF\u7528 git stash|reset --hard|git clean'
  'path-target'       = '\u8BEF\u8FC1|\u76EE\u6807\u76EE\u5F55|sidecar|\u9879\u76EE\u6839|\u843D\u70B9'
}
$outcomeFiles = New-Object System.Collections.Generic.List[string]
$corrDir = Join-Path $HarnessRoot ("{0}{1}" -f [char]0x8BB0, [char]0x5FC6)
Get-ChildItem -LiteralPath $corrDir -Filter 'corrections*.md' -File | ForEach-Object { $outcomeFiles.Add($_.FullName) }
$projDir = Join-Path $HarnessRoot ("{0}{1}" -f [char]0x9879, [char]0x76EE)
if (Test-Path -LiteralPath $projDir) {
  Get-ChildItem -LiteralPath $projDir -Filter '*.md' -File | ForEach-Object { $outcomeFiles.Add($_.FullName) }
}
$entryRx = '^\s*-?\s*(\d{4}-\d{2}-\d{2})\s*[-\u00B7]'
$topicCount = @{}; foreach ($k in $topicDefs.Keys) { $topicCount[$k] = New-Object System.Collections.Generic.List[object] }
$entryTotal = 0
foreach ($of in $outcomeFiles) {
  try {
    foreach ($line in (Read-LinesShared $of)) {
      $m = [regex]::Match($line, $entryRx)
      if (-not $m.Success) { continue }
      [datetime]$dt = [datetime]::MinValue
      $parsed = [datetime]::TryParse($m.Groups[1].Value, [ref]$dt)
      if (-not $parsed -or $dt -lt $cut) { continue }
      $entryTotal++
      foreach ($tk in $topicDefs.Keys) {
        if ($line -match $topicDefs[$tk]) {
          $topicCount[$tk].Add([pscustomobject]@{ Date = $m.Groups[1].Value; File = (Split-Path $of -Leaf) })
        }
      }
    }
  } catch { }
}
Write-Output '================ OUTCOME LAYER: problems actually made (result) ================'
Write-Output ("Correction/mistake entries in window: {0} across {1} file(s)" -f $entryTotal, $outcomeFiles.Count)
Write-Output 'Per-topic keyword hits (one entry can hit >1 topic; >=2 = RECURRING => the governing rule is NOT taking effect, fix the RULE not the symptom):'
$anyTopic = $false
foreach ($tk in $topicDefs.Keys) {
  $c = $topicCount[$tk].Count
  if ($c -eq 0) { continue }
  $anyTopic = $true
  $flag = $(if ($c -ge 2) { '  <== RECURRING' } else { '' })
  $filesList = ($topicCount[$tk] | ForEach-Object { $_.File } | Sort-Object -Unique) -join ', '
  Write-Output ("  {0,-18} {1,3} entry(ies){2}  [{3}]" -f $tk, $c, $flag, $filesList)
}
if (-not $anyTopic) { Write-Output '  (none in window)' }
Write-Output '  Tip: fix recidivism by tightening the rule/guard for that topic - NOT by re-logging the same mistake.'
Write-Output '========================================================================'
Write-Output ''
Write-Output 'Note: "read/used" = the file path appears in a real function_call argument.'
Write-Output '      A plain-text mention in a reply does NOT count. Rule files with low % are the ones not being used.'
Write-Output '      build= only sessions with guard / three-way / file-write / exec_command in window (advisory denominator).'
Write-Output '===================================================================='

if ($Csv) {
  $rows | Export-Csv -LiteralPath $Csv -NoTypeInformation -Encoding UTF8
  Write-Output ("CSV written: {0}" -f $Csv)
}
