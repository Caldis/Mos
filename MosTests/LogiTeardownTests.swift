import XCTest
@testable import Mos_Debug

final class LogiTeardownTests: XCTestCase {

    private var savedBridge: LogiExternalBridge!

    override func setUp() {
        super.setUp()
        savedBridge = LogiCenter.shared.externalBridge
    }

    override func tearDown() {
        LogiCenter.shared.endKeyRecording()
        LogiCenter.shared.installBridge(savedBridge)
        super.tearDown()
    }

    // MARK: - Multi-slot teardown, usage projection, ACK isolation & recording guard

    func testMultiSlotTeardown_cancelsActiveButtonsAndUndivertsAllManagedSlots() {
        let fakeBridge = FakeLogiExternalBridge()
        LogiCenter.shared.installBridge(fakeBridge)

        var sentReports: [[UInt8]] = []
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { sentReports.append($0) }

        // Seed two managed mice on Slot 1 and Slot 2, both holding Back (0x0053) and diverted.
        session.configureSlotForTests(
            slot: 1,
            divertableCIDs: [0x0053, 0x0056],
            activePressedCIDs: [0x0053],
            divertedCIDs: [0x0053],
            wirelessPID: 0xB034
        )
        session.configureSlotForTests(
            slot: 2,
            divertableCIDs: [0x0053, 0x0056],
            activePressedCIDs: [0x0053],
            divertedCIDs: [0x0053, 0x0056],
            wirelessPID: 0xB025
        )

        session.teardown()

        // 1. Both slots must emit explicit cancelButton (NOT physical dispatch) with .cancelDeviceDisconnect
        let cancelledDevices = fakeBridge.calls.compactMap { call -> RuntimeDeviceID? in
            if case .cancelButton(let event, let reason) = call {
                XCTAssertEqual(reason, .cancelDeviceDisconnect)
                XCTAssertEqual(event.code, 1006)
                return event.runtimeDeviceID
            }
            return nil
        }
        XCTAssertEqual(cancelledDevices.count, 2)
        XCTAssertTrue(cancelledDevices.contains(.hidPP(sessionID: session.sessionID, slot: 1)))
        XCTAssertTrue(cancelledDevices.contains(.hidPP(sessionID: session.sessionID, slot: 2)))

        // 2. Undivert reports must be sent to BOTH Slot 1 and Slot 2 (report[1] == slot)
        let undivertTargets: [(slot: UInt8, cid: UInt16)] = sentReports.compactMap { report in
            guard report.count >= 9, report[2] == 0x09, (report[3] >> 4) == 3 else { return nil }
            let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
            let flags = report[6]
            XCTAssertEqual(flags & 0x01, 0, "Teardown must clear tmpDivert bit")
            return (slot: report[1], cid: cid)
        }
        XCTAssertTrue(undivertTargets.contains(where: { $0.slot == 1 && $0.cid == 0x0053 }))
        XCTAssertTrue(undivertTargets.contains(where: { $0.slot == 2 && $0.cid == 0x0053 }))
        XCTAssertTrue(undivertTargets.contains(where: { $0.slot == 2 && $0.cid == 0x0056 }))
        XCTAssertEqual(session.remainingSlotCountForTests, 0)
    }

    func testMultiSlotApplyUsage_projectsToAllManagedSlotsAndIsolatesPendingAcks() {
        let fakeBridge = FakeLogiExternalBridge()
        LogiCenter.shared.installBridge(fakeBridge)

        var sentReports: [[UInt8]] = []
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { sentReports.append($0) }

        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0053], wirelessPID: 0xB034)
        session.configureSlotForTests(slot: 2, divertableCIDs: [0x0053], wirelessPID: 0xB025)

        // Apply Back (1006) across the receiver while inspection cursor stays on Slot 1
        session.applyUsage([1006])

        XCTAssertEqual(session.divertedCIDsForSlotForTests(1), [0x0053])
        XCTAssertEqual(session.divertedCIDsForSlotForTests(2), [0x0053])

        let divertedSlots = Set(sentReports.map { $0[1] })
        XCTAssertEqual(divertedSlots, [1, 2], "applyUsage must project diverts to all managed receiver slots")

        // Pending ACKs must be isolated by SlotControlKey(slot, cid):
        // consuming Slot 1's ACK must NOT consume Slot 2's pending ACK for the same CID.
        XCTAssertTrue(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x03))
        XCTAssertFalse(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x03))
        XCTAssertTrue(session.consumeAckForTests(slot: 2, cid: 0x0053, flagsByte: 0x03))
    }

    func testApplyUsage_deferredWhileRecordingInProgress() {
        let fakeBridge = FakeLogiExternalBridge()
        LogiCenter.shared.installBridge(fakeBridge)

        var sentReports: [[UInt8]] = []
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { sentReports.append($0) }
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0053, 0x0056])

        LogiCenter.shared.beginKeyRecording(includingPrimaryButtons: false)
        sentReports.removeAll()

        // Normal usage update during recording must NOT mutate hardware diverts
        session.applyUsage([1006])
        XCTAssertTrue(sentReports.isEmpty, "applyUsage must defer hardware writes while key recording is active")
    }

    func testOwnershipKeysForKnownControls_includesAllSlotsWithDistinctSlotField() {
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0053])
        session.configureSlotForTests(slot: 2, divertableCIDs: [0x0053])

        let keys = session.ownershipKeysForKnownControls()
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(Set(keys.map { $0.slot }), [1, 2])
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func testSameSlotConsecutiveOffOnWrites_fifoAckQueueDoesNotMisclassifyEarlierOwnOffAck() {
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0053], divertedCIDs: [0x0053])

        // Rapid OFF -> ON on the same (slot=1, cid=0x0053)
        session.applyUsage([])      // emits OFF (flagsByte=0x02)
        session.applyUsage([1006])  // emits ON  (flagsByte=0x03)

        // Earlier OFF ACK arrives first, followed by ON ACK -> BOTH must be recognized as own ACKs
        XCTAssertTrue(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x02))
        XCTAssertTrue(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x03))
        XCTAssertFalse(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x03))
    }

    func testUndivertSendFailure_retainsDivertedStateForRetryInsteadOfForgetting() {
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0050, 0x0053], divertedCIDs: [0x0050])

        // Simulate hardware write failure during undivert of primary Left button (0x0050)
        session.testingSendRequestShouldSucceed = false
        session.applyUsage([])

        // State MUST remain marked diverted/lastApplied so retry & teardown will not forget it
        XCTAssertTrue(session.divertedCIDsForSlotForTests(1).contains(0x0050))
        XCTAssertTrue(session.lastAppliedCIDsForSlotForTests(1).contains(0x0050))

        // Recovering send succeeds cleanly on retry/reconcile
        session.testingSendRequestShouldSucceed = true
        session.applyUsage([])
        XCTAssertFalse(session.divertedCIDsForSlotForTests(1).contains(0x0050))
        XCTAssertFalse(session.lastAppliedCIDsForSlotForTests(1).contains(0x0050))
    }

    func testPrimaryUndivertRetryBudgetIsFiniteWhenWritesAlwaysFail() {
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        var sendCount = 0
        session.testingReportSink = { _ in sendCount += 1 }
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0050], divertedCIDs: [0x0050])
        session.testingSendRequestShouldSucceed = false

        // Trigger initial failed OFF of primary Left button (0x0050)
        session.applyUsage([])
        XCTAssertEqual(sendCount, 1)

        // Pump main runloop past 2 retry intervals (2 * 50ms + margin): MUST stop after 1 + 2 = 3 total attempts (no infinite loop)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        XCTAssertEqual(sendCount, 3, "Primary undivert retry budget must be strictly bounded to 2 retries (3 total writes)")
        session.teardown()
    }

    func testRecordingTemporarilyDivert_recordsOnlySuccessfulWritesInLastApplied() {
        let receiverDevice = InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver")
        let session = LogiDeviceSession(
            testingDeviceInfo: receiverDevice,
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(slot: 1, divertableCIDs: [0x0053, 0x00D7], divertedCIDs: [])
        session.testingSendRequestShouldSucceed = false

        session.temporarilyDivertAll(includingPrimaryButtons: false)
        XCTAssertTrue(
            session.lastAppliedCIDsForSlotForTests(1).isEmpty,
            "Failed recording temporary divert writes must not be recorded in lastApplied"
        )
        session.teardown()
    }

    // MARK: - Keyboard interface skip (issue #948)

    /// A Logitech keyboard interface must NOT get a session attached. Attaching
    /// one registers an input-report callback that keeps the keyboard's HID
    /// endpoint active, so it never sleeps and its backlight stays on (#948).
    /// `shouldAttachSession` gates session creation in `deviceConnected`.
    func test_shouldAttachSession_skipsKeyboardInterface() {
        // Generic Desktop (0x0001) Keyboard (0x0006) — e.g. MX Mechanical.
        XCTAssertFalse(
            LogiSessionManager.shouldAttachSession(usagePage: 0x0001, usage: 0x0006),
            "Keyboard interfaces must be skipped so the device can sleep / dim its backlight"
        )
    }

    func test_shouldAttachSession_attachesMouseAndHIDPPInterfaces() {
        // Generic Desktop Mouse (0x0002) — BLE HID++ candidate.
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0x0001, usage: 0x0002))
        // Vendor-specific HID++ interfaces (USB receiver / Bolt / Unifying).
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0xFF00, usage: 0x0000))
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0xFF43, usage: 0x0000))
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0xFFC0, usage: 0x0000))
        // Consumer Control interface some Logi devices also expose.
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0x000C, usage: 0x0001))
    }

    /// Regression guard: the skip must be keyboard-specific, not a blanket drop
    /// of the whole Generic Desktop usage page (which would also drop BLE mice).
    func test_shouldAttachSession_doesNotBlanketDropGenericDesktop() {
        // Generic Desktop Pointer (0x0001) must still attach.
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(usagePage: 0x0001, usage: 0x0001),
                      "Pointer (Generic Desktop) must still attach")
    }

    // MARK: - BLE mice whose PrimaryUsage is Keyboard (M720 Triathlon, 0x046D:0xB015)

    /// Raw `DeviceUsagePairs` captured from an M720 over BLE: Keyboard, Mouse, Pointer, HID++ (0xFF43/0x0202).
    private let m720UsagePairs: [[String: Any]] = [
        ["DeviceUsagePage": 1, "DeviceUsage": 6],
        ["DeviceUsagePage": 1, "DeviceUsage": 2],
        ["DeviceUsagePage": 1, "DeviceUsage": 1],
        ["DeviceUsagePage": 0xFF43, "DeviceUsage": 0x0202],
    ]

    /// MX Mechanical-style keyboard: no Mouse collection.
    private let keyboardUsagePairs: [[String: Any]] = [
        ["DeviceUsagePage": 1, "DeviceUsage": 6],
        ["DeviceUsagePage": 12, "DeviceUsage": 1],
        ["DeviceUsagePage": 0xFF43, "DeviceUsage": 0x0202],
    ]

    func test_hasMouseCollection_readsDeviceUsagePairs() {
        XCTAssertTrue(LogiSessionManager.hasMouseCollection(m720UsagePairs))
        XCTAssertFalse(LogiSessionManager.hasMouseCollection(keyboardUsagePairs))
        XCTAssertFalse(LogiSessionManager.hasMouseCollection(nil))
        XCTAssertFalse(LogiSessionManager.hasMouseCollection("not an array"))
    }

    func test_shouldAttachSession_attachesBLEMouseWithKeyboardPrimaryUsage() {
        XCTAssertTrue(LogiSessionManager.shouldAttachSession(
            usagePage: 0x0001, usage: 0x0006, isBLE: true,
            hasMouseCollection: LogiSessionManager.hasMouseCollection(m720UsagePairs)
        ))
    }

    func test_shouldAttachSession_stillSkipsKeyboardsWithoutMouseCollection() {
        // #948: pure keyboards (BLE or not) keep being skipped.
        XCTAssertFalse(LogiSessionManager.shouldAttachSession(
            usagePage: 0x0001, usage: 0x0006, isBLE: true,
            hasMouseCollection: LogiSessionManager.hasMouseCollection(keyboardUsagePairs)
        ))
        XCTAssertFalse(LogiSessionManager.shouldAttachSession(
            usagePage: 0x0001, usage: 0x0006, isBLE: false, hasMouseCollection: true
        ))
    }

    func test_shouldAttachSession_skipsBLEKeyboardProductIdsEvenWithMouseCollection() {
        func attaches(_ productId: Int) -> Bool {
            return LogiSessionManager.shouldAttachSession(
                usagePage: 0x0001, usage: 0x0006, isBLE: true, productId: productId, hasMouseCollection: true
            )
        }
        // #948: Logitech BLE keyboard PID range stays skipped.
        XCTAssertFalse(attaches(0xB300))
        XCTAssertFalse(attaches(0xB3FF))
        // Neighbouring PIDs, M720 and MX Master 3 still attach.
        XCTAssertTrue(attaches(0xB2FF))
        XCTAssertTrue(attaches(0xB400))
        XCTAssertTrue(attaches(0xB015))
        XCTAssertTrue(attaches(0xB023))
    }

    func test_isHIDPPCandidate_acceptsBLEMouseWithKeyboardPrimaryUsage() {
        XCTAssertTrue(LogiDeviceSession.isHIDPPCandidate(
            isBLE: true, usagePage: 0x0001, usage: 0x0006, hasMouseCollection: true))
        XCTAssertFalse(LogiDeviceSession.isHIDPPCandidate(
            isBLE: true, usagePage: 0x0001, usage: 0x0006, hasMouseCollection: false))
        // Unchanged behavior.
        XCTAssertTrue(LogiDeviceSession.isHIDPPCandidate(
            isBLE: true, usagePage: 0x0001, usage: 0x0002, hasMouseCollection: false))
        XCTAssertFalse(LogiDeviceSession.isHIDPPCandidate(
            isBLE: false, usagePage: 0x0001, usage: 0x0006, hasMouseCollection: true))
        XCTAssertTrue(LogiDeviceSession.isHIDPPCandidate(
            isBLE: false, usagePage: 0xFF00, usage: 0x0001, hasMouseCollection: false))
    }

    func test_session_usesMouseCollectionForHIDPPCandidate() {
        for hasMouseCollection in [true, false] {
            let session = LogiDeviceSession(
                testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xB015, name: "M720 Triathlon"),
                connectionMode: .bleDirect,
                usagePage: 0x0001,
                usage: 0x0006,
                hasMouseCollection: hasMouseCollection,
                transport: "Bluetooth Low Energy",
                initialSlot: 0xFF
            )
            XCTAssertEqual(session.isHIDPPCandidate, hasMouseCollection)
        }
    }

    // MARK: - IOHIDManager partial-open and hard-failure lifecycle

    func test_shouldKeepManagerActive_classifiesOpenResults() {
        XCTAssertTrue(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnSuccess))
        XCTAssertTrue(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnNotPermitted))
        XCTAssertTrue(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnExclusiveAccess))

        XCTAssertFalse(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnError))
        XCTAssertFalse(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnNoMemory))
        XCTAssertFalse(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnNotOpen))
        XCTAssertFalse(LogiSessionManager.shouldKeepManagerActive(afterOpenResult: kIOReturnBusy))
    }

    func test_sessionManager_partialOpenNotPermitted_staysActiveAndStopsCleanly() {
        let manager = LogiSessionManager()
        var scheduleCount = 0
        var openCount = 0
        var teardownCount = 0
        manager.testingHIDManagerOps = LogiSessionManager.TestingHIDManagerOps(
            schedule: { _ in scheduleCount += 1 },
            open: { _ in
                openCount += 1
                return kIOReturnNotPermitted
            },
            teardown: { _ in teardownCount += 1 }
        )
        defer { manager.stop() }

        manager.start()
        XCTAssertTrue(manager.isActive, "Partial kIOReturnNotPermitted open must mark manager active so stop() tears down live 0xFF43 sessions")
        XCTAssertTrue(manager.hasHIDManagerForTests)
        XCTAssertEqual(scheduleCount, 1)
        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(teardownCount, 0)

        // Duplicate start() must be a no-op rather than leaking a second IOHIDManager.
        manager.start()
        XCTAssertEqual(scheduleCount, 1)
        XCTAssertEqual(openCount, 1)

        // stop() must tear down the manager once and reset state.
        manager.stop()
        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(manager.hasHIDManagerForTests)
        XCTAssertEqual(teardownCount, 1)

        // Repeated stop() is a clean no-op.
        manager.stop()
        XCTAssertEqual(teardownCount, 1)
    }

    func test_sessionManager_exclusiveAccessPartialOpen_staysActiveAndStopsCleanly() {
        let manager = LogiSessionManager()
        var teardownCount = 0
        manager.testingHIDManagerOps = LogiSessionManager.TestingHIDManagerOps(
            schedule: { _ in },
            open: { _ in kIOReturnExclusiveAccess },
            teardown: { _ in teardownCount += 1 }
        )
        defer { manager.stop() }

        manager.start()
        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.hasHIDManagerForTests)
        XCTAssertEqual(teardownCount, 0)

        manager.stop()
        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(manager.hasHIDManagerForTests)
        XCTAssertEqual(teardownCount, 1)
    }

    func test_sessionManager_hardOpenFailure_cleansUpManagerImmediatelyAndAllowsRetry() {
        let manager = LogiSessionManager()
        var nextResult: IOReturn = kIOReturnError
        var scheduleCount = 0
        var teardownCount = 0
        manager.testingHIDManagerOps = LogiSessionManager.TestingHIDManagerOps(
            schedule: { _ in scheduleCount += 1 },
            open: { _ in nextResult },
            teardown: { _ in teardownCount += 1 }
        )
        defer { manager.stop() }

        manager.start()
        XCTAssertFalse(manager.isActive, "Hard open failure must not leave manager active")
        XCTAssertFalse(manager.hasHIDManagerForTests, "Hard open failure must release hidManager instead of leaving a half-open manager scheduled")
        XCTAssertEqual(scheduleCount, 1)
        XCTAssertEqual(teardownCount, 1)

        // Subsequent start() after failure recovers cleanly without leaking the failed manager.
        nextResult = kIOReturnSuccess
        manager.start()
        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.hasHIDManagerForTests)
        XCTAssertEqual(scheduleCount, 2)
        XCTAssertEqual(teardownCount, 1)

        manager.stop()
        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(manager.hasHIDManagerForTests)
        XCTAssertEqual(teardownCount, 2)
    }

    func test_sessionTeardown_releasesReportBufferImmediatelyAndIsIdempotent() {
        let session = LogiDeviceSession(
            testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xB034, name: "MX Master 3S"),
            connectionMode: .bleDirect
        )
        session.testingAllocateReportBufferForTeardown()
        XCTAssertTrue(session.testingHasReportBuffer)

        session.teardown()
        XCTAssertFalse(session.testingHasReportBuffer, "teardown() must free reportBufferPtr immediately instead of waiting for deinit")

        // Repeated teardown() is idempotent and must not double-free.
        session.teardown()
        XCTAssertFalse(session.testingHasReportBuffer)
    }

    func test_debugPanelClose_releasesSessionsAndStopsBrailleSpinner() {
        let panel = LogiDebugPanel.shared
        defer { panel.testingHandleWindowWillClose() }

        let initialConsumers = BrailleSpinner.shared.testingActiveConsumers
        weak var weakSession: LogiDeviceSession?

        autoreleasepool {
            let session = LogiDeviceSession(
                testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver"),
                connectionMode: .receiver
            )
            weakSession = session
            panel.testingPopulateDeviceNodes(with: [session])
            panel.testingStartObserving()

            XCTAssertEqual(panel.testingDeviceNodeCount, 1)
            XCTAssertTrue(BrailleSpinner.shared.testingIsTicking)
            XCTAssertEqual(BrailleSpinner.shared.testingActiveConsumers, initialConsumers + 1)

            session.teardown()
            panel.testingHandleWindowWillClose()
        }

        XCTAssertEqual(panel.testingDeviceNodeCount, 0)
        XCTAssertNil(weakSession, "Closing LogiDebugPanel must release retained device sessions")
        XCTAssertEqual(BrailleSpinner.shared.testingActiveConsumers, initialConsumers)
        if initialConsumers == 0 {
            XCTAssertFalse(BrailleSpinner.shared.testingIsTicking, "BrailleSpinner must stop ticking when no observers remain")
        }
    }
}
