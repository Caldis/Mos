import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { DocsBody, DocsDescription, DocsPage, DocsTitle } from "fumadocs-ui/page";
import { source } from "@/lib/kb/source";
import { getMDXComponents } from "@/components/kb/mdx";
import { SITE_URL } from "@/app/site";
import { loadDevEditKit } from "@/components/kb/devedit/load";

export function generateStaticParams() {
  return source.generateParams("slug", "lang");
}

export async function generateMetadata({
  params,
}: {
  params: Promise<{ lang: string; slug?: string[] }>;
}): Promise<Metadata> {
  const { lang, slug } = await params;
  const page = source.getPage(slug, lang);
  if (!page) notFound();
  const path = `/kb/${lang}/${(slug ?? []).join("/")}${slug?.length ? "/" : ""}`;
  const pathFor = (locale: string) =>
    `/kb/${locale}/${(slug ?? []).join("/")}${slug?.length ? "/" : ""}`;
  return {
    title: `${page.data.title} — Mos Knowledge Base`,
    description: page.data.description,
    metadataBase: SITE_URL,
    alternates: {
      canonical: path,
      languages: {
        en: pathFor("en"),
        zh: pathFor("zh"),
        "x-default": pathFor("en"),
      },
    },
    openGraph: {
      title: `${page.data.title} — Mos Knowledge Base`,
      description: page.data.description,
      type: "article",
      url: path,
      siteName: "Mos",
      locale: lang === "zh" ? "zh_CN" : "en_US",
    },
  };
}

/** 开发期编辑: zh 文件 ↔ en 文件的姊妹路径 */
function siblingOf(file: string): string {
  return file.endsWith(".zh.mdx")
    ? file.replace(/\.zh\.mdx$/, ".mdx")
    : file.replace(/\.mdx$/, ".zh.mdx");
}

export default async function Page({
  params,
}: {
  params: Promise<{ lang: string; slug?: string[] }>;
}) {
  const { lang, slug } = await params;
  const page = source.getPage(slug, lang);
  if (!page) notFound();
  const MDX = page.data.body;
  const kit = await loadDevEditKit();

  const body = (
    <DocsPage toc={page.data.toc} full={page.data.full}>
      <DocsTitle>
        {kit ? (
          <kit.DevFrontmatterField field="title" original={page.data.title ?? ""}>
            {page.data.title}
          </kit.DevFrontmatterField>
        ) : (
          page.data.title
        )}
      </DocsTitle>
      <DocsDescription>
        {kit ? (
          <kit.DevFrontmatterField field="description" original={page.data.description ?? ""}>
            {page.data.description}
          </kit.DevFrontmatterField>
        ) : (
          page.data.description
        )}
      </DocsDescription>
      <DocsBody>
        {kit && <kit.TopInsertZone />}
        <MDX components={getMDXComponents(kit?.mdxOverrides)} />
      </DocsBody>
    </DocsPage>
  );

  if (kit) {
    return (
      <kit.DevEditPage
        info={{
          file: page.path,
          lang,
          siblingFile: siblingOf(page.path),
          url: page.url,
        }}
      >
        {body}
      </kit.DevEditPage>
    );
  }
  return body;
}
