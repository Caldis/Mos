---
name: knowledge-sync
description: Mos 知识库 (mos.caldis.me/kb) 的同步维护回路。凡是用户可见的行为变更、新增功能、CLI registry 变更、兼容性结论更新或发版, 都必须评估并同步 KB 内容 (en+zh); 本 skill 定义判定规则、文件地图与验证方式。
---

# Knowledge Sync

官网知识库 (`/kb`) 是 Mos 面向用户与 AI agent 的文档单一入口。本 skill 保证
代码变更与 KB 内容不脱节。

## 触发判定

对每个改动问三个问题, 任一为"是"则本次交付必须包含 KB 同步:

1. **用户可见行为是否变化?**(新功能、交互变更、默认值调整、废弃)
   → 更新 `website/content/kb/` 对应页面, **en 与 zh 必须同步改**
   (`X.mdx` + `X.zh.mdx`, 硬平价由 `npm run check:kb` 强制)。
2. **交互设置 (OptionsSchema/CLIOptionRegistry) 是否变化?**
   → 运行 `scripts/kb/sync-cli-schema.sh` 刷新
   `website/lib/kb/cli-schema.json` 并提交
   (`MosTests/CLIKnowledgeSyncTests` 红灯 = 忘了这步)。
   CLI reference 页面由快照渲染, 无需手改。
3. **是否发版?**
   → 确认 `release/release-notes/{version}.{en,zh}.html` 存在
   (KB 版本记录页自动列出); 功能性版本回到问题 1 检查相关页面。

## 文件地图

| 内容 | 位置 |
|---|---|
| KB 页面 (MDX, en+zh) | `website/content/kb/<section>/` |
| 章节顺序与标题 | 各目录 `meta.json` + `meta.zh.json` |
| CLI schema 快照 | `website/lib/kb/cli-schema.json`(生成, 勿手改) |
| CLI reference 渲染器 | `website/components/kb/CLISchemaReference.tsx` |
| 版本记录列表 | `website/components/kb/ReleaseNotesList.tsx`(读 `release/release-notes/`) |
| 结构守门 | `website/scripts/verify-kb.mjs`(`npm run check:kb`, 亦为 build 前置) |
| 快照守门 | `MosTests/CLIKnowledgeSyncTests.swift` |

## 写作规则

- en 为默认语言, zh 为母语级翻译 (非直译); 页面内链带 locale 前缀与尾斜杠
  (`/kb/en/.../`、`/kb/zh/.../`)。
- frontmatter 必须有 `title` + `description`。
- CLI 命令与 key 以 `mos --help` / `mos schema --json` 为单一信源;
  概念解释写在 KB, 逐键清单只存在于生成的 reference 页。
- 不虚构未验证的功能行为。

## 验证

1. `cd website && npm run check:kb`(结构/平价/快照可解析)
2. `cd website && npm run build`(含 check:kb 前置, 静态导出必须成功)
3. 涉及 registry 变更时: 跑 `MosTests/CLIKnowledgeSyncTests`
   (常规 `xcodebuild test` 矩阵已包含)
4. 本地预览: `cd website && npm run dev` → `/kb/en/`、`/kb/zh/`

## 边界

- 对外部署 (push master 触发 Pages) 必须用户确认后执行。
- GitHub Wiki 已缩减为指向 KB 的入口, 不再更新 Wiki 内容。
