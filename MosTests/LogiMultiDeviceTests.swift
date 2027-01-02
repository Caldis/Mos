import XCTest
@testable import Mos_Debug

final class LogiMultiDeviceTests: XCTestCase {

    private var savedBridge: LogiExternalBridge!

    override func setUp() {
        super.setUp()
        savedBridge = LogiCenter.shared.externalBridge
    }

    override func tearDown() {
        LogiCenter.shared.endKeyRecording()
        LogiCenter.shared.installBridge(savedBridge)
        InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
        ScrollCore.shared.cancelAllHIDScrollHotkeys()
        MouseInteractionSessionController.shared.clearAllSessions()
        MouseInteractionSessionController.shared.clearTestingMotionTapHooks()
        ShortcutExecutor.shared.testingKeyboardEventObserver = nil
        super.tearDown()
    }

    private func makeUSBReceiverSession(
        pid: UInt16 = 0xBEE2,
        name: String = "Mos Test Mouse (USB+)",
        slot: UInt8 = 1,
        connected: Bool = true,
        divertableCIDs: [UInt16] = [0x0052, 0x0053, 0x0056, 0x00C4],
        divertedCIDs: Set<UInt16> = [],
        reportingFlagsByCID: [UInt16: UInt8] = [:],
        reprogInitComplete: Bool = true
    ) -> LogiDeviceSession {
        let device = InputDevice(vendorId: 0x046D, productId: pid, name: name)
        let session = LogiDeviceSession(
            testingDeviceInfo: device,
            connectionMode: .receiver,
            usagePage: 0xFF43,
            usage: 0x0202,
            hasMouseCollection: false,
            transport: "USB",
            initialSlot: slot
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(
            slot: slot,
            divertableCIDs: divertableCIDs,
            divertedCIDs: divertedCIDs,
            wirelessPID: 0xB034,
            connected: connected,
            reportingFlagsByCID: reportingFlagsByCID,
            reportingQueried: true,
            reprogInitComplete: reprogInitComplete
        )
        return session
    }

    private func makeBLEDirectSession(
        pid: UInt16 = 0xBEE4,
        name: String = "Mos Test Mouse (Combo)",
        divertableCIDs: [UInt16] = [0x0052, 0x0053, 0x0056, 0x00C4],
        divertedCIDs: Set<UInt16> = [],
        reportingFlagsByCID: [UInt16: UInt8] = [:],
        reprogInitComplete: Bool = true
    ) -> LogiDeviceSession {
        let device = InputDevice(vendorId: 0x046D, productId: pid, name: name)
        let session = LogiDeviceSession(
            testingDeviceInfo: device,
            connectionMode: .bleDirect,
            usagePage: 0x0001,
            usage: 0x0006,
            hasMouseCollection: true,
            transport: "Bluetooth Low Energy",
            initialSlot: 0xFF
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(
            slot: 0xFF,
            divertableCIDs: divertableCIDs,
            divertedCIDs: divertedCIDs,
            connected: true,
            reportingFlagsByCID: reportingFlagsByCID,
            reportingQueried: true,
            reprogInitComplete: reprogInitComplete
        )
        return session
    }

    // MARK: - 1. Same-model disconnect preserves surviving device delivery mode

    func testSameModelDisconnect_preservesSurvivingSessionContendedDeliveryMode() {
        let manager = LogiSessionManager()
        let mouseA = makeBLEDirectSession(pid: 0xB037, name: "MX Anywhere 3S")
        let mouseB = makeBLEDirectSession(pid: 0xB037, name: "MX Anywhere 3S")
        manager.attachSessionForTests(mouseA)
        manager.attachSessionForTests(mouseB)

        let keyA = mouseA.ownershipKey(forCID: 0x00C4)
        let keyB = mouseB.ownershipKey(forCID: 0x00C4)
        XCTAssertNotEqual(keyA, keyB, "Two identical mice must carry distinct session-scoped ownership keys")

        let t0 = Date(timeIntervalSince1970: 1000)
        _ = manager.recordExternalClear(for: keyA, at: t0)
        XCTAssertEqual(manager.recordExternalClear(for: keyA, at: t0.addingTimeInterval(1)), .contended)
        _ = manager.recordExternalClear(for: keyB, at: t0)
        XCTAssertEqual(manager.recordExternalClear(for: keyB, at: t0.addingTimeInterval(1)), .contended)

        // Disconnect Mouse A -> ONLY Mouse A's contended entry may be removed; Mouse B must stay .contended.
        manager.disconnectSessionForTests(mouseA)

        XCTAssertEqual(manager.deliveryMode(for: keyA), .hidpp, "Disconnected mouse A mode must be cleaned up")
        XCTAssertEqual(manager.deliveryMode(for: keyB), .contended, "Surviving identical mouse B must retain .contended mode")
    }

    // MARK: - 2. Targeted runtimeDeviceID & deviceFilter diagnosis isolate BLE from co-attached USB receiver

    func testButtonCaptureDiagnosis_targetedByRuntimeDeviceID_isolatesBLEFromConnectedReceiver() {
        let manager = LogiSessionManager()
        let usb = makeUSBReceiverSession(
            pid: 0xBEE2,
            name: "Mos Test Mouse (USB+)",
            reportingFlagsByCID: [0x0053: 0x00, 0x00C4: 0x00]
        )
        let ble = makeBLEDirectSession(
            pid: 0xBEE4,
            name: "Mos Test Mouse (Combo)",
            reportingFlagsByCID: [0x0053: 0x00, 0x00C4: 0x00]
        )
        manager.attachSessionForTests(usb)
        manager.attachSessionForTests(ble)

        let backMosCode = LogiCIDDirectory.toMosCode(0x0053)
        let smartShiftMosCode = LogiCIDDirectory.toMosCode(0x00C4)

        // Recording on BLE mouse while USB Bolt is connected must diagnose BLE (usesNativeEvents=true).
        let bleBackDiag = manager.buttonCaptureDiagnosis(
            forMosCode: backMosCode,
            runtimeDeviceID: .hidPP(sessionID: ble.sessionID, slot: 0xFF)
        )
        XCTAssertEqual(bleBackDiag.ownershipKey?.transport, .bleDirect)
        XCTAssertTrue(bleBackDiag.usesNativeEvents)

        let usbBackDiag = manager.buttonCaptureDiagnosis(
            forMosCode: backMosCode,
            runtimeDeviceID: .hidPP(sessionID: usb.sessionID, slot: 1)
        )
        XCTAssertEqual(usbBackDiag.ownershipKey?.transport, .receiver)
        XCTAssertFalse(usbBackDiag.usesNativeEvents)

        // Recording BLE HID++-only control (SmartShift) while USB Bolt is attached must still surface BLE risk.
        let bleSmartDiag = manager.buttonCaptureDiagnosis(
            forMosCode: smartShiftMosCode,
            runtimeDeviceID: .hidPP(sessionID: ble.sessionID, slot: 0xFF)
        )
        XCTAssertEqual(ButtonCapturePresentationStatus.from(bleSmartDiag), .bleHIDPPUnstable)

        let usbSmartDiag = manager.buttonCaptureDiagnosis(
            forMosCode: smartShiftMosCode,
            runtimeDeviceID: .hidPP(sessionID: usb.sessionID, slot: 1)
        )
        XCTAssertEqual(ButtonCapturePresentationStatus.from(usbSmartDiag), .normal)
    }

    func testButtonCaptureDiagnosis_targetedByDeviceFilter_respectsBoundMouseAndOfflineMouse() {
        let manager = LogiSessionManager()
        let usb = makeUSBReceiverSession(pid: 0xBEE2, name: "Mos Test Mouse (USB+)")
        let ble = makeBLEDirectSession(pid: 0xBEE4, name: "Mos Test Mouse (Combo)")
        manager.attachSessionForTests(usb)
        manager.attachSessionForTests(ble)

        let backMosCode = LogiCIDDirectory.toMosCode(0x0053)
        let bleFilter = DeviceFilter(vendorId: 0x046D, productId: 0xBEE4)
        let offlineFilter = DeviceFilter(vendorId: 0x046D, productId: 0xDEAD)

        let filteredBLE = manager.buttonCaptureDiagnosis(forMosCode: backMosCode, deviceFilter: bleFilter)
        XCTAssertEqual(filteredBLE.ownershipKey?.transport, .bleDirect)
        XCTAssertTrue(filteredBLE.usesNativeEvents)

        let filteredOffline = manager.buttonCaptureDiagnosis(forMosCode: backMosCode, deviceFilter: offlineFilter)
        XCTAssertEqual(filteredOffline.ownership, .unknown)
        XCTAssertNil(filteredOffline.ownershipKey)
    }

    // MARK: - 3. Multi-device conflict preservation & multi-slot receiver inspection

    func testButtonCaptureDiagnosis_surfacesForeignConflictOverClearHigherRankReceiver() {
        let manager = LogiSessionManager()
        // USB receiver is clear (higher transport rank 0), BLE mouse has external foreign divert (bit0=1, mosOwns=false).
        let usb = makeUSBReceiverSession(
            pid: 0xBEE2,
            reportingFlagsByCID: [0x00C4: 0x00]
        )
        let ble = makeBLEDirectSession(
            pid: 0xBEE4,
            divertedCIDs: [],
            reportingFlagsByCID: [0x00C4: 0x01]
        )
        manager.attachSessionForTests(usb)
        manager.attachSessionForTests(ble)

        let smartShiftCode = LogiCIDDirectory.toMosCode(0x00C4)
        let diagnosis = manager.buttonCaptureDiagnosis(forMosCode: smartShiftCode)
        XCTAssertEqual(diagnosis.ownership, .foreignDivert, "A clear USB receiver must not mask a real foreign conflict on BLE")
        XCTAssertEqual(diagnosis.ownershipKey?.transport, .bleDirect)
    }

    func testButtonCaptureDiagnosis_multiSlotReceiverFindsControlAndConflictOnNonCursorSlot() {
        let manager = LogiSessionManager()
        let receiver = makeUSBReceiverSession(
            pid: 0xC548,
            name: "Logi Bolt Receiver",
            slot: 1,
            divertableCIDs: [0x0053],
            reportingFlagsByCID: [0x0053: 0x00]
        )
        // Slot 2 (not the inspection cursor!) carries Gesture 0x00C3 with foreign divert.
        receiver.configureSlotForTests(
            slot: 2,
            divertableCIDs: [0x0053, 0x00C3],
            divertedCIDs: [],
            wirelessPID: 0xB025,
            connected: true,
            reportingFlagsByCID: [0x0053: 0x00, 0x00C3: 0x01],
            reportingQueried: true
        )
        manager.attachSessionForTests(receiver)

        let gestureCode = LogiCIDDirectory.toMosCode(0x00C3)
        let diagnosis = manager.buttonCaptureDiagnosis(forMosCode: gestureCode)
        XCTAssertEqual(diagnosis.ownership, .foreignDivert)
        XCTAssertEqual(diagnosis.ownershipKey?.slot, 2)
    }

    // MARK: - 4. Deterministic primarySession selection & interaction affinity

    func testPrimarySession_prefersActiveConnectedAndLastInteractedDeterministically() {
        let managerA = LogiSessionManager()
        let managerB = LogiSessionManager()

        let disconnectedReceiver = makeUSBReceiverSession(pid: 0xC548, name: "Idle Bolt", connected: false)
        let liveBLE = makeBLEDirectSession(pid: 0xBEE4, name: "Live BLE")
        managerA.attachSessionForTests(disconnectedReceiver)
        managerA.attachSessionForTests(liveBLE)
        XCTAssertEqual(
            managerA.primarySession()?.sessionID,
            liveBLE.sessionID,
            "Active connected BLE mouse must beat a disconnected USB receiver"
        )

        // Two equally ready connected devices: insertion order must not affect deterministic selection.
        let mouse1 = makeBLEDirectSession(pid: 0xB034, name: "Mouse Alpha")
        let mouse2 = makeBLEDirectSession(pid: 0xB037, name: "Mouse Beta")
        managerB.attachSessionForTests(mouse2)
        managerB.attachSessionForTests(mouse1)
        XCTAssertEqual(managerB.primarySession()?.sessionID, mouse1.sessionID, "Lower PID wins deterministically before interaction")

        // User interacts with mouse2 -> primarySession tracks mouse2 without random drift.
        managerB.noteSessionInteraction(mouse2.sessionID)
        XCTAssertEqual(managerB.primarySession()?.sessionID, mouse2.sessionID)

        // Disconnecting mouse2 clears lastInteractedSessionID and cleanly falls back to mouse1.
        managerB.disconnectSessionForTests(mouse2)
        XCTAssertEqual(managerB.primarySession()?.sessionID, mouse1.sessionID)
    }

    // MARK: - 5. Per-session refreshReportingStates throttling

    func testRefreshReportingStates_perSessionThrottleDoesNotStarveNewlyAttachedDevice() {
        let manager = LogiSessionManager()
        var reportsA = 0
        var reportsB = 0

        let mouseA = makeUSBReceiverSession(pid: 0xBEE2, name: "Mouse A", divertableCIDs: [0x0053])
        mouseA.testingReportSink = { _ in reportsA += 1 }
        let mouseB = makeBLEDirectSession(pid: 0xBEE4, name: "Mouse B", divertableCIDs: [0x0053])
        mouseB.testingReportSink = { _ in reportsB += 1 }

        manager.attachSessionForTests(mouseA)

        let t0 = Date(timeIntervalSince1970: 2000)
        manager.refreshReportingStates(now: t0)
        XCTAssertGreaterThan(reportsA, 0, "Mouse A should send GetControlReporting on first refresh")
        let countAAfterFirst = reportsA

        // 2 seconds later (inside 10s throttle window), Mouse B attaches and UI refreshes.
        manager.attachSessionForTests(mouseB)
        manager.refreshReportingStates(now: t0.addingTimeInterval(2))

        XCTAssertEqual(reportsA, countAAfterFirst, "Mouse A must stay throttled within 10s window")
        XCTAssertGreaterThan(reportsB, 0, "Newly attached Mouse B must NOT be starved by Mouse A's throttle timestamp")

        mouseA.teardown()
        mouseB.teardown()
    }

    // MARK: - 6. Cross-device concurrent scroll hotkey & disconnect isolation

    func testCrossDeviceConcurrentScrollHotkeyAndDisconnect_isolatesPerRuntimeDeviceID() {
        let devA: RuntimeDeviceID = .hidPP(sessionID: UUID(), slot: 1)
        let devB: RuntimeDeviceID = .hidPP(sessionID: UUID(), slot: 0xFF)
        let code: UInt16 = 1006  // Back

        // Configure virtual modifier hold (Left Shift = keyCode 56) via InputProcessor (hermetic observers, zero desktop injection):
        MouseInteractionSessionController.shared.setTestingMotionTapHooks()
        ShortcutExecutor.shared.testingKeyboardEventObserver = { _ in }
        let processor = InputProcessor.shared
        var modBinding = ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: code, modifiers: 0, deviceFilter: nil),
            systemShortcutName: "custom::56:0",
            isEnabled: true
        )
        modBinding.prepareCustomCache()

        let deviceInfoA = InputDevice(vendorId: 0x046D, productId: 0xBEE2, name: "Mouse A")
        let deviceInfoB = InputDevice(vendorId: 0x046D, productId: 0xBEE4, name: "Mouse B")

        let downA = InputEvent(type: .mouse, code: code, modifiers: [], phase: .down, source: .hidPP, device: deviceInfoA, runtimeDeviceID: devA)
        let downB = InputEvent(type: .mouse, code: code, modifiers: [], phase: .down, source: .hidPP, device: deviceInfoB, runtimeDeviceID: devB)
        let upB = InputEvent(type: .mouse, code: code, modifiers: [], phase: .up, source: .hidPP, device: deviceInfoB, runtimeDeviceID: devB)

        XCTAssertEqual(processor.process(downA, preResolvedBinding: modBinding), .consumed)
        XCTAssertEqual(processor.process(downB, preResolvedBinding: modBinding), .consumed)
        XCTAssertNotEqual(processor.activeModifierFlags, 0)

        // Mouse B releases -> Mouse A's virtual Command hold MUST stay active!
        XCTAssertEqual(processor.process(upB), .consumed)
        XCTAssertTrue(processor.hasActiveSession(device: devA, type: .mouse, code: code))
        XCTAssertFalse(processor.hasActiveSession(device: devB, type: .mouse, code: code))
        XCTAssertNotEqual(processor.activeModifierFlags, 0, "Releasing Mouse B must not clear Mouse A's held virtual modifier")

        // Mouse A disconnects abruptly -> cancelSessions(forDevice: devA) clears virtual modifier cleanly.
        processor.cancelSessions(forDevice: devA, reason: .cancelDeviceDisconnect)
        XCTAssertFalse(processor.hasActiveSession(device: devA, type: .mouse, code: code))
        XCTAssertEqual(processor.activeModifierFlags, 0, "Disconnecting Mouse A must release its held virtual modifier")
    }
}
