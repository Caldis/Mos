import { defineConfig, defineDocs } from "fumadocs-mdx/config";

// Knowledge Base content collection (en default + .zh.mdx siblings)
export const docs = defineDocs({ dir: "content/kb" });

export default defineConfig();
