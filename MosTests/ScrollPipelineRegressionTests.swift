//
//  ScrollPipelineRegressionTests.swift
//  MosTests
//
//  Tier 1 滚动插值流水线确定性回归守门:
//  1. 黄金轨迹包络与防指标博弈 (位移守恒, 首帧/达峰, T90/Settling Time, 浮点/整数双层 Jerk 与零帧比例)
//  2. ScrollPhase 状态机与 TrackpadGestureCompanions 伴随手势闭合性
//  3. 跨刷新率 (60/120/144Hz + 掉帧抖动 dt) 归一化一致性
//  4. 静默期零唤醒审计 (停滚后 2s 零回调/零输出)
//  5. 投递完整性与代次隔离 (零丢帧 + 停滚/切进程后旧帧零泄露)
//  6. 纯插值核心零堆分配断言 + 完整发帧路径堆分配预算
//  7. 并发输入与帧时钟锁竞争压测
//

import CoreGraphics
import Darwin
import XCTest
@testable import Mos_Debug

final class ScrollPipelineRegressionTests: XCTestCase {

    // MARK: - 虚拟时钟与确定性夹具

    private final class VirtualFrameClock: ScrollFrameClock {
        let kind: ScrollFrameClockKind
        var onTick: ((FrameTick) -> Void)?
        let isAvailable = true
        private(set) var isRunning = false
        private(set) var startCount = 0
        private(set) var stopCount = 0

        init(_ kind: ScrollFrameClockKind = .displayLink) {
            self.kind = kind
        }

        func prepare() {}
        func start() -> Bool {
            isRunning = true
            startCount += 1
            return true
        }
        func stop() {
            if isRunning { stopCount += 1 }
            isRunning = false
        }
        func rebuild() -> Bool { !isRunning || start() }
        func startMonitoring() {}
        func stopMonitoring() {}

        func fire(timestamp: CFTimeInterval, interval: CFTimeInterval) {
            guard isRunning else { return }
            onTick?(FrameTick(timestamp: timestamp, interval: interval))
        }
    }

    private struct RecordedOutput {
        let timeMs: Double
        let y: Double
        let x: Double
        let scrollPhase: Double
        let momentumPhase: Double
        let isCompanion: Bool
        let companionSubtype: Int64
        let companionPhase: Int64
        let targetPID: pid_t
    }

    private struct RecordedFloatFrame {
        let timeMs: Double
        let y: Double
        let x: Double
        let frameDeadZone: Double
    }

    private struct ScenarioAction {
        let timeSec: Double
        enum Kind {
            case wheel(y: Double, x: Double)
            case stop(Phase)
            case brake
            case shift(Bool)
        }
        let kind: Kind
    }

    private struct ScenarioSpec {
        let id: String
        let normalized: Bool
        let simTrackpad: Bool
        let intervals: [Double] // 循环使用的帧间隔序列 (秒)
        let actions: [ScenarioAction]
        let maxSimSeconds: Double
        let expectNaturalStop: Bool
    }

    struct ScenarioMetrics: Codable {
        let id: String
        let totalDisplacementFloatY: Double
        let totalDisplacementIntY: Double
        let totalDisplacementIntX: Double
        let firstMovementMs: Double
        let peakVelocityPtsPerSec: Double
        let timeToPeakMs: Double
        let t90Ms: Double
        let settlingTimeMs: Double
        let normalizedRmsJerkFloat: Double
        let normalizedRmsJerkInt: Double
        let zeroDeltaRatioFloat: Double
        let zeroDeltaRatioInt: Double
        let movementFrameCount: Int
        let companionEventCount: Int
        let phaseClosed: Bool
        let companionsClosed: Bool
        let naturalStop: Bool
        let drops: UInt64
        let idleCallbacksAfterStop: Int
        let cumulativeEnvelope: [[Double]] // [[timeMs, cumulativeIntY]]
    }

    struct GoldenBaselineFile: Codable {
        let schemaVersion: Int
        let defaults: DefaultParams
        let scenarios: [String: ScenarioMetrics]

        struct DefaultParams: Codable {
            let step: Double
            let speed: Double
            let duration: Double
            let deadZone: Double
        }
    }

    private struct GateDiagnostic: Encodable {
        let scenario: String
        let metric: String
        let baseline: Double
        let actual: Double
        let delta: Double
        let tolerance: String
        let pipelineNode: String
        let hint: String
    }

    private static let targetPID: pid_t = 42424

    // MARK: - 固定 9 组覆盖全边界的确定性剧本

    private static func canonicalScenarios() -> [ScenarioSpec] {
        let dt60 = [1.0 / 60.0]
        let dt120 = [1.0 / 120.0]
        let dt144 = [1.0 / 144.0]
        // 120Hz 混入掉帧与恢复抖动序列 (平均仍接近 120Hz 节奏, 覆盖变 dt 归一化)
        let dtJitter120 = [1.0 / 120.0, 1.0 / 120.0, 3.0 / 120.0, 1.0 / 120.0, 2.0 / 120.0, 1.0 / 120.0]

        let burst6Actions = (0..<6).map { idx in
            ScenarioAction(timeSec: Double(idx) * 0.028, kind: .wheel(y: 1.0, x: 0.0))
        }

        return [
            ScenarioSpec(
                id: "single_notch_60hz_legacy",
                normalized: false,
                simTrackpad: false,
                intervals: dt60,
                actions: [ScenarioAction(timeSec: 0.0, kind: .wheel(y: 1.0, x: 0.0))],
                maxSimSeconds: 3.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "burst_6_60hz_legacy",
                normalized: false,
                simTrackpad: false,
                intervals: dt60,
                actions: burst6Actions,
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "burst_6_120hz_normalized",
                normalized: true,
                simTrackpad: false,
                intervals: dt120,
                actions: burst6Actions,
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "burst_6_144hz_normalized",
                normalized: true,
                simTrackpad: false,
                intervals: dt144,
                actions: burst6Actions,
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "jitter_dt_120hz_normalized",
                normalized: true,
                simTrackpad: false,
                intervals: dtJitter120,
                actions: burst6Actions,
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "reverse_flick_60hz_legacy",
                normalized: false,
                simTrackpad: false,
                intervals: dt60,
                actions: [
                    ScenarioAction(timeSec: 0.000, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.028, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.056, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.084, kind: .wheel(y: 1.0, x: 0.0)),
                    // 惯性阶段反向急拉
                    ScenarioAction(timeSec: 0.160, kind: .wheel(y: -1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.188, kind: .wheel(y: -1.0, x: 0.0)),
                ],
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "momentum_bridge_sim_trackpad",
                normalized: false,
                simTrackpad: true,
                intervals: dt60,
                actions: [
                    ScenarioAction(timeSec: 0.000, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.028, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.056, kind: .wheel(y: 1.0, x: 0.0)),
                    // 间隔 0.26s 处于 [0.18s, 0.45s] 惯性衔接区间: 触发 TrackingEnd -> Momentum -> 再次中断进入 TrackingBegin
                    ScenarioAction(timeSec: 0.316, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.344, kind: .wheel(y: 1.0, x: 0.0)),
                ],
                maxSimSeconds: 4.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "interrupt_stop_sim_trackpad",
                normalized: false,
                simTrackpad: true,
                intervals: dt60,
                actions: [
                    ScenarioAction(timeSec: 0.000, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.028, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.056, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.084, kind: .wheel(y: 1.0, x: 0.0)),
                    // 模拟左键点按立即打断惯性滚动 (对应 ScrollCore.swift 中的 ScrollPoster.shared.stop())
                    ScenarioAction(timeSec: 0.134, kind: .stop(.MomentumEnd)),
                ],
                maxSimSeconds: 3.0,
                expectNaturalStop: true
            ),
            ScenarioSpec(
                id: "shift_horizontal_60hz",
                normalized: false,
                simTrackpad: false,
                intervals: dt60,
                actions: [
                    ScenarioAction(timeSec: 0.000, kind: .shift(true)),
                    ScenarioAction(timeSec: 0.000, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.028, kind: .wheel(y: 1.0, x: 0.0)),
                    ScenarioAction(timeSec: 0.056, kind: .wheel(y: 1.0, x: 0.0)),
                ],
                maxSimSeconds: 3.0,
                expectNaturalStop: true
            ),
        ]
    }

    // MARK: - 确定性仿真引擎

    @MainActor
    private func runScenario(_ spec: ScenarioSpec) throws -> ScenarioMetrics {
        let savedScroll = Options.shared.scroll
        let savedNormalize = Options.shared.scrollNormalizeTiming
        let savedApplication = Options.shared.application
        let savedScrollCoreApp = ScrollCore.shared.application
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.scroll = savedScroll
                Options.shared.scrollNormalizeTiming = savedNormalize
                Options.shared.application = savedApplication
            }
            ScrollCore.shared.application = savedScrollCoreApp
        }

        ScrollCore.shared.application = nil
        Options.shared.configureFixedDefaultsForTests(normalized: spec.normalized, simTrackpad: spec.simTrackpad)
        let defaults = Options.shared.scroll

        var virtualNow: CFTimeInterval = 1_000.0
        let originTime = virtualNow

        let clock = VirtualFrameClock(.displayLink)
        let context = ScrollDispatchContext()
        let phase = ScrollPhase()
        context.nowProviderForTests = { virtualNow }
        context.synchronousDeliveryForTests = true

        var outputs: [RecordedOutput] = []
        var floatFrames: [RecordedFloatFrame] = []
        var pendingStops: [() -> Void] = []

        context.deliveryInterceptorForTests = { event, pid, isCompanion in
            let timeMs = (virtualNow - originTime) * 1_000.0
            if isCompanion {
                outputs.append(RecordedOutput(
                    timeMs: timeMs,
                    y: 0,
                    x: 0,
                    scrollPhase: 0,
                    momentumPhase: 0,
                    isCompanion: true,
                    companionSubtype: event.getIntegerValueField(TrackpadEventField.gestureSubtype),
                    companionPhase: event.getIntegerValueField(TrackpadEventField.gesturePhase),
                    targetPID: pid
                ))
            } else {
                outputs.append(RecordedOutput(
                    timeMs: timeMs,
                    y: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                    x: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                    scrollPhase: event.getDoubleValueField(.scrollWheelEventScrollPhase),
                    momentumPhase: event.getDoubleValueField(.scrollWheelEventMomentumPhase),
                    isCompanion: false,
                    companionSubtype: 0,
                    companionPhase: 0,
                    targetPID: pid
                ))
            }
        }

        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            displayLayout: {
                ScrollDisplayLayout(screens: [
                    .init(display: .init(id: 1, hz: 1.0 / spec.intervals[0]),
                          bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                ])
            },
            dispatchContext: context,
            scrollPhase: phase
        )
        poster.nowProviderForTests = { virtualNow }
        poster.stopDispatcherForTests = { work in pendingStops.append(work) }
        poster.smoothedFrameObserverForTests = { y, x, deadZone in
            floatFrames.append(RecordedFloatFrame(
                timeMs: (virtualNow - originTime) * 1_000.0,
                y: y,
                x: x,
                frameDeadZone: deadZone
            ))
        }

        let fixtureEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        fixtureEvent.location = CGPoint(x: 720, y: 450)
        fixtureEvent.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Self.targetPID))

        // 按虚拟时间推进事件队列: 严格按时间先后交错执行输入动作与帧时钟 tick
        var actionIndex = 0
        var tickIndex = 0
        var nextTickTime: CFTimeInterval?
        let endTime = originTime + spec.maxSimSeconds

        func flushPendingStops() {
            while !pendingStops.isEmpty {
                let batch = pendingStops
                pendingStops.removeAll()
                for work in batch { work() }
            }
        }

        while virtualNow <= endTime {
            let nextActionTime = actionIndex < spec.actions.count
                ? originTime + spec.actions[actionIndex].timeSec
                : CFTimeInterval.infinity
            let tickTime = clock.isRunning ? (nextTickTime ?? CFTimeInterval.infinity) : CFTimeInterval.infinity
            let stepTime = min(nextActionTime, tickTime)
            if !stepTime.isFinite || stepTime > endTime { break }
            virtualNow = stepTime

            // 先执行到期的全部输入动作
            while actionIndex < spec.actions.count,
                  originTime + spec.actions[actionIndex].timeSec <= virtualNow + 1e-12 {
                let action = spec.actions[actionIndex]
                actionIndex += 1
                switch action.kind {
                case .shift(let enabled):
                    poster.updateShifting(enable: enabled)
                case .stop(let phase):
                    poster.stop(phase)
                case .brake:
                    poster.brake()
                case .wheel(let yUnit, let xUnit):
                    let wasRunning = clock.isRunning
                    poster.update(
                        event: fixtureEvent,
                        duration: defaults.durationTransition,
                        y: yUnit * defaults.step,
                        x: xUnit * defaults.step,
                        speed: defaults.speed,
                        targetPID: Self.targetPID
                    ).tryStart()
                    if !wasRunning && clock.isRunning {
                        let firstDt = spec.intervals[tickIndex % spec.intervals.count]
                        nextTickTime = virtualNow + firstDt
                    }
                }
                flushPendingStops()
            }

            // 执行到期的帧时钟回调
            if clock.isRunning, let scheduled = nextTickTime, scheduled <= virtualNow + 1e-12 {
                let dt = spec.intervals[tickIndex % spec.intervals.count]
                tickIndex += 1
                clock.fire(timestamp: virtualNow, interval: dt)
                flushPendingStops()
                if clock.isRunning {
                    let nextDt = spec.intervals[tickIndex % spec.intervals.count]
                    nextTickTime = virtualNow + nextDt
                } else {
                    nextTickTime = nil
                }
            }

            // 全部动作已完成且时钟自然停止即可退出主仿真循环
            if actionIndex >= spec.actions.count && !clock.isRunning {
                break
            }
        }

        let naturalStop = !clock.isRunning
        if clock.isRunning {
            poster.stop()
            flushPendingStops()
        }

        // 维度 4: 静默期零唤醒审计 (推进 2 秒并尝试送入 120 个多余 tick, 断言零回调零输出)
        let countBeforeIdle = outputs.count
        for step in 1...120 {
            virtualNow += 1.0 / 60.0
            clock.fire(timestamp: virtualNow, interval: 1.0 / 60.0)
            _ = step
        }
        flushPendingStops()
        let idleCallbacksAfterStop = outputs.count - countBeforeIdle

        let diag = context.diagnosticsSnapshot()
        let drops = diag.droppedFramesByGeneration + diag.droppedFramesByTTL + diag.updateSnapshotFailures

        return Self.computeMetrics(
            spec: spec,
            floatFrames: floatFrames,
            outputs: outputs,
            naturalStop: naturalStop,
            drops: drops,
            idleCallbacksAfterStop: idleCallbacksAfterStop
        )
    }

    // MARK: - 数学指标与闭合性计算

    private static func computeMetrics(
        spec: ScenarioSpec,
        floatFrames: [RecordedFloatFrame],
        outputs: [RecordedOutput],
        naturalStop: Bool,
        drops: UInt64,
        idleCallbacksAfterStop: Int
    ) -> ScenarioMetrics {
        let scrollOutputs = outputs.filter { !$0.isCompanion }
        let companionOutputs = outputs.filter { $0.isCompanion }

        // 判断主运动轴 (Shift 剧本主轴在 X, 其余在 Y)
        let isHorizontalPrimary = spec.id.contains("horizontal")
        let emittedFloats = floatFrames.filter { max(abs($0.y), abs($0.x)) > $0.frameDeadZone }
        let totalFloatY = emittedFloats.reduce(0.0) { $0 + $1.y }
        let totalIntY = scrollOutputs.reduce(0.0) { $0 + $1.y }
        let totalIntX = scrollOutputs.reduce(0.0) { $0 + $1.x }

        let movingOutputs = scrollOutputs.filter { $0.y != 0 || $0.x != 0 }
        let firstMovementMs = movingOutputs.first?.timeMs ?? 0.0

        // 累计位移包络与 T90 / Settling Time
        var cumulative = 0.0
        var envelope: [[Double]] = []
        let targetTotalAbs = abs(isHorizontalPrimary ? totalIntX : totalIntY)
        var t90Ms = 0.0
        var reachedT90 = false
        var peakVel = 0.0
        var timeToPeakMs = 0.0

        for idx in 0..<scrollOutputs.count {
            let item = scrollOutputs[idx]
            let delta = isHorizontalPrimary ? item.x : item.y
            cumulative += delta
            if delta != 0 || idx == scrollOutputs.count - 1 {
                envelope.append([round3(item.timeMs), round3(cumulative)])
            }
            if !reachedT90 && targetTotalAbs > 0 && abs(cumulative) >= targetTotalAbs * 0.9 {
                t90Ms = item.timeMs
                reachedT90 = true
            }
            if idx > 0 {
                let dtSec = (item.timeMs - scrollOutputs[idx - 1].timeMs) / 1_000.0
                if dtSec > 1e-6 {
                    let vel = abs(delta) / dtSec
                    if vel > peakVel {
                        peakVel = vel
                        timeToPeakMs = item.timeMs
                    }
                }
            } else if delta != 0 {
                let dtSec = spec.intervals[0]
                let vel = abs(delta) / dtSec
                if vel > peakVel {
                    peakVel = vel
                    timeToPeakMs = item.timeMs
                }
            }
        }
        let settlingTimeMs = movingOutputs.last?.timeMs ?? 0.0

        // 浮点与整数双层归一化急动度 (Normalized RMS Jerk)
        let floatSeries = emittedFloats.map { (tSec: $0.timeMs / 1_000.0, d: isHorizontalPrimary ? $0.x : $0.y) }
        let intSeries = scrollOutputs.map { (tSec: $0.timeMs / 1_000.0, d: isHorizontalPrimary ? $0.x : $0.y) }
        let rmsJerkFloat = normalizedRmsJerk(series: floatSeries, fallbackDt: spec.intervals[0])
        let rmsJerkInt = normalizedRmsJerk(series: intSeries, fallbackDt: spec.intervals[0])

        // 浮点与整数双层零位移帧占比 (仅统计首个移动帧到末个移动帧之间)
        let zeroRatioFloat = activeZeroRatio(frames: floatFrames.map { isHorizontalPrimary ? $0.x : $0.y })
        let zeroRatioInt = activeZeroRatio(frames: scrollOutputs.map { isHorizontalPrimary ? $0.x : $0.y })

        // ScrollPhase 状态机闭合性 (开启 simTrackpad 时检查每次 Tracking/Momentum 均正常闭环)
        let phaseClosed = verifyPhaseClosure(scrollOutputs: scrollOutputs, simTrackpad: spec.simTrackpad)
        // TrackpadGestureCompanions 伴随手势闭合性 (开界 subtype 61 与闭界 subtype 62 必须严格配对)
        let companionsClosed = verifyCompanionClosure(companions: companionOutputs, simTrackpad: spec.simTrackpad)

        return ScenarioMetrics(
            id: spec.id,
            totalDisplacementFloatY: round3(totalFloatY),
            totalDisplacementIntY: round3(totalIntY),
            totalDisplacementIntX: round3(totalIntX),
            firstMovementMs: round3(firstMovementMs),
            peakVelocityPtsPerSec: round3(peakVel),
            timeToPeakMs: round3(timeToPeakMs),
            t90Ms: round3(t90Ms),
            settlingTimeMs: round3(settlingTimeMs),
            normalizedRmsJerkFloat: round3(rmsJerkFloat),
            normalizedRmsJerkInt: round3(rmsJerkInt),
            zeroDeltaRatioFloat: round4(zeroRatioFloat),
            zeroDeltaRatioInt: round4(zeroRatioInt),
            movementFrameCount: movingOutputs.count,
            companionEventCount: companionOutputs.count,
            phaseClosed: phaseClosed,
            companionsClosed: companionsClosed,
            naturalStop: naturalStop,
            drops: drops,
            idleCallbacksAfterStop: idleCallbacksAfterStop,
            cumulativeEnvelope: envelope
        )
    }

    private static func normalizedRmsJerk(series: [(tSec: Double, d: Double)], fallbackDt: Double) -> Double {
        guard series.count >= 4 else { return 0.0 }
        var velocities: [(t: Double, v: Double)] = []
        velocities.reserveCapacity(series.count)
        for idx in 0..<series.count {
            let dt = idx == 0 ? fallbackDt : max(series[idx].tSec - series[idx - 1].tSec, 1e-4)
            velocities.append((series[idx].tSec, series[idx].d / dt))
        }
        var accels: [(t: Double, a: Double)] = []
        accels.reserveCapacity(velocities.count - 1)
        for idx in 1..<velocities.count {
            let dt = max(velocities[idx].t - velocities[idx - 1].t, 1e-4)
            accels.append((velocities[idx].t, (velocities[idx].v - velocities[idx - 1].v) / dt))
        }
        var jerkSqSum = 0.0
        var count = 0
        for idx in 1..<accels.count {
            let dt = max(accels[idx].t - accels[idx - 1].t, 1e-4)
            let j = (accels[idx].a - accels[idx - 1].a) / dt
            jerkSqSum += j * j
            count += 1
        }
        guard count > 0 else { return 0.0 }
        let rmsJerk = sqrt(jerkSqSum / Double(count))
        let peakV = velocities.map { abs($0.v) }.max() ?? 0.0
        let duration = max((series.last?.tSec ?? 0) - (series.first?.tSec ?? 0), fallbackDt)
        guard peakV > 1e-6 else { return 0.0 }
        // 无量纲归一化: rmsJerk * T^2 / peakV
        return rmsJerk * duration * duration / peakV
    }

    private static func activeZeroRatio(frames: [Double]) -> Double {
        guard let first = frames.firstIndex(where: { $0 != 0 }),
              let last = frames.lastIndex(where: { $0 != 0 }),
              last > first else {
            return 0.0
        }
        let slice = frames[first...last]
        let zeros = slice.filter { $0 == 0 }.count
        return Double(zeros) / Double(slice.count)
    }

    private static func verifyPhaseClosure(scrollOutputs: [RecordedOutput], simTrackpad: Bool) -> Bool {
        guard simTrackpad else { return true }
        var trackingOpen = false
        var momentumOpen = false
        for event in scrollOutputs {
            if event.scrollPhase == 1.0 {
                trackingOpen = true
            } else if event.scrollPhase == 4.0 {
                trackingOpen = false
            }
            if event.momentumPhase == 1.0 {
                momentumOpen = true
            } else if event.momentumPhase == 3.0 {
                momentumOpen = false
            }
        }
        return !trackingOpen && !momentumOpen
    }

    private static func verifyCompanionClosure(companions: [RecordedOutput], simTrackpad: Bool) -> Bool {
        guard simTrackpad else { return companions.isEmpty }
        var openSeries = 0
        for event in companions {
            if event.companionSubtype == 61 { openSeries += 1 }
            if event.companionSubtype == 62 {
                openSeries -= 1
                if openSeries < 0 { return false }
            }
        }
        return openSeries == 0 && !companions.isEmpty
    }

    private static func round3(_ v: Double) -> Double { (v * 1_000.0).rounded() / 1_000.0 }
    private static func round4(_ v: Double) -> Double { (v * 10_000.0).rounded() / 10_000.0 }

    private static func goldenURL() -> URL {
        // MosTests/ScrollPipelineRegressionTests.swift -> repo root -> scripts/qa/scroll-pipeline/golden-baseline.json
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/qa/scroll-pipeline/golden-baseline.json")
    }

    private static func maxEnvelopeDiff(baseline: [[Double]], actual: [[Double]]) -> Double {
        guard !baseline.isEmpty, !actual.isEmpty else { return 0.0 }
        func sampleAt(_ curve: [[Double]], t: Double) -> Double {
            if t <= curve[0][0] { return curve[0][1] }
            if t >= curve[curve.count - 1][0] { return curve[curve.count - 1][1] }
            var lo = 0
            var hi = curve.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if curve[mid][0] <= t { lo = mid } else { hi = mid }
            }
            let t0 = curve[lo][0], y0 = curve[lo][1]
            let t1 = curve[hi][0], y1 = curve[hi][1]
            if t1 - t0 < 1e-9 { return y1 }
            return y0 + (y1 - y0) * ((t - t0) / (t1 - t0))
        }
        let times = Set(baseline.map { $0[0] }).union(actual.map { $0[0] })
        var maxDiff = 0.0
        for t in times {
            maxDiff = max(maxDiff, abs(sampleAt(actual, t: t) - sampleAt(baseline, t: t)))
        }
        return maxDiff
    }

    private func formatDiagnostics(_ items: [GateDiagnostic]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(items), let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "\(items)"
    }

    // MARK: - 测试 1: 黄金轨迹包络 + 防指标博弈 + 相位/伴随手势闭合 + 静默期零唤醒

    @MainActor
    func testGoldenTrajectoryGuardrailsAndPhaseClosure() throws {
        let scenarios = Self.canonicalScenarios()
        var actualMap: [String: ScenarioMetrics] = [:]
        for spec in scenarios {
            let metrics = try runScenario(spec)
            XCTAssertEqual(metrics.naturalStop, spec.expectNaturalStop, "[\(spec.id)] expected natural stop")
            XCTAssertEqual(metrics.drops, 0, "[\(spec.id)] unexpected frame drops")
            XCTAssertEqual(metrics.idleCallbacksAfterStop, 0, "[\(spec.id)] idle wakeups detected after stop")
            XCTAssertTrue(metrics.phaseClosed, "[\(spec.id)] ScrollPhase did not close cleanly")
            XCTAssertTrue(metrics.companionsClosed, "[\(spec.id)] TrackpadGestureCompanions series did not close cleanly")
            actualMap[spec.id] = metrics
        }

        let url = Self.goldenURL()
        let defaults = OPTIONS_SCROLL_DEFAULT()
        let payload = GoldenBaselineFile(
            schemaVersion: 1,
            defaults: .init(step: defaults.step, speed: defaults.speed, duration: defaults.duration, deadZone: defaults.deadZone),
            scenarios: actualMap
        )

        if ProcessInfo.processInfo.environment["MOS_UPDATE_GOLDEN"] == "1" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("Missing golden baseline at \(url.path). Run with MOS_UPDATE_GOLDEN=1 after maintainer review.")
            return
        }

        let baselineData = try Data(contentsOf: url)
        let baselineFile = try JSONDecoder().decode(GoldenBaselineFile.self, from: baselineData)

        var failures: [GateDiagnostic] = []

        func checkRel(scenario: String, metric: String, base: Double, actual: Double, relTol: Double, absFloor: Double, node: String, hint: String) {
            let limit = max(abs(base) * relTol, absFloor)
            let diff = actual - base
            if abs(diff) > limit {
                failures.append(GateDiagnostic(
                    scenario: scenario,
                    metric: metric,
                    baseline: Self.round3(base),
                    actual: Self.round3(actual),
                    delta: Self.round3(diff),
                    tolerance: "±\(Int(relTol * 100))% (min ±\(absFloor))",
                    pipelineNode: node,
                    hint: hint
                ))
            }
        }

        for spec in scenarios {
            guard let base = baselineFile.scenarios[spec.id],
                  let actual = actualMap[spec.id] else {
                XCTFail("Missing scenario \(spec.id) in golden baseline")
                continue
            }

            let isHorizontal = spec.id.contains("horizontal")
            let baseDisp = isHorizontal ? base.totalDisplacementIntX : base.totalDisplacementIntY
            let actualDisp = isHorizontal ? actual.totalDisplacementIntX : actual.totalDisplacementIntY

            // 1. 位移守恒 (< 1%)
            checkRel(
                scenario: spec.id, metric: "total_displacement_int",
                base: baseDisp, actual: actualDisp, relTol: 0.01, absFloor: 1.0,
                node: "ScrollPointAccumulator / FrameDeadZone",
                hint: "检查位移累加、deadZone 截断或 ScrollPointAccumulator 结转清零时机"
            )
            // 2. 首帧响应延迟 (跟手度)
            checkRel(
                scenario: spec.id, metric: "first_movement_ms",
                base: base.firstMovementMs, actual: actual.firstMovementMs, relTol: 0.05, absFloor: 17.0,
                node: "ScrollFilter / ScrollPoster.processing",
                hint: "检查首帧滤波延迟或死区截断阈值"
            )
            // 3. 峰值速度与达峰时间 (防过度阻尼/发黏)
            checkRel(
                scenario: spec.id, metric: "peak_velocity_pts_per_s",
                base: base.peakVelocityPtsPerSec, actual: actual.peakVelocityPtsPerSec, relTol: 0.05, absFloor: 5.0,
                node: "Interpolator / FrameTiming",
                hint: "检查 durationTransition 换算或 lerp 比例系数"
            )
            checkRel(
                scenario: spec.id, metric: "time_to_peak_ms",
                base: base.timeToPeakMs, actual: actual.timeToPeakMs, relTol: 0.08, absFloor: 17.0,
                node: "ScrollFilter / Interpolator",
                hint: "检查平滑窗口系数或峰值响应时间"
            )
            // 4. T90 与收尾利落度 (Settling Time)
            checkRel(
                scenario: spec.id, metric: "t90_ms",
                base: base.t90Ms, actual: actual.t90Ms, relTol: 0.05, absFloor: 17.0,
                node: "FrameTiming / Interpolator",
                hint: "检查时间归一化衰减曲线与 T90 收敛节奏"
            )
            checkRel(
                scenario: spec.id, metric: "settling_time_ms",
                base: base.settlingTimeMs, actual: actual.settlingTimeMs, relTol: 0.05, absFloor: 20.0,
                node: "ScrollPoster.processing (stop/deadZone)",
                hint: "检查 deadZone、momentumEndDelay 或 trackingEndAdvance 停帧条件"
            )
            // 5. 双向急动度 (同时防止卡顿上涨与过度平滑发黏)
            checkRel(
                scenario: spec.id, metric: "normalized_rms_jerk_float",
                base: base.normalizedRmsJerkFloat, actual: actual.normalizedRmsJerkFloat, relTol: 0.10, absFloor: 2.0,
                node: "ScrollFilter / FrameTiming",
                hint: "浮点急动度偏移, 检查滤波权重或变 dt 速度重缩放"
            )
            // 6. 浮点与整数零帧比例
            checkRel(
                scenario: spec.id, metric: "zero_delta_ratio_int",
                base: base.zeroDeltaRatioInt, actual: actual.zeroDeltaRatioInt, relTol: 0.15, absFloor: 0.03,
                node: "ScrollPointAccumulator",
                hint: "整数层零位移帧比例异常, 检查亚像素结转与取整逻辑"
            )
            // 7. 逐帧累计包络线误差带
            let envDiff = Self.maxEnvelopeDiff(baseline: base.cumulativeEnvelope, actual: actual.cumulativeEnvelope)
            let envLimit = max(abs(baseDisp) * 0.02, 2.0)
            if envDiff > envLimit {
                failures.append(GateDiagnostic(
                    scenario: spec.id,
                    metric: "max_envelope_diff_pts",
                    baseline: 0.0,
                    actual: Self.round3(envDiff),
                    delta: Self.round3(envDiff),
                    tolerance: "<= \(Self.round3(envLimit)) pts",
                    pipelineNode: "ScrollPoster.processing",
                    hint: "逐帧累计轨迹偏离黄金包络带, 请核对插值、滤波与量化顺序"
                ))
            }
        }

        if !failures.isEmpty {
            XCTFail("Scroll pipeline Tier 1 regression detected:\n\(formatDiagnostics(failures))")
        }
    }

    // MARK: - 测试 2: 跨刷新率一致性 (60Hz vs 120Hz vs 144Hz 归一化端到端)

    @MainActor
    func testCrossRefreshRateNormalizationConsistency() throws {
        let specs = Self.canonicalScenarios()
        let base60 = try runScenario(ScenarioSpec(
            id: "burst_6_60hz_normalized",
            normalized: true,
            simTrackpad: false,
            intervals: [1.0 / 60.0],
            actions: specs[1].actions,
            maxSimSeconds: 4.0,
            expectNaturalStop: true
        ))
        let hz120 = try runScenario(try XCTUnwrap(specs.first { $0.id == "burst_6_120hz_normalized" }))
        let hz144 = try runScenario(try XCTUnwrap(specs.first { $0.id == "burst_6_144hz_normalized" }))
        let jitter120 = try runScenario(try XCTUnwrap(specs.first { $0.id == "jitter_dt_120hz_normalized" }))

        for (label, candidate) in [("120Hz", hz120), ("144Hz", hz144), ("120Hz-jitter", jitter120)] {
            let dispDiffPct = abs(candidate.totalDisplacementIntY - base60.totalDisplacementIntY) / max(abs(base60.totalDisplacementIntY), 1.0)
            XCTAssertLessThanOrEqual(dispDiffPct, 0.02, "\(label) displacement drifted by \(dispDiffPct * 100)% vs 60Hz")
            let t90Diff = abs(candidate.t90Ms - base60.t90Ms)
            XCTAssertLessThanOrEqual(t90Diff, 25.0, "\(label) T90 drifted by \(t90Diff)ms vs 60Hz")
        }
    }

    // MARK: - 测试 3: 投递完整性与代次隔离 (停滚/切目标后零旧帧泄露)

    func testGenerationIsolationBlocksStaleFramesAfterStopAndReset() throws {
        let context = ScrollDispatchContext()
        context.synchronousDeliveryForTests = true
        var deliveredPIDs: [pid_t] = []
        context.deliveryInterceptorForTests = { _, pid, isCompanion in
            if !isCompanion { deliveredPIDs.append(pid) }
        }

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        XCTAssertTrue(context.capture(event: event, targetPID: 1001))
        let staleSnapshot = try XCTUnwrap(context.preparePostingSnapshot())

        // 模拟会话结束或目标进程切换: 推进代次
        context.advanceGeneration()
        context.enqueue(staleSnapshot)
        XCTAssertTrue(deliveredPIDs.isEmpty, "Stale frame leaked after advanceGeneration")
        XCTAssertEqual(context.diagnosticsSnapshot().droppedFramesByGeneration, 1)

        // 新进程捕获后仅允许新代次通过
        XCTAssertTrue(context.capture(event: event, targetPID: 2002))
        let freshSnapshot = try XCTUnwrap(context.preparePostingSnapshot())
        context.enqueue(freshSnapshot)
        XCTAssertEqual(deliveredPIDs, [2002])

        // TTL 超时拦截
        var clockNow: CFTimeInterval = 500.0
        context.nowProviderForTests = { clockNow }
        XCTAssertTrue(context.capture(event: event, targetPID: 2002))
        let expiredSnapshot = try XCTUnwrap(context.preparePostingSnapshot())
        clockNow += context.eventTTL + 0.1
        context.enqueue(expiredSnapshot)
        XCTAssertEqual(deliveredPIDs, [2002], "Expired TTL frame leaked")
        XCTAssertEqual(context.diagnosticsSnapshot().droppedFramesByTTL, 1)
    }

    // MARK: - 测试 4: 纯插值核心零堆分配断言 (按线程隔离统计 malloc, 原始指针避免 SwiftTLSContext 递归)

    private typealias MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    private struct AllocState {
        var count: Int64 = 0
        var active: Int32 = 0
        var targetThread: pthread_t? = nil
        var prev: MallocLoggerFn? = nil
    }
    private static let allocStatePtr: UnsafeMutablePointer<AllocState> = {
        let p = UnsafeMutablePointer<AllocState>.allocate(capacity: 1)
        p.initialize(to: AllocState())
        return p
    }()
    private static var allocationCounterLock = os_unfair_lock_s()

    private static let countingMallocLogger: MallocLoggerFn = { typeFlags, arg1, arg2, arg3, result, numHotFrames in
        let st = ScrollPipelineRegressionTests.allocStatePtr
        if let prev = st.pointee.prev {
            prev(typeFlags, arg1, arg2, arg3, result, numHotFrames)
        }
        // MALLOC_LOG_TYPE_ALLOCATE = 2 (排除 free=4 与纯元数据)
        if st.pointee.active != 0 && (typeFlags & 2) != 0,
           let target = st.pointee.targetThread,
           pthread_equal(pthread_self(), target) != 0 {
            st.pointee.count &+= 1
        }
    }

    private static func countThreadAllocations(_ body: () -> Void) -> UInt64? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
            return nil
        }
        let loggerPtr = sym.assumingMemoryBound(to: MallocLoggerFn?.self)
        let st = allocStatePtr
        os_unfair_lock_lock(&allocationCounterLock)
        defer { os_unfair_lock_unlock(&allocationCounterLock) }
        st.pointee.targetThread = pthread_self()
        st.pointee.count = 0
        st.pointee.prev = loggerPtr.pointee
        OSMemoryBarrier()
        st.pointee.active = 1
        OSMemoryBarrier()
        loggerPtr.pointee = countingMallocLogger
        body()
        st.pointee.active = 0
        OSMemoryBarrier()
        loggerPtr.pointee = st.pointee.prev
        OSMemoryBarrier()
        let total = UInt64(max(0, st.pointee.count))
        st.pointee.prev = nil
        st.pointee.targetThread = nil
        return total
    }

    func testPureInterpolationCoreHasZeroHeapAllocations() {
        let filter = ScrollFilter()
        var accumulator = ScrollPointAccumulator()
        let timing = FrameTiming(interval: 1.0 / 120.0, enabled: true)
        let trans = timing.fraction(0.115)
        var currentY = 0.0
        let bufferY = 600.0
        var sinkSum = 0.0

        // 预热避免首次类元数据初始化干扰
        for _ in 0..<20 {
            let step = Interpolator.lerp(src: currentY, dest: bufferY, trans: trans)
            currentY += step
            let smoothed = filter.fill(with: (step, 0.0), timing: timing)
            let q = accumulator.quantize(smoothed, for: 1)
            sinkSum += q.y
        }
        filter.reset()
        currentY = 0.0

        let lerpAllocs = Self.countThreadAllocations {
            var i = 0
            while i < 5_000 {
                let step = Interpolator.lerp(src: currentY, dest: bufferY, trans: trans)
                currentY += step
                sinkSum += step
                i += 1
            }
        }
        let timingAllocs = Self.countThreadAllocations {
            var i = 0
            while i < 5_000 {
                let t = FrameTiming(interval: 1.0 / 120.0, enabled: true)
                sinkSum += t.fraction(0.115)
                i += 1
            }
        }
        let filterAllocs = Self.countThreadAllocations {
            var i = 0
            while i < 5_000 {
                let smoothed = filter.fill(with: (1.5, 0.0), timing: timing)
                sinkSum += smoothed.y
                i += 1
            }
        }
        let accumAllocs = Self.countThreadAllocations {
            var i = 0
            while i < 5_000 {
                let q = accumulator.quantize((0.7, -0.3), for: 1)
                sinkSum += q.y + q.x
                i += 1
            }
        }

        XCTAssertGreaterThan(sinkSum, 0.0)
        XCTAssertEqual(lerpAllocs, 0, "Interpolator.lerp allocated \(String(describing: lerpAllocs)) times")
        XCTAssertEqual(timingAllocs, 0, "FrameTiming.fraction allocated \(String(describing: timingAllocs)) times")
        XCTAssertEqual(filterAllocs, 0, "ScrollFilter.fill allocated \(String(describing: filterAllocs)) times")
        XCTAssertEqual(accumAllocs, 0, "ScrollPointAccumulator.quantize allocated \(String(describing: accumAllocs)) times")

        // 验证计数钩子本身灵敏有效 (1 次显式 malloc 必须被捕获)
        let probeAlloc = Self.countThreadAllocations {
            let p = malloc(32)
            free(p)
        }
        XCTAssertEqual(probeAlloc, 1, "Allocation counter sanity check failed")
    }

    // MARK: - 测试 5: 并发输入与帧时钟锁竞争压测

    func testConcurrentInputAndFrameTicksRemainDeadlockFreeAndCleanlyStopped() throws {
        let clock = VirtualFrameClock(.displayLink)
        let context = ScrollDispatchContext()
        let phase = ScrollPhase()
        context.deliveryInterceptorForTests = { _, _, _ in }

        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            dispatchContext: context,
            scrollPhase: phase
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Self.targetPID))

        let tickQueue = DispatchQueue(label: "me.caldis.mos.tests.scroll.stress.tick", qos: .userInteractive)
        let group = DispatchGroup()
        var stopLock = os_unfair_lock_s()
        var stopped = false
        let baseNow = CACurrentMediaTime()

        group.enter()
        tickQueue.async {
            var ts = baseNow
            for _ in 0..<600 {
                ts += 1.0 / 120.0
                clock.onTick?(FrameTick(timestamp: ts, interval: 1.0 / 120.0))
                os_unfair_lock_lock(&stopLock)
                let shouldStop = stopped
                os_unfair_lock_unlock(&stopLock)
                if shouldStop { break }
            }
            group.leave()
        }

        for i in 0..<120 {
            poster.update(event: event, duration: 0.12, y: (i % 7 == 0 ? -33.6 : 33.6), x: 0, speed: 2.7, targetPID: Self.targetPID).tryStart()
            if i % 15 == 0 { poster.brake() }
            if i % 30 == 0 { poster.stop() }
        }
        os_unfair_lock_lock(&stopLock)
        stopped = true
        os_unfair_lock_unlock(&stopLock)
        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success, "Concurrent scroll stress timed out (potential deadlock)")

        poster.stop()
        let drainExp = expectation(description: "drain postQueue")
        context.afterPendingAdapterOutput { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 3.0)
        XCTAssertFalse(clock.isRunning)
    }

    // MARK: - 测试 6: ScrollPoster.brake() 急停回归 (修复后必须在滤波归零时自然停帧且零静默唤醒)

    @MainActor
    func testBrakeSettlesAndStopsClockWithZeroIdleWakeups() throws {
        let spec = ScenarioSpec(
            id: "brake_stop_regression",
            normalized: false,
            simTrackpad: true,
            intervals: [1.0 / 60.0],
            actions: [
                ScenarioAction(timeSec: 0.000, kind: .wheel(y: 1.0, x: 0.0)),
                ScenarioAction(timeSec: 0.028, kind: .wheel(y: 1.0, x: 0.0)),
                ScenarioAction(timeSec: 0.056, kind: .wheel(y: 1.0, x: 0.0)),
                ScenarioAction(timeSec: 0.084, kind: .wheel(y: 1.0, x: 0.0)),
                ScenarioAction(timeSec: 0.134, kind: .brake),
            ],
            maxSimSeconds: 2.0,
            expectNaturalStop: true
        )
        let metrics = try runScenario(spec)
        XCTAssertTrue(metrics.naturalStop, "ScrollPoster.brake() failed to stop the frame clock after filter settled")
        XCTAssertEqual(metrics.idleCallbacksAfterStop, 0, "ScrollPoster.brake() left residual idle wakeups")
        XCTAssertEqual(metrics.drops, 0)
        XCTAssertTrue(metrics.phaseClosed, "ScrollPoster.brake() left ScrollPhase unclosed")
        XCTAssertTrue(metrics.companionsClosed, "ScrollPoster.brake() left TrackpadGestureCompanions unclosed")
        XCTAssertLessThan(metrics.settlingTimeMs, 350.0, "ScrollPoster.brake() took too long to settle")
    }

    // MARK: - 测试 7: 跨目标并发 capture() 不得将旧 PID 位移误投递给新 PID (P0-1 竞态回归)

    @MainActor
    func testCrossTargetCaptureDuringProcessingDoesNotMisrouteToNewPID() throws {
        let clock = VirtualFrameClock(.displayLink)
        let context = ScrollDispatchContext()
        let phase = ScrollPhase()
        var now: CFTimeInterval = 100.0
        var deliveredPIDs: [pid_t] = []

        context.nowProviderForTests = { now }
        context.synchronousDeliveryForTests = true
        context.deliveryInterceptorForTests = { _, pid, isCompanion in
            if !isCompanion { deliveredPIDs.append(pid) }
        }

        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            dispatchContext: context,
            scrollPhase: phase
        )
        poster.nowProviderForTests = { now }
        poster.stopDispatcherForTests = { $0() }

        let eventA = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        eventA.setIntegerValueField(.eventTargetUnixProcessID, value: 1001)
        let eventB = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0))
        eventB.setIntegerValueField(.eventTargetUnixProcessID, value: 2002)

        Options.shared.configureFixedDefaultsForTests(normalized: false, simTrackpad: false)
        poster.update(event: eventA, duration: 0.115, y: 33.6, x: 0, speed: 2.7, targetPID: 1001).tryStart()

        // 确定性复现竞态: processing() 计算完 PID 1001 位移后、尚未 dispatchBatch() 之前,
        // 主线程已将 dispatchContext 切换为 PID 2002; 已绑定的 CapturedContext 仍必须投递给 PID 1001
        var switched = false
        poster.smoothedFrameObserverForTests = { y, _, deadZone in
            if !switched && abs(y) > deadZone {
                switched = true
                _ = context.capture(event: eventB, route: .process, targetPID: 2002)
            }
        }

        for step in 1...4 {
            now += 1.0 / 60.0
            clock.fire(timestamp: now, interval: 1.0 / 60.0)
            if switched { break }
            _ = step
        }

        XCTAssertTrue(switched, "Expected processing() to produce a movement frame for PID 1001")
        XCTAssertFalse(deliveredPIDs.isEmpty, "Expected PID 1001 frame to be delivered")
        XCTAssertTrue(deliveredPIDs.allSatisfy { $0 == 1001 },
                      "PID 1001 displacement was misrouted to new target PID(s): \(deliveredPIDs)")
        poster.stop()
    }

    // MARK: - 测试 8: 动量阶段被 stop(.TrackingEnd) 中断仍须闭合 MomentumEnd (P1-9 回归)

    @MainActor
    func testStopTrackingEndDuringMomentumStillEmitsMomentumEnd() throws {
        let clock = VirtualFrameClock(.displayLink)
        let context = ScrollDispatchContext()
        let phase = ScrollPhase()
        var now: CFTimeInterval = 200.0
        var momentumPhases: [Double] = []

        context.nowProviderForTests = { now }
        context.synchronousDeliveryForTests = true
        context.deliveryInterceptorForTests = { event, _, isCompanion in
            guard !isCompanion else { return }
            let mp = event.getDoubleValueField(.scrollWheelEventMomentumPhase)
            if mp != 0.0 { momentumPhases.append(mp) }
        }

        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            dispatchContext: context,
            scrollPhase: phase
        )
        poster.nowProviderForTests = { now }
        poster.stopDispatcherForTests = { $0() }

        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Self.targetPID))

        Options.shared.configureFixedDefaultsForTests(normalized: false, simTrackpad: true)
        for idx in 0..<4 {
            now += (idx == 0 ? 0.0 : 0.028)
            poster.update(event: event, duration: 0.115, y: 33.6, x: 0, speed: 2.7, targetPID: Self.targetPID).tryStart()
            clock.fire(timestamp: now, interval: 1.0 / 60.0)
        }
        // 推进超过 manualContinuationThreshold (0.18s) 进入 MomentumOngoing
        for _ in 0..<18 {
            now += 1.0 / 60.0
            clock.fire(timestamp: now, interval: 1.0 / 60.0)
        }
        XCTAssertTrue(momentumPhases.contains(1.0), "Expected MomentumBegin (1.0) before interruption")

        // 模拟 tap 超时/重启调用 stop(.TrackingEnd)
        poster.stop(.TrackingEnd)
        XCTAssertEqual(momentumPhases.last, 3.0,
                       "stop(.TrackingEnd) during active momentum must still emit MomentumEnd (3.0); got \(momentumPhases)")
    }

    // MARK: - 测试 9: DisplayLinkFrameClock 闲置时 rebuild() 不得启动后台空转时钟 (P1-1 回归)

    @MainActor
    func testIdleDisplayLinkRebuildDoesNotStartClock() {
        let clock = DisplayLinkFrameClock()
        clock.prepare()
        XCTAssertFalse(clock.isRunning, "Freshly prepared DisplayLinkFrameClock must be idle")
        _ = clock.rebuild()
        XCTAssertFalse(clock.isRunning, "rebuild() on an idle DisplayLinkFrameClock must NOT start spinning the clock")
        clock.stop()
    }

    // MARK: - 测试 10: 普通 .process 路由 CGEvent 全三组 delta 字段、合成标记与模板复用隔离契约 (短板 D)

    @MainActor
    func testDeliveredCGEventFieldContractAcrossProcessRouteAndTemplateReuse() throws {
        struct CapturedFieldRow {
            let pid: pid_t
            let lineY: Int64
            let lineX: Int64
            let pointY: Double
            let pointX: Double
            let fixedY: Double
            let fixedX: Double
            let isContinuous: Double
            let isSynthetic: Bool
            let scrollPhase: Double
            let momentumPhase: Double
            let sender: Int64
            let location: CGPoint
        }

        let context = ScrollDispatchContext()
        var now: CFTimeInterval = 300.0
        var rows: [CapturedFieldRow] = []
        context.nowProviderForTests = { now }
        context.synchronousDeliveryForTests = true
        context.deliveryInterceptorForTests = { event, pid, isCompanion in
            guard !isCompanion else { return }
            rows.append(CapturedFieldRow(
                pid: pid,
                lineY: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
                lineX: event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
                pointY: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                pointX: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                fixedY: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1),
                fixedX: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2),
                isContinuous: event.getDoubleValueField(.scrollWheelEventIsContinuous),
                isSynthetic: ScrollUtils.shared.isSyntheticSmoothEvent(event),
                scrollPhase: event.getDoubleValueField(.scrollWheelEventScrollPhase),
                momentumPhase: event.getDoubleValueField(.scrollWheelEventMomentumPhase),
                sender: event.getIntegerValueField(TrackpadEventField.sender),
                location: event.location
            ))
        }

        // 模板 1: 携带非零 line delta (=3)、明确 location 与 PID 1001
        let template1 = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 3, wheel2: 0, wheel3: 0
        ))
        let loc1 = CGPoint(x: 111.0, y: 222.0)
        template1.location = loc1
        template1.setIntegerValueField(.eventTargetUnixProcessID, value: 1001)
        let expectedFrame1Ref = try XCTUnwrap(template1.copy())
        expectedFrame1Ref.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        expectedFrame1Ref.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: 12.0)
        expectedFrame1Ref.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: -4.0)
        let expectedLineY = expectedFrame1Ref.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let expectedLineX = expectedFrame1Ref.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        let expectedFixedY = expectedFrame1Ref.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let expectedFixedX = expectedFrame1Ref.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let ctx1 = try XCTUnwrap(context.captureContext(event: template1, route: .process, targetPID: 1001))

        // 帧 1: 纯普通滚动 (无 phase, 无 sender)
        context.enqueueBatch(
            ctx1,
            first: ScrollDispatchContext.FrameRequest(
                y: 12.0, x: -4.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: ScrollDispatchContext.FrameRequest(
                y: 7.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            third: nil
        )

        // 帧 3: 同 templateRevision 仅切到有 phase (无 sender), 独立覆盖 workingEventHasPhase 隔离
        context.enqueueBatch(
            ctx1,
            first: ScrollDispatchContext.FrameRequest(
                y: 5.0, x: 0.0, phaseValues: (scroll: 2.0, momentum: 0.0),
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: nil,
            third: nil
        )

        // 帧 4: 切回无 phase (无 sender), 验证 scrollPhase 不残留
        context.enqueueBatch(
            ctx1,
            first: ScrollDispatchContext.FrameRequest(
                y: 4.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: nil,
            third: nil
        )

        // 帧 5: 同 templateRevision 仅切到有 trackpadSender (无 phase), 独立覆盖 workingEventHasDevice 隔离
        let fakeSender: Int64 = 0x4D4F53545044
        context.enqueueBatch(
            ctx1,
            first: ScrollDispatchContext.FrameRequest(
                y: 3.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: fakeSender
            ),
            second: nil,
            third: nil
        )

        // 帧 6: 切回无 sender (无 phase), 验证 trackpadSender 不残留
        context.enqueueBatch(
            ctx1,
            first: ScrollDispatchContext.FrameRequest(
                y: 2.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: nil,
            third: nil
        )

        // 帧 7: 切换新模板 (不同 location + 新 PID 2002), 验证 cachedTemplateRevision 失效并重新克隆模板
        let template2 = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -2, wheel2: 0, wheel3: 0
        ))
        let loc2 = CGPoint(x: 777.0, y: 888.0)
        template2.location = loc2
        template2.setIntegerValueField(.eventTargetUnixProcessID, value: 2002)
        let ctx2 = try XCTUnwrap(context.captureContext(event: template2, route: .process, targetPID: 2002))
        context.enqueueBatch(
            ctx2,
            first: ScrollDispatchContext.FrameRequest(
                y: -9.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: nil,
            third: nil
        )

        guard rows.count == 7 else {
            XCTFail("Expected all 7 frames to be delivered, got \(rows.count)")
            return
        }

        // 帧 1 & 2: 普通 .process 路由契约 (isContinuous=1.0, 合成标记有效, 3 组 delta 与标准 CGEvent 语义一致)
        XCTAssertEqual(rows[0].pid, 1001)
        XCTAssertEqual(rows[0].location.x, loc1.x, accuracy: 1e-3)
        XCTAssertEqual(rows[0].location.y, loc1.y, accuracy: 1e-3)
        XCTAssertEqual(rows[0].pointY, 12.0, accuracy: 1e-6)
        XCTAssertEqual(rows[0].pointX, -4.0, accuracy: 1e-6)
        XCTAssertEqual(rows[0].isContinuous, 1.0, accuracy: 1e-6)
        XCTAssertTrue(rows[0].isSynthetic, "Delivered frame must carry Mos synthetic smooth marker")
        XCTAssertEqual(rows[0].lineY, expectedLineY,
                       ".process route must preserve line delta Y contract")
        XCTAssertEqual(rows[0].lineX, expectedLineX,
                       ".process route must preserve line delta X contract")
        XCTAssertEqual(rows[0].fixedY, expectedFixedY, accuracy: 1e-6,
                       ".process route must preserve FixedPtDeltaAxis1 contract")
        XCTAssertEqual(rows[0].fixedX, expectedFixedX, accuracy: 1e-6,
                       ".process route must preserve FixedPtDeltaAxis2 contract")
        XCTAssertEqual(rows[1].pointY, 7.0, accuracy: 1e-6)
        XCTAssertEqual(rows[1].pointX, 0.0, accuracy: 1e-6)
        XCTAssertTrue(rows[1].isSynthetic)

        // 帧 3 -> 4: 仅 phase 开关切换, 验证 workingEventHasPhase 独立隔离
        XCTAssertEqual(rows[2].scrollPhase, 2.0, accuracy: 1e-6)
        XCTAssertEqual(rows[2].sender, 0)
        XCTAssertEqual(rows[3].pointY, 4.0, accuracy: 1e-6)
        XCTAssertEqual(rows[3].scrollPhase, 0.0, accuracy: 1e-6, "Stale scrollPhase leaked into reused workingEvent")
        XCTAssertEqual(rows[3].momentumPhase, 0.0, accuracy: 1e-6, "Stale momentumPhase leaked into reused workingEvent")
        XCTAssertTrue(rows[3].isSynthetic)

        // 帧 5 -> 6: 仅 trackpadSender 开关切换, 验证 workingEventHasDevice 独立隔离
        XCTAssertEqual(rows[4].sender, fakeSender)
        XCTAssertEqual(rows[4].scrollPhase, 0.0, accuracy: 1e-6)
        XCTAssertEqual(rows[5].pointY, 2.0, accuracy: 1e-6)
        XCTAssertEqual(rows[5].sender, 0, "Stale trackpad sender leaked into reused workingEvent")
        XCTAssertTrue(rows[5].isSynthetic)

        // 帧 7: 新模板 (新 location + 新 PID) 强制重克隆隔离
        XCTAssertEqual(rows[6].pid, 2002)
        XCTAssertEqual(rows[6].location.x, loc2.x, accuracy: 1e-3, "Stale template location leaked across templateRevision switch")
        XCTAssertEqual(rows[6].location.y, loc2.y, accuracy: 1e-3, "Stale template location leaked across templateRevision switch")
        XCTAssertEqual(rows[6].pointY, -9.0, accuracy: 1e-6)
        XCTAssertTrue(rows[6].isSynthetic)
        context.invalidateAll()
    }

    // MARK: - 测试 11: 120Hz 非归一化 (legacy) 不得擅自启用小数结转改变老用户滚动距离

    @MainActor
    func testLegacy120HzNonNormalizedPreservesHistoricalDisplacementContract() throws {
        let spec = ScenarioSpec(
            id: "legacy_120hz_single_notch",
            normalized: false,
            simTrackpad: false,
            intervals: [1.0 / 120.0],
            actions: [ScenarioAction(timeSec: 0.0, kind: .wheel(y: 1.0, x: 0.0))],
            maxSimSeconds: 2.0,
            expectNaturalStop: true
        )
        let metrics = try runScenario(spec)
        // 老用户关闭 scrollNormalizeTiming 时保持既有 120Hz 非结转语义 (有效输出且与浮点总量存在历史截断差, 不得归零也不应跳升至浮点总量)
        XCTAssertTrue(metrics.naturalStop)
        XCTAssertEqual(metrics.drops, 0)
        XCTAssertGreaterThan(metrics.movementFrameCount, 0)
        XCTAssertGreaterThan(metrics.totalDisplacementIntY, 15.0,
                             "Legacy 120Hz non-normalized displacement collapsed unexpectedly (int=\(metrics.totalDisplacementIntY))")
        XCTAssertGreaterThan(metrics.totalDisplacementFloatY - metrics.totalDisplacementIntY, 5.0,
                             "Legacy non-normalized 120Hz path unexpectedly enabled fractional carry-over (int=\(metrics.totalDisplacementIntY), float=\(metrics.totalDisplacementFloatY))")
        XCTAssertEqual(metrics.idleCallbacksAfterStop, 0)
    }
}
