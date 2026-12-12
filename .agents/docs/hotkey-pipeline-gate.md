# Hotkey & Per-App Policy Pipeline Regression Gate

> English Quick Reference (for open-source contributors & external AI agents)
>
> Any change touching `Mos/ButtonCore/`, `Mos/InputEvent/`, `Mos/Integration/`, `Mos/Shortcut/`, `Mos/Options/ApplicationPolicyContext.swift`, `Mos/Logi/` divert/usage/session paths, `Mos/Keys/KeyRecorder.swift`, or scroll-hotkey dispatch in `Mos/ScrollCore/ScrollCore.swift` MUST pass the hotkey-pipeline regression gate before opening a PR:
> 1. Run `scripts/qa/lint-hotkey-boundary.sh` and `scripts/qa/lint-logi-boundary.sh` (offline static architecture, hot-path, zero-leak, and anti-dynamic-divert guards).
> 2. Run `scripts/qa/check-hotkey-pipeline.sh --auto` (external contributors without Apple Developer credentials automatically fall back to `--contributor`, running Tier 1 in an isolated unsigned `/tmp` DerivedData path without touching Xcode's default DerivedData).
> 3. Zero Release leak: any test seam in `Mos/` MUST stay strictly behind `#if DEBUG`; Release builds are mechanically audited by `scripts/qa/audit-release-no-test-leak.sh`.
> 4. Never tamper with the referee: do NOT weaken or delete scenarios in `scripts/qa/hotkey-pipeline/scenario-matrix.json` or `MosTests/HotkeyPipelineRegressionTests.swift` without maintainer review.
> 5. macOS 10.13 minimum deployment target: guard any newer API with `#available(...)` + fallback and use `NSLocalizedString(_:comment:)`.

本文件定义 Mos 热键触发与分应用策略全链路的回归验收标准, 触发规则, 零泄露隔离规范与防绕过约束. 凡修改按键策略解析, 事件分发, 滚动热键仲裁, 录制接管或 Logi HID++ 多槽位链路代码时必须遵守.

## 一, 验收维度 (7 个核心维度)

| 维度 | Tier 1 (无头全链路确定性 `MosTests`, < 2 s) | Tier 2 (`-O` 真实 6 文件生产切片门禁, < 10 s) | 防护目标 |
| --- | --- | --- | --- |
| 1. 全局与分应用独立策略矩阵 | 穷举 `ScrollAppPolicyMode(3) x ButtonAppPolicyMode(3)` 全部 9 组合与草案保留, allowlist 滚动/按键域解耦, `ApplicationMatcher` 优先级 (`bundlePath > executablePath > unique bundleID`, 歧义回退全局, 显式 `inherit` 不穿透), `ActivePolicyTable.byDevice` 预留槽位与 `wirelessPID` 设备过滤 | 200 应用 `ApplicationIndex` O(1) 命中与未命中延迟 + 0 堆分配校验 | 防止滚动与按键开关串扰, 草案误清空, 身份误匹配或 O(N) 退化 |
| 2. 全输入源与全动作类型链路 | 经真实 `ButtonCore.buttonEventCallBack`, `ScrollCore.hotkeyEventCallBack` 与 `LogiDeviceSession -> LogiIntegrationBridge` 覆盖 CG 鼠/键/修饰键 (含左右修饰与按键连发锁) 及 HID++ 接收器全动作 (`systemShortcut`, `customKey`, `mouseButton`, `customMouseButton`, `mosScroll`, `openTarget`, `logiAction`, `ScrollRole` 3 角色全覆盖, 未知动作透传) | 无 | 防止某类触发源或动作类型在重构中静默失效或跨应用连发误切换 |
| 3. 统一获胜绑定仲裁与冲突消解 | 验证单次获胜优先级 (修饰键数 > 设备精确度 > 声明顺序), 同键位按钮绑定优先于滚动热键, 接收器静态 divert 下的原生侧键 alias 回退与禁用应用软重放, 滚动热键消费压制软重放, BLE/非 Mos 持有的 divert 不伪造原生点击 | 真实 `CompiledButtonPolicy.winningBinding` 竞争候选命中逻辑与 `-O` 预算校验 | 防止双重触发, 误拦截禁用应用原生侧键或回退到 `logi*` 预过滤 |
| 4. 跨应用按住配对与多设备多槽位并发 | 验证虚拟修饰键, 有状态按键, 触发点击, `mosScroll` 与软重放原生侧键在按下后切到禁用应用仍干净配对释放; 双接收器槽位并发持有相同/不同虚拟修饰键与滚动热键时不提前释放 | 无 | 防止粘键, 提前松开修饰键或单槽位抬起误杀另一鼠标状态 |
| 5. 显式取消, 录制接管与多槽位恢复 | 穷举 `InputReleaseReason.allCases` 全部 7 枚举值 (仅 `physicalUp` 允许 `mosScroll` 轻点重放, 6 种 `cancel*` 零误触); 录制接管取消既有按住与滚动热键且延后中途 `applyUsage`, `singleKey` 拒绝主键; `tapDisabledByTimeout` 清理挂起会话, 多槽位 `teardown`, 失败 OFF 保态重试与 FIFO ACK 队列 | 无 | 防止取消变误触, 录制漏放按键, 切配置或断连后硬件卡在 divert 态 |
| 6. 空绑定 Tap 启停, 合成防回环与静态硬件用量 | 全局与分应用均空时暂停 `.defaultTap`, 新增分应用绑定自动恢复; 全合成输出携带 `MosEventMarker.syntheticCustom` 绕过双 tap; `LogiUsageBootstrap` 静态聚合分应用按键且禁止切应用动态 divert | 无 | 防止空载常驻事件钩子, 合成事件死循环或切应用触发 HID++ 抖动 |
| 7. 热路径 `-O` 延迟与零堆分配预算 | 静态扫描禁止热路径 `NSWorkspace.shared.frontmostApplication`, `UserDefaults.standard`, `CGWindowListCopyWindowInfo`, `DispatchQueue.main.sync` 与阻塞 sleep | `swiftc -O -whole-module-optimization` 编译真实 6 文件生产切片 (`CompiledButtonPolicy`, `ApplicationPolicyContext`, `InputEvent`, `KeyCode`, `RecordedEvent`, `EnhanceArray`), `CLOCK_THREAD_CPUTIME_ID` + 线程隔离 `malloc_logger` 校验 10 万次调用延迟达标且严格 `0.00 allocs/op`, 输出 `summary.json` 与交互式 `hotkey-regression-report.html` | 防止热路径回退到 IPC/线性扫描或引入隐式堆分配 |

## 二, 触发判定与执行节奏

统一使用 `scripts/qa/check-hotkey-pipeline.sh --auto` (默认对比 `HEAD`, 已提交分支可传 `--base origin/master`):

- 跳过 (`skip`): 仅改动纯滚动插值 (`Mos/ScrollCore/{Interpolator,ScrollFilter,ScrollPoster,FrameClock/*}`), 纯界面布局 (`Mos/Windows/*` 除 `Application.swift` 与 `RecordedEvent.swift`), 本地化 (`*.xcstrings`) 或官网文案 (`website/*`)
- 仅跑 Tier 1 (`tier1`): 仅改动配置持久化/迁移 (`Mos/Options/*` 除 `ApplicationPolicyContext.swift`), `Application.swift`, `RecordedEvent.swift`, `KeyRecorder.swift`, `Mos/CLI/*`, `ScrollCore.swift` 非热键段或相关测试文件
- 必跑 Tier 1 + Tier 2 (`tier2`, 收尾提交前跑 1 次): 改动命中 `Mos/ButtonCore/*`, `Mos/InputEvent/*`, `Mos/Integration/*`, `Mos/Shortcut/*`, `Mos/Options/ApplicationPolicyContext.swift`, `Mos/Logi/Core/LogiDeviceSession.swift`, `Mos/Logi/Core/LogiSessionManager.swift`, `Mos/Logi/Bridge/*`, `Mos/Logi/Usage/*`, `Mos/Logi/Divert/*`, `Mos/ScrollCore/ScrollCore.swift` 热键段或门禁脚本

```bash
# 按 git diff 自动路由 (无本地开发账号时自动切换 --contributor 隔离无签名模式)
scripts/qa/check-hotkey-pipeline.sh --auto

# 无头 CI 模式 (静态边界 + 隔离 Tier 1 + Tier 2 真实切片 -O 微基准与零堆分配)
scripts/qa/check-hotkey-pipeline.sh --ci --base origin/master

# 静态热键边界, 零泄露, 反动态 divert 与受保护门禁文件检查
scripts/qa/lint-hotkey-boundary.sh --check-gate-diff origin/master
scripts/qa/lint-logi-boundary.sh

# 编码迭代中快速仅跑 Tier 1 全链路矩阵与单测
scripts/qa/check-hotkey-pipeline.sh --tier1-only

# 提交前强制跑 Tier 1 + Tier 2 并输出可视化覆盖报告到 /tmp
scripts/qa/check-hotkey-pipeline.sh --force-tier2 --base HEAD

# Release 构建零泄露机械审计 (同步校验滚动与热键全部测试 seam)
scripts/qa/audit-release-no-test-leak.sh /path/to/Release/Mos.app
```

## 三, 生产代码零泄露红线

- 全部场景矩阵 (`scripts/qa/hotkey-pipeline/scenario-matrix.json`), 基准脚本与支持桩 (`scripts/qa/hotkey-pipeline/HotkeyBenchmarkSupport.swift`) 及全链路回归测试 (`MosTests/HotkeyPipelineRegressionTests.swift`) 仅存在于 `MosTests/` 或 `scripts/qa/`, 禁止编入 `Mos` 主 target
- 生产源码内的测试 seam (`setSnapshotForTests`, `testingKeyboardEventObserver`, `testingMouseEventObserver`, `testingReportSink`, `configureSlotForTests`, `injectDivertedButtonEventForTests` 等) 必须严格包在 `#if DEBUG` 中, `#else` (Release) 分支不得保留存储字段或分支逻辑
- 禁止在默认 DerivedData 对 `xcodebuild test` 传入 `CODE_SIGNING_ALLOWED=NO`; 贡献者与 CI 隔离测试仅允许在独立 `/tmp` `-derivedDataPath` 中运行, 绝不启动带全局 `CGEventTap` 的常驻 GUI 实例
- 每次 Release 归档前必须通过 `scripts/qa/audit-release-no-test-leak.sh` 审计最终二进制不含任何热键/策略/Logi 测试符号

## 四, 防绕过约束与真机验收边界

- 契约自校验: `MosTests/HotkeyPipelineRegressionTests.swift` 启动时读取 `scripts/qa/hotkey-pipeline/scenario-matrix.json`, 强断言 21 个规范场景 ID 与测试执行集合严格 1:1 对齐, 同时强断言 `ScrollAppPolicyMode.allCases x ButtonAppPolicyMode.allCases` (9/9), `ScrollRole.allCases` (3/3) 与 `InputReleaseReason.allCases` (7/7) 穷举覆盖; 新增模式或释放原因后若未补齐矩阵测试将直接失败
- 受保护裁判文件: `scenario-matrix.json`, `hotkey-benchmark.py`, `HotkeyBenchmarkSupport.swift`, `check-hotkey-pipeline.sh`, `lint-hotkey-boundary.sh`, `audit-release-no-test-leak.sh`, `HotkeyPipelineRegressionTests.swift`, `.agents/docs/hotkey-pipeline-gate.md` 与 `.github/workflows/ci.yml` 由 `CODEOWNERS` 与 `--check-gate-diff` 保护, 禁止未经维护者审阅放宽预算或删减场景
- 实机边界声明: 无头门禁覆盖端到端软件管线与多槽位 HID++ 协议状态机; 物理鼠标 USB/Bolt/Unifying 固件响应与真实桌面跨应用焦点切换仍需在连接实体设备并经用户确认后执行 `LOGI_REAL_DEVICE=1 xcodebuild -scheme Debug -testPlan DebugWithDevice -destination 'platform=macOS' test` 或 `scripts/qa/mouse-input-qa.py`
