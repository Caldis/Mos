import type { Metadata } from "next";
import Link from "next/link";
import KBRedirect from "./redirect-client";

export const metadata: Metadata = {
  title: "Mos Knowledge Base",
  description:
    "Documentation for Mos: getting started, features, tips, CLI, compatibility, FAQ, troubleshooting and release notes.",
};

// /kb/ 入口: 客户端按站点语言偏好跳转 (zh* → /kb/zh/, 其余 → /kb/en/);
// noscript/SEO 兜底为双语言静态链接
export default function KBIndexPage() {
  return (
    <main className="mx-auto flex min-h-screen max-w-xl flex-col items-start justify-center gap-6 px-5">
      <KBRedirect />
      <h1 className="font-display text-3xl text-white">Mos Knowledge Base</h1>
      <ul className="space-y-2 text-white/72">
        <li>
          <Link className="underline underline-offset-4 hover:text-white" href="/kb/en/">
            English documentation
          </Link>
        </li>
        <li>
          <Link className="underline underline-offset-4 hover:text-white" href="/kb/zh/">
            中文文档
          </Link>
        </li>
      </ul>
    </main>
  );
}
