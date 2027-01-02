# Testing Matrix

本文件用于选择验证范围。不要用“看起来没问题”代替实际命令输出。

## 常规命令

```bash
xcodebuild -scheme Debug -configuration Debug -destination 'platform=macOS' build
xcodebuild -scheme Debug -destination 'platform=macOS' test
xcodebuild -scheme Debug -destination 'platform=macOS' test -only-testing:MosTests/<TestClassName>
xcodebuild -scheme Debug -destination 'platform=macOS' test -only-testing:MosTests/<TestClassName>/<testMethodName>
```

常规验证使用 `Debug` scheme。不要把历史 plans 里的 `-target Mos` 或旧 scheme 当作当前事实。

## 按改动选择验证

| 改动类型 | 最低验证 | 追加验证 |
|----------|----------|----------|
| 文档 / agent 配置 | `git diff --check`，检查相关链接和路径 | `rg` 查旧路径或旧入口 |
| Swift 纯逻辑 | 相关 `MosTests/<TestClassName>` | 全量 `xcodebuild ... test` |
| 新增 / 移动 Swift 文件 | Debug build | 相关测试类 |
| ScrollCore 热路径 | `scripts/qa/check-scroll-pipeline.sh --tier1-only`（含 `ScrollPipelineRegressionTests`） | 收尾提交前跑 `scripts/qa/check-scroll-pipeline.sh --auto`（触发 Tier 2 7 维门禁与可视化报告），必要时人工滚动验证 |
| ButtonCore / Shortcut / InputEvent / 分应用策略 | `scripts/qa/check-hotkey-pipeline.sh --tier1-only`（含 `HotkeyPipelineRegressionTests` 21 场景矩阵）与 `scripts/qa/lint-hotkey-boundary.sh` | 收尾提交前跑 `scripts/qa/check-hotkey-pipeline.sh --auto`（触发 Tier 2 真实切片 `-O` 预算与可视化报告），必要时人工验证 |
| Logi / HID | `scripts/qa/check-hotkey-pipeline.sh --auto`，`scripts/qa/lint-logi-boundary.sh`，相关 `MosTests/Logi*` 测试 | `scripts/qa/check-hil-bench.sh --auto`（已接 ESP32 自动闭环，无硬件自动跳过不阻拦），真实设备测试 |
| ESP32-S3 HIL 台架 (`hardware/hid-bench/`) | `scripts/qa/check-hil-bench.sh --force`（主机协议/显示/LED 单测 + 在位 ESP32 闭环） | 有屏设备回读目检 `.harness/*_running.png` / `*_pass.png`，无屏 Zero 核对 LED 状态跃迁 |
| UI / Storyboard 交互与布局 | `scripts/qa/render-ui.sh --audit-only`（含 `lint-storyboard.py` 静态检查 + `UIInteractionAuditTests` 20 场景零 PNG 交互可达性审计） | 涉及视觉/布局调整时跑完整 `scripts/qa/render-ui.sh` 并目检深浅色 PNG |
| 本地化 / UI 文案 | 检查 `LOCALIZATION.md`，确认 `.xcstrings` 同步 | 长文本、Dark Mode、macOS 10.13 fallback 人工验证 |
| 准备发布 / appcast 更新 | `release-preparation` skill 内的验证步骤 | GitHub draft 与 appcast URL 对齐 |

## 滚动管线基准

`scripts/qa/scroll-pipeline-benchmark.py` 在临时源码副本中构建 Mos. 探针使用实际帧时钟、ScrollPoster、CGEvent 字段编码和投递队列, 在系统投递之前记录出帧. 运行入口使用独立进程, 测量范围从 ScrollPoster 收到输入到投递队列出口. 需要 macOS、Xcode、Python 3 和已唤醒的显示器. `nsscreen` 需要 macOS 14 或更高版本

```bash
# 统一路径自动路由门禁（按 git diff 自动执行 SKIP / Tier 1 / Tier 1+2）
scripts/qa/check-scroll-pipeline.sh --auto

# 7 维配对门禁（默认对比 HEAD，输出 summary.json 与交互式 regression-report.html）
python3 scripts/qa/scroll-pipeline-benchmark.py gate --baseline HEAD --out /tmp/mos-scroll-gate

# 跨历史版本 7 维演进回测
python3 scripts/qa/scroll-pipeline-benchmark.py history \
  --revisions 4.0.0 4.0.1 4.0.2 4.2.0 4.2.1 4.3.0-beta-20260820.1 4.4.0 4.4.1 WORKTREE \
  --rounds 3 --out /tmp/mos-scroll-history

# Release 二进制零泄露审计
scripts/qa/audit-release-no-test-leak.sh /path/to/Release/Mos.app

python3 scripts/qa/scroll-pipeline-benchmark.py cpu \
  --baseline a4c6794 --out /tmp/mos-scroll-cpu
python3 scripts/qa/scroll-pipeline-benchmark.py curves --out /tmp/mos-scroll-curves
python3 scripts/qa/scroll-pipeline-benchmark.py normalization --out /tmp/mos-scroll-normalization
python3 scripts/qa/scroll-pipeline-benchmark.py starts --out /tmp/mos-scroll-starts
python3 scripts/qa/scroll-pipeline-benchmark.py starts --display Type-c --alternate-display HX270S --out /tmp/mos-scroll-cross-screen
python3 scripts/qa/scroll-pipeline-benchmark.py report /tmp/mos-scroll-curves/trials.jsonl
```

- CPU 对照固定选用 CVDisplayLink 并关闭归一化, 在关闭覆盖率计数的优化构建中, 以 80 次每秒的输入预热 0.5 s, 测量 3 s. `--control` 可加入一个中间版本. `a4c6794` 使用内联 CVDisplayLink, 可作为抽取帧时钟前的基线
- `normalization` 在同一候选版本中配对测量开启和关闭, 分别比较自动选屏与固定同一物理时钟源. 选屏汇总记录首次会话和复用绑定时的查询、绑定耗时
- `starts` 记录冷启动会话、后续会话和模拟显示变更失效后的首个会话. `--alternate-display` 增加跨到另一屏和返回原屏的测量. `first-frame-summary.tsv` 汇总选屏、同步提交、首次插值回调以及首个非零位移事件的耗时
- 曲线默认在各屏幕上采集三种时钟和归一化开关的组合. `--display` 可指定屏幕名或 CGDisplay ID, `--rounds` 可设置重复次数. `--revision` 可选择已提交的候选版本, 省略时构建当前工作区. `--packages` 可复用 Xcode 的 SourcePackages 目录, 每次采集使用新输出目录
- 曲线的 `--targets` 用于测试采用共享发帧档位的历史版本. 按屏出帧的当前版本使用 `curves` 采集各物理屏幕的原生回调与位移
- `trials.jsonl` 保存原始记录和版本标识. CPU 输出 `cpu-runs.tsv` 和 `cpu-summary.tsv`, 包含单核 CPU、每次输出开销、实际输出频率和配对差值. 曲线输出 `curve-summary.tsv` 和 `curves.html`, 可以切换屏幕和归一化状态. 曲线汇总分别记录源时钟、目标帧率和进入位移计算的频率. T90 为累计输出到达该轮最终位移 90% 的时间
- 比较两个版本前核对实际时钟绑定、输出频率和累计位移. CPU 数字涵盖探针进程在测量窗口的工作, 曲线以系统投递前的事件为准. 用户在目标应用中实滚验证主观手感

## 热键与分应用策略回归门禁

`scripts/qa/check-hotkey-pipeline.sh` 与 `scripts/qa/hotkey-pipeline/hotkey-benchmark.py` 构成热键全链路 7 维回归门禁 (细则见 `.agents/docs/hotkey-pipeline-gate.md`):

```bash
# 按 git diff 自动路由 SKIP / Tier 1 / Tier 1+2
scripts/qa/check-hotkey-pipeline.sh --auto

# 静态边界, 零泄露与反动态 divert 检查
scripts/qa/lint-hotkey-boundary.sh --check-gate-diff origin/master

# 强制跑完整 Tier 1 (21 场景矩阵 + 19 个相关测试类) + Tier 2 (真实 6 文件 -O 切片零堆分配预算 + 交互式 HTML 报告)
scripts/qa/check-hotkey-pipeline.sh --force-tier2 --base HEAD --out /tmp/mos-hotkey-gate
```

- Tier 1 (`MosTests/HotkeyPipelineRegressionTests.swift`) 强校验 `scripts/qa/hotkey-pipeline/scenario-matrix.json` 全部 21 项场景 1:1 执行，并穷举 `ScrollAppPolicyMode(3) x ButtonAppPolicyMode(3)`、`ScrollRole(3)` 与 `InputReleaseReason(7)`。
- Tier 2 (`scripts/qa/hotkey-pipeline/hotkey-benchmark.py`) 使用 `swiftc -O -whole-module-optimization` 编译真实 6 文件生产热路径切片 (`CompiledButtonPolicy`, `ApplicationPolicyContext`, `InputEvent`, `KeyCode`, `RecordedEvent`, `EnhanceArray`)，校验单次调用纳秒预算与线程隔离 `malloc_logger` 零堆分配，并输出 `summary.json` 与 `hotkey-regression-report.html`。

## 输入事件端到端复验

`scripts/qa/mouse-input-qa.py` 用本机 Quartz 发送一对侧键按下和松开，在 Mos 的事件监听前后观察同一编号，再核对浏览器页面。远程桌面只需操作浏览器，侧键从 Mac 本机进入事件链。探针需要 macOS 10.15+、Xcode 命令行工具以及当前终端已有的辅助功能、输入监听和屏幕录制权限。浏览器使用前台窗口的标题确认测试目标。

准备修复前后的两份正常签名 Debug 构建，分别放在独立的 DerivedData 中。`app` 子命令接受已有辅助功能授权的 `com.caldis.Mos.debug`，并从实际启动的 Debug 实例确认输入已就绪。退出其他运行中的 Mos，再开始测试。工具先启动独立的本机 launchd 定时器，每轮只启动一份 Debug，绑定通过进程参数载入。到期时定时器会退出该会话的 Debug。

以下用 #1068 作例子。先运行 `start`，保存输出的 `session`，用 Chrome 访客窗口打开输出的 `url`，沿页内链接依次访问第 1、2、3 页。在最左边的 macOS 桌面运行测试，确保绑定的「向左移动空间」没有可切换的目标。每轮 `check` 都从第 3 页开始，退页后从浏览器前进回到第 3 页。

探针需要页面有可点击的露出区域。如果提示窗口被覆盖，可放大验收窗口后重试。

```bash
python3 scripts/qa/mouse-input-qa.py start

# 把 path 变量设为前一步输出的会话和实际的 Debug app 路径。
python3 scripts/qa/mouse-input-qa.py check "$qa_session" --expect both --page 2
python3 scripts/qa/mouse-input-qa.py app "$qa_session" "$qa_baseline_app" --bind 3=moveSpaceLeft
python3 scripts/qa/mouse-input-qa.py check "$qa_session" --expect up --page 2
python3 scripts/qa/mouse-input-qa.py app "$qa_session" "$qa_fixed_app" --bind 3=moveSpaceLeft
python3 scripts/qa/mouse-input-qa.py check "$qa_session" --expect none --page 3
python3 scripts/qa/mouse-input-qa.py check "$qa_session" --button 5 --expect both --page 3
python3 scripts/qa/mouse-input-qa.py stop "$qa_session"
```

`check` 返回非零表示输入链或页面与预期不符。保留会话内的 `results.jsonl` 作为对照证据。`stop` 清除该会话的 launchd 任务，并核对 Debug 持久设置和启动前一致。关闭为验收打开的浏览器窗口。

- **Quartz** 覆盖系统鼠标事件经过 Mos 到浏览器的路径，组合键的精确按下和松开语义另用 `InputProcessorTests` 验证。
- **虚拟 HID** 需要实际创建设备，并确认系统解析了它发出的 HID 报告。CoreHID 使用系统授权的 `com.apple.developer.hid.virtual.device`。此工具的记录标为 `quartz`，HID 设备枚举和报告链路需要单独证据。
- **实体设备** 覆盖 USB / 蓝牙和 Logitech HID++ 等硬件特有行为，按下面的设备测试流程验收。

## 真实设备测试

Logitech HID++ 端到端验证按三层互补:

1. 非交互实机硬件套件 (`scripts/qa/test-logi-device.sh`): 运行前先向用户确认设备已连接且期间不操作鼠标. 自动退出常规版 `Mos.app` 并在结束后恢复、仅跑 `DebugWithDevice` 实体设备类、阻断全跳过假绿, 覆盖拓扑、divert 回读、BLE 原生保护、`stop()` 硬件恢复、分应用静态 divert、录制模式恢复、多键差分 divert、DPI 与 SmartShift (`0x2111`/`0x2110`) 硬件往返
2. 可选无人值守虚拟 HID 内核重放 (`MosTests/LogiVirtualHIDReplayTests`, 仅在修改 HID++ 或输入流水线后按需显式开启 `LOGI_VHID_REPLAY=1` / `scripts/qa/test-logi-device.sh --vhid`): 仅存在于 `MosTests/` 测试目标, 零代码进入生产版 `Mos.app`, 且默认 `xcodebuild test`、CI 与社区开发者环境无副作用秒级跳过. 显式开启时依赖 macOS 15+ 与 `com.apple.developer.hid.virtual.device` (本地 `MosDebug.local.xcconfig` 已具备, 无授权环境自动 `XCTSkip`), 通过 `CoreHID.HIDVirtualDevice` 发布纯 Vendor Page (`0xFF43`) 虚拟接收器, 不干扰桌面光标/窗口, 在真实内核 `IOHIDManager` / `IOHIDDeviceSetReport` / `IOHIDDeviceRegisterInputReportCallback` 链上重放单键与多键组合按下/松开报文. 注: macOS CoreHID 会把虚拟设备的 `kIOHIDTransportKey` 固定标为 `Virtual`, 无法替代真实蓝牙直连 (`Bluetooth Low Energy`) 物理开关验证
3. 人工交互式物理按键验证 (`scripts/qa/test-logi-device.sh --interactive` 或 HID++ Debug 面板 `Self-Test…`): 自动串联四阶段全链路验证 — 前置 divert 写入与 `GetControlReporting` 硬件回读 (HID++ `bit0=1` 且 BLE 原生键 `bit0=0`), HID++ 物理按键按下/松开与下游 `LogiIntegrationBridge` / `InputProcessor` 无残留验证, BLE 原生标准键 (`Middle #2`, `Back #3`, `Forward #4`, 临时 `.defaultTap` 拦截防误触) 验证, 后置 divert 解除归零 (`bit0=0`) 回读与用户原绑定恢复. 紧凑浮动互动 HUD (`LogiSelfTestWizard`) 随状态实时更新并自动推进, 同时持续原子写入实时进度 JSON 到 `~/Library/Logs/Mos/hidpp-interactive-test-status.json` (`MOS_INTERACTIVE_TEST_STATUS_PATH` 可重定向) 供 agent 与测试脚本实时读取监控

```bash
# 1. 默认非交互硬件套件
scripts/qa/test-logi-device.sh

# 2. 可选无人值守 CoreHID VHID 内核重放（修改 HID++ / 流水线后按需执行，默认 test 跳过）
scripts/qa/test-logi-device.sh --vhid
# 或等价环境变量入口：
LOGI_VHID_REPLAY=1 TEST_RUNNER_LOGI_VHID_REPLAY=1 xcodebuild -scheme Debug -destination 'platform=macOS' test -only-testing:MosTests/LogiVirtualHIDReplayTests

# 3. 交互式物理按键测试（自动弹出浮动 HUD 并持续刷新进度 JSON）
scripts/qa/test-logi-device.sh --interactive

# 仅跑单个测试类或用例
scripts/qa/test-logi-device.sh --only LogiFeatureActionDeviceTests

# 原始 xcodebuild 入口（与脚本等价，注意先手动退出常规版 Mos.app）
LOGI_REAL_DEVICE=1 xcodebuild -scheme Debug -testPlan DebugWithDevice -destination 'platform=macOS' test
```

不要把真实设备失败和普通单测失败混为一谈。先确认环境、设备连接、输入监听权限，再判断代码行为。

## ESP32-S3 HIL 台架（可选实体 USB/BLE 硬件闭环）

`hardware/hid-bench/` 基于 `esp-harness` v4 提供可控的 ESP32-S3 实体鼠标与罗技 HID++ 2.0 模拟器，补齐 Quartz 与 CoreHID VHID 之外的真实 `kIOHIDTransportKey == "USB"` / BLE 物理链路验证：

- **统一门禁入口（社区零阻拦）**：`scripts/qa/check-hil-bench.sh --auto`（或 `--force` / `--probe` / `--require-hardware`）。检测到在位 ESP32-S3 台架时自动对全部已连接设备运行主机单测与非侵入式真机闭环；未连接硬件（如社区贡献者或 CI）时退出码为 0 并打印降级提示与 agent 汇报要求，不阻拦任何 PR 或本地开发。
- **分级数量组合与按需提示规则（非强制三台）**：套件按在位板卡数自动分档（有屏板卡保持严格可选）：
  - `0 台`（社区/CI）：自动跳过返回 0，回退 `MosTests`（含 `LogiMultiDeviceTests`）+ `check-hotkey-pipeline.sh` + `mouse-input-qa.py`。
  - `1 台`：单物理链路（USB 或 BLE）闭环。
  - `2 台`（日常研发最优组合）：`1 台 usb_bolt` + `1 台 ble_logi_kbd`（已配对 BLE），覆盖约 90% 多设备与跨传输高危场景。
  - `3 台`（完整全场景上限）：在 2 台基础上追加 `1 台 usb_mouse`（非罗技标准有线鼠标 `0x303A:0x4004`），拉齐全部 3 类物理鼠标生态（多于 3 台无额外收益）。
  - **在位台数不足时主动提示用户**：若当前改动必须依赖指定台数完成物理闭环而在位数量不足，agent 须明确提示用户所需台数、原因与建议形态（1 台：单链路物理 USB/BLE 协议或固件改动；2 台：跨传输策略隔离、多设备录制/诊断/主会话路由、同型号断连隔离、噪声邻居或热拔出对端保活；3 台：非罗技 `CGEventTap` + 双罗技 `HID++` 三生态混跑隔离、顶层 VID 过滤或发版前全形态回归），不得静默宣称已覆盖。
- **双设备/多设备同步支持（任意 2+ 台组合与三形态混跑隔离）**：支持同时接入任意 2 台及以上 ESP32-S3 台架（如 `waveshare_360` + `waveshare_zero`，或三板混跑：`waveshare_360` 常驻 `usb_bolt` + `waveshare_zero` 常驻 `ble_logi_kbd` + `waveshare_zero_2` 常驻非罗技普通 `usb_mouse` `0x303A:0x4004`，屏幕保持严格可选）。检测到 2 台及以上在位设备时，`scripts/qa/check-hil-bench.sh` 自动追加运行 `hardware/hid-bench/tests/test_multi_device_macos.py`，覆盖跨传输并发 HID++ 按键隔离、噪声邻居故障隔离（`drop_acks`/`b5_fail`/`0x41` 风暴）、USB 热拔出期间对端零丢包、三形态混跑零串扰（非罗技鼠标不接入 Logi HID++）及多板独立 LED/屏幕进度态；`MosTests/LogiCenterDeviceIntegrationTests/test08_multiDeviceConcurrentPolicyRecordingAndStopRestore` 同步在真机多设备下验证跨传输原生/divert 策略隔离、非罗技 VID 过滤、并发录制与 `stop()` 硬件归零。
- **复合 BLE 形态、固定静态 MAC 与 `DeviceUsagePairs` 校验**：固件提供 `ble_logi`（`0x046D:0xBEE3`）与 `ble_logi_kbd`（`0x046D:0xBEE4`，顶层集合 `[Keyboard 0x01/0x06, Mouse 0x01/0x02, Vendor 0xFF43/0x0202]`）以覆盖 M720 / MX Master 3 等 Keyboard 主用途 BLE 鼠标，并按 `(芯片 MAC, profile, salt)` 派生固定独立的 BLE 静态随机地址以隔离 macOS GATT 缓存与 NVS 持久配对键（首次在 macOS 蓝牙完成一次 Just Works 配对后，后续重启与重刷自动静默加密回连，零日常人工操作）；`test_closed_loop_ble_hidpp_with_live_progress` 与 `macos_hid_observer.swift` 自动校验真实 `kIOHIDTransportKey == "Bluetooth Low Energy"`、`deviceUsagePairs`、`hasMouseCollection` 及 BLE `devIdx=0xFF` HID++ 2.0 握手与 divert 零泄漏（注意：访问 BLE 鼠标/键盘复合接口需要调用终端或 `Mos Debug.app` 具备 Input Monitoring 权限，USB `0xFF43` 则不需要）。
- **刷机边界（禁止擅自刷机，限定授权直刷）**：`scripts/qa/check-hil-bench.sh --auto` 仅对板卡当前已运行的固件执行探测与闭环测试，不触发任何刷机。常规测试与开发过程中禁止擅自刷机或擦除 NVS；仅当用户明确要求刷机，或用户主动要求修改特定已接入 Mos 测试套件设备的固件行为且实测 `?app` 确认该设备当前已运行 `mos-hid-bench` 固件时，才可直接对该目标设备执行刷机并回读验收。若设备原本不是 `mos-hid-bench` 套件固件（白板或其他项目开发板），或属于未主动要求改固件的顺带改动/其他板卡，必须先征得用户同意，未获授权前仅允许运行 `bench-flash.py --build-only` 与 `esp-harness verify`。
- **隔离构建与防误刷**：`hardware/hid-bench/scripts/bench-flash.py --target screen|zero|headless|all` 使用独立构建目录（`build-screen` / `build-zero` / `build-headless`）防止 GPIO21 冲突（1.85C 为 ST77916 CS，S3-Zero 为 WS2812 LED，`headless` 适用任意裸板 S3）；已登记设备离线时严格拒绝回退单板探测，避免误刷同机接入的其他开发用 ESP32。
- **BLE 改动专项验收清单**：修改 `LogiSessionManager.shouldAttachSession` / `hasMouseCollection`、`LogiDeviceSession.isHIDPPCandidate` 或 BLE HID++ / divert / native-first 路径时，须执行：1）`MosTests/LogiTeardownTests` + `scripts/qa/check-hotkey-pipeline.sh --auto`；2）`scripts/qa/check-hil-bench.sh --auto`（在位 `ble_logi_kbd` 板卡已配对时自动完成真机 BLE 闭环，未配对或无硬件时据实报告状态）；3）具备 Input Monitoring 权限时执行 `scripts/qa/test-logi-device.sh --only LogiCenterDeviceIntegrationTests/test03_bleStandardButtonNativeFirstPolicyProtection`（实机蓝牙鼠标或已配对 BLE HIL 板）。
- **可选高侵入项**：多 PID 切换（`MOS_HIL_ALLOW_REENUM=1`，建议 macOS 允许配件连接设为“始终”）与桌面光标/滚轮注入（`MOS_HIL_ALLOW_DESKTOP=1`）默认关闭，仅在维护者显式开启时运行。

## 回归测试规则

bugfix 优先补回归测试。合适的测试应验证用户可见行为或稳定边界，而不是只锁住实现细节。

如果无法自动化测试，最终说明必须包含：

- 为什么不能自动化。
- 做过哪些手动或静态验证。
- 哪些风险仍需要用户确认。
