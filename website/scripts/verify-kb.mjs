// Knowledge Base 结构守门 (npm run check:kb; 亦为 build 前置 → Pages 部署门):
// 1. en/zh 硬平价: 每个 X.mdx 必有 X.zh.mdx, 反之亦然
// 2. 每个内容目录有 meta.json + meta.zh.json, pages 条目均可解析
// 3. lib/kb/cli-schema.json 可解析且含 settings/commands
//    (快照新鲜度由 MosTests/CLIKnowledgeSyncTests 守卫)
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const websiteDir = join(fileURLToPath(import.meta.url), "..", "..");
const kbDir = join(websiteDir, "content", "kb");

const problems = [];

function walk(dir, relative = "") {
  const entries = readdirSync(dir);
  const files = entries.filter((entry) => statSync(join(dir, entry)).isFile());
  const dirs = entries.filter((entry) => statSync(join(dir, entry)).isDirectory());

  // en/zh 平价
  for (const file of files) {
    if (file.endsWith(".zh.mdx")) {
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
      for (const page of meta.pages) {
        if (typeof page !== "string" || page.startsWith("...") || page.startsWith("[")) continue;
        const resolvable =
          files.includes(`${page}.mdx`) || dirs.includes(page) || page === "index";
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
let validSettingKeys = new Set();
try {
  const schema = JSON.parse(readFileSync(schemaPath, "utf8"));
  if (!Array.isArray(schema.settings) || schema.settings.length === 0) {
    problems.push("lib/kb/cli-schema.json: settings missing or empty");
  } else {
    validSettingKeys = new Set(schema.settings.map((item) => item.keyPath));
  }
  if (!Array.isArray(schema.commands) || schema.commands.length === 0) {
    problems.push("lib/kb/cli-schema.json: commands missing or empty");
  }
} catch (error) {
  problems.push(`lib/kb/cli-schema.json: ${error.message} (run scripts/kb/sync-cli-schema.sh)`);
}

// 推荐预设快照校验 (键名与 cli-schema.json 对账 + public/kb/presets.json 字节同步)
const presetsSourcePath = join(websiteDir, "lib", "kb", "presets.json");
const presetsPublicPath = join(websiteDir, "public", "kb", "presets.json");
try {
  const rawSource = readFileSync(presetsSourcePath, "utf8");
  const presets = JSON.parse(rawSource);
  if (!Array.isArray(presets.feelPresets) || presets.feelPresets.length === 0) {
    problems.push("lib/kb/presets.json: feelPresets array is required and non-empty");
  } else {
    const allPresets = [
      ...presets.feelPresets,
      ...(Array.isArray(presets.appPresets) ? presets.appPresets : []),
    ];
    for (const preset of allPresets) {
      for (const key of Object.keys(preset.apply ?? {})) {
        if (validSettingKeys.size > 0 && !validSettingKeys.has(key)) {
          problems.push(`lib/kb/presets.json: preset "${preset.id}" references unknown CLI key "${key}"`);
        }
      }
    }
  }
  if (!existsSync(presetsPublicPath)) {
    problems.push("public/kb/presets.json: missing (copy from lib/kb/presets.json)");
  } else if (readFileSync(presetsPublicPath, "utf8") !== rawSource) {
    problems.push("public/kb/presets.json: out of sync with lib/kb/presets.json");
  }
} catch (error) {
  problems.push(`lib/kb/presets.json: ${error.message}`);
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
