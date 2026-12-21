import XCTest
@testable import Mos_Debug

final class LogiSelfTestRunnerTests: XCTestCase {

    private var tempStatusURL: URL!

    override func setUp() {
        super.setUp()
        tempStatusURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mos-interactive-test-\(UUID().uuidString).json")
    }

    override func tearDown() {
        if let url = tempStatusURL {
            try? FileManager.default.removeItem(at: url)
        }
        super.tearDown()
    }

    private func decodeStatusFile() throws -> InteractiveSessionProgressSnapshot {
        let data = try Data(contentsOf: tempStatusURL)
        return try JSONDecoder().decode(InteractiveSessionProgressSnapshot.self, from: data)
    }

    func testRunner_twoPhaseDownUpAutoAdvanceAndRealtimeJSONStatus() throws {
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = LogiSelfTestRunner(
            statusFileURL: tempStatusURL,
            autoAdvanceDelay: 0,
            nowProvider: { fakeNow }
        )

        var updates: [InteractiveSessionProgressSnapshot] = []
        runner.onProgressChange = { updates.append($0) }

        var finished: InteractiveSessionProgressSnapshot?
        let steps = [
            InteractiveButtonStep(cid: 0x00C4, mosCode: 1001, title: "Smart Shift", timeout: 30),
            InteractiveButtonStep(cid: 0x00D7, mosCode: 1002, title: "Virtual Gesture", timeout: 30),
        ]

        runner.start(
            steps: steps,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            autoManageDivert: false,
            observeNotifications: false
        ) { finished = $0 }

        // 1. Initial waiting state written immediately to JSON
        var disk = try decodeStatusFile()
        XCTAssertEqual(disk.status, .running)
        XCTAssertEqual(disk.currentStepIndex, 1)
        XCTAssertEqual(disk.totalSteps, 2)
        XCTAssertEqual(disk.steps[0].state, .waitingDown)
        XCTAssertEqual(disk.steps[1].state, .pending)

        // 2. Wrong button gives live feedback without advancing or failing
        runner.handleRawButtonEvent(mosCode: 1002, cid: 0x00D7, phase: "down")
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.currentStepIndex, 1)
        XCTAssertEqual(disk.steps[0].state, .waitingDown)
        XCTAssertEqual(disk.lastObservedEvent?.cid, "0x00D7")
        XCTAssertTrue(disk.liveFeedback.contains("Virtual Gesture"))

        // 3. Target down transitions waitingDown -> pressedDown
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "down")
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .pressedDown)
        XCTAssertTrue(disk.steps[0].downObserved)
        XCTAssertFalse(disk.steps[0].upObserved)

        // 4. Target up completes step 1 (125ms) and auto-advances to step 2
        fakeNow = fakeNow.addingTimeInterval(0.125)
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "up")
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .passed)
        XCTAssertEqual(disk.steps[0].durationMs, 125)
        XCTAssertEqual(disk.currentStepIndex, 2)
        XCTAssertEqual(disk.steps[1].state, .waitingDown)
        XCTAssertNil(finished)

        // 5. Complete step 2 -> session finishes with .passed
        runner.handleRawButtonEvent(mosCode: 1002, cid: 0x00D7, phase: "down")
        fakeNow = fakeNow.addingTimeInterval(0.080)
        runner.handleRawButtonEvent(mosCode: 1002, cid: 0x00D7, phase: "up")

        disk = try decodeStatusFile()
        XCTAssertEqual(disk.status, .passed)
        XCTAssertEqual(disk.passedCount, 2)
        XCTAssertEqual(disk.skippedCount, 0)
        XCTAssertEqual(disk.failedCount, 0)
        XCTAssertEqual(finished?.status, .passed)
        XCTAssertGreaterThanOrEqual(updates.count, 5)
    }

    func testRunner_timeoutRetrySkipAndCancel() throws {
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = LogiSelfTestRunner(
            statusFileURL: tempStatusURL,
            autoAdvanceDelay: 0,
            nowProvider: { fakeNow }
        )

        let steps = [
            InteractiveButtonStep(cid: 0x00C4, mosCode: 1001, title: "Smart Shift", timeout: 5),
            InteractiveButtonStep(cid: 0x00D7, mosCode: 1002, title: "Virtual Gesture", timeout: 5),
        ]
        runner.start(
            steps: steps,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            autoManageDivert: false,
            observeNotifications: false
        )

        // Advance past 5s timeout -> step 1 marks .failed while allowing retry
        fakeNow = fakeNow.addingTimeInterval(6.0)
        runner.handleCountdownTick()
        var disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .failed)
        XCTAssertEqual(disk.remainingSeconds, 0)

        // Retry resets step 1 to .waitingDown
        runner.retryCurrentStep()
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .waitingDown)
        XCTAssertEqual(disk.remainingSeconds, 5)

        // Skip advances to step 2
        runner.skipCurrentStep()
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .skipped)
        XCTAssertEqual(disk.currentStepIndex, 2)
        XCTAssertEqual(disk.steps[1].state, .waitingDown)

        // Cancel transitions session to .cancelled
        runner.cancel()
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.status, .cancelled)
    }

    func testRunner_partialPassWhenAnyStepSkippedAndExcludesVirtualGestureCID() throws {
        let runner = LogiSelfTestRunner(statusFileURL: tempStatusURL, autoAdvanceDelay: 0)
        let steps = [
            InteractiveButtonStep(cid: 0x00C4, mosCode: 1001, title: "Smart Shift", timeout: 30),
            InteractiveButtonStep(cid: 0x00C3, mosCode: 1000, title: "Gesture", timeout: 30),
        ]
        var finished: InteractiveSessionProgressSnapshot?
        runner.start(
            steps: steps,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            autoManageDivert: false,
            observeNotifications: false
        ) { finished = $0 }

        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "down")
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "up")
        runner.skipCurrentStep()

        let disk = try decodeStatusFile()
        XCTAssertEqual(disk.status, .partial, "Skipping any step must produce .partial, never .passed (all passed)")
        XCTAssertEqual(finished?.status, .partial)
        XCTAssertEqual(disk.passedCount, 1)
        XCTAssertEqual(disk.skippedCount, 1)

        // Verify auto-discovery on BLE builds unified 6-step suite (auto verify -> HID++ -> BLE native -> auto restore)
        // and excludes Virtual Gesture (0x00D7).
        let bleSession = LogiDeviceSession(
            testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xB037, name: "MX Anywhere 3S"),
            connectionMode: .bleDirect,
            initialSlot: 0xFF
        )
        bleSession.configureSlotForTests(slot: 0xFF, divertableCIDs: [0x0052, 0x0053, 0x0056, 0x00C4, 0x00D7])
        let bleSteps = runner.buildInteractiveButtonSteps(from: LogiDeviceSessionSnapshot(session: bleSession))
        XCTAssertEqual(
            bleSteps.map(\.kind),
            [.autoDivertVerify, .hidppButton, .nativeMouseButton, .nativeMouseButton, .nativeMouseButton, .autoDivertRestore]
        )
        XCTAssertEqual(bleSteps.map(\.cid), [0, 0x00C4, 0x0052, 0x0053, 0x0056, 0])
        XCTAssertEqual(bleSteps.compactMap(\.nativeButton), [2, 3, 4])

        // Verify USB Receiver builds HID++ steps without BLE native steps, still excluding 0x00D7.
        let rxSession = LogiDeviceSession(
            testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xC548, name: "Logi Bolt Receiver"),
            connectionMode: .receiver,
            initialSlot: 1
        )
        rxSession.configureSlotForTests(slot: 1, divertableCIDs: [0x0052, 0x0053, 0x00C4, 0x00D7])
        let rxSteps = runner.buildInteractiveButtonSteps(from: LogiDeviceSessionSnapshot(session: rxSession))
        XCTAssertEqual(
            rxSteps.map(\.kind),
            [.autoDivertVerify, .hidppButton, .hidppButton, .hidppButton, .autoDivertRestore]
        )
        XCTAssertEqual(rxSteps.map(\.cid), [0, 0x00C4, 0x0052, 0x0053, 0])
        XCTAssertTrue(rxSteps.compactMap(\.nativeButton).isEmpty)
    }

    func testRunner_unifiedFlowAutoDivertHIDPPBridgeNativeAndRestore() throws {
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        var pendingInputSessions = false
        let runner = LogiSelfTestRunner(
            statusFileURL: tempStatusURL,
            autoAdvanceDelay: 0,
            nowProvider: { fakeNow },
            hasPendingInputSessionsProvider: { pendingInputSessions }
        )

        var verifyCallback: ((LogiSelfTestRunner.HardwareAutoCheckOutcome) -> Void)?
        var restoreCallback: ((LogiSelfTestRunner.HardwareAutoCheckOutcome) -> Void)?
        runner.autoDivertVerifyHandler = { cb in verifyCallback = cb }
        runner.autoDivertRestoreHandler = { cb in restoreCallback = cb }

        let steps = [
            InteractiveButtonStep(kind: .autoDivertVerify, cid: 0, mosCode: 0, title: "Divert Write & Read-Back", timeout: 10),
            InteractiveButtonStep(kind: .hidppButton, cid: 0x00C4, mosCode: 1001, title: "Smart Shift", timeout: 30),
            InteractiveButtonStep(kind: .nativeMouseButton, cid: 0x0053, mosCode: 1006, nativeButton: 3, title: "Back", timeout: 30),
            InteractiveButtonStep(kind: .autoDivertRestore, cid: 0, mosCode: 0, title: "Divert Clear & Restore", timeout: 10),
        ]

        var finished: InteractiveSessionProgressSnapshot?
        runner.start(
            steps: steps,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            autoManageDivert: false,
            observeNotifications: false
        ) { finished = $0 }

        // 1. Auto divert verify starts in .runningAuto
        var disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .runningAuto)
        XCTAssertEqual(disk.steps[0].channel, "AUTO")

        fakeNow = fakeNow.addingTimeInterval(0.420)
        verifyCallback?(LogiSelfTestRunner.HardwareAutoCheckOutcome(passed: true, detail: "HID++ bit0=1 · BLE Native bit0=0"))
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .passed)
        XCTAssertEqual(disk.steps[0].durationMs, 420)
        XCTAssertEqual(disk.steps[0].note, "HID++ bit0=1 · BLE Native bit0=0")
        XCTAssertEqual(disk.currentStepIndex, 2)
        XCTAssertEqual(disk.steps[1].state, .waitingDown)

        // 2. HID++ Smart Shift down -> bridge down -> up -> bridge up (clean release)
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "down")
        runner.handleBridgeDispatchCompleted(mosCode: 1001, cid: 0x00C4, phase: "down", result: "consumed", activeCIDCount: 1)
        fakeNow = fakeNow.addingTimeInterval(0.110)
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "up")
        runner.handleBridgeDispatchCompleted(mosCode: 1001, cid: 0x00C4, phase: "up", result: "consumed", activeCIDCount: 0)

        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[1].state, .passed)
        XCTAssertEqual(disk.steps[1].bridgeResult, "consumed")
        XCTAssertEqual(disk.steps[1].cleanRelease, true)
        XCTAssertEqual(disk.steps[1].durationMs, 110)
        XCTAssertEqual(disk.currentStepIndex, 3)
        XCTAssertEqual(disk.steps[2].state, .waitingDown)

        // 3. BLE Native Back step: wrong native button & wrong channel produce live feedback without advancing
        runner.handleNativeMouseButtonEvent(buttonNumber: 4, phase: "down")
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[2].state, .waitingDown)
        XCTAssertTrue(disk.liveFeedback.contains("Forward"))
        XCTAssertEqual(disk.lastObservedEvent?.channel, "Native #4")

        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "down")
        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[2].state, .waitingDown)
        XCTAssertTrue(disk.liveFeedback.contains("Smart Shift"))

        // Target Native #3 press & release
        runner.handleNativeMouseButtonEvent(buttonNumber: 3, phase: "down")
        fakeNow = fakeNow.addingTimeInterval(0.095)
        runner.handleNativeMouseButtonEvent(buttonNumber: 3, phase: "up")

        disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[2].state, .passed)
        XCTAssertEqual(disk.steps[2].bridgeResult, "native-cgevent")
        XCTAssertEqual(disk.steps[2].cleanRelease, true)
        XCTAssertEqual(disk.steps[2].durationMs, 95)
        XCTAssertEqual(disk.currentStepIndex, 4)
        XCTAssertEqual(disk.steps[3].state, .runningAuto)

        // 4. Auto divert restore completes full session
        fakeNow = fakeNow.addingTimeInterval(0.380)
        restoreCallback?(LogiSelfTestRunner.HardwareAutoCheckOutcome(passed: true, detail: "硬件 bit0=0 已归位"))

        disk = try decodeStatusFile()
        XCTAssertEqual(disk.status, .passed)
        XCTAssertEqual(disk.passedCount, 4)
        XCTAssertEqual(disk.steps[3].state, .passed)
        XCTAssertEqual(disk.steps[3].durationMs, 380)
        XCTAssertEqual(finished?.status, .passed)
        pendingInputSessions = false
    }

    func testRunner_residualActiveCIDFailsCleanReleaseCheck() throws {
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        let runner = LogiSelfTestRunner(
            statusFileURL: tempStatusURL,
            autoAdvanceDelay: 0.5,
            nowProvider: { fakeNow },
            hasPendingInputSessionsProvider: { false }
        )

        let steps = [
            InteractiveButtonStep(kind: .hidppButton, cid: 0x00C4, mosCode: 1001, title: "Smart Shift", timeout: 30),
        ]
        runner.start(
            steps: steps,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            autoManageDivert: false,
            observeNotifications: false
        )

        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "down")
        fakeNow = fakeNow.addingTimeInterval(0.075)
        runner.handleRawButtonEvent(mosCode: 1001, cid: 0x00C4, phase: "up")
        // Simulate residual activeCIDCount == 1 after release
        runner.handleBridgeDispatchCompleted(mosCode: 1001, cid: 0x00C4, phase: "up", result: "consumed", activeCIDCount: 1)

        let disk = try decodeStatusFile()
        XCTAssertEqual(disk.steps[0].state, .failed, "Residual active CID after release must fail clean-release check")
        XCTAssertEqual(disk.steps[0].cleanRelease, false)
        XCTAssertEqual(disk.steps[0].bridgeResult, "consumed")
        runner.cancel()
    }
}
