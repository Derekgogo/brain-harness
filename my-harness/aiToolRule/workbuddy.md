# WorkBuddy 派单细则

## 工单

每张工单落到 `<工作区根>\.codex-orders\<时间戳>-<slug>.md`，不写进源码目录。正文固定七段：

1. 目标：一句话说明要做到什么。
2. 背景：相关模块、技术栈、现有行为。
3. 调研小记：`<绝对路径>`；命中调研条件却没写不得派单；写“不适用”须给出反例依据。
4. 可改动范围：明确文件或目录；其余不动。
5. 验收标准：逐条可验证，至少一条是构建或测试；代码改动固定加“先经 DeepSeek 审查并附审查报告路径”，非代码改动写“DeepSeek 审查不适用：未改代码”；代码改动还要加“符合最小完整改动：只改本点，不加未请求的抽象/配置/依赖，必要的调用方、测试和配置补齐”。
6. 禁止事项：不提交 Git、不推送、不直接改 `.env` 与密钥、不安装新依赖（除非工单写明）。
7. 回报格式：改动的文件、原因、执行的验证命令与结论、未完成项。

## 派单提示

提示词只给工单绝对路径和范围声明；不传完整工单、截图或大段背景，不传 skill 名。需要规则或技能时由 Codex 先读并转成工单所需的最小上下文，不让 WorkBuddy 自行加载 skill。

涉及代码风格时，先由 Codex 读 `{{KB_ROOT}}\my-harness\技能\前端代码风格与习惯.md` 或 `{{KB_ROOT}}\my-harness\技能\NestJS后端代码风格与习惯.md`，再把本任务命中的最小条目写进工单“背景 / 验收标准 / 禁止事项”；不让 WorkBuddy 自行打开技能原文，也不把整本技能塞进提示词。

命中规则：目标路径在 `vue3_vite` 或 `uniapp/taskList` 用前端技能；在 `node_nest` 用 NestJS 后端技能；两者的“不套用到其他项目”以技能适用范围为准。GLM 审计和 DeepSeek 审查可把对应技能作为风格依据，但技能不是门禁证据。

一次只改一个文件、一个点；需要多点或多文件时先拆单。必须写清文件路径、改法、验收命令，不让 WorkBuddy 自行大范围搜索。

**根因修复的拆法**：一文件一点约束的是“单张工单的改动面”，不是“一个根因只能用一张工单修”。同一根因需要同步改调用方、类型定义或配置时，按同一 `case_id` 拆成多张单文件工单，串行派发；验收时把它们合起来当一个最小完整改动评，不因为拆了单就放宽“不加未请求的抽象/依赖”。拆出的工单之间若存在先后依赖，必须写进“背景”，不让 WorkBuddy 自行猜测顺序。

派单前必须先输出“派单前检查卡”，任一项 FAIL 不得调用 WorkBuddy，先拆单；项目根存在 `.codex-orders` 即强命中三方流程，Codex 不得直接用 `apply_patch` 改生产代码：

```text
派单前检查：
- 一文件一点：PASS / FAIL
- 可改路径唯一：PASS / FAIL
- 提示词仅路径+范围：PASS / FAIL
- 本地验收命令明确：PASS / FAIL
结论：允许派单 / 不允许派单
```

施工前另须先输出“协作门禁卡（外部三方模式）”，历史摘要/台账/聊天推断不能替代门禁判断；用户说“门禁卡”时立即停止施工并补卡。未出卡直接改生产代码属于流程违规，默认撤销改动、重新拆单，不能以 build PASS 补救。

探活 OK 只证明通道可用，不证明复合单可执行；`Max turns exceeded` 后原单禁止续跑或重派，只能拆成更小工单重派。

施工和验收分离：WorkBuddy 只改代码，Codex 本地跑构建、测试、范围检查。

## 例外范围

外部三方门禁的例外仅限以下四类文件，可由 Codex 直接修改、不派 WorkBuddy，但必须在最终报告说明例外原因：

1. 工单文档（`.codex-orders/*.md`）
2. 审查报告
3. 派单脚本（`three-way-collab.ps1` 等通道脚本）
4. 规则文件（`AGENTS.md`、`aiToolRule/*.md`、`技能/*.md` 等）

生产代码不在例外内，仍必须按外部三方门禁由 WorkBuddy 一文件一点施工。例外修改后仍需走本地验收，涉及闭环的仍需 DeepSeek 审查与 GLM 审计。

## 调用约束

- **结果判定（2026-12-16 采纳 DISTILL-2026-009）**：队列字段（`FAILED_SPLIT_REQUIRED` / `DONE` / `PASS`）多次与实际相反，判定施工成功一律以三证为准——stdout 出现 `DONE + verified file change`（或 `PASS workbuddy dispatch completed`）、目标文件真实 diff 存在、文件 mtime 已更新；三者缺一时按失败/待核实处理，不把队列字段当唯一事实。
- CLI：需自行安装；用 `-WbCliPath` 或 `WB_CLI_PATH` 指向自己的 `codebuddy-lite-wb.mjs`，未安装时通道不能使用
- 统一入口：`{{KB_ROOT}}\my-harness\aiToolRule\tools\three-way-collab.ps1`；禁止裸调 CLI 绕过通道锁和冷却状态。
- 从 2026-12-09 起，正式 WorkBuddy 派单默认必须经 `{{KB_ROOT}}\my-harness\aiToolRule\tools\workbuddy-dispatch-queue.ps1` 入队，由唯一 worker 调用统一入口；`three-way-collab.ps1 -Mode workbuddy/all` 直接调用会被脚本拒绝并退出码 3。只有队列 worker 可传 `-AllowDirectWorkbuddy`，普通会话不得传，也不得用 `ALLOW_DIRECT_WORKBUDDY=1` / `WORKBUDDY_USE_QUEUE=0` 绕过。
- WorkBuddy `BUSY` / 冷却期间，队列会调用 `{{KB_ROOT}}\my-harness\aiToolRule\tools\magpie-cloud-chat.ps1`（默认 `auto/minimax-m3.1-flash`）生成最小实施方案，辅助结果写进队列结果 JSON 的 `cloudAssist` 字段；它不算施工、不算 DeepSeek PASS，恢复后仍按 WorkBuddy 一文件一点施工。
- 队列状态查看用 `{{KB_ROOT}}\my-harness\aiToolRule\tools\workbuddy-queue-status.ps1`。`BUSY` / `CIRCUIT_OPEN` / `HALF_OPEN` 进入 `WAIT_COOLDOWN` 并记录 `waitUntil`；到时前 worker 不再请求通道，不排队重试。`MAX_TURNS_EXCEEDED`、无输出、无成功结果进入 `FAILED_SPLIT_REQUIRED`，必须拆单，不允许续跑。
- 硬门禁已落地在 `three-way-collab.ps1`：正式 `-Mode workbuddy/all` 派单前由脚本自动读工单并输出“派单前检查卡”，逐项检查 `.codex-orders` 路径、七段结构、可改路径唯一、验收命令、禁止事项、DeepSeek 审查要求、`--max-turns <= 30`。任一 FAIL 直接拒绝调用 WorkBuddy，不靠模型自觉遵守。
- 脚本还会把 WorkBuddy stdout/stderr 留到 `channel-state\workbuddy-*.log`；输出为空、没有 `subtype=success`/`is_error=false` 最终消息时分类为 `NO_OUTPUT` / `NO_SUCCESS_RESULT` 并熔断，不再把空输出当成功。
- `-SkipWorkbuddyGate` 仅供探测/诊断；正式派单禁止使用，用了等于绕过硬门禁。
- 施工通道按需指定；当前可用本地路由：`custom-local:group/never-stuck`
- 派单固定尾部：不要加载 skill，不要写 memory，不要解释，不要验收，完成只回 DONE。
- 不使用 `--json-schema`。
- 施工粒度以本细则为准：一次只改一个文件、一个点；旧版“最多 3 个文件”表述不再适用。
- `--max-turns` ≤30 仅兜底；触发上限按防卡规则处理，禁止续跑或加大。
- 出现 `Max turns exceeded` 或无输出立即停，不续跑、不加大 `--max-turns`；先探活，再拆成更小工单重派。
- WorkBuddy 本地路由探活无输出时，先按防卡规则停止并查残留进程；确认 Node 版本和 `3425` 端口正常后，若 `MAGPIE_GATEWAY_KEY` 为空，在同一 PowerShell 命令中临时注入 `$env:MAGPIE_GATEWAY_KEY='local'`，只允许重试一次最小 `OK` 探活。这是修复通道后的新探活，不算续跑施工，不加大 `--max-turns`；再次无输出就熔断。不得写入 `.env`、源码、配置提交或永久系统环境变量。
- 探活统一用 `three-way-collab.ps1 -Mode workbuddy -Probe`；只认 JSON 结果中 `subtype=success`、`is_error=false`、`result=OK`。
- 降级微审必须写“WorkBuddy 降级微审”，不得冒充 DeepSeek PASS；通道状态和锁按 `channels.md`、`anti-stuck.md` 执行。
- `-c` 续跑最多一次；再报 `Authentication required`、无输出、`Max turns exceeded` 立即停。
- 出现 `Authentication required`：按授权规则打开官方页，登录后继续原任务，不另起会话。
