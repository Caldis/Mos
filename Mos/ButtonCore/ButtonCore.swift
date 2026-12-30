//
//  ButtonCore.swift
//  Mos
//  鼠标按钮事件截取与处理核心类
//  Created by Claude on 2025/8/10.
//  Copyright © 2025年 Caldis. All rights reserved.
//

import Cocoa

/// Pure value-type interception plan for `ButtonCore`.
/// Keeps the event mask stable whenever active (no dynamic keyboard mask churn)
/// while pausing the `.defaultTap` entirely when zero bindings are enabled across
/// all scopes and no press sessions remain in flight.
struct ButtonInterceptionPlan: Equatable {
    let shouldRunTap: Bool
    let eventMask: CGEventMask

    static func resolve(
        serviceEnabled: Bool,
        hasAnyEnabledBinding: Bool,
        hasPendingSessions: Bool,
        baseMask: CGEventMask
    ) -> ButtonInterceptionPlan {
        let shouldRun = serviceEnabled && (hasAnyEnabledBinding || hasPendingSessions)
        return ButtonInterceptionPlan(
            shouldRunTap: shouldRun,
            eventMask: shouldRun ? baseMask : 0
        )
    }
}

protocol ButtonTapHandle: AnyObject {
    var onRestart: (() -> Void)? { get set }
    func stop()
}

extension Interceptor: ButtonTapHandle {}

class ButtonCore {

    typealias TapFactory = (
        CGEventMask,
        @escaping Interceptor.Handler,
        CGEventTapLocation
    ) throws -> ButtonTapHandle

    // 单例
    static let shared = ButtonCore()

    private let tapFactory: TapFactory
    private let hasEnabledBindingsProvider: () -> Bool
    private let hasPendingSessionsProvider: () -> Bool
    private var tapHandle: ButtonTapHandle?

    // 执行状态 (服务已授权启用; 底层 CGEventTap 按 ButtonInterceptionPlan 按需启停)
    var isActive = false

    // 底层真实 Interceptor 句柄 (非测试工厂下与 tapHandle 相同)
    var dispatchInterceptor: Interceptor? {
        return tapHandle as? Interceptor
    }

    /// 底层 CGEventTap 当前是否已安装运行
    var isTapRunning: Bool {
        return tapHandle != nil
    }

    // 组合的按钮事件掩码
    let otherDown = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
    let keyDown = CGEventMask(1 << CGEventType.keyDown.rawValue)
    let flagsChanged = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
    let otherUp = CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
    let keyUp = CGEventMask(1 << CGEventType.keyUp.rawValue)
    var dispatchEventMask: CGEventMask {
        // Primary mouse buttons are intentionally excluded. Mos does not allow
        // recording an unmodified primary click, and installing a global tap for
        // those events can disturb applications that manage their own drag state.
        return otherDown | otherUp | keyDown | keyUp
    }

    // 在系统处理 Mission Control 等原生鼠标按钮快捷键之前拦截。
    // 未被 Mos 绑定的事件继续向下传递，由系统按原有语义消费。
    let dispatchEventTapLocation = CGEventTapLocation.cgSessionEventTap

    init(
        observeSharedRuntime: Bool = true,
        hasEnabledBindingsProvider: @escaping () -> Bool = { ButtonUtils.shared.hasAnyEnabledBindingAcrossAllScopes },
        hasPendingSessionsProvider: @escaping () -> Bool = { InputProcessor.shared.hasPendingSessions },
        tapFactory: @escaping TapFactory = { mask, handler, location in
            try Interceptor(
                event: mask,
                handleBy: handler,
                listenOn: location,
                placeAt: .tailAppendEventTap,
                for: .defaultTap
            )
        }
    ) {
        self.hasEnabledBindingsProvider = hasEnabledBindingsProvider
        self.hasPendingSessionsProvider = hasPendingSessionsProvider
        self.tapFactory = tapFactory

        if observeSharedRuntime {
            // Ensure ButtonUtils registers its Options observer BEFORE ButtonCore so
            // policy compilation invalidates prior to tap plan reconciliation.
            _ = ButtonUtils.shared
            Options.shared.observe([.buttons, .application]) { [weak self] _ in
                InputProcessor.shared.releaseOrphanedVirtualModifierSessions()
                self?.reconcileTapLifecycle()
            }
            InputProcessor.shared.onPendingSessionsDrained = { [weak self] in
                self?.reconcileTapLifecycle()
            }
        }
        NSLog("Module initialized: ButtonCore")
    }

    // MARK: - 按钮事件处理
    let buttonEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        // Tap 被系统禁用时, 清理活跃绑定状态并直接放行
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
            return Unmanaged.passUnretained(event)
        }
        // 跳过 Mos 合成事件, 避免 executeCustom / systemShortcut / replay 发出的事件被重复处理
        if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
            return Unmanaged.passUnretained(event)
        }

        // O(1) 热路径快放: 无在途按压会话、无虚拟修饰键且当前活跃策略不含匹配域触发器时,
        // 跳过 InputEvent 构造与查表直接放行 (仍严格保证跨应用按住抬起配对与修饰键注入)
        if !InputProcessor.shared.hasPendingSessions && InputProcessor.shared.activeModifierFlags == 0 {
            let policy = ButtonUtils.shared.activePolicy()
            if policy.isPassthrough {
                return Unmanaged.passUnretained(event)
            }
            if (type == .keyDown || type == .keyUp) && !policy.hasKeyboardTriggers {
                return Unmanaged.passUnretained(event)
            }
        }

        // 使用原始 flags 匹配绑定 (不注入虚拟修饰键, 保证匹配准确)
        let mosEvent = InputEvent(fromCGEvent: event)
        let result = InputProcessor.shared.process(mosEvent)
        switch result {
        case .consumed:
            return nil
        case .passthrough:
            // 注入虚拟修饰键 flags 到 passthrough 事件
            // 使长按鼠标侧键(绑定到修饰键) + 键盘/鼠标输入 = 修饰键组合输入
            let activeFlags = InputProcessor.shared.activeModifierFlags
            let supportsVirtualModifiers =
                type == .keyDown ||
                type == .keyUp
            if activeFlags != 0 && supportsVirtualModifiers {
                event.flags = CGEventFlags(rawValue: event.flags.rawValue | activeFlags)
            }
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - 拦截计划对账

    func currentInterceptionPlan() -> ButtonInterceptionPlan {
        return ButtonInterceptionPlan.resolve(
            serviceEnabled: isActive,
            hasAnyEnabledBinding: hasEnabledBindingsProvider(),
            hasPendingSessions: hasPendingSessionsProvider(),
            baseMask: dispatchEventMask
        )
    }

    func reconcileTapLifecycle() {
        assertMainThread()
        let plan = currentInterceptionPlan()
        if plan.shouldRunTap {
            guard tapHandle == nil else { return }
            do {
                let handle = try tapFactory(
                    plan.eventMask,
                    buttonEventCallBack,
                    dispatchEventTapLocation
                )
                handle.onRestart = {
                    InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
                }
                tapHandle = handle
            } catch {
                tapHandle?.stop()
                tapHandle = nil
                NSLog("ButtonCore: Failed to create interceptor: \(error)")
            }
        } else {
            guard let existing = tapHandle else { return }
            existing.stop()
            tapHandle = nil
        }
    }

    // MARK: - 启用和禁用

    // 启用按钮监控
    func enable() {
        isActive = true
        reconcileTapLifecycle()
    }

    // 禁用按钮监控
    func disable() {
        guard isActive || tapHandle != nil else { return }
        NSLog("ButtonCore disabled")
        isActive = false
        tapHandle?.stop()
        tapHandle = nil
        InputProcessor.shared.clearActiveBindings(reason: .cancelPermissionRevoked)
    }

    // 切换状态
    func toggle() {
        isActive ? disable() : enable()
    }
}
