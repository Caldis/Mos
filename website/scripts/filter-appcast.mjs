const ITEM_RE = /<item\b[\s\S]*?<\/item>/g;
const ENCLOSURE_RE = /<enclosure\b[\s\S]*?\/?>/i;
const URL_ATTR_RE = /\burl="([^"]+)"/i;
const VERSION_ATTR_RE = /\bsparkle:version="([^"]+)"/i;

function escapeRegex(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/**
 * Extract the GitHub release tag from an appcast <item>'s <enclosure url="...">.
 * Returns null if the enclosure does not point to a GitHub release asset for `repo`.
 */
export function extractReleaseTagFromItem(itemXml, repo = "Caldis/Mos") {
  const enclosureMatch = itemXml.match(ENCLOSURE_RE);
  if (!enclosureMatch) {
    return null;
  }
  const urlMatch = enclosureMatch[0].match(URL_ATTR_RE);
  if (!urlMatch) {
    return null;
  }
  const url = urlMatch[1];
  const pattern = new RegExp(
    `^https://github\\.com/${escapeRegex(repo)}/releases/download/([^/]+)/`,
    "i"
  );
  const tagMatch = url.match(pattern);
  if (!tagMatch) {
    return null;
  }
  try {
    return decodeURIComponent(tagMatch[1]);
  } catch {
    return tagMatch[1];
  }
}

function extractVersionFromItem(itemXml) {
  const match = itemXml.match(VERSION_ATTR_RE);
  return match ? match[1] : "";
}

/**
 * Filter appcast.xml so only items whose GitHub release tag is in `publishedTags`
 * (or items whose enclosure does not point to a GitHub release URL for `repo`)
 * are included in the output.
 */
export function filterAppcastXml(xml, publishedTags, { repo = "Caldis/Mos" } = {}) {
  const matches = Array.from(xml.matchAll(ITEM_RE));
  if (matches.length === 0) {
    return { xml, kept: [], dropped: [] };
  }

  const firstStart = matches[0].index;
  const lastMatch = matches[matches.length - 1];
  const lastEnd = lastMatch.index + lastMatch[0].length;
  const prefix = xml.slice(0, firstStart);
  const suffix = xml.slice(lastEnd);

  const keptItems = [];
  const kept = [];
  const dropped = [];

  for (const match of matches) {
    const itemXml = match[0];
    const tag = extractReleaseTagFromItem(itemXml, repo);
    const version = extractVersionFromItem(itemXml);

    if (tag === null || publishedTags.has(tag)) {
      keptItems.push(itemXml.trim());
      kept.push({ tag, version });
    } else {
      dropped.push({ tag, version });
    }
  }

  if (dropped.length === 0) {
    return { xml, kept, dropped };
  }

  const body = keptItems.join("\n\n    ");
  let output = prefix + body + suffix;
  if (!output.endsWith("\n")) {
    output += "\n";
  }

  return { xml: output, kept, dropped };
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
 * Fetch all published (non-draft) GitHub release tags for `repo`.
 * Both stable and prerelease (beta/alpha) releases are included as long as draft === false.
 */
export async function fetchPublishedReleaseTags({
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

  const publishedTags = new Set();
  let nextUrl = `${apiBase.replace(/\/+$/, "")}/repos/${repo}/releases?per_page=100&page=1`;

  for (let page = 0; page < maxPages && nextUrl; page += 1) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    let response;
    try {
      response = await fetchImpl(nextUrl, { headers, signal: controller.signal });
    } finally {
      clearTimeout(timer);
    }

    if (!response.ok) {
      throw new Error(`GitHub API ${response.status} ${response.statusText} for ${nextUrl}`);
    }

    const releases = await response.json();
    if (!Array.isArray(releases)) {
      throw new Error("Unexpected GitHub releases payload (expected array)");
    }

    for (const release of releases) {
      if (
        release &&
        release.draft === false &&
        typeof release.tag_name === "string" &&
        release.tag_name.length > 0
      ) {
        publishedTags.add(release.tag_name);
      }
    }

    const linkNext = parseNextLink(response.headers?.get?.("link") ?? null);
    nextUrl = linkNext;
  }

  return publishedTags;
}
