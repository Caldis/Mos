// Mos/Logi/LogiCenter.swift
import Foundation
import Cocoa

/// The single public facade for everything Logi. External code must NOT
/// reference any other Logi type by name (CI lint enforces this from Step 5).
final class LogiCenter {
    static let shared = LogiCenter()

    // MARK: - Internal collaborators (Step 2: facade only delegates to manager;
    //                                  Step 3: registry added; Step 4: bridge filled in)
    private let manager: LogiSessionManager
    internal let registry: UsageRegistry
    internal private(set) var externalBridge: LogiExternalBridge

    // MARK: - Production init
    private init() {
        self.manager = LogiSessionManager.shared
        let mgr = self.manager  // capture for closure
        self.registry = UsageRegistry(sessionProvider: { [weak mgr] in
            return mgr?.activeSessions ?? []
        })
        self.externalBridge = LogiNoOpBridge.shared
    }

    // MARK: - Test-injectable init (Tier 2 harness)
    #if DEBUG
    internal init(manager: LogiSessionManager,
                  registry: UsageRegistry,
                  bridge: LogiExternalBridge = LogiNoOpBridge.shared) {
        self.manager = manager
        self.registry = registry
        self.externalBridge = bridge
    }
    #endif

    // MARK: - Bridge installation (DEBUG: precondition main thread)
    func installBridge(_ bridge: LogiExternalBridge) {
        #if DEBUG
        precondition(Thread.isMainThread, "installBridge must be called on main")
        #endif
        self.externalBridge = bridge
    }

    // MARK: - Lifecycle
    func start() {
        #if DEBUG
        precondition(Thread.isMainThread, "LogiCenter is main-thread-only")
        #endif
        manager.start()
    }
    func stop() {
        #if DEBUG
        precondition(Thread.isMainThread)
        #endif
        manager.stop()
    }

    // MARK: - CID directory (read-only)
    func isLogiCode(_ code: UInt16) -> Bool { LogiCIDDirectory.isLogitechCode(code) }
    func name(forMosCode code: UInt16) -> String? {
        let displayName = LogiCIDDirectory.name(forMosCode: code)
        return displayName.isEmpty ? nil : displayName
    }
    func nativeMouseButton(forMosCode code: UInt16) -> UInt16? {
        let nativeButton = LogiCIDDirectory.nativeMouseButton(forMosCode: code)
        #if DEBUG
        LogiTrace.log("[Mapping] nativeMouseButton mosCode=\(code) -> \(nativeButton.map(String.init) ?? "nil")")
        #endif
        return nativeButton
    }

    // MARK: - Conflict
    func buttonCaptureDiagnosis(
        forMosCode code: UInt16,
        runtimeDeviceID: RuntimeDeviceID? = nil,
        deviceFilter: DeviceFilter? = nil
    ) -> LogiButtonCaptureDiagnosis {
        return manager.buttonCaptureDiagnosis(
            forMosCode: code,
            runtimeDeviceID: runtimeDeviceID,
            deviceFilter: deviceFilter
        )
    }
    func conflictStatus(forMosCode code: UInt16) -> ConflictStatus {
        return manager.conflictStatus(forMosCode: code)
    }
    func isDeliveryContended(forMosCode code: UInt16) -> Bool {
        return manager.deliveryMode(forMosCode: code) == .contended
    }
    func showBLEHIDPPUnstableToast(forMosCode code: UInt16) {
        guard let cid = LogiCIDDirectory.toCID(code) else { return }
        let controlName = LogiCIDDirectory.name(forCID: cid)
        let message = String(
            format: NSLocalizedString("logi_ble_hidpp_unstable_toast", comment: ""),
            controlName
        )
        externalBridge.showLogiToast(message, severity: .warning)
    }

    // MARK: - Recording
    static func isPrimaryMouseButton(_ code: UInt16) -> Bool {
        guard let cid = LogiCIDDirectory.toCID(code) else { return false }
        return LogiCIDDirectory.primaryMouseButtonCIDs.contains(cid)
    }

    var isRecording: Bool { manager.isRecording }
    var recordingIncludesPrimaryButtons: Bool? { manager.recordingIncludesPrimaryButtons }
    func beginKeyRecording(includingPrimaryButtons: Bool) {
        manager.temporarilyDivertAll(includingPrimaryButtons: includingPrimaryButtons)
    }
    func endKeyRecording() { manager.restoreDivertToBindings() }

    // MARK: - Feature actions
    func executeSmartShiftToggle() { manager.executeSmartShiftToggle() }
    func executeDPICycle(direction: Direction) { manager.executeDPICycle(direction: direction) }

    // MARK: - Reporting refresh
    func refreshReportingStates() { manager.refreshReportingStates() }

    #if DEBUG
    internal func refreshReportingStatesNowForTests() {
        manager.refreshReportingStatesNowForTests()
    }

    internal func primarySessionIDForTests(productIDFilter: UInt16? = nil) -> UUID? {
        return manager.primarySessionIDForTests(productIDFilter: productIDFilter)
    }

    internal func executeSmartShiftToggleForTests(productIDFilter: UInt16? = nil) {
        manager.executeSmartShiftToggleForTests(productIDFilter: productIDFilter)
    }

    internal func executeDPICycleForTests(direction: Direction, productIDFilter: UInt16? = nil) {
        manager.executeDPICycleForTests(direction: direction, productIDFilter: productIDFilter)
    }

    internal func probePrimaryDPIStateForTests(
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (LogiDeviceSession.DebugDPIProbeResult) -> Void
    ) {
        manager.probePrimaryDPIStateForTests(productIDFilter: productIDFilter, timeout: timeout, completion: completion)
    }

    internal func setPrimaryDPIForTests(
        _ dpi: UInt16,
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        manager.setPrimaryDPIForTests(dpi, productIDFilter: productIDFilter, timeout: timeout, completion: completion)
    }

    internal func probePrimarySmartShiftModeForTests(
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (LogiDeviceSession.DebugSmartShiftProbeResult) -> Void
    ) {
        manager.probePrimarySmartShiftModeForTests(productIDFilter: productIDFilter, timeout: timeout, completion: completion)
    }

    internal func setPrimarySmartShiftModeForTests(
        _ mode: UInt8,
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        manager.setPrimarySmartShiftModeForTests(mode, productIDFilter: productIDFilter, timeout: timeout, completion: completion)
    }
    #endif

    // MARK: - Debug panel
    func showDebugPanel() {
        #if DEBUG
        precondition(Thread.isMainThread)
        #endif
        LogiDebugPanel.shared.show()
    }

    func logButtonCaptureDiagnostic(_ message: String) {
        #if DEBUG
        LogiDebugPanel.log(device: "Button Capture", type: .buttonEvent, message: message)
        #endif
    }

    // MARK: - Activity
    var isBusy: Bool { manager.isBusy }
    var currentActivitySummary: [SessionActivityStatus] { manager.currentActivitySummary }

    // MARK: - Usage registry
    func setUsage(source: UsageSource, codes: Set<UInt16>) {
        #if DEBUG
        LogiTrace.log("[Center] setUsage source=\(source) codes=\(LogiTrace.codes(codes))")
        #endif
        registry.setUsage(source: source, codes: codes)
    }
    func setUsage(source: UsageSource, requirements: Set<UsageRequirement>) {
        #if DEBUG
        let codes = Set(requirements.map { $0.code })
        LogiTrace.log("[Center] setUsage source=\(source) codes=\(LogiTrace.codes(codes))")
        #endif
        registry.setUsage(source: source, requirements: requirements)
    }
    func usages(of code: UInt16) -> [UsageSource] {
        return registry.usages(of: code)
    }

    // MARK: - Snapshots
    func activeSessionsSnapshot() -> [LogiDeviceSessionSnapshot] {
        return manager.activeSessions.map { LogiDeviceSessionSnapshot(session: $0) }
    }

    // MARK: - Namespaced notifications
    static let sessionChanged        = LogiSessionManager.sessionChangedNotification
    static let discoveryStateChanged = LogiSessionManager.discoveryStateDidChangeNotification
    static let reportingDidComplete  = LogiSessionManager.reportingQueryDidCompleteNotification
    static let activityChanged       = LogiSessionManager.activityStateDidChangeNotification
    static let conflictChanged       = LogiSessionManager.conflictChangedNotification
    static let buttonEventRelay      = LogiSessionManager.buttonEventNotification
    static let rawButtonEvent        = NSNotification.Name("LogiRawButtonEvent")  // Step 4 fills in posters
    #if DEBUG
    static let debugButtonDispatchCompleted = NSNotification.Name("LogiDebugButtonDispatchCompleted")
    #endif
}
