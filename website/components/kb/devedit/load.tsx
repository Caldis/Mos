import type { ComponentType, ReactNode } from "react";
import type { MDXComponents } from "mdx/types";
import { Callout } from "fumadocs-ui/components/callout";
import type { DevEditPageInfo } from "./DevEditPage";

// 开发期编辑套件的唯一装载入口 (服务端).
// 关键约束: 任何服务端文件不得静态 import devedit 客户端组件 —— 那会把
// 组件登记进生产 client bundle。此处经 NODE_ENV 守卫内的动态 import 装载,
// 生产构建该分支被死代码消除, 相关 chunk 不产出。

export interface DevEditKit {
  DevEditProvider: ComponentType<{ children: ReactNode }>;
  DevEditSaveBar: ComponentType;
  DevEditPage: ComponentType<{ info: DevEditPageInfo; children: ReactNode }>;
  DevFrontmatterField: ComponentType<{
    field: "title" | "description";
    original: string;
    children: ReactNode;
  }>;
  TopInsertZone: ComponentType;
  mdxOverrides: MDXComponents;
}

export async function loadDevEditKit(): Promise<DevEditKit | null> {
  if (process.env.NODE_ENV !== "development") return null;
  const [provider, saveBar, pageContext, frontmatter, topInsert, editableBlock, heading] =
    await Promise.all([
      import("./DevEditProvider"),
      import("./DevEditSaveBar"),
      import("./DevEditPage"),
      import("./DevFrontmatterField"),
      import("./TopInsertZone"),
      import("./EditableBlock"),
      import("./DevHeading"),
    ]);
  const EditableBlock = editableBlock.default;
  const DevHeading = heading.default;
  const mdxOverrides: MDXComponents = {
    p: (props) => <EditableBlock as="p" {...props} />,
    li: (props) => <EditableBlock as="li" {...props} />,
    blockquote: (props) => <EditableBlock as="blockquote" {...props} />,
    h1: (props) => <DevHeading depth={1} {...props} />,
    h2: (props) => <DevHeading depth={2} {...props} />,
    h3: (props) => <DevHeading depth={3} {...props} />,
    h4: (props) => <DevHeading depth={4} {...props} />,
    h5: (props) => <DevHeading depth={5} {...props} />,
    h6: (props) => <DevHeading depth={6} {...props} />,
    // data-kb-callout: 编辑器识别「块在卡片内」(工具栏卡片开关语义) 的稳定选择器
    Callout: (props) => <Callout data-kb-callout="" {...props} />,
  };
  return {
    DevEditProvider: provider.default,
    DevEditSaveBar: saveBar.default,
    DevEditPage: pageContext.default,
    DevFrontmatterField: frontmatter.default,
    TopInsertZone: topInsert.default,
    mdxOverrides,
  };
}
