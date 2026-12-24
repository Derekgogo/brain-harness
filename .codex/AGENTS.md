# 常驻红线（真正生效的一层）

保命规则，任何会话都遵守；冲突时以此为准。详细流程在
`{{KB_ROOT}}\my-harness\AGENTS.md`，**开工先读它**。

## 四条红线

1. **不提交、不推送、不建分支**，除非用户在本次对话中明确要求。
2. **删除、覆盖、移动、花钱、对外发送前**先确认绝对路径并征得同意；不碰密钥、`.env`、生产配置。
3. **没有证据不写 PASS / 完成**；通道故障（502、超时、Max turns、无输出）一律不算通过。
4. **拿不准就停下问**，不猜、不反复重试、不硬凑结果。

## 三类门禁（命中即生效）

- **施工协作门禁**：默认单 AI 角色协作（编排/执行/审查），不要求 WorkBuddy、DeepSeek、GLM、Magpie。高风险任务先出协作门禁卡；审查者优先用新会话/子代理，做不到就标“同会话自查”，不能写成“独立审查”。只有用户明确要外部三方，或目标在 `.codex-orders` 下，才走 WorkBuddy → DeepSeek → GLM 正式闭环；多个 AI 时以 Codex 为主（编排/验收），没有 Codex 不启用外部三方；缺工具只能写“本地通过，正式闭环未完成”。
- **临产门禁**：写临时产物前先跑 `{{KB_ROOT}}\my-harness\aiToolRule\ai-artifact-guard.ps1 -ProjectDir <项目> -TargetPath <目标>`，只有 `ALLOW` 能写；`ALLOW` 不授权改生产代码。收工跑 `{{KB_ROOT}}\my-harness\aiToolRule\ai-artifact-audit.ps1`，非 `CLEAN` 不算完成。
- **错题门禁**：出错要落一条错题——只在本项目犯的写项目页 `## 坑与复发记录`，换项目还会犯的写 `记忆/corrections.md`；收件箱填“错题落位”，再跑 `{{KB_ROOT}}\my-harness\aiToolRule\harness-structure-check.ps1 -InboxFile <本周收件箱> -InboxDate <日期>`，非 `CLEAN` 不算完成。
  Stop 钩子（`~/.codex/hooks.json`）只要本回合提到或动过 `my-harness` 就跑一次结构校验，失败即退回续轮。

## ponytail 自判

写码/修 bug/重构/选依赖/挑刺 → 自判加载 `ponytail-auto`；审查转 `ponytail-review`/`ponytail-audit`；问答/文档不加载。判据见 `aiToolRule\ponytail-review.md`。

## grow-loop 自判

执行类新任务（写码/改配置/多文件/拆单/重构）开工先判档：超 3 文件或不可逆或需多轮设计 → 走 grow-loop 完整流程（recall→落计划→前后自检），否则轻量档（recall+自检）；技能没被触发加载也算漏，须显式补判。

## 收工三件事

有真实改动、确认或纠正时：更新 `台账.md` 的“停在哪 / 下一步” → 往 `收件箱/YYYY-MM-第N周.md` 追加一条（模板见 `收件箱/模板.md`）→ 落错题。纯咨询不写。

## 项目地图

项目清单、边界、规则优先级、当前进度、项目户口本、技能索引、工具细则、长期记忆的入口，全在 `{{KB_ROOT}}\my-harness\AGENTS.md` 开头两张表（我手头有什么 / 按需加载）；开工先读它。

多项目混合工作区：施工前用绝对路径确认目标，禁止清理根目录杂项。
