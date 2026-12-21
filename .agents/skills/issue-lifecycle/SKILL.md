---
name: issue-lifecycle
description: Mos 仓库 GitHub Issue 全生命周期管理（Close on Release + 云端零本地状态）：日常修复通过 `Ref #N` 关联并交由 GitHub Actions 自动流转 `status: fixed-unreleased` / `status: in-beta` / 发版关闭，支持发版前 Changelog 对账与历史积压分批分诊。凡涉及追踪待修/待发版/Beta 验证中的 Issue、修复 Issue 的提交规范、发版前核对已修 Issue 清单、或批量扫描/分诊/清理历史积压 Issue 时触发。
---

# Issue Lifecycle

Mos 采用 **Close on Release（发布才关闭）** 策略管理 GitHub Issue，且**不在任何本地机器保留私有状态文件**。唯一事实来源是 GitHub 远端（Issue、Labels、Git commit 历史），换设备只需 `git pull` 即可零配置继续维护。

## 状态模型与标签约定

仓库使用 3 个 `status:` 前缀标签追踪生命周期（与现有 `BUG`、`FEATURE`、`ENHANCEMENT` 等分类标签正交共存）：

| 标签 | 含义 | Issue 状态 | 流转方式 |
| --- | --- | --- | --- |
| `status: fixed-unreleased` | 修复已合入 `master`，尚未发版 | Open | `push` 到 `master` 时由 GHA 解析 `Ref #N` 自动打标 |
| `status: in-beta` | 修复已随 Beta/Alpha 预发布放出，等待验证 | Open | 发布 prerelease 时由 GHA 自动切换并评论附链接 |
| `status: needs-info` | 等待用户补充环境/复现信息，或请用户在新版复验 | Open | 人工/Agent 确认后打标；用户回复后自动清除，满 30 天无回复由 GHA 自动关闭为 `not_planned` |

### 自动化脚本与工作流

- 工作流：`.github/workflows/issue-lifecycle.yml`
- 实现与单测：`scripts/github/issue-lifecycle.mjs`、`scripts/github/issue-lifecycle.test.mjs`
- 触发与职责：
  1. `push` 到 `master`：扫描 commit message（及 squash-merge 引用的 PR body）里的 `Ref #N` / `Fixes #N` 等关键词，给 Open Issue 静默打上 `status: fixed-unreleased`（不发评论）。
  2. `release: [published]`：
     - Prerelease（`beta`/`alpha`）：将 `<prev_tag>..HEAD` 命中的 Open Issue 从 `status: fixed-unreleased` 切换为 `status: in-beta`，并发布带去重标记 `<!-- mos-release-notify:<tag> -->` 的中英双语验证评论。
     - Stable（正式版）：以**上一个正式版 tag** 为基线扫描 `<prev_stable_tag>..HEAD`，清除 `status: fixed-unreleased` 与 `status: in-beta`，发布中英双语正式版通知评论，并将仍带有上述状态标签的 Open Issue 关闭为 `completed`（对已被外部 PR 提前关闭的 Issue 同样补发通知）。
     - **Beta 验证失败回流逃生舱**：若用户在 Beta 阶段反馈仍复现，只需移除 `status: in-beta` 标签即可阻止后续 Stable 发布时自动关闭。
  3. 每日定时 `schedule`（02:15 UTC）：扫描 `status: needs-info`；若报告者在打标后已回复则自动清除该标签，若满 30 天无非 bot 活动则发双语提示评论、清除标签并关闭为 `not_planned`。

## 模式 1：日常修复与发版对账

### 提交硬规则

- 修复 GitHub Issue 时，commit message 统一写 `Ref #N`（多条写 `Ref #123, #456`），**禁止**在未发版的 `master` 提交中写 `Fixes #N` / `Closes #N` / `Resolves #N`，防止 push 后提前关闭 Issue。
- 外部贡献者 PR 不强制改动习惯；即便外部 PR 用了 `Fixes #N` 导致合并即关闭，GHA 在正式发版时仍会扫描区间并补发 shipped 通知。

### 盘点当前状态

```bash
# 查看已修待发版
gh issue list --repo Caldis/Mos --state open --label "status: fixed-unreleased" --limit 100
# 查看 Beta 验证中
gh issue list --repo Caldis/Mos --state open --label "status: in-beta" --limit 100
# 查看等待补充信息
gh issue list --repo Caldis/Mos --state open --label "status: needs-info" --limit 100
```

### 发版前 Changelog 对账（配合 `release-preparation` Step 2）

在生成 `release/notes/<tag>.md` 时，除检查 `git log <last_tag>..HEAD` 外，必须核对：
- 准备发 `beta`：所有 `status: fixed-unreleased` 的 Open Issue 是否都已体现在本次变动或明确延期。
- 准备发 `stable`：所有 `status: fixed-unreleased` 与 `status: in-beta` 的 Open Issue 是否都已纳入本次双语 release notes。

## 模式 2：历史积压分批分诊（Backlog Triage）

用于按需分批清理仓库积压的 Open Issue，**与日常增量流程解耦**，每次控制在 **20–40 条**，严格遵守「只读分析 → 用户确认 → 批量执行」。

### 分诊步骤

1. **拉取目标批次**：按年份、活跃度或关键词用 `gh issue list` 只读拉取一批 Open Issue（排除已带 `status:*` 标签的条目）。
2. **交叉核对代码与历史**：结合 `git log`、已发布 release notes 与当前源码核查每条 Issue，区分已证实修复与未验证推断，归入四档：
   - **明确已修复（有实证）**：能定位到明确修复 commit 与已发布版本号 → 建议回复具体修复版本与下载链接，关闭为 `completed`。
   - **疑似已修复 / 陈旧待复验（缺实证）**：例如 2017–2024 年旧版反馈，或代码推测已覆盖但无复现确认 → 建议发温和的中英双语回复请用户升级最新版验证，打上 `status: needs-info`（交由 30 天 GHA 自然收口）。
   - **同症状重复单**：与另一条信息更全的 Open Issue 描述同一问题 → 建议指向主单，加 `DUPLICATE` 并关闭为 `not_planned`。
   - **真实待修活单**：当前代码仍未解决且信息完整 → 按复现清晰度与互动人数排序，保留 Open 列入待修清单。
3. **输出结构化确认表**：向用户展示每条 Issue 的编号、标题、归档结论、拟执行动作与回复要点。**禁止未经用户确认直接批量评论、打标或关闭。**
4. **分批执行并节流**：获用户批准后逐条执行 `gh issue comment` / `gh issue edit --add-label` / `gh issue close --reason completed|not_planned`，每条写操作之间保留短暂间隔避免触碰 GitHub 二级速率限制，最后汇报执行结果。

## 绝对约束

- 不在本地写入任何 Issue 台账或缓存文件；每次均实时读取 GitHub 状态。
- 只有具备明确 commit 与已发布版本证据的 Issue 才可直接关闭为 `completed`；未验证推断一律走 `status: needs-info` 复验。
- 所有由 Agent 执行的批量打标、评论、关闭均为对外可见操作，必须先列出清单经用户确认后再执行。
