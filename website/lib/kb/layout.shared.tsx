import type { BaseLayoutProps } from "fumadocs-ui/layouts/shared";
import KBLanguageToggle from "@/components/kb/KBLanguageToggle";

// KB 布局共享配置. 站点永久深色单色, 主题切换禁用 (globals.css 直接把
// --color-fd-* 钉在站点令牌上).
export function baseOptions(lang: string): BaseLayoutProps {
  return {
    nav: {
      title: (
        <span className="font-display text-base tracking-tight text-white">
          Mos <span className="text-white/46">{lang === "zh" ? "知识库" : "Knowledge Base"}</span>
        </span>
      ),
      url: `/kb/${lang}/`,
    },
    githubUrl: "https://github.com/Caldis/Mos",
    links: [
      {
        text: lang === "zh" ? "返回主站" : "mos.caldis.me",
        url: "/",
      },
      {
        type: "custom",
        secondary: true,
        children: <KBLanguageToggle />,
      },
    ],
    themeSwitch: { enabled: false },
  };
}
