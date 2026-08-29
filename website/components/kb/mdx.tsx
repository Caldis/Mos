import defaultMdxComponents from "fumadocs-ui/mdx";
import type { MDXComponents } from "mdx/types";

// KB MDX 组件表: fumadocs 默认组件 + 站点级覆盖 (视觉贴齐 InfoPage 风格的
// 部分经 globals.css 的 --color-fd-* 令牌完成, 这里保留结构性覆盖入口)
export function getMDXComponents(components?: MDXComponents): MDXComponents {
  return {
    ...defaultMdxComponents,
    ...components,
  };
}
