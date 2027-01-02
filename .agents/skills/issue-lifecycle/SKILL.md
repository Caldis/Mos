---
name: issue-lifecycle
description: >-
  Mos GitHub Issue 分诊与跟进. 收到 Issue 链接或编号, 排障中检索关联报告, 处理报告者回复,
  起草社区回复, 着手修复, 核对 Ref #N, 维护 Issue 表单, 批量分诊或发版对账时使用. 核对原生 Type, Status 与生命周期标签, 提请维护者确认公开变更.
---

# Issue Lifecycle

Mos 的修复随正式发版关闭 (Close on Release). 分类和进度以 GitHub Issue 的原生字段为准, 等待信息和发版阶段以生命周期标签为准, 修复关联以 Git 历史为准

## 接手与交付

1. 接手时读取原单及直接相关报告的正文, 全部评论, 点赞数, 当前分类与进度. 回访旧单时核对最近的标签变动和报告者回复. 报告者回复后仍开放的 Issue 重新分诊, 即使工作流已清除 `status: needs-info`
2. 区分正在处理的主单, 同症状报告与检索误命中. 同一单含多个问题时逐项核对复现和修复范围, 尚有症状待处理时保留开放状态
3. 主动列出缺少的分类和需要推进的状态, 汇总链接, 依据和拟执行动作, 按维护者确认的范围执行并独立回读. 分类, 进度, 评论和关闭的授权分别生效
4. 交付前核对本次提交的 `Ref #N`, 远端 `master` 与报告状态. 区分本地实现, 已推送待发版, Beta 验证与正式发布. 汇报已回读的变更和待跟进项

## 分类与进度

| 维度 | 读取位置 | 处理方式 |
| --- | --- | --- |
| 问题分类 | Type | 故障报告用 Bug, 新能力和行为改进用 Feature, 维护工作, 文档和历史咨询用 Task. 结合正文和评论复核表单默认值 |
| 开放进度 | Status | 排队用 Backlog, 已计划用 Todo, 开始复现或实现的主单用 In progress, 进入评审用 In review. 仅检索到的相似报告保留原进度 |
| 关闭结果 | Status | 已完成用 Done, 明确搁置用 Not planned, 已确认重复用 Duplicate 并关联主单. 历史回填以原关闭原因和主单关系为准 |
| 等待信息和发版 | `status:*` 标签 | 见下方工作流. 已合入待发布和 Beta 验证中的修复保持开放, 核对 In progress 或 In review |

[故障表单](../../../.github/ISSUE_TEMPLATE/bug-report.yml) 和 [需求表单](../../../.github/ISSUE_TEMPLATE/feature-request.yml) 通过顶层 `type` 设置 Bug 和 Feature. GitHub 默认给新单和重开单设置 Backlog. 其他入口和旧单也需核对两个字段. 分类和进度只写原生字段

核对 GitHub 的自动流转. 指派维护者对应 Todo, 关联草稿 PR 对应 In progress, 关联待评审 PR 对应 In review. 以当前有效的指派和关联为准, 保留更靠后的进度

接手时查阅[处理中](https://github.com/Caldis/Mos/issues?q=is%3Aissue%20is%3Aopen%20category%3Astarted)和[处理中缺陷](https://github.com/Caldis/Mos/issues?q=is%3Aissue%20is%3Aopen%20type%3ABug%20status%3A%22In%20progress%22). 着手处理时主动提请确认主单的 Type 和 Status. 本地提交与 `Ref #N` 仅提供修复关联. 交付时回读原单, 记录仍待验证的范围

接口缺少字段时用 GitHub GraphQL 查询 `issueType`, `status`, `labels`, `state`, `stateReason` 和 `duplicateOf`. 按仓库的 `issueTypes` 和 `planningStatuses` 解析目标 ID. 常规变更用 `updateIssue` 仅提交获准的 `issueTypeId` 或 `statusId`. 变更进度前比对原单和目标状态类别的开关状态与关闭原因, 写入后直接查询原单. 搜索索引可能稍后更新

[原生状态](https://docs.github.com/en/issues/tracking-your-work-with-issues/learning-about-issues/about-issue-statuses) 首次设置后只能切换状态. Done 等终态会关闭 Issue, 开放状态会重开已关闭的 Issue. 关闭, 重开与变更关闭原因均需明确授权. 字段不可用时保留原状并说明限制

处理重复单时先核对 `duplicateOf` 和主单编号. 已关联同一主单且关闭原因为 `DUPLICATE` 时, 只补缺失的原生字段, 重传主单 ID 会触发校验错误. 获准改为重复关闭时, 用 `updateIssue` 的 `stateInput` 同时提供 `value: CLOSED`, `stateReason: DUPLICATE` 和 `duplicateIssueId`. 回读 Status 和主单关联

## 生命周期标签

Issue 只使用以下三种生命周期标签. PR 的 `dependencies` 标签单独维护

| 标签 | 含义 | Issue 状态 | 流转方式 |
| --- | --- | --- | --- |
| `status: fixed-unreleased` | 修复已合入 `master`，尚未发版 | Open | `push` 到 `master` 时由 GHA 解析 `Ref #N` 自动打标；漏写 `Ref #N` 时可手动补打 |
| `status: in-beta` | 修复已随 Beta/Alpha 预发布放出，等待验证 | Open | 发布 prerelease 时由 GHA 自动切换并评论附链接 |
| `status: needs-info` | 等待用户补充环境/复现信息，或请用户在新版复验 | Open | 人工/Agent 确认后打标；报告者回复后自动清除，满 30 天无回复由 GHA 自动关闭为 `not_planned` |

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

## 模式 0  单条报告与关联问题

适用于新报问题, 旧单回访与开发中发现的关联报告

1. 读取完整 Issue 正文、点赞数（reactions）与全部评论（含其他用户补充的复现环境、新版实测、workaround，以及维护者是否已先回复，避免语境脱节或重复致谢）。
2. 结合当前 `master` 源码与 `git log` 核查，严格区分「已证实证据」与「代码推断」；若修复涉及旧用户持久化数据读取、权限、Logi/HID 硬件等高风险领域，在分析报告中显式标注需按 `AGENTS.md` 确认范围。
3. 给出分诊结论, 列出 Type, Status 与生命周期标签的当前值和建议值
   - 新确认的缺陷或需求保持 Open, 在着手复现或修改时核对主单是否已进入 In progress
   - 缺少关键复现信息：建议打 `status: needs-info`。
   - 已在 `master` 修掉但未发版：建议补打 `status: fixed-unreleased`。
   - 已在某个已发布版本修掉（有明确 commit + tag 证据）：建议附版本号直接关闭为 `completed`。
4. 需要社区回复时按上方「社区沟通与互动守则」起草 1–3 句. 仅需更新分类或进度时列清字段及变更范围, 待用户确认后执行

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
   - 已证实的重复单保留问题 Type, 确认主单后提议以 Duplicate 关闭, 回读主单关联. 仅症状相似或仍含独立问题的报告分别保留
   - 信息完整的待修单保持 Open, 核对 Type 和 Status, 按社区热度 (评论数, 参与人数, 点赞数) 与复现清晰度排序
3. **输出结构化确认表**：向用户展示可点击的 GitHub Issue 链接、一句话内容简述、热度指标（评论数 + 点赞数，高关注单显式标注）、归档结论、拟执行动作与 1–3 句回复草稿。**禁止未经用户确认直接批量评论、打标或关闭。**
4. **分批执行并节流**：获用户批准后逐条执行写操作，每条之间保留短暂间隔避免触碰 GitHub 二级速率限制。

仅回填元数据时分别核对开放单和已关闭单, 覆盖已有生命周期标签的条目. 写前复查并行变更, 写后按批核对 Type, Status, 开关状态, 关闭原因, 主单关联与保留标签. 请求中断时先回读, 只重试仍有差异的条目. 另列存在歧义或仍待复验的报告

## 绝对约束

- 不在本地写入任何 Issue 台账或缓存文件；每次均实时读取 GitHub 状态。
- 只有具备明确 commit 与已发布版本证据的 Issue 才可直接关闭为 `completed`；未验证推断一律走 `status: needs-info` 复验。
- Agent 修改 Type, Status, 标签, 评论和开关状态均属于对外操作, 按用户明确确认的范围执行
