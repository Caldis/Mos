import { cpSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { buildPublishedAppcast } from "./appcast-history.mjs";
import { fetchPublishedReleases } from "./filter-appcast.mjs";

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

async function prepareAppcast(destinationPath) {
  const sourceXml = readFileSync(appcastSource, "utf8");
  const published = await fetchPublishedReleases({ repo: githubRepo });
  const { xml, kept, dropped } = buildPublishedAppcast(sourceXml, published, join(rootDir, "release", "notes"), githubRepo);
  writeFileSync(destinationPath, xml, "utf8");
  info("Wrote appcast.xml with " + kept.length + " published items; hid " + dropped.length + " unpublished items");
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
