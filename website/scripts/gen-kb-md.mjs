// KB markdown 镜像生成器 (build 内 next build 之后运行, 零依赖).
// 面向 SEO 与 AI agent 的可检索性:
//   out/kb/<lang>[/<slug>].md   每页的纯 Markdown 镜像 (页面 URL 去尾斜杠 + .md)
//   out/kb/llms.txt             全页清单 (标题 + .md 链接, en/zh 分节)
//   out/llms-full.txt           追加英文 KB 全文 (public 静态文件为基底)
// 转换规则: 去 frontmatter/import, <CLISchemaReference /> 由 cli-schema.json
// 生成表格, <Callout> 转 blockquote, 其余 Markdown 原样保留.
import { readFileSync, writeFileSync, readdirSync, statSync, mkdirSync, existsSync, appendFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = dirname(fileURLToPath(import.meta.url));
const websiteDir = resolve(scriptDir, "..");
const contentDir = join(websiteDir, ".kb-public");
const outDir = join(websiteDir, "out");
const schemaPath = join(websiteDir, "lib", "kb", "cli-schema.json");

function die(message) {
  console.error(`Error: ${message}`);
  process.exit(1);
}

if (!existsSync(outDir)) {
  die(`Missing Next export output directory: ${outDir} (run next build first)`);
}

const cnamePath = join(websiteDir, "CNAME");
const siteOrigin = existsSync(cnamePath)
  ? `https://${readFileSync(cnamePath, "utf8").trim()}`
  : "https://mos.caldis.me";

// ---------- 内容收集 ----------

function walk(dir) {
  const files = [];
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    if (statSync(full).isDirectory()) files.push(...walk(full));
    else if (name.endsWith(".mdx")) files.push(full);
  }
  return files;
}

function parseFrontmatter(source) {
  const match = source.match(/^---\n([\s\S]*?)\n---\n/);
  if (!match) return { data: {}, body: source };
  const data = {};
  for (const line of match[1].split("\n")) {
    const kv = line.match(/^(\w+):\s*(.*)$/);
    if (kv) data[kv[1]] = kv[2].replace(/^["']|["']$/g, "");
  }
  return { data, body: source.slice(match[0].length) };
}

// ---------- CLI schema → Markdown 表格 ----------

function schemaMarkdown() {
  const schema = JSON.parse(readFileSync(schemaPath, "utf8"));
  // GFM 表格单元格内的 | 必须转义 (usage 里的 a|b 形式)
  const cell = (value) => String(value).replaceAll("|", "\\|");
  const lines = [];
  lines.push(`CLI protocol version: ${schema.protocolVersion}`);
  lines.push("");
  lines.push("## Commands");
  lines.push("");
  lines.push("| Command | Usage | Summary |");
  lines.push("| --- | --- | --- |");
  for (const command of schema.commands) {
    lines.push(`| ${command.name} | \`${cell(command.usage)}\` | ${cell(command.summary)} |`);
  }
  lines.push("");
  lines.push("## Settings");
  lines.push("");
  lines.push("| Key | Type | Scope | Range | Default | Description |");
  lines.push("| --- | --- | --- | --- | --- | --- |");
  for (const setting of schema.settings) {
    const kind = setting.kind + (setting.nullable ? "?" : "");
    const range = setting.range ? `${setting.range.min}–${setting.range.max}` : "";
    const fallback = JSON.stringify(setting.default);
    lines.push(`| \`${setting.keyPath}\` | ${kind} | ${setting.scope} | ${range} | \`${cell(fallback)}\` | ${cell(setting.help)} |`);
  }
  return lines.join("\n");
}

// ---------- 图表组件 → 纯文本图示 (供 .md 镜像与 llms-full.txt 使用) ----------

function diagramMarkdown(name, lang) {
  const zh = lang === "zh";
  if (name === "ScrollPipelineDiagram") {
    return zh
      ? [
          "```text",
          "标准路径: 滚动输入源 -> Annotated Session Tap (附带目标 PID) -> 设备分流与分应用规则",
          "            ├─ 触控板 / Magic Mouse / 远程已平滑 -> 原生原样放行",
          "            └─ 鼠标滚轮 -> 缓冲 · CVDisplayLink 逐帧 Lerp · 峰值滤波 -> CGEventPostToPid 定向投递",
          "按需适配器 (如 iPhone 镜像): Session Tap 窗口闸门 -> 复用插值核心 -> CoreHID 虚拟触控板 Phased 输出",
          "```",
        ].join("\n")
      : [
          "```text",
          "Standard path: Scroll Input -> Annotated Session Tap (target PID) -> Device Gate & App Policy",
          "                 ├─ Trackpad / Magic Mouse / Remote smoothed -> Native passthrough",
          "                 └─ Mouse wheel -> Buffer · CVDisplayLink Lerp · Peak filter -> CGEventPostToPid",
          "On-demand adapter (e.g. iPhone Mirroring): Session Tap Gate -> Shared Lerp Core -> CoreHID Virtual Trackpad Sink",
          "```",
        ].join("\n");
  }
  if (name === "DeviceRoutingDiagram") {
    return zh
      ? [
          "```text",
          "1. 含 Mos 合成标记? -> 是: 立即跳过 (防循环) | 否 -> 2",
          "2. 触控板阶段/计数 ≠ 0 且非罗技后台进程? -> 是: 原样放行 (触控板/Magic Mouse) | 否 -> 3",
          "3. 远程桌面来源且 isContinuous=1? -> 是: 原样放行 (防双重平滑) | 否 -> 进入鼠标处理管线",
          "```",
        ].join("\n")
      : [
          "```text",
          "1. Mos synthetic marker? -> Yes: bypass (prevent loop) | No -> 2",
          "2. Trackpad phase/count != 0 and not Logi daemon? -> Yes: native passthrough | No -> 3",
          "3. Remote desktop source with isContinuous=1? -> Yes: pass through (avoid double smoothing) | No -> Mouse pipeline",
          "```",
        ].join("\n");
  }
  if (name === "LerpCurveDiagram") {
    return zh
      ? "> 图示：每帧滚动位移曲线 —— 原始滚轮在 5–10Hz 下呈离散脉冲；Mos 同步 60/120Hz 刷新率做 Lerp + 峰值滤波，起步柔和、同向滚轮可在滑行中无缝累加、反向时立刻清空缓冲并跨过零轴切入负区间。"
      : "> Diagram: Per-frame scroll delta — raw wheel input fires discrete 5–10Hz impulses; Mos runs display-synced 60/120Hz Lerp + peak filtering for a soft onset, seamless mid-flight stacking, and an immediate zero-crossing into the negative zone on reversal.";
  }
  return "";
}

// ---------- MDX → Markdown ----------

function transform(body, lang) {
  let text = body
    // 剔除 MDX 注释 (例如暂隐藏的未发布 CLI 区块)
    .replace(/\{\/\*[\s\S]*?\*\/\}/g, "")
    .replace(/^import .*$/gm, "")
    .replace(/<SceneIcon\b[^>]*\/>/g, "")
    .replace(/<CLISchemaReference[^>]*\/>/g, () => schemaMarkdown())
    .replace(/<(ScrollPipelineDiagram|DeviceRoutingDiagram|LerpCurveDiagram)[^>]*\/>/g, (_, name) =>
      diagramMarkdown(name, lang),
    )
    // 单行 <Callout>text</Callout>
    .replace(/<Callout[^>]*>([^\n<]*)<\/Callout>/g, "> $1");
  // 多行 Callout → blockquote
  const lines = [];
  let inCallout = false;
  for (const line of text.split("\n")) {
    if (/^\s*<Callout[^>]*>\s*$/.test(line)) {
      inCallout = true;
      continue;
    }
    if (/^\s*<\/Callout>\s*$/.test(line)) {
      inCallout = false;
      continue;
    }
    if (inCallout) {
      lines.push(line.trim().length === 0 ? ">" : "> " + line.replace(/^\s{2}/, ""));
    } else {
      lines.push(line);
    }
  }
  return lines
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

// ---------- 生成 ----------

const pages = [];
for (const file of walk(contentDir)) {
  if (file.endsWith("meta.json")) continue;
  const relative = file.slice(contentDir.length + 1);
  const lang = relative.endsWith(".zh.mdx") ? "zh" : "en";
  const stem = relative.replace(/\.zh\.mdx$/, "").replace(/\.mdx$/, "");
  const slugs = stem.split("/").filter((part) => part !== "index");
  const { data, body } = parseFrontmatter(readFileSync(file, "utf8"));
  const url = `/kb/${[lang, ...slugs].join("/")}`;
  const markdown = `# ${data.title ?? slugs.join("/")}\n\n${data.description ? data.description + "\n\n" : ""}${transform(body, lang)}\n`;
  const target = join(outDir, ...`kb/${[lang, ...slugs].join("/")}`.split("/")) + ".md";
  mkdirSync(dirname(target), { recursive: true });
  writeFileSync(target, markdown);
  pages.push({ lang, url, mdUrl: `${url}.md`, title: data.title ?? stem, description: data.description ?? "", markdown });
}

pages.sort((a, b) => a.url.localeCompare(b.url));

// out/kb/llms.txt: 全页清单
const listing = [];
listing.push("# Mos Knowledge Base");
listing.push("");
listing.push(`End-user documentation for Mos. HTML pages live under ${siteOrigin}/kb/;`);
listing.push("every page below has a plain-Markdown mirror at the listed .md URL.");
for (const [lang, heading] of [["en", "English"], ["zh", "中文"]]) {
  listing.push("");
  listing.push(`## ${heading}`);
  listing.push("");
  for (const page of pages.filter((p) => p.lang === lang)) {
    const suffix = page.description ? ` — ${page.description}` : "";
    listing.push(`- [${page.title}](${siteOrigin}${page.mdUrl})${suffix}`);
  }
}
listing.push("");
writeFileSync(join(outDir, "kb", "llms.txt"), listing.join("\n"));

// out/llms.txt: 追加 KB 分节指针 (public 静态文件为基底; 标记守卫保证重复运行幂等)
const llmsPath = join(outDir, "llms.txt");
if (existsSync(llmsPath) && !readFileSync(llmsPath, "utf8").includes("## Knowledge base")) {
  const kbSection = [
    "",
    "## Knowledge base",
    "",
    `- [Knowledge base context](${siteOrigin}/kb/llms.txt)`,
    ...pages
      .filter((page) => page.lang === "en")
      .map((page) => `- [${page.title}](${siteOrigin}${page.mdUrl})`),
    "",
  ].join("\n");
  appendFileSync(llmsPath, kbSection);
}

// out/llms-full.txt: 追加英文 KB 全文 (同样幂等)
const llmsFullPath = join(outDir, "llms-full.txt");
if (existsSync(llmsFullPath) && !readFileSync(llmsFullPath, "utf8").includes("## Knowledge base (English, full text)")) {
  if (!pages.some((page) => page.url === "/kb/en/cli")) {
    const intro = readFileSync(llmsFullPath, "utf8");
    writeFileSync(llmsFullPath, intro.replace(", setup notes and the CLI reference", " and setup notes"));
  }
  const sections = pages
    .filter((page) => page.lang === "en")
    .map((page) => `---\n\nSource: ${siteOrigin}${page.url}/\n\n${page.markdown.trim()}`);
  appendFileSync(
    llmsFullPath,
    `\n## Knowledge base (English, full text)\n\n${sections.join("\n\n")}\n`,
  );
}

console.log(`[gen-kb-md] wrote ${pages.length} markdown mirrors + kb/llms.txt`);
