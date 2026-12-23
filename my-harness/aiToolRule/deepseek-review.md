# DeepSeek 审查细则

DeepSeek 是独立第三方（非 WorkBuddy 副角色），只读审查 + 写报告，不改生产代码。

## 硬门禁

1. 审查前必须探活并保留原始返回；无记录不得派正式审查。
2. DeepSeek 主审和探活默认走 Magpie HTTP；主审超时用 `three-way-collab.ps1 -DeepseekReviewTimeoutMs`（默认 300000 毫秒 / 5 分钟），探活仍用 `-DeepseekTimeoutMs`（默认 90000 毫秒）；原生 DSH 只做诊断，输出标记 `[channel=native-dsh-diagnostic]`，不得当作验收 PASS。
3. 主审 400 / 502 / 超时即熔断，停止本轮正式审查；按“熔断恢复三步”处理，不得绕过冷却或反复重试。
4. WorkBuddy 只做微审降级；报告固定写“WorkBuddy 降级微审”，不得写“DeepSeek 审查通过”；`Max turns exceeded` 即熔断，禁止续跑或加大 `--max-turns`。
4. `127.0.0.1:3425` 监听只证明网关活着，不证明模型可用。
5. 没有真实第三方输出时，不得写“审查通过”，只能写“本地通过，第三方通道失败/不可用”。
6. 禁止伪造 PASS。

状态只有三态：`CLOSED` 正常、`OPEN` 熔断、`HALF_OPEN` 半开；`BUSY` 只表示通道锁占用，不算审查 FAIL。

**编码硬约束（2026-12-12）**：探活只发 ASCII `OK`，探活通过不代表中文审查能过。`dsh-deepseek.ps1` 在
Windows PowerShell 5.1 下用字符串 `-Body` 发请求会把中文按单字节写坏，Magpie 回 `400 Bad Request`，
表现为“探活一直 OK、正式审查天天 400”。脚本必须两个方向显式 UTF-8：请求
`[Text.Encoding]::UTF8.GetBytes($json)` + `ContentType 'application/json; charset=utf-8'`；响应用
`Invoke-WebRequest` 取 `RawContentStream` 后 `UTF8.GetString` 再 `ConvertFrom-Json`。排 400 先做
「同端点、中文、最小」对照，再谈账号/超时；不得靠换模型或重写提示词绕。

## 探活

DeepSeek：

```powershell
& '{{KB_ROOT}}\my-harness\aiToolRule\tools\dsh-deepseek.ps1' -Probe -PermissionMode read-only -TimeoutMs 60000
```

原生 DSH 诊断（仅排障，不用于验收）：

```powershell
& '{{KB_ROOT}}\my-harness\aiToolRule\tools\dsh-deepseek.ps1' -DiagnosticNativeDsh -Task '只回复 OK' -PermissionMode read-only -TimeoutMs 15000
```

WorkBuddy：

```powershell
$env:MAGPIE_GATEWAY_KEY='local'
node "$env:WB_CLI_PATH" -p -y --output-format json --model 'custom-local:group/never-stuck' --max-turns 4 '只回复 OK'
```

该环境变量只对当前 PowerShell 进程有效，不写入 `.env`、源码或永久系统环境变量。若探活无输出，先停止并查残留进程；这个带环境变量的重试只允许一次，不算续跑施工；再次无输出就熔断。

## 熔断恢复三步

DeepSeek 主审出现 `400` / `502` / 超时 / `CIRCUIT_OPEN` 后，按以下顺序恢复；每一步失败都留原始返回，不得把通道故障写成审查结论：

1. **冷却探活**：等熔断冷却结束后，连续 2 次最小 `OK` 探活。两次都返回 `[status=OK] [probe=OK]` 才进入下一步。
2. **原模型重试**：探活恢复后，用原模型重试正式审查一次，`DeepseekMaxTokens <= 1024`。仍失败再次熔断。
3. **备用模型重试**：冷却探活恢复后，换一次备用模型 `workbuddy/deepseek-v4-pro` 重试正式审查一次，`DeepseekMaxTokens <= 1024`。仍失败再次熔断。

备用模型也失败后，只能降级为 WorkBuddy 微审。报告必须写明：

```text
WorkBuddy 降级微审；不是 DeepSeek PASS
```

降级微审只能作为低风险小改动的辅助审查证据，不得替代正式闭环；`closure-evidence-check.ps1` 不得按 DeepSeek PASS 判定“可收工”，只能记“本地通过，正式闭环未完成”。禁止用换模型、改状态目录或重写提示词绕过熔断。

## 任务粒度

- DeepSeek 每次只问一个问题、一个文件、最多 3 行答案。
- FAIL 必须附具体错误内容（问题点+位置/性质，一行即可）；说不出具体错误的 FAIL 不采信，记通道异常留痕后按当前证据继续，不得据此重派或反复追问（2026-12-12 监控面板复审 4 轮教训）。
- 禁止让 DeepSeek 读一堆文件、跑构建、写完整报告。
- Magpie HTTP / DeepSeek 会话没有本地文件读取工具。禁止在 `-Task` 中要求“只读某本地路径”；必须把待审文件的完整 diff、必要上下文（如全局组件注册、字典来源、构建结果）直接写进任务文本，提示词保持中立（让它找问题，不要写“确认没问题”）。
- 探活 OK 仅表示通道可答 `OK`，不代表正式审查成功。单次任务只审一个主题，贴该主题所需的最小完整材料（通常是一个文件的完整 diff + 必要上下文；材料过大时按文件/模块拆分，每轮贴该轮完整片段）；正式审查 502 / 超时即熔断，不重试、不伪造 PASS。
- 分片阈值：单次材料超过 150 行 diff、超过 3 个文件或估算超过 20K 字符时，先用 `{{KB_ROOT}}\my-harness\aiToolRule\tools\deepseek-slice.ps1 -DiffFile <完整diff> -OutDir <目录>` 切片；默认最多 6 片，脚本退出码 2（单片过大）/3（片数超限）时停止并交用户决定，不硬塞。每片是完整 hunk 组（含文件头），不得把 `-U3` hunk 当完整片段；片内被改符号的调用方签名另附。
- 分片必须落 `slices.json`（片号、diff 行号区间、sha256、hunk 头符号提示），片范围须无缝覆盖完整 diff（脚本退出码 4 即失败）。片数 >1 时追加一轮汇总审：只贴各片结论 + 行号 + 用 `rg` 在改动符号名上生成的调用点，核对覆盖与跨片冲突；片数 =1 不跑汇总轮。
- 探活失败最多重试 1 次；正式审查失败即熔断。
- 每次调用必须取得对应通道硬锁；`BUSY` 立即停止，不排队、不重复请求。
- `OPEN` 状态在冷却结束前禁止正式任务；半开只允许最小 `OK` 探针，连续 2 次探针成功才恢复 `CLOSED`。
- WorkBuddy 微审提示词固定为：“只读这个文件，只判断是否存在 <待查符号/路径>，输出 PASS 或 FAIL，不要解释，不要改文件，不要跑构建。”

## 深度审计员（deepseek-v4-pro）

- 角色定位：Pro 是独立于 flash 主审与 WorkBuddy 微审的新一轮深审角色，模型 ID 固定为 `workbuddy/deepseek-v4-pro`，只读审查 + 写报告，不改生产代码。
- 触发条件：仅当高风险改动、flash 判定存疑、用户明确要求深审，三者之一时启用；flash 502 / 超时本身只触发熔断，不构成同轮自动重试理由。每次深审只针对一个主题、一个文件，贴该主题最小完整材料（完整 diff + 必要上下文），提示词保持中立，不做全量重审。
- 熔断边界：Pro 探活或深审出现 502 / 超时 / `Max turns exceeded` / `BUSY` / `CIRCUIT_OPEN` 即熔断，不重试、不续跑、不加大 `--max-turns`、不排队；`OPEN` 在冷却结束前禁止正式深审，半开只允许最小 `OK` 探针，连续 2 次探针成功才恢复 `CLOSED`。熔断后只能降级为 WorkBuddy 降级微审，不得冒充 DeepSeek PASS。
- 调用方式：统一走 `{{KB_ROOT}}\my-harness\aiToolRule\tools\three-way-collab.ps1`，禁止裸调 WorkBuddy CLI 绕过通道锁和冷却状态；调用前必须取得对应通道硬锁，`BUSY` 立即停止；探活命令与原始返回、正式命令与原始返回均须保留。示例：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File '{{KB_ROOT}}\my-harness\aiToolRule\tools\three-way-collab.ps1' -ProjectDir '{{PROJECTS_ROOT}}\your-project' -Mode deepseek -DeepseekModel 'workbuddy/deepseek-v4-pro' -Probe -DeepseekTimeoutMs 60000
  powershell -NoProfile -ExecutionPolicy Bypass -File '{{KB_ROOT}}\my-harness\aiToolRule\tools\three-way-collab.ps1' -ProjectDir '{{PROJECTS_ROOT}}\your-project' -Mode deepseek -DeepseekModel 'workbuddy/deepseek-v4-pro' -DeepseekTask '<单主题中立深审任务文本>'
  ```
  该环境变量只对当前 PowerShell 进程有效，不写入 `.env`、源码或永久系统环境变量。
- 报告字段：报告中新增“深度复核”字段，写明 DeepSeek Pro 深度复核的探活原始返回摘要、正式命令与原始返回摘要、是否可用于验收、熔断说明与深审意见。
- 禁止：不得把 Pro 结果写成“DeepSeek 审查通过”；Pro 结论只作为深审意见，不替代 flash 主审结论，也不冒充第三方 PASS。无真实 Pro 输出时只能写“本地通过，第三方通道失败/不可用”。

## 正式闭环输入约束

- **报告有效性判据（2026-12-16 采纳 DISTILL-2026-010）**：`[status=OK]` 但内容跑题/无 `是否可用于验收` 与 `结论：PASS|FAIL` 的报告不能用于验收；MaxTokens 截断、缺最终结论行的报告按未完成处理；无具体错误依据的 FAIL 不采信（留痕后判材料问题重审）；中文 400 先分清是内容问题还是通道探活/正式请求序列问题，序列问题修复后可继续中文审查。
- **flash/pro 分级（2026-12-20 采纳 DISTILL-2026-021）**：flash 模型同一代码出现结论翻转时不得把 flash PASS 当终审，需 pro 或人工复核关键分歧；报告 RAW 区前缀（如 `--- BEGIN RAW OUTPUT`）与“结论：”“是否可用于验收：”固定句要兼容解析；下游角色 PASS 不得吞掉上游 FAIL（同时间线内按角色分别取最近一条结论）。
- 正式审查必须只围绕当前工单的本次改动。输入材料用“本次完整改动 hunk + 必要上下文 + 范围说明”；禁止把工作区此前已有的未提交 diff 混入本次审查材料或写成“本次成果”。
- 同一文件已有其它未提交改动时，先写范围确认：哪些是本单、哪些是历史工作区状态、本单只审哪一点。没有范围确认，不做正式闭环判定。
- 报告落盘必须用本次施工项目的 `ProjectDir`，让 DeepSeek 报告进入该项目 `.codex-orders`。诊断报告落在其它目录时，只能作诊断材料，不能替代项目报告。
- 输入材料必须能证明版本一致：记录本次改动 hunk 的行号或哈希、构建命令结论、服务是否重启、回归日志路径和摘要。审查通过但代码版本对不上，不算闭环。
- 材料必须脱敏：禁止贴 JWT、Token、Cookie、密码、`.env`、完整日志；只贴必要 diff、命令、退出码、摘要和报告路径。
- `502` / 超时 / `Max turns` / 无输出 / `BUSY` / `CIRCUIT_OPEN` 一律是通道故障或状态限制，不是审查结论；不得重试凑 PASS，不得用 WorkBuddy 降级微审冒充 DeepSeek PASS。
- 只有当正式审查返回干净结果、报告落在本项目 `.codex-orders`、且报告字段包含通道、是否可用于验收、结论摘要时，才算 DeepSeek 环节闭环。

DeepSeek 环节也分四态，不能只看报告文件是否存在：

- `PASS`：正式报告可用、`[status=OK]`、无 502 / 超时 / Max turns / 无输出 / BUSY / CIRCUIT_OPEN，且结论明确可用于验收。
- `FAIL`：正式报告可用但审查结论明确指出问题；流程有结论，但技术不通过。
- `未闭环`：通道故障、报告落错目录、报告无干净最终输出、材料混入历史 diff 或版本一致性不足。
- `停止`：伪造 PASS、降级微审冒充 DeepSeek、报告内容与输入材料明显不匹配。

证据包必须记录：工单路径、`case_id`、本次改动 hunk 行号和 SHA256、范围确认文件路径、DeepSeek 探活摘要、正式报告路径、构建结论、服务 PID/启动时间、回归日志路径、测试数据口径。只有这些信息齐全，DeepSeek 报告才允许进入闭环判定。

正式报告必须包含报告模板字段，尤其 `是否可用于验收：是` 和明确 `结论：PASS / FAIL`。`closure-evidence-check.ps1` 会校验这些字段；原始 `[status=OK]` 日志只有配上报告模板字段才进入闭环。

## 报告模板

报告路径：`<工作区根>\.codex-orders\<时间戳>-deepseek-review-findings.md`

```text
通道：DeepSeek / Magpie HTTP / WorkBuddy 降级微审 / 无
探活命令与原始返回摘要：
正式命令与原始返回摘要：
是否可用于验收：是 / 否
熔断说明：502 / 超时 / Max turns / BUSY / CIRCUIT_OPEN / 无
降级微审说明：无 / WorkBuddy（必须写明“降级微审”，不得冒充 DeepSeek PASS）
深度复核：无 / DeepSeek Pro（模型 ID + 原始返回摘要）
```
