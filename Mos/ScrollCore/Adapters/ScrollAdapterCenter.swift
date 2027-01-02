//
//  ScrollAdapterCenter.swift
//  Mos
//  Shared Session tap for region and application routes
//

import Cocoa

/// Adapters and confirmed regions share one Session tap on the main
/// run loop. The PID here denotes the foreground process, so both routes
/// supply a target from their own window evidence.
final class ScrollAdapterCenter {

    static let shared = ScrollAdapterCenter()

    /// 激活期间刷新窗口缓存与检测光标位置的间隔: 目标应用在前台时用较短间隔, 否则用较长间隔
    let foregroundRefreshInterval: TimeInterval = 0.25
    let backgroundRefreshInterval: TimeInterval = 1.0

    private let sessions = ScrollAdapterSessions()
    private var activeAdapters: [ScrollAdapter] = []
    private var interceptor: Interceptor?
    private var refreshTimer: Timer?
    /// 适配器 tap 已启用且未被系统禁用
    private(set) var isGateOpen = false
    /// 适配器 tap 最近一次处理并放行的事件时间戳; 标准路径据此跳过同一事件, 避免翻转执行两次
    private var lastPassthroughTimestamp: CGEventTimestamp = 0

    private var sessionRoute: ScrollRoute?
    private var usingRegionalOutput = false

    #if DEBUG
    func setPassthroughTimestampForTests(_ timestamp: CGEventTimestamp, armed: Bool) {
        lastPassthroughTimestamp = timestamp
        isArmed = armed
    }
    #endif

    private(set) var isArmed = false

    // MARK: - 生命周期

    func synchronize(_ targets: [ScrollAdapterSessions.Target]) {
        guard let updated = sessions.reconcile(targets) else { return }
        activeAdapters = updated
        updateArming()
    }

    func stop() {
        setSessionRoute(nil)
        lastPassthroughTimestamp = 0
        synchronize([])
    }

    func applicationActivated(_ app: NSRunningApplication) {
        guard isArmed else { return }
        scheduleRefreshTimer()
        if sessions.contains(app) { refreshAndProbeCursor() }
    }

    /// 按前台应用选择刷新间隔; 间隔不变时保留现有定时器
    private func scheduleRefreshTimer() {
        let frontmostIsTarget = NSWorkspace.shared.frontmostApplication.map(sessions.contains) ?? false
        let interval = frontmostIsTarget ? foregroundRefreshInterval : backgroundRefreshInterval
        if let timer = refreshTimer, timer.isValid, timer.timeInterval == interval { return }
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.refreshAndProbeCursor() }
        // 允许系统合并唤醒
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// 根据激活的适配器创建或释放共享 tap 与刷新定时器
    private func updateArming() {
        let armed = !activeAdapters.isEmpty
        isArmed = armed
        if armed {
            scheduleRefreshTimer()
            if interceptor == nil { createInterceptor() }
            refreshAndProbeCursor()
        } else {
            refreshTimer?.invalidate()
            refreshTimer = nil
            guard sessionRoute == nil else { return }
            closeGate()
            interceptor?.stop()
            interceptor = nil
        }
    }

    // MARK: - 闸门

    // A regional session route shares the tap without starting adapter polling.
    func setSessionRoute(_ route: ScrollRoute?) {
        switchRegionalOutput(false)
        let hadTarget = sessionRoute != nil
        sessionRoute = route
        if route != nil {
            if interceptor == nil { createInterceptor() }
            openGate()
        } else if hadTarget {
            if isArmed {
                refreshAndProbeCursor()
            } else {
                closeGate()
                interceptor?.stop()
                interceptor = nil
            }
        }
    }

    // The interpolator carries a residual across consecutive wheels. Keep it
    // with its original surface when the pointer crosses the grid boundary.
    private func switchRegionalOutput(_ enabled: Bool) {
        guard enabled != usingRegionalOutput else { return }
        usingRegionalOutput = enabled
        if ScrollDispatchContext.shared.currentContext() != nil {
            ScrollPoster.shared.stop(.TrackingEnd)
        }
    }

    private func createInterceptor() {
        do {
            let tap = try Interceptor(
                event: ScrollCore.shared.scrollEventMask,
                handleBy: ScrollAdapterCenter.callback,
                listenOn: .cgSessionEventTap,
                placeAt: .headInsertEventTap,
                for: .defaultTap
            )
            tap.onRestart = {
                ScrollPoster.shared.stop(.TrackingEnd)
            }
            // 闸门关闭时 keeper 不应自动恢复 tap
            tap.shouldRestart = { ScrollAdapterCenter.shared.isGateOpen }
            if sessionRoute == nil {
                tap.pause()
            } else {
                isGateOpen = true
            }
            interceptor = tap
        } catch {
            NSLog("ScrollAdapterCenter: create adapter interceptor failure: \(error)")
        }
    }

    private func openGate() {
        guard !isGateOpen, let interceptor = interceptor else { return }
        do {
            try interceptor.start()
            isGateOpen = true
        } catch {
            NSLog("ScrollAdapterCenter: enable adapter interceptor failure: \(error)")
        }
    }

    private func closeGate() {
        guard isGateOpen else { return }
        isGateOpen = false
        interceptor?.pause()
    }

    /// 刷新窗口缓存, 并按当前光标位置开关闸门: 光标进入目标窗口时启用 tap, 离开时禁用
    private func refreshAndProbeCursor() {
        activeAdapters.forEach { $0.refresh() }
        guard let location = CGEvent(source: nil)?.location else { return }
        if sessionRoute != nil || route(at: location) != nil {
            openGate()
        } else {
            closeGate()
        }
    }

    private func route(at location: CGPoint) -> ScrollAdapterRoute? {
        for adapter in activeAdapters {
            if let route = adapter.route(at: location) {
                return route
            }
        }
        return nil
    }

    // MARK: - 热路径

    // A pass-through can reach the annotated tap after the original gate closes.
    // eventSourceUserData can already belong to the originating application.
    @inline(__always)
    func didHandleInSession(_ event: CGEvent) -> Bool {
        guard lastPassthroughTimestamp != 0, event.timestamp == lastPassthroughTimestamp else { return false }
        lastPassthroughTimestamp = 0
        return true
    }

    @inline(__always)
    func prepareStandardScroll(_ event: CGEvent, scene: ScrollSceneAction) {
        guard !isGateOpen else { return }
        if sessionRoute != nil || (scene == .standard && isArmed && route(at: event.location) != nil) {
            openGate()
        }
    }

    private static let callback: CGEventTapCallBack = { (proxy, type, event, refcon) in
        let center = ScrollAdapterCenter.shared
        // Interceptor disables the tap once during creation. Its notification can
        // arrive after activation and must not disarm an already live session.
        if type == .tapDisabledByUserInput, center.isGateOpen, center.interceptor?.isRunning() == true {
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 系统禁用了 tap: 标记闸门关闭, 由标准路径接手, 下一次窗口内滚动重新启用
            ScrollPoster.shared.stop(.TrackingEnd)
            center.closeGate()
            return Unmanaged.passUnretained(event)
        }
        guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }
        if let synthetic = ScrollUtils.shared.syntheticWheel(event) {
            if synthetic == .session && ScrollSceneRouter.action(for: event) != .ownerAdapter { return nil }
            return Unmanaged.passUnretained(event)
        }
        let scene = ScrollSceneRouter.action(for: event)
        center.switchRegionalOutput(scene == .ownerAdapter)
        let route: ScrollRoute
        switch scene {
        case .globalNative:
            return Unmanaged.passUnretained(event)
        case .ownerAdapter, .underlyingNative:
            guard let regional = center.sessionRoute else { return Unmanaged.passUnretained(event) }
            route = regional
        case .standard:
            guard let adapter = center.route(at: event.location) else {
                if center.sessionRoute == nil { center.closeGate() }
                return Unmanaged.passUnretained(event)
            }
            route = .adapter(adapter)
        }
        let result = ScrollCore.shared.handleScroll(event, route: route, scene: scene)
        if result != nil {
            center.lastPassthroughTimestamp = event.timestamp
        }
        return result
    }
}
