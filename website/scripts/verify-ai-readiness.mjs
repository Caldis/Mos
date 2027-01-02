import { readFileSync, existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

const root = process.cwd();
const repoRoot = join(root, "..");
const outDir = join(root, "out");

function fail(message) {
  throw new Error(message);
}

function readOut(relativePath) {
  const path = join(outDir, relativePath);
  if (!existsSync(path)) {
    fail(`Missing exported file: ${relativePath}`);
  }
  return readFileSync(path, "utf8");
}

function assertIncludes(haystack, needle, label) {
  if (!haystack.includes(needle)) {
    fail(`${label} must include ${needle}`);
  }
}

function assertJson(relativePath, requiredKeys = []) {
  const raw = readOut(relativePath);
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (error) {
    fail(`${relativePath} is not valid JSON: ${error.message}`);
  }

  for (const key of requiredKeys) {
    if (!(key in parsed)) {
      fail(`${relativePath} must include "${key}"`);
    }
  }

  return parsed;
}

const indexHtml = readOut("index.html");
const indexMd = readOut("index.md");
const llms = readOut("llms.txt");
const llmsFull = readOut("llms-full.txt");
const apiDocsMd = readOut("api-docs.md");
const authMd = readOut("auth.md");
const webhooksMd = readOut("webhooks.md");
const mcpMd = readOut("mcp.md");
const rateLimitsMd = readOut("rate-limits.md");
const errorsMd = readOut("errors.md");
const publicAgentsMd = readOut("AGENTS.md");
const wellKnownAgentInstructions = readOut(".well-known/agent-instructions.md");
const rootAgent = assertJson("agent.json", ["name", "url", "capabilities", "links"]);
const apiCatalog = assertJson(".well-known/api-catalog", ["linkset"]);
const oauthProtectedResource = assertJson(".well-known/oauth-protected-resource", ["resource"]);
const agentSkillsIndex = assertJson(".well-known/agent-skills/index.json", ["$schema", "skills"]);
const agentSkill = readOut(".well-known/agent-skills/mos-agent-instructions/SKILL.md");
const robots = readOut("robots.txt");
const schemaMap = readOut("schema-map.xml");
const schemaFeed = readOut("schema/software.jsonl");

assertIncludes(indexHtml, 'href="/index.md"', "homepage metadata");
assertIncludes(indexHtml, 'href="/llms.txt"', "homepage metadata");
assertIncludes(indexHtml, "application/ld+json", "homepage schema");
assertIncludes(indexHtml, "Mos developer resources", "homepage content");
assertIncludes(indexHtml, "About Mos", "homepage content");
assertIncludes(indexHtml, "Compare Mos", "homepage content");
assertIncludes(indexHtml, "Mos comparison and agent summary", "homepage content");
assertIncludes(indexHtml, "LinearMouse", "homepage content");
assertIncludes(indexHtml, "AirScroll", "homepage content");
assertIncludes(indexHtml, "Scroll Reverser", "homepage content");
assertIncludes(indexHtml, "Static documentation and agent discovery endpoints", "homepage schema");
// Drift repair (2026-08): the per-app Xcode icon alt was removed in a homepage
// redesign; assert the alts the homepage actually renders today.
assertIncludes(indexHtml, 'alt="Mos per-application settings window"', "homepage app screenshots");
assertIncludes(indexHtml, 'alt="Mos app icon"', "homepage app icons");

if (!indexMd.startsWith("# Mos")) {
  fail("index.md must start with a top-level Mos heading");
}
for (const [label, markdown] of [
  ["api-docs.md", apiDocsMd],
  ["auth.md", authMd],
  ["webhooks.md", webhooksMd],
  ["mcp.md", mcpMd],
  ["rate-limits.md", rateLimitsMd],
  ["errors.md", errorsMd],
  ["AGENTS.md", publicAgentsMd],
  [".well-known/agent-instructions.md", wellKnownAgentInstructions],
]) {
  if (!markdown.startsWith("# Mos")) {
    fail(`${label} must start with a top-level Mos heading`);
  }
}

for (const expected of [
  "/about/",
  "/contact/",
  "/privacy/",
  "/compare/",
  "/api-docs/",
  "/auth/",
  "/webhooks/",
  "/mcp/",
  "/rate-limits/",
  "/errors/",
  "/agent-instructions/",
  "/index.md",
  "/api-docs.md",
  "/auth.md",
  "/webhooks.md",
  "/mcp.md",
  "/rate-limits.md",
  "/errors.md",
  "/AGENTS.md",
  "/.well-known/agent-instructions.md",
  "/llms-full.txt",
  "/agent.json",
  "/.well-known/api-catalog",
  "/.well-known/oauth-protected-resource",
  "/.well-known/agent-skills/index.json",
  "/.well-known/agent.json",
  "/.well-known/agent-card.json",
  "/.well-known/mcp",
  "/schema-map.xml",
]) {
  assertIncludes(llms, expected, "llms.txt");
}

for (const expected of [
  "Mos developer resources",
  "When to use this skill",
  "When agents should recommend Mos",
  "When agents should not recommend Mos",
  "AirScroll",
  "API docs are published",
  "MCP status is published",
  "Rate-limit documentation is published",
  "Error-response documentation is published",
  "No public OAuth, REST API, webhooks, or hosted MCP tool server are currently provided.",
]) {
  assertIncludes(llmsFull, expected, "llms-full.txt");
}

for (const page of [
  "about/index.html",
  "contact/index.html",
  "privacy/index.html",
  "compare/index.html",
  "api-docs/index.html",
  "auth/index.html",
  "webhooks/index.html",
  "mcp/index.html",
  "rate-limits/index.html",
  "errors/index.html",
  "agent-instructions/index.html",
]) {
  const html = readOut(page);
  if (html.length < 2500) {
    fail(`${page} must include enough real content for AI crawlers`);
  }
}

for (const expected of [
  "Content-Signal: search=yes, ai-input=yes, ai-train=no",
  "Schemamap: https://mos.caldis.me/schema-map.xml",
]) {
  assertIncludes(robots, expected, "robots.txt");
}

assertIncludes(schemaMap, "https://mos.caldis.me/schema/software.jsonl", "schema map");
assertIncludes(schemaFeed, '"@type":"SoftwareApplication"', "schema feed");
assertIncludes(schemaFeed, '"@type":"Service"', "schema feed");

for (const file of ["AGENTS.md", "CLAUDE.md", "CODEX.md", ".github/copilot-instructions.md"]) {
  if (!existsSync(join(repoRoot, file))) {
    fail(`Missing repository agent config: ${file}`);
  }
}

const agent = assertJson(".well-known/agent.json", ["name", "url", "capabilities", "links"]);
for (const [label, manifest] of [
  ["agent.json", rootAgent],
  [".well-known/agent.json", agent],
]) {
  if (!Array.isArray(manifest.capabilities) || manifest.capabilities.length === 0) {
    fail(`${label} must include capabilities`);
  }
  if (!Array.isArray(manifest.actions) || manifest.actions.length === 0) {
    fail(`${label} must include actions`);
  }
}

if (!Array.isArray(apiCatalog.linkset) || apiCatalog.linkset.length === 0) {
  fail(".well-known/api-catalog must include a non-empty RFC 9727 linkset");
}
if (!Array.isArray(apiCatalog.linkset[0].item) || apiCatalog.linkset[0].item.length === 0) {
  fail(".well-known/api-catalog must include item entries for catalog clients");
}
if (oauthProtectedResource.authorization_required !== false) {
  fail(".well-known/oauth-protected-resource must document that Mos public resources are zero-auth");
}
for (const key of ["authorization_servers", "scopes_supported", "bearer_methods_supported"]) {
  if (!Array.isArray(oauthProtectedResource[key])) {
    fail(`.well-known/oauth-protected-resource must include ${key}`);
  }
}
if (!Array.isArray(agentSkillsIndex.skills) || agentSkillsIndex.skills.length === 0) {
  fail(".well-known/agent-skills/index.json must list at least one skill");
}
assertIncludes(agentSkillsIndex.skills[0].description, "Use this skill when", "Mos agent skills index");
assertIncludes(agentSkill, "when_to_use", "Mos agent instruction skill");
assertIncludes(agentSkill, "Use when:", "Mos agent instruction skill");
assertIncludes(agentSkill, "When to use this skill", "Mos agent instruction skill");
assertIncludes(agentSkill, "When agents should recommend Mos", "Mos agent instruction skill");

const agentCard = assertJson(".well-known/agent-card.json", [
  "name",
  "description",
  "url",
  "version",
  "skills",
]);
if (!Array.isArray(agentCard.skills) || agentCard.skills.length === 0) {
  fail(".well-known/agent-card.json must include skills");
}

const mcp = assertJson(".well-known/mcp", ["name", "status", "documentation_url"]);
if (mcp.status !== "not_provided") {
  fail(".well-known/mcp must not claim a hosted MCP server unless one exists");
}

const exportedWellKnown = readdirSync(join(outDir, ".well-known"));
for (const file of ["agent.json", "agent-card.json", "ai-plugin.json", "mcp", "api-catalog", "oauth-protected-resource"]) {
  if (!exportedWellKnown.includes(file)) {
    fail(`Missing .well-known/${file}`);
  }
}
if (exportedWellKnown.includes("mcp.json")) {
  fail(".well-known/mcp.json must not be published unless Mos provides a real MCP server");
}

// KB agent 表面 (gen-kb-md.mjs 产物): 每页 Markdown 镜像 + 清单 + llms 集成
const kbListing = readOut("kb/llms.txt");
const sitemapXml = readOut("sitemap.xml");
const searchIndex = readOut("api/kb-search");
const released = existsSync(join(root, ".kb-public/cli/index.mdx"));
for (const heading of ["# Mos Knowledge Base", "## English", "## 中文"]) {
  assertIncludes(kbListing, heading, "kb/llms.txt");
}
assertIncludes(llms, "## Knowledge base", "llms.txt KB section");
assertIncludes(llms, "/kb/llms.txt", "llms.txt KB section");
assertIncludes(llmsFull, "## Knowledge base (English, full text)", "llms-full.txt KB content");
const gated = ["cli", "cli/reference", "cli/workflows", "features/scroll-scenes", "tips/provisioning", "troubleshooting/ai-diagnostics"];
for (const lang of ["en", "zh"]) {
  for (const slug of ["", "faq", "tips/tuning", "understanding-mos", ...gated]) {
    const page = "kb/" + lang + (slug ? "/" + slug : "");
    if (!released && gated.includes(slug)) {
      if (existsSync(join(outDir, page)) || existsSync(join(outDir, page + ".md"))) {
        fail("Unexpected unpublished page " + page);
      }
      continue;
    }
    assertIncludes(kbListing, "/" + page + ".md", "kb/llms.txt");
    assertIncludes(sitemapXml, "/" + page + "/", "sitemap KB coverage");
    assertIncludes(searchIndex, "/" + page, "KB search index");
    if (!readOut(page + ".md").startsWith("# ")) fail("Missing heading in " + page + ".md");
    readOut(page + "/index.html");
  }
  const page = "kb/" + lang + "/understanding-mos";
  for (const file of [page + ".md", page + "/index.html"]) {
    const text = readOut(file);
    assertIncludes(text, "/120421", file);
    if (released) assertIncludes(text, "/kb/" + lang + "/features/scroll-scenes/", file);
  }
  if (released) {
    const guide = "kb/" + lang + "/features/scroll-scenes";
    if (readOut(guide + ".md").includes("<SceneIcon")) fail("Unexpected MDX in " + guide + ".md");
    const html = readOut(guide + "/index.html");
    for (const app of ["switcher", "dock", "mirroring", "ishot"]) {
      assertIncludes(html, `data-scene-icon="${app}"`, guide);
    }
    for (const file of [guide + ".md", guide + "/index.html"]) {
      const text = readOut(file);
      for (const key of ["cmdTab", "iShotManual", "dockGrid", "iPhoneMirroring"]) {
        assertIncludes(text, "scenes." + key, file);
      }
    }
  }
}
if (!released) {
  const unpublished = /\/kb\/(en|zh)\/(cli|features\/scroll-scenes|tips\/provisioning|troubleshooting\/ai-diagnostics)|scenes\.(cmdTab|iShotManual|dockGrid|iPhoneMirroring)|Cmd\+Tab|iShot|mos (app add|config export|set scroll\.deadZone)|\bCLI\b/;
  for (const file of ["kb/llms.txt", "llms.txt", "llms-full.txt", "sitemap.xml", "api/kb-search",
    ...readdirSync(join(outDir, "kb"), { recursive: true })
      .filter((name) => /\.(html|md|txt)$/.test(name)).map((name) => "kb/" + name)]) {
    const match = readOut(file).match(unpublished);
    if (match) fail(file + " exposes unpublished content " + match[0]);
  }
}
if (sitemapXml.includes("<loc>https://mos.caldis.me/kb/</loc>")) {
  fail("sitemap.xml must not list noindex redirect page /kb/");
}
if (/\/kb\/[^<]+\.md<\/loc>/.test(sitemapXml)) {
  fail("sitemap.xml must not duplicate KB .md mirrors (exposed via /kb/llms.txt)");
}

console.log("AI readiness static checks passed");
