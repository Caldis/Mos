import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { hasStableRelease, renderSections, stageKnowledgeBase } from "./kb-publication.mjs";

test("requires a published, non-prerelease tag containing the feature", async () => {
  const stable = { draft: false, prerelease: false, published_at: "2026-12-03T00:00:00Z" };
  const releases = async () => new Map([
    ["old", stable],
    ["draft", { ...stable, draft: true }],
    ["beta", { ...stable, prerelease: true }],
    ["tag", { ...stable, published_at: null }],
    ["shipped", stable],
  ]);
  assert.equal(await hasStableRelease([], releases), false);
  assert.equal(await hasStableRelease(["draft", "beta", "tag", "unlisted"], releases), false);
  assert.equal(await hasStableRelease(["beta", "shipped"], releases), true);
});

test("unpaired markers stop publication", () => {
  for (const marker of ["{/* cli-scenes */}", "{/* end-cli-scenes */}"]) {
    assert.throws(() => renderSections(marker, false), /Unpaired/);
  }
});

test("both locales publish the CLI, related guides and scene switches together", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "mos-kb-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const read = (file) => readFileSync(join(dir, file), "utf8");
  for (const released of [true, false]) {
    stageKnowledgeBase(dir, released);
    assert.equal(JSON.parse(read("meta.json")).pages.includes("cli"), released);
    for (const locale of ["", ".zh"]) {
      for (const slug of ["cli/index", "cli/reference", "cli/workflows", "tips/provisioning", "troubleshooting/ai-diagnostics", "features/scroll-scenes"]) {
        assert.equal(existsSync(join(dir, slug + locale + ".mdx")), released, slug);
      }
      const content = read("understanding-mos" + locale + ".mdx");
      assert.match(content, /support.apple.com\/(en-us|zh-cn)\/120421/);
      assert.doesNotMatch(content, /cli-scenes/);
      const lang = locale === ".zh" ? "zh" : "en";
      const sceneURL = "/kb/" + lang + "/features/scroll-scenes/";
      const features = JSON.parse(read("features/meta" + locale + ".json")).pages;
      const profilesMeta = "features/per-app-profiles/meta" + locale + ".json";
      assert.ok(features.includes("per-app-profiles"));
      assert.ok(!features.includes("scroll-scenes"));
      assert.equal(existsSync(join(dir, profilesMeta)), released);
      for (const slug of ["index", "understanding-mos", "features/per-app-profiles"]) {
        assert.equal(read(slug + locale + ".mdx").includes(sceneURL), released, slug + locale);
      }
      if (released) {
        const profiles = JSON.parse(read(profilesMeta));
        assert.equal(profiles.pagesIndex, "../per-app-profiles");
        assert.ok(profiles.pages.includes("../scroll-scenes"));
        const scenes = read("features/scroll-scenes" + locale + ".mdx");
        for (const key of ["cmdTab", "iShotManual", "dockGrid", "iPhoneMirroring"]) {
          assert.ok(scenes.includes("scenes." + key), key);
        }
        assert.ok(scenes.includes("/kb/" + lang + "/features/per-app-profiles/"));
        assert.ok(scenes.includes("/kb/" + lang + "/cli/reference/"));
      }
      assert.equal(read("faq/index" + locale + ".mdx").includes("mos config export"), released);
      assert.equal(read("tips/meta" + locale + ".json").includes("provisioning"), released);
      assert.equal(read("troubleshooting/meta" + locale + ".json").includes("ai-diagnostics"), released);
    }
  }
});
