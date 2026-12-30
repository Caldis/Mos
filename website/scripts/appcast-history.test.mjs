import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { buildPublishedAppcast } from "./appcast-history.mjs";
import { readAppcast, serialize, setNotes, SPARKLE } from "./appcast-xml.mjs";
import { fetchPublishedReleaseTags } from "./filter-appcast.mjs";
import { parseNotes } from "./release-notes.mjs";
import { releaseEntry } from "./release-entry.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
const notesDir = join(root, "release/notes");
const xml = readFileSync(join(root, "release/appcast.xml"), "utf8");
// Independent snapshot of the public Sparkle releases through 4.4.1.
const releasedTags = ["4.0.0", "4.0.1", "4.0.2", "4.2.0", "4.2.1",
  "4.3.0-beta-20260820.1", "4.4.0", "4.4.1", "3.5.0", "4.0.0-beta-20260201.1"];
const published = new Map(releasedTags.map(tag => [tag, { tag_name: tag }]));
const beta = "4.3.0-beta-20260820.1";
const markdown = "## 修复\n\n- 修复**按钮**问题。\n\n---\n\n## Fixes\n\n- Fix the [button](https://mos.caldis.me/) issue.\n";

function generate(source = xml, tags = published, dir = notesDir) {
  return buildPublishedAppcast(source, tags, dir).xml;
}

function releaseWorkspace(t) {
  const directory = mkdtempSync(join(tmpdir(), "mos-release-test-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const local = path => join(directory, path);
  cpSync(join(root, "website/scripts"), local("website/scripts"), { recursive: true });
  symlinkSync(join(root, "website/node_modules"), local("website/node_modules"), "dir");
  mkdirSync(local("release/notes"), { recursive: true });
  writeFileSync(local("release/appcast.xml"), xml);
  return local;
}

function edit(tag, change) {
  const feed = readAppcast(xml);
  change(feed.items.find(item => item.tag === tag));
  return serialize(feed.doc);
}

function sectionsFor(artifact, tag) {
  const notes = readAppcast(artifact).items.find(item => item.tag === tag).description.textContent;
  const body = parseNotes(notes);
  assert.match(body.getElementsByTagName("style")[0].textContent,
    /section\.sparkle-installed-version,\s*section\.sparkle-installed-version ~ section\s*\{\s*display:\s*none/);
  return Array.from(body.getElementsByTagName("section"));
}

// Model Sparkle's exact installed-build marker and the subsequent sibling selector.
function visibleFrom(sections, installed) {
  const cutoff = sections.findIndex(section => section.getAttribute("data-sparkle-version") === installed);
  return sections.slice(0, cutoff < 0 ? sections.length : cutoff)
    .filter(section => !section.hasAttribute("hidden")).map(section => section.firstChild.textContent);
}

test("4.4.1 shows only the stable changes after the installed build, including beta and unknown starts", () => {
  const artifact = generate();
  const sections = sectionsFor(artifact, "4.4.1");
  assert.deepEqual(visibleFrom(sections, "20261202.1"), ["Mos 4.4.1"]);
  assert.deepEqual(visibleFrom(sections, "20260531.1"), ["Mos 4.4.1", "Mos 4.4.0"]);
  assert.deepEqual(visibleFrom(sections, "20260820.1"), ["Mos 4.4.1", "Mos 4.4.0"]);
  assert.deepEqual(visibleFrom(sections, "20260505.1"), ["Mos 4.4.1", "Mos 4.4.0", "Mos 4.2.1"]);
  assert.deepEqual(visibleFrom(sections, "unknown"), ["Mos 4.4.1", "Mos 4.4.0", "Mos 4.2.1",
    "Mos 4.2.0", "Mos 4.0.2", "Mos 4.0.1", "Mos 4.0.0"]);
  assert.equal(sections.find(s => s.getAttribute("data-sparkle-version") === "20260820.1").textContent, "");
  assert.match(sections[1].textContent, /继承全局设定/);
  assert.equal(generate(), artifact);
  const originals = readAppcast(xml).items;
  for (const item of readAppcast(artifact).items) {
    const original = originals.find(other => other.tag === item.tag);
    assert.equal(serialize(item.enclosure), serialize(original.enclosure));
    if (item.tag !== "4.4.1") assert.equal(item.description.textContent, original.description.textContent);
  }
});

test("filter draft/deleted releases before building history; an active beta can include earlier stable notes", () => {
  const tags = new Map(published);
  tags.delete("4.4.1");
  tags.delete("4.4.0");
  const artifact = generate(xml, tags);
  assert.ok(!artifact.includes("20261202.1") && !artifact.includes("20261204.4"));
  assert.deepEqual(visibleFrom(sectionsFor(artifact, beta), "20260505.1"),
    ["Mos 4.3.0 beta (20260820.1)", "Mos 4.2.1"]);
  assert.deepEqual(visibleFrom(sectionsFor(artifact, "4.2.1"), "20260505.1"), ["Mos 4.2.1"]);
  assert.equal(sectionsFor(artifact, "4.2.1").some(s => s.getAttribute("data-sparkle-version") === "20260820.1"), false);
});

test("publication fails for a missing 4.4.0, empty English body, reused build, or wrong beta channel", () => {
  assert.throws(() => generate(edit("4.4.0", item => item.node.parentNode.removeChild(item.node))), /missing.*4\.4\.0/i);
  assert.throws(() => generate(edit("4.4.0", item =>
    setNotes(item.description, "<ul><li>修复</li></ul><hr/><h2>Fixes</h2>"))), /Chinese and English/);
  assert.throws(() => generate(edit("4.4.1", item =>
    item.enclosure.setAttributeNS(SPARKLE, "sparkle:version", "20261202.1"))), /Duplicate Sparkle build/);
  assert.throws(() => generate(edit(beta, item => {
    item.node.removeChild(item.node.getElementsByTagNameNS(SPARKLE, "channel")[0]);
    item.enclosure.removeAttributeNS(SPARKLE, "channel");
  })), /channel disagree/);
  assert.throws(() => generate(edit("4.4.0", item =>
    item.enclosure.setAttributeNS(SPARKLE, "sparkle:shortVersionString", "4.4.1"))), /archive version or build/);
  assert.throws(() => generate(edit(beta, item =>
    item.enclosure.setAttributeNS(SPARKLE, "sparkle:version", "20260820.2"))), /archive version or build/);
  assert.throws(() => generate(xml, new Map()), /No published stable/);
  assert.throws(() => generate(edit("4.4.1", item =>
    item.enclosure.setAttributeNS(SPARKLE, "sparkle:version", "20300101.1")), published, tmpdir()), /4\.4\.1\.md/);
});

test("a partial GitHub page inventory cannot pass the publication check", async () => {
  await assert.rejects(() => fetchPublishedReleaseTags({
    maxPages: 1, fetchImpl: async () => ({
      ok: true, json: async () => [{ tag_name: "4.4.1", draft: false }],
      headers: new Headers({ link: '<https://api.github.com/next>; rel="next"' }),
    }),
  }), /Incomplete published release list/);
});

test("the Pages command leaves the last validated feed intact when GitHub or release validation fails", t => {
  const local = releaseWorkspace(t);
  mkdirSync(local("release/release-notes"));
  mkdirSync(local("website/out"));
  const preload = local("github.mjs");
  writeFileSync(preload, "globalThis.fetch = async () => new Response(process.env.MOCK_RELEASES, { status: Number(process.env.MOCK_STATUS) });");
  function prepare(status, releases) {
    return spawnSync(process.execPath, ["--import", preload, local("website/scripts/prepare-pages-artifact.mjs")], {
      encoding: "utf8", env: { ...process.env, GITHUB_REPOSITORY: "Caldis/Mos", SKIP_APPCAST_FILTER: "1",
        MOCK_STATUS: String(status), MOCK_RELEASES: JSON.stringify(releases) },
    });
  }
  const records = releasedTags.map(tag => ({ tag_name: tag, draft: tag === "4.4.1" }));
  const good = prepare(200, records);
  assert.equal(good.status, 0, good.stderr);
  const destination = local("website/out/appcast.xml");
  const served = readFileSync(destination, "utf8");
  assert.ok(!served.includes("20261204.4"));
  assert.deepEqual(visibleFrom(sectionsFor(served, "4.4.0"), "20260531.1"), ["Mos 4.4.0"]);
  for (const [status, releases, error] of [
    [503, [], /GitHub API 503/],
    [200, [...records, { tag_name: "4.4.2", draft: false }], /missing.*4\.4\.2/i],
  ]) {
    const result = prepare(status, releases);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
    assert.equal(readFileSync(destination, "utf8"), served);
  }
});

test("two betas with the same display version cut off at their exact builds when a stable update supersedes them", t => {
  const dir = mkdtempSync(join(tmpdir(), "mos-build-interval-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const notes = join(dir, "release/notes");
  mkdirSync(notes, { recursive: true });
  const source = join(dir, "release/appcast.xml");
  writeFileSync(source, xml);
  const tags = new Map(published);
  function record(channel, build) {
    const tag = "8.0.0" + (channel ? "-" + channel + "-" + build : "");
    const path = join(notes, tag + ".md");
    const zip = join(dir, "Mos.Versions.8.0.0-" + (channel ? channel + "-" : "") + build + ".zip");
    writeFileSync(zip, "test archive");
    writeFileSync(path, markdown);
    releaseEntry("record", dir, tag, zip, path, { short: "8.0.0", build }, "fixture");
    tags.set(tag, { tag_name: tag, body: markdown, prerelease: Boolean(channel) });
    return tag;
  }
  record("beta", "20990101.2");
  const later = record("beta", "20990101.10");
  let output = generate(readFileSync(source, "utf8"), tags, notes);
  assert.deepEqual(visibleFrom(sectionsFor(output, later), "20990101.2"), ["Mos 8.0.0 beta (20990101.10)"]);
  assert.throws(() => record("alpha", "20990101.10"), /belongs to/);
  const stable = record("", "20990101.11");
  output = generate(readFileSync(source, "utf8"), tags, notes);
  assert.deepEqual(visibleFrom(sectionsFor(output, stable), "20990101.2"), ["Mos 8.0.0"]);
  assert.equal(sectionsFor(output, stable).filter(section => section.hasAttribute("hidden")).length, 3);
});

test("release shell commands use the same approved Markdown and stop before a draft when it drifts", t => {
  const local = releaseWorkspace(t);
  cpSync(join(root, "scripts/release"), local("scripts/release"), { recursive: true });
  const tag = "9.9.9-beta-20990101.10";
  const notes = local("release/notes/" + tag + ".md");
  writeFileSync(notes, markdown);
  const zip = local("Mos.Versions." + tag + ".zip");
  const archive = spawnSync("python3", ["-c",
    "import sys,zipfile,plistlib\nwith zipfile.ZipFile(sys.argv[1],'w') as z:\n z.writestr('Mos.app/Contents/Info.plist',plistlib.dumps({'CFBundleVersion':'20990101.10','CFBundleShortVersionString':'9.9.9'}))",
    zip], { encoding: "utf8" });
  assert.equal(archive.status, 0, archive.stderr);
  mkdirSync(local("bin"));
  function stub(name, script) {
    writeFileSync(local("bin/" + name), "#!/bin/sh\n" + script, { mode: 0o755 });
  }
  stub("find", 'echo "$MOCK_BIN/sign_update"');
  stub("sign_update", 'echo \'sparkle:edSignature="test-signature"\'');
  stub("gh", 'echo "$*" >> "$GH_LOG"\ncase "$2" in view) cat "$GH_STATE";; esac');
  const run = (script, args) => spawnSync("bash", [local("scripts/release/" + script), ...args], {
    cwd: local("."), encoding: "utf8", env: { ...process.env, MOCK_BIN: local("bin"), GH_LOG: local("gh.log"), GH_STATE: local("gh-state"),
      SPARKLE_KEY_FILE: local("unused"), PATH: local("bin") + ":" + process.env.PATH },
  });
  function record() { return run("update_appcast.sh", [zip, notes, "--tag", tag]); }
  function draft() { return run("create_gh_draft.sh", [tag, zip, notes]); }
  for (let attempt = 0; attempt < 2; attempt++) {
    const result = record();
    assert.equal(result.status, 0, result.stderr);
  }
  const source = readFileSync(local("release/appcast.xml"), "utf8");
  assert.equal(source, readFileSync(local("build/appcast.xml"), "utf8"));
  const entries = readAppcast(source).items.filter(item => item.tag === tag);
  assert.equal(entries.length, 1);
  assert.match(entries[0].description.textContent, /<strong>按钮<\/strong>/);
  assert.match(entries[0].description.textContent, /<a href="https:\/\/mos\.caldis\.me\/">button<\/a>/);
  const tags = new Map(published).set(tag, { tag_name: tag, body: markdown, prerelease: true });
  const artifact = generate(source, tags, local("release/notes"));
  assert.equal(visibleFrom(sectionsFor(artifact, tag), "20261204.4").length, 1);
  assert.equal(generate(source, published, local("release/notes")).includes(tag), false);
  const edited = new Map(tags).set(tag, { body: "Changed on GitHub", prerelease: true });
  assert.throws(() => generate(source, edited, local("release/notes")), /GitHub release body differs/);
  const wrongChannel = new Map(tags).set(tag, { body: markdown, prerelease: false });
  assert.throws(() => generate(source, wrongChannel, local("release/notes")), /prerelease flag disagrees/);
  const ready = draft();
  assert.equal(ready.status, 0, ready.stderr);
  const log = () => readFileSync(local("gh.log"), "utf8");
  const created = log();
  assert.ok(created.includes("--notes-file " + notes) && created.includes("--draft") && created.includes("--prerelease=true"));
  writeFileSync(local("gh-state"), "true");
  const retried = draft();
  assert.equal(retried.status, 0, retried.stderr);
  assert.match(log().slice(created.length), /release edit[\s\S]*release upload/);
  writeFileSync(local("gh-state"), "false");
  const beforePublic = log();
  const publicRetry = draft();
  assert.notEqual(publicRetry.status, 0);
  assert.match(publicRetry.stderr, /already public/);
  assert.doesNotMatch(log().slice(beforePublic.length), /release (create|edit|upload)/);
  const ghCalls = log();
  writeFileSync(notes, markdown.replace("button", "recorder"));
  assert.match(draft().stderr, /does not match/);
  assert.throws(() => generate(source, tags, local("release/notes")), /differ from the approved Markdown/);
  writeFileSync(notes, markdown.split("---")[0]);
  assert.match(draft().stderr, /Chinese and English/);
  assert.match(record().stderr, /Chinese and English/);
  assert.equal(log(), ghCalls);
  assert.equal(readFileSync(local("release/appcast.xml"), "utf8"), source);
});
