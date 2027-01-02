// Mos/Logi/LogiDeviceSessionSnapshot.swift
import Foundation

/// Read-only snapshot of LogiDeviceSession state for external consumers
/// (debug panel, self-test wizard). Captures values at construction time.
struct LogiDeviceSessionSnapshot {
    let sessionID: UUID
    let activeDeviceIndex: UInt8
    let connectionMode: LogiDeviceSession.ConnectionMode
    let deviceInfo: InputDevice
    let isHIDPPCandidate: Bool
    let isHandshakeComplete: Bool
    let isReprogInitComplete: Bool
    let pairedDevices: [LogiDeviceSession.ReceiverPairedDevice]
    let discoveredControls: [LogiDeviceSession.ControlInfo]
    let divertedCIDs: Set<UInt16>
    let activeButtonCount: Int
    let currentDPI: UInt16
    let dpiSteps: [UInt16]
    let knownFeatureIDs: Set<UInt16>

    init(session: LogiDeviceSession) {
        self.sessionID = session.sessionID
        self.activeDeviceIndex = session.debugDeviceIndex
        self.connectionMode = session.connectionMode
        self.deviceInfo = session.deviceInfo
        self.isHIDPPCandidate = session.isHIDPPCandidate
        self.isHandshakeComplete = session.debugHandshakeComplete
        self.isReprogInitComplete = session.debugReprogInitComplete
        self.pairedDevices = session.debugReceiverPairedDevices
        self.discoveredControls = session.debugDiscoveredControls
        self.divertedCIDs = session.debugDivertedCIDs
        self.activeButtonCount = session.debugActiveButtonCount
        self.currentDPI = session.debugCurrentDPI
        self.dpiSteps = session.debugDPISteps
        self.knownFeatureIDs = Set(session.debugFeatureIndex.keys)
    }

    /// Zone-A safe string representation for sanitized diagnostics.
    var diagnosticConnectionModeName: String {
        switch connectionMode {
        case .bleDirect: return "ble-direct"
        case .receiver: return "usb-receiver"
        case .unsupported: return "unsupported"
        }
    }
}
