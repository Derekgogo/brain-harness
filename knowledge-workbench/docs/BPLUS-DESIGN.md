# B+ 自动编译版 · 设计文档

日期：2026-12-19
项目：P008 个人知识库工作台
状态：待用户确认后施工

## 1. 意图与为什么

现在的工作台只索引 `{{PROJECTS_ROOT}}\your-workspace\obsidian-vault` 里 6 篇入口页，真正知识全在
`{{KB_ROOT}}\my-harness`（62 篇 md），所以“看不到自己的知识与错误卡”。

目标：一个人自己用，但**架构、目录、脚本、提示词能被别人照搬**；不是团队共同编辑。

三层能力叠加：

1. 可见版：能看、能搜 `my-harness` 的真实知识与错误卡。
2. 架构复用版：轻量头部字段 + 目录语义 + AI 上下文包 + 可复制空模板。
3. 自动编译版：脚本自动抽取错误卡/技能卡/历史条目，生成 Wiki 索引与过期提示。

## 2. 目标 / 非目标 / 反目标

目标
- 网页能浏览 `my-harness` 的台账、项目、技能、记忆、aiToolRule、收件箱。
- 错误卡按条目抽取可搜，不整篇展示 95KB `corrections.md`。
- 每张卡可“复制给 AI”，输出可直接喂模型的上下文包。
- 附 `docs/ARCHITECTURE.md`、`docs/REUSE.md` 与 `templates/` 空骨架。
- 自动生成 `06-Wiki/自动索引.md` 与过期清单。

非目标（本期不做）
- 登录、数据库、评论、多人权限、向量检索、自动写作、自动改 `my-harness`。

反目标（做了算失败）
- 把 `my-harness` 正文复制进 vault 形成第二套真理。
- 把个人流水或内部项目细节默认公开。
- 为“自动”引入重型依赖或常驻服务。

## 3. 约束

- `my-harness` 只读：不改、不写、不复制正文。
- 不装依赖，只用 Node 内置模块，保持 `file://` 可双击打开。
- 外部三方模式下，目标项目最近一层有 `.codex-orders` 时才走三方门禁：Codex 只拆单验收，WorkBuddy 一文件一点施工；默认单 AI 模式不依赖它。
- 收件箱约 1.29MB、错误卡 178 条：历史只进摘要，不进全文；全文靠“打开原文”。

## 4. 关键数据事实（已只读核实）

| 目录 | md 数 | 体积 |
|---|---|---|
| 技能 | 24 | 88.8 KB |
| aiToolRule | 11 | 65.3 KB |
| 项目 | 9 | 83.3 KB |
| 收件箱 | 7 | 1294.2 KB |
| 记忆 | 4 | 97.2 KB |
| 归档 | 4 | 4.4 KB |
| my-harness 根 | 3 | 97.8 KB |

`记忆/corrections.md` 有 178 条 `YYYY-MM-DD -` 错误卡；9 个项目页含 `## 坑与复发记录`。

## 5. 数据模型

`data.js` 的 `window.KB_INDEX.notes[]` 每条新增：

```js
{
  title, path, mtime, size, words, category,
  excerpt, headings, links, markdown,
  source: 'obsidian' | 'harness',
  type: 'knowledge' | 'error-card' | 'skill' | 'history' | 'idea' | 'wiki',
  tags: string[],
  status: 'draft' | 'stable' | 'archive',
  staleDays: number
}
```

另出两个独立集合（不混进 notes，避免页面卡顿）：

```js
window.KB_INDEX.errorCards = [{ date, project, text, sourcePath }]
window.KB_INDEX.history    = [{ date, project, title, excerpt, sourcePath }]
```

## 6. 目录方案（只建 4 个，不全抄截图）

- `00-灵感库`：临时想法、问题苗头（你写）
- `07-成品库`：稳定知识卡（你写，AI 抽卡与周日蒸馏也写这里）
- `06-Wiki`：首页、架构说明、自动索引（脚本生成 + 你写）
- `knowledge-workbench`：网页工作台

`01-进行中`、`04-历史记录` 不建副本，直接由工作台读 `my-harness` 的台账与收件箱。

## 7. 输入 / 处理 / 输出

- 输入：Obsidian 可写目录 + `my-harness` 只读源。
- 处理：`build-index.js` 扫描 → 分类 → 抽错误卡/历史 → 生成 Wiki 索引 → 标记过期。
- 输出：`data.js`、`06-Wiki/自动索引.md`、网页四视图、一键复制 AI 上下文、复用骨架。

## 8. 页面

顶部搜索 + 四视图页签：知识 / 错误卡 / 技能卡 / 历史。
左栏分类，中栏结果，右栏 Markdown 全文 + 「打开原文」+「复制给 AI」。
窄屏单列、预览覆盖；保留 `overflow-x: clip`、`prefers-reduced-motion`、44px 触摸目标。

## 9. 自动编译范围（最小实现）

- 错误卡：`corrections.md` 日期行 + 项目页 `坑与复发记录` 条目 → errorCards。
- 历史：收件箱 `## 标题` 条目 → 日期/项目/标题/摘要，正文只给路径。
- Wiki 索引：写 `06-Wiki/自动索引.md`，按类型和分类列标题链接。
- 过期提示：`staleDays > 90` 标记，不强删不归档。

不做：语义去重、AI 自动改写、自动提交 Git。

## 10. 可被他人的复用部分

- `docs/ARCHITECTURE.md`：目录语义、数据模型、脚本职责、门禁说明。
- `docs/REUSE.md`：复制哪几个文件、改哪几处路径、如何换成自己的源。
- `templates/`：四类卡片空模板 + 一条示例，不带私人内容。

## 11. 分期

1. 一期 可见版：`build-index.js` 读 `my-harness` + 抽错误卡/历史；`index.html` 四视图。
2. 二期 复用版：目录、模板、ARCHITECTURE、REUSE。
3. 三期 自动编译：自动索引与过期提示（脚本随一期落，页面加视图）。

## 12. 风险

- 收件箱体量大，必须只进摘要，否则 `data.js` 膨胀。
- 错误卡来自个人踩坑，复用模板必须脱敏。
- `my-harness` 只读，不能反向写入；同步靠手动 `node build-index.js`。
- 浏览器 `file:///` 打开原文受安全设置限制。
