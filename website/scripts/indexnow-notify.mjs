#!/usr/bin/env node
/**
 * IndexNow change detector and notifier for https://mos.caldis.me/.
 *
 * Computes ONLY added, updated, or deleted page URLs by combining:
 *   1. Sitemap diff (previous live sitemap.xml vs newly built sitemap.xml)
 *      -> detects added and deleted URLs.
 *   2. Git changed-file mapping (content/kb/*.mdx, app/*page.tsx, etc.)
 *      -> detects in-place content updates whose URLs stayed the same.
 *
 * Never bulk-submits unchanged URLs.
 */
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const INDEXNOW_HOST = "mos.caldis.me";
export const SITE_ORIGIN = `https://${INDEXNOW_HOST}`;
export const INDEXNOW_KEY = "36395c93f1f9441089fd8d37b0935dbe";
export const INDEXNOW_KEY_LOCATION = `${SITE_ORIGIN}/${INDEXNOW_KEY}.txt`;
export const INDEXNOW_ENDPOINT = "https://api.indexnow.org/indexnow";

export function parseSitemapUrls(xml) {
  if (!xml) return [];
  const urls = new Set();
  const re = /<loc>\s*([^<\s]+)\s*<\/loc>/gi;
  for (const match of xml.matchAll(re)) {
    const url = match[1].trim();
    if (url.startsWith(`${SITE_ORIGIN}/`)) {
      urls.add(url);
    }
  }
  return [...urls];
}

export function mapChangedFileToUrls(filePath, { knownSitemapUrls = new Set() } = {}) {
  const normalized = filePath.replace(/\\/g, "/").replace(/^\.\//, "");
  const out = [];

  // Knowledge base articles: website/content/kb/<path>.mdx or .zh.mdx
  if (normalized.startsWith("website/content/kb/") && normalized.endsWith(".mdx")) {
    const rel = normalized.slice("website/content/kb/".length);
    const isZh = rel.endsWith(".zh.mdx");
    const lang = isZh ? "zh" : "en";
    const withoutExt = isZh ? rel.slice(0, -".zh.mdx".length) : rel.slice(0, -".mdx".length);
    const slug = withoutExt === "index"
      ? ""
      : withoutExt.endsWith("/index")
        ? withoutExt.slice(0, -"/index".length)
        : withoutExt;
    out.push(slug ? `${SITE_ORIGIN}/kb/${lang}/${slug}/` : `${SITE_ORIGIN}/kb/${lang}/`);
    return out;
  }

  // Top-level static app routes: website/app/<route>/page.tsx
  const routeMatch = normalized.match(/^website\/app\/([^/[\]]+)\/page\.tsx$/);
  if (routeMatch) {
    const segment = routeMatch[1];
    if (segment !== "kb") {
      out.push(`${SITE_ORIGIN}/${segment}/`);
    }
    return out;
  }

  // Homepage-specific files
  if (
    normalized === "website/app/page.tsx" ||
    normalized === "website/app/home-client.tsx" ||
    normalized === "website/app/site.ts" ||
    normalized.startsWith("website/app/i18n/")
  ) {
    out.push(`${SITE_ORIGIN}/`);
    return out;
  }

  // Public files only if explicitly listed in sitemap
  if (normalized.startsWith("website/public/")) {
    const rel = normalized.slice("website/public/".length);
    const candidate = `${SITE_ORIGIN}/${rel}`;
    if (knownSitemapUrls.has(candidate)) {
      out.push(candidate);
    }
    return out;
  }

  return out;
}

export function computeChangedUrls({
  prevSitemapXml = "",
  nextSitemapXml = "",
  changedFiles = [],
  eventName = "push",
} = {}) {
  const prevUrls = new Set(parseSitemapUrls(prevSitemapXml));
  const nextUrls = new Set(parseSitemapUrls(nextSitemapXml));
  const changed = new Set();

  // Added URLs (in next, not in prev)
  if (prevUrls.size > 0) {
    for (const url of nextUrls) {
      if (!prevUrls.has(url)) changed.add(url);
    }
    // Deleted URLs (in prev, not in next)
    for (const url of prevUrls) {
      if (!nextUrls.has(url)) changed.add(url);
    }
  }

  // Updated URLs from changed source files
  for (const file of changedFiles) {
    for (const url of mapChangedFileToUrls(file, { knownSitemapUrls: nextUrls })) {
      // The public sitemap excludes unreleased guides. Its diff above also covers removals.
      if (url.startsWith(`${SITE_ORIGIN}/kb/`) && !nextUrls.has(url)) continue;
      changed.add(url);
    }
  }

  // New GitHub Release updates homepage version display
  if (eventName === "release") {
    changed.add(`${SITE_ORIGIN}/`);
  }

  return [...changed].sort().slice(0, 10000);
}

export function buildIndexNowPayload(urlList) {
  return {
    host: INDEXNOW_HOST,
    key: INDEXNOW_KEY,
    keyLocation: INDEXNOW_KEY_LOCATION,
    urlList,
  };
}

export async function submitIndexNow(urlList, { fetchImpl = fetch } = {}) {
  if (!urlList.length) {
    return { skipped: true, status: 0, body: "" };
  }
  const payload = buildIndexNowPayload(urlList);
  const response = await fetchImpl(INDEXNOW_ENDPOINT, {
    method: "POST",
    headers: { "Content-Type": "application/json; charset=utf-8" },
    body: JSON.stringify(payload),
  });
  const body = await response.text();
  return { skipped: false, status: response.status, ok: response.ok, body, payload };
}

function getGitChangedFiles(beforeSha, afterSha) {
  if (!beforeSha || /^0+$/.test(beforeSha) || !afterSha) return [];
  try {
    const out = execFileSync("git", ["diff", "--name-only", `${beforeSha}..${afterSha}`], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    return out
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean);
  } catch {
    return [];
  }
}

function parseArgs(argv) {
  const args = {
    computeOnly: false,
    submit: false,
    prevSitemap: "",
    nextSitemap: "",
    before: "",
    after: "",
    event: "push",
    urls: [],
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--compute-only") args.computeOnly = true;
    else if (a === "--submit") args.submit = true;
    else if (a === "--prev-sitemap") args.prevSitemap = argv[++i] ?? "";
    else if (a === "--next-sitemap") args.nextSitemap = argv[++i] ?? "";
    else if (a === "--before") args.before = argv[++i] ?? "";
    else if (a === "--after") args.after = argv[++i] ?? "";
    else if (a === "--event") args.event = argv[++i] ?? "push";
    else if (a === "--urls") {
      const raw = argv[++i] ?? "";
      args.urls.push(
        ...raw
          .split(",")
          .map((u) => u.trim())
          .filter((u) => u.startsWith(`${SITE_ORIGIN}/`)),
      );
    }
  }
  return args;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  let urlList = args.urls;

  if (!urlList.length) {
    const prevSitemapXml =
      args.prevSitemap && existsSync(args.prevSitemap)
        ? readFileSync(args.prevSitemap, "utf8")
        : "";
    const nextSitemapXml =
      args.nextSitemap && existsSync(args.nextSitemap)
        ? readFileSync(args.nextSitemap, "utf8")
        : "";
    const changedFiles = getGitChangedFiles(args.before, args.after);
    urlList = computeChangedUrls({
      prevSitemapXml,
      nextSitemapXml,
      changedFiles,
      eventName: args.event,
    });
  }

  if (args.computeOnly) {
    process.stdout.write(`${JSON.stringify(urlList)}\n`);
    return;
  }

  if (args.submit) {
    if (!urlList.length) {
      console.log("[indexnow] No added, updated, or deleted page URLs to submit.");
      return;
    }
    const result = await submitIndexNow(urlList);
    console.log(
      `[indexnow] POST ${INDEXNOW_ENDPOINT} -> HTTP ${result.status} (${urlList.length} URL(s))`,
    );
    for (const url of urlList) console.log(`  - ${url}`);
    if (result.body) console.log(`[indexnow] Response body: ${result.body}`);
    if (!result.ok) {
      process.exitCode = 1;
    }
    return;
  }

  process.stdout.write(`${JSON.stringify(urlList, null, 2)}\n`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch((error) => {
    console.error("[indexnow] Failed:", error);
    process.exitCode = 1;
  });
}
