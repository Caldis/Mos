import Image from "next/image";
import type { BaseLayoutProps } from "fumadocs-ui/layouts/shared";
import logo512 from "@/assets/image/logo-512.png";

// KB 布局共享配置. 站点永久深色单色, 主题切换禁用 (globals.css 直接把
// --color-fd-* 钉在站点令牌上). 品牌区与首页同构: logo + site-brand-title.
export function baseOptions(lang: string): BaseLayoutProps {
  return {
    nav: {
      title: (
        <span className="flex items-center gap-1">
          <Image
            src={logo512}
            alt="Mos app icon"
            width={26}
            height={26}
            className="rounded-[8px] object-contain"
          />
          {/* site-brand-title 作用于父级: 两段文本共用同一字体; items-baseline 对齐基线 */}
          <span className="site-brand-title flex items-baseline gap-1.5 font-normal tracking-[-0.02em]">
            <span className="text-lg leading-none text-white">Mos</span>
            <span className="text-sm leading-none text-white/46">
              {lang === "zh" ? "知识库" : "Knowledge Base"}
            </span>
          </span>
        </span>
      ),
      url: `/kb/${lang}/`,
    },
    links: [
      {
        text: lang === "zh" ? "返回主站" : "Mos home",
        url: "/",
      },
    ],
    themeSwitch: { enabled: false },
  };
}
