import { readdirSync } from "node:fs";
import { join } from "node:path";

// 构建时读取仓库根的 release/release-notes/ (prepare-pages-artifact 会把同一
// 目录原样部署到 /release-notes/), KB 只渲染版本列表, 不复制正文 — 单一信源.

export interface ReleaseNoteEntry {
  version: string;
  href: string;
}

export function getReleaseNotes(locale: "en" | "zh"): ReleaseNoteEntry[] {
  const dir = join(process.cwd(), "..", "release", "release-notes");
  const suffix = `.${locale}.html`;
  let files: string[] = [];
  try {
    files = readdirSync(dir);
  } catch {
    // 目录缺失时静默为空 (verify-kb / prepare-pages-artifact 会兜底报错)
    return [];
  }
  return files
    .filter((file) => file.endsWith(suffix) && !file.startsWith("beta."))
    .map((file) => ({
      version: file.slice(0, -suffix.length),
      href: `/release-notes/${file}`,
    }))
    .sort((a, b) => b.version.localeCompare(a.version, "en", { numeric: true }));
}
