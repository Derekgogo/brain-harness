# 知识库工作台 · 架构说明

## 一句话定位
个人知识工作台：可见（浏览/搜索真实知识、错误卡、项目进度）+ 可复用（目录/脚本/提示词可照搬）+ 自动编译（脚本抽错误卡/历史/项目看板、生成 Wiki 索引、标过期）。`my-harness` 是**只读**真理源，直接扫描真实目录，不复制正文、不写回。

## 目录语义
| 目录                    | 谁写    | 作用                            |
| --------------------- | ----- | ----------------------------- |
| `00-灵感库`              | 本人    | 本人闪念区，随手记录；AI 不读不写、不参与蒸馏   |
| `01-收件箱`              | 本人    | 本周快捷视图，待整理的入口                 |
| `02-项目`               | 本人    | 项目速览入口，聚合项目相关笔记               |
| `03-技能`               | 本人    | 常用技能索引，快速查阅                   |
| `04-复盘`               | 本人    | 复盘记录，经验沉淀                     |
| `06-Wiki`             | 脚本生成  | 首页/自动索引，由 `build-index.js` 生成 |
| `07-成品库`              | 本人    | 稳定知识卡，成型可复用                   |
| `_assets`             | 本人    | 附件（图片、文件等）                    |
| `knowledge-workbench` | 本人    | 网页工作台（本目录）                    |
| `my-harness`          | 只读真理源 | 规则/台账/技能/记忆真身，直接扫描，不写回、不复制正文  |

## 数据模型
`data.js` 暴露 `window.KB_INDEX = {generatedAt, vaultRoot, harnessRoot, count, notes, errorCards, history, projects, stats}`。

- `generatedAt`：索引生成时间。
- `vaultRoot`：知识库根目录路径。
- `harnessRoot`：`my-harness` 根目录路径。
- `count`：各集合的计数。
- `projects`：从 `台账.md` 解析出的项目看板（id / name / priority / status / updated / realDir / where / next / risk / notePath）。
- `stats`：统计摘要（notes / allDocs / skills / skillCards / personal{finished,ideas,reviews,external,personalSkills} / weeks{file,entries,distilled,lastDistill} / externalPending / projects / errorCards / history / stale / datedHistory）。

`notes` 字段表：

| 字段 | 说明 |
| --- | --- |
| `title` | 笔记标题 |
| `path` | 相对路径 |
| `absPath` | 绝对路径 |
| `mtime` | 修改时间 |
| `size` | 字节大小 |
| `words` | 字数 |
| `category` | 分类（所属目录） |
| `excerpt` | 摘要 |
| `headings` | 标题层级列表 |
| `links` | 内链列表 |
| `markdown` | Markdown 正文 |
| `source` | 来源（vault / harness） |
| `type` | 类型 |
| `tags` | 标签列表 |
| `card` | 卡片字段（`summary` / `tags` / `relatedProjects` / `relatedSkills` / `relatedCards` / `nextAction` / `source`），非卡片为 `null` |
| `status` | 状态 |
| `staleDays` | 距上次更新的天数（用于标过期） |

`errorCards` 字段：`date`（日期）、`project`（项目，通用错题归 `通用`）、`text`（错误正文）、`sourcePath`（来源路径）。来源为 `记忆/corrections*.md`（含分册）与项目页 `## 坑与复发记录`，按“日期+正文”去重。

`history` 字段：`date`（日期）、`project`（归一化后的正式项目名）、`projectRaw`（收件箱标题里原始项目词）、`title`（标题）、`excerpt`（摘要）、`sourcePath`（来源路径）、`absPath`（打开原文用绝对路径）。

`errorCards` 另有 `absPath`（打开原文用绝对路径）。收件箱标题没有项目前缀时，`build-index.js` 按项目页「收件箱过滤关键词」最长命中归一化到正式项目名，否则标「未归类」。

## 脚本职责
- `build-index.js`：双源扫描（vault + my-harness）+ 抽错误卡/历史 + 解析卡片字段 + 生成自动索引 + 标过期 + 统计个人内容/待整理状态。运行命令 `node build-index.js`；触发方式为手动（周日蒸馏会自动重建），不常驻。产出 `data.js`（KB_INDEX）与 `06-Wiki/自动索引.md`。
- `index.html`：总览 / 项目 / 知识卡 / 技能卡 / 错误卡 / 历史六视图 + 搜索 + 复制给 AI + 深浅色 + 只看成品卡 + 目录 + 随机成品卡，零依赖、`file://` 直接可用；自研 Markdown 渲染支持脚注（`[^id]` / `[^id]: 文本`）与行内 `$...$` / 块级 `$$...$$` 原文展示（非 LaTeX 排版）。

## 边界与门禁
- `my-harness` 只读，不复制正文；需要修改时回原路径处理，不在工作台写回。
- 收件箱/错误卡只进摘要，全文靠“打开原文”。
- 不装依赖、不联网。
- 高风险改动走施工协作门禁；默认单 AI 角色协作，外部三方只在明确要求或命中 `.codex-orders` 时启用。

## 复用指南
照搬这套架构，按以下步骤操作：

1. **复制文件/目录**：复制整个 `knowledge-workbench` 目录（含 `build-index.js`、`index.html`、`templates/`），以及笔记目录骨架（`00-灵感库` 至 `07-成品库`、`_assets`）。
2. **改常量**：打开 `build-index.js`，修改 `HARNESS_ROOT`、`vaultRoot`、`skipDirs` 及目录名常量，使其指向你自己的路径与目录结构。
3. **换成自己的知识源**：把你的知识库放到新的 `vaultRoot`；若也有类似的只读真理源，指向新的 `HARNESS_ROOT`，不复制正文。
4. **重建索引**：在工作台目录运行 `node build-index.js`，重新生成 `data.js` 与 `06-Wiki/自动索引.md`。
5. **用浏览器打开**：直接以 `file://` 打开 `index.html`，使用六视图、搜索与“复制给 AI”。
6. **卡片模板**：新增卡片时参考 `templates/卡片模板.md`，保持字段一致。

## 常见问题
1. **为什么看不到收件箱全文？** 收件箱/错误卡只进摘要，全文靠“打开原文”查看，避免把只读源正文复制进来。
2. **过期笔记怎么处理？** 超过 90 天（`staleDays > 90`）只做标记，不删除原文。
3. **my-harness 能在这里改吗？** 不能。它是只读真理源，需修改时回到 `{{KB_ROOT}}\my-harness` 原路径处理。
4. **需要联网或装依赖吗？** 不需要。`index.html` 零依赖、`file://` 可用；`build-index.js` 用 Node 原生模块即可运行。
5. **脚注和公式怎么写？** 脚注用 `[^1]` 引用 + `[^1]: 说明` 定义；行内公式 `$...$`、块级公式 `$$...$$` 独占一段。反引号与代码块里的 `$` 保持原样；公式只做原文展示，不做 LaTeX 排版。
