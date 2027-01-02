import { defineConfig, defineDocs } from "fumadocs-mdx/config";
import rehypeSourceLine from "./lib/kb/devedit/rehype-source-line";

// Knowledge Base content collection (en default + .zh.mdx siblings)
export const docs = defineDocs({
  dir: process.env.NODE_ENV === "production" ? ".kb-public" : "content/kb",
});

export default defineConfig({
  mdxOptions: {
    // 开发期 WYSIWYG 编辑的行号插桩 (生产构建为恒等转换)
    rehypePlugins: (v) => [...v, rehypeSourceLine],
  },
});
