# Agent Index

这是所有 agent 的任务路由表。先读 `AGENTS.md`，再按当前任务读取本文件列出的最小必要上下文。

## 通用入口

| 任务 | 必读 | 视情况读取 |
|------|------|------------|
| 任意代码改动 | `.agents/docs/code-map.md`, `.agents/docs/testing.md`, `.agents/docs/quality-gates.md` | 相关源码、相关 `MosTests/*` |
| 滚动管线、帧时钟与性能回归 | [滚动管线基准](docs/testing.md#滚动管线基准) | `scripts/qa/scroll-pipeline-benchmark.py` |
| bugfix | `.agents/docs/testing.md`, `.agents/docs/quality-gates.md` | 历史 issue/plan、相关回归测试 |
| UI / 文案 / 本地化 | `LOCALIZATION.md`, `.agents/docs/quality-gates.md` | `Mos/mul.lproj/Main.xcstrings`, `Mos/Localizable.xcstrings` |
| 应用滚动适配器 (个别应用的替代滚动输出) | `.agents/docs/scroll-adapters.md`, `.agents/docs/quality-gates.md` | `Mos/ScrollCore/Adapters/*`, `docs/plans/2026-10-12-iphone-mirroring-scroll.md` |
| 侧键拦截 / 组合键 / 浏览器误导航 | [输入事件端到端复验](docs/testing.md#输入事件端到端复验) | `scripts/qa/mouse-input-qa.py`, `MosTests/InputProcessorTests.swift` |
| Logi / HID / 真实设备 | `.agents/docs/code-map.md`, `.agents/docs/testing.md`, `.agents/docs/quality-gates.md` | `Mos/Logi/*`, `Mos/Integration/*`, `scripts/qa/lint-logi-boundary.sh` |
| 准备发布 / 更新 appcast / notarization | `.agents/skills/release-preparation/SKILL.md` | `release/appcast.xml`, `CHANGELOG.md`, `Mos.xcodeproj/project.pbxproj` |
| 处理社区 PR / 发版后回访 issue | `.agents/skills/community-pr-loop/SKILL.md` | 相关 PR diff、`docs/plans/2026-05-03-logi-ble-hidpp-divert-postmortem.md` |
| CLI / 设置自动化 (mos 命令、新设置同构) | `.agents/docs/quality-gates.md`（CLI 同构）, `Mos/CLI/*`, `Mos/Options/OptionsSchema.swift` | `.agents/skills/mos-cli/SKILL.md`, `MosTests/CLIRegistry*Tests.swift` |
| 知识库内容 / 文档同步 (官网 /kb) | `.agents/skills/knowledge-sync/SKILL.md` | `website/content/kb/*`, `website/scripts/verify-kb.mjs`, `MosTests/CLIKnowledgeSyncTests.swift` |
| 交叉审查 (codex 等外部 agent 审文档/文案/代码) | `.agents/skills/cross-review/SKILL.md` | herdr CLI、待审文件、项目文案原则 |
| agent 配置 / skill 调整 | `AGENTS.md`, `.agents/INDEX.md`, `.agents/skills/README.md` | `.claude/skills`, `.codex/skills` 兼容入口 |

## 当前事实来源

- 构建、scheme、target、test plan：以 `Mos.xcodeproj` 和 `MosTests/*.xctestplan` 为准。
- 模块边界：以源码和 `.agents/docs/code-map.md` 为准。
- 本地化：以 `LOCALIZATION.md` 和两个 `.xcstrings` 为准。
- 发布：以 `.agents/skills/release-preparation/SKILL.md` 为准。
- 历史 plans：只能提供背景，不作为当前命令或结构的最终依据。

## 索引维护规则

- 新增 `.agents/docs/*` 后，在本文件登记。
- 新增或移动 skill 后，更新 `.agents/skills/README.md` 和相关兼容 symlink。
- 不要在 `CLAUDE.md` 或其他工具入口复制本文件内容。
- 当 `AGENTS.md` 与专题文档重复时，保留根入口的硬约束，把细节放入专题文档。
