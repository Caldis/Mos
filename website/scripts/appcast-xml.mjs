import { DOMParser, onWarningStopParsing, XMLSerializer } from "@xmldom/xmldom";

export const SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle";
export const serialize = node => new XMLSerializer().serializeToString(node);

function parseXml(xml) {
  return new DOMParser({ onError: onWarningStopParsing }).parseFromString(xml, "application/xml");
}

export function child(element, name, namespace = null) {
  return Array.from(element.childNodes).find(node =>
    node.nodeType === 1 && node.localName === name && node.namespaceURI === namespace);
}

function tagFromEnclosure(enclosure, repo) {
  const value = enclosure?.getAttribute("url") || "";
  const prefix = "https://github.com/" + repo + "/releases/download/";
  if (!value.toLowerCase().startsWith(prefix.toLowerCase())) return null;
  const parts = value.slice(prefix.length).split("/");
  if (parts.length !== 2 || !parts[0] || !parts[1]) throw new Error("Invalid release asset URL: " + value);
  return decodeURIComponent(parts[0]);
}

function readItem(node, repo) {
  const enclosure = child(node, "enclosure");
  const field = name => child(node, name, SPARKLE)?.textContent.trim() ||
    enclosure?.getAttributeNS(SPARKLE, name) || "";
  return {
    node, enclosure, description: child(node, "description"), tag: tagFromEnclosure(enclosure, repo),
    build: field("version"), short: field("shortVersionString"), channel: field("channel"),
  };
}

export function readAppcast(xml, repo = "Caldis/Mos") {
  const doc = parseXml(xml);
  const channel = child(doc.documentElement, "channel");
  if (doc.documentElement.tagName !== "rss" || !channel) throw new Error("Expected an RSS appcast channel");
  const items = Array.from(channel.childNodes)
    .filter(node => node.nodeType === 1 && node.tagName === "item").map(node => readItem(node, repo));
  return { doc, channel, items };
}

export function extractReleaseTagFromItem(xml, repo = "Caldis/Mos") {
  return readAppcast('<rss xmlns:sparkle="' + SPARKLE + '"><channel>' + xml + "</channel></rss>", repo).items[0]?.tag ?? null;
}

export function setNotes(element, html) {
  element.textContent = "";
  const doc = element.ownerDocument;
  // A literal CDATA terminator can be represented by an ordinary escaped XML text node.
  element.appendChild(html.includes("]]>") ? doc.createTextNode(html) : doc.createCDATASection(html));
}

export function buildParts(value) {
  if (!/^\d+(?:\.\d+)*$/.test(value)) throw new Error("Invalid Sparkle build number: " + value);
  return value.split(".").map(BigInt);
}

export function checkReleaseTag(tag, { short, build, channel }) {
  const tagChannel = /-(beta|alpha)(?:-|$)/.exec(tag)?.[1] || "";
  if (tagChannel !== channel) throw new Error(tag + ": release tag and channel disagree");
  const version = /^v?(\d+\.\d+\.\d+)(?:-(?:beta|alpha)-(\d+(?:\.\d+)*))?$/.exec(tag);
  if (version && (version[1] !== short || (version[2] && version[2] !== build))) {
    throw new Error(tag + ": release tag disagrees with the archive version or build");
  }
}

export function compareBuilds(left, right) {
  const a = buildParts(left);
  const b = buildParts(right);
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const diff = (a[i] ?? 0n) - (b[i] ?? 0n);
    if (diff !== 0n) return diff > 0n ? 1 : -1;
  }
  return 0;
}
