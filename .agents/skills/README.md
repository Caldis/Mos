# Agent Skills

本目录存放仓库内可复用的 agent skill。新增、移动或删除 skill 后，要同步更新本文件和 `.agents/INDEX.md`。

## release-preparation

路径：`.agents/skills/release-preparation/SKILL.md`

触发场景：

同时满足两个条件时触发：

- 用户有明确的 Mos release 意图。
- 任务需要至少一个 release 动作：bump version / build number、创建 release archive、签名、notarization、zip、生成 changelog、签名或更新 Sparkle appcast、创建 GitHub release draft。

约束：

- **仅限维护者（`@Caldis` / Team `N7Z52F27XK`）**：正式发布、Developer ID 云端签名、Sparkle appcast 签名与 GitHub Release 均需维护者私密凭据；外部贡献者或普通 clone 用户不应触发本 skill，本地开发仅需默认 `Debug` 构建。
- 不要跳过 skill 自带验证步骤。
- 不要在用户确认前发布 GitHub release。
- 不要在用户确认前推送发布分支。

## mos-cli

路径：`.agents/skills/mos-cli/SKILL.md`

触发场景：

- 通过 `mos` CLI 操作或排查 Mos：读取/修改设置、per-app 例外配置、批量预配置（config export/import）。
- 面向所有 Mos 用户对外分发（`mos skill install` 安装到 `~/.claude/skills/mos-cli/`）。

约束：

- canonical 文件是 `Mos/CLI/Skill/SKILL.md`（随 app 资源打包），本目录持有唯一仓库副本（`.claude/skills`、`.codex/skills` 是指向 `.agents/skills` 的 symlink）；修改后用 `cp Mos/CLI/Skill/SKILL.md .agents/skills/mos-cli/SKILL.md` 同步，`MosTests/CLISkillConsistencyTests` 守卫一致性。
- skill 只引用 `mos --help` / `mos schema --json` 作为发现机制；禁止复制命令表或 setting key 清单（测试守卫同步强制）。

## knowledge-sync

路径：`.agents/skills/knowledge-sync/SKILL.md`

触发场景：

- 用户可见的行为变更、新增功能、默认值调整或废弃。
- OptionsSchema / CLIOptionRegistry 变更（需刷新 CLI schema 快照）。
- 发版（回查相关 KB 页面）。

约束：

- KB 内容 en/zh 硬平价（`npm run check:kb` 强制）。
- CLI schema 快照只经 `scripts/kb/sync-cli-schema.sh` 生成；禁止手改。
- 对外部署（push master）必须用户确认。

## community-pr-loop

路径：`.agents/skills/community-pr-loop/SKILL.md`

触发场景：

- 处理外部贡献者的 PR：评估价值、审查、合并、关闭、批量扫描 open PR。
- 发版后回访相关 issue 与贡献者（通知验证、shipped 告知）。

约束：

- 决策优先级固定为 稳定性 > 兼容性 > 性能 > 可维护性。
- 触碰 event tap 位置/模式/掩码的 PR 必须逐项出具专项清单评估。
- 每个合并/关闭的 PR 都必须留具体的致谢评论。

## issue-lifecycle

路径：`.agents/skills/issue-lifecycle/SKILL.md`

触发场景：

- 用户提供 Issue 链接或编号, 开发中检索到相关报告, 或报告者回复后需要重新分诊. 核对 GitHub 原生 Type 和 Status, 主动汇总需要维护者确认的变更
- 追踪待修、已修待发版（`status: fixed-unreleased`）、Beta 验证中（`status: in-beta`）或待补充信息（`status: needs-info`）的 GitHub Issue。
- 修复 Issue 时的提交规范（`Ref #N`）、发版前 Changelog 与已修 Issue 对账。
- 按批次扫描与分诊历史积压 Issue, 核对 Issue 表单的默认 Type

约束：

- 唯一事实来源为 GitHub 远端与 Git 历史，不在本地维护状态文件。
- 未发版提交统一使用 `Ref #N`，禁止使用 `Fixes #N` / `Closes #N` 提前关闭 Issue。
- 修改 GitHub Issue 的 Type, Status, 标签, 评论和开关状态前须经用户确认
