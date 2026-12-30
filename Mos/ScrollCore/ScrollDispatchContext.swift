//
//  ScrollDispatchContext.swift
//  Mos
//
//  Created by Codex on 2026/3/5.
//

import Cocoa
import QuartzCore
import os

final class ScrollDispatchContext {

    static let shared = ScrollDispatchContext()

    /// 平滑帧的投递方式
    enum Route {
        /// 改写原始事件副本, CGEventPostToPid 投递到目标进程
        case process
        /// 交给应用适配器的输出端
        case adapter(ScrollOutputSink)

        var sink: ScrollOutputSink? {
            if case .adapter(let sink) = self { return sink }
            return nil
        }
    }

    struct PostingSnapshot {
        let event: CGEvent
        let targetPID: pid_t
        let generation: UInt64
        let capturedAt: CFTimeInterval
        let route: Route
    }

    /// 不可变投递上下文: 在 capture 时由主线程生成并随 stateLock 绑定到帧计算,
    /// 确保显示链线程解锁后仍携带与位移/量化严格一致的模板、目标 PID、路由与代次
    struct CapturedContext {
        let template: CGEvent
        let templateRevision: UInt64
        let targetPID: pid_t
        let generation: UInt64
        let capturedAt: CFTimeInterval
        let route: Route
    }

    /// 轻量值类型帧载荷: 帧时钟线程在无锁/短锁下构造, 将 CGEvent 拷贝与字段编码移出显示链线程
    struct FrameRequest {
        let y: Double
        let x: Double
        let phaseValues: (scroll: Double, momentum: Double)?
        let includesGestureCompanions: Bool
        let trackpadSender: Int64?
        var alignHorizontalWheel = false
    }

    private struct SnapshotState {
        var eventTemplate: CGEvent?
        var templateRevision: UInt64 = 0
        var targetPID: pid_t = 0
        var generation: UInt64 = 0
        var updatedAt: CFTimeInterval = 0.0
        var route: Route = .process
        /// 最近一次适配器会话的输出端, 会话上下文清理后仍保留, 用于结束其进行中的手势
        var lastSink: ScrollOutputSink?
        var mayHaveGestureSeries = false
    }

    private var state = SnapshotState()
    private var lock = os_unfair_lock_s()
    private let postQueue = DispatchQueue(label: "me.caldis.mos.scrollposter.post", qos: .userInteractive)
    // 以下状态仅在串行 postQueue (或单测同步模式) 内访问, 无需加锁
    private var cachedTemplateRevision: UInt64 = 0
    private var workingEvent: CGEvent?
    private var workingEventHasPhase = false
    private var workingEventHasDevice = false
    private var workingEventAlignedHorizontal = false
    // The active series belongs to the process and sender that received its first companion.
    private var gestureCompanions = TrackpadGestureCompanions()
    private var gestureDestination: (pid: pid_t, sender: Int64)?
    // TTL 仅作为 enqueue 投递时的兜底安全网, 不用于快照创建门控
    // 需覆盖最长惯性减速阶段 (通常 1-3s, 极端 ~5s)
#if DEBUG
    var eventTTL: CFTimeInterval = 5.0
    var nowProviderForTests: (() -> CFTimeInterval)?
    var deliveryInterceptorForTests: ((CGEvent, pid_t, Bool) -> Void)?
    var synchronousDeliveryForTests = false
#else
    private let eventTTL: CFTimeInterval = 5.0
#endif

#if DEBUG
    private var postedFrames: UInt64 = 0
    private var droppedFramesByGeneration: UInt64 = 0
    private var droppedFramesByTTL: UInt64 = 0
    private var skippedSyntheticEvents: UInt64 = 0
    private var updateSnapshotFailures: UInt64 = 0
#endif

#if DEBUG
    init() {}
#else
    private init() {}
#endif

    @discardableResult
    func capture(event: CGEvent, route: Route = .process, targetPID: pid_t? = nil) -> Bool {
        captureContext(event: event, route: route, targetPID: targetPID) != nil
    }

    func captureContext(event: CGEvent, route: Route = .process, targetPID: pid_t? = nil) -> CapturedContext? {
        guard let template = event.copy() else {
#if DEBUG
            os_unfair_lock_lock(&lock)
            updateSnapshotFailures &+= 1
            os_unfair_lock_unlock(&lock)
#endif
            return nil
        }
        // 进程路由从模板复制出平滑帧并经 CGEventPostToPid 投递, 先确保模板带上合成标记
        if case .process = route {
            ScrollUtils.shared.adoptSyntheticSmoothTemplate(template)
        }
        // session 层事件的目标 pid 为前台应用, 适配器路由由调用方传入
        let pid = targetPID ?? pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        let capturedAt = currentTime()
        os_unfair_lock_lock(&lock)
        state.eventTemplate = template
        state.templateRevision &+= 1
        state.targetPID = pid
        state.updatedAt = capturedAt
        state.route = route
        if let sink = route.sink { state.lastSink = sink }
        let context = CapturedContext(
            template: template,
            templateRevision: state.templateRevision,
            targetPID: pid,
            generation: state.generation,
            capturedAt: capturedAt,
            route: route
        )
        os_unfair_lock_unlock(&lock)
        return context
    }

    func currentContext() -> CapturedContext? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard state.targetPID != 0, let template = state.eventTemplate else { return nil }
        return CapturedContext(
            template: template,
            templateRevision: state.templateRevision,
            targetPID: state.targetPID,
            generation: state.generation,
            capturedAt: state.updatedAt,
            route: state.route
        )
    }

    func advanceGeneration() {
        os_unfair_lock_lock(&lock)
        state.generation &+= 1
        let shouldCancelSync = cancelGestureSeriesLocked()
        os_unfair_lock_unlock(&lock)
#if DEBUG
        if shouldCancelSync { cancelGestureSeries() }
#else
        _ = shouldCancelSync
#endif
    }

    func clearContext() {
        os_unfair_lock_lock(&lock)
        state.eventTemplate = nil
        state.targetPID = 0
        state.updatedAt = 0.0
        os_unfair_lock_unlock(&lock)
    }

    func invalidateAll() {
        os_unfair_lock_lock(&lock)
        state.generation &+= 1
        let shouldCancelSync = cancelGestureSeriesLocked()
        state.eventTemplate = nil
        state.targetPID = 0
        state.updatedAt = 0.0
        os_unfair_lock_unlock(&lock)
#if DEBUG
        if shouldCancelSync { cancelGestureSeries() }
#else
        _ = shouldCancelSync
#endif
    }

    func preparePostingSnapshot() -> PostingSnapshot? {
        os_unfair_lock_lock(&lock)
        guard state.targetPID != 0,
              let eventClone = state.eventTemplate?.copy() else {
            os_unfair_lock_unlock(&lock)
            return nil
        }
        let snapshot = PostingSnapshot(event: eventClone, targetPID: state.targetPID, generation: state.generation, capturedAt: state.updatedAt, route: state.route)
        os_unfair_lock_unlock(&lock)
        return snapshot
    }

    @inline(__always)
    private func currentTime() -> CFTimeInterval {
#if DEBUG
        return nowProviderForTests?() ?? CACurrentMediaTime()
#else
        return CACurrentMediaTime()
#endif
    }

    @inline(__always)
    private func postEvent(_ event: CGEvent, to pid: pid_t, isCompanion: Bool) {
#if DEBUG && MOS_SCROLL_BENCHMARK
        ScrollPipelineBenchmark.recordOutput(event, targetPID: pid, isCompanion: isCompanion)
#elseif DEBUG
        if let interceptor = deliveryInterceptorForTests {
            interceptor(event, pid, isCompanion)
            return
        }
        event.postToPid(pid)
#else
        event.postToPid(pid)
#endif
    }

    private func deliverSnapshot(_ snapshot: PostingSnapshot, includesGestureCompanions: Bool) {
        guard isDeliverable(snapshot, mayBeginGestureSeries: includesGestureCompanions) else { return }
        if includesGestureCompanions {
            postGestureCompanions(for: snapshot)
        } else {
            cancelGestureSeries()
        }
        // 使用 CGEventPostToPid 直接投递到目标进程:
        // 1. 不依赖 proxy → 无生命周期崩溃 (issue #868)
        // 2. 不经过 session event tap 链路重新路由 → 动量阶段光标移动不会
        //    将滚动事件"带到"其他应用, 始终送达原始滚动目标进程
        // 3. 进程内通过 event.location 做窗口级 hit-testing, 路由到正确窗口
        // 合成事件标记 (eventSourceUserData) 作为防御性旁路保留
        postEvent(snapshot.event, to: snapshot.targetPID, isCompanion: false)
        if ScrollMonitorTrace.isRecording {
            ScrollMonitorTrace.shared.recordPosted(snapshot.event, to: .process(Int64(snapshot.targetPID)))
        }
        recordPostedFrame()
    }

    func enqueue(_ snapshot: PostingSnapshot, includesGestureCompanions: Bool = false) {
#if DEBUG
        if synchronousDeliveryForTests {
            deliverSnapshot(snapshot, includesGestureCompanions: includesGestureCompanions)
            return
        }
#endif
        postQueue.async { [self] in
            self.deliverSnapshot(snapshot, includesGestureCompanions: includesGestureCompanions)
        }
    }

    /// 热路径帧入队 (单帧便捷入口, 兼容基准与测试调用)
    func enqueueFrame(_ request: FrameRequest) {
        guard let context = currentContext() else { return }
        enqueueBatch(context, first: request, second: nil, third: nil)
    }

    /// 热路径原子批次入队: 使用计算时绑定的不可变 CapturedContext (杜绝解锁后跨 PID 串帧),
    /// 整个 1-3 帧批次通过单次 postQueue.async 顺序投递 (消除阶段帧与位移帧跨线程交错),
    /// 并在串行 postQueue 上按 templateRevision 复用可写 CGEvent
    func enqueueBatch(_ context: CapturedContext, first: FrameRequest, second: FrameRequest?, third: FrameRequest?) {
        guard context.targetPID != 0 else { return }
#if DEBUG
        if synchronousDeliveryForTests {
            deliverFrame(context: context, request: first)
            if let f2 = second { deliverFrame(context: context, request: f2) }
            if let f3 = third { deliverFrame(context: context, request: f3) }
            return
        }
#endif
#if DEBUG && MOS_SCROLL_BENCHMARK
        let enqueuedAt = CACurrentMediaTime()
        postQueue.async { [self] in
            ScrollPipelineBenchmark.recordQueueDelay(CACurrentMediaTime() - enqueuedAt)
            self.deliverFrame(context: context, request: first)
            if let f2 = second { self.deliverFrame(context: context, request: f2) }
            if let f3 = third { self.deliverFrame(context: context, request: f3) }
        }
#else
        postQueue.async { [self] in
            self.deliverFrame(context: context, request: first)
            if let f2 = second { self.deliverFrame(context: context, request: f2) }
            if let f3 = third { self.deliverFrame(context: context, request: f3) }
        }
#endif
    }

    private func deliverFrame(context: CapturedContext, request: FrameRequest) {
        let includesCompanions = request.includesGestureCompanions
        guard isDeliverable(generation: context.generation, capturedAt: context.capturedAt,
                            mayBeginGestureSeries: includesCompanions) else { return }
        if let sink = context.route.sink {
            cancelGestureSeries()
            sink.frame(y: request.y, x: request.x, at: context.template.location)
            recordPostedFrame()
            return
        }
        let hasPhase = request.phaseValues != nil
        let hasDevice = request.trackpadSender != nil
        let alignHorizontal = request.alignHorizontalWheel
        let event: CGEvent
        if cachedTemplateRevision == context.templateRevision,
           workingEventHasPhase == hasPhase,
           workingEventHasDevice == hasDevice,
           workingEventAlignedHorizontal == alignHorizontal,
           let reusable = workingEvent {
            event = reusable
        } else {
            guard let cloned = context.template.copy() else { return }
            cloned.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
            ScrollUtils.shared.markSyntheticSmoothEvent(cloned)
            workingEvent = cloned
            cachedTemplateRevision = context.templateRevision
            workingEventHasPhase = hasPhase
            workingEventHasDevice = hasDevice
            workingEventAlignedHorizontal = alignHorizontal
            event = cloned
        }
        if let phase = request.phaseValues {
            event.setDoubleValueField(.scrollWheelEventScrollPhase, value: phase.scroll)
            event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: phase.momentum)
        }
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: request.y)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: request.x)
        if alignHorizontal {
            Self.alignHorizontalWheelFields(event)
        }
        if let sender = request.trackpadSender {
            TrackpadEventField.setDeviceFields(
                event, sender: sender,
                y: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                x: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            )
        }
        if includesCompanions {
            postGestureCompanions(for: event, pid: context.targetPID)
        } else {
            cancelGestureSeries()
        }
        postEvent(event, to: context.targetPID, isCompanion: false)
        if ScrollMonitorTrace.isRecording {
            ScrollMonitorTrace.shared.recordPosted(event, to: .process(Int64(context.targetPID)))
        }
        recordPostedFrame()
    }

    // Clients reading deltaX/Y must see the same direction and distance as
    // scrollingDeltaX/Y. Derive legacy fields from each quantized pixel frame.
    private static func alignHorizontalWheelFields(_ event: CGEvent) {
        let points = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let lines = points / 10
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lines == 0 ? points.signum() : lines)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(points) / 10)
        // Quartz rewrites the pixel field when the integer line field changes.
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: points)
    }

    private func postGestureCompanions(for snapshot: PostingSnapshot) {
        postGestureCompanions(for: snapshot.event, pid: snapshot.targetPID)
    }

    private func postGestureCompanions(for scrollEvent: CGEvent, pid: pid_t) {
        let sender = scrollEvent.getIntegerValueField(TrackpadEventField.sender)
        if let destination = gestureDestination, destination.pid != pid || destination.sender != sender {
            cancelGestureSeries()
        }
        for event in gestureCompanions.events(for: scrollEvent) {
            postEvent(event, to: pid, isCompanion: true)
        }
        gestureDestination = gestureCompanions.isActive ? (pid, sender) : nil
    }

    private func cancelGestureSeries() {
        guard let destination = gestureDestination else { return }
        gestureDestination = nil
        for event in gestureCompanions.cancel() {
            postEvent(event, to: destination.pid, isCompanion: true)
        }
    }

    @discardableResult
    private func cancelGestureSeriesLocked() -> Bool {
        guard state.mayHaveGestureSeries else { return false }
        state.mayHaveGestureSeries = false
#if DEBUG
        if synchronousDeliveryForTests { return true }
#endif
        postQueue.async { [self] in self.cancelGestureSeries() }
        return false
    }

    /// 适配器路由的一帧位移。与 enqueue 使用同一队列与同一套代次/TTL 校验, 保证帧顺序
    func enqueueAdapterFrame(_ snapshot: PostingSnapshot, sink: ScrollOutputSink, y: Double, x: Double) {
#if DEBUG
        if synchronousDeliveryForTests {
            guard isDeliverable(snapshot) else { return }
            cancelGestureSeries()
            sink.frame(y: y, x: x, at: snapshot.event.location)
            recordPostedFrame()
            return
        }
#endif
        postQueue.async { [self] in
            guard self.isDeliverable(snapshot) else { return }
            self.cancelGestureSeries()
            sink.frame(y: y, x: x, at: snapshot.event.location)
            self.recordPostedFrame()
        }
    }

    /// 结束最近一次适配器会话的进行中手势。会话结束时代次已经推进, 因此不做代次校验;
    /// 从未使用适配器路由时不入队。
    /// 当前会话为适配器路由时再推进一次代次: 显示链路停止时仍在执行的回调可能已用推进后的代次准备了帧,
    /// 这类帧排在结束请求之后, 会重新打开手势。当前会话已是进程路由时不改代次 (保留其收尾帧), 并释放 lastSink
    func enqueueAdapterEnd() {
        os_unfair_lock_lock(&lock)
        let sink = state.lastSink
        let location = state.eventTemplate?.location
        if state.route.sink != nil {
            state.generation &+= 1
        } else {
            state.lastSink = nil
        }
        os_unfair_lock_unlock(&lock)
        guard let sink = sink else { return }
        postQueue.async {
            sink.end(at: location ?? CGEvent(source: nil)?.location ?? .zero)
        }
    }

    func afterPendingAdapterOutput(_ completion: @escaping () -> Void) {
        postQueue.async {
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// 代次与 TTL 校验, 进程路由与适配器路由共用
    private func isDeliverable(_ snapshot: PostingSnapshot, mayBeginGestureSeries: Bool = false) -> Bool {
        isDeliverable(generation: snapshot.generation, capturedAt: snapshot.capturedAt,
                      mayBeginGestureSeries: mayBeginGestureSeries)
    }

    private func isDeliverable(generation: UInt64, capturedAt: CFTimeInterval, mayBeginGestureSeries: Bool) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let validGeneration = generation == state.generation
        let validTTL = currentTime() - capturedAt <= eventTTL
        if validGeneration && validTTL && mayBeginGestureSeries { state.mayHaveGestureSeries = true }
#if DEBUG
        if !validGeneration {
            droppedFramesByGeneration &+= 1
        } else if !validTTL {
            droppedFramesByTTL &+= 1
        }
#endif
        return validGeneration && validTTL
    }

    private func recordPostedFrame() {
#if DEBUG && !MOS_SCROLL_BENCHMARK
        os_unfair_lock_lock(&lock)
        postedFrames &+= 1
        os_unfair_lock_unlock(&lock)
#endif
    }

#if DEBUG
    func recordSkippedSyntheticEvent() {
        os_unfair_lock_lock(&lock)
        skippedSyntheticEvents &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func diagnosticsSnapshot() -> (postedFrames: UInt64, droppedFramesByGeneration: UInt64, droppedFramesByTTL: UInt64, skippedSyntheticEvents: UInt64, updateSnapshotFailures: UInt64) {
        os_unfair_lock_lock(&lock)
        let snapshot = (
            postedFrames: postedFrames,
            droppedFramesByGeneration: droppedFramesByGeneration,
            droppedFramesByTTL: droppedFramesByTTL,
            skippedSyntheticEvents: skippedSyntheticEvents,
            updateSnapshotFailures: updateSnapshotFailures
        )
        os_unfair_lock_unlock(&lock)
        return snapshot
    }

    func resetDiagnostics() {
        os_unfair_lock_lock(&lock)
        postedFrames = 0
        droppedFramesByGeneration = 0
        droppedFramesByTTL = 0
        skippedSyntheticEvents = 0
        updateSnapshotFailures = 0
        os_unfair_lock_unlock(&lock)
    }
#endif
}
