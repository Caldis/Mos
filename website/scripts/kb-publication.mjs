import { mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { fetchPublishedReleases } from "./filter-appcast.mjs";

const website = fileURLToPath(new URL("../", import.meta.url));
const gatedPages = new Set(["cli", "features/scroll-scenes", "tips/provisioning", "troubleshooting/ai-diagnostics"]);

export async function hasStableRelease(tags, fetchReleases = fetchPublishedReleases) {
  if (!tags.length) return false;
  const releases = await fetchReleases({ repo: process.env.GITHUB_REPOSITORY || "Caldis/Mos" });
  return tags.some((tag) => {
    const release = releases.get(tag);
    return release?.draft === false && release.prerelease === false && !!release.published_at;
  });
}

export function renderSections(text, released) {
  const result = text.replace(/\{\/\* cli-scenes \*\/\}([\s\S]*?)\{\/\* end-cli-scenes \*\/\}/g,
    (_, body) => released ? body : "");
  if (/\{\/\* (?:end-)?cli-scenes/.test(result)) throw new Error("Unpaired cli-scenes marker");
  return result;
}

export function stageKnowledgeBase(destination, released) {
  const source = join(website, "content/kb");
  rmSync(destination, { recursive: true, force: true });
  for (const path of readdirSync(source, { recursive: true })) {
    if (!/\.(mdx|json)$/.test(path)) continue;
    const slug = path.replace(/(\.zh)?\.mdx$/, "");
    if (!released && (path.startsWith("cli/") || gatedPages.has(slug))) continue;
    let text = readFileSync(join(source, path), "utf8");
    if (path.endsWith(".mdx")) {
      text = renderSections(text, released);
    } else if (!released) {
      const meta = JSON.parse(text);
      if (meta.pages) meta.pages = meta.pages.filter((page) => !gatedPages.has(join(dirname(path), page)));
      // A navigation-only folder falls back to its original page when all children are hidden.
      if (meta.pagesIndex && meta.pages?.length === 0) continue;
      text = JSON.stringify(meta);
    }
    const target = join(destination, path);
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, text);
  }
}
