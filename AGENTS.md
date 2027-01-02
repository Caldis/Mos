# AGENTS.md

本文件是 Mos 仓库的通用 agent 入口。Claude、Codex 和其他自动化编码代理都应从这里开始；工具专属入口文件只保留跳转，不复制长指令。

## 指令优先级

当不同文件或历史记录互相冲突时，按以下顺序执行：

1. 用户当前请求、系统/工具安全规则。
2. 本文件 `AGENTS.md`。
3. `.agents/INDEX.md` 指向的专题文档和 `.agents/skills/*`。
4. 当前源码、Xcode 工程、test plan、`LOCALIZATION.md` 等活跃项目文件。
5. `docs/plans/` 中的历史设计、计划、复盘。

历史 plans 只能作为背景材料；构建命令、目录结构、target membership 和测试范围必须以当前工程为准。

## 启动流程

每个 agent 接手任务时先执行这组轻量索引：

1. 读本文件。
2. 读 `.agents/INDEX.md`，按任务类型进入对应专题文档或 skill。
3. 检查 `git status --short`，默认保留用户已有改动。
4. 只读取与当前任务相关的源码、测试和文档。

不要在 `CLAUDE.md`、`CODEX.md`、`.github/copilot-instructions.md` 或其他工具入口里维护第二份规则；它们应只指向 `AGENTS.md`。

## 并行开发与提交规范

- 所有任务开发均基于 `master`，并始终假定 `master` 上存在其他并行开发中的 agent。
- 开发过程仅专注于当前会话自身的任务范围，不修改无关文件，也不回滚或清理其他 agent 的未提交改动。
- 留意其他 agent 改动带来的上下文变化与合并冲突；编辑或提交前重新核对目标文件状态，妥善合并冲突而非直接覆盖。
- 改动及时提交，且仅暂存与提交当前会话自身的改动范围（显式指定文件路径，禁止使用 `git add -A` 或 `git add .` 携带其他 agent 的文件改动）。
- 修复 GitHub Issue 的 commit 统一使用 `Ref #N` 关联（禁止在未发版的 `master` 提交中使用 `Fixes #N` / `Closes #N` / `Resolves #N` 触发提前关闭）；push 与正式发布后的标签流转、双语通知及关闭由 `.github/workflows/issue-lifecycle.yml` 自动完成。
- 开发过程中禁止主动执行 `git push`。用户说「收尾」即明确授权将本次任务的提交推送到 `origin/master`，无需再次询问。其他推送须按用户明确授权的范围执行。正式发布仍遵循下方「人类确认边界」与 `release-preparation` skill。
- 完成阶段性任务时主动提示用户是否需要提交；整个任务收尾时必须提交并推送当前会话自身的全部改动。
- 当用户明确要求「收尾」时，必须完成推送：先完成相关验证与文档交叉一致性核对，仅精准提交当前会话自身的改动，随后拉取最新 `origin/master`、妥善变基或合并并行改动（保留工作区中其他并行 agent 的未提交改动）并复验通过后再执行 `git push` 并回读远端分支状态。
- 凡是推送、创建或更新 PR 等会触发 GitHub Actions CI / 自动构建（如 `Mos CI`、`Deploy Pages` 等）的操作，当前会话必须持续跟进对应 workflow 直至全部运行结束（例如通过 `gh run list --commit <sha>` / `gh run watch`），不可推完即止；若任一自动构建失败，必须立即排查日志、定位根因并修复，直至重新触发的 CI 全部通过后才算完成（若遇仓库外部权限或平台故障无法自行恢复，须明确汇报失败日志与阻塞点）。

## 项目硬约束

- Mos 是 macOS 菜单栏应用，技术栈是 Swift 5、AppKit、Xcode 工程和 Swift Package Manager。
- 最低系统版本是 macOS 10.13。新 API 必须有 availability gate 或 fallback。
- 常规构建和测试使用共享 scheme `Debug`，不要用 `-target Mos` 代替。
- 新增或移动 Swift 文件后，必须确认加入正确的 `Mos` / `MosTests` target，并跑一次相关 build 或 test。
- UI 文案必须本地化；因为最低支持 macOS 10.13，Swift 代码使用 `NSLocalizedString(_:comment:)`，不要使用 `String(localized:)`。
- Logi/HID、Accessibility、签名、notarization、发布和真实设备测试都属于高风险操作，必要时先向用户确认。
- 危险命令：`xcodebuild test` 加 `CODE_SIGNING_ALLOWED=NO` 会把 `Mos Debug.app` 重签成 adhoc，改变代码签名身份，触发 macOS TCC 重新弹"允许访问"授权窗；若此时有完整 Mos 实例在跑（带全局 CGEvent tap），模态弹窗会占住主线程冻结全部鼠标键盘输入。常规测试使用正常签名，禁止加 `CODE_SIGNING_ALLOWED=NO`（若确曾改动签名，跑完用正常身份重新 build 签回）。
- 单实例约束：启动本地 `Mos Debug.app` 供开发或手动验证前，必须先退出运行中的常规版 `Mos.app` 与已有 `Mos Debug.app` 实例，确认进程已退出后再启动，避免两个 Mos 同时接管全局 CGEvent tap 或 Logi HID++ 设备；跑 `xcodebuild test` 前可直接结束已有 `Mos Debug.app` 实例。

## 常用命令

```bash
xcodebuild -scheme Debug -configuration Debug -destination 'platform=macOS' build
xcodebuild -scheme Debug -destination 'platform=macOS' test
xcodebuild -scheme Debug -destination 'platform=macOS' test -only-testing:MosTests/<TestClassName>
LOGI_REAL_DEVICE=1 xcodebuild -scheme Debug -testPlan DebugWithDevice -destination 'platform=macOS' test
scripts/qa/lint-logi-boundary.sh
scripts/qa/lint-hotkey-boundary.sh
scripts/qa/lint-agents.sh
scripts/qa/check-scroll-pipeline.sh --auto
scripts/qa/check-hotkey-pipeline.sh --auto
scripts/qa/check-hil-bench.sh --auto
```

真实设备测试前必须确认 Logi 设备已连接。`scripts/qa/lint-logi-boundary.sh` 用于守住 `Mos/Logi` 和 `Mos/Integration` 的边界。

- 复验侧键拦截、绑定配对或浏览器误导航时，使用 `python3 scripts/qa/mouse-input-qa.py --help`。从本机运行注入探针，按 [输入事件端到端复验](.agents/docs/testing.md#输入事件端到端复验) 区分 Quartz、虚拟 HID 和实体设备证据。

## 质量门槛

改动完成前，根据风险选择验证，不要只靠静态阅读宣称通过。最低要求：

- bugfix 优先补回归测试；无法测试时说明原因和人工验证路径。
- Swift 逻辑改动至少跑相关 `MosTests`。
- 滚动插值流水线改动（`Mos/ScrollCore/`、`FrameClock/`、热路径 `Adapters/Shared/`、`ScrollCore.swift` 回调段或 `AppDelegate.swift` 显示变更回调）必须按 `.agents/docs/scroll-pipeline-gate.md` 执行 `scripts/qa/check-scroll-pipeline.sh --auto`（迭代期 Tier 1 确定性 7 维门禁，收尾/提交前 Tier 2 `-O` 真机配对门禁与可视化对比报告）；生产源码内测试/基准插桩严格限制在 `#if DEBUG` / `#if DEBUG && MOS_SCROLL_BENCHMARK` 且禁止静默刷新黄金基线。
- 热键与分应用策略流水线改动（`Mos/ButtonCore/`、`Mos/InputEvent/`、`Mos/Integration/`、`Mos/Shortcut/`、`Mos/Options/ApplicationPolicyContext.swift`、`Mos/Logi/` divert/usage/session、`Mos/Keys/KeyRecorder.swift` 或 `ScrollCore.swift` 热键段）必须按 `.agents/docs/hotkey-pipeline-gate.md` 执行 `scripts/qa/check-hotkey-pipeline.sh --auto` 与 `scripts/qa/lint-hotkey-boundary.sh`（Tier 1 21 场景 7 维全链路矩阵 + 枚举穷举契约，Tier 2 `-O` 真实 6 文件热路径零堆分配预算与可视化报告）；生产源码内测试 seam 严格限制在 `#if DEBUG` 且禁止删减矩阵场景或放宽预算。
- Xcode 工程、target membership 或跨模块改动跑 Debug build。
- UI 布局改动(storyboard 或纯代码视图)跑 `scripts/qa/render-ui.sh` 并逐张目检渲染 PNG;细则见 `.agents/docs/quality-gates.md` 的「UI 与本地化」。
- Logi/HID 改动跑相关单测，并在涉及边界时跑 `scripts/qa/lint-logi-boundary.sh`。
- ESP32-S3 硬件在环（HIL）验证：涉及 `Mos/Logi/`、`Mos/ButtonCore/`、`Mos/InputEvent/`、`Mos/Integration/`、`Mos/ScrollCore/` 或 `hardware/hid-bench/` 改动时，执行 `scripts/qa/check-hil-bench.sh --auto`（仅运行期只读探测与闭环测试，绝不刷机）。套件按在位板卡数量自适应分级（0 台零阻拦跳过；1 台单链路；2 台 `usb_bolt` + `ble_logi_kbd` 为日常最优组合；3 台再加非罗技 `usb_mouse` 为全场景上限，有屏可选）。当本次改动必须依赖 1/2/3 台物理设备才能完成真实闭环而在位台数不足时，agent 须明确提示用户所需台数、原因与推荐形态（详见 `.agents/docs/testing.md`），并在最终汇报中据实注明实测台数或跳过项，禁止虚报覆盖。改动显示 UI 时须回读并目检 `hardware/hid-bench/.harness/*_running.png` 与 `*_pass.png`（及主机预览 PNG）；改动 BLE 挂接或 BLE HID++ 路径时，确认已配对的 BLE 台架或实体蓝牙鼠标完成一次带 Input Monitoring 权限的真机闭环复验。ESP32 刷机边界见下方「人类确认边界」。
- 新增或修改交互设置时，必须同步 `OptionsSchema`/`CLIOptionRegistry`（registry 生成 help/schema），并跑 `MosTests/CLIRegistryCoverageTests` 守门测试；细则见 `.agents/docs/quality-gates.md` 的「CLI 同构」。
- 用户可见的行为变更、CLI registry 变更与发版，必须按 `knowledge-sync` skill（`.agents/skills/knowledge-sync/SKILL.md`）同步官网知识库（en+zh）；`MosTests/CLIKnowledgeSyncTests` 与 `website` 的 `npm run check:kb` 是守门。
- 准备发布、更新 appcast、签名/notarization 或创建 GitHub release draft 时，必须使用 `release-preparation` skill，不要自行拼接发布流程。正式发布流程（Team `N7Z52F27XK`、Developer ID 云端签名、`com.apple.developer.hid.virtual.device`、Sparkle appcast 签名及 `Caldis/Mos` GitHub Release）仅限项目维护者（`@Caldis`）；外部贡献者或普通 clone 用户仅需默认 `Debug` 构建，无需也不可执行发布流程，受限能力缺失时按 `Config/MosDebug.xcconfig` 自动降级。
- 处理社区 PR（评估/审查/合并/关闭/批量扫描）与发版后回访 issue 时，必须使用 `community-pr-loop` skill（`.agents/skills/community-pr-loop/SKILL.md`），不要自行拼接处理流程。
- 收到 GitHub Issue 链接或编号, 排障中查到相关报告, 跟进报告者回复, 追踪修复, 分诊积压或发版对账时, 必须使用 `issue-lifecycle` skill (`.agents/skills/issue-lifecycle/SKILL.md`). 接手和交付前分别核对 GitHub 原生 Type (分类), Status (进度) 和等待信息或发版的标签, 主动汇总待确认的 GitHub 操作. Issue 状态仅保存在 GitHub 远端

- 最终汇报只列出已执行的相关验证、与本次改动直接相关但无法执行的验证，以及真实剩余风险。
- 当用户要求「可视化」改动内容、架构变更、事件流水线调整或性能优化（特别是用于宏观验收而非逐行审代码）时：禁止退化成“结构化文字卡片 / 列表套壳”；必须以一秒可读懂的图形和动态表达为主体——优先使用交互式图表、SVG/Canvas 动画线框图（如事件包沿流水线流动、旧链卡死节点与新链自愈分流对比、热路径开销/时序可视化对比），文字仅作简短标签与注脚，并在图面直接高亮改动边界、薄弱环节与核心取舍，便于维护者从宏观层面快速发现潜在问题。

更完整的测试矩阵和代码质量规则见 `.agents/docs/testing.md` 与 `.agents/docs/quality-gates.md`。

## 社区贡献者规范（面向外部贡献者与 Agent）

本节专门面向外部社区贡献者及其使用的 AI 编码代理；核心维护者（`@Caldis`）按实际研发需要可选择性遵守。

- **角色判定（Agent 执行）**：Agent 仅通过 `git remote -v` 判断角色，不探测 `gh` 登录态、仓库权限或本机凭据：当 `origin` 未指向 `Caldis/Mos`（例如指向个人 fork）、存在指向 `Caldis/Mos` 的 `upstream` 或无有效 remote 时，按本节社区贡献者规范执行；当 `origin` 直接指向 `Caldis/Mos` 且用户未说明在准备社区 PR 时，按核心维护者环境处理（核心维护者仍可按需选择性遵循或跳过本节）。
- **改动范围克制**：提交 PR 时尽量保持改动小而聚焦，避免修改整体架构、主要滚动插值与事件管线，以及现有界面布局与交互设计；确需涉及较大范围改动时先在 Discussions 或 Issue 中对齐方案。
- **ESP32 HIL 套件为可选能力**：`hardware/hid-bench/` 仅供有硬件的维护者/测试者做实体 USB/BLE 闭环复验；没有 ESP32 硬件的社区贡献者无需采购或配置该套件，`scripts/qa/check-hil-bench.sh --auto` 会无阻拦自动跳过并提示常规 `MosTests` 与真机验证路径。
- **真机实际测试**：任何功能或缺陷改动完成后，必须在本机真机实际运行并验证效果（不仅限于静态构建或单元测试），引导用户完成真机复现与复验。
- **附带相关测试设备信息**：在 PR 描述中附带与本次改动直接相关的基础环境与设备信息以增强可信度并便于审核。无需过度详尽，按改动相关性选取即可（例如 macOS 版本、鼠标型号与连接方式、显示器/刷新率、键盘型号等）。
- **收集前先征得同意**：Agent 在收集本机设备/环境信息或将其写入 PR 描述前，必须先明确询问用户是否同意收集并公开附带；未经用户同意不得擅自探测或写入。

## 人类确认边界

AI 可以辅助实现、测试和整理文档，但这些动作必须由用户明确确认后再做：

- 发布 GitHub release、推送发布分支、提交 notarization 或签名相关变更。
- 运行真实设备测试或需要用户本机权限/设备状态的操作。
- 对 ESP32-S3 HIL 台架或任何已连接的 ESP32 设备执行刷机、擦除 NVS 或变更设备固件（`bench-flash.py`、`esp-harness flash`、`idf.py flash`、`esptool` 等）：常规测试与开发中严禁擅自刷机；只有两种情形允许直接刷机——（1）用户在当前请求中明确要求刷机；或（2）用户主动要求修改特定已接入 Mos 测试套件设备的固件行为（如屏幕 UI、LED 或固件协议），且实测 `?app` 确认该目标设备当前已运行 `mos-hid-bench` 固件，可直接对该目标设备刷机并回读验收。若目标设备原本不是 `mos-hid-bench` 套件固件（白板或其他用途开发板），或属于未主动要求修改固件的顺带改动/其他板卡同步，必须先说明原因与目标设备并征得用户同意；未获授权时仅可执行 `--build-only` 纯编译与主机侧单测（`esp-harness verify`）。
- 注入鼠标或键盘事件、移动光标、启动或退出其他用户应用的自动化测试与压测：会与用户的实时输入互相干扰，先征得同意并约定用户离开电脑的时段；用户在用电脑时只做不触碰桌面的验证。运行中的 `Mos.app`（常规版，仅在需要启动 `Mos Debug.app` 时先行退出以免双实例冲突）与 `Mos Debug.app` 实例除外，可直接结束并重新启动用于开发与测试。
- 提交安全报告、批量创建 issue/PR、或替用户对外声明维护结论。
- 合并变更文件超过 5 个或代码变更行数（新增 + 删除）超过 100 行的社区 PR。
- 修改会影响旧用户数据读取、更新检测、权限提示或持久化格式的行为。

确认边界不是普通任务的检查清单。只有当高风险动作与当前请求直接相关时，才说明需要用户确认；不要把未请求的高风险流程列为普通提交的剩余风险。

最终交付必须能解释改动原因、验证证据和剩余风险。

发布流程中的 push、publish 和对外可见 release 动作必须单独列为“用户确认后执行”，不要混入 agent 可直接执行的主命令序列。

## 索引入口

- `.agents/INDEX.md`：任务类型到文档/skill 的路由表。
- `.agents/docs/code-map.md`：模块地图和边界说明。
- `.agents/docs/testing.md`：构建、测试、真实设备和发布验证矩阵。
- `.agents/docs/quality-gates.md`：可测试性、热路径、持久化、本地化和发布质量门槛。
- `.agents/skills/README.md`：仓库内 agent skills 清单。
- `LOCALIZATION.md`：完整本地化指南。
