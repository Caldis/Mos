"use client";

import { useEffect } from "react";
import { useRouter } from "next/navigation";

// 静态导出无 middleware, locale 分流在客户端完成; 与主站 I18nProvider 共用
// localStorage "language" (zh / zh-Hant → 中文档, 其余 10 语言回退英文档)
export default function KBRedirect() {
  const router = useRouter();
  useEffect(() => {
    let language: string | null = null;
    try {
      language = window.localStorage.getItem("language");
    } catch {
      // storage 不可用则继续用浏览器语言判定
    }
    if (!language) {
      language = window.navigator.language?.toLowerCase() ?? "en";
    }
    const target = language.toLowerCase().startsWith("zh") ? "/kb/zh/" : "/kb/en/";
    router.replace(target);
  }, [router]);
  return null;
}
