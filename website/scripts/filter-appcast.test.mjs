import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  extractReleaseTagFromItem,
  fetchPublishedReleaseTags,
  filterAppcastXml,
} from "./filter-appcast.mjs";

const scriptDir = dirname(fileURLToPath(import.meta.url));
const rootDir = resolve(scriptDir, "../..");

const SAMPLE_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"
    xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"
    xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Mos</title>
    <link>https://mos.caldis.me/</link>
    <description>Mos Updates</description>
    <language>en</language>

    <item>
      <title>Mos 9.9.9</title>
      <description><![CDATA[<h2>新功能</h2><ul><li>未发布草稿</li></ul>]]></description>
      <pubDate>Thu, 03 Dec 2026 00:00:00 +0000</pubDate>

      <enclosure
        url="https://github.com/Caldis/Mos/releases/download/9.9.9/Mos.Versions.9.9.9-20261203.1.zip"
        length="12345678"
        type="application/octet-stream"
        sparkle:shortVersionString="9.9.9"
        sparkle:version="20261203.1"
        sparkle:edSignature="DRAFT_SIG=="
      />
    </item>

    <item>
      <title>Mos 4.4.0</title>
      <description><![CDATA[<h2>新功能</h2><ul><li>正式版</li></ul>]]></description>
      <pubDate>Wed, 02 Dec 2026 04:40:53 +0000</pubDate>

      <enclosure
        url="https://github.com/Caldis/Mos/releases/download/4.4.0/Mos.Versions.4.4.0-20261202.1.zip"
        length="12032137"
        type="application/octet-stream"
        sparkle:shortVersionString="4.4.0"
        sparkle:version="20261202.1"
        sparkle:edSignature="STABLE_SIG=="
      />
    </item>

    <item>
      <title>Mos 4.3.0</title>
      <sparkle:channel>beta</sparkle:channel>
      <description><![CDATA[<h2>优化</h2><ul><li>测试版</li></ul>]]></description>
      <pubDate>Thu, 20 Aug 2026 15:51:02 +0000</pubDate>

      <enclosure
        url="https://github.com/Caldis/Mos/releases/download/4.3.0-beta-20260820.1/Mos.Versions.4.3.0-beta-20260820.1.zip"
        length="11727082"
        type="application/octet-stream"
        sparkle:shortVersionString="4.3.0"
        sparkle:version="20260820.1"
        sparkle:edSignature="BETA_SIG=="
        sparkle:channel="beta"
      />
    </item>

    <item>
      <title>Mos Legacy</title>
      <description><![CDATA[<p>Non-GitHub host</p>]]></description>
      <enclosure
        url="https://mos.caldis.me/downloads/Mos.zip"
        length="999"
        type="application/octet-stream"
        sparkle:shortVersionString="3.0.0"
        sparkle:version="20200101.1"
      />
    </item>
  </channel>
</rss>
`;

test("extractReleaseTagFromItem parses GitHub release tags and ignores other URLs", () => {
  assert.equal(
    extractReleaseTagFromItem(
      `<item><enclosure url="https://github.com/Caldis/Mos/releases/download/4.4.0/Mos.zip" /></item>`
    ),
    "4.4.0"
  );
  assert.equal(
    extractReleaseTagFromItem(
      `<item><enclosure url="https://github.com/Caldis/Mos/releases/download/4.3.0-beta-20260820.1/Mos.zip" /></item>`
    ),
    "4.3.0-beta-20260820.1"
  );
  assert.equal(
    extractReleaseTagFromItem(
      `<item><enclosure url="https://mos.caldis.me/downloads/Mos.zip" /></item>`
    ),
    null
  );
});

test("filterAppcastXml hides draft release while preserving published stable, beta, and non-GitHub items", () => {
  const published = new Set(["4.4.0", "4.3.0-beta-20260820.1"]);
  const { xml, kept, dropped } = filterAppcastXml(SAMPLE_XML, published);

  assert.deepEqual(
    dropped.map((d) => d.tag),
    ["9.9.9"]
  );
  assert.deepEqual(
    kept.map((k) => k.tag),
    ["4.4.0", "4.3.0-beta-20260820.1", null]
  );
  assert.ok(!xml.includes("Mos 9.9.9"));
  assert.ok(!xml.includes("DRAFT_SIG=="));
  assert.ok(xml.includes("STABLE_SIG=="));
  assert.ok(xml.includes("BETA_SIG=="));
  assert.ok(xml.includes("https://mos.caldis.me/downloads/Mos.zip"));
  assert.ok(xml.includes("正式版"));
});

test("filterAppcastXml exposes item once its tag is published", () => {
  const published = new Set(["9.9.9", "4.4.0", "4.3.0-beta-20260820.1"]);
  const { xml, kept, dropped } = filterAppcastXml(SAMPLE_XML, published);

  assert.equal(dropped.length, 0);
  assert.equal(kept.length, 4);
  assert.equal(xml, SAMPLE_XML);
});

test("fetchPublishedReleaseTags paginates, excludes drafts, and keeps prereleases", async () => {
  const calls = [];
  const mockFetch = async (url, options) => {
    calls.push({ url, auth: options?.headers?.Authorization });
    if (url.endsWith("page=1")) {
      return {
        ok: true,
        status: 200,
        statusText: "OK",
        headers: new Headers({
          link: '<https://api.github.com/repos/Caldis/Mos/releases?per_page=100&page=2>; rel="next"',
        }),
        json: async () => [
          { tag_name: "9.9.9", draft: true, prerelease: false },
          { tag_name: "4.4.0", draft: false, prerelease: false },
          { tag_name: "4.3.0-beta-20260820.1", draft: false, prerelease: true },
        ],
      };
    }
    return {
      ok: true,
      status: 200,
      statusText: "OK",
      headers: new Headers(),
      json: async () => [{ tag_name: "4.2.1", draft: false, prerelease: false }],
    };
  };

  const tags = await fetchPublishedReleaseTags({
    repo: "Caldis/Mos",
    token: "test-token",
    fetchImpl: mockFetch,
  });

  assert.equal(calls.length, 2);
  assert.equal(calls[0].auth, "Bearer test-token");
  assert.deepEqual([...tags].sort(), ["4.2.1", "4.3.0-beta-20260820.1", "4.4.0"]);
});

test("fetchPublishedReleaseTags throws on API failure so caller can fail-safe", async () => {
  const failingFetch = async () => ({
    ok: false,
    status: 503,
    statusText: "Service Unavailable",
    headers: new Headers(),
    json: async () => ({}),
  });

  await assert.rejects(
    () => fetchPublishedReleaseTags({ fetchImpl: failingFetch }),
    /GitHub API 503/
  );
});

test("repository release/appcast.xml round-trips byte-identically when all tags are published", () => {
  const repoAppcastPath = join(rootDir, "release", "appcast.xml");
  const repoXml = readFileSync(repoAppcastPath, "utf8");
  const tags = new Set();
  for (const match of repoXml.matchAll(/<item\b[\s\S]*?<\/item>/g)) {
    const tag = extractReleaseTagFromItem(match[0]);
    if (tag) {
      tags.add(tag);
    }
  }
  assert.ok(tags.size >= 7, `expected at least 7 release tags in appcast.xml, got ${tags.size}`);

  const { xml, dropped } = filterAppcastXml(repoXml, tags);
  assert.equal(dropped.length, 0);
  assert.equal(xml, repoXml);
});
