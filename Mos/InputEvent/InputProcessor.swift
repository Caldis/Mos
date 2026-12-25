//
//  InputProcessor.swift
//  Mos
//  统一事件处理器 - 接收 InputEvent, 匹配 ButtonBinding, 执行动作
//  Created by Mos on 2026/3/16.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

// MARK: - InputResult
/// 事件处理结果
enum InputResult: Equatable {
    case consumed     // 事件已处理,不再传递
    case passthrough  // 事件未匹配,继续传递
}

// MARK: - InputProcessor
/// 统一事件处理器
/// 从 ButtonUtils 获取绑定配置, 匹配 InputEvent, 执行 ShortcutExecutor
/// 使用 activeBindings 表跟踪按下中的绑定, 确保 Up 事件与多设备虚拟修饰键正确配对
class InputProcessor: ModifierFlagsProviding {
    static let shared = InputProcessor()
    init() { NSLog("Module initialized: InputProcessor") }

    private static let mosScrollTapReplayMovementTolerance: CGFloat = 8.0
    private static let pendingTriggerClickLimit = 64

    // MARK: - Active Bindings Table
    /// 跟踪当前按下中的 stateful 动作, 按 (runtimeDeviceID, type, code) 隔离多设备与接收器多槽位
    private var activeBindings: [PressSessionKey: ActiveBindingSession] = [:]
    private var consumedTriggerClicks: [NativeMouseClick: UUID] = [:]
    // 只保留两个原生侧键各自最近的释放。切换修饰键或应用后，另一条绑定仍立即生效。
    private var sideReleases: [UInt16: (bindingID: UUID, timestamp: CGEventTimestamp)] = [:]
    /// 跟踪当前按住且已消费的 keyboard trigger 按键, 确保 autorepeat 延续首次仲裁并在 keyUp 正确配对
    private var consumedTriggerKeyDowns: Set<PressSessionKey> = []

    /// 供 ButtonCore 判断是否存在尚未配对释放的在途按压会话
    var hasPendingSessions: Bool {
        return !activeBindings.isEmpty || !consumedTriggerClicks.isEmpty || !consumedTriggerKeyDowns.isEmpty
    }

    /// 在途会话全部清空时回调 (用于空绑定场景释放 ButtonCore tap)
    var onPendingSessionsDrained: (() -> Void)?

    private struct PressSessionKey: Hashable {
        let device: RuntimeDeviceID
        let type: EventType
        let code: UInt16
    }

    private struct NativeMouseClick: Hashable {
        let button: UInt16
        let number: Int64

        var isSideButton: Bool { button == 3 || button == 4 }

        init?(_ event: InputEvent) {
            guard event.type == .mouse, case let .cgEvent(mouseEvent) = event.source else { return nil }
            button = event.code
            // Core Graphics gives matching mouse downs and ups the same event number.
            number = mouseEvent.getIntegerValueField(.mouseEventNumber)
        }
    }

    private struct ActiveBindingSession {
        let action: ResolvedAction
        let mouseSessionID: UUID?
        var mosScrollTapReplay: MosScrollTapReplay?
    }

    private struct MosScrollTapReplay {
        let context: MouseTapReplayContext
        /// 仅 CG 鼠标事件设置。HID++/Logi 按键不可靠更新 NSEvent.pressedMouseButtons,
        /// 不能用 AppKit 的物理按钮位图做兜底释放判断。
        let releaseCheckButtonNumber: Int64?
        var didScroll = false
    }

    private static func virtualModifierKeyCode(for action: ResolvedAction) -> UInt16? {
        guard case let .customKey(code, _) = action,
              KeyCode.modifierKeys.contains(code) else {
            return nil
        }
        return code
    }

    func hasActiveSession(device: RuntimeDeviceID, type: EventType, code: UInt16) -> Bool {
        let key = PressSessionKey(device: device, type: type, code: code)
        return activeBindings[key] != nil || consumedTriggerKeyDowns.contains(key)
    }

    /// 清空所有活跃绑定和虚拟修饰键状态 (禁用/权限丢失/录制接管/tap恢复时调用, 不触发轻点重放)
    func clearActiveBindings(reason: InputReleaseReason = .cancelTapRecovery) {
        assertMainThread()
        let hadPending = hasPendingSessions
        let previousFlags = activeModifierFlags
        let sessions = Array(activeBindings.values)
        activeBindings.removeAll()
        consumedTriggerClicks.removeAll(keepingCapacity: true)
        sideReleases.removeAll(keepingCapacity: true)
        consumedTriggerKeyDowns.removeAll(keepingCapacity: true)

        var lastModifierCode: UInt16?
        for session in sessions where session.action.executionMode == .stateful {
            if let modCode = Self.virtualModifierKeyCode(for: session.action) {
                lastModifierCode = modCode
            } else {
                ShortcutExecutor.shared.execute(
                    action: session.action,
                    phase: .up,
                    mouseSessionID: session.mouseSessionID
                )
            }
        }
        activeModifierFlags = 0
        if let modCode = lastModifierCode, previousFlags != 0 {
            ShortcutExecutor.shared.postVirtualModifierFlagsChanged(keyCode: modCode, flags: 0)
        }
        MouseInteractionSessionController.shared.clearAllSessions()
        MouseInteractionSessionController.shared.refreshMotionTapState()
        _ = reason
        notifyIfDrained(hadPending: hadPending)
    }

    /// 显式取消单个设备上的按压会话 (不会触发 mosScroll 轻点重放)
    @discardableResult
    func cancelSession(
        device: RuntimeDeviceID,
        type: EventType,
        code: UInt16,
        reason: InputReleaseReason
    ) -> Bool {
        assertMainThread()
        let hadPending = hasPendingSessions
        let key = PressSessionKey(device: device, type: type, code: code)
        let removedTrigger = consumedTriggerKeyDowns.remove(key) != nil
        guard let session = activeBindings.removeValue(forKey: key) else {
            notifyIfDrained(hadPending: hadPending)
            return removedTrigger
        }
        release(session, modifiers: nil, releaseEvent: nil, reason: reason)
        notifyIfDrained(hadPending: hadPending)
        return true
    }

    /// 显式取消指定设备/槽位上的全部按压会话 (如接收器单槽位断开)
    func cancelSessions(forDevice device: RuntimeDeviceID, reason: InputReleaseReason) {
        assertMainThread()
        let hadPending = hasPendingSessions
        let previousFlags = activeModifierFlags
        let keys = activeBindings.keys.filter { $0.device == device }
        consumedTriggerKeyDowns = consumedTriggerKeyDowns.filter { $0.device != device }
        guard !keys.isEmpty else {
            notifyIfDrained(hadPending: hadPending)
            return
        }
        var lastModifierCode: UInt16?
        for key in keys {
            guard let session = activeBindings.removeValue(forKey: key) else { continue }
            if let modCode = Self.virtualModifierKeyCode(for: session.action) {
                lastModifierCode = modCode
            } else {
                ShortcutExecutor.shared.execute(
                    action: session.action,
                    phase: .up,
                    mouseSessionID: session.mouseSessionID
                )
            }
        }
        recomputeActiveModifierFlags()
        if let modCode = lastModifierCode, activeModifierFlags != previousFlags {
            ShortcutExecutor.shared.postVirtualModifierFlagsChanged(keyCode: modCode, flags: activeModifierFlags)
        }
        _ = reason
        notifyIfDrained(hadPending: hadPending)
    }

    private func notifyIfDrained(hadPending: Bool) {
        if hadPending && !hasPendingSessions {
            onPendingSessionsDrained?()
        }
    }

    // MARK: - Virtual Modifier Flags
    /// 当前激活的虚拟修饰键 flags (从 activeBindings 中所有自定义修饰键绑定动态派生)
    /// ButtonCore 回调读取此值, 注入到 passthrough 的键盘事件中
    private(set) var activeModifierFlags: UInt64 = 0

    /// 从 activeBindings 表重新计算 activeModifierFlags
    private func recomputeActiveModifierFlags() {
        var flags: UInt64 = 0
        for session in activeBindings.values {
            guard case let .customKey(code, modifiers) = session.action,
                  KeyCode.modifierKeys.contains(code) else { continue }
            flags |= modifiers | KeyCode.getKeyMask(code).rawValue
        }
        activeModifierFlags = flags
        MouseInteractionSessionController.shared.refreshMotionTapState()
    }

    /// 合并当前物理修饰键与虚拟修饰键, 供 synthetic / rewritten 事件复用
    func combinedModifierFlags(physicalModifiers: CGEventFlags? = nil) -> CGEventFlags {
        let physicalFlags = physicalModifiers ?? CGEventSource.flagsState(.combinedSessionState)
        return CGEventFlags(rawValue: physicalFlags.rawValue | activeModifierFlags)
    }

    /// 处理输入事件
    /// - Parameters:
    ///   - event: 统一输入事件
    ///   - preResolvedBinding: 调用方已完成仲裁的获胜绑定 (如 LogiIntegrationBridge), 避免重复查表
    /// - Returns: .consumed 表示事件已处理, .passthrough 表示未匹配
    func process(_ event: InputEvent, preResolvedBinding: ButtonBinding? = nil) -> InputResult {
        assertMainThread()
        let hadPending = hasPendingSessions
        let key = PressSessionKey(device: event.runtimeDeviceID, type: event.type, code: event.code)

        let pendingClick = consumedTriggerClicks.isEmpty ? nil : NativeMouseClick(event)
        if let pendingClick {
            // A new down supersedes a lost up when a producer reuses an event number.
            if let bindingID = consumedTriggerClicks.removeValue(forKey: pendingClick), event.phase == .up {
                if pendingClick.isSideButton, case .cgEvent(let up) = event.source {
                    sideReleases[pendingClick.button] = Options.shared.buttons.debounceMs > 0
                        ? (bindingID, up.timestamp) : nil
                }
                notifyIfDrained(hadPending: hadPending)
                return .consumed
            }
        }

        if event.phase == .up {
            // Up 事件: 按 (runtimeDeviceID, type, code) 查表, 忽略 modifiers (用户可能已松开修饰键或切换应用)
            let matchedTriggerKey = consumedTriggerKeyDowns.remove(key) != nil
            let matchedActive = releaseActiveBinding(for: event)
            notifyIfDrained(hadPending: hadPending)
            return (matchedTriggerKey || matchedActive) ? .consumed : .passthrough
        }

        // Autorepeat keyDown 延续首次按压的仲裁结果, 禁止在跨应用按住期间重新匹配新策略
        if event.isAutorepeat {
            if activeBindings[key] != nil || consumedTriggerKeyDowns.contains(key) {
                return .consumed
            }
            return .passthrough
        }

        // A fresh non-autorepeat keyboard down supersedes any stale trigger entry from a dropped up.
        if event.type == .keyboard {
            consumedTriggerKeyDowns.remove(key)
        }

        // Down 事件: 统一优先级解析唯一获胜绑定 (type + code + modifiers + deviceFilter)
        guard let binding = preResolvedBinding ?? ButtonUtils.shared.resolveWinningBinding(for: event) else {
            notifyIfDrained(hadPending: hadPending)
            return .passthrough
        }
        guard let action = ShortcutExecutor.shared.resolveAction(
                named: binding.systemShortcutName,
                binding: binding
              ) else {
            notifyIfDrained(hadPending: hadPending)
            return .passthrough
        }

        let previousFlags = activeModifierFlags
        let newModCode = action.executionMode == .stateful ? Self.virtualModifierKeyCode(for: action) : nil
        if let existing = activeBindings.removeValue(forKey: key) {
            if let oldModCode = Self.virtualModifierKeyCode(for: existing.action) {
                // Releasing a superseded virtual modifier before running a different action
                // prevents stale modifier flags from leaking into the new action or staying stuck.
                if oldModCode != newModCode {
                    recomputeActiveModifierFlags()
                    if activeModifierFlags != previousFlags {
                        ShortcutExecutor.shared.postVirtualModifierFlagsChanged(
                            keyCode: oldModCode,
                            flags: activeModifierFlags
                        )
                    }
                }
            } else {
                ShortcutExecutor.shared.execute(
                    action: existing.action,
                    phase: .up,
                    mouseSessionID: existing.mouseSessionID,
                    inputModifiers: event.modifiers
                )
            }
        }

        if action.executionMode == .trigger {
            if let click = pendingClick ?? NativeMouseClick(event) {
                // Bound the state when another input tool drops releases.
                if consumedTriggerClicks.count >= Self.pendingTriggerClickLimit {
                    consumedTriggerClicks.removeAll(keepingCapacity: true)
                }
                // 先登记按下，回弹的松开也需要消费，并从最后一次松开重新计时。
                consumedTriggerClicks[click] = binding.id
                if click.isSideButton, let last = sideReleases[click.button],
                   last.bindingID == binding.id, case .cgEvent(let down) = event.source,
                   down.timestamp >= last.timestamp,
                   Double(down.timestamp - last.timestamp) < Options.shared.buttons.debounceMs * 1_000_000 {
                    return .consumed
                }
            } else if event.type == .keyboard {
                if consumedTriggerKeyDowns.count >= Self.pendingTriggerClickLimit {
                    consumedTriggerKeyDowns.removeAll(keepingCapacity: true)
                }
                consumedTriggerKeyDowns.insert(key)
            }
            ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
            return .consumed
        }

        if let modCode = newModCode {
            let flagsBeforeVirtualDown = activeModifierFlags
            activeBindings[key] = ActiveBindingSession(
                action: action,
                mouseSessionID: nil,
                mosScrollTapReplay: nil
            )
            recomputeActiveModifierFlags()
            if activeModifierFlags != flagsBeforeVirtualDown {
                ShortcutExecutor.shared.postVirtualModifierFlagsChanged(keyCode: modCode, flags: activeModifierFlags)
            }
            return .consumed
        }

        let executionResult = ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
        activeBindings[key] = ActiveBindingSession(
            action: action,
            mouseSessionID: executionResult.mouseSessionID,
            mosScrollTapReplay: mosScrollTapReplay(for: action, event: event)
        )
        recomputeActiveModifierFlags()
        return .consumed
    }

    private func releaseActiveBinding(for event: InputEvent) -> Bool {
        let key = PressSessionKey(device: event.runtimeDeviceID, type: event.type, code: event.code)
        if let session = activeBindings.removeValue(forKey: key) {
            release(session, modifiers: event.modifiers, releaseEvent: event, reason: .physicalUp)
            return true
        }
        return false
    }

    private func release(
        _ session: ActiveBindingSession,
        modifiers: CGEventFlags?,
        releaseEvent: InputEvent?,
        reason: InputReleaseReason
    ) {
        if let modCode = Self.virtualModifierKeyCode(for: session.action) {
            let previousFlags = activeModifierFlags
            recomputeActiveModifierFlags()
            if activeModifierFlags != previousFlags {
                ShortcutExecutor.shared.postVirtualModifierFlagsChanged(keyCode: modCode, flags: activeModifierFlags)
            }
            return
        }

        ShortcutExecutor.shared.execute(
            action: session.action,
            phase: .up,
            mouseSessionID: session.mouseSessionID,
            inputModifiers: modifiers
        )
        if reason == .physicalUp,
           let releaseEvent,
           let tapReplay = session.mosScrollTapReplay,
           shouldReplayMosScrollTap(tapReplay, releaseEvent: releaseEvent) {
            ShortcutExecutor.shared.replayMouseTap(tapReplay.context)
        }
        recomputeActiveModifierFlags()
    }

    /// 标记 Mos Scroll 会话已经被真实滚动使用; 后续 mouseUp 不再重放原始点击。
    /// 已标记的会话不重复写回, 避免滚动高频路径上的无意义字典更新。
    func markMosScrollActionSessionsUsedForScroll() {
        for key in activeBindings.keys {
            guard var session = activeBindings[key],
                  var tapReplay = session.mosScrollTapReplay,
                  !tapReplay.didScroll else { continue }
            tapReplay.didScroll = true
            session.mosScrollTapReplay = tapReplay
            activeBindings[key] = session
        }
    }

    /// CG 鼠标按钮丢失 Up 事件时的兜底释放。
    /// 只在真实滚轮 delta 到达后调用, 因此不会给普通按键处理路径增加持续开销。
    func releaseMosScrollMouseSessionsIfPhysicalButtonsAreUp() {
        let hadPending = hasPendingSessions
        let releasedKeys = activeBindings.compactMap { key, session -> PressSessionKey? in
            guard let tapReplay = session.mosScrollTapReplay,
                  let buttonNumber = tapReplay.releaseCheckButtonNumber,
                  !Self.isMouseButtonPressed(buttonNumber) else {
                return nil
            }
            return key
        }

        guard !releasedKeys.isEmpty else { return }

        for key in releasedKeys {
            guard let session = activeBindings.removeValue(forKey: key) else { continue }
            ShortcutExecutor.shared.execute(
                action: session.action,
                phase: .up,
                mouseSessionID: session.mouseSessionID
            )
        }
        recomputeActiveModifierFlags()
        notifyIfDrained(hadPending: hadPending)
    }

    private func mosScrollTapReplay(for action: ResolvedAction, event: InputEvent) -> MosScrollTapReplay? {
        guard case .mosScroll = action,
              let context = ShortcutExecutor.shared.mouseTapReplayContext(for: event) else {
            return nil
        }
        return MosScrollTapReplay(
            context: context,
            releaseCheckButtonNumber: releaseCheckButtonNumber(for: event, context: context)
        )
    }

    private func releaseCheckButtonNumber(for event: InputEvent, context: MouseTapReplayContext) -> Int64? {
        guard event.type == .mouse,
              case .cgEvent = event.source else {
            return nil
        }
        return context.buttonNumber
    }

    private func shouldReplayMosScrollTap(_ tapReplay: MosScrollTapReplay, releaseEvent: InputEvent) -> Bool {
        guard !tapReplay.didScroll else {
            return false
        }
        guard let downLocation = tapReplay.context.location,
              case .cgEvent(let cgEvent) = releaseEvent.source else {
            return true
        }
        let upLocation = cgEvent.location
        let deltaX = downLocation.x - upLocation.x
        let deltaY = downLocation.y - upLocation.y
        let distance = hypot(deltaX, deltaY)
        return distance <= Self.mosScrollTapReplayMovementTolerance
    }

    /// 当用户删除或禁用某个虚拟修饰键绑定时，立即释放对应的孤儿虚拟修饰键会话，
    /// 避免在先前丢失 Up 事件后即使移除绑定也仍持续向键盘事件注入修饰键 (#1055)。
    func releaseOrphanedVirtualModifierSessions() {
        assertMainThread()
        guard activeModifierFlags != 0 else { return }
        let hadPending = hasPendingSessions
        let previousFlags = activeModifierFlags

        let allEnabledBindings = Self.allEnabledButtonBindingsAcrossScopes()
        var orphaned: [(PressSessionKey, UInt16)] = []
        for (key, session) in activeBindings {
            guard let modCode = Self.virtualModifierKeyCode(for: session.action) else { continue }
            let stillConfigured = allEnabledBindings.contains { binding in
                guard binding.triggerEvent.type == key.type,
                      binding.triggerEvent.code == key.code,
                      let resolved = ShortcutExecutor.shared.resolveAction(
                        named: binding.systemShortcutName,
                        binding: binding
                      ) else {
                    return false
                }
                return Self.virtualModifierKeyCode(for: resolved) == modCode
            }
            if !stillConfigured {
                orphaned.append((key, modCode))
            }
        }
        guard !orphaned.isEmpty else { return }

        var lastModifierCode: UInt16?
        for (key, modCode) in orphaned {
            activeBindings.removeValue(forKey: key)
            lastModifierCode = modCode
        }
        recomputeActiveModifierFlags()
        if let modCode = lastModifierCode, activeModifierFlags != previousFlags {
            ShortcutExecutor.shared.postVirtualModifierFlagsChanged(keyCode: modCode, flags: activeModifierFlags)
        }
        notifyIfDrained(hadPending: hadPending)
    }

    private static func allEnabledButtonBindingsAcrossScopes() -> [ButtonBinding] {
        var result = Options.shared.buttons.binding.filter(\.isEnabled)
        for app in Options.shared.application.applications.allElements {
            guard app.buttonMode == .custom else { continue }
            result.append(contentsOf: app.buttons.binding.filter(\.isEnabled))
        }
        return result
    }

    private static func isMouseButtonPressed(_ buttonNumber: Int64) -> Bool {
        guard buttonNumber >= 0,
              buttonNumber < Int64(Int.bitWidth) else {
            return true
        }
        return (NSEvent.pressedMouseButtons & (1 << Int(buttonNumber))) != 0
    }
}
