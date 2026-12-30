"use client";

import { useEffect, useRef, useState } from "react";
import { usePathname, useRouter } from "next/navigation";

// 侧边栏底部单行: 语言下拉框 (flex-1) + 方形 GitHub 图标按钮 (shrink-0), 等高对齐.
// 语言切换按 /kb/{lang}/ 前缀路由, 并写入主站 I18nProvider 的 localStorage 键
// 完成双向桥接. 弹层外圆角 10px = 项圆角 6px + 内边距 4px, 保持等距缩放.

const LOCALES = [
  { locale: "en", label: "English" },
  { locale: "zh", label: "中文" },
] as const;

export default function KBSidebarFooter({ lang }: { lang: string }) {
  const router = useRouter();
  const pathname = usePathname() ?? `/kb/${lang}/`;
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (event: PointerEvent) => {
      if (rootRef.current && !rootRef.current.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener("pointerdown", onPointerDown);
    return () => document.removeEventListener("pointerdown", onPointerDown);
  }, [open]);

  const current = LOCALES.find((item) => item.locale === lang) ?? LOCALES[0];

  const switchTo = (locale: string) => {
    setOpen(false);
    if (locale === lang) return;
    try {
      window.localStorage.setItem("language", locale);
    } catch {
      // storage 不可用时仅执行路由切换
    }
    const target = pathname.replace(/^\/kb\/(en|zh)/, `/kb/${locale}`);
    router.push(target);
  };

  return (
    <div ref={rootRef} className="relative mt-2 flex items-stretch gap-2">
      {open && (
        <div
          role="listbox"
          aria-label={lang === "zh" ? "选择语言" : "Select language"}
          className="absolute bottom-full left-0 mb-2 w-[calc(100%-2.75rem)] space-y-1 rounded-[10px] border border-white/12 bg-[#0b0b0c] p-1 shadow-elevated"
        >
          {LOCALES.map((item) => (
            <button
              key={item.locale}
              type="button"
              role="option"
              aria-selected={item.locale === lang}
              onClick={() => switchTo(item.locale)}
              className={`flex w-full items-center rounded-md px-2.5 py-1.5 text-[13px] transition-colors ${
                item.locale === lang
                  ? "bg-white/10 text-white"
                  : "text-white/66 hover:bg-white/6 hover:text-white"
              }`}
            >
              {item.label}
            </button>
          ))}
        </div>
      )}

      <button
        type="button"
        aria-haspopup="listbox"
        aria-expanded={open}
        onClick={() => setOpen((value) => !value)}
        className="flex h-9 flex-1 items-center gap-2 rounded-lg border border-white/8 bg-white/[0.04] px-3 text-[13px] text-white/66 transition-colors hover:border-white/14 hover:text-white"
      >
        <svg aria-hidden="true" viewBox="0 0 24 24" className="h-4 w-4" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
          <path d="m5 8 6 6" /><path d="m4 14 6-6 2-3" /><path d="M2 5h12" /><path d="M7 2h1" />
          <path d="m22 22-5-10-5 10" /><path d="M14 18h6" />
        </svg>
        <span className="truncate">{current.label}</span>
        <svg aria-hidden="true" viewBox="0 0 24 24" className="ml-auto h-3.5 w-3.5 text-white/40" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
          <path d="m6 9 6 6 6-6" />
        </svg>
      </button>

      <a
        href="https://github.com/Caldis/Mos"
        target="_blank"
        rel="noopener noreferrer"
        aria-label="GitHub"
        className="grid h-9 w-9 shrink-0 place-items-center rounded-lg border border-white/8 bg-white/[0.04] transition-colors hover:border-white/14"
      >
        <svg aria-hidden="true" viewBox="0 0 24 24" className="h-4.5 w-4.5 text-white/66 transition-colors" fill="currentColor">
          <path d="M12 2c-5.52 0-10 4.58-10 10.23 0 4.52 2.87 8.35 6.84 9.7.5.1.68-.22.68-.48 0-.24-.01-.88-.01-1.72-2.78.62-3.37-1.37-3.37-1.37-.45-1.18-1.11-1.49-1.11-1.49-.91-.64.07-.63.07-.63 1.01.07 1.54 1.06 1.54 1.06.9 1.57 2.35 1.12 2.92.86.09-.67.35-1.12.64-1.38-2.22-.26-4.56-1.14-4.56-5.06 0-1.12.39-2.04 1.03-2.76-.1-.26-.45-1.3.1-2.72 0 0 .84-.28 2.75 1.05.8-.23 1.65-.35 2.5-.35.85 0 1.7.12 2.5.35 1.9-1.33 2.75-1.05 2.75-1.05.55 1.42.2 2.46.1 2.72.64.72 1.03 1.64 1.03 2.76 0 3.93-2.34 4.8-4.58 5.05.36.32.69.96.69 1.94 0 1.4-.01 2.52-.01 2.86 0 .26.18.58.69.48A10.3 10.3 0 0 0 22 12.23C22 6.58 17.52 2 12 2Z" />
        </svg>
      </a>
    </div>
  );
}
