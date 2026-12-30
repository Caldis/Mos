import { existsSync } from "node:fs";
import { checkReleaseTag, compareBuilds, readAppcast, serialize, setNotes, SPARKLE } from "./appcast-xml.mjs";
import { filterAppcastXml } from "./filter-appcast.mjs";
import { checkBilingualNotes, notesPath, parseNotes, readReleaseNotes } from "./release-notes.mjs";

// These public builds predate tracked Markdown. Freeze the exceptions so a new
// release with an accidentally low build number cannot bypass the draft checks.
const legacyBuilds = new Map([
  ["4.0.0", "20260220.1"], ["4.0.1", "20260308.1"], ["4.0.2", "20260308.2"],
  ["4.2.0", "20260505.1"], ["4.2.1", "20260531.1"], ["4.3.0-beta-20260820.1", "20260820.1"],
  ["4.4.0", "20261202.1"], ["4.4.1", "20261204.4"],
]);

// 4.0.0 was the first stable Sparkle release. Earlier beta tags also exist on GitHub.
function coveredRelease(tag, release) {
  const match = /^v?(\d+\.\d+\.\d+)(-.*)?$/.exec(tag);
  if (match) {
    const order = compareBuilds(match[1], "4.0.0");
    return order > 0 || (order === 0 && !match[2]);
  }
  // A custom tag can also distribute a Mos archive after 4.0.0 went public.
  return release.published_at >= "2026-02-22T13:35:30Z" &&
    release.assets?.some(asset => /^Mos\.Versions\..+\.zip$/.test(asset.name));
}

const historyStyle = "<style>section.sparkle-installed-version, " +
  "section.sparkle-installed-version ~ section { display: none; }</style>";

function includesNotes(target, item) {
  return !item.channel || item.channel === target.channel;
}

function normalizedMarkdown(text) {
  return text.replace(/\r\n/g, "\n").trimEnd();
}

function renderHistory(target, history) {
  const sections = history.map(item => {
    const marker = '<section data-sparkle-version="' + item.build + '"';
    if (!includesNotes(target, item)) return marker + " hidden></section>";
    const label = "Mos " + item.short + (item.channel ? " " + item.channel + " (" + item.build + ")" : "");
    const heading = serialize(target.node.ownerDocument.createTextNode(label));
    return marker + "><h1>" + heading + "</h1>\n" + item.originalNotes + "\n</section>";
  });
  return [historyStyle, ...sections].join("\n");
}

function checkHistory(html, target, expected) {
  const body = parseNotes(html);
  const sections = Array.from(body.childNodes).filter(node => node.tagName === "section");
  if (sections.length !== expected.length) throw new Error(target.tag + ": missing release sections");
  for (const [index, section] of sections.entries()) {
    const item = expected[index];
    const visible = includesNotes(target, item);
    const heading = section.firstChild;
    const text = Array.from(section.childNodes).slice(1).map(node => node.textContent).join("").trim();
    const correctContents = visible
      ? heading?.tagName === "h1" && text === parseNotes(item.originalNotes).textContent.trim()
      : section.textContent.trim() === "";
    if (section.getAttribute("data-sparkle-version") !== item.build ||
        section.hasAttribute("hidden") === visible || !correctContents) {
      throw new Error(target.tag + ": incorrect notes for build " + item.build);
    }
  }
}

export function buildPublishedAppcast(source, published, notesDirectory, repo = "Caldis/Mos") {
  const filtered = filterAppcastXml(source, published, { repo });
  const { doc, items } = readAppcast(filtered.xml, repo);
  const releases = items.filter(item => item.tag && coveredRelease(item.tag, published.get(item.tag)));
  const tags = new Set(releases.map(item => item.tag));
  for (const [tag, release] of published) {
    if (coveredRelease(tag, release) && !tags.has(tag)) throw new Error("Published release missing from appcast: " + tag);
  }
  if (tags.size !== releases.length) throw new Error("Duplicate published release tag in appcast");
  if (!releases.some(item => !item.channel)) throw new Error("No published stable Sparkle release found");

  releases.sort((a, b) => compareBuilds(b.build, a.build));
  const repeated = releases.find((item, i) => i > 0 && compareBuilds(item.build, releases[i - 1].build) === 0);
  if (repeated) throw new Error("Duplicate Sparkle build number: " + repeated.build);
  for (const item of releases) {
    if (!item.short || !item.description || !item.enclosure?.getAttributeNS(SPARKLE, "edSignature") ||
        !/^[1-9]\d*$/.test(item.enclosure.getAttribute("length"))) throw new Error(item.tag + ": incomplete appcast item");
    checkReleaseTag(item.tag, item);
    item.originalNotes = item.description.textContent.trim();
    checkBilingualNotes(item.originalNotes, item.tag);
    if (legacyBuilds.get(item.tag) !== item.build || existsSync(notesPath(notesDirectory, item.tag))) {
      const approved = readReleaseNotes(notesDirectory, item.tag);
      if (approved.html !== item.originalNotes) {
        throw new Error(item.tag + ": appcast notes differ from the approved Markdown");
      }
      const release = published.get(item.tag);
      if (normalizedMarkdown(release.body ?? "") !== normalizedMarkdown(approved.source)) {
        throw new Error(item.tag + ": GitHub release body differs from the approved Markdown");
      }
      if (release.prerelease !== Boolean(item.channel)) throw new Error(item.tag + ": GitHub prerelease flag disagrees with the appcast");
    }
  }

  // A newer stable release supersedes older prereleases for all Mos clients.
  // Only expand the newest target on each still-active channel.
  const targets = new Map();
  for (const [index, item] of releases.entries()) {
    if (targets.has(item.channel)) continue;
    const history = releases.slice(index);
    targets.set(item.channel, { item, history });
    setNotes(item.description, renderHistory(item, history));
    // Sparkle gives releaseNotesLink precedence over inline HTML.
    for (const link of Array.from(item.node.getElementsByTagNameNS(SPARKLE, "releaseNotesLink"))) {
      if (link.parentNode === item.node) item.node.removeChild(link);
    }
    if (!item.channel) break;
  }

  const xml = serialize(doc);
  const artifact = readAppcast(xml, repo);
  if (artifact.items.length !== items.length) throw new Error("Appcast item count changed during rendering");
  for (const [index, item] of artifact.items.entries()) {
    const original = items[index];
    if (item.tag !== original.tag || (item.enclosure && serialize(item.enclosure) !== serialize(original.enclosure))) {
      throw new Error("Release enclosure changed during rendering: " + original.tag);
    }
    const target = targets.get(item.channel);
    if (target && target.item.tag === item.tag) checkHistory(item.description.textContent, item, target.history);
  }
  return { xml, kept: filtered.kept, dropped: filtered.dropped };
}
