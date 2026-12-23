# 工具专属细则索引

本目录是 `{{KB_ROOT}}\my-harness\AGENTS.md` 的按需细则，不是全局 Codex 入口。Codex 自身的全局入口是 `{{USER_HOME}}\.codex\AGENTS.md`，该文件只映射到共享入口，不承载规则。

按需读取对应细则：

- `workbuddy.md`：WorkBuddy 派单、工单格式、短任务拆分、恢复派单。
- `deepseek-review.md`：DeepSeek 审查环、探活、熔断、报告模板。
- `GLM.md`：GLM 流程合规审计、证据包、输出协议、本地离线兜底。
- `anti-stuck.md`：长任务防卡、等待上限、残留进程处理。
- `channels.md`：Codex / WorkBuddy / DeepSeek / Magpie 通道配置与排障。
- `三方角色协作.md`：不依赖特定工具的“编排 / 执行 / 只读审查”三角色方法、创建口令和交接流程；`角色模板/` 下有三份可粘贴提示词。
- `market-research.md`：“市面上”触发 GitHub 调研时的检索顺序、结果格式、动手边界。
- `ponytail-review.md`：代码改动/重构/依赖选择/审查时判断是否加载 `ponytail-auto`，以及三态审查报告格式；只读，不给正式闭环放行。
- `multi-ai-dispatch.md`：多 AI 互调与会诊的 4 步、盲答、安全锁。
- `model-cost-strategy.md`：模型分工、顾问/编排者模式、控费取舍。
- `ai-artifacts.md`：临时产物落点（`_ai_sidecar`）、命名禁忌、写入前 guard 调用。
- `ai-artifact-guard.ps1`：写临时产物前的机械判定；`ALLOW` 才写，`BLOCK` 一律禁止，源码与交付物转施工协作门禁判断。
- `ai-artifact-audit.ps1`：收工前审项目根临时产物残留；非 `CLEAN` 不得写收工完成。
- `stop-hook-check.ps1`：Stop 钩子调用的结构校验入口，本回合动过 `my-harness` 时自动跑一次。
- `harness-structure-check.ps1`：机械校验 `项目/*.md` 是否都带 `坑与复发记录` 和 `记忆/corrections.md` 读入口；另可用 `-InboxFile` / `-InboxDate` 校验收件箱“错题落位”是否真落地。收工前跑，非 `CLEAN` 不得收工。
- `memory-content-guard.ps1`：写 `记忆/` 前的内容级只读体检；拦状态词、缺核对日期、超长条目和「更新小节」，`ALLOW` 不代表施工许可。
- `doc-freshness-map.json`：`my-harness` 自己的代码/配置 ↔ 文档章节映射；改动映射里的脚本后，先给对应文档章节加 FLAG，等巡检统一收口。

例外中的 `harness-structure-check.ps1` 只读文件、不写文件；它不替代 guard、audit 和 closure-check。
项目专属规则放项目 `AGENTS.md` 或项目 `.agents/`，不写进全局总入口。
