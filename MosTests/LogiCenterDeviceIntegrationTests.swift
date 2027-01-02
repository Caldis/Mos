import XCTest
@testable import Mos_Debug

class LogiDeviceIntegrationBase: XCTestCase {
    private var savedRegistryRequirements: [UsageSource: Set<UsageRequirement>] = [:]
    private var capturedRegistry = false

    static func envFlag(_ key: String) -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env[key] == "1" || env["TEST_RUNNER_\(key)"] == "1"
    }

    static var hasDevice: Bool {
        envFlag("LOGI_REAL_DEVICE")
    }

    static var requireDevice: Bool {
        envFlag("LOGI_REQUIRE_DEVICE")
    }

    static var interactivePressEnabled: Bool {
        envFlag("LOGI_INTERACTIVE_PRESS")
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(Self.hasDevice, "requires LOGI_REAL_DEVICE=1")

        if !(LogiCenter.shared.externalBridge is LogiIntegrationBridge) {
            LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        }

        // Isolate hardware tests from whatever personal bindings live in Mos Debug UserDefaults.
        savedRegistryRequirements = LogiCenter.shared.registry.requirementsForTests
        capturedRegistry = true
        clearAllRegistryUsages()
        drainMainQueue()
    }

    override func tearDownWithError() throws {
        if capturedRegistry {
            clearAllRegistryUsages()
            drainMainQueue()
            pumpMainRunLoop(for: 0.2)
            LogiCenter.shared.stop()
            pumpMainRunLoop(for: 0.2)
            restoreRegistryRequirements(savedRegistryRequirements)
            drainMainQueue()
            capturedRegistry = false
        }
        try super.tearDownWithError()
    }

    // MARK: - Registry isolation helpers

    func clearAllRegistryUsages() {
        let existingSources = Array(LogiCenter.shared.registry.requirementsForTests.keys)
        for source in existingSources {
            LogiCenter.shared.setUsage(source: source, requirements: [])
        }
    }

    private func restoreRegistryRequirements(_ saved: [UsageSource: Set<UsageRequirement>]) {
        clearAllRegistryUsages()
        for (source, reqs) in saved {
            LogiCenter.shared.setUsage(source: source, requirements: reqs)
        }
    }

    // MARK: - Main RunLoop helpers (never Thread.sleep on main thread; IOHIDManager runs on CFRunLoopGetMain)

    func pumpMainRunLoop(for seconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.02)))
        }
    }

    func drainMainQueue() {
        let exp = expectation(description: "main-drain")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2.0)
    }

    // MARK: - Real hardware session helpers

    static var targetProductIDFilter: UInt16? {
        let env = ProcessInfo.processInfo.environment
        guard let raw = (env["MOS_LOGI_TEST_PID"] ?? env["TEST_RUNNER_MOS_LOGI_TEST_PID"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw.lowercased().hasPrefix("0x") {
            return UInt16(raw.dropFirst(2), radix: 16)
        }
        return UInt16(raw)
    }

    func readyHIDPPSnapshots() -> [LogiDeviceSessionSnapshot] {
        return LogiCenter.shared.activeSessionsSnapshot()
            .filter { snapshot in
                snapshot.isHIDPPCandidate
                    && snapshot.isHandshakeComplete
                    && snapshot.isReprogInitComplete
                    && !snapshot.discoveredControls.isEmpty
                    && snapshot.discoveredControls.allSatisfy(\.reportingQueried)
            }
            .sorted { lhs, rhs in
                if lhs.deviceInfo.productId != rhs.deviceInfo.productId {
                    return lhs.deviceInfo.productId < rhs.deviceInfo.productId
                }
                return lhs.deviceInfo.name < rhs.deviceInfo.name
            }
    }

    func firstReadyHIDPPSnapshot() -> LogiDeviceSessionSnapshot? {
        let ready = readyHIDPPSnapshots()
        if let pid = Self.targetProductIDFilter {
            return ready.first(where: { $0.deviceInfo.productId == pid })
        }
        return ready.first
    }

    func waitForReadyHIDPPSession(
        timeout: TimeInterval = 20.0,
        forceRestart: Bool = false
    ) throws -> LogiDeviceSessionSnapshot {
        if forceRestart {
            LogiCenter.shared.stop()
            pumpMainRunLoop(for: 0.25)
        }

        if !forceRestart, let existing = firstReadyHIDPPSnapshot() {
            return existing
        }

        var completedCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: LogiCenter.reportingDidComplete,
            object: nil,
            queue: .main
        ) { _ in
            completedCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        LogiCenter.shared.start()

        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if let ready = firstReadyHIDPPSnapshot() {
                return ready
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        let snapshots = LogiCenter.shared.activeSessionsSnapshot()
        print("[LogiDeviceTest] Timeout waiting for ready HID++ session (\(timeout)s). reportingCompletions=\(completedCount) activeSessions=\(snapshots.count)")
        for (idx, snap) in snapshots.enumerated() {
            printSessionDiagnostics(snap, label: "timeout-session-\(idx)")
        }

        let message = "No ready Logi HID++ session appeared within \(Int(timeout))s (activeSessions=\(snapshots.count), ensure device is awake and Input Monitoring permission is granted)"
        if Self.requireDevice {
            XCTFail(message)
        }
        throw XCTSkip(message)
    }

    func refreshReportingAndWait(timeout: TimeInterval = 15.0) throws -> LogiDeviceSessionSnapshot {
        // Wait for EVERY active HID++ candidate session to complete GetControlReporting,
        // so a fast secondary device (e.g. ESP32 HIL bench) cannot satisfy the barrier
        // while the selected target mouse still holds stale reportingFlags.
        let expectedCompletions = max(
            1,
            LogiCenter.shared.activeSessionsSnapshot().filter { $0.isHIDPPCandidate && $0.isReprogInitComplete }.count
        )
        var completionCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: LogiCenter.reportingDidComplete,
            object: nil,
            queue: .main
        ) { _ in
            completionCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        LogiCenter.shared.refreshReportingStatesNowForTests()

        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if completionCount >= expectedCompletions, let ready = firstReadyHIDPPSnapshot() {
                return ready
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        XCTFail("Timed out waiting for hardware GetControlReporting refresh (\(Int(timeout))s, completions=\(completionCount)/\(expectedCompletions))")
        throw XCTSkip("GetControlReporting refresh timed out")
    }

    func readReportingBit0(snapshot: LogiDeviceSessionSnapshot, cid: UInt16) -> Bool {
        guard let ctrl = snapshot.discoveredControls.first(where: { $0.cid == cid }) else { return false }
        return (ctrl.reportingFlags & 0x01) != 0
    }

    /// Returns all non-primary, divertable controls that use HID++ delivery on the current transport
    /// and are NOT currently diverted externally (e.g. by Logitech Options+).
    func selectSafeDivertableControls(
        in snapshot: LogiDeviceSessionSnapshot
    ) -> [LogiDeviceSession.ControlInfo] {
        let transport = LogiTransportIdentity(snapshot.connectionMode)
        let candidates = snapshot.discoveredControls.filter { control in
            control.isDivertable
                && control.reportingQueried
                && !LogiCIDDirectory.primaryMouseButtonCIDs.contains(control.cid)
                && LogiButtonDeliveryPolicy.default.shouldUseHIDPPDelivery(
                    transport: transport,
                    cid: control.cid,
                    phase: .normal
                )
                && (control.reportingFlags & 0x01) == 0
        }
        // Prefer controls with no native mouse button alias (e.g. Gesture / SmartShift / Tilt).
        let nonNative = candidates.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0.cid) == nil }
        let native = candidates.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0.cid) != nil }
        return nonNative + native
    }

    func selectSafeDivertableControl(
        in snapshot: LogiDeviceSessionSnapshot
    ) -> LogiDeviceSession.ControlInfo? {
        return selectSafeDivertableControls(in: snapshot).first
    }

    func dumpRecentHIDPPLog(label: String, maxLines: Int = 40) {
        let entries = LogiDebugPanel.logBuffer.suffix(maxLines)
        print("[LogiDeviceTest] --- Recent HID++ log (\(label), \(entries.count) entries) ---")
        for entry in entries {
            let decodedPart = entry.decoded.map { " | \($0)" } ?? ""
            print("[LogiDeviceTest]   [\(entry.type.rawValue)] \(entry.deviceName): \(entry.message)\(decodedPart)")
        }
    }

    func printSessionDiagnostics(_ snapshot: LogiDeviceSessionSnapshot, label: String) {
        let vid = String(format: "0x%04X", snapshot.deviceInfo.vendorId)
        let pid = String(format: "0x%04X", snapshot.deviceInfo.productId)
        let divertedStr = snapshot.divertedCIDs.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ",")
        let featuresStr = snapshot.knownFeatureIDs.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ",")
        print("[LogiDeviceTest] [\(label)] device=\"\(snapshot.deviceInfo.name)\" vid=\(vid) pid=\(pid) mode=\(snapshot.diagnosticConnectionModeName) candidate=\(snapshot.isHIDPPCandidate) handshake=\(snapshot.isHandshakeComplete) reprogInit=\(snapshot.isReprogInitComplete) controls=\(snapshot.discoveredControls.count) diverted=[\(divertedStr)] dpi=\(snapshot.currentDPI) dpiSteps=\(snapshot.dpiSteps.count) features=[\(featuresStr)]")
        let transport = LogiTransportIdentity(snapshot.connectionMode)
        for control in snapshot.discoveredControls {
            let cidHex = String(format: "0x%04X", control.cid)
            let name = LogiCIDDirectory.name(forCID: control.cid)
            let mosCode = LogiCIDDirectory.toMosCode(control.cid)
            let hidppNormal = LogiButtonDeliveryPolicy.default.shouldUseHIDPPDelivery(
                transport: transport,
                cid: control.cid,
                phase: .normal
            )
            let flagsHex = String(format: "0x%02X", control.reportingFlags)
            print("[LogiDeviceTest]   control cid=\(cidHex) mosCode=\(mosCode) name=\"\(name)\" divertable=\(control.isDivertable) queried=\(control.reportingQueried) flags=\(flagsHex)(tmpDivert=\((control.reportingFlags & 0x01) != 0 ? 1 : 0)) hidppNormal=\(hidppNormal)")
        }
    }
}

final class LogiCenterDeviceIntegrationTests: LogiDeviceIntegrationBase {

    /// 1. Verify full HID++ handshake, REPROG_CONTROLS_V4 control discovery, and GetControlReporting read-back.
    func test01_deviceTopologyAndProtocolDiscovery() throws {
        let snapshot = try waitForReadyHIDPPSession(forceRestart: true)
        printSessionDiagnostics(snapshot, label: "topology")

        XCTAssertTrue(snapshot.isHIDPPCandidate)
        XCTAssertTrue(snapshot.isHandshakeComplete)
        XCTAssertTrue(snapshot.isReprogInitComplete)
        XCTAssertGreaterThanOrEqual(
            snapshot.discoveredControls.count,
            3,
            "A Logitech HID++ mouse must report at least 3 REPROG_V4 controls"
        )
        XCTAssertTrue(
            snapshot.discoveredControls.allSatisfy(\.reportingQueried),
            "Every discovered control must finish GetControlReporting query"
        )
        XCTAssertTrue(
            snapshot.discoveredControls.contains(where: \.isDivertable),
            "Device must expose at least one divertable control"
        )
    }

    /// 2. Verify real hardware SetControlReporting divert ON -> GetControlReporting bit0==1 -> divert OFF -> bit0==0.
    func test02_hardwareDivertRoundTripReadBack() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        guard let control = selectSafeDivertableControl(in: initial) else {
            printSessionDiagnostics(initial, label: "no-safe-divertable-control")
            throw XCTSkip("No clean non-primary HID++-delivered divertable control available (possibly all diverted externally)")
        }

        let cid = control.cid
        let mosCode = LogiCIDDirectory.toMosCode(cid)
        let cidName = LogiCIDDirectory.name(forCID: cid)
        print("[LogiDeviceTest] Selected control for hardware divert round-trip: CID=\(String(format: "0x%04X", cid)) mosCode=\(mosCode) name=\"\(cidName)\"")

        XCTAssertFalse(readReportingBit0(snapshot: initial, cid: cid), "Precondition: initial hardware tmpDivert bit0 must be 0")

        // Apply Mos divert usage -> wait for coalesced applyUsage + hardware ACK -> read back via GetControlReporting.
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [mosCode])
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)
        XCTAssertTrue(LogiCenter.shared.usages(of: mosCode).contains(.buttonBinding))

        let diverted = try refreshReportingAndWait()
        XCTAssertTrue(
            diverted.divertedCIDs.contains(cid),
            "Session local divertedCIDs should include \(String(format: "0x%04X", cid))"
        )
        XCTAssertTrue(
            readReportingBit0(snapshot: diverted, cid: cid),
            "Hardware GetControlReporting bit0 (tmpDivert) must be 1 after applying .buttonBinding usage for \(cidName)"
        )

        // Clear usage -> read back hardware register to prove tmpDivert bit0 returned to 0.
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [])
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)
        XCTAssertFalse(LogiCenter.shared.usages(of: mosCode).contains(.buttonBinding))

        let restored = try refreshReportingAndWait()
        XCTAssertFalse(
            restored.divertedCIDs.contains(cid),
            "Session local divertedCIDs should no longer include \(String(format: "0x%04X", cid))"
        )
        XCTAssertFalse(
            readReportingBit0(snapshot: restored, cid: cid),
            "Hardware GetControlReporting bit0 (tmpDivert) must return to 0 after clearing usage for \(cidName)"
        )
        print("[LogiDeviceTest] Hardware divert round-trip PASSED: CID=\(String(format: "0x%04X", cid)) (\(cidName)) bit0 0 -> 1 -> 0")
    }

    /// 3. On BLE direct devices, verify standard mouse buttons (Back/Forward/Middle) stay on native CGEvent delivery
    ///    and are NOT diverted on hardware when bound.
    func test03_bleStandardButtonNativeFirstPolicyProtection() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        try XCTSkipUnless(
            initial.connectionMode == .bleDirect,
            "Native-first standard button protection applies to BLE direct sessions (current=\(initial.diagnosticConnectionModeName))"
        )
        try XCTSkipUnless(
            LogiButtonDeliveryPolicy.default.standardMouseButtonsUseNativeEvents,
            "LogiBLEStandardButtonsNativeFirst is disabled in UserDefaults"
        )

        let standardControl = initial.discoveredControls.first(where: { control in
            LogiCIDDirectory.nativeMouseButton(forCID: control.cid) != nil
                && control.isDivertable
                && (control.reportingFlags & 0x01) == 0
        })
        guard let control = standardControl else {
            throw XCTSkip("No clean standard mouse button control (Middle/Back/Forward) available on BLE device")
        }

        let cid = control.cid
        let mosCode = LogiCIDDirectory.toMosCode(cid)
        let cidName = LogiCIDDirectory.name(forCID: cid)

        let diagnosis = LogiCenter.shared.buttonCaptureDiagnosis(
            forMosCode: mosCode,
            runtimeDeviceID: .hidPP(sessionID: initial.sessionID, slot: initial.activeDeviceIndex)
        )
        XCTAssertTrue(
            diagnosis.usesNativeEvents,
            "BLE standard button \(cidName) must diagnose usesNativeEvents=true even when a USB receiver is co-attached"
        )

        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [mosCode])
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)

        let afterBind = try refreshReportingAndWait()
        XCTAssertFalse(
            afterBind.divertedCIDs.contains(cid),
            "BLE standard button \(cidName) must NOT be added to session divertedCIDs"
        )
        XCTAssertFalse(
            readReportingBit0(snapshot: afterBind, cid: cid),
            "BLE standard button \(cidName) hardware tmpDivert bit0 must remain 0 under native-first policy"
        )
        print("[LogiDeviceTest] BLE native-first protection PASSED: CID=\(String(format: "0x%04X", cid)) (\(cidName)) stayed bit0=0")
    }

    /// 4. Verify LogiCenter.stop() genuinely restores diverted hardware controls before closing IOHIDManager.
    func test04_sessionStopRestoresHardwareDivertState() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        guard let control = selectSafeDivertableControl(in: initial) else {
            throw XCTSkip("No clean non-primary HID++-delivered divertable control available")
        }

        let cid = control.cid
        let mosCode = LogiCIDDirectory.toMosCode(cid)
        let cidName = LogiCIDDirectory.name(forCID: cid)

        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [mosCode])
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)

        let diverted = try refreshReportingAndWait()
        XCTAssertTrue(
            readReportingBit0(snapshot: diverted, cid: cid),
            "Precondition: hardware tmpDivert bit0 must be 1 before stop()"
        )

        // Simulate app termination: stop() must send undivert OFF before IOHIDManagerClose.
        LogiCenter.shared.stop()
        // Clear registry while stopped so the fresh session restart won't re-divert the control.
        clearAllRegistryUsages()
        drainMainQueue()
        pumpMainRunLoop(for: 0.4)

        // Start a brand-new session and verify hardware register was restored to 0 by stop().
        let afterRestart = try waitForReadyHIDPPSession(forceRestart: false)
        XCTAssertFalse(
            readReportingBit0(snapshot: afterRestart, cid: cid),
            "Hardware tmpDivert bit0 for \(cidName) must be 0 after LogiCenter.stop() + fresh restart"
        )
        print("[LogiDeviceTest] Session stop() hardware restore PASSED: CID=\(String(format: "0x%04X", cid)) (\(cidName)) bit0=0 after restart")
    }

    /// 5. End-to-end hardware check for per-app custom button policy (4.5):
    ///    Application(buttonMode: .custom) -> LogiUsageBootstrap.refreshAll() -> hardware bit0==1 -> .disabled -> bit0==0.
    func test05_perAppCustomButtonPolicyStaticHardwareDivert() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        guard let control = selectSafeDivertableControl(in: initial) else {
            throw XCTSkip("No clean non-primary HID++-delivered divertable control available")
        }

        let cid = control.cid
        let mosCode = LogiCIDDirectory.toMosCode(cid)
        let cidName = LogiCIDDirectory.name(forCID: cid)
        let fakeAppPath = "/tmp/MosRealDevicePerAppPolicyTest.app"

        let appButtons = OPTIONS_BUTTONS_DEFAULT()
        appButtons.binding = [
            ButtonBinding(
                triggerEvent: RecordedEvent(
                    type: .mouse,
                    code: mosCode,
                    modifiers: 0,
                    displayComponents: [cidName],
                    deviceFilter: nil
                ),
                systemShortcutName: "copy",
                isEnabled: true
            )
        ]
        let app = Application(path: fakeAppPath, buttons: appButtons, buttonMode: .custom)

        Options.shared.application.applications.append(app)
        defer {
            if Options.shared.application.applications.get(by: fakeAppPath) != nil {
                Options.shared.application.applications.remove(from: fakeAppPath)
            }
            LogiUsageBootstrap.refreshAll()
            clearAllRegistryUsages()
            drainMainQueue()
            pumpMainRunLoop(for: 0.25)
        }

        LogiUsageBootstrap.refreshAll()
        // Keep only the test per-app source active so developer Debug prefs cannot mask the off transition.
        for source in LogiCenter.shared.registry.requirementsForTests.keys where source != .appButton(key: fakeAppPath) {
            LogiCenter.shared.setUsage(source: source, requirements: [])
        }
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)

        XCTAssertTrue(LogiCenter.shared.usages(of: mosCode).contains(.appButton(key: fakeAppPath)))
        let afterEnable = try refreshReportingAndWait()
        XCTAssertTrue(
            readReportingBit0(snapshot: afterEnable, cid: cid),
            "Per-app .custom binding for \(cidName) must statically divert hardware bit0=1"
        )

        app.buttonMode = .disabled
        LogiUsageBootstrap.refreshAll()
        for source in LogiCenter.shared.registry.requirementsForTests.keys where source != .appButton(key: fakeAppPath) {
            LogiCenter.shared.setUsage(source: source, requirements: [])
        }
        drainMainQueue()
        pumpMainRunLoop(for: 0.35)

        XCTAssertFalse(LogiCenter.shared.usages(of: mosCode).contains(.appButton(key: fakeAppPath)))
        let afterDisable = try refreshReportingAndWait()
        XCTAssertFalse(
            readReportingBit0(snapshot: afterDisable, cid: cid),
            "Switching per-app buttonMode to .disabled must clear hardware tmpDivert bit0=0 for \(cidName)"
        )
        print("[LogiDeviceTest] Per-app custom button hardware divert PASSED: CID=\(String(format: "0x%04X", cid)) (\(cidName)) bit0 0 -> 1 -> 0")
    }

    /// 6. Verify KeyRecorder takeover (`beginKeyRecording(includingPrimaryButtons: false)`) temporarily diverts
    ///    non-primary HID++-delivered controls on hardware, leaves primary/BLE-native controls untouched,
    ///    and cleanly restores hardware bit0=0 on `endKeyRecording()`.
    func test06_recordingModeTemporarilyDivertsAndRestoresCleanly() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        let safeControls = selectSafeDivertableControls(in: initial)
        guard !safeControls.isEmpty else {
            throw XCTSkip("No clean non-primary HID++-delivered divertable controls available")
        }

        defer {
            if LogiCenter.shared.isRecording {
                LogiCenter.shared.endKeyRecording()
                drainMainQueue()
                pumpMainRunLoop(for: 0.35)
            }
        }

        LogiCenter.shared.beginKeyRecording(includingPrimaryButtons: false)
        drainMainQueue()
        pumpMainRunLoop(for: 0.45)

        let duringRecording = try refreshReportingAndWait()
        let transport = LogiTransportIdentity(duringRecording.connectionMode)
        let policy = LogiButtonDeliveryPolicy.default

        for control in safeControls {
            XCTAssertTrue(
                readReportingBit0(snapshot: duringRecording, cid: control.cid),
                "Recording mode must divert non-primary HID++ control \(LogiCIDDirectory.name(forCID: control.cid)) (0x\(String(format: "%04X", control.cid)))"
            )
        }
        for control in duringRecording.discoveredControls where control.isDivertable {
            let isPrimary = LogiCIDDirectory.primaryMouseButtonCIDs.contains(control.cid)
            let isNativeFirst = !policy.shouldUseHIDPPDelivery(transport: transport, cid: control.cid, phase: .recording)
            let wasInitiallyClear = !readReportingBit0(snapshot: initial, cid: control.cid)
            if (isPrimary || isNativeFirst) && wasInitiallyClear {
                XCTAssertFalse(
                    readReportingBit0(snapshot: duringRecording, cid: control.cid),
                    "Recording mode (includingPrimaryButtons=false) must NOT divert \(LogiCIDDirectory.name(forCID: control.cid))"
                )
            }
        }

        LogiCenter.shared.endKeyRecording()
        drainMainQueue()
        pumpMainRunLoop(for: 0.45)

        let afterRecording = try refreshReportingAndWait()
        for control in safeControls {
            XCTAssertFalse(
                readReportingBit0(snapshot: afterRecording, cid: control.cid),
                "endKeyRecording() must restore hardware bit0=0 for \(LogiCIDDirectory.name(forCID: control.cid))"
            )
        }
        XCTAssertTrue(afterRecording.divertedCIDs.isEmpty, "Session divertedCIDs should be empty after endKeyRecording() with no bindings")
        let names = safeControls.map { LogiCIDDirectory.name(forCID: $0.cid) }.joined(separator: ", ")
        print("[LogiDeviceTest] Recording mode hardware round-trip PASSED: [\(names)] 0 -> 1 -> 0")
    }

    /// 7. Verify simultaneous multi-control divert and differential partial undivert:
    ///    diverting [A, B] sets both bit0=1; dropping A clears A (bit0=0) while keeping B active (bit0=1).
    func test07_multiControlSimultaneousDivertAndPartialUndivert() throws {
        let initial = try waitForReadyHIDPPSession(forceRestart: true)
        let safeControls = selectSafeDivertableControls(in: initial)
        try XCTSkipUnless(
            safeControls.count >= 2,
            "Need at least 2 clean non-primary HID++-delivered divertable controls (found \(safeControls.count))"
        )

        let controlA = safeControls[0]
        let controlB = safeControls[1]
        let codeA = LogiCIDDirectory.toMosCode(controlA.cid)
        let codeB = LogiCIDDirectory.toMosCode(controlB.cid)
        let nameA = LogiCIDDirectory.name(forCID: controlA.cid)
        let nameB = LogiCIDDirectory.name(forCID: controlB.cid)

        // 1. Divert both A and B
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [codeA, codeB])
        drainMainQueue()
        pumpMainRunLoop(for: 0.4)

        let bothDiverted = try refreshReportingAndWait()
        XCTAssertTrue(readReportingBit0(snapshot: bothDiverted, cid: controlA.cid), "\(nameA) must be diverted (bit0=1)")
        XCTAssertTrue(readReportingBit0(snapshot: bothDiverted, cid: controlB.cid), "\(nameB) must be diverted (bit0=1)")

        // 2. Drop only A -> B must stay diverted on hardware
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [codeB])
        drainMainQueue()
        pumpMainRunLoop(for: 0.4)

        let partial = try refreshReportingAndWait()
        XCTAssertFalse(readReportingBit0(snapshot: partial, cid: controlA.cid), "\(nameA) must be undiverted (bit0=0)")
        XCTAssertTrue(readReportingBit0(snapshot: partial, cid: controlB.cid), "\(nameB) must remain diverted (bit0=1)")

        // 3. Drop B -> both clear
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [])
        drainMainQueue()
        pumpMainRunLoop(for: 0.4)

        let cleared = try refreshReportingAndWait()
        XCTAssertFalse(readReportingBit0(snapshot: cleared, cid: controlA.cid), "\(nameA) must stay clear (bit0=0)")
        XCTAssertFalse(readReportingBit0(snapshot: cleared, cid: controlB.cid), "\(nameB) must be undiverted (bit0=0)")
        print("[LogiDeviceTest] Multi-control differential divert PASSED: [\(nameA), \(nameB)] (1,1) -> (0,1) -> (0,0)")
    }

    /// 8. Multi-device real hardware coexistence verification (requires >= 2 simultaneous Logi HID++ mice,
    ///    such as USB Bolt + BLE direct). Proves cross-transport policy isolation (USB standard button diverts
    ///    while BLE standard button stays bit0=0), targeted per-session diagnosis, simultaneous multi-device
    ///    recording mode round-trip, and full hardware restore across every device on stop().
    func test08_multiDeviceConcurrentPolicyRecordingAndStopRestore() throws {
        _ = try waitForReadyHIDPPSession(forceRestart: true)
        // Allow secondary HID++ devices (e.g. BLE alongside fast USB Bolt) to finish initial reporting queries.
        let settleDeadline = Date(timeIntervalSinceNow: 10.0)
        while readyHIDPPSnapshots().count < 2 && Date() < settleDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        let initialReady = readyHIDPPSnapshots()
        try XCTSkipUnless(
            initialReady.count >= 2,
            "Requires >= 2 simultaneous ready Logi HID++ devices (detected \(initialReady.count))"
        )

        // Ensure LogiSessionManager strictly filters to Logitech VID (0x046D) even when
        // non-Logitech standard USB mice (e.g. ESP32 `usb_mouse` 0x303A:0x4004) are co-attached.
        for snap in LogiCenter.shared.activeSessionsSnapshot() {
            XCTAssertEqual(
                snap.deviceInfo.vendorId,
                0x046D,
                "LogiSessionManager must never attach a session to non-Logitech device \(snap.deviceInfo.name) (VID 0x\(String(format: "%04X", snap.deviceInfo.vendorId)))"
            )
        }

        let sessionIDs = Set(initialReady.map(\.sessionID))
        XCTAssertEqual(sessionIDs.count, initialReady.count, "Every connected Logi session must have a distinct sessionID")

        // Prefer verifying cross-transport USB Receiver + BLE Direct when both are attached.
        let usbReceiver = initialReady.first(where: { $0.connectionMode == .receiver })
        let bleDirect = initialReady.first(where: { $0.connectionMode == .bleDirect })

        if let usb = usbReceiver, let ble = bleDirect,
           LogiButtonDeliveryPolicy.default.standardMouseButtonsUseNativeEvents {
            let sharedStandardCID: UInt16? = [0x0053, 0x0056, 0x0052].first { cid in
                let usbOK = usb.discoveredControls.contains(where: { $0.cid == cid && $0.isDivertable && ($0.reportingFlags & 0x01) == 0 })
                let bleOK = ble.discoveredControls.contains(where: { $0.cid == cid && $0.isDivertable && ($0.reportingFlags & 0x01) == 0 })
                return usbOK && bleOK
            }
            if let stdCID = sharedStandardCID {
                let stdMosCode = LogiCIDDirectory.toMosCode(stdCID)
                let usbDiag = LogiCenter.shared.buttonCaptureDiagnosis(
                    forMosCode: stdMosCode,
                    runtimeDeviceID: .hidPP(sessionID: usb.sessionID, slot: usb.activeDeviceIndex)
                )
                let bleDiag = LogiCenter.shared.buttonCaptureDiagnosis(
                    forMosCode: stdMosCode,
                    runtimeDeviceID: .hidPP(sessionID: ble.sessionID, slot: ble.activeDeviceIndex)
                )
                XCTAssertFalse(usbDiag.usesNativeEvents, "USB receiver standard button must diagnose usesNativeEvents=false")
                XCTAssertTrue(bleDiag.usesNativeEvents, "BLE direct standard button must diagnose usesNativeEvents=true while USB receiver is co-attached")

                // Bind the shared standard button -> USB hardware bit0 MUST flip to 1 while BLE stays bit0 == 0!
                LogiCenter.shared.setUsage(source: .buttonBinding, codes: [stdMosCode])
                drainMainQueue()
                pumpMainRunLoop(for: 0.45)
                _ = try refreshReportingAndWait()
                let afterBind = readyHIDPPSnapshots()
                if let usbAfter = afterBind.first(where: { $0.sessionID == usb.sessionID }),
                   let bleAfter = afterBind.first(where: { $0.sessionID == ble.sessionID }) {
                    XCTAssertTrue(
                        readReportingBit0(snapshot: usbAfter, cid: stdCID),
                        "USB receiver must divert bound standard button CID 0x\(String(format: "%04X", stdCID))"
                    )
                    XCTAssertFalse(
                        readReportingBit0(snapshot: bleAfter, cid: stdCID),
                        "BLE direct mouse must keep standard button CID 0x\(String(format: "%04X", stdCID)) native (bit0=0)"
                    )
                }
                LogiCenter.shared.setUsage(source: .buttonBinding, codes: [])
                drainMainQueue()
                pumpMainRunLoop(for: 0.45)
            }
        }

        // Simultaneous recording mode round-trip across ALL ready devices.
        let trackedControlsBySession: [(sessionID: UUID, cid: UInt16)] = initialReady.compactMap { snap in
            guard let ctrl = selectSafeDivertableControl(in: snap) else { return nil }
            return (snap.sessionID, ctrl.cid)
        }
        try XCTSkipUnless(trackedControlsBySession.count >= 2, "Need >= 2 devices with clean non-primary HID++ controls")

        defer {
            if LogiCenter.shared.isRecording {
                LogiCenter.shared.endKeyRecording()
                drainMainQueue()
                pumpMainRunLoop(for: 0.4)
            }
        }

        LogiCenter.shared.beginKeyRecording(includingPrimaryButtons: false)
        drainMainQueue()
        pumpMainRunLoop(for: 0.5)
        _ = try refreshReportingAndWait()
        let duringRec = readyHIDPPSnapshots()
        for item in trackedControlsBySession {
            guard let snap = duringRec.first(where: { $0.sessionID == item.sessionID }) else {
                XCTFail("Missing ready session \(item.sessionID) during multi-device recording")
                continue
            }
            XCTAssertTrue(
                readReportingBit0(snapshot: snap, cid: item.cid),
                "Device \(snap.deviceInfo.name) must divert CID 0x\(String(format: "%04X", item.cid)) during recording"
            )
        }

        LogiCenter.shared.endKeyRecording()
        drainMainQueue()
        pumpMainRunLoop(for: 0.5)
        _ = try refreshReportingAndWait()
        let afterRec = readyHIDPPSnapshots()
        for item in trackedControlsBySession {
            guard let snap = afterRec.first(where: { $0.sessionID == item.sessionID }) else { continue }
            XCTAssertFalse(
                readReportingBit0(snapshot: snap, cid: item.cid),
                "Device \(snap.deviceInfo.name) must restore CID 0x\(String(format: "%04X", item.cid)) to bit0=0 after endKeyRecording()"
            )
        }

        // Multi-device stop() hardware restore: divert on ALL devices, call stop(), restart, verify ALL hardware bit0==0.
        let mosCodes = Set(trackedControlsBySession.map { LogiCIDDirectory.toMosCode($0.cid) })
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: mosCodes)
        drainMainQueue()
        pumpMainRunLoop(for: 0.5)
        _ = try refreshReportingAndWait()
        let beforeStop = readyHIDPPSnapshots()
        for item in trackedControlsBySession {
            if let snap = beforeStop.first(where: { $0.sessionID == item.sessionID }) {
                XCTAssertTrue(
                    readReportingBit0(snapshot: snap, cid: item.cid),
                    "Precondition: \(snap.deviceInfo.name) must be diverted before stop()"
                )
            }
        }

        LogiCenter.shared.stop()
        clearAllRegistryUsages()
        drainMainQueue()
        pumpMainRunLoop(for: 0.5)

        _ = try waitForReadyHIDPPSession(forceRestart: false)
        let restartDeadline = Date(timeIntervalSinceNow: 10.0)
        while readyHIDPPSnapshots().count < initialReady.count && Date() < restartDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        let afterRestart = readyHIDPPSnapshots()
        XCTAssertGreaterThanOrEqual(afterRestart.count, 2, "All multi-device sessions must come back after stop() + start()")
        for snap in afterRestart {
            if let matchedOrig = initialReady.first(where: { $0.deviceInfo.productId == snap.deviceInfo.productId && $0.connectionMode == snap.connectionMode }),
               let item = trackedControlsBySession.first(where: { $0.sessionID == matchedOrig.sessionID }) {
                XCTAssertFalse(
                    readReportingBit0(snapshot: snap, cid: item.cid),
                    "Device \(snap.deviceInfo.name) must have hardware bit0=0 after multi-device stop()"
                )
            }
        }
        print("[LogiDeviceTest] Multi-device coexistence, cross-transport isolation, recording & stop() restore PASSED across \(afterRestart.count) physical devices")
    }
}
