# Ponytail 审计/审查与执行交接细则

先分清三个东西，别混成一个：

- `ponytail`（本体）：写作约束——最小完整改动、不写多余的抽象/选项/依赖。它是“怎么写”的尺子，不是独立流程。
- `ponytail-review`：对已有 diff 的只读质量审查，出报告，不改文件。
- `ponytail-audit`：对全仓/重构前风险的只读体检，出报告，不改文件。

后两者只做只读审查，不执行施工，不给正式三方闭环放行。模型必须自行判断任务是否命中，不要求用户明说 ponytail。

## 先确认默认模式（2026-12-12）

插件的运行时开关是 `%APPDATA%\ponytail\config.json` 的 `defaultMode`（环境变量 `PONYTAIL_DEFAULT_MODE` 优先级更高）。
它是 `off` 时，`ponytail-activate.js` 直接返回：不写 flag、不注入任何规则，模型看不到 ponytail，表现为「必须点名才触发」。
默认必须是 `full`（或 `lite`/`ultra`）；排查「规则没生效」先查这个，再查文档措辞。

## 角色分工

- 执行端：优先 WorkBuddy 按 `.codex-orders` 工单“一文件一点”施工；用户明确授权绕过 WorkBuddy 的非三方项目，才允许用 dsh / MiniMax 执行，且必须保留隔离 worktree、完整 diff、命令与退出码。
- 审查端：`ponytail-review` 审单笔改动，`ponytail-audit` 审全仓/重构前风险；两者只读源码和证据，不改文件、不跑修复命令。
- 流程端：GLM 继续做流程合规审计，closure-check 继续做唯一证据链校验；ponytail 的结论不得写成 GLM 或 DeepSeek PASS。
- 上下文端：`billion-context` 只做上下文压缩、解压、搜索和状态查询；不写报告、不判 PASS、不放行施工。

## 硬规则

1. 执行与审查必须隔离：不同线程、不同上下文，禁止让执行者在同一上下文里自审并自称通过。
2. 审查输入固定：需求、允许改动范围、本次完整 diff、相关调用方、测试/构建输出、禁止改动范围、未验证项。材料必须脱敏，禁止 Token、Key、Cookie、JWT、`.env`、完整日志或生产配置。
3. 审查报告必须包含：审查对象、case_id、判定（`PASS` / `NEEDS FIX` / `BLOCK`）、问题编号、严重级别、`file:line`、具体触发场景、最小修复建议、忽略该项的后果、未检查项。
4. 输出只有三态：`PASS` 表示没有 Must fix 或 Should fix；`NEEDS FIX` 表示有可执行修复项；`BLOCK` 表示安全、数据丢失、越权或证据链断裂。没有证据时只能写未检查，不得脑补。
5. 最多 2 轮 review-fix：第 2 轮后仍有 Must fix 或 Should fix，停止执行循环，拆任务并交用户确认，不继续自动改。
6. 审查型 ponytail（`ponytail-review` / `ponytail-audit`）只读；发现问题回到执行端修改，修改后重新提供完整 diff 和验证输出复审，不得沿用旧报告。
7. `PASS` 只是质量审查结论，不等于技术验收、GLM 流程合规或正式闭环；正式闭环仍按 `GLM.md`、`deepseek-review.md` 和 `closure-evidence-check.ps1` 执行。
8. 命中外部三方门禁时，dsh / MiniMax 只能做分析、补丁文本草案或用户明确授权的执行通道；不得借 ponytail 之名绕过 WorkBuddy、一文件一点、DeepSeek 审查、GLM 审计和 closure-check。

`aiToolRule/*.md`、`AGENTS.md`、`技能/*.md` 属于 `workbuddy.md` 的规则文件例外，可由 Codex 直接维护；`ai-artifact-guard.ps1` 自 2026-12-11 起对规则中枢（`my-harness`）内的 `.md` 返回 `ALLOW / RULE_HUB_DOC`，不再冲突。生产代码仍返回 `BLOCK`，不得把 guard 的 `BLOCK` 改写成 `ALLOW`。

## 调用方式

开工判断：

1. 写代码、改代码、修 bug、重构、选依赖、评估最小改动或过度工程：加载 `ponytail-auto`，按最小完整改动方案执行。
2. 已有完整 diff 且要挑质量、风险、冗余或过度工程：加载 `ponytail-auto` 后转 `ponytail-review`，只做只读审查。
3. 全仓找风险、冗余或重构前体检：加载 `ponytail-auto` 后转 `ponytail-audit`，只读不改。
4. 纯咨询、纯文档、非代码运维、用户明确要求完整架构扩展：不加载。

审查时先让执行端产出证据包，再在独立线程加载 `ponytail-review` 或 `ponytail-audit`，把证据包贴成审查输入。报告写到 `<项目父目录>\_ai_sidecar\<项目名>\<YYYYMMDD 或主题>\`；格式校验脚本尚未落地，按下方固定模板人工核对，不冒充自动校验。

固定报告模板：

```text
审查对象：
case_id：
判定：PASS / NEEDS FIX / BLOCK
What this change does:

1. [Must fix / Should fix / Nice to have] 问题标题
   - 位置：file:line
   - 场景：具体输入或条件导致的具体后果
   - 修复：最小改动建议
   - 忽略后果：不修会怎样

未检查项：
Verdict: PASS / NEEDS FIX / BLOCK
Lean: -N lines possible.
```

## 验证

人工核对固定字段、三态判定、问题编号与 `file:line`、未检查项；不解析代码真伪，也不替代人工阅读源码。核对不通过不得把 ponytail 结论写入正式证据链。
