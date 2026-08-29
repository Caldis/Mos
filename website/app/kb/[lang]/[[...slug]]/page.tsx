import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { DocsBody, DocsDescription, DocsPage, DocsTitle } from "fumadocs-ui/page";
import { source } from "@/lib/kb/source";
import { getMDXComponents } from "@/components/kb/mdx";
import { SITE_URL } from "@/app/site";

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
  };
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
  return (
    <DocsPage toc={page.data.toc} full={page.data.full}>
      <DocsTitle>{page.data.title}</DocsTitle>
      <DocsDescription>{page.data.description}</DocsDescription>
      <DocsBody>
        <MDX components={getMDXComponents()} />
      </DocsBody>
    </DocsPage>
  );
}
