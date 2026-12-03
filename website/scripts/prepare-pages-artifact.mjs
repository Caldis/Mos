import { cpSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { fetchPublishedReleaseTags, filterAppcastXml } from "./filter-appcast.mjs";

const scriptDir = dirname(fileURLToPath(import.meta.url));
const websiteDir = resolve(scriptDir, "..");
const rootDir = resolve(scriptDir, "../..");

const outDir = join(websiteDir, "out");
const appcastSource = join(rootDir, "release", "appcast.xml");
const releaseNotesSourceDir = join(rootDir, "release", "release-notes");
const cnameSource = join(websiteDir, "CNAME");
const githubRepo = process.env.GITHUB_REPOSITORY || "Caldis/Mos";

function die(message) {
  console.error(`Error: ${message}`);
  process.exit(1);
}

function info(message) {
  console.log(`[prepare-pages] ${message}`);
}

function warn(message) {
  console.warn(`[prepare-pages] Warning: ${message}`);
}

async function prepareAppcast(destinationPath) {
  const sourceXml = readFileSync(appcastSource, "utf8");

  if (process.env.SKIP_APPCAST_FILTER === "1") {
    writeFileSync(destinationPath, sourceXml, "utf8");
    info("Copied appcast.xml (SKIP_APPCAST_FILTER=1)");
    return;
  }

  let publishedTags;
  try {
    publishedTags = await fetchPublishedReleaseTags({
      repo: githubRepo,
      token: process.env.GITHUB_TOKEN,
    });
  } catch (error) {
    warn(`Failed to fetch published GitHub releases (${error.message}); copying unfiltered appcast.xml`);
    writeFileSync(destinationPath, sourceXml, "utf8");
    return;
  }

  if (publishedTags.size === 0) {
    warn("Published GitHub releases list is empty; copying unfiltered appcast.xml");
    writeFileSync(destinationPath, sourceXml, "utf8");
    return;
  }

  const { xml, kept, dropped } = filterAppcastXml(sourceXml, publishedTags, { repo: githubRepo });
  if (kept.length === 0 && dropped.length > 0) {
    warn("Appcast filter would drop all items; falling back to unfiltered appcast.xml");
    writeFileSync(destinationPath, sourceXml, "utf8");
    return;
  }

  writeFileSync(destinationPath, xml, "utf8");
  if (dropped.length > 0) {
    info(
      `Wrote filtered appcast.xml (kept ${kept.length}, hid ${dropped.length} unpublished: ${dropped
        .map((d) => d.tag)
        .join(", ")})`
    );
  } else {
    info(`Wrote appcast.xml (${kept.length} published items)`);
  }
}

async function main() {
  if (!existsSync(outDir)) {
    die(`Missing Next export output directory: ${outDir} (did next build produce it?)`);
  }
  if (!existsSync(appcastSource)) {
    die(`Missing Sparkle appcast source: ${appcastSource}`);
  }
  if (!existsSync(releaseNotesSourceDir)) {
    die(`Missing release notes source directory: ${releaseNotesSourceDir}`);
  }

  if (existsSync(cnameSource)) {
    cpSync(cnameSource, join(outDir, "CNAME"));
    info("Copied CNAME");
  }

  writeFileSync(join(outDir, ".nojekyll"), "");

  await prepareAppcast(join(outDir, "appcast.xml"));

  const releaseNotesOutDir = join(outDir, "release-notes");
  rmSync(releaseNotesOutDir, { force: true, recursive: true });
  cpSync(releaseNotesSourceDir, releaseNotesOutDir, { recursive: true });
  info("Copied release notes");

  info("Done");
}

await main();
