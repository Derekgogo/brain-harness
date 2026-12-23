[CmdletBinding()]
param(
  [string]$HarnessDir = $(if ($env:MY_HARNESS) { $env:MY_HARNESS } else { '{{KB_ROOT}}\my-harness' }),
  [string[]]$ChangedProjectPage = @(),
  [string]$MistakeDate = (Get-Date).ToString('yyyy-MM-dd'),
  [string]$InboxFile = '',
  [string]$InboxDate = '',
  # 台账卡片「停在哪 / 下一步」重复检测；默认开启，-SkipLedger 只用于诊断（2026-12-11）
  [switch]$SkipLedger,
  # 输出机器可读结果，供 stop-hook 提醒/计数用（2026-12-11）
  [switch]$Json
)

$ErrorActionPreference = 'Stop'

try {
  $harness = [IO.Path]::GetFullPath($HarnessDir).TrimEnd('\', '/')
  $projectDir = Join-Path $harness '项目'
  Write-Output "[harness-structure-check] harness=$harness"

  $fail = 0
  $pages = Get-ChildItem -LiteralPath $projectDir -Filter '*.md' -File |
    Where-Object { $_.Name -ne '模板.md' }

  if ($pages.Count -eq 0) {
    Write-Output '[harness-structure-check] FAIL reason=NO_PROJECT_PAGES'
    exit 1
  }

  # 必填节以 项目/模板.md 为准，避免"脚本一套、模板一套"再次失同步（2026-12-11）
  # 教程 / 自检节只属于模板，档案页不要求；其余二级节都是档案必填节。
  $template = Join-Path $projectDir '模板.md'
  $templateOnlySections = @('## 如何新建项目档案（教程 · 复制到新页面后删除本节）', '## 写后自检（更新项目档案时逐条勾）')
  $requiredSections = @()
  if (Test-Path -LiteralPath $template) {
    $templateSections = @([regex]::Matches([IO.File]::ReadAllText($template), '(?m)^##\s+.+$') |
      ForEach-Object { $_.Value.TrimEnd() } |
      Where-Object { $templateOnlySections -notcontains $_ })
    $requiredSections = $templateSections
  }
  if ($requiredSections.Count -eq 0) {
    $fail++
    Write-Output '[harness-structure-check] TEMPLATE_FAIL reason=NO_REQUIRED_SECTIONS'
  }

  foreach ($page in $pages) {
    $text = [IO.File]::ReadAllText($page.FullName)
    $missing = @()
    foreach ($section in $requiredSections) {
      if ($text.IndexOf($section, [StringComparison]::Ordinal) -lt 0) { $missing += $section }
    }
    if ($text -notmatch '记忆/corrections\.md') { $missing += '读入口:记忆/corrections.md' }
    if ($text -notmatch '(?m)^> 项目 ID：P\d{3}') { $missing += '项目ID' }
    # 坑节必须至少一条 "日期 · ..."；空节不算通过（2026-12-11）
    $mistakeMatch = [regex]::Match($text, '(?ms)^## 坑与复发记录\s*$(.*?)(?=^## |\z)')
    if ($mistakeMatch.Success) {
      $mistakeBody = $mistakeMatch.Groups[1].Value
      $hasDated = $mistakeBody -match '(?m)^- \d{4}-\d{2}-\d{2} · '
      $hasExplicitNone = $mistakeBody -match '(?m)^- 无（本项目尚未发生可复用错题）\s*$'
      if (-not $hasDated -and -not $hasExplicitNone) { $missing += '坑记录:无日期条目' }
    }
    # 开工口令必须真写了命中/不命中判定和绝对路径，光有标题不算（2026-12-11）
    if ($text -match '(?m)^## 开工口令（新会话开头照抄）\s*$') {
      $gateBody = [regex]::Match($text, '(?ms)^## 开工口令（新会话开头照抄）\s*$(.*?)(?=^## |\z)').Groups[1].Value
      if ($gateBody -notmatch '(?m)^- 本项目的判定：\s*\*{0,2}(命中|不命中)\*{0,2}') { $missing += '开工口令:缺判定' }
      if ($gateBody -notmatch '[A-Za-z]:\\') { $missing += '开工口令:缺绝对路径' }
    } else {
      $missing += '开工口令:缺节'
    }

    if ($missing.Count -gt 0) {
      $fail++
      Write-Output ('[harness-structure-check] PAGE_FAIL file={0} missing={1}' -f $page.Name, ($missing -join ' | '))
    } else {
      Write-Output ('[harness-structure-check] PAGE_OK file={0}' -f $page.Name)
    }
  }

  if (-not (Test-Path -LiteralPath $template)) {
    $fail++
    Write-Output '[harness-structure-check] TEMPLATE_FAIL reason=MISSING'
  } elseif (-not ([IO.File]::ReadAllText($template) -match '(?m)^## 坑与复发记录\s*$')) {
    $fail++
    Write-Output '[harness-structure-check] TEMPLATE_FAIL reason=NO_MISTAKE_SECTION'
  } else {
    Write-Output '[harness-structure-check] TEMPLATE_OK'
  }

  # 四条红线关键词：常驻层与详细层两边都在才算对齐（2026-12-11）
  $redlineKeys = @('不提交、不推送、不建分支', '没有证据不写 PASS', '拿不准就停下问', '删除、覆盖、移动')

  $agents = Join-Path $harness 'AGENTS.md'
  if (-not (Test-Path -LiteralPath $agents)) {
    $fail++
    Write-Output '[harness-structure-check] AGENTS_FAIL reason=MISSING'
  } elseif (-not ([IO.File]::ReadAllText($agents) -match '坑与复发记录')) {
    $fail++
    Write-Output '[harness-structure-check] AGENTS_FAIL reason=NO_MISTAKE_RULE'
  } elseif (-not ([IO.File]::ReadAllText($agents) -match 'codex\\AGENTS\.md')) {
    $fail++
    Write-Output '[harness-structure-check] AGENTS_FAIL reason=NO_REDLINE_LAYER_REF'
  } elseif (@($redlineKeys | Where-Object { [IO.File]::ReadAllText($agents).IndexOf($_, [StringComparison]::Ordinal) -lt 0 }).Count -gt 0) {
    # 详细层不许比常驻层写得更松：四条红线关键词必须两边都在（2026-12-11）
    $missingInShared = @($redlineKeys | Where-Object { [IO.File]::ReadAllText($agents).IndexOf($_, [StringComparison]::Ordinal) -lt 0 })
    $fail++
    Write-Output ('[harness-structure-check] AGENTS_FAIL reason=REDLINE_KEY_MISSING_IN_SHARED keys={0}' -f ($missingInShared -join ' | '))
  } else {
    Write-Output '[harness-structure-check] AGENTS_OK'
  }

  # 常驻红线层与详细层必须同时存在（2026-12-11）
  # 2026-12-19 修：真身迁移到 {{KB_ROOT}}\my-harness 后，上一级推导失效；
  # 红线层固定由 Codex 注入自 {{USER_HOME}}\.codex\AGENTS.md，优先用 MY_HARNESS 同级的 .codex，回退到该固定路径（2026-12-19）
  $redline = Join-Path (Split-Path -Path $harness -Parent) '.codex\AGENTS.md'
  if (-not (Test-Path -LiteralPath $redline)) {
    $userCodex = Join-Path $env:USERPROFILE '.codex\AGENTS.md'
    if (Test-Path -LiteralPath $userCodex) { $redline = $userCodex }
  }
  if (-not (Test-Path -LiteralPath $redline)) {
    $fail++
    Write-Output ('[harness-structure-check] REDLINE_FAIL reason=NOT_FOUND path={0}' -f $redline)
  } else {
    $redlineText = [IO.File]::ReadAllText($redline)
    $redlineMissing = @($redlineKeys | Where-Object { $redlineText.IndexOf($_, [StringComparison]::Ordinal) -lt 0 })
    if ($redlineMissing.Count -gt 0) {
      $fail++
      Write-Output ('[harness-structure-check] REDLINE_FAIL missing={0}' -f ($redlineMissing -join ' | '))
    } elseif ([Text.Encoding]::UTF8.GetByteCount($redlineText) -gt 3500) {
      $fail++
      Write-Output ('[harness-structure-check] REDLINE_FAIL reason=TOO_LONG bytes={0} limit=3500' -f [Text.Encoding]::UTF8.GetByteCount($redlineText))
    } else {
      Write-Output ('[harness-structure-check] REDLINE_OK bytes={0}' -f [Text.Encoding]::UTF8.GetByteCount($redlineText))
    }
  }

  # 台账项目卡：停在哪 / 下一步 必须恰好各 1 条（2026-12-11）
  # 规则写在 台账.md「更新规则」，但只靠文字约束不住：P002/P006 都出现过并列多条，
  # 流水没丢（收件箱有记录），只是没人删旧的。这里做机械判据。
  # 模板/示例卡不算：P00N、P9xx 是文档里的占位与示例。
  $ledgerFailCards = @()
  if (-not $SkipLedger) {
    $ledger = Join-Path $harness '台账.md'
    if (-not (Test-Path -LiteralPath $ledger)) {
      $fail++
      Write-Output '[harness-structure-check] LEDGER_FAIL reason=NOT_FOUND'
    } else {
      $ledgerText = [IO.File]::ReadAllText($ledger)
      $cards = @([regex]::Matches($ledgerText, '(?ms)^###\s+P\d{3}\b[^\r\n]*(?:\r?\n).*?(?=^###\s|\z)'))
      if ($cards.Count -eq 0) {
        $fail++
        Write-Output '[harness-structure-check] LEDGER_FAIL reason=NO_CARDS'
      } else {
        foreach ($card in $cards) {
          $title = (($card.Value -split "\r?\n")[0]).Trim()
          $id = [regex]::Match($title, 'P\d{3}').Value
          if ($id -match '^P9\d{2}$') { continue }
          $dupFail = @()
          foreach ($field in @('停在哪', '下一步')) {
            $n = ([regex]::Matches($card.Value, '(?m)^- ' + $field)).Count
            if ($n -ne 1) {
              $dupFail += ('{0}={1}' -f $field, $n)
              $ledgerFailCards += $id
            }
          }
          if ($dupFail.Count -gt 0) {
            $fail++
            Write-Output ('[harness-structure-check] LEDGER_FAIL reason=CARD_FIELD_DUP id={0} {1}' -f $id, ($dupFail -join ' '))
          }
        }
        Write-Output ('[harness-structure-check] LEDGER_OK cards={0}' -f $cards.Count)
      }
    }
  }

  # 收件箱“错题落位”是否真落地（2026-12-11）：填了位置就必须有本日期的一行
  if (-not [string]::IsNullOrWhiteSpace($InboxFile)) {
    $inboxDate = if ([string]::IsNullOrWhiteSpace($InboxDate)) { (Get-Date).ToString('yyyy-MM-dd') } else { $InboxDate }
    $inboxPath = if ([IO.Path]::IsPathRooted($InboxFile)) { $InboxFile } else { Join-Path $harness $InboxFile }
    if (-not (Test-Path -LiteralPath $inboxPath)) {
      $fail++
      Write-Output ('[harness-structure-check] INBOX_FAIL reason=NOT_FOUND file={0}' -f $inboxPath)
    } else {
      $inboxText = [IO.File]::ReadAllText($inboxPath)
      $blocks = @([regex]::Matches($inboxText, '(?ms)^##\s+' + [regex]::Escape($inboxDate) + '[^\r\n]*(?:\r?\n)(.*?)(?=^## |\z)'))
      if ($blocks.Count -eq 0) {
        $fail++
        Write-Output ('[harness-structure-check] INBOX_FAIL reason=NO_DATE_BLOCK date={0}' -f $inboxDate)
      } else {
        $legacy = 0
        $correctionsFiles = @(Get-ChildItem -LiteralPath (Join-Path $harness '记忆') -Filter 'corrections*.md' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        # 只查本次最新一条（最后一块）：存量条目字段不全，不追溯判违规（2026-12-11）
        $latestBlock = $blocks[$blocks.Count - 1]
        $latestTitle = (($latestBlock.Value -split "\r?\n")[0]) -replace '^##\s+', ''
        $body = $latestBlock.Groups[1].Value
        $m = [regex]::Match($body, '(?m)^- 错题落位：\s*(.+?)\s*$')
        if (-not $m.Success) {
          $fail++
          Write-Output ('[harness-structure-check] INBOX_FAIL reason=LATEST_BLOCK_NO_MISTAKE_FIELD title={0}' -f $latestTitle)
        } else {
          $target = $m.Groups[1].Value.Trim()
          if ($target -match '^(无|不适用|不用)') {
            Write-Output ('[harness-structure-check] INBOX_OK target=无 title={0}' -f $latestTitle)
          } else {
            $dated = '(?m)^-?\s*' + [regex]::Escape($inboxDate) + '\b'
            if ($target -match 'corrections') {
              if ($correctionsFiles.Count -eq 0) {
                $fail++
                Write-Output '[harness-structure-check] INBOX_FAIL reason=CORRECTIONS_MISSING'
              } elseif (-not (@($correctionsFiles | Where-Object { [IO.File]::ReadAllText($_) -match $dated }).Count)) {
                $fail++
                Write-Output ('[harness-structure-check] INBOX_FAIL reason=CORRECTIONS_NO_DATE date={0}' -f $inboxDate)
              } else {
                Write-Output ('[harness-structure-check] INBOX_OK target=记忆/corrections*.md date={0}' -f $inboxDate)
              }
            } elseif ($target -match '项目') {
              # 项目归属：显式 -ChangedProjectPage > 标题关键词匹配项目页的过滤关键词（2026-12-11）
              $pageHit = $false
              $candidates = if ($ChangedProjectPage.Count -gt 0) {
                @($ChangedProjectPage)
              } else {
                $matched = @()
                foreach ($pg in $pages) {
                  $txt = [IO.File]::ReadAllText($pg.FullName)
                  $kw = [regex]::Match($txt, '(?ms)^## 收件箱过滤关键词\s*$(.*?)(?=^## |\z)')
                  if ($kw.Success) {
                    $hit = $false
                    foreach ($k in [regex]::Matches($kw.Groups[1].Value, '`([^`]+)`')) {
                      if ($latestTitle.Contains($k.Groups[1].Value)) { $hit = $true; break }
                    }
                    if ($hit) { $matched += $pg.FullName }
                  }
                }
                $matched
              }
              foreach ($changed in $candidates) {
                $pagePath = if ([IO.Path]::IsPathRooted($changed)) { $changed } else { Join-Path $projectDir $changed }
                if ((Test-Path -LiteralPath $pagePath) -and ([IO.File]::ReadAllText($pagePath) -match ('(?m)^- ' + [regex]::Escape($inboxDate) + ' · '))) {
                  $pageHit = $true
                  Write-Output ('[harness-structure-check] INBOX_OK target={0} file={1}' -f $target, (Split-Path -Path $pagePath -Leaf))
                  break
                }
              }
              if (-not $pageHit) {
                $fail++
                Write-Output ('[harness-structure-check] INBOX_FAIL reason=PROJECT_PAGE_NO_DATE date={0} title={1}' -f $inboxDate, $latestTitle)
              }
            } else {
              $fail++
              Write-Output ('[harness-structure-check] INBOX_FAIL reason=UNKNOWN_MISTAKE_TARGET value={0}' -f $target)
            }
          }
        }
      }
    }
  }

  # 项目页变更归属校验：必须先于任何 result=CLEAN 输出，且失败要计入 fail（2026-12-11 修）
  # 旧版把这段放在 result=CLEAN 之后，导致“先喊 CLEAN、再报 FAIL”；-Json 分支更是直接跳过。
  $changedOk = @()
  $changedFail = @()
  foreach ($changed in $ChangedProjectPage) {
    $pagePath = if ([IO.Path]::IsPathRooted($changed)) { $changed } else { Join-Path $projectDir $changed }
    if (-not (Test-Path -LiteralPath $pagePath)) {
      $changedFail += ('CHANGED_FAIL file={0} reason=NOT_FOUND' -f $changed)
      continue
    }
    $datePattern = '(?m)^- ' + [regex]::Escape($MistakeDate) + ' · '
    if (-not ([IO.File]::ReadAllText($pagePath) -match $datePattern)) {
      $changedFail += ('CHANGED_FAIL file={0} reason=NO_DATED_MISTAKE' -f $changed)
      continue
    }
    $changedOk += $changed
  }
  if ($changedFail.Count -gt 0) { $fail += $changedFail.Count }

  # 知识库卫生提醒（2026-12-20）：只提醒，不改变 CLEAN/FAIL，避免旧内容格式把收工硬门禁卡死。
  $hygieneWarnings = @()
  $oldCAutomation = Join-Path (Split-Path $env:USERPROFILE) '.codex\automations'
  if (Test-Path -LiteralPath $oldCAutomation) {
    $staleAuto = Get-ChildItem -LiteralPath $oldCAutomation -Recurse -Filter 'automation.toml' -File -ErrorAction SilentlyContinue |
      Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match ('C:\\Users\\' + [regex]::Escape($env:USERNAME) + '\\my-harness') }
    if ($staleAuto) { $hygieneWarnings += 'AUTOMATION_OLD_C_PATH=' + $staleAuto.Count }
  }
  $memoryFiles = @('记忆\decisions.md','记忆\outcomes.md')
  foreach ($rel in $memoryFiles) {
    $memPath = Join-Path $harness $rel
    if (-not (Test-Path -LiteralPath $memPath)) { continue }
    $memText = [IO.File]::ReadAllText($memPath)
    if ($memText -notmatch '核对日期') { $hygieneWarnings += 'NO_CHECK_DATE=' + $rel }
    if ($memText -notmatch '来源') { $hygieneWarnings += 'NO_SOURCE=' + $rel }
  }
  $correctionPath = Join-Path $harness '记忆\corrections.md'
  if (Test-Path -LiteralPath $correctionPath) {
    $correctionBytes = (Get-Item -LiteralPath $correctionPath).Length
    if ($correctionBytes -gt 100KB) { $hygieneWarnings += 'CORRECTIONS_LARGE=' + $correctionBytes }
  }
  $ledgerPath = Join-Path $harness '台账.md'
  if (Test-Path -LiteralPath $ledgerPath) {
    $ledgerBytes = (Get-Item -LiteralPath $ledgerPath).Length
    if ($ledgerBytes -gt 60KB) { $hygieneWarnings += 'LEDGER_LARGE=' + $ledgerBytes }
    $ledgerText = [IO.File]::ReadAllText($ledgerPath)
    $longLine = ($ledgerText -split "`r?`n" | Where-Object { $_.Length -gt 4000 } | Measure-Object).Count
    if ($longLine -gt 0) { $hygieneWarnings += 'LEDGER_LONG_LINES=' + $longLine }
  }
  # 周收件箱体积（2026-12-21）：原只查 corrections/台账，周文件无上限会涨到搜不动
  $inboxBytes = 0
  if (-not [string]::IsNullOrWhiteSpace($InboxFile)) {
    $ibPath = if ([IO.Path]::IsPathRooted($InboxFile)) { $InboxFile } else { Join-Path $harness $InboxFile }
    if (Test-Path -LiteralPath $ibPath) {
      $inboxBytes = (Get-Item -LiteralPath $ibPath).Length
      if ($inboxBytes -gt 300KB) { $hygieneWarnings += 'INBOX_LARGE=' + $inboxBytes }
    }
  }
  # 项目页错题"能否用脚本拦住"（AGENTS.md「同一错误不许犯第二次」）：只提醒缺判断的最新条目比例
  if (Test-Path -LiteralPath $projectDir) {
    $noBlocker = @()
    foreach ($pg in (Get-ChildItem -LiteralPath $projectDir -Filter '*.md' -File)) {
      $pgText = [IO.File]::ReadAllText($pg.FullName)
      $mm = [regex]::Match($pgText, '(?ms)^## 坑与复发记录\s*$(.*?)(?=^## |\z)')
      if (-not $mm.Success) { continue }
      $entries = @([regex]::Matches($mm.Groups[1].Value, '(?m)^- \d{4}-\d{2}-\d{2} .*$') |
                   ForEach-Object { $_.Value } |
                   Where-Object { $_ -notmatch '脚本|检查|拦截|门禁|FAIL|无法自动化' })
      if ($entries.Count -gt 0) { $noBlocker += ('{0}={1}' -f $pg.BaseName, $entries.Count) }
    }
    if ($noBlocker.Count -gt 0) { $hygieneWarnings += ('MISTAKE_NO_SCRIPT_CHECK: ' + ($noBlocker -join ', ')) }
  }
  foreach ($warning in $hygieneWarnings) {
    Write-Output ('[harness-structure-check] HYGIENE_WARN ' + $warning)
  }
  if ($Json) {
    # 只给机器读：Stop 钩子据此区分“台账重复（可跨轮修）”与“其余硬失败”
    $summary = [pscustomobject]@{
      result     = if ($fail -gt 0) { 'FAIL' } else { 'CLEAN' }
      fail       = $fail
      pages      = $pages.Count
      ledgerFail = @($ledgerFailCards | Select-Object -Unique)
    }
    foreach ($line in $changedFail) {
      Write-Output ('[harness-structure-check] ' + $line)
    }
    # JSON 必须是最后一行以 { 开头的输出：Stop 钩子按此约定解析
    Write-Output ($summary | ConvertTo-Json -Compress)
    if ($fail -gt 0) { exit 1 } else { exit 0 }
  }

  if ($fail -gt 0) {
    foreach ($line in $changedFail) {
      Write-Output ('[harness-structure-check] ' + $line)
    }
    Write-Output ("[harness-structure-check] result=FAIL count={0}" -f $fail)
    exit 1
  }
  foreach ($changed in $changedOk) {
    Write-Output ('[harness-structure-check] CHANGED_OK file={0}' -f $changed)
  }
  Write-Output ("[harness-structure-check] result=CLEAN pages={0}" -f $pages.Count)

  exit 0
} catch {
  Write-Output '[harness-structure-check] result=ERROR'
  Write-Output ('[harness-structure-check] reason=' + $_.Exception.Message)
  exit 1
}
