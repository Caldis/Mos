---
name: issue-lifecycle
description: Mos 仓库 GitHub Issue 全生命周期管理（Close on Release + 云端零本地状态）：单条新报 Issue 受理诊断、日常修复通过 `Ref #N` 关联并交由 GitHub Actions 自动流转 `status: fixed-unreleased` / `status: in-beta` / 发版关闭、发版前 Changelog 对账与历史积压分批分诊。凡涉及追踪或分析 GitHub Issue、起草社区回复、修复 Issue 的提交规范、发版前核对已修 Issue 清单、或批量扫描/分诊历史积压 Issue 时触发。
---

# Issue Lifecycle

Mos 采用 **Close on Release（发布才关闭）** 策略管理 GitHub Issue，且**不在任何本地机器保留私有状态文件**。唯一事实来源是 GitHub 远端（Issue、Labels、Git commit 历史），换设备只需 `git pull` 即可零配置继续维护。

## 状态模型与标签约定

仓库使用 3 个 `status:` 前缀标签追踪生命周期，与现有分类标签（`BUG`、`ENHANCEMENT`、`FEATURE`、`SUGGESTION`、`DUPLICATE`）正交共存：

| 标签 | 含义 | Issue 状态 | 流转方式 |
| --- | --- | --- | --- |
| `status: fixed-unreleased` | 修复已合入 `master`，尚未发版 | Open | `push` 到 `master` 时由 GHA 解析 `Ref #N` 自动打标；漏写 `Ref #N` 时可手动补打 |
| `status: in-beta` | 修复已随 Beta/Alpha 预发布放出，等待验证 | Open | 发布 prerelease 时由 GHA 自动切换并评论附链接 |
| `status: needs-info` | 等待用户补充环境/复现信息，或请用户在新版复验 | Open | 人工/Agent 确认后打标；报告者回复后自动清除，满 30 天无回复由 GHA 自动关闭为 `not_planned` |

- 历史标签 `NEED MORE TEST` 视为遗留标签，新流程统一使用 `status: in-beta`（待验证修复）和 `status: needs-info`（待补充信息或旧版复验），不再新增使用 `NEED MORE TEST`。

### 自动化脚本与工作流

- 工作流：`.github/workflows/issue-lifecycle.yml`
- 实现与单测：`scripts/github/issue-lifecycle.mjs`、`scripts/github/issue-lifecycle.test.mjs`
- 触发与职责：
  1. `push` 到 `master`：扫描 commit message（及 squash-merge 引用的 PR body）里的 `Ref #N` / `Fixes #N` 等关键词，给 Open Issue 静默打上 `status: fixed-unreleased`（不发评论）。
  2. `release: [published]`：
     - 目标集合为「`<prev_tag>..HEAD` 扫描出的 Issue」与「当前 Open 且带有 `status: fixed-unreleased`（发 Stable 时再并入 `status: in-beta`）的 Issue」的**并集**，避免漏写 `Ref #N` 的手动补标单被遗漏。
     - Prerelease（`beta`/`alpha`）：将命中的 Open Issue 切为 `status: in-beta`，并发布带去重标记 `<!-- mos-release-notify:<tag> -->` 的中英双语通知。
     - Stable（正式版）：以**上一个正式版 tag** 为基线，清除 `status: fixed-unreleased` 与 `status: in-beta`，发布双语通知，并将仍带上述状态标签的 Open Issue 关闭为 `completed`（已被外部 PR 提前关闭的 Issue 同样补发通知）。
     - **Beta 验证失败逃生舱**：若 Beta 期间反馈仍复现，手动移除 `status: in-beta` 即可阻止后续 Stable 发布时自动关闭。
  3. 每日定时 `schedule`（02:15 UTC）：扫描 `status: needs-info`；报告者在打标后已回复则自动清除该标签，满 30 天无非 bot 活动则发提示评论、清除标签并关闭为 `not_planned`。

---

## 社区沟通与互动守则（跨语言通用）

社区沟通以开源项目成员之间的**平等、直接且有基本礼貌**的交流为基调。无论使用中文、英文或其他语言，起草回复时在「不卑微讨好」与「不生硬命令」之间保持自然平衡，重点把握以下五条原则（举例仅作识别参考，不限于所列措辞）：

1. **平等有礼，避免两种极端**：
   - 避免客服 / 工单 / 下属姿态：不出现领命、请示、过度客套、刻意迎合或反复道谢（如领命式开场、过度吹捧排查过程、维护者此前已道谢后再次重复感谢）。
   - 避免生硬祈使与命令口吻：在需要对方补充信息、协助排查或升级验证时，自然带上日常平等的礼貌缓冲（如中文的口语化请求、英文的礼貌询问），保持友善和尊重，不居高临下发号施令。
2. **去捧场垫话与固定口癖**：避免在核心结论前加空洞肯定、吹捧或千篇一律的开头垫话（如英文的夸奖式开场、中文高频重复同一排查口癖）。尽量省略无意义开场白直入结论；确需说明排查动作时自然表述，避免形成机械模板。
3. **不复述原话、不播报内部流程**：不要把提问者刚写过的复现步骤和报错原因总结一遍还给对方，也不向用户解释仓库内部追踪机制（如状态标签流转或自动通知），不承诺具体发版日期；直接给出判断、缺失的 1–2 个关键问题或处理去向。
4. **控制篇幅与自然标点**：常规回复控制在 **1–3 句单段**，避免「致谢 → 复述 → 技术展开 → 流程预告」的模板化多段结构，避免英文中高频使用长破折号 `—` 拼接从句，改用普通逗号和句号自然断句。
5. **语言匹配与收口清晰**：语言严格匹配提问者；关闭重复单时附上主单链接，不计划实现的功能直白说明边界。

参考示例：
- 中文 Bug：`我检查了下，旧版落盘的 speed = 0 确实没兜住，step 和 duration 也有同样问题。下个版本一起修掉。`
- 中文 Feature：`拆成两步确实更好收口，后面先看 #1038，合完再评估 #1093。`
- 中文缺信息：`请帮忙看下偏好设置里有没有勾选「隐藏菜单栏图标」（双击 Mos 可以调出设置窗），以及菜单栏是不是被刘海挡住或被 Bartender / Ice 收起来了。`
- 英文改进：`Right now Shift-converted scroll and native horizontal scroll both read reverseHorizontal, so they can't be flipped independently. I'll look into decoupling them in a later release.`

---

## 模式 0：单条新报 Issue 受理与诊断

适用于收到单条新 Issue 时做只读排查、打标与回复起草：

1. 读取完整 Issue 正文、点赞数（reactions）与全部评论（含其他用户补充的复现环境、新版实测、workaround，以及维护者是否已先回复，避免语境脱节或重复致谢）。
2. 结合当前 `master` 源码与 `git log` 核查，严格区分「已证实证据」与「代码推断」；若修复涉及旧用户持久化数据读取、权限、Logi/HID 硬件等高风险领域，在分析报告中显式标注需按 `AGENTS.md` 确认范围。
3. 给出归档结论与标签建议：
   - 新确认的 Bug / 需求：保持 Open，只打分类标签（`BUG` / `FEATURE` / `ENHANCEMENT`），不打 `status:*`。
   - 缺少关键复现信息：建议打 `status: needs-info`。
   - 已在 `master` 修掉但未发版：建议补打 `status: fixed-unreleased`。
   - 已在某个已发布版本修掉（有明确 commit + tag 证据）：建议附版本号直接关闭为 `completed`。
4. 按上方「社区沟通与互动守则」起草 1–3 句回复，待用户确认后再执行任何 GitHub 写操作。

## 模式 1：日常修复与发版对账

### 提交硬规则

- 修复 GitHub Issue 时，commit message 统一写 `Ref #N`（多条写 `Ref #123, #456`），**禁止**在未发版的 `master` 提交中写 `Fixes #N` / `Closes #N` / `Resolves #N`，防止 push 后提前关闭 Issue。
- 外部贡献者 PR 不强制改动习惯；即便外部 PR 用了 `Fixes #N` 导致合并即关闭，GHA 在正式发版时仍会扫描区间并补发 shipped 通知。

### 盘点当前状态

```bash
gh issue list --repo Caldis/Mos --state open --label "status: fixed-unreleased" --limit 100
gh issue list --repo Caldis/Mos --state open --label "status: in-beta" --limit 100
gh issue list --repo Caldis/Mos --state open --label "status: needs-info" --limit 100
```

### 发版前 Changelog 对账（配合 `release-preparation` Step 2）

在生成 `release/notes/<tag>.md` 时，除检查 `git log <last_tag>..HEAD` 外，必须核对：
- 准备发 `beta`：所有 `status: fixed-unreleased` 的 Open Issue 是否都已体现在本次变动或明确延期。
- 准备发 `stable`：所有 `status: fixed-unreleased` 与 `status: in-beta` 的 Open Issue 是否都已纳入本次双语 release notes。

## 模式 2：历史积压分批分诊（Backlog Triage）

用于按需分批清理仓库积压的 Open Issue，**与日常增量流程解耦**，每次控制在 **20–40 条**，严格遵守「只读分析 → 用户确认 → 批量执行」。

1. **拉取目标批次与完整评论**：按年份、活跃度或关键词用 `gh issue list` 只读拉取一批 Open Issue（排除已带 `status:*` 标签的条目），同时获取评论数与 reactions（点赞数）。**凡 `comments > 0` 的 Issue 必须拉取并阅读完整评论区**，禁止只看标题与主楼就下结论——重点提取其他用户补充的复现条件/日志、最新版实测反馈、社区已验证的 workaround，以及维护者此前的回复语境。
2. **交叉核对代码与历史**：结合 `git log`、已发布 release notes、当前源码与评论区线索核查每条 Issue，归入五档：
   - **明确已修复（已发版，有实证）**：能定位到明确修复 commit 与已发布版本号 → 回复版本号并关闭为 `completed`。
   - **已在 `master` 修复待发版（有实证）**：修复已在 `master` 但尚未发布 → 补打 `status: fixed-unreleased`（发版时由 GHA 并集兜底流转关闭）。
   - **缺信息 / 陈旧待复验**：新单缺少关键环境信息，或 2017–2024 旧版反馈疑似已在新版解决但无实证 → 简短回复并打 `status: needs-info`（30 天无回复由 GHA 自动关闭为 `not_planned`）。
   - **同症状重复单**：与另一条信息更全的 Open Issue 描述同一问题 → 指向主单，加 `DUPLICATE` 并关闭为 `not_planned`。
   - **真实待修活单**：当前代码仍未解决且信息完整 → 保留 Open 并补分类标签，按**社区热度（评论数、参与人数、点赞数）与复现清晰度**从高到低排序，高关注单置顶。
3. **输出结构化确认表**：向用户展示可点击的 GitHub Issue 链接、一句话内容简述、热度指标（评论数 + 点赞数，高关注单显式标注）、归档结论、拟执行动作与 1–3 句回复草稿。**禁止未经用户确认直接批量评论、打标或关闭。**
4. **分批执行并节流**：获用户批准后逐条执行写操作，每条之间保留短暂间隔避免触碰 GitHub 二级速率限制。

## 绝对约束

- 不在本地写入任何 Issue 台账或缓存文件；每次均实时读取 GitHub 状态。
- 只有具备明确 commit 与已发布版本证据的 Issue 才可直接关闭为 `completed`；未验证推断一律走 `status: needs-info` 复验。
- 所有由 Agent 执行的打标、评论、关闭均为对外可见操作，必须先经用户确认后再执行。
