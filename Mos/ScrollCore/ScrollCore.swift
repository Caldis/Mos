//
//  ScrollCore.swift
//  Mos
//  滚动事件截取与插值计算核心类
//  Created by Caldis on 2017/1/14.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

/// 滚动事件的来源层级与平滑帧的投递方式
enum ScrollRoute {
    /// Annotated Session tap 捕获, 平滑帧 CGEventPostToPid 投递到事件目标进程
    case standard
    case nativeSession(NSRunningApplication)
    /// 应用适配器在 session 层捕获, 平滑帧交给适配器的输出端
    case adapter(ScrollAdapterRoute)
}

class ScrollCore: ScrollActionPort {

    // 单例
    static let shared = ScrollCore()
    init() { NSLog("Module initialized: ScrollCore") }
    
    // 执行状态
    var isActive = false
    // 热键数据
    var dashScroll = false
    var dashAmplification = 1.0
    private var suppressPosterShiftingSync = false
    var toggleScroll = false {
        didSet {
            guard !suppressPosterShiftingSync else { return }
            activeScrollPoster.updateShifting(enable: toggleScroll)
        }
    }
    var blockSmooth = false
    // 滚动热键的按下状态 (CGEventTap 与 Logi HID++ 合并视图; 直接写 false 时同步清零底层状态)
    private var isSyncingKeyHeld = false
    var dashKeyHeld = false {
        didSet {
            guard !dashKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsDashKey(application: application))
            hidDashHeldKeys.removeAll()
        }
    }
    var toggleKeyHeld = false {
        didSet {
            guard !toggleKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsToggleKey(application: application))
            hidToggleHeldKeys.removeAll()
        }
    }
    var blockKeyHeld = false {
        didSet {
            guard !blockKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsBlockKey(application: application))
            hidBlockHeldKeys.removeAll()
        }
    }
    // Raw CGEventTap held inputs, separated from per-app role resolution so holding a trigger
    // across app boundaries preserves the active hold when returning to a matching app.
    private static let trackedModifierMasks: CGEventFlags = [
        .maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn
    ]
    private var heldCGModifierFlags: CGEventFlags = []
    private var deferredCGModifierFlags: CGEventFlags = []
    private var heldCGKeys: Set<UInt16> = []
    private var heldCGMouseButtons: Set<UInt16> = []
    private var mosDashActionCount = 0
    private var mosToggleActionCount = 0
    private var mosBlockActionCount = 0
    // Test seams for live OS state reads during scroll-time hotkey reconciliation.
    var activeVirtualModifierFlagsProvider: () -> UInt64 = { InputProcessor.shared.activeModifierFlags }
    var keyStateProvider: (UInt16) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
#if DEBUG
    var scrollPosterForTests: ScrollPoster?
    @inline(__always)
    private var activeScrollPoster: ScrollPoster { scrollPosterForTests ?? ScrollPoster.shared }
#else
    @inline(__always)
    private var activeScrollPoster: ScrollPoster { ScrollPoster.shared }
#endif
    // 例外应用数据
    var application: Application?
    private var lastScrollTargetRunningApplication: NSRunningApplication?
    private var optionsObserverInstalled = false
    private var nonModifierHotkeyCacheDirty = true
    private var cachedNonModifierKeyHotkeys: Set<UInt16> = []
    private var cachedNonModifierMouseHotkeys: Set<UInt16> = []
    private var retainsTrackpadIdentity = false
    private lazy var observeScrollOptions: Void = {
        optionsObserverInstalled = true
        Options.shared.observe([.scroll, .application]) { [weak self] _ in
            self?.nonModifierHotkeyCacheDirty = true
            self?.syncTrackpadIdentity()
            self?.reconcileHotkeyStatesAfterOptionsChange()
        }
    }()
    // 拦截层
    var scrollEventInterceptor: Interceptor?
    var hotkeyEventInterceptor: Interceptor?
    var mouseEventInterceptor: Interceptor?
    // 拦截掩码
    let scrollEventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
    let hotkeyEventMask: CGEventMask = {
        let flagsChanged = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let keyDown = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let keyUp = CGEventMask(1 << CGEventType.keyUp.rawValue)
        let otherMouseDown = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        let otherMouseUp = CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
        return flagsChanged | keyDown | keyUp | otherMouseDown | otherMouseUp
    }()
    let mouseLeftEventMask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
    
    // MARK: - 滚动事件处理
    let scrollEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        _ = refcon
        // Tap 被系统禁用或重启边界时，强制清理 poster 上下文并失效历史异步帧
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            ScrollPoster.shared.stop(.TrackingEnd)
            return Unmanaged.passUnretained(event)
        }
        if type != .scrollWheel {
            return Unmanaged.passUnretained(event)
        }
        // 跳过 Mos 自己合成的平滑事件，避免重复进入平滑管线
        if let synthetic = ScrollUtils.shared.syntheticWheel(event) {
            // Session consumers have already seen these frames. Stop them here
            // even if the overlay closed between taps and exposed another app.
            if synthetic == .session { return nil }
#if DEBUG
            ScrollPoster.shared.recordSkippedSyntheticEvent()
#endif
            return Unmanaged.passUnretained(event)
        }
        let center = ScrollAdapterCenter.shared
        if center.didHandleInSession(event) {
            return Unmanaged.passUnretained(event)
        }
        let scene = ScrollSceneRouter.action(for: event)
        center.prepareStandardScroll(event, scene: scene)
        return ScrollCore.shared.handleScroll(event, route: .standard, scene: scene)
    }

    /// 鼠标滚轮的翻转与平滑决策。返回 nil 表示原始事件已被平滑管线接管
    func handleScroll(_ event: CGEvent, route: ScrollRoute, scene: ScrollSceneAction = .standard) -> Unmanaged<CGEvent>? {
        let isMonitoring = ScrollMonitorTrace.isRecording
            && ScrollMonitorTrace.shared.recordCapture(event, route: route)
        // 滚动事件
        let scrollEvent = ScrollEvent(with: event)
        let hasVerticalDelta = scrollEvent.Y.valid && scrollEvent.Y.usableValue != 0.0
        let hasHorizontalDelta = scrollEvent.X.valid && scrollEvent.X.usableValue != 0.0
        if hasVerticalDelta || hasHorizontalDelta {
            // 只有真实滚动才会取消 tap replay, 同时触发丢失 mouseUp 的轻量兜底释放。
            InputProcessor.shared.markMosScrollActionSessionsUsedForScroll()
            InputProcessor.shared.releaseMosScrollMouseSessionsIfPhysicalButtonsAreUp()
        }
        // 不处理触控板
        // 无法区分黑苹果, 因为黑苹果的触控板驱动直接模拟鼠标输入
        // 无法区分 Magic Mouse, 因为其滚动特征与内置的 Trackpad 一致
        if scrollEvent.isTrackpad() {
            if isMonitoring {
                recordScrollDecision(.passthroughTrackpad, event: event, targetApplication: nil, route: route)
            }
            return Unmanaged.passUnretained(event)
        }
        // 当事件来自远程桌面，且其发送的事件 isContinuous=1.0，此时跳过本地平滑
        if ScrollUtils.shared.isRemoteSmoothedEvent(event) {
            if isMonitoring {
                recordScrollDecision(.passthroughRemoteSmoothed, event: event, targetApplication: nil, route: route)
            }
            return Unmanaged.passUnretained(event)
        }
        // Application Switcher (Cmd+Tab) captures scroll events on Dock's private CGS connection;
        // posting via CGEventPostToPid bypasses that capture and scrolls the window behind it.
        let globalNative = scene == .globalNative
        // An ambiguous region has no trusted early target. Late reversal would
        // give the global monitor and the receiving window opposite directions.
        let nativeFallback: Bool
        if case .standard = route {
            nativeFallback = scene == .underlyingNative || scene == .ownerAdapter
        } else {
            nativeFallback = false
        }
        if globalNative || nativeFallback {
            if globalNative && !Options.shared.application.allowlist && Options.shared.scroll.reverse {
                if hasVerticalDelta && Options.shared.scroll.reverseVertical {
                    ScrollEvent.reverseY(scrollEvent)
                }
                if hasHorizontalDelta && Options.shared.scroll.reverseHorizontal {
                    ScrollEvent.reverseX(scrollEvent)
                }
            }
            if isMonitoring {
                recordScrollDecision(globalNative ? .passthroughApplicationSwitcher : .passthroughScene,
                                     event: event, targetApplication: nil, route: route)
            }
            return Unmanaged.passUnretained(event)
        }
        // 当鼠标输入, 根据需要执行翻转方向/平滑滚动
        // 获取事件目标: session 层事件的目标 pid 为前台应用, 适配器路由直接使用适配器给出的应用
        let targetRunningApplication: NSRunningApplication?
        let adapterSink: ScrollOutputSink?
        var nativeSession = false
        switch route {
        case .standard:
            targetRunningApplication = ScrollUtils.shared.getRunningApplication(from: event)
            adapterSink = nil
        case .nativeSession(let target):
            nativeSession = true
            targetRunningApplication = target
            adapterSink = nil
        case .adapter(let adapterRoute):
            targetRunningApplication = adapterRoute.application
            adapterSink = adapterRoute.sink
        }
        // 获取列表中应用程序的列外设置信息
        let previousApplication = application
        lastScrollTargetRunningApplication = targetRunningApplication
        application = ScrollUtils.shared.getTargetApplication(from: targetRunningApplication)
        let targetAppChanged = application != previousApplication
        reconcileHotkeyStatesForScroll(
            event: event,
            application: application,
            syncPosterShifting: !targetAppChanged
        )
        // 平滑/翻转
        var enableSmooth = false,
            enableSmoothVertical = false,
            enableSmoothHorizontal = false,
            enableReverseVertical = false,
            enableReverseHorizontal = false
        var step = Options.shared.scroll.step,
            speed = Options.shared.scroll.speed,
            duration = Options.shared.scroll.durationTransition
        if let targetApplication = application {
            if targetApplication.appliesScroll(allowlistEnabled: Options.shared.application.allowlist) {
                enableSmooth = targetApplication.isSmooth(blockSmooth)
                enableSmoothVertical = targetApplication.isSmoothVertical(blockSmooth)
                enableSmoothHorizontal = targetApplication.isSmoothHorizontal(blockSmooth)
                enableReverseVertical = targetApplication.isReverseVertical()
                enableReverseHorizontal = targetApplication.isReverseHorizontal()
                step = targetApplication.getStep()
                speed = targetApplication.getSpeed()
                duration = targetApplication.getDuration()
            }
        } else if !Options.shared.application.allowlist {
            enableSmooth = Options.shared.scroll.smooth && !blockSmooth
            enableSmoothVertical = enableSmooth && Options.shared.scroll.smoothVertical
            enableSmoothHorizontal = enableSmooth && Options.shared.scroll.smoothHorizontal
            let allowReverse = Options.shared.scroll.reverse
            enableReverseVertical = allowReverse && Options.shared.scroll.reverseVertical
            enableReverseHorizontal = allowReverse && Options.shared.scroll.reverseHorizontal
        }
        // Launchpad 激活则强制屏蔽平滑
        let isLaunchpadActive = scene == .standard && ScrollUtils.shared.getLaunchpadActivity(withRunningApplication: targetRunningApplication)
        if isLaunchpadActive || nativeSession {
            enableSmooth = false
            enableSmoothVertical = false
            enableSmoothHorizontal = false
        }
        let willShiftVerticalToHorizontal = toggleScroll && hasVerticalDelta && !hasHorizontalDelta
        let verticalReversePreference = willShiftVerticalToHorizontal ? enableReverseHorizontal : enableReverseVertical
        let reversedVertical = hasVerticalDelta && verticalReversePreference
        let reversedHorizontal = hasHorizontalDelta && enableReverseHorizontal
        if reversedVertical {
            ScrollEvent.reverseY(scrollEvent)
        }
        if reversedHorizontal {
            ScrollEvent.reverseX(scrollEvent)
        }

        let verticalPreference = willShiftVerticalToHorizontal ? enableSmoothHorizontal : enableSmoothVertical
        var shouldSmoothVertical = hasVerticalDelta && verticalPreference
        var shouldSmoothHorizontal = hasHorizontalDelta && enableSmoothHorizontal

        if !enableSmooth {
            shouldSmoothVertical = false
            shouldSmoothHorizontal = false
        }

        var smoothedY = 0.0
        var smoothedX = 0.0

        if shouldSmoothVertical {
            if scrollEvent.Y.usableValue.magnitude < step {
                ScrollEvent.normalizeY(scrollEvent, step)
            }
            smoothedY = scrollEvent.Y.usableValue
        }
        if shouldSmoothHorizontal {
            if scrollEvent.X.usableValue.magnitude < step {
                ScrollEvent.normalizeX(scrollEvent, step)
            }
            smoothedX = scrollEvent.X.usableValue
        }

        let needVerticalPassthrough = hasVerticalDelta && !shouldSmoothVertical
        let needHorizontalPassthrough = hasHorizontalDelta && !shouldSmoothHorizontal
        let needsPassthrough = needVerticalPassthrough || needHorizontalPassthrough
        let shouldSmoothAny = (smoothedY != 0.0) || (smoothedX != 0.0)

        if shouldSmoothAny {
            if targetAppChanged {
                activeScrollPoster.updateShifting(enable: toggleScroll)
            }
            activeScrollPoster.update(
                event: event,
                duration: duration,
                y: smoothedY,
                x: smoothedX,
                speed: speed,
                amplification: dashAmplification,
                route: adapterSink.map { .adapter($0) } ?? .process,
                targetPID: targetRunningApplication?.processIdentifier
            ).tryStart()
        }

        if needsPassthrough {
            if shouldSmoothVertical {
                ScrollEvent.clearY(scrollEvent)
            }
            if shouldSmoothHorizontal {
                ScrollEvent.clearX(scrollEvent)
            }
            if let sink = adapterSink {
                sink.preparePassthrough(event, reversedY: reversedVertical, reversedX: reversedHorizontal,
                                        clearedY: shouldSmoothVertical, clearedX: shouldSmoothHorizontal)
            }
            if isMonitoring {
                let decision: ScrollDiagnosticDecision
                if shouldSmoothAny {
                    decision = .smoothedPartialPassthrough
                } else if scene != .standard {
                    decision = .passthroughScene
                } else if isLaunchpadActive {
                    decision = .passthroughLaunchpad
                } else if reversedVertical || reversedHorizontal {
                    decision = .passthroughReverseOnly
                } else {
                    decision = .passthroughDisabled
                }
                recordScrollDecision(decision, event: event, targetApplication: targetRunningApplication, route: route)
            }
            return Unmanaged.passUnretained(event)
        }

        if shouldSmoothAny && activeScrollPoster.isAvailable {
            if isMonitoring {
                recordScrollDecision(.smoothed, event: event, targetApplication: targetRunningApplication, route: route)
            }
            return nil
        }
        if let sink = adapterSink {
            sink.preparePassthrough(event, reversedY: reversedVertical, reversedX: reversedHorizontal,
                                    clearedY: false, clearedX: false)
        }
        if isMonitoring {
            let decision: ScrollDiagnosticDecision
            if shouldSmoothAny {
                decision = .passthroughPosterUnavailable
            } else if scene != .standard {
                decision = .passthroughScene
            } else if isLaunchpadActive {
                decision = .passthroughLaunchpad
            } else if reversedVertical || reversedHorizontal {
                decision = .passthroughReverseOnly
            } else {
                decision = .passthroughDisabled
            }
            recordScrollDecision(decision, event: event, targetApplication: targetRunningApplication, route: route)
        }
        return Unmanaged.passUnretained(event)
    }

    private func recordScrollDecision(
        _ decision: ScrollDiagnosticDecision,
        event: CGEvent,
        targetApplication: NSRunningApplication?,
        route: ScrollRoute
    ) {
        let isAdapter: Bool
        let pid: pid_t
        switch route {
        case .standard:
            isAdapter = false
            pid = targetApplication?.processIdentifier
                ?? pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        case .nativeSession(let target):
            isAdapter = false
            pid = target.processIdentifier
        case .adapter(let adapterRoute):
            // Session-tap targetPID belongs to the foreground app, not the background adapter window.
            isAdapter = true
            pid = adapterRoute.application.processIdentifier
        }
        ScrollMonitorTrace.shared.recordScrollDecision(decision, targetPID: pid, isAdapterRoute: isAdapter)
    }
    
    private func syncTrackpadIdentity() {
        guard #available(macOS 15.0, *) else { return }
        let options = Options.shared
        let applications = options.application.applications
        let shouldRetain = isActive && (
            (options.scroll.smooth && options.scroll.smoothSimTrackpad)
            || (0..<applications.count).contains { index in
                guard let app = applications.get(by: index), app.scrollMode == .custom else { return false }
                return app.scroll.smooth && app.scroll.smoothSimTrackpad
            }
        )
        guard shouldRetain != retainsTrackpadIdentity else { return }
        retainsTrackpadIdentity = shouldRetain
        let identity = VirtualTrackpadIdentity.shared
        if shouldRetain {
            identity.retain()
        } else {
            ScrollPoster.shared.endTrackpadSenderSession()
            ScrollDispatchContext.shared.afterPendingAdapterOutput { identity.release() }
        }
    }

    // MARK: - HID++ 滚动热键处理

    /// 按 (device, code) 跟踪当前激活滚动热键的 HID++ 持有者集合,
    /// 隔离多设备/接收器多槽位并发按住, 仅在最后一个持有者释放时取消角色.
    private struct HIDScrollHoldKey: Hashable {
        let device: RuntimeDeviceID
        let code: UInt16
    }

    private var hidDashHeldKeys: Set<HIDScrollHoldKey> = []
    private var hidToggleHeldKeys: Set<HIDScrollHoldKey> = []
    private var hidBlockHeldKeys: Set<HIDScrollHoldKey> = []

    /// 显式取消所有 HID++ 滚动热键持有状态 (录制接管 / 权限撤销 / 停用时调用)
    func cancelAllHIDScrollHotkeys() {
        assertMainThread()
        let hadDash = !hidDashHeldKeys.isEmpty
        let hadToggle = !hidToggleHeldKeys.isEmpty
        let hadBlock = !hidBlockHeldKeys.isEmpty
        hidDashHeldKeys.removeAll()
        hidToggleHeldKeys.removeAll()
        hidBlockHeldKeys.removeAll()
        if hadDash { refreshDashState() }
        if hadToggle { refreshToggleState() }
        if hadBlock { refreshBlockState() }
    }

    /// 显式取消指定设备/槽位上的全部 HID++ 滚动热键持有状态 (单槽位断连时调用)
    func cancelHIDScrollHotkeys(forDevice device: RuntimeDeviceID) {
        assertMainThread()
        let hadDash = hidDashHeldKeys.contains(where: { $0.device == device })
        let hadToggle = hidToggleHeldKeys.contains(where: { $0.device == device })
        let hadBlock = hidBlockHeldKeys.contains(where: { $0.device == device })
        if hadDash {
            hidDashHeldKeys = hidDashHeldKeys.filter { $0.device != device }
            refreshDashState()
        }
        if hadToggle {
            hidToggleHeldKeys = hidToggleHeldKeys.filter { $0.device != device }
            refreshToggleState()
        }
        if hadBlock {
            hidBlockHeldKeys = hidBlockHeldKeys.filter { $0.device != device }
            refreshBlockState()
        }
    }

    private func isScrollPolicyActive(for app: Application?) -> Bool {
        let allowlistEnabled = Options.shared.application.allowlist
        if let app {
            return app.appliesScroll(allowlistEnabled: allowlistEnabled)
        }
        return !allowlistEnabled
    }

    func handleMosScrollAction(role: ScrollRole, isDown: Bool) {
        assertMainThread()
        switch role {
        case .dash:
            mosDashActionCount = updatedActionCount(mosDashActionCount, isDown: isDown)
            refreshDashState()
        case .toggle:
            mosToggleActionCount = updatedActionCount(mosToggleActionCount, isDown: isDown)
            refreshToggleState()
        case .block:
            mosBlockActionCount = updatedActionCount(mosBlockActionCount, isDown: isDown)
            refreshBlockState()
        }
    }

    private func updatedActionCount(_ count: Int, isDown: Bool) -> Int {
        if isDown {
            return count + 1
        }
        return max(0, count - 1)
    }

    private func effectiveCGModifierFlags() -> CGEventFlags {
        CGEventFlags(rawValue: heldCGModifierFlags.rawValue & ~deferredCGModifierFlags.rawValue)
    }

    private func isCGHotkeyActive(_ hotkey: ScrollHotkey?, modifiers: CGEventFlags) -> Bool {
        guard let hotkey = hotkey else { return false }
        if hotkey.isModifierKey {
            return modifiers.contains(hotkey.modifierMask)
        }
        switch hotkey.type {
        case .keyboard:
            return heldCGKeys.contains(hotkey.code)
        case .mouse:
            return heldCGMouseButtons.contains(hotkey.code)
        }
    }

    private func refreshDashState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isScrollPolicyActive(for: app) && isCGHotkeyActive(
            ScrollUtils.shared.optionsDashKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || !hidDashHeldKeys.isEmpty
        if dashKeyHeld != newHeld {
            isSyncingKeyHeld = true
            dashKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newDash = newHeld || mosDashActionCount > 0
        if dashScroll != newDash {
            dashScroll = newDash
        }
        let newAmp = newDash ? 5.0 : 1.0
        if dashAmplification != newAmp {
            dashAmplification = newAmp
        }
    }

    private func refreshToggleState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isScrollPolicyActive(for: app) && isCGHotkeyActive(
            ScrollUtils.shared.optionsToggleKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || !hidToggleHeldKeys.isEmpty
        if toggleKeyHeld != newHeld {
            isSyncingKeyHeld = true
            toggleKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newToggle = newHeld || mosToggleActionCount > 0
        if toggleScroll != newToggle {
            toggleScroll = newToggle
        }
    }

    private func refreshBlockState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isScrollPolicyActive(for: app) && isCGHotkeyActive(
            ScrollUtils.shared.optionsBlockKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || !hidBlockHeldKeys.isEmpty
        if blockKeyHeld != newHeld {
            isSyncingKeyHeld = true
            blockKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newBlock = newHeld || mosBlockActionCount > 0
        if blockSmooth != newBlock {
            blockSmooth = newBlock
        }
    }

    private func refreshHotkeyStates(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        refreshDashState(for: targetApplication, useExplicitTarget: useExplicitTarget)
        refreshToggleState(for: targetApplication, useExplicitTarget: useExplicitTarget)
        refreshBlockState(for: targetApplication, useExplicitTarget: useExplicitTarget)
    }

    /// Reconciles CGEventTap hotkey states against the scroll event's live modifier flags and
    /// active non-modifier/mouse holds so dropped or malformed releases cannot latch scroll modes.
    func reconcileHotkeyStatesForScroll(
        event: CGEvent,
        application targetApplication: Application?,
        syncPosterShifting: Bool = true
    ) {
        let rawScrollModifiers = event.flags.intersection(Self.trackedModifierMasks)
        // Clear any deferred modifier once the scroll event flags no longer contain it.
        deferredCGModifierFlags.formIntersection(rawScrollModifiers)

        // Strip modifier bits that only exist due to Mos's own virtual modifier bindings.
        // We compare against heldCGModifierFlags (which skips MosEventMarker.syntheticCustom)
        // instead of CGEventSource.flagsState(.hidSystemState), because ShortcutExecutor.executeCustom
        // posts synthetic flagsChanged via .hidSystemState to .cghidEventTap.
        let activeVirtualModifiers = activeVirtualModifierFlagsProvider()
        let effectiveScrollModifiers: CGEventFlags
        if activeVirtualModifiers != 0 {
            let virtualOnly = activeVirtualModifiers & ~heldCGModifierFlags.rawValue
            effectiveScrollModifiers = CGEventFlags(rawValue: rawScrollModifiers.rawValue & ~virtualOnly)
        } else {
            effectiveScrollModifiers = rawScrollModifiers
        }

        heldCGModifierFlags = CGEventFlags(
            rawValue: effectiveScrollModifiers.rawValue & ~deferredCGModifierFlags.rawValue
        )

        // Live OS release fallback only runs when non-modifier keys or CG mouse buttons are tracked,
        // keeping default modifier hotkeys at zero extra syscalls. Like InputProcessor's CG mouse
        // fallback, this favors immediate lost-release recovery over a millisecond-scale queue race.
        if !heldCGKeys.isEmpty {
            var releasedKeys: [UInt16] = []
            for code in heldCGKeys where !keyStateProvider(code) {
                releasedKeys.append(code)
            }
            for code in releasedKeys {
                heldCGKeys.remove(code)
            }
        }
        if !heldCGMouseButtons.isEmpty {
            let pressedMask = pressedMouseButtonsProvider()
            var releasedButtons: [UInt16] = []
            for button in heldCGMouseButtons where !isCGMouseButtonPressed(button, in: pressedMask) {
                releasedButtons.append(button)
            }
            for button in releasedButtons {
                heldCGMouseButtons.remove(button)
            }
        }

        let previousSuppress = suppressPosterShiftingSync
        if !syncPosterShifting {
            suppressPosterShiftingSync = true
        }
        defer { suppressPosterShiftingSync = previousSuppress }
        refreshHotkeyStates(for: targetApplication, useExplicitTarget: true)
    }

    private func isCGMouseButtonPressed(_ buttonNumber: UInt16, in pressedMask: Int) -> Bool {
        let button = Int(buttonNumber)
        guard button >= 0, button < Int.bitWidth else { return true }
        return (pressedMask & (1 << button)) != 0
    }

    private func clearCGInputs(for hotkey: ScrollHotkey?) {
        guard let hotkey = hotkey else { return }
        if hotkey.isModifierKey {
            heldCGModifierFlags.remove(hotkey.modifierMask)
            deferredCGModifierFlags.remove(hotkey.modifierMask)
        } else if hotkey.type == .keyboard {
            heldCGKeys.remove(hotkey.code)
        } else if hotkey.type == .mouse {
            heldCGMouseButtons.remove(hotkey.code)
        }
    }

    func clearCGHotkeyStates() {
        let hadAny = !heldCGModifierFlags.isEmpty
            || !deferredCGModifierFlags.isEmpty
            || !heldCGKeys.isEmpty
            || !heldCGMouseButtons.isEmpty
        heldCGModifierFlags = []
        deferredCGModifierFlags = []
        heldCGKeys.removeAll(keepingCapacity: true)
        heldCGMouseButtons.removeAll(keepingCapacity: true)
        if hadAny {
            refreshHotkeyStates()
        }
    }

    func installOptionsObserverIfNeeded() {
        _ = observeScrollOptions
    }

    func reconcileHotkeyStatesAfterOptionsChange() {
        refreshCachedTargetApplication()
        refreshHotkeyStates()
    }

    private func refreshCachedTargetApplication() {
        if let runningApp = lastScrollTargetRunningApplication {
            application = ScrollUtils.shared.getTargetApplication(from: runningApp)
            return
        }
        if let existing = application {
            application = Options.shared.application.applications.get(by: existing.path)
        }
    }

    private func rebuildNonModifierHotkeyCache() {
        cachedNonModifierKeyHotkeys.removeAll(keepingCapacity: true)
        cachedNonModifierMouseHotkeys.removeAll(keepingCapacity: true)
        let record: (ScrollHotkey?) -> Void = { hotkey in
            guard let hotkey = hotkey, !hotkey.isModifierKey else { return }
            switch hotkey.type {
            case .keyboard:
                self.cachedNonModifierKeyHotkeys.insert(hotkey.code)
            case .mouse:
                self.cachedNonModifierMouseHotkeys.insert(hotkey.code)
            }
        }
        let global = Options.shared.scroll
        record(global.dash)
        record(global.toggle)
        record(global.block)
        let apps = Options.shared.application.applications
        for index in 0..<apps.count {
            guard let app = apps.get(by: index), app.scrollMode == .custom else { continue }
            let appScroll = app.scroll
            record(appScroll.dash)
            record(appScroll.toggle)
            record(appScroll.block)
        }
        nonModifierHotkeyCacheDirty = false
    }

    private func hasConfiguredNonModifierHotkey(type: EventType, code: UInt16) -> Bool {
        // When Options observer is active (production after enable()), use O(1) cached sets so
        // normal typing keyDown events never scan exception lists.
        if optionsObserverInstalled {
            if nonModifierHotkeyCacheDirty {
                rebuildNonModifierHotkeyCache()
            }
            let cachedMatch = (type == .keyboard)
                ? cachedNonModifierKeyHotkeys.contains(code)
                : cachedNonModifierMouseHotkeys.contains(code)
            if cachedMatch { return true }
            if let currentApp = application, currentApp.scrollMode == .custom {
                let s = currentApp.scroll
                let match: (ScrollHotkey?) -> Bool = { h in
                    guard let h = h, !h.isModifierKey else { return false }
                    return h.type == type && h.code == code
                }
                return match(s.dash) || match(s.toggle) || match(s.block)
            }
            return false
        }

        let matches: (ScrollHotkey?) -> Bool = { hotkey in
            guard let hotkey = hotkey, !hotkey.isModifierKey else { return false }
            return hotkey.type == type && hotkey.code == code
        }
        let global = Options.shared.scroll
        if matches(global.dash) || matches(global.toggle) || matches(global.block) {
            return true
        }
        if let currentApp = application, currentApp.scrollMode == .custom {
            let appScroll = currentApp.scroll
            if matches(appScroll.dash) || matches(appScroll.toggle) || matches(appScroll.block) {
                return true
            }
        }
        let apps = Options.shared.application.applications
        for index in 0..<apps.count {
            guard let app = apps.get(by: index), app.scrollMode == .custom else { continue }
            let appScroll = app.scroll
            if matches(appScroll.dash) || matches(appScroll.toggle) || matches(appScroll.block) {
                return true
            }
        }
        return false
    }

    /// 处理来自 Logitech HID++ 的按键事件, 匹配 dash/toggle/block 滚动热键
    @discardableResult
    func handleScrollHotkey(
        code: UInt16,
        isDown: Bool,
        device: RuntimeDeviceID = .unknown
    ) -> Bool {
        assertMainThread()
        let holdKey = HIDScrollHoldKey(device: device, code: code)
        // Key-up: 按 (device, code) 清除持有状态 (不依赖当前 app 配置, 防止焦点切换或多槽位串扰)
        if !isDown {
            var matched = false
            if hidDashHeldKeys.remove(holdKey) != nil {
                refreshDashState()
                matched = true
            }
            if hidToggleHeldKeys.remove(holdKey) != nil {
                refreshToggleState()
                matched = true
            }
            if hidBlockHeldKeys.remove(holdKey) != nil {
                refreshBlockState()
                matched = true
            }
            return matched
        }

        // Key-down: 优先使用 O(1) FrontmostApplicationTracker 快照, 避免热路径同步 IPC;
        // 仅在 tracker 尚未初始化为空快照时回落 NSWorkspace.
        let snapshot = FrontmostApplicationTracker.shared.currentSnapshot
        if !snapshot.isEmpty {
            lastScrollTargetRunningApplication = nil
            application = ApplicationMatcher.match(
                context: snapshot.policyContext,
                in: Options.shared.application.applications
            )
        } else {
            let frontmost = NSWorkspace.shared.frontmostApplication
            lastScrollTargetRunningApplication = frontmost
            application = ScrollUtils.shared.getTargetApplication(from: frontmost)
        }

        // 若当前应用被白名单或 scrollMode == .disabled 排除, 滚动热键不生效, 避免误吞标准按键重放
        guard isScrollPolicyActive(for: application) else {
            return false
        }

        let dashHotkey = ScrollUtils.shared.optionsDashKey(application: application)
        let toggleHotkey = ScrollUtils.shared.optionsToggleKey(application: application)
        let blockHotkey = ScrollUtils.shared.optionsBlockKey(application: application)

        var matched = false

        if let h = dashHotkey, h.type == .mouse, h.code == code {
            hidDashHeldKeys.insert(holdKey)
            refreshDashState()
            matched = true
        }
        if let h = toggleHotkey, h.type == .mouse, h.code == code {
            hidToggleHeldKeys.insert(holdKey)
            refreshToggleState()
            matched = true
        }
        if let h = blockHotkey, h.type == .mouse, h.code == code {
            hidBlockHeldKeys.insert(holdKey)
            refreshBlockState()
            matched = true
        }

        return matched
    }

    // MARK: - 热键事件处理 (CGEventTap)
    let hotkeyEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        _ = proxy
        _ = refcon
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            ScrollCore.shared.clearCGHotkeyStates()
            return nil
        }
        // 跳过 Mos 合成事件, 避免 executeCustom 的 flagsChanged 误触发 dash/toggle/block
        if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
            return nil  // listenOnly tap 返回值无影响
        }
        return ScrollCore.shared.handleHotkeyCGEvent(type: type, event: event)
    }

    func handleHotkeyCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.keyCode
        let mouseButton = UInt16(event.getIntegerValueField(.mouseEventButtonNumber))

        let isKeyDown = (type == .keyDown || type == .otherMouseDown)
        let isFlagsChanged = (type == .flagsChanged)
        let modifierKeyMask = isFlagsChanged ? KeyCode.getKeyMask(keyCode) : []
        let isModifierPress = isFlagsChanged && !modifierKeyMask.isEmpty && event.flags.contains(modifierKeyMask)

        // 1. Always process releases first regardless of current app config or button-binding deferral.
        var changed = false
        if isFlagsChanged {
            let clearedHeld = heldCGModifierFlags.subtracting(event.flags)
            if !clearedHeld.isEmpty {
                heldCGModifierFlags.subtract(clearedHeld)
                changed = true
            }
            let clearedDeferred = deferredCGModifierFlags.subtracting(event.flags)
            if !clearedDeferred.isEmpty {
                deferredCGModifierFlags.subtract(clearedDeferred)
                changed = true
            }
        } else if type == .keyUp {
            if heldCGKeys.remove(keyCode) != nil {
                changed = true
            }
            let releasedModifierMask = KeyCode.getKeyMask(keyCode)
            if !releasedModifierMask.isEmpty && !event.flags.contains(releasedModifierMask) {
                if heldCGModifierFlags.remove(releasedModifierMask) != nil {
                    changed = true
                }
                if deferredCGModifierFlags.remove(releasedModifierMask) != nil {
                    changed = true
                }
            }
        } else if type == .otherMouseUp {
            if heldCGMouseButtons.remove(mouseButton) != nil {
                changed = true
            }
        }

        // 2. Handle press events.
        if isKeyDown || isModifierPress {
            if shouldDeferToMosScrollButtonBinding(event) {
                if isModifierPress {
                    deferredCGModifierFlags.insert(modifierKeyMask)
                    if heldCGModifierFlags.remove(modifierKeyMask) != nil {
                        changed = true
                    }
                }
                if changed { refreshHotkeyStates() }
                return nil
            }

            if isModifierPress {
                if !heldCGModifierFlags.contains(modifierKeyMask) {
                    heldCGModifierFlags.insert(modifierKeyMask)
                    changed = true
                }
            } else if type == .keyDown,
                      !KeyCode.modifierKeys.contains(keyCode),
                      event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if hasConfiguredNonModifierHotkey(type: .keyboard, code: keyCode),
                   heldCGKeys.insert(keyCode).inserted {
                    changed = true
                }
            } else if type == .otherMouseDown {
                if hasConfiguredNonModifierHotkey(type: .mouse, code: mouseButton),
                   heldCGMouseButtons.insert(mouseButton).inserted {
                    changed = true
                }
            }
        }

        if changed {
            refreshHotkeyStates()
        }
        return nil
    }

    private func shouldDeferToMosScrollButtonBinding(_ event: CGEvent) -> Bool {
        guard ButtonUtils.shared.hasMosScrollBindingsInActivePolicy() else {
            return false
        }
        let inputEvent = InputEvent(fromCGEvent: event)
        guard let winner = ButtonUtils.shared.resolveWinningBinding(for: inputEvent) else {
            return false
        }
        return ShortcutExecutor.isMosScrollActionIdentifier(winner.systemShortcutName)
    }
    
    // MARK: - 鼠标事件处理
    let mouseLeftEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        // 如果点击左键则停止滚动
        ScrollPoster.shared.stop()
        return nil
    }
    
    // MARK: - 事件运行管理
    // 启动
    func enable() {
        // Guard
        if isActive { return }
        isActive = true
        // 启动事件拦截层
        do {
            scrollEventInterceptor = try Interceptor(
                event: scrollEventMask,
                handleBy: scrollEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .defaultTap
            )
            scrollEventInterceptor?.onRestart = {
                ScrollPoster.shared.stop(.TrackingEnd)
            }
            hotkeyEventInterceptor = try Interceptor(
                event: hotkeyEventMask,
                handleBy: hotkeyEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .listenOnly
            )
            hotkeyEventInterceptor?.onRestart = {
                ScrollCore.shared.clearCGHotkeyStates()
            }
            mouseEventInterceptor = try Interceptor(
                event: mouseLeftEventMask,
                handleBy: mouseLeftEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .listenOnly
            )
            // 初始化滚动事件发送器
            ScrollPoster.shared.create()
            ScrollPoster.shared.startKeeper()
            installOptionsObserverIfNeeded()
            syncTrackpadIdentity()
            ApplicationSwitcherMonitor.shared.onActiveChanged = { [weak self] active in
                if active {
                    self?.activeScrollPoster.stop(.TrackingEnd)
                }
            }
            ApplicationSwitcherMonitor.shared.start()
            // 应用滚动适配器: 只在目标应用运行时创建 session 层 tap
            ScrollAdapterCenter.shared.start()
            ScrollSceneCoordinator.shared.start()
        } catch {
            disable()
            print("[ScrollCore] Create Interceptor failure: \(error)")
        }
    }
    // 停止
    func disable() {
        heldCGModifierFlags = []
        deferredCGModifierFlags = []
        heldCGKeys.removeAll(keepingCapacity: true)
        heldCGMouseButtons.removeAll(keepingCapacity: true)
        hidDashHeldKeys.removeAll()
        hidToggleHeldKeys.removeAll()
        hidBlockHeldKeys.removeAll()
        mosDashActionCount = 0
        mosToggleActionCount = 0
        mosBlockActionCount = 0
        lastScrollTargetRunningApplication = nil
        nonModifierHotkeyCacheDirty = true
        refreshHotkeyStates()
        // Guard
        if !isActive {return}
        isActive = false
        ScrollSceneCoordinator.shared.stop()
        ApplicationSwitcherMonitor.shared.onActiveChanged = nil
        ApplicationSwitcherMonitor.shared.stop()
        // 停止滚动事件发送器
        ScrollPoster.shared.stop()
        ScrollPoster.shared.stopKeeper()
        syncTrackpadIdentity()
        // 停止截取事件
        ScrollAdapterCenter.shared.stop()
        scrollEventInterceptor?.stop()
        hotkeyEventInterceptor?.stop()
        mouseEventInterceptor?.stop()
        // 显式释放, 避免旧 tap 残留在对象图中
        scrollEventInterceptor = nil
        hotkeyEventInterceptor = nil
        mouseEventInterceptor = nil
    }
}
