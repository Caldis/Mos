"use client";

import { createContext, useContext, type ReactNode } from "react";

// 页面级源文件上下文: 服务端 page.tsx (dev 分支) 注入, 块级编辑组件消费

export interface DevEditPageInfo {
  /** 内容目录相对路径, e.g. "faq/index.zh.mdx" */
  file: string;
  lang: string;
  siblingFile: string;
  url: string;
}

const DevEditPageContext = createContext<DevEditPageInfo | null>(null);

export function useDevEditPage() {
  return useContext(DevEditPageContext);
}

export default function DevEditPage({
  info,
  children,
}: {
  info: DevEditPageInfo;
  children: ReactNode;
}) {
  return (
    <DevEditPageContext.Provider value={info}>{children}</DevEditPageContext.Provider>
  );
}
