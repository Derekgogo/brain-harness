# AI 临时产物落点细则

本文件是 `AGENTS.md`「AI 临时产物落点」的执行细则。目标：AI 生成的非交付物不污染项目根目录和源码目录。本规则为强制规则：预写检查不通过，禁止写入。

## 落点公式

```text
<项目父目录>\_ai_sidecar\<项目名>\<YYYYMMDD 或主题>\
```

示例：

- `{{PROJECTS_ROOT}}\your-project` → `{{PROJECTS_ROOT}}\_ai_sidecar\your-project\2026-12-06\<主题>\`
- `{{PROJECTS_ROOT}}\workspace` → `{{PROJECTS_ROOT}}\_ai_sidecar\workspace\2026-12-06\<主题>\`
- `{{KB_ROOT}}\my-harness` → `{{USER_HOME}}\_ai_sidecar\my-harness\2026-12-06\<主题>\`

主题目录用短英文或中文短语，不用完整句子；同一任务多次产物复用同一主题目录。

## 判断顺序

1. 是不是项目正式交付物或验收链材料（源码、配置、测试基线、构建产物、`tests`/`tools` 里可复用脚本）？是 → 按项目原约定放项目内。
2. 是不是项目根 `.codex-orders` 下的工单、审查报告、GLM 审计报告？是 → 留在项目内，三方规则优先。
3. 是不是工具自身约定的运行时状态（通道 state/lock/log）？是 → 按工具原路径，不迁移。
4. 其余 AI 生成的日志、临时脚本、探针输出、截图、预览页、报告草稿、临时下载 → 一律进旁路目录。
5. 判断不了或目录不可写 → 停下来问用户，不先写进项目再说。

## 写入前自检

- 用绝对路径确认目标，并检查它是否落在 `_ai_sidecar\<项目名>\` 前缀下；不在就改路径，别直接写。
- 强制预写检查：写临时产物前，调用 `aiToolRule\ai-artifact-guard.ps1 -ProjectDir <项目绝对路径> -TargetPath <目标绝对路径>`。只有 `result=ALLOW` 才能写；`BLOCK`、`ERROR` 或缺脚本都视为禁止写入，先修路径或问用户。
- guard 只判“是不是临时产物”，结果分四类：
  - `SIDECAR_PATH`：命中旁路目录（两种公式都认）。
  - `RULE_HUB_DOC`：规则中枢里 `aiToolRule/`、`技能/`、`项目/`、`记忆/`、`收件箱/`、`归档/`、`tools/` 下的非临时文件。
  - `PRODUCTION_OR_DELIVERABLE`：项目内干净文件名。它表示“不是临时产物”，**不是**授权改生产代码；改不改由施工协作门禁和用户当次授权决定。
  - `TEMP_ARTIFACT_INSIDE_PROJECT` / `OUTSIDE_SIDECAR`：`BLOCK`。文件名或任一父目录命中临时模式（`_tmp`、`tmp_`、`temp_`、`_preview`、`preview-`、`_probe`、`_verify`、`-diag-`、`-draft-`、`-scratch-`、`.log`、`.tmp`、`.bak`、`.orig`、调试截图）都会被拦。
- 写临时产物时，`BLOCK` 的常见原因是把它放进了 `src/`、`docs/` 或项目根；改到旁路目录重跑 guard 即可。不要把 guard 的 `ALLOW` 写成“已获施工许可”。
- 目录不存在就先创建目标目录，不覆盖已有同名文件；同名用时间戳或序号区分。
- 旁路材料同样脱敏：不写 Token、Key、Cookie、JWT、`.env` 内容或完整敏感日志。
- 最终回复列出实际写入的旁路路径，方便用户核对。

## 边界

- **构建输出也是产物**：正式构建脚本如果默认把验证副本写到项目根（例如 `dist_new` / `build_new`），先通过环境变量或参数改到 sidecar；前端项目验证构建可用 `npx vite build --outDir dist-verify --emptyOutDir`。这类“正式构建的验证副本”按临时产物落 sidecar，不散落项目根。
- **只读测量产物也放 sidecar（2026-12-20 采纳 DISTILL-2026-024）**：性能/几何/兼容审计的测量脚本、探针、截图一律进 `<项目父目录>\_ai_sidecar\<项目>\<日期>\`，不落项目根；根目录残留探针会让 `ai-artifact-audit` 误报。
- 本规则不授权移动、删除既有文件；清理旧产物要用户明确同意。
- 旁路目录只是暂存，不等于交付；要交付必须先转成项目正式文件并走对应门禁。
- 施工协作门禁命中时，旁路目录里的临时脚本不因此变成“生产代码改动”，但真正落到项目内的脚本仍按门禁规则走。
- 收工前审计：调用 `aiToolRule\ai-artifact-audit.ps1 -ProjectDir <项目绝对路径>`。若项目根出现当天新增的 `_tmp*`、`tmp_*`、`*_probe*`、`*_diag*`、`*_draft*`、`*.log`、`*_preview*.png` 等疑似 AI 临时产物，先确认来源；属于本次 AI 临时产物且未走正式交付的，先按用户授权迁移到旁路目录再收工，不能把 FAIL 写成通过。
- 这不是操作系统级禁止，也没有计划任务或文件系统驱动；它是本 harness 下所有 AI 必读的强制流程规则。任何 AI 绕过预写检查直接写项目内，按流程违规处理；如果所在工具无法执行 PowerShell，至少手工按同一公式核对路径并在回复里说明。
- **审计深度（2026-12-11 起）**：默认仍只审计项目根目录一层（旧行为不变，Stop 钩子和既有收工流程不受影响）。要查深层堆积时显式加 `-Recurse`，并用 `-MaxDepth <n>`（默认 6）限制深度、`-Since <日期>` 限制时间窗：

  ```powershell
  {{KB_ROOT}}\my-harness\aiToolRule\ai-artifact-audit.ps1 `
    -ProjectDir '{{PROJECTS_ROOT}}\your-project' -Recurse -MaxDepth 6 -Since 2026-12-11
  ```

- 递归模式命中时输出 `pattern / kind / depth / path`（相对路径），便于定位；根层模式沿用旧输出。真实验证：4 层深的 `_tmp_deep.log` 能抓到，`depth=2` 时按预期不到 4 层。
- **运行时日志豁免（2026-12-11 起）**：递归模式遇到“常规日志名”会输出 `SKIP runtime-log` 并跳过，不判违规。判定很窄：文件名匹配 `^[A-Za-z0-9_.-]+\.log$`，且父目录名为 `logs` / `log`，或者是 `<服务>.err.log` / `<服务>.out.log` 这类启动重定向日志。这是判断顺序第 3 条“工具自身运行时状态按原路径、不迁移”的落地。带 `_tmp`、`_probe`、`-draft-`、`-diag-`、`-scratch-` 的文件名**不在豁免内**，放在 `logs\` 里照样报违规。
- **递归例外表**（这些目录整棵剪枝，不进入、不判违规）：`node_modules`、`.git`、`dist`、`build`、`.cache`、`.venv`、`venv`、`__pycache__`、`_ai_sidecar`、`.codex-orders`、`.codex-orders-archive-*`、`channel-state`、`.playwright-cli`、`.sandbox`、`visualizations`、`归档`、`备份`。理由：前几类是依赖/构建/运行时产物，后几类是合法归档位或 Codex 会话可视化目录。
- 例外表不因“图省事”随意加；新增前先确认该目录不是 AI 临时垃圾的堆点，否则等于把门焊死。
