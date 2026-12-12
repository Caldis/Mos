// Mos/Logi/Bridge/LogiExternalBridge.swift
import Foundation

/// Outward-facing contract from Logi to integrations. Lives inside Mos/Logi/
/// with `internal` access — same Xcode target as InputEvent / InputPhase / RuntimeDeviceID.
internal protocol LogiExternalBridge: AnyObject {
    func dispatchLogiButtonEvent(_ event: InputEvent, allowNativeStandardReplay: Bool) -> LogiDispatchResult
    func cancelLogiButtonEvent(_ event: InputEvent, reason: InputReleaseReason)
    func cancelAllActiveButtonSessions(reason: InputReleaseReason)
    @discardableResult
    func handleLogiScrollHotkey(code: UInt16, phase: InputPhase, device: RuntimeDeviceID) -> Bool
    func showLogiToast(_ message: String, severity: LogiToastSeverity)
}

extension LogiExternalBridge {
    func dispatchLogiButtonEvent(_ event: InputEvent) -> LogiDispatchResult {
        return dispatchLogiButtonEvent(event, allowNativeStandardReplay: false)
    }

    @discardableResult
    func handleLogiScrollHotkey(code: UInt16, phase: InputPhase) -> Bool {
        return handleLogiScrollHotkey(code: code, phase: phase, device: .unknown)
    }
}

internal enum LogiDispatchResult: Equatable {
    case consumed
    case unhandled
    case logiAction(name: String)
}

internal enum LogiToastSeverity {
    case info, warning, error
}
