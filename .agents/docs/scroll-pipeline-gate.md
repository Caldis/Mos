# Scroll Pipeline Regression Gate

> **English Quick Reference (for open-source contributors & external AI agents)**
>
> Any change touching `Mos/ScrollCore/` (interpolation, smoothing, frame clocks, dispatch context, scroll event handling) or `Mos/AppDelegate.swift` display-change callbacks MUST pass the scroll-pipeline regression gate before opening a PR:
> 1. Run `scripts/qa/lint-scroll-boundary.sh` (static architecture/safety boundary guard).
> 2. Run `scripts/qa/check-scroll-pipeline.sh --auto` (external contributors without Apple Developer credentials can add `--contributor` to run in an isolated unsigned `/tmp` DerivedData path without touching Xcode's default DerivedData).
> 3. **Zero Release leak**: any test/benchmark seam in `Mos/` MUST stay strictly behind `#if DEBUG` or `#if DEBUG && MOS_SCROLL_BENCHMARK`; Release builds are mechanically audited by `scripts/qa/audit-release-no-test-leak.sh`.
> 4. **Never tamper with the referee**: do NOT edit `scripts/qa/scroll-pipeline/golden-baseline.json` or loosen thresholds in `MosTests/ScrollPipelineRegressionTests.swift` without maintainer review and visual before/after curve comparison.
> 5. **macOS 10.13 minimum deployment target**: guard any newer API with `#available(...)` + fallback.

本文件定义 Mos 滚动插值流水线的回归验收标准, 触发规则, 零泄露隔离规范与防绕过约束. 凡修改 `Mos/ScrollCore/` 相关热路径代码时必须遵守.

## 指标通俗速查表

| 看板展示名 | 原始指标名 | 通俗含义 | 异常变化意味着什么 |
| --- | --- | --- | --- |
| 总滚动距离 | `totalIntY` (pt) | 拨动相同格数滚轮, 页面最终滚过的总像素距离 | 偏离代表吃步数、距离变短或漂移 |
| 90% 滚动完成耗时 | `T90` (ms) | 从第一格滚轮起, 页面完成 90% 总滚动距离的时间 | 变短=变急促发冲; 变长=变慢拖沓 |
| 完全停稳耗时 | `Settling Time` (ms) | 手停止拨动后, 页面彻底静止所需的时间 | 变长=刹不住车; 变短=提前生硬急停 |
| 曲线顺滑度 | 空间 `Normalized Jerk` | 速度变化是否平顺 (加速度的变化率) | 偏高=顿挫台阶感; 偏低=过度抹平发黏 |
| 慢帧抖动 | `gap P95` (ms) | 最慢 5% 帧之间的时间间隔 | 飙高代表肉眼可见的微卡顿或掉帧 |
| 持续滚动 CPU 占用 | `cpu_pct_one_core` (%) | 连续 80Hz 滚轮时 Mos 占用的单个 CPU 核心百分比 | 上涨代表持续耗电与发热增加 |
| 单帧 CPU 耗时 | `µs/output` (µs/帧) | 每输出 1 帧平滑滚动平均消耗的 CPU 微秒数 (1 ms = 1000 µs) | 剥离 60/120Hz 刷新率差异, 直接看单帧效率 |
| 纯算法算力 | `-O` 微基准 (`ns/tick`) | 开启 `-O` 编译优化空跑 5 万次核心插值/滤波数学运算的单次纳秒数 | 剥离系统噪声, 专抓纯数学逻辑退化 |
| 单帧内存分配 | `allocs/output` (次/帧) | 每输出 1 帧触发的系统堆内存申请次数 | 升高会触发更多 ARC/malloc 抖动与 CPU 开销 |
| 投递队列排队延迟 | `queueDelay P95` (µs) | 帧算出后在后台 `postQueue` 排队等待送出的高分位微秒数 | 升高会拖慢高刷屏幕下的实时跟手度 |

## 一, 验收维度 (7 个核心维度)

| 维度 | Tier 1 (无头确定性 `MosTests`, < 2s) | Tier 2 (`-O` 独立构建真机门禁, ~1 min) | 防护目标 |
| --- | --- | --- | --- |
| 1. 滚动手感与轨迹 | 9 组剧本对照 `scripts/qa/scroll-pipeline/golden-baseline.json`: 位移守恒 (< 1%), 首帧延迟, 峰值速度与达峰时间, T90, Settling Time, 浮点/整数双层 Normalized Jerk (双向容忍带防过度平滑), 零位移帧占比, 逐帧包络误差带 | 实机 `CVDisplayLink` 采集 4-5 组剧本, 对比总位移, T90, 停稳时间, Jerk 与 `gap P95`, 生成并排慢动作手感回放与叠图 | 防止吃步数, 响应发黏, 拖尾刹不住, 微顿挫 |
| 2. CPU 占用 | 不在 `-Onone` 下断言 CPU 耗时 | 80Hz 持续滚动配对轮转采样 (`cpu_pct_one_core` 与 `cpu_us_per_output`, 结合离散度区分 `FAIL` 与 `INCONCLUSIVE`) + `CLOCK_THREAD_CPUTIME_ID` 5 万次 `-O` 纯核心微基准 (`ns/tick`) | 防止持续滚动功耗升高与纯数学热路径退化 |
| 3. 内存与堆分配 | 线程隔离 `malloc_logger` 断言纯插值核心 (`Interpolator`, `FrameTiming`, `ScrollFilter`, `ScrollPointAccumulator`) 严格 `0` 堆分配 | 持续 80Hz 滚动窗口统计 `allocs/output` 与 `peak_rss_kb`, 禁止单帧分配上涨 | 防止 ARC 抖动, 隐式闭包捕获或临时对象分配 |
| 4. 首帧启动延迟 | 虚拟时钟校验首帧位移时刻 | 冷启动与热重启首帧延迟 (`submitUs`, `firstTickMs`, `firstMovementMs`) 及选屏换绑耗时 | 防止滚动起步迟滞或跨屏换绑卡顿 |
| 5. 静默期零唤醒 | 停滚后推进虚拟时钟 2s 与 120 次多余 tick, 断言 `0` 回调与 `0` 输出 | 自然停滚后静默观察窗口断言 `idleOutputs == 0` 且时钟停止 | 防止停帧条件破坏导致后台时钟空转耗电 |
| 6. 投递完整性与闭合性 | 零丢帧 (`drops == 0`), 停滚/切 PID/TTL 过期后旧帧 `0` 泄露, `ScrollPhase` 与 `TrackpadGestureCompanions` 开闭界严格配对 | 显式 `staleFramesLeaked == 0` 代次隔离探针, `drops == 0`, 相位与伴随手势闭合 | 防止切窗串滚 (#868), 丢帧与悬挂手势 |
| 7. 并发安全与零泄露 | 多线程高频 `update`/`brake`/`stop`/`onTick` 并发压测零死锁零崩溃 | 检测是否在回调线程直接调用 `stop()` (`stopOnCallbackThread == false`); Release 产物通过 `scripts/qa/audit-release-no-test-leak.sh` 审计零测试符号 | 防止死锁竞态与检测代码泄露到生产构建 |

## 二, 触发判定与执行节奏

统一使用 `scripts/qa/check-scroll-pipeline.sh --auto` (默认对比 `HEAD`, 已提交分支可传 `--base origin/master`):

- 跳过 (`skip`): 仅改动 UI (`Mos/Windows/*`, `Mos/Components/*`), 本地化 (`*.xcstrings`), 官网/文档 (`website/*`, `docs/*`, `.agents/*`), CLI (`Mos/CLI/*`), 或按键/Logi 模块 (未触碰 `ScrollActionPort` 与滚动桥接)
- 仅跑 Tier 1 (`tier1`): 仅修改滚动配置默认值 (`Options.swift`, `OptionsSchema.swift`, `Constants.swift`), `ScrollCore.swift` 非热路径热键/例外逻辑, 适配器窗口匹配规则, 或核心改动编码迭代期的中间修改
- 必跑 Tier 1 + Tier 2 (`tier2`, 收尾提交前跑 1 次): 改动命中 `Mos/ScrollCore/{Interpolator,ScrollFilter,ScrollPoster,ScrollPhase,ScrollDispatchContext,ScrollEvent,ScrollUtils}.swift`, `Mos/ScrollCore/FrameClock/*`, `Mos/ScrollCore/Scenes/*`, `Mos/ScrollCore/ApplicationSwitcherMonitor.swift`, `Mos/ScrollCore/Adapters/ScrollAdapterCenter.swift`, `Mos/ScrollCore/Adapters/Shared/{PhasedTrackpadOutput,TrackpadGestureCompanions}.swift`, `Mos/ScrollCore/ScrollCore.swift` 回调/平滑段, `Mos/AppDelegate.swift` 显示变更回调, 以及发版前全量核验

```bash
# 按 git diff 自动路由 (普通开源贡献者无开发者账号时自动走隔离无签名模式, 也可显式加 --contributor)
scripts/qa/check-scroll-pipeline.sh --auto

# 无头 CI 模式 (无需物理显示器, 跑边界检查 + 隔离无签名 Tier 1 + -O 微基准/零分配/代次隔离/队列延迟)
scripts/qa/check-scroll-pipeline.sh --ci --base origin/master

# 静态滚动热路径架构, 安全边界与 PR 发布卫生检查
scripts/qa/lint-scroll-boundary.sh
scripts/qa/lint-pr-hygiene.sh --base origin/master

# 编码迭代中快速仅跑 Tier 1
scripts/qa/check-scroll-pipeline.sh --tier1-only

# 提交前强制跑 Tier 1 + Tier 2 (默认对照 HEAD, 输出可视化报告到 /tmp)
scripts/qa/check-scroll-pipeline.sh --force-tier2 --base HEAD

# 跨历史版本对比 (例如 4.0.0 至当前工作区)
python3 scripts/qa/scroll-pipeline-benchmark.py history \
  --revisions 4.0.0 4.0.1 4.0.2 4.2.0 4.2.1 4.3.0-beta-20260820.1 4.4.0 4.4.1 WORKTREE \
  --rounds 3 --out /tmp/mos-scroll-history

# Release 构建零泄露机械审计
scripts/qa/audit-release-no-test-leak.sh /path/to/Release/Mos.app
```

[临时场景](scroll-scenes.md) 的 Tier 1 包含应用切换器与区域路由单测, 以及手动长截图的离线轨迹. Tier 2 单独输出场景决策读取耗时, 该项独立于插值门禁和端到端输入延迟

## 三, 生产代码零泄露红线

- 全部测试夹具, 黄金快照 (`scripts/qa/scroll-pipeline/golden-baseline.json`), 仿真引擎与指标脚本必须留在 `MosTests` 或 `scripts/qa/` 下, 禁止编入 `Mos` 主 target
- 生产源码内允许的测试 seam 必须严格包在 `#if DEBUG` 中; `#else` (Release) 分支不得新增存储字段, 条件分支或闭包间接调用
- 高频基准打点必须使用双重条件编译 `#if DEBUG && MOS_SCROLL_BENCHMARK`, 确保在 Release 与日常 Debug 构建中均被完全剔除, 仅在临时隔离目录的基准构建中启用
- 禁止在主工程默认 DerivedData 对 `xcodebuild test` 传入 `CODE_SIGNING_ALLOWED=NO`; 基准构建必须限定在独立临时 `-derivedDataPath` 中运行, 绝不启动带全局 `CGEventTap` 的完整实例
- 每次 Release 归档前必须运行 `scripts/qa/audit-release-no-test-leak.sh` 校验最终二进制不含任何测试或基准符号

## 四, 防绕过约束与人类可视化验收

- 禁止静默刷新黄金基线: 未经维护者审阅旧/新曲线与指标偏差, 禁止 agent 私自设置 `MOS_UPDATE_GOLDEN=1` 覆盖 `golden-baseline.json` 以换取绿灯
- 禁止降配敷衍: 禁止传入 `--rounds < 3`, 禁止以 Debug `-Onone` 耗时替代 `-O` 性能结论, 禁止把 `INCONCLUSIVE` 或无唤醒屏幕跳过的结果宣称为通过
- 并行开发隔离与资源防线: 基准构建通过 `/tmp/mos-scroll-bench.lock` 串行互斥, 报告统一写于 `/tmp/`, 不污染仓库工作区; 报告头必须列明参与本次构建的 `Mos/` dirty 文件. Tier 2 采用 `swiftc -O -whole-module-optimization` 直接编译滚动核心切片 (仅 7–16 个 `ScrollCore`/上游切片文件与极薄内存桩, 跳过无关 UI 与重型 SPM 依赖, `nice -n 10` 单版 4–5 秒编完, 产物约 1–2 MB, 零 `DerivedData` 膨胀, 且不影响 `probe()` 正常 QoS 采样; 切片编译失败统一返回 `RC=4` 区分于测试退化)
- 面向人类的验收交付: 凡触发 Tier 2 门禁的任务, 最终汇报必须附上 10 秒核心指标摘要, 任何超标维度的根因节点与修复说明, 以及交互式可视化报告路径 (`regression-report.html`, 支持并排慢动作手感回放, 多轨联动波形与流水线节点高亮)
