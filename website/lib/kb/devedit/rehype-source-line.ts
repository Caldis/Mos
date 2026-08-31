import type { Element, Root } from "hast";

// 开发期行号插桩: 为块级元素注入源 MDX 行号 (data-mdx-line / data-mdx-endline).
// MDX 编译会把这些属性作为 props 传给被覆盖的组件, 编辑器据此定位源码.
// 生产构建 (NODE_ENV !== development) 返回恒等转换, 产物零污染.
// JSX 内嵌组件 (如 CLISchemaReference) 无 position, 天然落在编辑范围之外;
// 但 JSX 元素 (如 <Callout>) 的 markdown 子块仍有 position, 必须递归进入,
// 否则卡片内段落拿不到行号而不可编辑.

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

interface NodeWithChildren {
  type: string;
  children?: unknown[];
}

function visit(node: Root | Element | NodeWithChildren) {
  if (!("children" in node) || !Array.isArray(node.children)) return;
  for (const child of node.children as NodeWithChildren[]) {
    if (child.type === "element") {
      const element = child as unknown as Element;
      if (BLOCK_TAGS.has(element.tagName) && element.position?.start?.line) {
        element.properties ??= {};
        element.properties["data-mdx-line"] = String(element.position.start.line);
        if (element.position.end?.line) {
          element.properties["data-mdx-endline"] = String(element.position.end.line);
        }
      }
      visit(element);
    } else if (child.type === "mdxJsxFlowElement" || child.type === "mdxJsxTextElement") {
      // JSX 容器 (Callout 等): 自身不插桩, 子树继续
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
