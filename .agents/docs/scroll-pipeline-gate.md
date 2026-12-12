# Scroll Pipeline Regression Gate

本文件定义 Mos 滚动插值流水线的回归验收标准, 触发规则, 零泄露隔离规范与防绕过约束. 凡修改 `Mos/ScrollCore/` 相关热路径代码时必须遵守.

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
- 必跑 Tier 1 + Tier 2 (`tier2`, 收尾提交前跑 1 次): 改动命中 `Mos/ScrollCore/{Interpolator,ScrollFilter,ScrollPoster,ScrollPhase,ScrollDispatchContext,ScrollEvent,ScrollUtils}.swift`, `Mos/ScrollCore/FrameClock/*`, `Mos/ScrollCore/Adapters/Shared/{PhasedTrackpadOutput,TrackpadGestureCompanions}.swift`, `Mos/ScrollCore/ScrollCore.swift` 回调/平滑段, `Mos/AppDelegate.swift` 显示变更回调, 以及发版前全量核验

```bash
# 按 git diff 自动路由
scripts/qa/check-scroll-pipeline.sh --auto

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

## 三, 生产代码零泄露红线

- 全部测试夹具, 黄金快照 (`scripts/qa/scroll-pipeline/golden-baseline.json`), 仿真引擎与指标脚本必须留在 `MosTests` 或 `scripts/qa/` 下, 禁止编入 `Mos` 主 target
- 生产源码内允许的测试 seam 必须严格包在 `#if DEBUG` 中; `#else` (Release) 分支不得新增存储字段, 条件分支或闭包间接调用
- 高频基准打点必须使用双重条件编译 `#if DEBUG && MOS_SCROLL_BENCHMARK`, 确保在 Release 与日常 Debug 构建中均被完全剔除, 仅在临时隔离目录的基准构建中启用
- 禁止在主工程默认 DerivedData 对 `xcodebuild test` 传入 `CODE_SIGNING_ALLOWED=NO`; 基准构建必须限定在独立临时 `-derivedDataPath` 中运行, 绝不启动带全局 `CGEventTap` 的完整实例
- 每次 Release 归档前必须运行 `scripts/qa/audit-release-no-test-leak.sh` 校验最终二进制不含任何测试或基准符号

## 四, 防绕过约束与人类可视化验收

- 禁止静默刷新黄金基线: 未经维护者审阅旧/新曲线与指标偏差, 禁止 agent 私自设置 `MOS_UPDATE_GOLDEN=1` 覆盖 `golden-baseline.json` 以换取绿灯
- 禁止降配敷衍: 禁止传入 `--rounds < 3`, 禁止以 Debug `-Onone` 耗时替代 `-O` 性能结论, 禁止把 `INCONCLUSIVE` 或无唤醒屏幕跳过的结果宣称为通过
- 并行开发隔离与资源防线: 基准构建通过 `/tmp/mos-scroll-bench.lock` 串行互斥, 报告统一写于 `/tmp/`, 不污染仓库工作区; 报告头必须列明参与本次构建的 `Mos/` dirty 文件. Tier 2 采用 `swiftc -O -whole-module-optimization` 直接编译滚动核心切片 (仅 6–14 个 `ScrollCore` 文件与极薄内存桩, 跳过无关 UI 与重型 SPM 依赖, `nice -n 10` 单版 2–4 秒编完, 产物约 1–2 MB, 零 `DerivedData` 膨胀, 且不影响 `probe()` 正常 QoS 采样)
- 面向人类的验收交付: 凡触发 Tier 2 门禁的任务, 最终汇报必须附上 10 秒核心指标摘要, 任何超标维度的根因节点与修复说明, 以及交互式可视化报告路径 (`regression-report.html`, 支持并排慢动作手感回放, 多轨联动波形与流水线节点高亮)
