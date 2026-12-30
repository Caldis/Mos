import { readFileSync } from "node:fs";
import { join } from "node:path";
import { DOMParser, onWarningStopParsing } from "@xmldom/xmldom";
import MarkdownIt from "markdown-it";

const markdown = new MarkdownIt({ html: false, xhtmlOut: true });

export function notesPath(directory, tag) {
  if (!/^[\w.-]+$/.test(tag)) throw new Error("Invalid release tag: " + tag);
  return join(directory, tag + ".md");
}

export function parseNotes(html) {
  const doc = new DOMParser({ onError: onWarningStopParsing })
    .parseFromString("<html><body>" + html + "</body></html>", "text/html");
  return doc.getElementsByTagName("body")[0];
}

// Both the historical inline notes and newly rendered Markdown have one top-level
// language separator. Require actual change bullets in each half: the headings
// and troubleshooting links alone are present even in an unfinished draft.
export function checkBilingualNotes(html, tag) {
  const body = parseNotes(html);
  const halves = [[], []];
  let half = 0;
  for (const element of Array.from(body.childNodes)) {
    if (element.nodeType !== 1) continue;
    if (element.tagName === "hr") {
      if (++half > 1) throw new Error(tag + ": expected one language separator");
    } else {
      for (const item of Array.from(element.getElementsByTagName("li"))) {
        halves[half].push(item.textContent);
      }
    }
  }
  if (!halves[0].some(text => /\p{Script=Han}/u.test(text)) ||
      !halves[1].some(text => /[a-z]{2}/i.test(text))) {
    throw new Error(tag + ": include Chinese and English change bullets separated by a horizontal rule");
  }
}

export function readReleaseNotes(directory, tag) {
  const path = notesPath(directory, tag);
  const source = readFileSync(path, "utf8");
  const html = markdown.render(source).trim();
  checkBilingualNotes(html, path);
  return { source, html };
}
