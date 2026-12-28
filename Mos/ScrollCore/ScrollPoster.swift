//
//  ScrollPoster.swift
//  Mos
//
//  Created by Caldis on 2020/12/3.
//  Copyright © 2020 Caldis. All rights reserved.
//

import Cocoa
import QuartzCore
import os

class ScrollPoster {

    // 单例
    static let shared = ScrollPoster(clockOverride: ScrollFrameClockKind.launchOverride(in: CommandLine.arguments))

    typealias ScreenClockFactory = (CGDirectDisplayID?, @escaping () -> Void) -> ScrollFrameClock?

#if DEBUG
    init(clockOverride: ScrollFrameClockKind? = nil,
         makeDisplayClock: @escaping () -> ScrollFrameClock = { DisplayLinkFrameClock() },
         makeFixedClock: @escaping () -> ScrollFrameClock = { FixedRateFrameClock() },
         makeScreenClock: @escaping ScreenClockFactory = FrameClockFactory.screen,
         displayLayout: @escaping () -> ScrollDisplayLayout = ScrollDisplayLayout.active,
         dispatchContext: ScrollDispatchContext = .shared,
         scrollPhase: ScrollPhase = .shared) {
        self.dispatchContext = dispatchContext
        self.scrollPhase = scrollPhase
        self.clockOverride = clockOverride
        self.makeDisplayClock = makeDisplayClock
        self.makeFixedClock = makeFixedClock
        self.makeScreenClock = makeScreenClock
        self.displayLayout = displayLayout
        clock = clockOverride == .fixedRate ? makeFixedClock() : makeDisplayClock()
        NSLog("Module initialized: ScrollPoster")
        bindClock()
    }
#else
    init(clockOverride: ScrollFrameClockKind? = nil,
         makeDisplayClock: @escaping () -> ScrollFrameClock = { DisplayLinkFrameClock() },
         makeFixedClock: @escaping () -> ScrollFrameClock = { FixedRateFrameClock() },
         makeScreenClock: @escaping ScreenClockFactory = FrameClockFactory.screen,
         displayLayout: @escaping () -> ScrollDisplayLayout = ScrollDisplayLayout.active) {
        self.clockOverride = clockOverride
        self.makeDisplayClock = makeDisplayClock
        self.makeFixedClock = makeFixedClock
        self.makeScreenClock = makeScreenClock
        self.displayLayout = displayLayout
        clock = clockOverride == .fixedRate ? makeFixedClock() : makeDisplayClock()
        NSLog("Module initialized: ScrollPoster")
        bindClock()
    }
#endif

    // 插值器
    private let filter = ScrollFilter()
    // 帧时钟
    private var clock: ScrollFrameClock
    private let clockOverride: ScrollFrameClockKind?
    private let makeDisplayClock: () -> ScrollFrameClock
    private let makeFixedClock: () -> ScrollFrameClock
    private let makeScreenClock: ScreenClockFactory
    private let displayLayout: () -> ScrollDisplayLayout
    // Display notifications and session setup access this cache on the main thread.
    private var cachedDisplayLayout: ScrollDisplayLayout?
    private var monitorsClock = false
    private var clockSessionActive = false
    private var screenClockUnavailable = false
    private var inputLocation: CGPoint?
    // Match callbacks and queued stops against the active clock and input under stateLock.
    private var clockRevision: UInt64 = 0
    private var inputRevision: UInt64 = 0
    private var frameStopScheduled = false
    // 滚动数据
    private var current = (y: 0.0, x: 0.0)  // 当前滚动距离
    private var delta = (y: 0.0, x: 0.0)  // 滚动方向记录
    private var buffer = (y: 0.0, x: 0.0)  // 滚动缓冲距离
    private var pointAccumulator = ScrollPointAccumulator()
    private var activeDispatchContext: ScrollDispatchContext.CapturedContext?
    private var activeTargetPID: pid_t = 0
    private var activeIsProcessRoute = true
    // 滚动配置
    private var shifting = false
    private var duration = Options.shared.scroll.durationTransition
    // 输入节奏追踪
    private var lastManualEventTime: CFTimeInterval = 0.0
    private var manualInputEnded = true
    private var momentumActive = false
    private var trackingGestureOpen = false
    private var momentumEndScheduledTime: CFTimeInterval? = nil
    private var trackingEndScheduledTime: CFTimeInterval? = nil
    // 阈值: 鼠标滚轮事件间隔低于 continuationThreshold 视为持续跟随
    //      介于 continuationThreshold 与 separationThreshold 之间模拟惯性衔接
    private let manualContinuationThreshold: CFTimeInterval = 0.18
    private let manualSeparationThreshold: CFTimeInterval = 0.45
    private let trackingEndAdvance: CFTimeInterval = 0.04
    private let momentumEndDelay: CFTimeInterval = 0.13
    // 状态锁和投递上下文
    private var stateLock = os_unfair_lock_s()
#if DEBUG
    private let dispatchContext: ScrollDispatchContext
    private let scrollPhase: ScrollPhase
    var nowProviderForTests: (() -> CFTimeInterval)?
    var stopDispatcherForTests: ((@escaping () -> Void) -> Void)?
    var smoothedFrameObserverForTests: ((Double, Double, Double) -> Void)?
#else
    @inline(__always)
    private var dispatchContext: ScrollDispatchContext { ScrollDispatchContext.shared }
    @inline(__always)
    private var scrollPhase: ScrollPhase { ScrollPhase.shared }
#endif
    // 滚动配置快照: 主线程在 update 时捕获, 帧时钟线程只读, 避免热路径跨线程读 Options/ScrollCore
    private struct ConfigSnapshot {
        var simTrackpadEnabled: Bool
        var trackpadSender: Int64?
        var deadZone: Double
        var normalizesTiming = false
        // Capture Toggle at input time for single-axis process-route wheels so
        // releasing the modifier lets the current scroll finish horizontally.
        var convertWheelToHorizontal: Bool?
    }
    private var config = ConfigSnapshot(simTrackpadEnabled: false, deadZone: 1.0)
    // 主线程访问, 无需锁
    var isAvailable: Bool {
        if clock.isAvailable { return true }
        return !clockSessionActive && requestedClockKind != .displayLink
    }

    struct RuntimeDiagnostics {
        let clockKind: String
        let requestedClockKind: String
        let clockAvailable: Bool
        let clockRunning: Bool
        let posterAvailable: Bool
    }

    // Main-thread read-only diagnostics snapshot (cold path only).
    var runtimeDiagnostics: RuntimeDiagnostics {
        RuntimeDiagnostics(
            clockKind: clock.kind.rawValue,
            requestedClockKind: requestedClockKind.rawValue,
            clockAvailable: clock.isAvailable,
            clockRunning: clock.isRunning,
            posterAvailable: isAvailable
        )
    }
}

// MARK: - 滚动数据更新控制
extension ScrollPoster {
    func update(event: CGEvent, duration: Double, y: Double, x: Double, speed: Double, amplification: Double = 1,
                route: ScrollDispatchContext.Route = .process, targetPID: pid_t? = nil) -> Self {
        guard let capturedContext = dispatchContext.captureContext(event: event, route: route, targetPID: targetPID) else {
            return self
        }
        if !clockSessionActive && inputLocation == nil {
            let kind = requestedClockKind
            if kind == .screen || (kind == .displayLink && Options.shared.scrollNormalizeTiming) {
                inputLocation = event.location
            }
        }
        let resolvedPID = capturedContext.targetPID
        let isProcessRoute: Bool
        if case .process = route { isProcessRoute = true } else { isProcessRoute = false }
        var pendingFrames = PendingFrameBatch(context: capturedContext)
        os_unfair_lock_lock(&stateLock)
        inputRevision &+= 1
        frameStopScheduled = !clockSessionActive
        activeDispatchContext = capturedContext
        activeTargetPID = resolvedPID
        activeIsProcessRoute = isProcessRoute
        // 捕获本次手势的配置快照 (主线程读 Options/ScrollCore, 帧时钟线程只读)
        let wasConverted = config.convertWheelToHorizontal == true
        captureConfigSnapshotLocked()
        if isProcessRoute, (y != 0) != (x != 0) {
            let convert = shifting && y != 0
            config.convertWheelToHorizontal = convert
            if wasConverted != convert {
                // A new output axis must not inherit the previous wheel's tail.
                delta = (0, 0)
                filter.reset()
                pointAccumulator = ScrollPointAccumulator()
            }
        }
        // 更新滚动配置
        self.duration = duration
        // 更新滚动数据
        if y*delta.y > 0 {
            buffer.y += y * speed * amplification
        } else {
            buffer.y = y * speed * amplification
            current.y = 0.0
        }
        if x*delta.x > 0 {
            buffer.x += x * speed * amplification
        } else {
            buffer.x = x * speed * amplification
            current.x = 0.0
        }
        delta = (y: y, x: x)
        let now = currentTime()
        let interval = lastManualEventTime > 0.0 ? now - lastManualEventTime : nil
        let separatedByTime = interval == nil ? true : interval! >= manualSeparationThreshold
        let phase = scrollPhase.phase
        let separatedPhase = (phase == .Idle || phase == .Leave || phase == .MomentumEnd || phase == .TrackingEnd)
        let separated = manualInputEnded || separatedByTime || separatedPhase
        if separated { pointAccumulator = ScrollPointAccumulator() }
        let plan = scrollPhase.onManualInputDetected(isSeparated: separated)
        collectPlan(plan, emitTargetImmediately: false, deferTrackingBegin: true, into: &pendingFrames)
        lastManualEventTime = now
        manualInputEnded = false
        momentumActive = false
        momentumEndScheduledTime = nil
        trackingEndScheduledTime = nil
        os_unfair_lock_unlock(&stateLock)
        dispatchBatch(pendingFrames)
        return self
    }
    func updateShifting(enable: Bool) {
        os_unfair_lock_lock(&stateLock)
        shifting = enable
        os_unfair_lock_unlock(&stateLock)
    }
    func shift(with nextValue: ( y: Double, x: Double )) -> (y: Double, x: Double) {
        // Some drivers already convert the input. Leave native X and mixed deltas alone.
        guard config.convertWheelToHorizontal ?? shifting, nextValue.x == 0 else { return nextValue }
        return (0, nextValue.y)
    }
    func brake() {
        var pendingFrames = PendingFrameBatch()
        os_unfair_lock_lock(&stateLock)
        pendingFrames.context = activeDispatchContext
        buffer = current
        pointAccumulator = ScrollPointAccumulator()
        collectPlan(scrollPhase.onMomentumFinish(), emitTargetImmediately: true, into: &pendingFrames)
        manualInputEnded = true
        momentumActive = false
        momentumEndScheduledTime = nil
        // 设定停帧时间基准, 让 processing() 在滤波归零后自然停止帧时钟, 防止后台空转
        trackingEndScheduledTime = currentTime()
        os_unfair_lock_unlock(&stateLock)
        dispatchBatch(pendingFrames)
    }
    func reset() {
        clockSessionActive = false
        inputLocation = nil
        dispatchContext.enqueueAdapterEnd()
        dispatchContext.invalidateAll()
        os_unfair_lock_lock(&stateLock)
        inputRevision &+= 1
        frameStopScheduled = true
        resetStateOnlyUnlocked()
        os_unfair_lock_unlock(&stateLock)
    }

#if DEBUG
    func captureConfigSnapshotForTests() {
        os_unfair_lock_lock(&stateLock)
        captureConfigSnapshotLocked()
        os_unfair_lock_unlock(&stateLock)
    }
    var configSnapshotForTests: (simTrackpadEnabled: Bool, deadZone: Double, normalizesTiming: Bool) {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return (config.simTrackpadEnabled, config.deadZone, config.normalizesTiming)
    }

    var frameClockKindForTests: ScrollFrameClockKind { clock.kind }
    var selectedDisplayForTests: ScrollDisplayLayout.Display? { cachedDisplayLayout?.lastDisplay }

    func recordSkippedSyntheticEvent() {
        dispatchContext.recordSkippedSyntheticEvent()
    }

    func diagnosticsSnapshot() -> (postedFrames: UInt64, droppedFramesByGeneration: UInt64, droppedFramesByTTL: UInt64, skippedSyntheticEvents: UInt64, updateSnapshotFailures: UInt64) {
        dispatchContext.diagnosticsSnapshot()
    }
#endif

    private func resetStateOnlyUnlocked() {
        current = ( y: 0.0, x: 0.0 )
        delta = ( y: 0.0, x: 0.0 )
        buffer = ( y: 0.0, x: 0.0 )
        pointAccumulator = ScrollPointAccumulator()
        config.convertWheelToHorizontal = nil
        activeDispatchContext = nil
        activeTargetPID = 0
        activeIsProcessRoute = true
        // 重置插值器
        filter.reset()
        scrollPhase.reset()
        manualInputEnded = true
        momentumActive = false
        trackingGestureOpen = false
        lastManualEventTime = 0.0
        momentumEndScheduledTime = nil
        trackingEndScheduledTime = nil
    }
}

// MARK: - 插值数据发送控制
extension ScrollPoster {
    // 初始化帧时钟
    func create() {
        clock.prepare()
    }
    // 启动事件发送器
    func tryStart() {
        if !clockSessionActive {
            selectClockForSession()
            configureFrameRateForSession()
        }
        if clock.start() {
            clockSessionActive = true
        } else if clock.kind == .screen {
            useFixedClockAfterScreenFailure()
        } else {
            reset()
        }
    }
    func endTrackpadSenderSession() {
        guard clockSessionActive, let snapshot = dispatchContext.preparePostingSnapshot(),
              case .process = snapshot.route else { return }
        os_unfair_lock_lock(&stateLock)
        let hasSender = config.trackpadSender != nil
        os_unfair_lock_unlock(&stateLock)
        if hasSender { stop() }
    }

    // 停止事件发送器
    func stop(_ requestedPhase: Phase = Phase.MomentumEnd) {
#if DEBUG && MOS_SCROLL_BENCHMARK
        ScrollPipelineBenchmark.recordStopThread(isMain: Thread.isMainThread)
#endif
        clockSessionActive = false
        inputLocation = nil
        os_unfair_lock_lock(&stateLock)
        inputRevision &+= 1
        frameStopScheduled = true
        os_unfair_lock_unlock(&stateLock)
        // 停止循环, 然后准备发送最后一次事件
        clock.stop()
        // 失效旧会话异步帧，收尾帧使用新代次
        dispatchContext.advanceGeneration()
        let stopContext = dispatchContext.currentContext()
        var pendingFrames = PendingFrameBatch(context: stopContext)
        let enableSimTrackpad: Bool
        os_unfair_lock_lock(&stateLock)
        let endConvertedWheel = config.convertWheelToHorizontal == true
        // 判断是否启用触控板模拟 (读 update 时主线程捕获的快照, 避免跨线程读)
        enableSimTrackpad = config.simTrackpadEnabled
        let plan: ScrollPhase.TransitionPlan
        // 若当前已处于动量阶段, 即使外部请求 stop(.TrackingEnd) (如 tap 超时/重启) 也必须闭合 MomentumEnd,
        // 避免目标应用收到 MomentumBegin/MomentumOngoing 后缺失 MomentumEnd
        let inMomentumPhase = momentumActive
            || scrollPhase.phase == .MomentumBegin
            || scrollPhase.phase == .MomentumOngoing
        if requestedPhase == Phase.MomentumEnd || inMomentumPhase {
            plan = scrollPhase.onMomentumFinish()
        } else {
            plan = scrollPhase.onManualInputEnded()
        }
        if enableSimTrackpad {
            collectPlan(plan, emitTargetImmediately: true, into: &pendingFrames)
        }
        manualInputEnded = true
        momentumActive = false
        // 重置状态 (此时不递增 generation, 待收尾帧入队后再清理 dispatchContext 模板)
        resetStateOnlyUnlocked()
        os_unfair_lock_unlock(&stateLock)

        // 发送结束事件 (在 clearContext 之前完成, 保证收尾帧读取到有效模板)
        if enableSimTrackpad {
            dispatchBatch(pendingFrames)
        } else {
            if let snapshot = dispatchContext.preparePostingSnapshot(),
               ScrollUtils.shared.isEventTargetingChrome(snapshot.event) {
                if endConvertedWheel {
                    // The terminal zero frame must not repeat the original Y notch.
                    snapshot.event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
                    snapshot.event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
                }
                _ = post(
                    snapshot,
                    (y: 0.0, x: 0.0),
                    phaseOverride: Phase.TrackingEnd.wheelPhaseValues,
                    fallbackToCurrentPhase: false
                )
            }
        }
        // 适配器路由不使用阶段帧, 会话结束时单独结束其手势
        dispatchContext.enqueueAdapterEnd()
        dispatchContext.clearContext()
#if DEBUG && !MOS_SCROLL_BENCHMARK
        let diag = diagnosticsSnapshot()
        if diag.droppedFramesByGeneration > 0 || diag.droppedFramesByTTL > 0 || diag.updateSnapshotFailures > 0 {
            NSLog("[ScrollPoster] diag: posted=%llu dropGen=%llu dropTTL=%llu skipSynth=%llu snapFail=%llu",
                  diag.postedFrames, diag.droppedFramesByGeneration, diag.droppedFramesByTTL,
                  diag.skippedSyntheticEvents, diag.updateSnapshotFailures)
        }
#endif
    }
    func invalidateDisplayLayout() {
        cachedDisplayLayout = nil
    }

    // 重建帧时钟 (带冷却期), 显示器参数变化时调用
    @discardableResult
    func recreateDisplayLink() -> Bool {
        if clock.rebuild() { return true }
        guard clock.kind == .screen else { return false }
        useFixedClockAfterScreenFailure()
        return clockSessionActive
    }
    // 守护定时器
    func startKeeper() {
        monitorsClock = true
        clock.startMonitoring()
    }
    func stopKeeper() {
        monitorsClock = false
        clock.stopMonitoring()
    }
}

private extension ScrollPoster {
    func bindClock() {
        let revision = clockRevision
        clock.onTick = { [weak self] tick in self?.processing(tick, clockRevision: revision) }
    }

    func selectClockForSession() {
        var desiredKind = requestedClockKind
        if desiredKind == .screen {
            let display = displayForSession()
            if let screenClock = makeScreenClock(display?.id, { [weak self] in self?.useFixedClockAfterScreenFailure() }) {
                installClock(screenClock)
                return
            }
            markScreenClockUnavailable()
            desiredKind = .fixedRate
        }
        guard clock.kind != desiredKind else { return }
        installClock(desiredKind == .fixedRate ? makeFixedClock() : makeDisplayClock())
    }

    var requestedClockKind: ScrollFrameClockKind {
        if let clockOverride = clockOverride {
            return clockOverride == .screen && screenClockUnavailable ? .fixedRate : clockOverride
        }
        return .displayLink
    }

    func configureFrameRateForSession() {
        os_unfair_lock_lock(&stateLock)
        let normalizesTiming = config.normalizesTiming
        os_unfair_lock_unlock(&stateLock)

        let display: ScrollDisplayLayout.Display?
#if DEBUG && MOS_SCROLL_BENCHMARK
        let selectionStart = CACurrentMediaTime()
        display = normalizesTiming && clock.kind == .displayLink ? displayForSession() : nil
        let afterPlan = CACurrentMediaTime()
        ScrollPipelineBenchmark.targetHz = display?.hz
        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(display)
        ScrollPipelineBenchmark.recordSelection(plan: afterPlan - selectionStart, binding: CACurrentMediaTime() - afterPlan)
#else
        display = normalizesTiming && clock.kind == .displayLink ? displayForSession() : nil
        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(display)
#endif

        os_unfair_lock_lock(&stateLock)
        frameStopScheduled = false
        os_unfair_lock_unlock(&stateLock)
    }

    func displayForSession() -> ScrollDisplayLayout.Display? {
        if cachedDisplayLayout == nil { cachedDisplayLayout = displayLayout() }
        return cachedDisplayLayout?.display(at: inputLocation)
    }

    func markScreenClockUnavailable() {
        screenClockUnavailable = true
        NSLog("ScrollPoster: NSScreen display link unavailable, using 60 Hz timer")
    }

    func useFixedClockAfterScreenFailure() {
        guard clock.kind == .screen else { return }
        markScreenClockUnavailable()
        installClock(makeFixedClock())
        clockSessionActive = clock.start()
        if !clockSessionActive { reset() }
    }

    func installClock(_ replacement: ScrollFrameClock) {
        os_unfair_lock_lock(&stateLock)
        clockRevision &+= 1
        frameStopScheduled = false
        os_unfair_lock_unlock(&stateLock)
        clock.stopMonitoring()
        clock.stop()
        clock = replacement
        bindClock()
        clock.prepare()
        if monitorsClock { clock.startMonitoring() }
    }
}

// MARK: - 数据处理及发送
private extension ScrollPoster {
    /// 栈上定长 3 槽批次容器: 单次回调最多产出 2 个阶段帧 + 1 个位移帧, 零堆数组分配
    struct PendingFrameBatch {
        var context: ScrollDispatchContext.CapturedContext?
        var first: ScrollDispatchContext.FrameRequest?
        var second: ScrollDispatchContext.FrameRequest?
        var third: ScrollDispatchContext.FrameRequest?

        mutating func append(_ request: ScrollDispatchContext.FrameRequest) {
            if first == nil { first = request }
            else if second == nil { second = request }
            else {
#if DEBUG
                precondition(third == nil, "PendingFrameBatch overflow (>3 frames)")
#endif
                third = request
            }
        }
    }

    @inline(__always)
    func dispatchBatch(_ batch: PendingFrameBatch) {
        guard let context = batch.context, let f1 = batch.first else { return }
        dispatchContext.enqueueBatch(context, first: f1, second: batch.second, third: batch.third)
    }

    func collectPlan(_ plan: ScrollPhase.TransitionPlan, emitTargetImmediately: Bool,
                     deferTrackingBegin: Bool = false,
                     delta: (y: Double, x: Double) = (0.0, 0.0), into batch: inout PendingFrameBatch) {
        if plan.queue.isEmpty && plan.target == nil {
            return
        }
        for item in plan.queue {
            // Deferring TrackingBegin to the first non-zero movement frame prevents
            // nested scroll views (such as Finder Column View) from locking onto the
            // vertical axis on an opening (0, 0) event.
            if deferTrackingBegin && item.0 == .TrackingBegin && delta.y == 0.0 && delta.x == 0.0 {
                trackingGestureOpen = false
                scrollPhase.apply(phase: item.0, autoAdvance: item.1)
                continue
            }
            collectPhase(item, delta: delta, into: &batch)
        }
        if let target = plan.target {
            if emitTargetImmediately {
                collectPhase(target, delta: delta, into: &batch)
            } else if deferTrackingBegin && target.0 == .TrackingOngoing && scrollPhase.phase == .TrackingBegin && !trackingGestureOpen {
                // Keep TrackingBegin armed until the first movement frame actually delivers it.
            } else {
                if deferTrackingBegin && target.0 == .TrackingBegin {
                    trackingGestureOpen = false
                }
                scrollPhase.apply(phase: target.0, autoAdvance: target.1)
            }
        }
    }

    func collectPhase(_ item: (Phase, Phase?), delta: (y: Double, x: Double), into batch: inout PendingFrameBatch) {
        let isZeroDelta = delta.y == 0.0 && delta.x == 0.0
        if item.0 == .TrackingEnd && isZeroDelta && !trackingGestureOpen {
            // Avoid emitting a dangling TrackingEnd when TrackingBegin never produced a frame.
            scrollPhase.apply(phase: item.1 ?? .Idle, autoAdvance: nil)
            return
        }
        scrollPhase.apply(phase: item.0, autoAdvance: item.1)
        if activeTargetPID != 0 {
            let phaseVals = config.simTrackpadEnabled ? item.0.wheelPhaseValues : nil
            batch.append(ScrollDispatchContext.FrameRequest(
                y: delta.y,
                x: delta.x,
                phaseValues: phaseVals,
                includesGestureCompanions: config.simTrackpadEnabled,
                trackpadSender: config.trackpadSender,
                alignHorizontalWheel: config.convertWheelToHorizontal == true
            ))
        }
        if item.0 == .TrackingBegin {
            trackingGestureOpen = true
        } else if item.0 == .TrackingEnd {
            trackingGestureOpen = false
        }
        scrollPhase.didDeliverFrame()
    }

    @inline(__always)
    func currentTime() -> CFTimeInterval {
#if DEBUG
        return nowProviderForTests?() ?? CACurrentMediaTime()
#else
        return CACurrentMediaTime()
#endif
    }

    @inline(__always)
    func currentTime(tickTimestamp: CFTimeInterval) -> CFTimeInterval {
#if DEBUG
        return nowProviderForTests?() ?? tickTimestamp
#else
        return tickTimestamp
#endif
    }

    @inline(__always)
    func dispatchStopOnMain(_ work: @escaping () -> Void) {
#if DEBUG
        if let dispatcher = stopDispatcherForTests {
            dispatcher(work)
            return
        }
#endif
        DispatchQueue.main.async(execute: work)
    }

    // 处理滚动事件
    func processing(_ tick: FrameTick, clockRevision: UInt64) {
        var pendingStopPhase: Phase?
        var pendingFrames = PendingFrameBatch()
        let inputRevision: UInt64
        var monitorFrame: (y: Double, x: Double)?
        os_unfair_lock_lock(&stateLock)
        guard self.clockRevision == clockRevision, !frameStopScheduled else {
            os_unfair_lock_unlock(&stateLock)
            return
        }
        pendingFrames.context = activeDispatchContext
#if DEBUG && MOS_SCROLL_BENCHMARK
        ScrollPipelineBenchmark.recordTick(timestamp: tick.timestamp, interval: tick.interval)
#endif
        let timing = config.normalizesTiming ? FrameTiming(interval: tick.interval, enabled: true) : .legacy
        let transition = timing.fraction(duration)
        // 计算插值
        let frame = (
            y: Interpolator.lerp(src: current.y, dest: buffer.y, trans: transition),
            x: Interpolator.lerp(src: current.x, dest: buffer.x, trans: transition)
        )
        // 更新滚动位置
        current = (
            y: current.y + frame.y,
            x: current.x + frame.x
        )
        // 平滑滚动结果
        let filledValue = filter.fill(with: frame, timing: timing)
        // 变换滚动结果，将滤波后的插值映射到当前姿态（考虑灵敏度、方向等因素）
        let shiftedValue = shift(with: filledValue)
        let now = currentTime(tickTimestamp: tick.timestamp)
        // 检测是否已经超过手动输入的持续时间阈值，准备结束手动阶段
        if !manualInputEnded && lastManualEventTime > 0.0 && now - lastManualEventTime > manualContinuationThreshold {
            let endPlan = scrollPhase.onManualInputEnded()
            if !(endPlan.queue.isEmpty && endPlan.target == nil) {
                collectPlan(endPlan, emitTargetImmediately: true, into: &pendingFrames)
            }
            manualInputEnded = true
            if trackingEndScheduledTime == nil {
                trackingEndScheduledTime = now + trackingEndAdvance
            }
        }
        // 计算缓冲值与当前位置的剩余距离，用于判断滚动是否已收敛
        let residualY = buffer.y - current.y
        let residualX = buffer.x - current.x
        let residualMagnitude = max(residualY.magnitude, residualX.magnitude)
        let deadZone = config.deadZone
        if manualInputEnded && residualMagnitude > deadZone {
            if !momentumActive {
                collectPlan(scrollPhase.onMomentumStart(), emitTargetImmediately: false, into: &pendingFrames)
                momentumActive = true
            } else {
                collectPlan(scrollPhase.onMomentumOngoing(), emitTargetImmediately: false, into: &pendingFrames)
            }
            momentumEndScheduledTime = nil
            trackingEndScheduledTime = nil
        } else if momentumActive && residualMagnitude <= deadZone {
            if momentumEndScheduledTime == nil {
                momentumEndScheduledTime = now + momentumEndDelay
            }
        } else {
            momentumEndScheduledTime = nil
            if momentumActive {
                momentumActive = false
            }
        }
        // 发送滚动结果 - 只有当输出值超过死区阈值时才发送
        let frameDeadZone = deadZone * timing.scale
        let outputMagnitude = max(abs(shiftedValue.y), abs(shiftedValue.x))
#if DEBUG
        smoothedFrameObserverForTests?(shiftedValue.y, shiftedValue.x, frameDeadZone)
#endif
        if outputMagnitude > frameDeadZone {
            if ScrollMonitorTrace.isRecording {
                monitorFrame = shiftedValue
            }
#if DEBUG && MOS_SCROLL_BENCHMARK
            ScrollPipelineBenchmark.recordSmoothed(y: shiftedValue.y, x: shiftedValue.x)
#endif
            if activeTargetPID != 0 {
                let emitDelta: (y: Double, x: Double)
                if config.normalizesTiming && activeIsProcessRoute {
                    emitDelta = pointAccumulator.quantize(shiftedValue, for: activeTargetPID)
                } else {
                    emitDelta = shiftedValue
                }
                let emitsNonZeroPixel = Int64(emitDelta.y) != 0 || Int64(emitDelta.x) != 0
                let gestureStarted = trackingGestureOpen || momentumActive
                if !activeIsProcessRoute || gestureStarted || emitsNonZeroPixel {
                    let phaseVals = config.simTrackpadEnabled ? scrollPhase.phase.wheelPhaseValues : nil
                    pendingFrames.append(ScrollDispatchContext.FrameRequest(
                        y: emitDelta.y,
                        x: emitDelta.x,
                        phaseValues: phaseVals,
                        includesGestureCompanions: config.simTrackpadEnabled,
                        trackpadSender: config.trackpadSender,
                        alignHorizontalWheel: config.convertWheelToHorizontal == true
                    ))
                    if !momentumActive {
                        trackingGestureOpen = true
                    }
                    scrollPhase.didDeliverFrame()
                }
            }
        }

        if let scheduled = momentumEndScheduledTime, momentumActive {
            if now >= scheduled {
                momentumEndScheduledTime = nil
                momentumActive = false
                pendingStopPhase = .MomentumEnd
            }
        }
        if pendingStopPhase == nil && manualInputEnded && !momentumActive && residualMagnitude <= deadZone {
            let pendingStop = trackingEndScheduledTime != nil && now >= trackingEndScheduledTime!
            let outputSettled = outputMagnitude <= frameDeadZone
            if pendingStop && outputSettled {
                trackingEndScheduledTime = nil
                pendingStopPhase = .TrackingEnd
            }
        } else {
            trackingEndScheduledTime = nil
        }
        inputRevision = self.inputRevision
        frameStopScheduled = pendingStopPhase != nil
        os_unfair_lock_unlock(&stateLock)

        // 释放 stateLock 后执行诊断记录与帧入队, 彻底消除锁嵌套并降低主线程 update() 等待延迟
        if let frame = monitorFrame {
            ScrollMonitorTrace.shared.recordFrame(y: frame.y, x: frame.x)
        }
        dispatchBatch(pendingFrames)

        guard let phase = pendingStopPhase else { return }

        // Clock lifecycle runs on the event-tap thread. A newer input can keep the session alive.
        dispatchStopOnMain { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.stateLock)
            let isCurrent = self.frameStopScheduled && self.inputRevision == inputRevision
                && self.clockRevision == clockRevision
            os_unfair_lock_unlock(&self.stateLock)
            if isCurrent { self.stop(phase) }
        }
    }

    /// 主线程读取当前 (全局 / 例外应用) 配置存入快照。调用方须持有 stateLock。
    func captureConfigSnapshotLocked() {
        let simTrackpad: Bool
        if let application = ScrollCore.shared.application {
            switch application.scrollMode {
            case .custom:
                simTrackpad = application.scroll.smoothSimTrackpad
            case .disabled:
                simTrackpad = false
            case .inherit:
                simTrackpad = Options.shared.scroll.smoothSimTrackpad
            }
        } else {
            simTrackpad = Options.shared.scroll.smoothSimTrackpad
        }
        // Keep the sender stable even if device registration completes during a scroll.
        let sender = simTrackpad
            ? (clockSessionActive && config.simTrackpadEnabled ? config.trackpadSender : VirtualTrackpadIdentity.shared.sender)
            : nil
        config = ConfigSnapshot(
            simTrackpadEnabled: simTrackpad,
            trackpadSender: sender,
            deadZone: Options.shared.scroll.deadZone,
            normalizesTiming: clockSessionActive ? config.normalizesTiming : Options.shared.scrollNormalizeTiming
        )
    }

    func resolveSimTrackpadEnabled() -> Bool {
        return config.simTrackpadEnabled
    }

    @discardableResult
    func post(_ snapshot: ScrollDispatchContext.PostingSnapshot, _ v: (y: Double, x: Double), phaseOverride: (scroll: Double, momentum: Double)? = nil, fallbackToCurrentPhase: Bool = true) -> Bool {
        // 适配器路由只取帧位移, 阶段由适配器的输出端生成
        if let sink = snapshot.route.sink {
            dispatchContext.enqueueAdapterFrame(snapshot, sink: sink, y: v.y, x: v.x)
            scrollPhase.didDeliverFrame()
            return true
        }
        if let override = phaseOverride {
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: override.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: override.momentum)
        } else if fallbackToCurrentPhase, resolveSimTrackpadEnabled() {
            let currentPhaseValues = scrollPhase.phase.wheelPhaseValues
            snapshot.event.setDoubleValueField(.scrollWheelEventScrollPhase, value: currentPhaseValues.scroll)
            snapshot.event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: currentPhaseValues.momentum)
        }
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: v.y)
        snapshot.event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: v.x)
        // 是否连续滚动: 始终为 1.0
        snapshot.event.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        if let sender = config.trackpadSender {
            TrackpadEventField.setDeviceFields(
                snapshot.event, sender: sender,
                y: snapshot.event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                x: snapshot.event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            )
        }
        ScrollUtils.shared.markSyntheticSmoothEvent(snapshot.event)
        // 通过 CGEventPostToPid 直投目标进程:
        // 不依赖 proxy (消除崩溃), 不经过 tap 链重新路由 (动量不跟随光标)
        // ref: @shichangone MR: https://github.com/Caldis/Mos/pull/523, issue #868
        dispatchContext.enqueue(snapshot, includesGestureCompanions: config.simTrackpadEnabled)
        scrollPhase.didDeliverFrame()
        return true
    }
}

#if DEBUG && MOS_SCROLL_BENCHMARK
extension ScrollPoster {
    var benchmarkDisplayID: CGDirectDisplayID? {
        (clock as? DisplayLinkFrameClock)?.benchmarkDisplay ?? FrameClockFactory.benchmarkDisplay(clock)
    }
    var benchmarkRunning: Bool { clock.isRunning }
    var benchmarkClockName: String { clock.kind.rawValue }
    var benchmarkSupportsNormalization: Bool { true }
    var benchmarkSupportsSimTrackpadCompanions: Bool { true }
    func measureBenchmarkSelection() {
        captureConfigSnapshotForTests()
        configureFrameRateForSession()
    }
    func invalidateBenchmarkFrameRate() -> Bool {
        invalidateDisplayLayout()
        return true
    }
    func benchmarkStartKeeper() { startKeeper() }
    func benchmarkStopKeeper() { stopKeeper() }
    func benchmarkUpdateAndStart(event: CGEvent, duration: Double, y: Double, x: Double, speed: Double, targetPID: pid_t) {
        update(event: event, duration: duration, y: y, x: x, speed: speed, targetPID: targetPID).tryStart()
    }
    func benchmarkDrainOutputs() {
        var drained = false
        dispatchContext.afterPendingAdapterOutput { drained = true }
        let deadline = CACurrentMediaTime() + 1.0
        while !drained && CACurrentMediaTime() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        precondition(drained)
    }
    func benchmarkResetDiagnostics() { dispatchContext.resetDiagnostics() }
    func benchmarkDrops() -> UInt64 {
        let h = dispatchContext.diagnosticsSnapshot()
        return h.droppedFramesByGeneration + h.droppedFramesByTTL + h.updateSnapshotFailures
    }
    func benchmarkRunCoreMicrobench(iterations: Int) -> (sum: Double, normalized: Bool) {
        let timing = FrameTiming(interval: 1.0 / 120.0, enabled: true)
        let trans = timing.fraction(0.115)
        let f = ScrollFilter()
        var acc = ScrollPointAccumulator()
        var cur = 0.0
        var s = 0.0
        var i = 0
        while i < iterations {
            let step = Interpolator.lerp(src: cur, dest: 600.0, trans: trans)
            cur += step
            if cur > 590.0 { cur = 0.0 }
            let sm = f.fill(with: (step, 0.0), timing: timing)
            let q = acc.quantize(sm, for: 1)
            s += q.y
            i += 1
        }
        return (s, true)
    }
    func benchmarkProbeStaleFrameIsolation(event: CGEvent, targetPID: pid_t) -> (leaked: Int, droppedByGen: UInt64) {
        dispatchContext.resetDiagnostics()
        guard let staleCtx = dispatchContext.captureContext(event: event, route: .process, targetPID: targetPID),
              let snap = dispatchContext.preparePostingSnapshot() else { return (0, 0) }
        dispatchContext.advanceGeneration()
        let before = ScrollPipelineBenchmark.outputCount()
        // 同时验证热路径 enqueueBatch (CapturedContext) 与兼容路径 enqueue (PostingSnapshot) 均严格丢弃旧代次帧
        dispatchContext.enqueueBatch(
            staleCtx,
            first: ScrollDispatchContext.FrameRequest(
                y: 12.0, x: 0.0, phaseValues: nil,
                includesGestureCompanions: false, trackpadSender: nil
            ),
            second: nil,
            third: nil
        )
        dispatchContext.enqueue(snap, includesGestureCompanions: false)
        benchmarkDrainOutputs()
        let leaked = ScrollPipelineBenchmark.outputCount() - before
        let genDrops = dispatchContext.diagnosticsSnapshot().droppedFramesByGeneration
        dispatchContext.invalidateAll()
        return (leaked, genDrops)
    }
    func benchmarkProbePostQueueLatency(event: CGEvent, targetPID: pid_t, frames: Int) -> (delivered: Int, drops: UInt64) {
        dispatchContext.resetDiagnostics()
        guard let ctx = dispatchContext.captureContext(event: event, route: .process, targetPID: targetPID) else {
            return (0, 1)
        }
        let before = ScrollPipelineBenchmark.outputCount()
        var i = 0
        while i < frames {
            dispatchContext.enqueueBatch(
                ctx,
                first: ScrollDispatchContext.FrameRequest(
                    y: 4.0,
                    x: 0.0,
                    phaseValues: nil,
                    includesGestureCompanions: false,
                    trackpadSender: nil
                ),
                second: nil,
                third: nil
            )
            i += 1
        }
        benchmarkDrainOutputs()
        let delivered = ScrollPipelineBenchmark.outputCount() - before
        let drops = benchmarkDrops()
        dispatchContext.invalidateAll()
        return (delivered, drops)
    }
}
#endif
