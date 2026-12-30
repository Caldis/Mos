import defaultMdxComponents from "fumadocs-ui/mdx";
import type { MDXComponents } from "mdx/types";
import {
  DeviceRoutingDiagram,
  LerpCurveDiagram,
  ScrollPipelineDiagram,
} from "./diagrams/UnderstandingMosDiagrams";

// KB MDX 组件表: fumadocs 默认组件 + 站点级覆盖.
// 开发期编辑覆盖经 devedit/load.tsx 的动态装载在 page.tsx 注入
// (本文件保持生产纯净, 禁止静态 import devedit 组件).
export function getMDXComponents(components?: MDXComponents): MDXComponents {
  return {
    ...defaultMdxComponents,
    ScrollPipelineDiagram,
    DeviceRoutingDiagram,
    LerpCurveDiagram,
    ...components,
  };
}
