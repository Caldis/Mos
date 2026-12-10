// Standalone regression check for the pre-paint i18n anti-flicker gate.
// Run: node scripts/verify-i18n-gate.mjs   (Node 24 strips the imported .ts types)
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import vm from "node:vm";
import {
  I18N_BOOTSTRAP_SCRIPT,
  I18N_GATE_TIMEOUT_MS,
  I18N_GATE_TIMER_KEY,
  I18N_PENDING_ATTR,
  LANGUAGE_STORAGE_KEY,
  clearI18nPendingGate,
  detectPreferredLanguage,
} from "../app/i18n/detect.ts";

function runBootstrap({ stored = null, throwStorage = false, languages = [], language = "" }) {
  const attrs = new Map();
  let langAttr = "en";
  let nextTimerId = 1;
  const timers = new Map();

  const root = {
    get lang() {
      return langAttr;
    },
    set lang(v) {
      langAttr = String(v);
    },
    setAttribute(k, v) {
      attrs.set(k, String(v));
    },
    getAttribute(k) {
      return attrs.has(k) ? attrs.get(k) : null;
    },
    removeAttribute(k) {
      attrs.delete(k);
    },
  };

  const sandbox = {
    document: { documentElement: root },
    navigator: { languages, language },
    localStorage: {
      getItem(k) {
        if (throwStorage) throw new Error("SecurityError");
        return k === LANGUAGE_STORAGE_KEY ? stored : null;
      },
    },
    setTimeout(fn, ms) {
      const id = nextTimerId++;
      timers.set(id, { fn, ms });
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
  };
  sandbox.window = sandbox;

  vm.runInNewContext(I18N_BOOTSTRAP_SCRIPT, sandbox);

  return { sandbox, root, attrs, timers };
}

function runTsDetect({ stored = null, throwStorage = false, languages = [], language = "" }) {
  const prevNavigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const prevStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  Object.defineProperty(globalThis, "navigator", {
    configurable: true,
    value: { languages, language },
  });
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem(k) {
        if (throwStorage) throw new Error("SecurityError");
        return k === LANGUAGE_STORAGE_KEY ? stored : null;
      },
    },
  });

  try {
    return detectPreferredLanguage();
  } finally {
    if (prevNavigator) Object.defineProperty(globalThis, "navigator", prevNavigator);
    else delete globalThis.navigator;
    if (prevStorage) Object.defineProperty(globalThis, "localStorage", prevStorage);
    else delete globalThis.localStorage;
  }
}

const CASES = [
  { name: "default English browser", input: { languages: ["en-US", "en"], language: "en-US" }, expected: "en" },
  { name: "unsupported browser locale falls back to en", input: { languages: ["fr-FR", "es-ES"], language: "fr-FR" }, expected: "en" },
  { name: "Simplified Chinese zh-CN", input: { languages: ["zh-CN", "en"], language: "zh-CN" }, expected: "zh" },
  { name: "Simplified Chinese zh-Hans-SG", input: { languages: ["zh-Hans-SG"], language: "zh-Hans-SG" }, expected: "zh" },
  { name: "Traditional Chinese zh-TW", input: { languages: ["zh-TW"], language: "zh-TW" }, expected: "zh-Hant" },
  { name: "Traditional Chinese zh-HK", input: { languages: ["zh-HK"], language: "zh-HK" }, expected: "zh-Hant" },
  { name: "Traditional Chinese zh_Hant_MO", input: { languages: ["zh_Hant_MO"], language: "zh_Hant_MO" }, expected: "zh-Hant" },
  { name: "Japanese", input: { languages: ["ja-JP"], language: "ja" }, expected: "ja" },
  { name: "Korean", input: { languages: ["ko-KR"], language: "ko" }, expected: "ko" },
  { name: "Russian", input: { languages: ["ru-RU"], language: "ru" }, expected: "ru" },
  { name: "German", input: { languages: ["de-AT"], language: "de" }, expected: "de" },
  { name: "Polish", input: { languages: ["pl-PL"], language: "pl" }, expected: "pl" },
  { name: "Greek", input: { languages: ["el-GR"], language: "el" }, expected: "el" },
  { name: "Turkish", input: { languages: ["tr-TR"], language: "tr" }, expected: "tr" },
  { name: "Ukrainian", input: { languages: ["uk-UA"], language: "uk" }, expected: "uk" },
  { name: "Indonesian modern code", input: { languages: ["id-ID"], language: "id" }, expected: "id" },
  { name: "Indonesian legacy in code", input: { languages: ["in-ID"], language: "in-ID" }, expected: "id" },
  { name: "stored English overrides Chinese browser", input: { stored: "en", languages: ["zh-CN"], language: "zh-CN" }, expected: "en" },
  { name: "stored Japanese overrides English browser", input: { stored: "ja", languages: ["en-US"], language: "en-US" }, expected: "ja" },
  { name: "invalid stored locale falls back to browser", input: { stored: "xx-invalid", languages: ["zh-CN"], language: "zh-CN" }, expected: "zh" },
  { name: "storage exception falls back to browser", input: { throwStorage: true, languages: ["zh-CN"], language: "zh-CN" }, expected: "zh" },
  { name: "prefers first supported language in navigator.languages", input: { languages: ["fr-FR", "de-DE", "zh-CN"], language: "fr-FR" }, expected: "de" },
];

for (const tc of CASES) {
  const tsResult = runTsDetect(tc.input);
  assert.equal(tsResult, tc.expected, `[TS] ${tc.name}`);

  const { sandbox, root, attrs, timers } = runBootstrap(tc.input);
  if (tc.expected === "en") {
    assert.equal(attrs.has(I18N_PENDING_ATTR), false, `[Bootstrap] ${tc.name} must not set pending gate`);
    assert.equal(root.lang, "en", `[Bootstrap] ${tc.name} keeps lang="en"`);
    assert.equal(timers.size, 0, `[Bootstrap] ${tc.name} schedules no fallback timer`);
  } else {
    assert.equal(attrs.get(I18N_PENDING_ATTR), "1", `[Bootstrap] ${tc.name} sets pending gate`);
    assert.equal(root.lang, tc.expected, `[Bootstrap] ${tc.name} sets root.lang`);
    assert.equal(timers.size, 1, `[Bootstrap] ${tc.name} schedules fallback timer`);
    const timerEntry = Array.from(timers.values())[0];
    assert.equal(timerEntry.ms, I18N_GATE_TIMEOUT_MS, `[Bootstrap] ${tc.name} timer duration`);

    // Verify fallback timeout reveals content if JS hydration fails.
    timerEntry.fn();
    assert.equal(attrs.has(I18N_PENDING_ATTR), false, `[Bootstrap] ${tc.name} timeout removes pending gate`);
    assert.equal(I18N_GATE_TIMER_KEY in sandbox, false, `[Bootstrap] ${tc.name} timeout cleans timer key`);
  }
}

// Verify clearI18nPendingGate() cancels timer and removes attribute.
{
  const { sandbox, root, attrs, timers } = runBootstrap({ languages: ["zh-CN"], language: "zh-CN" });
  assert.equal(attrs.get(I18N_PENDING_ATTR), "1");
  assert.equal(timers.size, 1);

  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  Object.defineProperty(globalThis, "window", { configurable: true, value: sandbox });
  Object.defineProperty(globalThis, "document", { configurable: true, value: { documentElement: root } });
  try {
    clearI18nPendingGate();
  } finally {
    if (prevWindow) Object.defineProperty(globalThis, "window", prevWindow);
    else delete globalThis.window;
    if (prevDocument) Object.defineProperty(globalThis, "document", prevDocument);
    else delete globalThis.document;
  }

  assert.equal(attrs.has(I18N_PENDING_ATTR), false, "clearI18nPendingGate removes pending attr");
  assert.equal(timers.size, 0, "clearI18nPendingGate cancels fallback timer");
  assert.equal(I18N_GATE_TIMER_KEY in sandbox, false, "clearI18nPendingGate cleans timer key");
}

// Static export HTML assertions (when `out/` has been built).
const outDir = join(process.cwd(), "out");
const indexHtmlPath = join(outDir, "index.html");
if (existsSync(indexHtmlPath)) {
  const indexHtml = readFileSync(indexHtmlPath, "utf8");
  const headEnd = indexHtml.indexOf("</head>");
  const bootstrapIdx = indexHtml.indexOf('id="i18n-bootstrap"');
  assert.ok(headEnd > 0 && bootstrapIdx > 0 && bootstrapIdx < headEnd, "i18n-bootstrap script must be inside <head>");
  assert.match(indexHtml, /<header[^>]*data-i18n-gated/, "homepage <header> must be i18n-gated");
  assert.match(indexHtml, /<main[^>]*data-i18n-gated/, "homepage <main> must be i18n-gated");

  const wallHtmlPath = join(outDir, "wall", "index.html");
  if (existsSync(wallHtmlPath)) {
    const wallHtml = readFileSync(wallHtmlPath, "utf8");
    assert.match(wallHtml, /<header[^>]*data-i18n-gated/, "wall <header> must be i18n-gated");
  }

  const kbZhPath = join(outDir, "kb", "zh", "index.html");
  if (existsSync(kbZhPath)) {
    const kbZhHtml = readFileSync(kbZhPath, "utf8");
    assert.equal(kbZhHtml.includes("data-i18n-gated"), false, "/kb/zh/ must not be gated by client i18n");
  }
}

console.log(`i18n gate checks passed (${CASES.length} locale cases)`);
