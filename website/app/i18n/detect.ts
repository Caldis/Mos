export type Language =
  | "en"
  | "zh"
  | "zh-Hant"
  | "ja"
  | "ko"
  | "ru"
  | "de"
  | "pl"
  | "el"
  | "tr"
  | "uk"
  | "id";

export const DEFAULT_LANGUAGE: Language = "en";
export const LANGUAGE_STORAGE_KEY = "language";
export const I18N_PENDING_ATTR = "data-i18n-pending";
export const I18N_GATE_TIMEOUT_MS = 1500;
export const I18N_GATE_TIMER_KEY = "__mosI18nGateTimer";

export const SUPPORTED_LANGUAGES: readonly Language[] = [
  "en",
  "zh",
  "zh-Hant",
  "ja",
  "ko",
  "ru",
  "de",
  "pl",
  "el",
  "tr",
  "uk",
  "id",
];

export function isLanguage(value: string): value is Language {
  return (SUPPORTED_LANGUAGES as readonly string[]).includes(value);
}

function uniqStrings(items: string[]) {
  return Array.from(new Set(items.filter(Boolean)));
}

export function mapBrowserLanguageToSupported(langRaw: string): Language | null {
  const lang = langRaw.trim().toLowerCase();
  if (!lang) return null;

  // Chinese needs special handling for script/region.
  if (lang === "zh" || lang.startsWith("zh-") || lang.startsWith("zh_")) {
    const normalized = lang.replace(/_/g, "-");
    const isHant =
      normalized.includes("hant") ||
      normalized.startsWith("zh-hk") ||
      normalized.startsWith("zh-tw") ||
      normalized.startsWith("zh-mo");
    return isHant ? "zh-Hant" : "zh";
  }

  const primary = lang.split(/[-_]/)[0] ?? "";
  if (primary === "in") return "id"; // old Indonesian code

  const asLanguage = primary as Language;
  return SUPPORTED_LANGUAGES.includes(asLanguage) ? asLanguage : null;
}

export function defaultLanguageFromBrowser(): Language {
  const candidates =
    typeof navigator !== "undefined"
      ? uniqStrings([...(navigator.languages ?? []), navigator.language ?? ""])
      : [];

  for (const lang of candidates) {
    const mapped = mapBrowserLanguageToSupported(lang);
    if (mapped) return mapped;
  }

  return DEFAULT_LANGUAGE;
}

export function detectPreferredLanguage(): Language {
  try {
    const stored =
      typeof localStorage !== "undefined" ? localStorage.getItem(LANGUAGE_STORAGE_KEY) : null;
    if (stored && isLanguage(stored)) return stored;
  } catch {
    // Ignore storage access failures (e.g. restricted privacy modes).
  }
  return defaultLanguageFromBrowser();
}

export function clearI18nPendingGate(): void {
  if (typeof window === "undefined" || typeof document === "undefined") return;
  const win = window as unknown as Record<string, unknown>;
  const timer = win[I18N_GATE_TIMER_KEY];
  if (typeof timer === "number") {
    window.clearTimeout(timer);
    delete win[I18N_GATE_TIMER_KEY];
  }
  document.documentElement.removeAttribute(I18N_PENDING_ATTR);
}

// Synchronous <head> bootstrap script generated from the same constants as
// detectPreferredLanguage(). For non-English visitors, marks <html> before
// first paint so [data-i18n-gated] regions stay hidden until React commits the
// target locale, with a fallback timeout in case JS fails to load.
export const I18N_BOOTSTRAP_SCRIPT = `(function(){var k=${JSON.stringify(
  LANGUAGE_STORAGE_KEY,
)},def=${JSON.stringify(DEFAULT_LANGUAGE)},attr=${JSON.stringify(
  I18N_PENDING_ATTR,
)},tk=${JSON.stringify(I18N_GATE_TIMER_KEY)},sup=${JSON.stringify(
  SUPPORTED_LANGUAGES,
)},r=document.documentElement;function m(v){if(!v)return null;var s=String(v).trim().toLowerCase();if(!s)return null;if(s==="zh"||s.indexOf("zh-")===0||s.indexOf("zh_")===0){var n=s.replace(/_/g,"-");return(n.indexOf("hant")>=0||n.indexOf("zh-hk")===0||n.indexOf("zh-tw")===0||n.indexOf("zh-mo")===0)?"zh-Hant":"zh";}var p=s.split(/[-_]/)[0]||"";if(p==="in")return"id";return sup.indexOf(p)>=0?p:null;}var l=null;try{var st=localStorage.getItem(k);if(st&&sup.indexOf(st)>=0)l=st;}catch(e){}if(!l&&typeof navigator!=="undefined"){var c=[],nl=navigator.languages;if(nl)for(var i=0;i<nl.length;i++)c.push(nl[i]);if(navigator.language)c.push(navigator.language);for(var j=0;j<c.length;j++){var x=m(c[j]);if(x){l=x;break;}}}if(!l)l=def;if(l!==def){r.setAttribute(attr,"1");try{r.lang=l;}catch(e){}window[tk]=window.setTimeout(function(){r.removeAttribute(attr);delete window[tk];},${I18N_GATE_TIMEOUT_MS});}})();`;
