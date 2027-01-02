import test from "node:test";
import assert from "node:assert/strict";
import {
  INDEXNOW_KEY,
  INDEXNOW_KEY_LOCATION,
  buildIndexNowPayload,
  computeChangedUrls,
  mapChangedFileToUrls,
  parseSitemapUrls,
} from "./indexnow-notify.mjs";

test("parseSitemapUrls extracts only mos.caldis.me URLs", () => {
  const xml = `
    <urlset>
      <url><loc>https://mos.caldis.me/</loc></url>
      <url><loc>https://mos.caldis.me/kb/en/faq/</loc></url>
      <url><loc>https://example.com/other/</loc></url>
    </urlset>
  `;
  assert.deepEqual(parseSitemapUrls(xml), [
    "https://mos.caldis.me/",
    "https://mos.caldis.me/kb/en/faq/",
  ]);
});

test("computeChangedUrls detects added, deleted, and updated URLs without unchanged ones", () => {
  const prevSitemapXml = `
    <urlset>
      <url><loc>https://mos.caldis.me/</loc></url>
      <url><loc>https://mos.caldis.me/about/</loc></url>
      <url><loc>https://mos.caldis.me/kb/en/old-page/</loc></url>
      <url><loc>https://mos.caldis.me/kb/zh/faq/</loc></url>
    </urlset>
  `;
  const nextSitemapXml = `
    <urlset>
      <url><loc>https://mos.caldis.me/</loc></url>
      <url><loc>https://mos.caldis.me/about/</loc></url>
      <url><loc>https://mos.caldis.me/kb/en/new-page/</loc></url>
      <url><loc>https://mos.caldis.me/kb/zh/faq/</loc></url>
    </urlset>
  `;
  const urls = computeChangedUrls({
    prevSitemapXml,
    nextSitemapXml,
    changedFiles: [
      "website/content/kb/faq.zh.mdx",
      "website/scripts/verify-ai-readiness.mjs",
      "website/public/36395c93f1f9441089fd8d37b0935dbe.txt",
    ],
  });
  assert.deepEqual(urls, [
    "https://mos.caldis.me/kb/en/new-page/",
    "https://mos.caldis.me/kb/en/old-page/",
    "https://mos.caldis.me/kb/zh/faq/",
  ]);
});

test("KB source edits only notify published pages, with additions and removals from sitemap changes", () => {
  const parent = "https://mos.caldis.me/kb/zh/features/per-app-profiles/";
  const scene = "https://mos.caldis.me/kb/zh/features/scroll-scenes/";
  const stable = `<urlset><url><loc>${parent}</loc></url></urlset>`;
  const released = `<urlset><url><loc>${parent}</loc></url><url><loc>${scene}</loc></url></urlset>`;
  const changedFiles = [
    "website/content/kb/features/per-app-profiles.zh.mdx",
    "website/content/kb/features/scroll-scenes.zh.mdx",
    "website/content/kb/features/scroll-scenes.mdx",
    "website/content/kb/cli/index.mdx",
  ];
  assert.deepEqual(computeChangedUrls({ changedFiles, prevSitemapXml: stable, nextSitemapXml: stable }), [parent]);
  assert.deepEqual(computeChangedUrls({ changedFiles, nextSitemapXml: stable }), [parent]);
  assert.deepEqual(computeChangedUrls({ prevSitemapXml: stable, nextSitemapXml: released }), [scene]);
  assert.deepEqual(computeChangedUrls({ prevSitemapXml: released, nextSitemapXml: stable }), [scene]);
});

test("mapChangedFileToUrls maps KB index and nested articles accurately", () => {
  assert.deepEqual(mapChangedFileToUrls("website/content/kb/index.mdx"), [
    "https://mos.caldis.me/kb/en/",
  ]);
  assert.deepEqual(mapChangedFileToUrls("website/content/kb/index.zh.mdx"), [
    "https://mos.caldis.me/kb/zh/",
  ]);
  assert.deepEqual(mapChangedFileToUrls("website/content/kb/cli/index.mdx"), [
    "https://mos.caldis.me/kb/en/cli/",
  ]);
  assert.deepEqual(mapChangedFileToUrls("website/content/kb/tips/tuning.zh.mdx"), [
    "https://mos.caldis.me/kb/zh/tips/tuning/",
  ]);
  assert.deepEqual(mapChangedFileToUrls("website/app/privacy/page.tsx"), [
    "https://mos.caldis.me/privacy/",
  ]);
  assert.deepEqual(mapChangedFileToUrls("website/app/kb/page.tsx"), []);
});

test("buildIndexNowPayload conforms to official protocol fields", () => {
  const payload = buildIndexNowPayload(["https://mos.caldis.me/"]);
  assert.deepEqual(payload, {
    host: "mos.caldis.me",
    key: INDEXNOW_KEY,
    keyLocation: INDEXNOW_KEY_LOCATION,
    urlList: ["https://mos.caldis.me/"],
  });
});
