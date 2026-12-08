import { loader } from "fumadocs-core/source";
import { docs } from "@/.source/server";
import { i18n } from "@/lib/kb/i18n";

// 正式版应用尚未发布 CLI 功能前, 在站点公开面隐藏 CLI 相关文档 (保留源文件不删除).
// 随 CLI 正式发布时清空该数组并恢复 meta.json / 站内链接即可一键开放.
const HIDDEN_KB_PREFIXES = ["cli/", "tips/provisioning"];

function isHiddenKBFile(path: string): boolean {
  return HIDDEN_KB_PREFIXES.some((prefix) => path === prefix || path.startsWith(prefix));
}

const rawSource = docs.toFumadocsSource();
const visibleSource = {
  files: rawSource.files.filter((file) => !isHiddenKBFile(file.path)),
};

// Design lynchpin: fumadocs' default i18n URL scheme is /{lang}/kb/{slug},
// which does not match our app/kb/[lang]/ route tree. The custom `url`
// emits /kb/{lang}/{slug} so sidebar/breadcrumb/search links line up.
export const source = loader({
  source: visibleSource,
  baseUrl: "/kb",
  i18n,
  url: (slugs, locale) => "/kb/" + [locale ?? i18n.defaultLanguage, ...slugs].join("/"),
});
