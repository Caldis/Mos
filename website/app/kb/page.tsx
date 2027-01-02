import type { Metadata } from "next";
import Link from "next/link";
import { source } from "@/lib/kb/source";

export const metadata: Metadata = {
  title: "Mos Knowledge Base",
  description:
    `Documentation for Mos: getting started, features, tips, ${source.getPage(["cli"], "en") ? "CLI, " : ""}compatibility, FAQ, troubleshooting and release notes.`,
  robots: { index: false },
};

// /kb/ 入口: 内联脚本在解析阶段立即按语言偏好重定向 (无内容闪烁);
// noscript 环境展示双语言入口链接
const redirectScript = `(function(){var l=null;try{l=localStorage.getItem("language")}catch(e){}l=l||(navigator.language||"en");location.replace(/^zh/i.test(l)?"/kb/zh/":"/kb/en/")})();`;

export default function KBIndexPage() {
  return (
    <main className="mx-auto flex min-h-screen max-w-xl flex-col items-start justify-center gap-6 px-5">
      <script dangerouslySetInnerHTML={{ __html: redirectScript }} />
      <noscript>
        <h1 className="font-display text-3xl text-white">Mos Knowledge Base</h1>
        <ul className="mt-6 space-y-2 text-white/72">
          <li>
            <Link className="underline underline-offset-4" href="/kb/en/">
              English documentation
            </Link>
          </li>
          <li>
            <Link className="underline underline-offset-4" href="/kb/zh/">
              中文文档
            </Link>
          </li>
        </ul>
      </noscript>
    </main>
  );
}
