import type { Element, Root } from "hast";

// 开发期行号插桩: 为块级元素注入源 MDX 行号 (data-mdx-line / data-mdx-endline).
// MDX 编译会把这些属性作为 props 传给被覆盖的组件, 编辑器据此定位源码.
// 生产构建 (NODE_ENV !== development) 返回恒等转换, 产物零污染.
// JSX 内嵌组件 (如 CLISchemaReference) 无 position, 天然落在编辑范围之外.

const BLOCK_TAGS = new Set([
  "p",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "li",
  "blockquote",
  "pre",
  "table",
]);

function visit(node: Root | Element) {
  if ("children" in node) {
    for (const child of node.children) {
      if (child.type !== "element") continue;
      if (BLOCK_TAGS.has(child.tagName) && child.position?.start?.line) {
        child.properties ??= {};
        child.properties["data-mdx-line"] = String(child.position.start.line);
        if (child.position.end?.line) {
          child.properties["data-mdx-endline"] = String(child.position.end.line);
        }
      }
      visit(child);
    }
  }
}

export default function rehypeSourceLine() {
  if (process.env.NODE_ENV !== "development") {
    return () => {};
  }
  return (tree: Root) => {
    visit(tree);
  };
}
