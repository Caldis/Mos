import type { ReactNode } from "react";
import { RootProvider } from "fumadocs-ui/provider/next";
import { DocsLayout } from "fumadocs-ui/layouts/docs";
import { source } from "@/lib/kb/source";
import { i18n, i18nUI } from "@/lib/kb/i18n";
import { baseOptions } from "@/lib/kb/layout.shared";
import KBNavTitle from "@/components/kb/KBNavTitle";
import KBSidebarFooter from "@/components/kb/KBSidebarFooter";
import { loadDevEditKit } from "@/components/kb/devedit/load";

// 静态导出: 仅 en/zh 两棵路由树, 无 middleware (locale 由显式 URL 段承载)
export function generateStaticParams() {
  return i18n.languages.map((lang) => ({ lang }));
}
export const dynamicParams = false;

export default async function KBLayout({
  params,
  children,
}: {
  params: Promise<{ lang: string }>;
  children: ReactNode;
}) {
  const { lang } = await params;
  const kit = await loadDevEditKit();
  const layout = (
    <RootProvider
      i18n={i18nUI.provider(lang)}
      theme={{ enabled: false }}
      search={{ options: { type: "static", api: "/api/kb-search" } }}
    >
      {/* fumadocs 要求的 body 级布局样式, 以包装层等价提供 (body 归根布局所有) */}
      <div className="flex min-h-screen flex-col">
        <DocsLayout
          tree={source.getPageTree(lang)}
          {...baseOptions(lang)}
          sidebar={{
            defaultOpenLevel: 1,
            banner: kit ? <kit.DevEditSaveBar /> : undefined,
            footer: <KBSidebarFooter lang={lang} />,
          }}
          slots={{ navTitle: KBNavTitle, languageSelect: false }}
        >
          {children}
        </DocsLayout>
      </div>
    </RootProvider>
  );
  // 开发期 WYSIWYG 编辑 (生产构建 loadDevEditKit 分支被死代码消除)
  return kit ? <kit.DevEditProvider>{layout}</kit.DevEditProvider> : layout;
}
