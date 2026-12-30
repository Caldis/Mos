import { defineI18n } from "fumadocs-core/i18n";
import { defineI18nUI } from "fumadocs-ui/i18n";

// KB locales: en (default) + zh. The site's other locales fall back to /kb/en/.
// `dot` parser (default): page.mdx = en, page.zh.mdx = zh.
export const i18n = defineI18n({
  defaultLanguage: "en",
  languages: ["en", "zh"],
  hideLocale: "never",
});

// UI chrome translations. Untranslated keys fall back to the English source
// strings; KB content itself is fully bilingual.
export const i18nUI = defineI18nUI(i18n, {
  en: { displayName: "English" },
  zh: { displayName: "中文" },
});
