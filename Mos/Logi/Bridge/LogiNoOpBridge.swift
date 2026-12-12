// Mos/Logi/Bridge/LogiNoOpBridge.swift
import Foundation

/// Default LogiExternalBridge before Mos/Integration/LogiIntegrationBridge is installed.
internal final class LogiNoOpBridge: LogiExternalBridge {
    static let shared = LogiNoOpBridge()
    private init() {}
    func dispatchLogiButtonEvent(_ event: InputEvent, allowNativeStandardReplay: Bool) -> LogiDispatchResult { .unhandled }
    func cancelLogiButtonEvent(_ event: InputEvent, reason: InputReleaseReason) {}
    func cancelAllActiveButtonSessions(reason: InputReleaseReason) {}
    @discardableResult
    func handleLogiScrollHotkey(code: UInt16, phase: InputPhase, device: RuntimeDeviceID) -> Bool { false }
    func showLogiToast(_ message: String, severity: LogiToastSeverity) {}
}
