import { readAppcast, serialize } from "./appcast-xml.mjs";
export { extractReleaseTagFromItem } from "./appcast-xml.mjs";

export function filterAppcastXml(xml, publishedTags, { repo = "Caldis/Mos" } = {}) {
  const { doc, channel, items } = readAppcast(xml, repo);
  const kept = [];
  const dropped = [];
  for (const item of items) {
    const record = { tag: item.tag, version: item.build };
    if (item.tag === null || publishedTags.has(item.tag)) {
      kept.push(record);
    } else {
      dropped.push(record);
      channel.removeChild(item.node);
    }
  }
  return { xml: dropped.length ? serialize(doc) : xml, kept, dropped };
}

function parseNextLink(linkHeader) {
  if (!linkHeader) {
    return null;
  }
  for (const part of linkHeader.split(",")) {
    const match = part.match(/<([^>]+)>;\s*rel="next"/i);
    if (match) {
      return match[1];
    }
  }
  return null;
}

/**
 * Fetch all published (non-draft) GitHub releases by tag for `repo`.
 * Both stable and prerelease (beta/alpha) releases are included as long as draft === false.
 */
export async function fetchPublishedReleases({
  repo = "Caldis/Mos",
  token = process.env.GITHUB_TOKEN,
  apiBase = "https://api.github.com",
  fetchImpl = fetch,
  timeoutMs = 15000,
  maxPages = 20,
} = {}) {
  const headers = {
    Accept: "application/vnd.github+json",
    "User-Agent": "mos-pages-build",
  };
  if (token) {
    headers.Authorization = `Bearer ${token}`;
  }

  const published = new Map();
  let nextUrl = `${apiBase.replace(/\/+$/, "")}/repos/${repo}/releases?per_page=100&page=1`;

  for (let page = 0; page < maxPages && nextUrl; page += 1) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    let response;
    let releases;
    try {
      response = await fetchImpl(nextUrl, { headers, signal: controller.signal });
      if (!response.ok) throw new Error("GitHub API " + response.status + " " + response.statusText + " for " + nextUrl);
      releases = await response.json();
    } finally {
      clearTimeout(timer);
    }
    if (!Array.isArray(releases)) {
      throw new Error("Unexpected GitHub releases payload (expected array)");
    }

    for (const release of releases) {
      if (typeof release?.draft !== "boolean" || typeof release.tag_name !== "string" || !release.tag_name) {
        throw new Error("Incomplete release record from GitHub");
      }
      if (!release.draft) published.set(release.tag_name, release);
    }

    const linkNext = parseNextLink(response.headers?.get?.("link") ?? null);
    nextUrl = linkNext;
  }

  if (nextUrl) throw new Error("Incomplete published release list after " + maxPages + " pages");
  return published;
}

export async function fetchPublishedReleaseTags(options) {
  return new Set((await fetchPublishedReleases(options)).keys());
}
