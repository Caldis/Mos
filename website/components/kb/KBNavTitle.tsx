"use client";

import type { ComponentProps } from "react";
import Image from "next/image";
import Link from "next/link";
import { useParams } from "next/navigation";
import logo512 from "@/assets/image/logo-512.png";

// KB 左上角品牌区: 仅 Logo + "Mos" 链接到主站首页 (/), 后缀 "知识库" / "Knowledge Base" 不作为链接.
export default function KBNavTitle({ className }: ComponentProps<"a">) {
  const params = useParams<{ lang?: string }>();
  const isZh = params?.lang === "zh";

  return (
    <div className={className}>
      <span className="flex items-center gap-1">
        <Link
          href="/"
          aria-label="Mos"
          tabIndex={-1}
          className="inline-flex shrink-0 transition-opacity hover:opacity-80"
        >
          <Image
            src={logo512}
            alt="Mos app icon"
            width={26}
            height={26}
            className="rounded-[8px] object-contain"
          />
        </Link>
        {/* 与原布局保持一致: 图标与文本组垂直居中, 两段文本自身按基线对齐 */}
        <span className="site-brand-title flex items-baseline gap-1.5 font-normal tracking-[-0.02em]">
          <Link
            href="/"
            className="text-lg leading-none text-white transition-opacity hover:opacity-80"
          >
            Mos
          </Link>
          <span className="text-sm leading-none text-white/46">
            {isZh ? "知识库" : "Knowledge Base"}
          </span>
        </span>
      </span>
    </div>
  );
}
