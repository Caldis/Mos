// Shared cached Intl formatters for wall components (NotesCanvas, noteLayout, WallReview).
// Intl formatters are expensive to construct (~0.1–1ms each), so cache one per language.

const rtfCache = new Map<string, Intl.RelativeTimeFormat>();
export function getRtf(lang: string): Intl.RelativeTimeFormat {
  let f = rtfCache.get(lang);
  if (!f) {
    f = new Intl.RelativeTimeFormat(lang, { numeric: "auto" });
    rtfCache.set(lang, f);
  }
  return f;
}

const dtfCache = new Map<string, Intl.DateTimeFormat>();
export function getDtf(lang: string): Intl.DateTimeFormat {
  let f = dtfCache.get(lang);
  if (!f) {
    f = new Intl.DateTimeFormat(lang, { dateStyle: "medium", timeStyle: "short" });
    dtfCache.set(lang, f);
  }
  return f;
}

// Localized relative time ("2h ago" / "2小时前") via Intl — no extra i18n keys.
export function relativeTime(ms: number, lang: string, now = Date.now()): string {
  const rtf = getRtf(lang);
  const sec = Math.round((ms - now) / 1000); // negative = past
  const a = Math.abs(sec);
  if (a < 60) return rtf.format(sec, "second");
  if (a < 3600) return rtf.format(Math.round(sec / 60), "minute");
  if (a < 86400) return rtf.format(Math.round(sec / 3600), "hour");
  if (a < 2592000) return rtf.format(Math.round(sec / 86400), "day");
  if (a < 31536000) return rtf.format(Math.round(sec / 2592000), "month");
  return rtf.format(Math.round(sec / 31536000), "year");
}
