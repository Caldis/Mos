//
//  LogiIntegrationBridge.swift
//  Mos
//
//  Production LogiExternalBridge implementation. Routes Logi events to
//  ScrollCore, ButtonUtils, InputProcessor, ShortcutExecutor, Toast — keeping
//  Mos/Logi/ free of cross-module references.
//

import Foundation

final class LogiIntegrationBridge: LogiExternalBridge {

    static let shared = LogiIntegrationBridge()
    private init() {}

    private struct ReplayedButtonKey: Hashable {
        let device: RuntimeDeviceID
        let code: UInt16
    }

    private struct ReplayedButtonSession {
        let kind: MouseButtonActionKind
        let mouseSessionID: UUID?
    }

    /// Tracks diverted HID++ standard mouse buttons (Middle/Back/Forward) currently
    /// replayed to macOS via synthetic CGEvent so matching `.up` or cancel always pairs cleanly.
    private var replayedNativeButtons: [ReplayedButtonKey: ReplayedButtonSession] = [:]

    func dispatchLogiButtonEvent(_ event: InputEvent, scrollHotkeyConsumed: Bool) -> LogiDispatchResult {
        // Recording mode: forward to KeyRecorder via the relay notification.
        // Hot-path post #1 (matches §11 cap: rawButtonEvent + buttonEventRelay).
        if LogiCenter.shared.isRecording {
            NotificationCenter.default.post(
                name: LogiCenter.buttonEventRelay,
                object: nil,
                userInfo: ["event": event]
            )
            return .consumed
        }

        let replayKey = ReplayedButtonKey(device: event.runtimeDeviceID, code: event.code)

        // Pair matching `.up` for any native standard mouse button we replayed on `.down`,
        // regardless of mid-press app switches or policy changes.
        if event.phase == .up, let replayed = replayedNativeButtons.removeValue(forKey: replayKey) {
            ShortcutExecutor.shared.replayNativeMouseButton(
                replayed.kind,
                phase: .up,
                mouseSessionID: replayed.mouseSessionID,
                inputModifiers: event.modifiers
            )
            return .consumed
        }

        if event.phase == .down, let stale = replayedNativeButtons.removeValue(forKey: replayKey) {
            ShortcutExecutor.shared.replayNativeMouseButton(
                stale.kind,
                phase: .up,
                mouseSessionID: stale.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }

        // Resolve ONE overall winner across all action types so a lower-priority
        // logi* binding never hijacks a higher-priority generic binding (e.g. Cmd+Back -> custom
        // beating base Back -> logiSmartShiftToggle).
        if event.phase == .down,
           let winner = ButtonUtils.shared.resolveWinningBinding(for: event),
           winner.systemShortcutName.hasPrefix("logi") {
            return .logiAction(name: winner.systemShortcutName)
        }

        // Generic binding via InputProcessor (covers up phase + non-Logi
        // bindings like custom::, systemShortcut, mosScroll, openTarget).
        let result = InputProcessor.shared.process(event)
        if result == .consumed { return .consumed }

        // Software replay fallback for diverted standard mouse buttons (Middle/Back/Forward)
        // when neither ScrollCore hotkeys nor button bindings consumed the press.
        if !scrollHotkeyConsumed,
           event.phase == .down,
           case .hidPP = event.source,
           let nativeCode = LogiStandardMouseButtonAlias.nativeButtonCode(forMosCode: event.code),
           let kind = MouseButtonActionKind(buttonNumber: nativeCode) {
            let mouseSessionID = ShortcutExecutor.shared.replayNativeMouseButton(
                kind,
                phase: .down,
                inputModifiers: event.modifiers
            )
            replayedNativeButtons[replayKey] = ReplayedButtonSession(
                kind: kind,
                mouseSessionID: mouseSessionID
            )
            return .consumed
        }

        // Unconsumed: fire the relay so KeyRecorder + other observers see it.
        NotificationCenter.default.post(
            name: LogiCenter.buttonEventRelay,
            object: nil,
            userInfo: ["event": event]
        )
        return .unhandled
    }

    func cancelLogiButtonEvent(_ event: InputEvent, reason: InputReleaseReason) {
        let replayKey = ReplayedButtonKey(device: event.runtimeDeviceID, code: event.code)
        if let replayed = replayedNativeButtons.removeValue(forKey: replayKey) {
            ShortcutExecutor.shared.replayNativeMouseButton(
                replayed.kind,
                phase: .up,
                mouseSessionID: replayed.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }
        _ = InputProcessor.shared.cancelSession(
            device: event.runtimeDeviceID,
            type: event.type,
            code: event.code,
            reason: reason
        )
    }

    func cancelAllActiveButtonSessions(reason: InputReleaseReason) {
        let activeReplays = Array(replayedNativeButtons.values)
        replayedNativeButtons.removeAll()
        for replayed in activeReplays {
            ShortcutExecutor.shared.replayNativeMouseButton(
                replayed.kind,
                phase: .up,
                mouseSessionID: replayed.mouseSessionID,
                inputModifiers: nil
            )
        }
        InputProcessor.shared.clearActiveBindings(reason: reason)
    }

    @discardableResult
    func handleLogiScrollHotkey(code: UInt16, phase: InputPhase) -> Bool {
        return ScrollCore.shared.handleScrollHotkey(code: code, isDown: phase == .down)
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

    #if DEBUG
    func resetForTests() {
        replayedNativeButtons.removeAll()
    }
    #endif
}
