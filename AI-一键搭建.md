# AI 一键搭建（给本地 AI 看）

用户把仓库链接发给你、让你把知识库装好时，按这份说明直接做完，不要让用户逐项点脚本。

## 先确认你能做

- 你需要能读写本地文件夹、执行命令（Codex、Claude Code、Cursor 等本地 AI 工具）。
- 如果你只是网页聊天窗口，做不了；直接告诉用户需要本地 AI 工具，并把 `00-起步说明.md` 给他。

## 默认值（不用问用户，直接按这个做）

- **位置**：当前文件夹；当前文件夹不为空，就新建 `my-harness` 子文件夹，不覆盖已有文件。
- **模式**：单 AI；不要启用外部三方。
- **示例内容**：保留。
- **全局规则**：不改 `%USERPROFILE%\.codex\AGENTS.md`；靠知识库根目录的 `AGENTS.md` 自动加载。
- **定时任务**：只尝试创建第 1 条“每日规则与错题复盘”；工具不支持就如实说明。

## 执行步骤

### 1. 下载仓库

- 优先 `git clone https://github.com/Derekgogo/brain-harness.git <目标目录>`；GitHub 不通时用 `https://gitee.com/derekgo/brain-harness.git`。
- 目标目录不能是非空目录；需要新建子文件夹时先建好再放进去。

### 2. 检查 Node.js

- 运行 `node -v`。
- 没有就安装 Node.js LTS：优先执行

  ```powershell
  winget install --id OpenJS.NodeJS.LTS -e --accept-source-agreements --accept-package-agreements
  ```

  需要管理员权限或 UAC 弹窗时，停下来让用户点确认。
- 不能装系统版时，下载 Node.js 官方 Windows x64 zip，解压到 `<知识库目录>\_tools\node\`，确保存在 `_tools\node\node.exe`。`setup.ps1` 会自动使用它，不需要改系统 PATH。

### 3. 运行初始化

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File <知识库目录>\setup.ps1
```

- 不要运行 `开始使用.bat`（它会等按键）；`setup.ps1` 和它等价。
- 必须看到 `[init] build-index exit=0` 和 `result=CLEAN`。

### 4. 验证结果

- `knowledge-workbench\data.js` 存在且不是空文件。
- 根目录 `AGENTS.md` 存在。
- 用 `Start-Process` 打开 `knowledge-workbench\index.html`，或至少确认文件存在并告诉用户能否打开。

### 5. 定时任务（能建才建）

- 只有你的工具本身能创建定时任务 / 自动化时才做。
- 默认只创建第 1 条：
  - 名称：`每日规则与错题复盘`
  - 工作目录：知识库根目录
  - 提示词：`自动化\01-每日规则复盘.txt` 的全部内容
  - 时间：每天 03:10
- 创建后立即试跑，确认有真实输出；试跑失败就如实报告，不能算成功。
- 工具不支持或你无法调用自动化能力：不要伪造，报告“定时任务未创建（工具不支持）”，并指向 `05-自动化任务.md`。

### 6. 不要做的事

- 不要运行 `my-harness\aiToolRule\tools\` 下的高级脚本，不要创建 `.codex-orders`。
- 不要提交、推送 Git。
- 不要删除或覆盖用户已有文件。
- 不要擅自改用户全局配置或钩子；用户明确要求时才做，并先备份。

### 7. 最后回复用户（缺一项不算完成）

- 知识库绝对路径
- Node 版本，或“使用便携 Node”
- `result=CLEAN` 原文
- `data.js` 是否存在
- 网页能否打开
- 定时任务：已创建并试跑成功 / 未创建（原因）
- 下一步：打开 `00-起步说明.md` 或 `01-日常使用教程.md`

## 用户的一句话提示词

```text
按 https://github.com/Derekgogo/brain-harness 的 AI-一键搭建.md 帮我装好，全部自动完成，需要授权时再问我。
```
