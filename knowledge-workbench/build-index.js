const fs = require('fs');
const path = require('path');

const vaultRoot = path.resolve(__dirname, '..');
const HARNESS_ROOT = process.env.MY_HARNESS || path.join(vaultRoot, 'my-harness');
const output = path.join(__dirname, 'data.js');
const wikiFile = path.join(vaultRoot, '06-Wiki', '自动索引.md');
const skipDirs = new Set(['my-harness', '.obsidian', '_assets', 'knowledge-workbench', '.finesse', '.claudian', '_ai_sidecar']);

function walk(dir, out, skip) {
  let names;
  try { names = fs.readdirSync(dir); } catch (e) { return; }
  for (const name of names) {
    const full = path.join(dir, name);
    let stat;
    try { stat = fs.lstatSync(full); } catch (e) { continue; }
    if (stat.isSymbolicLink()) continue;
    if (stat.isDirectory()) {
      if (skip && skip.has(name)) continue;
      walk(full, out, skip);
    } else if (stat.isFile() && name.endsWith('.md')) {
      out.push(full);
    }
  }
}

function stripFrontmatter(text) {
  const m = /^---\r?\n[\s\S]*?\r?\n---\r?\n?/.exec(text);
  return m ? text.slice(m[0].length) : text;
}

function parseHeadings(md) {
  const headings = [];
  let inCode = false;
  for (const line of md.split(/\r?\n/)) {
    const fence = /^\s*(```|~~~)/.exec(line);
    if (fence) {
      inCode = !inCode;
      continue;
    }
    if (inCode) continue;
    const m = /^(#{1,6})\s+(.+?)\s*#*\s*$/.exec(line);
    if (m) headings.push({ level: m[1].length, text: m[2].trim() });
  }
  return headings;
}

function parseLinks(md) {
  const links = [];
  const seen = new Set();
  const re = /\[\[([^\]]+)\]\]/g;
  let m;
  while ((m = re.exec(md)) !== null) {
    const target = m[1].split('|')[0].split('#')[0].trim();
    if (target && !seen.has(target)) {
      seen.add(target);
      links.push(target);
    }
  }
  return links;
}

function parseCardFields(md) {
  const card = { summary: '', tags: [], relatedProjects: '', relatedSkills: '', relatedCards: '', nextAction: '', source: '' };
  let found = false;
  for (const line of md.split(/\r?\n/)) {
    const m = /^(一句话结论|标签|来源\/证据|关联项目|关联技能|关联卡|相关|下一步行动|标题|更新时间)[：:]\s*(.*)$/.exec(line.trim());
    if (!m) continue;
    found = true;
    const key = m[1];
    const val = m[2].trim();
    if (key === '一句话结论') card.summary = val;
    else if (key === '来源/证据') card.source = val;
    else if (key === '关联项目') card.relatedProjects = val;
    else if (key === '关联技能') card.relatedSkills = val;
    else if (key === '关联卡' || key === '相关') card.relatedCards = val;
    else if (key === '下一步行动') card.nextAction = val;
    else if (key === '标签') {
      card.tags = val.split(/\s+/).map(s => s.replace(/^#+/, '').trim()).filter(Boolean);
    }
  }
  return found ? card : null;
}

function cleanInline(s) {
  return s
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[\[([^\]|]+)\|([^\]]+)\]\]/g, '$2')
    .replace(/\[\[([^\]]+)\]\]/g, '$1')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/`{1,3}([^`]*)`{1,3}/g, '$1')
    .replace(/\*\*([^*]+)\*\*/g, '$1')
    .replace(/__([^_]+)__/g, '$1')
    .replace(/\*([^*]+)\*/g, '$1')
    .replace(/_([^_]+)_/g, '$1')
    .replace(/~~([^~]+)~~/g, '$1')
    .replace(/^\s*>\s?/gm, '')
    .replace(/[#>]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

function makeExcerpt(md) {
  const paragraphs = [];
  let para = [];
  let inCode = false;
  const flush = () => {
    if (para.length) {
      paragraphs.push(para.join(' '));
      para = [];
    }
  };
  for (const line of md.split(/\r?\n/)) {
    const fence = /^\s*(```|~~~)/.exec(line);
    if (fence) {
      flush();
      inCode = !inCode;
      continue;
    }
    if (inCode) continue;
    const t = line.trim();
    if (t === '' || /^#{1,6}\s/.test(t) || /^(---+|\*\*\*+|___+)$/.test(t)) {
      flush();
      continue;
    }
    para.push(t);
  }
  flush();
  for (const p of paragraphs) {
    const cleaned = cleanInline(p);
    if (cleaned) return cleaned.slice(0, 120);
  }
  return '';
}

function buildNote(file, source, rel) {
  let stat;
  try { stat = fs.statSync(file); } catch (e) { return null; }
  let raw;
  try { raw = fs.readFileSync(file, 'utf8'); } catch (e) { return null; }
  const markdown = stripFrontmatter(raw);
  const lines = markdown.split(/\r?\n/);
  let title = path.basename(file, '.md');
  for (const line of lines) {
    if (line.startsWith('# ')) {
      title = line.slice(2).trim();
      break;
    }
  }
  const parts = rel.split('/');
  let category;
  if (source === 'harness' && parts[0] === 'my-harness') {
    category = parts.length > 2 ? parts[1] : '根';
    if (parts[1] === '记忆' && parts.length === 2) category = '根';
  } else {
    category = parts.length > 1 ? parts[0] : '';
    // vault 顶层文件归入「入口」，不再留空分类
    if (!category) category = '入口';
  }
  let type;
  if (source === 'vault') {
    if (category === '00-灵感库') type = 'idea';
    else if (category === '03-技能') type = 'skill';
    else if (category === '06-Wiki') type = 'wiki';
    else if (category === '07-成品库') type = 'knowledge';
    else if (category === '08-外部资料') type = 'external';
    else type = 'knowledge';
  } else {
    type = category === '技能' ? 'skill' : 'knowledge';
  }
  let status;
  if (category === '归档') status = 'archive';
  else if (source === 'vault' && category === '00-灵感库') status = 'draft';
  else status = 'stable';
  const tags = [];
  if (type) tags.push(type);
  if (category) tags.push(category);
  if (source === 'harness') tags.push('my-harness');
  const card = parseCardFields(markdown);
  if (card) {
    for (const t of card.tags) {
      if (tags.indexOf(t) === -1) tags.push(t);
    }
  }
  // 项目归属：项目/*.md 用文件名；技能/toolRule 等可从正文首行显式标注
  let project = '';
  if (source === 'harness' && category === '项目' && parts.length === 3) {
    project = path.basename(file, '.md');
  }
  return {
    title,
    path: rel,
    absPath: file,
    mtime: stat.mtime.toISOString(),
    size: stat.size,
    words: markdown.replace(/\s/g, '').length,
    category,
    excerpt: makeExcerpt(markdown),
    headings: parseHeadings(markdown),
    links: parseLinks(markdown),
    markdown,
    source,
    type,
    tags,
    card,
    project,
    status,
    staleDays: Math.max(0, Math.floor((Date.now() - stat.mtimeMs) / 86400000))
  };
}

const notes = [];

const vaultFiles = [];
walk(vaultRoot, vaultFiles, skipDirs);
for (const file of vaultFiles) {
  const rel = path.relative(vaultRoot, file).split(path.sep).join('/');
  const note = buildNote(file, 'vault', rel);
  if (note) notes.push(note);
}

const harnessFiles = [];
walk(HARNESS_ROOT, harnessFiles, null);
for (const file of harnessFiles) {
  const relH = path.relative(HARNESS_ROOT, file).split(path.sep).join('/');
  if (relH.startsWith('收件箱/')) continue;
  if (relH === '记忆/corrections.md') continue;
  const note = buildNote(file, 'harness', 'my-harness/' + relH);
  if (note) notes.push(note);
}

notes.sort((a, b) => b.mtime.localeCompare(a.mtime));

// 从项目页「## 收件箱过滤关键词」提取关键词，用于给无前缀的收件箱标题找归属
const projectPages = notes.filter(n => n.source === 'harness' && n.category === '项目' && !/模板$/.test(n.title));
function extractKeywords(note) {
  const words = [];
  let inSection = false;
  for (const line of note.markdown.split(/\r?\n/)) {
    if (/^##\s*收件箱过滤关键词/.test(line)) { inSection = true; continue; }
    if (inSection && /^##\s/.test(line)) break;
    if (!inSection) continue;
    for (const m of line.matchAll(/`([^`]+)`/g)) {
      const w = m[1].trim();
      if (w && w.length >= 2) words.push(w);
    }
  }
  return Array.from(new Set(words));
}
const projectKeywords = projectPages
  .map(note => ({ note, words: extractKeywords(note).sort((a, b) => b.length - a.length) }))
  .filter(x => x.words.length);

const errorCards = [];
const errorSeen = new Set();
function pushErrorCard(card) {
  const body = String(card.text || '').replace(/^\d{4}-\d{2}-\d{2}\s*[-·]\s*/, '');
  const key = card.date + '|' + body.replace(/\s+/g, ' ').trim();
  if (errorSeen.has(key)) return;
  errorSeen.add(key);
  errorCards.push(card);
}

const correctionsDir = path.join(HARNESS_ROOT, '记忆');
let correctionsFiles = [];
try {
  correctionsFiles = fs.readdirSync(correctionsDir).filter(f => /^corrections.*\.md$/.test(f)).sort();
} catch (e) {}
for (const name of correctionsFiles) {
  const file = path.join(correctionsDir, name);
  try {
    const raw = fs.readFileSync(file, 'utf8');
    for (const line of raw.split(/\r?\n/)) {
      const m = /^\s*-\s*(\d{4}-\d{2}-\d{2})\s*[-·]\s*(.+)$/.exec(line);
      if (m) {
        pushErrorCard({
          date: m[1],
          project: '通用',
          text: line.replace(/^\s*-\s*/, '').trim(),
          sourcePath: 'my-harness/记忆/' + name,
          absPath: file,
          sourceAbsPath: file
        });
      }
    }
  } catch (e) {}
}

for (const note of notes) {
  if (note.source !== 'harness' || note.category !== '项目') continue;
  let inSection = false;
  for (const line of note.markdown.split(/\r?\n/)) {
    if (/^##\s*坑与复发记录/.test(line)) { inSection = true; continue; }
    if (inSection && /^##\s/.test(line)) { inSection = false; continue; }
    if (!inSection) continue;
    const m = /^\s*-\s*(\d{4}-\d{2}-\d{2})\s*[·-]\s*(.+)$/.exec(line);
    if (m) {
      pushErrorCard({
        date: m[1],
        project: path.basename(note.absPath, '.md'),
        text: line.replace(/^\s*-\s*/, '').trim(),
        sourcePath: note.path,
        absPath: note.absPath,
        sourceAbsPath: note.absPath
      });
    }
  }
}
errorCards.sort((a, b) => String(b.date).localeCompare(String(a.date)) || String(a.project).localeCompare(String(b.project), 'zh'));

const history = [];
const inboxDir = path.join(HARNESS_ROOT, '收件箱');
const inboxFiles = [];
walk(inboxDir, inboxFiles, null);
for (const file of inboxFiles) {
  const name = path.basename(file);
  if (name === '模板.md' || name.endsWith('-distill.md')) continue;
  let raw;
  try { raw = fs.readFileSync(file, 'utf8'); } catch (e) { continue; }
  const sections = raw.split(/^## /m);
  for (let i = 1; i < sections.length; i++) {
    const body = sections[i];
    const nl = body.indexOf('\n');
    const headingLine = (nl >= 0 ? body.slice(0, nl) : body).trim();
    const m = /^(\d{4}-\d{2}-\d{2})\s+(.+?)\s+\/\s+(.+)$/.exec(headingLine);
    const m2 = /^(\d{4}-\d{2}-\d{2})\s+(.+)$/.exec(headingLine);
    let date = '', project = '', title;
    if (m) { date = m[1]; project = m[2].trim(); title = m[3].trim(); }
    else if (m2) { date = m2[1]; project = ''; title = m2[2].trim(); }
    else { title = headingLine; }
    let excerpt = '';
    const rest = nl >= 0 ? body.slice(nl + 1).split(/\r?\n/) : [];
    for (const l of rest) {
      const t = l.trim();
      if (!t || /^#{1,6}\s/.test(t)) continue;
      const cleaned = cleanInline(t);
      if (cleaned) { excerpt = cleaned.slice(0, 80); break; }
    }
    history.push({
      date,
      project,
      title,
      excerpt,
      sourcePath: 'my-harness/收件箱/' + name,
      absPath: file,
      sourceAbsPath: file
    });
  }
}

const normalizeProjects = projectKeywords.map(pk => ({
  name: pk.note.title,
  words: pk.words.filter(w => w.length >= 2)
}));
const EXTRA_PROJECT_KEYWORDS = {};
function canonicalProject(h) {
  const hay = (h.title || '') + ' ' + (h.excerpt || '') + ' ' + (h.project || '');
  let best = '';
  let bestScore = 0;
  for (const p of normalizeProjects) {
    for (const w of p.words) {
      if (hay.includes(w) && w.length > bestScore) {
        bestScore = w.length;
        best = p.name;
      }
    }
  }
  if (best) return best;
  let extraBest = '';
  let extraBestLen = 0;
  for (const name of Object.keys(EXTRA_PROJECT_KEYWORDS)) {
    for (const w of EXTRA_PROJECT_KEYWORDS[name]) {
      if (hay.includes(w) && w.length > extraBestLen) {
        extraBestLen = w.length;
        extraBest = name;
      }
    }
  }
  return extraBest || '未归类';
}
for (const h of history) {
  h.projectRaw = h.project || '';
  h.project = canonicalProject(h);
}

// ---- 项目看板：从台账.md 解析每张 Pxxx 项目卡 ----
function parseLedgerProjects(ledgerRaw) {
  const out = [];
  const blocks = ledgerRaw.split(/^### /m).slice(1);
  for (const block of blocks) {
    const lines = block.split(/\r?\n/);
    const heading = lines[0].trim();
    if (/模板|项目名（/.test(heading)) continue;
    const idMatch = /^(P\d+)\s*·\s*(.+)$/.exec(heading);
    if (!idMatch) continue;
    const id = idMatch[1];
    const name = idMatch[2].trim();
    const fields = { where: [], next: [], risk: [], recent: [] };
    let priority = '';
    let status = '';
    let updated = '';
    let realDir = '';
    for (const line of lines.slice(1)) {
      if (/^##\s/.test(line)) break;
      let m;
      if ((m = /^[-*]\s*优先级[：:]\s*(.*)$/.exec(line))) {
        const rest = m[1];
        const p = rest.split(/[｜|]/)[0].trim();
        if (p) priority = p.replace(/[：:].*$/, '').trim();
        const st = /状态[：:]\s*([^｜|]*)/.exec(rest);
        if (st) status = st[1].trim();
        const up = /更新[：:]\s*([0-9]{4}-[0-9]{2}-[0-9]{2})/.exec(rest);
        if (up) updated = up[1];
      } else if ((m = /^[-*]\s*真实目录[：:]\s*(.*)$/.exec(line))) {
        realDir = m[1].trim();
        const up2 = /更新[：:]\s*([0-9]{4}-[0-9]{2}-[0-9]{2})/.exec(line);
        if (up2 && !updated) updated = up2[1];
      } else if ((m = /^[-*]\s*停在哪[^：:]*[：:]\s*(.*)$/.exec(line))) {
        fields.where.push(m[1].trim());
      } else if ((m = /^[-*]\s*下一步[^：:]*[：:]\s*(.*)$/.exec(line))) {
        fields.next.push(m[1].trim());
      } else if ((m = /^[-*]\s*风险[^：:]*[：:]\s*(.*)$/.exec(line))) {
        fields.risk.push(m[1].trim());
      } else if ((m = /^[-*]\s*近期记录[：:]\s*(.*)$/.exec(line))) {
        fields.recent.push(m[1].trim());
      }
    }
    out.push({
      id,
      name,
      priority,
      status,
      updated,
      realDir,
      where: fields.where.join(' ').trim(),
      next: fields.next.join(' ').trim(),
      risk: fields.risk.join(' ').trim(),
      recent: fields.recent.join(' ').trim()
    });
  }
  return out;
}

let projects = [];
try {
  const ledgerFile = path.join(HARNESS_ROOT, '台账.md');
  projects = parseLedgerProjects(fs.readFileSync(ledgerFile, 'utf8'));
} catch (e) {}

for (const p of projects) {
  const page = projectPages.find(n => n.title === p.name) ||
    projectPages.find(n => n.title.includes(p.name) || p.name.includes(n.title));
  if (page) {
    p.noteTitle = page.title;
    p.notePath = page.path;
  }
}

function reviewHasContent(md) {
  for (const line of md.split(/\r?\n/)) {
    const t = line.trim();
    if (!t || /^#/.test(t) || /^>/.test(t) || /^---/.test(t)) continue;
    const m = /^-\s*(做了什么|我确认了什么|我纠正了什么|错题落位|明天动作)[：:]\s*(.*)$/.exec(t);
    if (m) {
      if (m[2].trim()) return true;
      continue;
    }
    return true;
  }
  return false;
}

const vaultNotes = notes.filter(n => n.source === 'vault');
const personal = {
  finished: vaultNotes.filter(n => n.category === '07-成品库' && n.size > 0).length,
  ideas: vaultNotes.filter(n => n.category === '00-灵感库' && n.size > 0).length,
  reviews: vaultNotes.filter(n => n.category === '04-复盘' && !/索引/.test(n.title) && reviewHasContent(n.markdown)).length,
  external: vaultNotes.filter(n => n.category === '08-外部资料' && n.size > 0).length,
  personalSkills: vaultNotes.filter(n => n.category === '03-技能' && !/索引/.test(n.title) && n.size > 0).length
};
const skillCards = notes.filter(n => n.type === 'skill' && !/(索引|小抄)/.test(n.title)).length;
const externalPending = vaultNotes.filter(n =>
  n.category === '08-外部资料' &&
  /状态[：:]\s*已读/.test(n.markdown)
).length;

let weeks = { file: '', entries: 0, distilled: false, lastDistill: '' };
try {
  const weekFiles = inboxFiles
    .filter(f => /^\d{4}-\d{2}-第\d+周\.md$/.test(path.basename(f)))
    .sort((a, b) => path.basename(b).localeCompare(path.basename(a)));
  if (weekFiles.length) {
    const weekFile = weekFiles[0];
    const weekName = path.basename(weekFile);
    const distillFile = weekFile.replace(/\.md$/, '-distill.md');
    weeks = {
      file: weekName,
      entries: history.filter(h => h.sourcePath === 'my-harness/收件箱/' + weekName).length,
      distilled: fs.existsSync(distillFile),
      lastDistill: ''
    };
  }
  const distillFiles = inboxFiles.filter(f => f.endsWith('-distill.md'));
  let latest = 0;
  for (const f of distillFiles) {
    try {
      const t = fs.statSync(f).mtimeMs;
      if (t > latest) latest = t;
    } catch (e) {}
  }
  if (latest) weeks.lastDistill = new Date(latest).toISOString();
} catch (e) {}

// 统计信息
const stats = {
  notes: notes.length,
  allDocs: notes.length,
  skills: notes.filter(n => n.type === 'skill').length,
  skillCards,
  personal,
  weeks,
  externalPending,
  projects: projects.length,
  errorCards: errorCards.length,
  history: history.length,
  stale: notes.filter(n => n.staleDays > 90).length,
  datedHistory: history.filter(h => h.date).length
};

const generatedAt = new Date().toISOString();
const payload = {
  generatedAt,
  vaultRoot,
  harnessRoot: HARNESS_ROOT,
  count: notes.length,
  notes,
  errorCards,
  history,
  projects,
  stats
};
fs.writeFileSync(output, 'window.KB_INDEX = ' + JSON.stringify(payload) + ';\n');

function noteLink(note) {
  if (note.source === 'harness') return '../my-harness/' + note.path.replace(/^my-harness\//, '');
  return '../' + note.path;
}

const wiki = [];
wiki.push('# 自动索引');
wiki.push('> 由 build-index.js 于 ' + generatedAt + ' 自动生成，勿手改。');
wiki.push('');
wiki.push('## 概览');
wiki.push('- 知识条目数：' + notes.length);
wiki.push('- 错误卡数：' + errorCards.length);
wiki.push('- 历史数：' + history.length);
wiki.push('- 过期(>90天)条数：' + notes.filter(n => n.staleDays > 90).length);
wiki.push('');
wiki.push('## 按类型');
for (const t of ['knowledge', 'skill', 'idea', 'wiki']) {
  wiki.push('### ' + t);
  const group = notes.filter(n => n.type === t);
  for (const n of group) wiki.push('- [' + n.title + '](<' + noteLink(n) + '>)');
  if (!group.length) wiki.push('- 无');
}
wiki.push('');
wiki.push('## 过期清单（>90天）');
const stale = notes.filter(n => n.staleDays > 90);
for (const n of stale) wiki.push('- ' + n.title + '（' + n.staleDays + ' 天）');
if (!stale.length) wiki.push('- 无');
wiki.push('');

try {
  fs.mkdirSync(path.dirname(wikiFile), { recursive: true });
  fs.writeFileSync(wikiFile, wiki.join('\n'));
} catch (e) {}
