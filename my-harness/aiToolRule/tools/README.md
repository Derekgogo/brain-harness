# 三方 AI 通道脚本（可选高级功能）

这里带了作者编写的通道脚本，用来串起 WorkBuddy、DeepSeek、GLM 和证据校验。

**新手可以先不用。** 只做个人笔记、不需要三套 AI 互相检查时，直接跳过这个文件夹。

**多个 AI 协作时以 Codex 为主**：Codex 负责编排、拆单、验收和收工，其他 AI 不替代 Codex 做最终验收；没有 Codex 时不要启用这些脚本。

如果你只想在任何 AI Agent 工具里建立“编排 / 执行 / 审查”三个角色，不需要这些脚本，直接看 `../三方角色协作.md` 和 `../角色模板/`。

## 已包含的脚本

- 总入口和通道锁：`three-way-collab.ps1`、`channel-guard.ps1`
- DeepSeek / GLM：`dsh-deepseek.ps1`、`glm-audit.ps1`、`deepseek-slice.ps1`
- WorkBuddy 排队：`workbuddy-dispatch-queue.ps1`、`workbuddy-queue-status.ps1`
- 辅助调用：`wait-channel-probe.ps1`、`magpie-cloud-chat.ps1`、`qwen-ollama.ps1`
- 后台守护：`workbuddy-kanban-keeper.ps1`、`workbuddy-keeper-run.ps1`
- 闭环证据校验：`closure-evidence-check.ps1`，和 `three-way-collab.ps1` 放在一起。

## 这里没有、必须自己准备的东西

这些不是“普通脚本文件”，不能靠复制仓库解决：

- Node.js（起步说明里已要求安装）
- 你自己的 WorkBuddy 桌面端和 CLI；用 `WB_CLI_PATH` 指定 `codebuddy-lite-wb.mjs`，或用 `-WbCliPath`
- WorkBuddy 的模型配置；默认读 `%USERPROFILE%\.workbuddy\models.json`，也可用 `WB_MODELS_FILE` 指定
- DeepSeek DSH 运行环境；按 DeepSeek 官方说明安装到 `tools\dsh-runtime\`，或改脚本的 `-ToolsDir`
- Magpie 网关及你自己的登录信息；默认地址 `http://127.0.0.1:3425/v1/chat/completions`，可用 `AGENT_MAGPIE_CHAT_URL` 修改
- GLM / 其他云模型的账号和额度；密钥只放本机环境或第三方工具里，**不要写进这个仓库**
- 想用本地 Qwen 时，需要自己安装 Ollama 并下载模型；可用 `OLLAMA_EXE_PATH`、`OLLAMA_MODELS` 指定位置

## 配置顺序

1. 先完成根目录 `00-起步说明.md`，确认 Node.js 能运行。
2. 按你自己的服务说明，安装并登录需要的 AI 工具。只装一种就只用那一种通道，不必全装。
3. 在本文件夹打开 PowerShell，临时设置你自己的路径：

   ```powershell
   $env:WB_CLI_PATH = 'D:\你的安装位置\codebuddy-lite-wb.mjs'
   $env:WB_MODELS_FILE = 'D:\你的配置目录\models.json'
   $env:AGENT_MAGPIE_CHAT_URL = 'http://127.0.0.1:3425/v1/chat/completions'
   ```

   这些只对当前 PowerShell 窗口有效；不要把自己的真实密码或 Key 写到 `README.md` 或脚本里。
4. 先做只读预检：

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\three-way-collab.ps1 -ProjectDir 'D:\work\demo' -Mode precheck
   ```

   看到 `FAIL` 是正常的依赖未装完提示；按提示补缺项。**全部所需项显示 `PASS` 后，才说明本机通道已配置好。**

## 使用时注意

- 这些脚本可能启动后台进程、读写本机 `channel-state` 状态目录，也可能调用外部 AI 服务并产生费用。先看清你要运行的命令。
- 不要把 `channel-state\`、DSH 运行环境、WorkBuddy CLI 或任何密钥提交到 Git；仓库的 `.gitignore` 已忽略状态目录和运行环境。
- 通道脚本可以复制给别人，但你的账号、额度、登录态和本机路径不属于知识库内容。
- 模板没有在干净电脑上把这些第三方通道全部端到端跑通；能不能用，以你本机的 `precheck` 和各脚本输出为准。
