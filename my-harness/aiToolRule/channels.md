# 三方通道配置和排障

> 可选高级功能。先读 `tools/README.md`；这里的脚本绑定特定工具，不是通用三角色协作。想在任何 AI 工具里分工，先看 `三方角色协作.md`。外部 AI 程序和账号需要自己准备，未配置时预检会失败，不能算已跑通。

原则：Codex 直接可用；WorkBuddy CLI 不需要桌面端；DeepSeek CLI 不需要桌面软件，但必须有本地 Magpie 网关和环境变量。

## 关键路径

- Codex CLI：以本机实际安装位置为准；先在命令行执行 `where codex` 或 `codex --version` 确认
- Node：使用 `node --version` 确认，建议 24.9+；脚本可用 `-NodeExePath` 或 `NODE_EXE_PATH` 指定
- WorkBuddy CLI：需自行安装；用 `-WbCliPath` 或 `WB_CLI_PATH` 指向自己的 `codebuddy-lite-wb.mjs`，未安装时通道不能使用
- WorkBuddy 模型配置：`{{USER_HOME}}\.workbuddy\models.json`
- Magpie 网关：`http://127.0.0.1:3425/v1`
- 网关程序：`{{USER_HOME}}\Desktop\app\magpie-windows-amd64.exe`
- DSH CLI：需自行安装到 `{{KB_ROOT}}\my-harness\aiToolRule\tools\dsh-runtime\node_modules\@deepseek-ai\dsh\lib\bin.js`；未安装时通道不能使用
- DSH 包装脚本：`{{KB_ROOT}}\my-harness\aiToolRule\tools\dsh-deepseek.ps1`
- 通道守卫：`{{KB_ROOT}}\my-harness\aiToolRule\tools\channel-guard.ps1`
- 状态目录：`{{KB_ROOT}}\my-harness\aiToolRule\tools\channel-state\`

## DeepSeek 环境变量

```powershell
$env:DSH_HOME='{{KB_ROOT}}\my-harness\aiToolRule\tools\dsh-runtime\home'
$env:MAGPIE_GATEWAY_KEY='local'
$env:DSH_DEFAULT_MODEL='auto/deepseek-v4.1-flash'
```

`MAGPIE_GATEWAY_KEY` 为空会导致启动后无输出或 20–120 秒超时；不要误判为桌面软件没开。

`MAGPIE_GATEWAY_KEY=local` 只允许脚本在当前 PowerShell 进程临时设置，不写入 `.env`、源码、配置提交或永久系统环境变量。

## 通道状态与锁

- 通道独立锁：`magpie`、`native-dsh`、`workbuddy`；不同通道可并行，同一通道串行。
- `magpie-cloud` 是 Magpie 上非 DeepSeek 云模型的独立辅助通道，脚本 `{{KB_ROOT}}\my-harness\aiToolRule\tools\magpie-cloud-chat.ps1`，独立状态和锁；只做分析、拆单、补丁文本草案，不冒充 DeepSeek 审查或 WorkBuddy 施工。WorkBuddy 堵塞/冷却时，队列可调用该通道生成最小实施方案，但生产代码仍由 WorkBuddy 在恢复后执行。
- WorkBuddy 上述“同一通道串行”由文件队列强制落地：所有正式派单先入 `workbuddy.jsonl`，单 worker 持 worker 锁按优先级和创建时间消费；`WAIT_COOLDOWN` 到 `waitUntil` 前不会再次请求通道；直调统一入口的 WorkBuddy 正式派单退出码 3。
- 锁文件：`<StateDir>\<channel>.lock`；拿不到锁立即输出 `[status=BUSY]`，不排队、不重复请求。
- 状态文件：`<StateDir>\<channel>.state.json`；字段只记录状态、原因、时间、冷却和半开次数，不记录 Token、Key、完整提示词或完整日志。
- 状态三态：`CLOSED` 正常、`OPEN` 熔断、`HALF_OPEN` 半开；冷却默认 10 分钟，连续失败按 10/20/30 分钟递增，封顶 30 分钟。
- 半开只允许最小 `OK` 探针；连续 2 次成功才恢复 `CLOSED`，任一次失败重新 `OPEN`。
- 原生 DSH 只做诊断；`native-dsh` 通道失败不阻断 Magpie 主审或 WorkBuddy 施工。

## 项目迁移

- 通道脚本跟随本目录移动；项目内路径由 `$PSScriptRoot` 推导，脚本中不写死当前安装位置。
- 状态目录默认是 `<ToolsDir>\channel-state`，随项目走；可用 `-StateDir` 或 `AGENT_CHANNEL_STATE_DIR` 覆盖。
- 外部依赖不随项目移动：WorkBuddy CLI 用 `-WbCliPath` 或 `WB_CLI_PATH` 覆盖；Node 用 `-NodeExePath` 或 `NODE_EXE_PATH` 覆盖；WorkBuddy 模型配置用 `-ModelsFilePath` 或 `WB_MODELS_FILE` 覆盖。
- Magpie HTTP 主审默认 `http://127.0.0.1:3425/v1/chat/completions`；换地址可用 `AGENT_MAGPIE_CHAT_URL` 覆盖。换机器后先跑 `three-way-collab.ps1 -Mode precheck`。

## 排障顺序

1. `node --version`：低于 24.9 先切 Node。
2. `Get-NetTCPConnection -LocalPort 3425 -State Listen`：确认 Magpie 监听。
3. Magpie HTTP 最小 `OK` 探活：`dsh-deepseek.ps1 -Probe`。
4. WorkBuddy CLI 最小 `OK` 探活：`three-way-collab.ps1 -Mode workbuddy -Probe`。
5. 原生 DSH 诊断：`dsh-deepseek.ps1 -DiagnosticNativeDsh`，仅排障，不用于验收。
6. 失败按 `anti-stuck.md` 熔断，不把通道失败当审查结论。
