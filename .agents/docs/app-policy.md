# Per-Application Policy & Button Pipeline Invariants

本文档定义 `[应用程序]` 分应用策略（滚动域 + 按键域）与输入事件管线的架构硬约束。修改配置 schema、应用匹配、按键解析、输入会话或 Logi divert 的贡献者与 agent 必须遵守以下边界。

## 1. 独立开关与草案保留（Plan B）

- 滚动域（`Application.scrollMode: ScrollAppPolicyMode`）与按键域（`Application.buttonMode: ButtonAppPolicyMode`）完全独立，切换任一域模式不得改变另一域的状态或草案。
- 两域均采用显式三态（`inherit` / `custom` / `disabled`），切离 `custom` 时保留 `scroll` 与 `buttons` 草案容器，不得在模式切换时销毁用户已配置的规则。
- `Application.inherit` 仅作为滚动域（`scrollMode == .inherit`）兼容桥接，不代理按键域。
- 所有向 `Application` 传入或拷贝配置容器的入口必须通过 `.clone()` 深拷贝（Copy-on-Fork），禁止与全局 `Options.shared.scroll` / `Options.shared.buttons` 共享引用对象。

## 2. Schema 版本化与迁移安全

- 配置版本号由 `OptionsSchemaVersion.current`（当前 `2`）与 `Options.shared.schemaVersion` 显式管理，由 `OptionsMigrator` 在启动读取阶段按序幂等升级。
- `v1 -> v2` 迁移前必须在 `UserDefaults` 写入只读备份 `applications_backup_v1`（仅写一次，不覆盖已有备份）。
- 降级与未知字段容错：未来版本字段与无法解析的按钮绑定通过 `PreservedUnknownItem` 保留原始 JSON 与相对位置，写回时无损合回；无法识别的 `systemShortcutName` 在 `ShortcutExecutor.resolveAction` 返回 `nil` 并由 `CompiledButtonPolicy` 离线过滤，禁止消费输入事件。
- 新增 `Options` 或 `Application` 持久化属性必须同步更新 `CLIOptionRegistry`、对应 CLI 命令与 `website/lib/kb/cli-schema.json`，并运行 `CLIRegistryCoverageTests`、`CLIRegistryRoundTripTests` 与 `CLIKnowledgeSyncTests`。

## 3. O(1) 策略编译、统一获胜绑定与事件管线性能

- 应用身份匹配统一走 `ApplicationMatcher`（精确 `bundlePath` -> 精确 `executablePath` -> 唯一无歧义 `bundleIdentifier`），禁止在热路径上调用 `NSWorkspace`、磁盘 IO 或字符串扫描。
- 前台应用上下文由 `FrontmostApplicationTracker` 事件驱动维护，`ButtonUtils` 离线预编译 `CompiledButtonPolicy` 与 `ActivePolicyTable(defaultPolicy, byDevice)`，前台切换为 O(1) 指针切换。
- `InputProcessor`、`LogiIntegrationBridge` 与 `ScrollCore` 统一调用 `ButtonUtils.shared.resolveWinningBinding(for:)` 选出单个获胜绑定（优先级：修饰键数量 -> 设备过滤器精确度 -> 声明顺序），禁止按动作前缀先过滤再匹配。
- 所有合成键盘/鼠标事件（包含 `ShortcutExecutor.execute(code:flags:)` 与标准按键软件重放）必须携带 `MosEventMarker.syntheticCustom`。
- `ButtonCore` 保持稳定的 `dispatchEventMask`，不动态增删键盘掩码；当全局与所有分应用均无启用绑定且 `InputProcessor.hasPendingSessions == false` 时暂停 `.defaultTap`。

## 4. 按压会话隔离、显式取消与硬件静态 Divert

- 活跃按压会话按 `(RuntimeDeviceID, EventType, code)` 隔离，禁止按裸 `(type, code)` 全局合并多设备或接收器多槽位。
- 跨应用按住抬起配对优先于当前活跃策略：应用切换至 `.disabled` 后，已按住的会话必须在 `.up` 时释放并消费配对抬起，新 `.down` 才按新应用策略透传。
- 非物理释放（配置变更、设备断连、权限撤销、录制接管、外部 divert 丢失）必须携带显式 `InputReleaseReason.cancel*` 并走 `cancelSession` / `cancelLogiButtonEvent`，禁止触发 `mosScroll` 的 `replayMouseTap()`。
- 禁止在前台应用切换时执行动态 HID++ divert。所有分应用 `.custom` 的 Logi 鼠标按键通过 `LogiUsageBootstrap` 静态聚合为 `UsageSource.appButton(key:)`（过滤主键 `0x0050`/`0x0051` 与不可解析动作），接收器侧被 divert 的标准鼠标键（Middle/Back/Forward）在未被滚动热键与按钮绑定消费时由 `LogiIntegrationBridge` 软重放原生鼠标点击。
- `LogiDeviceSession` 接收器多槽位状态（`pendingSetControlReportingAcks`、`divertReassertionWorkItems`、`LogiOwnershipKey.slot`、`applyUsage`、`temporarilyDivertAll` 与 `teardown`）必须按槽位显式隔离与遍历，录制期间禁止被常规 `applyUsage` 或发现完成覆盖。

## 5. 全链路回归门禁

- 凡触碰分应用策略、按键管线、滚动热键仲裁或 Logi divert 链路，必须遵守 `.agents/docs/hotkey-pipeline-gate.md`，在提交前运行 `scripts/qa/lint-hotkey-boundary.sh`、`scripts/qa/lint-logi-boundary.sh` 与 `scripts/qa/check-hotkey-pipeline.sh --auto`。
- 新增 `ScrollAppPolicyMode`、`ButtonAppPolicyMode`、`ScrollRole` 或 `InputReleaseReason` 成员时，必须同步补齐 `scripts/qa/hotkey-pipeline/scenario-matrix.json` 与 `MosTests/HotkeyPipelineRegressionTests.swift` 的全链路矩阵覆盖。
