"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";

// KB 语言切换 (en ↔ zh): 交换 /kb/{lang}/ 前缀并写入站点语言偏好
// (localStorage "language" 是主站 I18nProvider 的存储键, 值 en/zh 均为合法站点
// 语言 → 双向桥接: 在 KB 里切语言, 回到主站语言也跟着换)
export default function KBLanguageToggle() {
  const pathname = usePathname() ?? "/kb/en/";
  const isZh = pathname.startsWith("/kb/zh");
  const target = isZh
    ? pathname.replace(/^\/kb\/zh/, "/kb/en")
    : pathname.replace(/^\/kb\/en/, "/kb/zh");
  const nextLanguage = isZh ? "en" : "zh";

  return (
    <Link
      href={target}
      onClick={() => {
        try {
          window.localStorage.setItem("language", nextLanguage);
        } catch {
          // localStorage 不可用时静默跳过 (无痕窗口等); 路由切换仍然生效
        }
      }}
      className="font-mono text-xs uppercase tracking-[0.18em] text-white/60 transition-colors hover:text-white"
      aria-label={isZh ? "Switch to English" : "切换到中文"}
    >
      {isZh ? "EN" : "中文"}
    </Link>
  );
}
