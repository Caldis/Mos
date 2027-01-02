// Knowledge Base 结构守门 (npm run check:kb; 亦为 build 前置 → Pages 部署门):
// 1. en/zh 硬平价: 每个 X.mdx 必有 X.zh.mdx, 反之亦然
// 2. 每个内容目录有 meta.json + meta.zh.json, pages 条目均可解析
// 3. lib/kb/cli-schema.json 可解析且含 settings/commands
//    (快照新鲜度由 MosTests/CLIKnowledgeSyncTests 守卫)
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, sep } from "node:path";
import { fileURLToPath } from "node:url";

const websiteDir = join(fileURLToPath(import.meta.url), "..", "..");
const kbDir = join(websiteDir, "content", "kb");

const problems = [];

// 中文段落硬折行在 CommonMark 中会被渲染成多余的半角空格 (如 "仅对 列表"), 守门防回归
const CJK_CHAR = /[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]/;
function checkZhSoftWraps(filePath, relative) {
  const lines = readFileSync(filePath, "utf8").split("\n");
  let inFrontmatter = false;
  let inFence = false;
  for (let i = 0; i < lines.length - 1; i++) {
    const a = lines[i];
    const b = lines[i + 1];
    if (i === 0 && a.trim() === "---") { inFrontmatter = true; continue; }
    if (inFrontmatter) { if (a.trim() === "---") inFrontmatter = false; continue; }
    if (/^\s*```/.test(a)) { inFence = !inFence; continue; }
    if (inFence) continue;
    if (!a.trim() || !b.trim()) continue;
    if (/^\s*(?:#|\||<|\{\/\*|\*\/\}|>|import )/.test(a)) continue;
    if (/^\s*(?:#|[-*+]\s|\d+\.\s|\||<|\{\/\*|\*\/\}|>|```)/.test(b)) continue;
    const prevEnd = a.trimEnd().slice(-1);
    const nextStart = b.trimStart().slice(0, 1);
    if (CJK_CHAR.test(prevEnd) && CJK_CHAR.test(nextStart)) {
      problems.push(`${relative}:${i + 1}: soft line break between CJK characters renders an unintended space ("${a.trimEnd().slice(-8)} ↵ ${b.trimStart().slice(0, 8)}")`);
    }
  }
}

function walk(dir, relative = "") {
  const entries = readdirSync(dir);
  const files = entries.filter((entry) => statSync(join(dir, entry)).isFile());
  const dirs = entries.filter((entry) => statSync(join(dir, entry)).isDirectory());

  // en/zh 平价
  for (const file of files) {
    if (file.endsWith(".zh.mdx")) {
      checkZhSoftWraps(join(dir, file), join(relative, file));
      const base = file.replace(/\.zh\.mdx$/, ".mdx");
      if (!files.includes(base)) {
        problems.push(`${join(relative, file)}: missing English sibling ${base}`);
      }
    } else if (file.endsWith(".mdx")) {
      const zh = file.replace(/\.mdx$/, ".zh.mdx");
      if (!files.includes(zh)) {
        problems.push(`${join(relative, file)}: missing Chinese sibling ${zh}`);
      }
    }
  }

  // meta 完整性
  if (!files.includes("meta.json")) {
    problems.push(`${relative || "."}: missing meta.json`);
  } else {
    let meta;
    try {
      meta = JSON.parse(readFileSync(join(dir, "meta.json"), "utf8"));
    } catch (error) {
      problems.push(`${join(relative, "meta.json")}: invalid JSON (${error.message})`);
    }
    if (meta && Array.isArray(meta.pages)) {
      for (const page of [meta.pagesIndex, ...meta.pages]) {
        if (typeof page !== "string" || page.startsWith("...") || page.startsWith("[")) continue;
        // A sidebar child can reference a sibling page and keep its original URL.
        const target = join(dir, page + ".mdx");
        const resolvable =
          (target.startsWith(kbDir + sep) && existsSync(target)) || dirs.includes(page) || page === "index";
        if (!resolvable) {
          problems.push(`${join(relative, "meta.json")}: pages entry "${page}" resolves to nothing`);
        }
      }
    }
    // 子目录 (非根) 要求 zh meta 以保证侧栏标题双语
    if (relative && !files.includes("meta.zh.json")) {
      problems.push(`${relative}: missing meta.zh.json (localized section title)`);
    }
  }

  for (const child of dirs) walk(join(dir, child), join(relative, child));
}

if (!existsSync(kbDir)) {
  problems.push("content/kb does not exist");
} else {
  walk(kbDir);
}

// CLI schema 快照
const schemaPath = join(websiteDir, "lib", "kb", "cli-schema.json");
try {
  const schema = JSON.parse(readFileSync(schemaPath, "utf8"));
  if (!Array.isArray(schema.settings) || schema.settings.length === 0) {
    problems.push("lib/kb/cli-schema.json: settings missing or empty");
  }
  if (!Array.isArray(schema.commands) || schema.commands.length === 0) {
    problems.push("lib/kb/cli-schema.json: commands missing or empty");
  }
} catch (error) {
  problems.push(`lib/kb/cli-schema.json: ${error.message} (run scripts/kb/sync-cli-schema.sh)`);
}

if (problems.length > 0) {
  console.error("KB verification failed:");
  for (const problem of problems) console.error(`  - ${problem}`);
  console.error(
    "\nFix the content under website/content/kb (en/zh parity is mandatory)." +
    "\nSee .agents/skills/knowledge-sync/SKILL.md.",
  );
  process.exit(1);
}

console.log("KB verification passed");
