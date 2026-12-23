# 个人知识库模板（my-harness）

一个本地个人知识库：Markdown 笔记 + 规则 / 技能 / 记忆 + 本地网页工作台。
给新手用，不要求会编程。**只支持 Windows**。

## 第一次使用

1. 下载：点 GitHub/Gitee 的 **Code → Download ZIP**，或 `git clone`。
2. 解压到任意文件夹，例如 `D:\my-harness`。
3. 打开文件夹里的 **`00-起步说明.md`**，按步骤操作。
4. 装好后打开 **`01-日常使用教程.md`**，照"第一次照着做一遍"跑通一次日常闭环。

如果你只要最快跑通：**先安装 Node.js（LTS）→ 双击 `开始使用.bat` → 再打开 `knowledge-workbench\index.html`**。

> 仓库故意不包含 `knowledge-workbench/data.js`，因为它会暴露作者的电脑路径。clone 后必须先运行一次 `开始使用.bat` 生成它；直接打开网页会提示“还没有生成网页数据”。

## 里面有什么

- `my-harness/`：规则、台账、技能、记忆、项目档案、收件箱（真源）。
- `knowledge-workbench/`：本地只读网页工作台。
- `00~08` 开头的文件夹：笔记入口。
- `01-日常使用教程.md`：每天怎么记、每周怎么蒸馏、AI 口令小抄。
- `开始使用.bat` + `setup.ps1`：替换路径、生成网页、检查结构。
- `05-自动化任务.md` + `自动化/`：可在任意支持定时任务的 AI Agent 工具中复用的 4 条任务说明。
- `my-harness/aiToolRule/tools/`：可选的三方 AI 通道脚本（需自行准备外部 AI 工具和账号）。

## 可选功能

- **Obsidian**：不是必需，只是看 `.md` 更舒服。
- **AI 规则**：先运行 `开始使用.bat`，再把 `.codex/AGENTS.md` 合并到自己的 Codex 规则；用 AI 时才做。
- **默认单 AI 角色协作**：见 `my-harness\aiToolRule\三方角色协作.md`；一个 AI 也能用，不依赖 Magpie、WorkBuddy、DeepSeek 或通道脚本。
- **外部三方通道**：脚本已附上，但 WorkBuddy、DSH、Magpie、Ollama 等程序和账号不随仓库分发；只有明确启用外部三方时才用。
- **4 个定时任务**：见 `05-自动化任务.md`；它们是工具无关的任务说明，不是双击即运行的 `.ps1`，需要你在所用工具里创建。

## 更新网页

改完笔记后，再双击一次 `开始使用.bat`，然后刷新网页。

## 许可

本项目使用 [MIT License](LICENSE)。
