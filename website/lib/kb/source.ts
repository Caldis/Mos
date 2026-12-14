import { loader } from "fumadocs-core/source";
import { docs } from "@/.source/server";
import { i18n } from "@/lib/kb/i18n";

const rawSource = docs.toFumadocsSource();

// Design lynchpin: fumadocs' default i18n URL scheme is /{lang}/kb/{slug},
// which does not match our app/kb/[lang]/ route tree. The custom `url`
// emits /kb/{lang}/{slug} so sidebar/breadcrumb/search links line up.
export const source = loader({
  source: rawSource,
  baseUrl: "/kb",
  i18n,
  url: (slugs, locale) => "/kb/" + [locale ?? i18n.defaultLanguage, ...slugs].join("/"),
});
