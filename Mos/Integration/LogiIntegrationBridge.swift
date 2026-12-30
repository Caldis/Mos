//
//  LogiIntegrationBridge.swift
//  Mos
//
//  Production LogiExternalBridge implementation. Performs unified single-pass
//  arbitration across recording mode, active session release, exact HID++ bindings,
//  native-alias bindings (receiver owned diverts), ScrollCore hotkeys, and
//  ownership-scoped native standard-button software replay.
//

import Foundation

final class LogiIntegrationBridge: LogiExternalBridge {

    static let shared = LogiIntegrationBridge()
    private init() {}

    private struct ActiveButtonKey: Hashable {
        let device: RuntimeDeviceID
        let code: UInt16
    }

    private struct ReplayedButtonSession {
        let kind: MouseButtonActionKind
        let mouseSessionID: UUID?
    }

    /// Tracks diverted HID++ standard mouse buttons (Middle/Back/Forward) currently
    /// replayed to macOS via synthetic CGEvent so matching `.up` or cancel always pairs cleanly.
    private var replayedNativeButtons: [ActiveButtonKey: ReplayedButtonSession] = [:]

    /// Tracks diverted HID++ standard mouse buttons that matched a native-button binding (code 2/3/4)
    /// so their matching `.up` / cancel releases the aliased `InputProcessor` session.
    private var aliasedActiveButtonCodes: [ActiveButtonKey: UInt16] = [:]

    /// Tracks diverted HID++ standard mouse buttons that matched a native-button ScrollCore hotkey (code 2/3/4)
    /// so their matching `.up` / cancel releases the aliased scroll hotkey hold.
    private var aliasedScrollHotkeyCodes: [ActiveButtonKey: UInt16] = [:]

    func dispatchLogiButtonEvent(_ event: InputEvent, allowNativeStandardReplay: Bool) -> LogiDispatchResult {
        let key = ActiveButtonKey(device: event.runtimeDeviceID, code: event.code)

        // 1. Recording mode: unwind any pre-existing held scroll hotkey on `.up` so it never latches,
        //    then forward the event to KeyRecorder via buttonEventRelay.
        if LogiCenter.shared.isRecording {
            if event.phase == .up {
                _ = releaseScrollHotkey(for: event, key: key)
            }
            NotificationCenter.default.post(
                name: LogiCenter.buttonEventRelay,
                object: nil,
                userInfo: ["event": event]
            )
            return .consumed
        }

        // 2. Release path (`.up`): always unwind in-flight sessions first regardless of current app policy.
        if event.phase == .up {
            var consumed = false
            if let replayed = replayedNativeButtons.removeValue(forKey: key) {
                ShortcutExecutor.shared.replayNativeMouseButton(
                    replayed.kind,
                    phase: .up,
                    mouseSessionID: replayed.mouseSessionID,
                    inputModifiers: event.modifiers
                )
                consumed = true
            }
            if let aliasedCode = aliasedActiveButtonCodes.removeValue(forKey: key) {
                let aliasedUp = makeAliasedEvent(from: event, nativeCode: aliasedCode)
                if InputProcessor.shared.process(aliasedUp) == .consumed {
                    consumed = true
                }
            } else if InputProcessor.shared.process(event) == .consumed {
                consumed = true
            }
            if releaseScrollHotkey(for: event, key: key) {
                consumed = true
            }
            if consumed {
                return .consumed
            }
            NotificationCenter.default.post(
                name: LogiCenter.buttonEventRelay,
                object: nil,
                userInfo: ["event": event]
            )
            return .unhandled
        }

        // 3. Press path (`.down`): clean up any stale replay entry if a previous `.up` was dropped.
        if let stale = replayedNativeButtons.removeValue(forKey: key) {
            ShortcutExecutor.shared.replayNativeMouseButton(
                stale.kind,
                phase: .up,
                mouseSessionID: stale.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }
        aliasedActiveButtonCodes.removeValue(forKey: key)

        // 3a. Unified button arbitration:
        //     Exact HID++ binding (code >= 1000) takes precedence; when Mos owns a receiver standard-button
        //     divert (Middle/Back/Forward) and no exact HID++ binding matches in the active policy,
        //     fall back to native-alias binding (code 2/3/4) so static receiver divert never breaks
        //     global or other-app native mouse bindings.
        let nativeAliasCode: UInt16? = allowNativeStandardReplay
            ? LogiStandardMouseButtonAlias.nativeButtonCode(forMosCode: event.code)
            : nil

        var resolvedWinner = ButtonUtils.shared.resolveWinningBinding(for: event)
        var effectiveEvent = event
        var usedNativeAlias = false

        if resolvedWinner == nil, let nativeCode = nativeAliasCode {
            let aliasedEvent = makeAliasedEvent(from: event, nativeCode: nativeCode)
            if let aliasWinner = ButtonUtils.shared.resolveWinningBinding(for: aliasedEvent) {
                resolvedWinner = aliasWinner
                effectiveEvent = aliasedEvent
                usedNativeAlias = true
            }
        }

        if let winner = resolvedWinner {
            if winner.systemShortcutName.hasPrefix("logi") {
                return .logiAction(name: winner.systemShortcutName)
            }
            let result = InputProcessor.shared.process(effectiveEvent, preResolvedBinding: winner)
            if result == .consumed {
                if usedNativeAlias,
                   InputProcessor.shared.hasActiveSession(
                       device: effectiveEvent.runtimeDeviceID,
                       type: effectiveEvent.type,
                       code: effectiveEvent.code
                   ) {
                    aliasedActiveButtonCodes[key] = effectiveEvent.code
                }
                return .consumed
            }
        }

        // 3b. ScrollCore hotkey arbitration (only when no button binding claimed this press,
        //     preventing simultaneous execution of conflicting scroll hotkey + button binding).
        if ScrollCore.shared.handleScrollHotkey(code: event.code, isDown: true, device: event.runtimeDeviceID) {
            return .consumed
        }
        if let nativeCode = nativeAliasCode,
           ScrollCore.shared.handleScrollHotkey(code: nativeCode, isDown: true, device: event.runtimeDeviceID) {
            aliasedScrollHotkeyCodes[key] = nativeCode
            return .consumed
        }

        // 3c. Ownership-scoped software replay fallback for receiver-diverted standard mouse buttons
        //     (Middle/Back/Forward) when neither button bindings nor scroll hotkeys consumed the press.
        if allowNativeStandardReplay,
           case .hidPP = event.source,
           let nativeCode = nativeAliasCode,
           let kind = MouseButtonActionKind(buttonNumber: nativeCode) {
            let mouseSessionID = ShortcutExecutor.shared.replayNativeMouseButton(
                kind,
                phase: .down,
                inputModifiers: event.modifiers
            )
            replayedNativeButtons[key] = ReplayedButtonSession(
                kind: kind,
                mouseSessionID: mouseSessionID
            )
            return .consumed
        }

        // 3d. Truly unhandled: notify observers (KeyRecorder / diagnostics).
        NotificationCenter.default.post(
            name: LogiCenter.buttonEventRelay,
            object: nil,
            userInfo: ["event": event]
        )
        return .unhandled
    }

    func cancelLogiButtonEvent(_ event: InputEvent, reason: InputReleaseReason) {
        let key = ActiveButtonKey(device: event.runtimeDeviceID, code: event.code)
        if let replayed = replayedNativeButtons.removeValue(forKey: key) {
            ShortcutExecutor.shared.replayNativeMouseButton(
                replayed.kind,
                phase: .up,
                mouseSessionID: replayed.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }
        if let aliasedCode = aliasedActiveButtonCodes.removeValue(forKey: key) {
            _ = InputProcessor.shared.cancelSession(
                device: event.runtimeDeviceID,
                type: event.type,
                code: aliasedCode,
                reason: reason
            )
        }
        _ = InputProcessor.shared.cancelSession(
            device: event.runtimeDeviceID,
            type: event.type,
            code: event.code,
            reason: reason
        )
        _ = releaseScrollHotkey(for: event, key: key)
    }

    func cancelAllActiveButtonSessions(reason: InputReleaseReason) {
        let activeReplays = Array(replayedNativeButtons.values)
        replayedNativeButtons.removeAll()
        aliasedActiveButtonCodes.removeAll()
        aliasedScrollHotkeyCodes.removeAll()
        for replayed in activeReplays {
            ShortcutExecutor.shared.replayNativeMouseButton(
                replayed.kind,
                phase: .up,
                mouseSessionID: replayed.mouseSessionID,
                inputModifiers: nil
            )
        }
        InputProcessor.shared.clearActiveBindings(reason: reason)
        ScrollCore.shared.cancelAllHIDScrollHotkeys()
    }

    @discardableResult
    func handleLogiScrollHotkey(code: UInt16, phase: InputPhase, device: RuntimeDeviceID) -> Bool {
        return ScrollCore.shared.handleScrollHotkey(code: code, isDown: phase == .down, device: device)
    }

    func showLogiToast(_ message: String, severity: LogiToastSeverity) {
        let style: Toast.Style
        switch severity {
        case .info:    style = .info
        case .warning: style = .warning
        case .error:   style = .error
        }
        Toast.show(message, style: style)
    }

    private func makeAliasedEvent(from event: InputEvent, nativeCode: UInt16) -> InputEvent {
        return InputEvent(
            type: event.type,
            code: nativeCode,
            modifiers: event.modifiers,
            phase: event.phase,
            source: event.source,
            device: event.device,
            alternateDevice: event.alternateDevice,
            runtimeDeviceID: event.runtimeDeviceID,
            isAutorepeat: event.isAutorepeat
        )
    }

    @discardableResult
    private func releaseScrollHotkey(for event: InputEvent, key: ActiveButtonKey) -> Bool {
        var released = ScrollCore.shared.handleScrollHotkey(
            code: event.code,
            isDown: false,
            device: event.runtimeDeviceID
        )
        if let aliasedScrollCode = aliasedScrollHotkeyCodes.removeValue(forKey: key) {
            if ScrollCore.shared.handleScrollHotkey(
                code: aliasedScrollCode,
                isDown: false,
                device: event.runtimeDeviceID
            ) {
                released = true
            }
        }
        return released
    }

    #if DEBUG
    func resetForTests() {
        replayedNativeButtons.removeAll()
        aliasedActiveButtonCodes.removeAll()
        aliasedScrollHotkeyCodes.removeAll()
    }
    #endif
}
