---
name: knowledge-sync
description: Mos 知识库 (mos.caldis.me/kb) 的同步维护回路。凡是用户可见的行为变更、新增功能、CLI registry 变更、兼容性结论更新或发版, 都必须评估并同步 KB 内容 (en+zh); 本 skill 定义判定规则、文件地图与验证方式。
---

# Knowledge Sync

官网知识库 (`/kb`) 是 Mos 面向用户与 AI agent 的文档单一入口。本 skill 保证
代码变更与 KB 内容保持同步。

## 触发条件

以下任一条件成立时, 本次交付必须包含 KB 同步:

1. **用户可见行为发生变化**(新功能、交互变更、默认值调整、废弃)
   → 更新 `website/content/kb/` 对应页面, **en 与 zh 同步修改**
   (`X.mdx` + `X.zh.mdx`; `npm run check:kb` 强制双语硬平价)。
2. **交互设置 (OptionsSchema/CLIOptionRegistry) 发生变化**
   → 运行 `scripts/kb/sync-cli-schema.sh` 刷新
   `website/lib/kb/cli-schema.json` 并提交
   (`MosTests/CLIKnowledgeSyncTests` 红灯即表示缺少这一步)。
   CLI reference 页面读取快照渲染, 手工修改属于多余动作。
3. **发版**
   → 功能性版本回到条件 1 检查相关 KB 页面。

## 公开范围

- 同步前核对最新正式版的 GitHub Release 和对应标签中的功能. master 上的官网改动会触发 Pages 部署
- 对待发布功能保留中英文源稿和完整 CLI 快照, 按 [官网构建说明](../../../website/README.md#knowledge-base-publication) 设置公开范围. 同一批次的独立页面, 导航, 行内说明和设置键随正式版一起公开
- 部署后回读中英文页面, Markdown 镜像, 搜索索引和站点地图. 区分本地预览, 构建产物与线上结果

## 文件地图

| 内容 | 位置 |
|---|---|
| KB 页面 (MDX, en+zh) | `website/content/kb/<section>/` |
| 章节顺序与标题 | 各目录 `meta.json` + `meta.zh.json` |
| CLI schema 快照 | `website/lib/kb/cli-schema.json`(生成产物, 禁止手改) |
| CLI reference 渲染器 | `website/components/kb/CLISchemaReference.tsx` |
| 结构守门 | `website/scripts/verify-kb.mjs`(`npm run check:kb`, 亦为 build 前置) |
| 所见即所得草稿 | `website/.kb-drafts/pending.json`(dev 编辑器保存产物, gitignore) |
| 草稿 sidecar | `website/scripts/kb-dev-sidecar.mjs`(`npm run dev` 自动拉起) |
| 快照守门 | `MosTests/CLIKnowledgeSyncTests.swift` |

## 所见即所得草稿应用

开发期编辑器 (`npm run dev` 下的 KB 页面) 记录用户的编辑/删除/插入意图,
保存产物为 `website/.kb-drafts/pending.json`。触发条件: 用户要求应用草稿,
或该文件存在且含 changes。

记录结构: `{ kind: edit|delete|insert|frontmatter, file(content/kb 相对路径),
lang, siblingFile, line, endLine, blockType, before(渲染后纯文本),
after(Markdown 风味目标文本), afterBlockType(可选, 块类型变更目标),
context: {prevText, nextText}, afterLine, seq, field }`。
文件已按「文件分组、组内行号降序」预排序。

`after` 中的内联记号: `**加粗**`、`*斜体*`、`` `代码` ``、`[文本](链接)`、
`~~删除线~~`、`<u>下划线</u>`(MDX 内联 JSX, 原样落盘)。

应用步骤:

1. 读取 pending.json, 按预排序顺序逐文件、组内自底向上处理
   (行号降序保证前面的修改保持后面记录的行号有效)。
2. 逐条定位: 打开 `website/content/kb/<file>` 的第 `line` 行
   (edit/delete 为块起始行; insert 在 `afterLine` 之后插入, `afterLine: 0`
   表示 frontmatter 之后的正文起点)。用 `before`(剥除 Markdown 记号后比对)
   校验命中; 失配时用 `context.prevText/nextText` 在 ±10 行内二次定位;
   仍失配则标记为冲突并跳过。
3. 应用:
   - edit: 以 `after` 重写该块, 保留原行中 `after` 未触及的内联语义
     (链接目标、代码记号); `after` 是 Markdown 风味文本, 多数可直接落盘。
   - edit 带 `afterBlockType` 时同时改写块类型:
     * `h1`/`h2`/`h3`: 该行改写为对应级别标题 (`#`/`##`/`###` 前缀);
       原块是标题则替换前缀, 原块是段落则加前缀。
     * `p`: 原块是标题时移除标题前缀降为正文; 原块是列表项时移除
       列表前缀移出列表 (拆断列表时保持前后空行合法)。
     * `ul` / `ol`: 该行改写为列表项 (`- ` / `1. ` 前缀); 原块是列表项
       则替换前缀; 并入相邻同类列表, 有序列表整体重新编号。
     * `callout` 或 `callout:<type>`: 该块包裹进 `<Callout type="<type>">`
       与 `</Callout>` 两行之间 (type ∈ info/warn/error/success, 缺省
       info 时省略 type 属性), 内容缩进两格; 块已在卡片内时只改写
       包裹标签的 type 属性。
     * `uncallout`: 该块移出所在 `<Callout>` 包裹; 若包裹内再无其他内容,
       连带删除包裹标签行; 若还有其他内容, 只把该块移到包裹之后。
   - delete: 删除 `line`..`endLine` 整块并清理多余空行; 删除标题时检查
     其小节是否孤立, 在报告中提示; 删除 `<Callout>` 内最后一个子块时
     连带删除空的包裹标签行。
   - insert: 在锚点后插入 `after`(前后各留一个空行; blockType 为 li 时
     并入所在列表且缩进对齐); 同锚多条按 `seq` 保序。
   - frontmatter: 重写 frontmatter 中 `field` 键的值。
4. 双语同步 (**不可跳过的强制步骤**): 按 `lang`/`siblingFile` 把每条
   变更的**语义**翻译镜像到姊妹文件 (非复制); 姊妹文件对应段落按内容
   匹配定位。姊妹文件缺少对应段落时必须在报告中单列, 禁止静默跳过;
   删除类变更在姊妹文件同步删除对应段落。应用报告必须包含
   「姊妹文件已同步 N 条」的明细。
5. 标题类变更 (blockType h1-h6 或 frontmatter title) 应用后, 全库 grep
   旧标题的自动锚点引用并修正。
6. 验证: `cd website && npm run check:kb && npm run build`。
7. 归档: pending.json 改名为 `applied-<时间戳>.json`(目录内保留最近
   10 份), 另写一个空的 pending 结构或直接删除原文件。
8. 报告: 已应用条数、冲突清单 (含原因)、孤立小节提示。

UI 归零机制: agent 应用后源文件变化, 用户刷新页面时编辑器按 `before`
失配自动清理对应记录; 被跳过的冲突记录因 `before` 仍匹配而继续显示,
语义自洽。热重载期间的进行中草稿属于尽力保留, 丢失时进入编辑器的
「游离草稿」列表。

## 写作规则

- en 为默认语言, zh 为母语级翻译 (非直译); 页面内链带 locale 前缀与尾斜杠
  (`/kb/en/.../`、`/kb/zh/.../`)。
- frontmatter 必须有 `title` + `description`。
- CLI 命令与 key 以 `mos --help` / `mos schema --json` 为单一信源;
  概念解释写在 KB, 逐键清单只存在于生成的 reference 页。
- 只记述已验证的功能行为。
- `<Callout>` 一律写成多行形式 (标签独占行, 内容缩进两格): 单行形式的
  内容不会成为独立段落, 开发期编辑器无法编辑它。

## 验证

大范围内容新增或改写后,建议按 `cross-review` skill
(`.agents/skills/cross-review/SKILL.md`)让外部 agent 做一轮交叉审查
(受众定位、实现细节暴露、AI slop 句式),再进入以下机械验证。

1. `cd website && npm run check:kb`(结构/平价/快照可解析)
2. `cd website && npm run build`(含 check:kb 前置, 静态导出必须成功)
3. 涉及 registry 变更时: 跑 `MosTests/CLIKnowledgeSyncTests`
   (常规 `xcodebuild test` 矩阵已包含)
4. 本地预览: `cd website && npm run dev` → `/kb/en/`、`/kb/zh/`

## 边界

- 对外部署 (push master 触发 Pages) 必须用户确认后执行。
- GitHub Wiki 已缩减为指向 KB 的入口, 不再更新 Wiki 内容。
