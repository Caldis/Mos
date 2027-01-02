# Quality Gates

本文件定义 agent 改代码前后要守住的质量门槛。

## 可测试性

- 新行为优先落到可测试的纯逻辑、planner、packet builder、formatter 或 bridge 层。
- bugfix 优先补回归测试；测试应覆盖旧失败路径。
- 不为了测试暴露宽泛 API。优先使用小型 internal helper、protocol、test double 或现有 seam。
- 新增测试文件必须确认加入 `MosTests` target。

## 热路径

`Mos/ScrollCore/`、输入事件处理和 HID 回调路径要避免：

- 不必要的对象分配或数组复制。
- 同步 I/O、重日志、频繁 NotificationCenter 广播。
- 把 UI、持久化或外部服务调用塞进事件热路径。
- 没有必要的跨模块依赖。

## 滚动插值流水线回归与零泄露

详细标准与 7 维验收指标见 `.agents/docs/scroll-pipeline-gate.md`。核心守门约束：

- 触及滚动插值核心路径（`ScrollPoster`、`ScrollFilter`、`Interpolator`、`FrameClock/*`、`ScrollPhase`、`ScrollDispatchContext`、热路径 `Adapters/Shared/*`、`ScrollCore` 回调段）时，迭代中跑 `scripts/qa/check-scroll-pipeline.sh --tier1-only`，收尾提交前跑 `scripts/qa/check-scroll-pipeline.sh --auto`（触发 Tier 2 7 维配对门禁与交互式 `regression-report.html`）。
- 生产代码内仅允许 `#if DEBUG` 薄测试 seam 与 `#if DEBUG && MOS_SCROLL_BENCHMARK` 基准打点；`#else`（Release）分支保持零额外字段、零额外分支、零符号残留。发版归档前须跑 `scripts/qa/audit-release-no-test-leak.sh` 机械验证零泄露。
- 禁止未经维护者审阅曲线 diff 私自以 `MOS_UPDATE_GOLDEN=1` 覆盖 `scripts/qa/scroll-pipeline/golden-baseline.json`，禁止以 `--rounds < 3` 或 `-Onone` 耗时替代 `-O` 性能结论。

## 持久化兼容

改动 `UserDefaults` key、shortcut identifier、Logi cache key、CID/feature 常量或 Sparkle `CURRENT_PROJECT_VERSION` / appcast build number 时，必须考虑旧用户数据能否继续读取、更新检测是否仍正常。

需要兼容时，补 canary 或迁移测试；不能兼容时，必须在说明中明确风险和用户影响。

## Logi / HID

- HID++ packet 构造和 divert/reconcile 决策应保持可单测。
- 普通应用层不要直接引用 Logi 内部 session、packet、feature 实现。
- 涉及 `Mos/Logi/` 或 `Mos/Integration/` 边界时运行 `scripts/qa/lint-logi-boundary.sh`。
- 真实设备逻辑必须由 `LOGI_REAL_DEVICE=1` gate 隔离。

## ESP32-S3 HIL 台架

- 仪表 UI（`hardware/hid-bench/main/status_display.c`）与板载 RGB LED（`status_led.c`）保持严格可选依赖，固件核心完全无屏可运行；有屏设备变更显示布局或进度仪表后必须回读真机 `?dump` PNG（`*_running.png` / `*_pass.png`）并目检确认无重叠无裁切；USB 挂起/未授权或 BLE 未连接时 LED 以 1 Hz 慢闪黄灯告警并覆盖陈旧 `pass`/`idle` 状态。
- 固件包含 `ble_logi`（`0x046D:0xBEE3`）与 `ble_logi_kbd`（`0x046D:0xBEE4`，顶层集合顺序 `[Keyboard 0x01/0x06, Mouse 0x01/0x02, Vendor 0xFF43/0x0202]`）以覆盖 M720 / MX Master 3 等 Keyboard 主用途复合 BLE 鼠标，并按 `(芯片 MAC, profile, salt)` 派生独立固定的 BLE 静态随机地址以持久保留 NVS 配对键与 GATT 缓存隔离；`macos_hid_observer.swift` 与 `test_closed_loop_ble_hidpp_with_live_progress` 同步校验 `kIOHIDTransportKey == "Bluetooth Low Energy"`、`kIOHIDDeviceUsagePairsKey`、`hasMouseCollection` 及 BLE `devIdx=0xFF` HID++ 2.0 闭环；`scripts/qa/check-hil-bench.sh` 同时统计 USB 与 BLE 形态在位设备，并在无设备时诊断 macOS `Port-USB-C` 是否处于 `Unauthorized` 限制态。
- 涉及 `Mos/Logi/`、`Mos/ButtonCore/`、`Mos/InputEvent/`、`Mos/Integration/`、`Mos/ScrollCore/` 或 `hardware/hid-bench/` 时运行 `scripts/qa/check-hil-bench.sh --auto`；无硬件环境自动零阻拦跳过，agent 须在验证报告中据实标明已跳过硬件 HIL，不可虚报覆盖。
- 严禁在常规测试与开发中擅自对 ESP32 设备刷机或擦除 NVS：仅当用户明确要求刷机，或用户主动要求修改特定已接入 Mos 测试套件设备的固件行为且实测 `?app` 确认目标板卡当前已运行 `mos-hid-bench` 固件时，才可直接对该目标设备刷机并回读验收；目标设备非 `mos-hid-bench` 套件或非用户主动要求改固件的场景必须先征得同意，未获同意前仅允许 `--build-only` 纯编译与主机侧测试（`esp-harness verify`）。日常 Mos 应用侧测试复用已烧录固件与串口运行期指令（`profile` / `hid` / `logi` / `bench`），无需改固件或刷机。

## UI 与本地化

- Swift 文案使用 `NSLocalizedString(_:comment:)`；因为 Mos 最低支持 macOS 10.13，不要使用 `String(localized:)`。
- `Mos/Localizable.xcstrings` 和 `Mos/mul.lproj/Main.xcstrings` 保持分离。
- 不重命名已被代码、持久化或 Interface Builder 使用的 key。
- UI 改动检查长文本、Light/Dark Mode、Auto Layout 和 macOS 10.13 fallback。
- **双层 UI 可达性与 Storyboard 完整性门禁**：
  1. 静态检查（~90ms，已接入 `scripts/qa/lint-agents.sh` Linux CI）：`scripts/qa/lint-storyboard.py` 校验全部 `.storyboard`/`.xib` 的 `customClass` 存在性、`@IBAction` selector 与 `@IBOutlet` 声明，并强制要求以 `<customView customClass="X">` 挂载的 `NSControl` 子类显式维护 `isEnabled` 存储并同步 `super.isEnabled`。
  2. 运行期零 PNG 交互审计（~0.4s，已接入 macOS CI）：`scripts/qa/render-ui.sh --audit-only` 运行 `MosTests/UIInteractionAuditTests`，递归校验 20 个真实场景（全部偏好设置分页、应用程序空态/有数据/选中/删除状态机、按键全局与分应用弹窗、CLI 面板、Donate、Welcome 26.0/27.3+）的约束无歧义、文本无坍缩、可见控件 `isEnabled` 一致性、真实响应链/菜单/手势/回调连线、AppKit `hitTest` 无遮挡以及真实点击派发；迭代期零 PNG 渲染与零多模态 token 开销。
- **UI 布局改动(storyboard 或纯代码视图)收尾前跑完整 `scripts/qa/render-ui.sh`**
  （静态检查 + `UIInteractionAuditTests` + `UILayoutSmokeTests`）并逐张目检双外观渲染 PNG；改动涉及的界面未被覆盖时，先补用例再改布局。
- AppKit 布局与交互已踩坑备忘：
  - `<customView customClass="X">` 解码 `NSControl` 子类时 `cell == nil`，默认 `NSControl.isEnabled` 恒为 `false`，必须在子类显式覆盖 `isEnabled` 存储并同步 `super.isEnabled`。
  - 连续回调滑块（`NSSlider.isContinuous = true`）在 `.leftMouseDragged` 期间以 60–120 Hz 触发：UI 数值实时更新，但 `Options` 写入需节流（如 120ms 合并）并在松手、切换目标或 `viewWillDisappear` 时立即刷盘，避免高频 `UserDefaults` / `JSONEncoder` 写入风暴。
  - `NSBox` 不要直接替换 `contentView`（高度坍缩、内容叠压），应向默认 `contentView` 加子视图并用约束撑开；`NSBitmapImageRep.draw(in:)` 默认 copy 语义，垫底色合成必须显式 `.sourceOver`；`NSImage.lockFocus` 在无头测试环境丢弃绘制。

## CLI 同构

Mos 的每个交互设置都必须可经内嵌 CLI（`mos get/set`、`mos app`）脚本化访问。机制与规则：

- 单一信源链：`Mos/Options/OptionsSchema.swift`（存储绑定）→ `Mos/CLI/CLIOptionRegistry.swift`（CLI 元数据）→ help/schema 输出（生成式）。新增或修改交互设置时必须同步这条链。
- 守门测试：`MosTests/CLIRegistryCoverageTests` 用 Mirror 对账容器 stored property 与 registry。漏加会红灯并给出修复指引；**空理由豁免属于违规绕过**（`coverageExemptions` 必须写明该设置只应存在于 GUI 的原因）。
- 每个新设置条目要在 `MosTests/CLIRegistryRoundTripTests` 补一条写读往返用例。
- help 文案英文单语、纯字符串（不走 `NSLocalizedString`，见 `LOCALIZATION.md` 豁免记录）。
- 配套 skill（`Mos/CLI/Skill/SKILL.md` canonical，`.agents/skills/mos-cli/` 为仓库副本，`.claude/skills` 是指向 `.agents/skills` 的 symlink）只引用 `mos --help`；禁止复制命令表或 key 清单；`MosTests/CLISkillConsistencyTests` 机械守卫这两条。
- 修改 CLI 输出信封、退出码语义或 IPC 帧格式属于对外契约变更，必须同步 `CLIArgumentParsingTests`/`CLIIPCProtocolTests` 并在说明中标注。

## 知识库同步

官网 `/kb`（website/content/kb, Fumadocs, en+zh 硬平价）是面向用户与 agent 的文档单一入口。机制与规则：

- 判定与文件地图见 `.agents/skills/knowledge-sync/SKILL.md`；用户可见行为变更必须同步对应 KB 页面（en 与 zh 同改）。
- CLI reference 由提交的 `website/lib/kb/cli-schema.json` 快照渲染；registry 变更后运行 `scripts/kb/sync-cli-schema.sh` 刷新。`MosTests/CLIKnowledgeSyncTests` 守门快照新鲜度（生成器与守门共用 `CLIOptionRegistry.schemaPayload()`，零漂移）。
- `website/scripts/verify-kb.mjs`（`npm run check:kb`，build 前置 → Pages 部署门）强制 en/zh 平价、meta 完整性与快照可解析。

## 发布

准备发布、更新 appcast、生成或签名 release artifact、notarization 和 GitHub release draft 必须使用 `.agents/skills/release-preparation/SKILL.md`。每次 release 都必须让 `CURRENT_PROJECT_VERSION` 唯一递增。不要在没有用户确认的情况下发布 release 或推送发布分支；在计划或命令列表中也要把 push/publish 与可自动执行步骤分开。
