import { mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildParts, checkReleaseTag, child, compareBuilds, readAppcast, serialize, setNotes, SPARKLE } from "./appcast-xml.mjs";
import { notesPath, readReleaseNotes } from "./release-notes.mjs";

const repoRoot = fileURLToPath(new URL("../../", import.meta.url));

function writeAtomic(path, text) {
  const temp = path + ".tmp-" + process.pid;
  try {
    writeFileSync(temp, text, { flag: "wx" });
    renameSync(temp, path);
  } finally {
    rmSync(temp, { force: true });
  }
}

export function releaseEntry(mode, root, tagOverride, zipPath, notesFile, version, signature) {
  const { short, build } = version;
  if (!short || typeof build !== "string") throw new Error("Archive is missing a display version or build");
  buildParts(build);
  const zipName = basename(zipPath);
  const channelName = /-(beta|alpha)-/.exec(zipName)?.[1] || "";
  const tag = tagOverride || (channelName ? short + "-" + channelName + "-" + build : short);
  checkReleaseTag(tag, { short, build, channel: channelName });
  const directory = join(root, "release", "notes");
  const canonical = notesPath(directory, tag);
  if (realpathSync(notesFile) !== realpathSync(canonical)) throw new Error("Use the approved Markdown at " + canonical);
  const { html } = readReleaseNotes(directory, tag);
  const url = "https://github.com/Caldis/Mos/releases/download/" + encodeURIComponent(tag) + "/" + encodeURIComponent(zipName);
  const length = String(statSync(zipPath).size);
  const sourcePath = join(root, "release", "appcast.xml");
  const feed = readAppcast(readFileSync(sourcePath, "utf8"));
  const matching = feed.items.filter(item => item.tag === tag);
  if (matching.length > 1) throw new Error("Duplicate appcast tag: " + tag);
  const existing = matching[0];
  for (const item of feed.items) {
    if (!item.build) continue;
    const order = compareBuilds(build, item.build);
    if (item !== existing && order === 0) throw new Error("Build " + build + " belongs to " + (item.tag || item.short));
    if (order < 0 && (!existing || existing.build !== build)) {
      throw new Error("New archive build must be newer than " + item.build);
    }
  }

  if (mode === "check-draft") {
    if (!existing || existing.build !== build || existing.short !== short || existing.channel !== channelName ||
        existing.enclosure?.getAttribute("url") !== url || existing.enclosure.getAttribute("length") !== length ||
        !existing.enclosure.getAttributeNS(SPARKLE, "edSignature") || existing.description?.textContent.trim() !== html) {
      throw new Error(tag + ": archive or Markdown does not match release/appcast.xml. Run update_appcast.sh first.");
    }
    return;
  }
  if (mode === "check") return;
  if (mode !== "record" || !signature) throw new Error("Expected a signed release entry");
  if (existing?.build === build && existing.enclosure.getAttributeNS(SPARKLE, "edSignature") !== signature) {
    throw new Error("The signed archive changed. Increment build " + build);
  }

  const { doc, channel } = feed;
  const item = existing?.node ?? doc.createElement("item");
  function field(name, namespace = null) {
    const present = child(item, name.split(":").pop(), namespace);
    if (present) return present;
    const el = doc.createElementNS(namespace, name);
    item.appendChild(doc.createTextNode("\n      "));
    item.appendChild(el);
    return el;
  }
  field("title").textContent = "Mos " + short;
  if (channelName) field("sparkle:channel", SPARKLE).textContent = channelName;
  setNotes(field("description"), html);
  if (existing?.build !== build) field("pubDate").textContent = new Date().toUTCString();
  const enclosure = field("enclosure");
  enclosure.setAttribute("url", url);
  enclosure.setAttribute("length", length);
  enclosure.setAttribute("type", "application/octet-stream");
  enclosure.setAttributeNS(SPARKLE, "sparkle:shortVersionString", short);
  enclosure.setAttributeNS(SPARKLE, "sparkle:version", build);
  enclosure.setAttributeNS(SPARKLE, "sparkle:edSignature", signature);
  if (channelName) enclosure.setAttributeNS(SPARKLE, "sparkle:channel", channelName);
  // Sparkle also accepts version elements directly under <item>.
  for (const [name, value] of [["version", build], ["shortVersionString", short]]) {
    const element = child(item, name, SPARKLE);
    if (element) element.textContent = value;
  }
  if (!existing) {
    item.appendChild(doc.createTextNode("\n    "));
    const first = feed.items[0]?.node ?? null;
    channel.insertBefore(item, first);
    channel.insertBefore(doc.createTextNode("\n\n    "), first);
  }
  const xml = serialize(doc);
  mkdirSync(join(root, "build"), { recursive: true });
  writeAtomic(join(root, "build", "appcast.xml"), xml);
  writeAtomic(sourcePath, xml);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [mode, tag, zip, notes, version, signature] = process.argv.slice(2);
  releaseEntry(mode, repoRoot, tag, zip, notes, JSON.parse(version), signature);
}
