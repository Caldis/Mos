import { createFromSource } from "fumadocs-core/search/server";
import { source } from "@/lib/kb/source";

// 静态导出: 搜索索引在构建期物化到 /api/kb-search, 检索在浏览器端完成.
// 中文经默认 multilingual 模式的 Unicode 分词, 零配置可搜.
export const revalidate = false;

export const { staticGET: GET } = createFromSource(source);
