# 分应用按键处理策略底层架构设计

时间: 2026-12-12
范围: P0 - P3 基础架构层 (不含偏好设置 UI 改动, 不含动态 HID++ divert 与动态键盘事件掩码)

## 1. 目标与边界

为 `[应用程序]` 模块建立与 `[滚动]` 对称且正交的 `[按键]` 分应用处理底座, 同时在策略查询与设备身份接口层为未来「按设备配置滚动与按键」预留无破坏扩展点.

已确认边界:

- 滚动与按键的继承开关完全独立, 各自保存「策略模式 + 配置草稿」 (方案 B: 切回继承或禁用时不丢失已配置的自定义规则)
- 配置引入显式版本号 (`optionsSchemaVersion = 2`) 与顺序升级管线 (`OptionsMigrator`), 兼容读取旧版 v1 配置
- CLI 与 deeplink 尚未上线, 随新模型同步演进, 无旧版 CLI 历史包袱
- 不实现切应用动态 HID++ divert, 不实现动态键盘事件掩码
- 滚动目标遵循事件目标窗口 (`.eventTargetUnixProcessID` / 适配器路由), 按键目标遵循当前前台激活应用

## 2. 架构分层

```mermaid
flowchart LR
    OPT[Options] --> MIG[OptionsMigrator]
    OPT --> COMP[PolicyCompiler]
    APP[ApplicationContext] --> RES[PolicyResolver]
    COMP --> RES

    CG[CGEvent] --> ROUTER[InputRouter]
    HID[HIDPP] --> ROUTER
    RES --> ROUTER

    ROUTER --> SESS[PressSessions]
    ROUTER --> EXEC[ShortcutExecutor]
    ROUTER --> SCR[ScrollHotkeys]
    ROUTER --> REC[KeyRecorder]

    COMP --> PLAN[HardwarePlanner]
    PLAN --> LOGI[LogiDeviceSession]
```

| 模块 | 职责 | 边界约束 |
| --- | --- | --- |
| `Options` / `OptionsMigrator` | 持久化读写, v1->v2 迁移, 分层容错编码与未知条目保留 | 纯数据与存储, 不触碰 UI 与事件拦截 |
| `ApplicationContext` | 共享的应用路径 / bundleIdentifier 匹配与前台激活应用快照 | 不在按键热路径查 `CGWindowList` 或 AX |
| `PolicyCompiler` / `PolicyResolver` | 预编译全局与分应用绑定策略, 维护含 `byDevice` 槽位的活跃策略表 | 只读解析, 不修改持久化配置 |
| `InputProcessor` / `LogiIntegrationBridge` | 唯一获胜绑定仲裁, 多设备/slot 按压会话, 物理释放与 `cancel` 取消语义 | `.up` 与 `cancel` 不按当前应用重查配置 |
| `LogiUsageBootstrap` / `LogiDeviceSession` | 静态接管聚合, 按设备投影, receiver per-slot 状态 / ACK / teardown 隔离 | 遵守 `scripts/qa/lint-logi-boundary.sh` |

## 3. P0: 配置版本号, v2 数据模型与迁移

### 3.1 版本号与升级流程

- 新增 `OptionItem.General.SchemaVersion = "optionsSchemaVersion"` (存储元数据哨兵键, 不属于 `OPTIONS_GENERAL_DEFAULT`, 当前版本为 `2`)
- 新增 `OptionItem.Application.LegacyV1Backup = "applications_backup_v1"` (首次 v1->v2 升级前留存原始 `applications` blob)
- `Options.readOptions()` 与 `CLIOfflineStore` 共享 `OptionsMigrator`:
  - `optionsExist` 缺失: 全新安装, 直接播种并写入 `optionsSchemaVersion = 2`
  - `optionsExist` 存在且 `optionsSchemaVersion < 2`: 留档备份后执行幂等 `v1 -> v2` 迁移并推进版本号至 `2`
  - `optionsSchemaVersion > 2`: 降级保护, 保留高版本号与未知数据, 不覆写降级
- `CLIConfigDocument.version` 对齐为 `2`, 兼容导入 `version == 1` 文档并经同一迁移规则升级

### 3.2 `Application` v2 结构

- `ScrollAppPolicyMode`: `inherit` | `custom` | `disabled`
- `ButtonAppPolicyMode`: `inherit` | `custom` | `disabled`
- `Application` 字段:
  - `schemaVersion: Int` (存储元字段, 写入 `2`, 解码缺失按 `1`)
  - `path: String` (主键, 写入口强制去重)
  - `bundleIdentifier: String?` (可选次级身份, 路径优先匹配, 仅唯一无歧义时回退)
  - `displayName: String?`
  - `scrollMode: ScrollAppPolicyMode` (默认 `.inherit`; 兼容属性 `inherit` 映射到 `scrollMode == .inherit`, 写盘镜像输出 `"inherit"` 以兼容降级读取)
  - `includedInScrollAllowlist: Bool` (默认 `true` 用于迁移旧条目与常规添加, 仅配按键且处于白名单模式时可设 `false`, 解决 B5 滚动白名单成员污染)
  - `scroll: OPTIONS_SCROLL_DEFAULT` (独立深拷贝实例, 修复 Copy-on-Fork 引用别名缺陷)
  - `buttonMode: ButtonAppPolicyMode` (默认 `.inherit`)
  - `buttons: OPTIONS_BUTTONS_DEFAULT` (独立深拷贝实例, 始终保留草稿列表; 内置 `preservedUnknownBindings` 逐条保留未知绑定)

### 3.3 分层容错与 v1 -> v2 映射

- `OptionsCodec` 补齐 `decodeApplicationsWithUnknowns` / `encodeApplications`:
  - 应用数组层逐条容错, 损坏或未来不兼容应用进入 `preservedUnknownApplications`, 不清空整张应用表
  - 单个应用的 `buttons.binding` 逐条容错, 保留原始未知元素并往返写回
- v1 解码映射:
  - `"inherit": true` (无 `scrollMode`) -> `scrollMode = .inherit`, `includedInScrollAllowlist = true`
  - `"inherit": false` (无 `scrollMode`) -> `scrollMode = .custom`, `includedInScrollAllowlist = true`
  - `"buttons": null` / 缺失 (无 `buttonMode`) -> `buttonMode = .inherit`, `buttons.binding = []`
  - `"buttons": { "binding": [] }` (无 `buttonMode`) -> `buttonMode = .disabled`, `buttons.binding = []`
  - `"buttons": { "binding": [非空] }` (无 `buttonMode`) -> `buttonMode = .custom`, 逐条解码保留绑定
  - 重复 `path` 条目按最后生效项合并去重 (对齐历史 `EnhanceArray` 命中语义)

## 4. P1: 策略编译, 应用上下文与统一优先级

- 抽离 `ApplicationContext` / `ApplicationMatcher` (脱离 `ScrollUtils`):
  - `matchApplication(for: NSRunningApplication?) -> Application?` (按 `bundleURL.path` -> `executableURL.path` -> 唯一无歧义 `bundleIdentifier`)
  - `FrontmostApplicationTracker`: 主线程监听 `NSWorkspace.didActivateApplicationNotification`, `didTerminateApplicationNotification`, `activeSpaceDidChangeNotification` 与 session/wake 复位, 维护当前前台应用快照与单调递增 `generation`
- 面向未来「按设备配置」的查询抽象:
  - `PolicyContext(targetAppPath: String?, bundleIdentifier: String?, device: DeviceProfileKey?, sourceAppPath: String?)`
  - `CompiledButtonPolicy`: 预解析 `prepareCustomCache()`, 过滤无效/未知动作, 按 `ButtonBindingTriggerKey` 分组, 附带 `isPassthrough`, `isEmpty`, `hasKeyboardTriggers`, `hasVirtualModifierActions`, `hasMosScrollBindings` 快筛标志
  - `ActivePolicyTable`: 含 `defaultPolicy: CompiledButtonPolicy` 与预留 `byDevice: [DeviceProfileKey: CompiledButtonPolicy]` 二级字典 (无设备覆盖时 `byDevice.isEmpty` 直接返回 `defaultPolicy`)
- 唯一获胜绑定与回环防护:
  - 统一 `ButtonUtils.resolveWinningBinding(for: InputEvent, context: PolicyContext?)` 顺序: 当前应用有效绑定 -> `deviceFilter` -> `(type, code)` -> 修饰键数量精度 -> 列表声明顺序. 消除 `LogiIntegrationBridge` 先筛 `logi*` 导致低优先级基础键压过带修饰键组合的问题
  - 修复 `RecordedEvent.==` 忽略 `deviceFilter` 的缺陷
  - `ShortcutExecutor.resolveAction` 对未知 `systemShortcutName` 返回 `nil` (不再消费无对应动作的按键); `ShortcutExecutor.execute(code:flags:)` 统一打上 `MosEventMarker.syntheticCustom` 防止分应用键盘绑定回环
  - `Options.shared` 批量变更 (如导入) 使用事务合并通知, 避免全量二次重编译

## 5. P2: 输入仲裁, 按压会话与录制交接

- `RuntimeDeviceID`: `.cgEvent` / `.hidPP(sessionID: UUID, slot: UInt8)` / `.unknown`
- `InputProcessor` 升级:
  - `PressSessionKey(device: RuntimeDeviceID, type: EventType, code: UInt16)`: 隔离不同硬件设备/slot 同时按住相同按键
  - 新增显式 `InputReleaseReason` (`physicalUp`, `cancelConfigChange`, `cancelDeviceDisconnect`, `cancelPermissionRevoked`, `cancelRecordingTakeover`, `cancelTapRecovery`): 仅 `physicalUp` 允许 `mosScroll` 的 `replayMouseTap()`, 全部 `cancel*` 路径只做状态归零不补发点击
  - 切入 `disabled` 应用时保留既有 `activeBindings` / `consumedTriggerClicks` 的配对释放, 仅对新 `.down` 放行
- 统一输入仲裁 (`InputArbitrationResult`):
  - `LogiIntegrationBridge` 合并检查录制状态, 唯一获胜绑定 (`logi*` / 通用动作) 与 `ScrollCore.handleScrollHotkey` 返回值, 避免滚动热键已消费却误判 `.unhandled`
  - 接收器模式下已 divert 的标准鼠标键 (`Middle` / `Back` / `Forward`) 仲裁为真正未消费时, 软件合成带 `MosEventMarker.syntheticCustom` 标记的原生鼠标 `down/up` 回放
- 录制交接:
  - 开始录制前先以 `.cancelRecordingTakeover` 清理既有活跃按键会话, 防止录制拦截 `.up` 导致虚拟修饰键卡死
  - `LogiDeviceSession` 的 `applyUsage` 与 discovery 完成回调遵守录制优先级守卫, 录制期间不覆盖 `temporarilyDivertAll()`
- 空绑定停用 tap (`ButtonInterceptionPlan`):
  - 当全局与全部分应用配置均无有效启用绑定且无待释放会话时, `ButtonCore` 停止安装 `.defaultTap` (存在绑定时保持稳定 mask, 不做动态键盘 mask 重建)

## 6. P3: Logi 多槽位隔离与静态接管收口

- `LogiDeviceSession` per-slot 隔离:
  - 引入 `SlotControlKey(slot: UInt8, cid: UInt16)` 作为 `pendingSetControlReportingAcks`, `divertReassertionWorkItems`, `LogiOwnershipKey` 索引键
  - `applyUsage` 与 `teardown` 遍历全部已就绪/已接管 slot 独立对账与释放按压状态, 不依赖当前巡检游标 `deviceIndex`
- `LogiUsageBootstrap` 与 `UsageRegistry`:
  - `UsageSource` 新增 `.appButton(key: String)`
  - `LogiUsageBootstrap` 扫描全局与所有 `buttonMode == .custom` 的分应用有效启用绑定, 排除主鼠标键与未知动作
  - `UsageRegistry` 支持按设备 (`DeviceProfileKey`) 过滤/投影有效 MosCode, 使 `DeviceFilter` 生效并为未来按设备配置就绪
- 补齐真实 teardown 与 multi-slot 回归单测, 并在 `.github/workflows/ci.yml` 中补全按键与 Logi 核心单测类

## 7. 验收矩阵

| 阶段 | 核心验证测试 |
| --- | --- |
| P0 | `OptionsMigrationTests`, `ApplicationPolicyPersistenceTests`, `OptionsButtonsLoaderTests`, `OptionsChangePropagationTests`, `ScrollTargetApplicationRulesTests`, `CLIRegistryCoverageTests`, `CLIRegistryRoundTripTests`, `CLIKnowledgeSyncTests`, `CLIConfigPortabilityTests`, `CLIIPCProtocolTests`, `CLIDeeplinkTests` |
| P1 | `ApplicationPolicyResolverTests`, `ButtonUtilsCacheTests`, `ButtonBindingTests`, `ScrollCoreHotkeyTests` |
| P2 | `InputProcessorTests`, `LogiBridgeDispatchTests`, `ButtonCoreLifecycleTests` |
| P3 | `LogiUsageBootstrapTests`, `UsageRegistryTests`, `UsageRegistryEndToEndTests`, `LogiDivertReconciliationTests`, `LogiTeardownTests`, `LogiBoundaryEnforcementTests` |
| 全程 | `scripts/qa/lint-logi-boundary.sh`, `scripts/qa/lint-agents.sh`, `scripts/qa/check-scroll-pipeline.sh --tier1-only`, `website` `npm run check:kb` |
