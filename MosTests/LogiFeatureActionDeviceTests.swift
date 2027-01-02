import XCTest
@testable import Mos_Debug

/// Tier 3b — real hardware feature action verification (AdjustableDPI 0x2201).
/// Reads current hardware DPI and supported steps without mutation, executes one
/// real `executeDPICycle` step, reads back the hardware register to assert the exact
/// adjacent step took effect, then cycles back and asserts exact restoration.
final class LogiFeatureActionDeviceTests: LogiDeviceIntegrationBase {

    private func probeHardwareDPI(productIDFilter: UInt16? = nil, timeout: TimeInterval = 8.0) -> LogiDeviceSession.DebugDPIProbeResult? {
        var result: LogiDeviceSession.DebugDPIProbeResult?
        LogiCenter.shared.probePrimaryDPIStateForTests(productIDFilter: productIDFilter, timeout: timeout) { probed in
            result = probed
        }
        let deadline = Date(timeIntervalSinceNow: timeout + 1.0)
        while result == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return result
    }

    @discardableResult
    private func forceRestoreHardwareDPI(_ dpi: UInt16, productIDFilter: UInt16? = nil, timeout: TimeInterval = 6.0) -> Bool {
        var done: Bool?
        LogiCenter.shared.setPrimaryDPIForTests(dpi, productIDFilter: productIDFilter, timeout: timeout) { ok in
            done = ok
        }
        let deadline = Date(timeIntervalSinceNow: timeout + 1.0)
        while done == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return done ?? false
    }

    func testDPICycleHardwareReadBackAndExactRestore() throws {
        _ = try waitForReadyHIDPPSession(forceRestart: true)
        let pidFilter = Self.targetProductIDFilter
        let targetSessionID = LogiCenter.shared.primarySessionIDForTests(productIDFilter: pidFilter)

        guard let initial = probeHardwareDPI(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("DPI probe timed out before receiving a response")
            return
        }

        let minDPI = initial.steps.min() ?? 0
        let maxDPI = initial.steps.max() ?? 0
        print("[LogiDeviceTest] DPI probe: supported=\(initial.supported) current=\(initial.currentDPI) range=\(minDPI)-\(maxDPI) stepSize=\(initial.stepSize) levels=\(initial.steps.count)")
        if !initial.supported || initial.steps.count < 2 || initial.currentDPI == 0 {
            dumpRecentHIDPPLog(label: "dpi-probe-empty", maxLines: 50)
        }

        try XCTSkipUnless(
            initial.supported && initial.steps.count >= 2 && initial.currentDPI > 0,
            "Device does not expose AdjustableDPI (0x2201) with >= 2 steps"
        )

        let sortedSteps = initial.steps.sorted()
        let firstDirection: Direction
        let restoreDirection: Direction
        let expectedSteppedDPI: UInt16

        if let nextUp = sortedSteps.first(where: { $0 > initial.currentDPI }) {
            firstDirection = .up
            restoreDirection = .down
            expectedSteppedDPI = nextUp
        } else if let nextDown = sortedSteps.last(where: { $0 < initial.currentDPI }) {
            firstDirection = .down
            restoreDirection = .up
            expectedSteppedDPI = nextDown
        } else {
            throw XCTSkip("No adjacent DPI step available from currentDPI=\(initial.currentDPI)")
        }

        var lastConfirmedDPI = initial.currentDPI
        defer {
            if lastConfirmedDPI != initial.currentDPI {
                let ok = forceRestoreHardwareDPI(initial.currentDPI, productIDFilter: pidFilter)
                print("[LogiDeviceTest] Safety DPI restore to \(initial.currentDPI): \(ok ? "OK" : "FAILED")")
            }
        }

        // 1. Execute production executeDPICycle in firstDirection (pump main RunLoop; NEVER Thread.sleep!)
        if let pidFilter {
            LogiCenter.shared.executeDPICycleForTests(direction: firstDirection, productIDFilter: pidFilter)
        } else {
            LogiCenter.shared.executeDPICycle(direction: firstDirection)
        }
        pumpMainRunLoop(for: 0.5)

        guard let afterStep = probeHardwareDPI(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("DPI read-back after executeDPICycle(\(firstDirection)) timed out")
            return
        }
        lastConfirmedDPI = afterStep.currentDPI
        XCTAssertEqual(
            afterStep.currentDPI,
            expectedSteppedDPI,
            "Hardware DPI register must advance from \(initial.currentDPI) to \(expectedSteppedDPI) after executeDPICycle(\(firstDirection))"
        )
        if let targetSessionID,
           let snap = readyHIDPPSnapshots().first(where: { $0.sessionID == targetSessionID }) {
            XCTAssertEqual(
                snap.currentDPI,
                expectedSteppedDPI,
                "LogiDeviceSessionSnapshot.currentDPI must stay synced with hardware DPI on the targeted session"
            )
        }

        // 2. Execute production executeDPICycle in restoreDirection and confirm exact restore.
        if let pidFilter {
            LogiCenter.shared.executeDPICycleForTests(direction: restoreDirection, productIDFilter: pidFilter)
        } else {
            LogiCenter.shared.executeDPICycle(direction: restoreDirection)
        }
        pumpMainRunLoop(for: 0.5)

        guard let afterRestore = probeHardwareDPI(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("DPI read-back after executeDPICycle(\(restoreDirection)) timed out")
            return
        }
        lastConfirmedDPI = afterRestore.currentDPI
        XCTAssertEqual(
            afterRestore.currentDPI,
            initial.currentDPI,
            "Hardware DPI register must restore exactly to \(initial.currentDPI) after executeDPICycle(\(restoreDirection))"
        )
        print("[LogiDeviceTest] Hardware DPI round-trip PASSED: \(initial.currentDPI) -> \(afterStep.currentDPI) -> \(afterRestore.currentDPI)")
    }

    private func probeHardwareSmartShift(productIDFilter: UInt16? = nil, timeout: TimeInterval = 8.0) -> LogiDeviceSession.DebugSmartShiftProbeResult? {
        var result: LogiDeviceSession.DebugSmartShiftProbeResult?
        LogiCenter.shared.probePrimarySmartShiftModeForTests(productIDFilter: productIDFilter, timeout: timeout) { probed in
            result = probed
        }
        let deadline = Date(timeIntervalSinceNow: timeout + 1.0)
        while result == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return result
    }

    @discardableResult
    private func forceRestoreHardwareSmartShift(_ mode: UInt8, productIDFilter: UInt16? = nil, timeout: TimeInterval = 6.0) -> Bool {
        var done: Bool?
        LogiCenter.shared.setPrimarySmartShiftModeForTests(mode, productIDFilter: productIDFilter, timeout: timeout) { ok in
            done = ok
        }
        let deadline = Date(timeIntervalSinceNow: timeout + 1.0)
        while done == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return done ?? false
    }

    func testSmartShiftToggleHardwareReadBackAndExactRestore() throws {
        _ = try waitForReadyHIDPPSession(forceRestart: true)
        let pidFilter = Self.targetProductIDFilter

        guard let initial = probeHardwareSmartShift(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("SmartShift probe timed out before receiving a response")
            return
        }
        print("[LogiDeviceTest] SmartShift probe: supported=\(initial.supported) enhanced=\(initial.enhanced) mode=\(initial.mode)")
        try XCTSkipUnless(
            initial.supported && (initial.mode == 1 || initial.mode == 2),
            "Device does not expose SmartShift (0x2111 / 0x2110)"
        )

        let expectedToggledMode: UInt8 = (initial.mode == 2) ? 1 : 2
        var lastConfirmedMode = initial.mode
        defer {
            if lastConfirmedMode != initial.mode {
                let ok = forceRestoreHardwareSmartShift(initial.mode, productIDFilter: pidFilter)
                print("[LogiDeviceTest] Safety SmartShift restore to mode=\(initial.mode): \(ok ? "OK" : "FAILED")")
            }
        }

        // 1. Toggle SmartShift via production facade and read back hardware register
        if let pidFilter {
            LogiCenter.shared.executeSmartShiftToggleForTests(productIDFilter: pidFilter)
        } else {
            LogiCenter.shared.executeSmartShiftToggle()
        }
        pumpMainRunLoop(for: 0.5)

        guard let afterToggle = probeHardwareSmartShift(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("SmartShift read-back after first executeSmartShiftToggle() timed out")
            return
        }
        lastConfirmedMode = afterToggle.mode
        XCTAssertEqual(
            afterToggle.mode,
            expectedToggledMode,
            "Hardware SmartShift mode must flip from \(initial.mode) to \(expectedToggledMode)"
        )

        // 2. Toggle back and verify exact restore
        if let pidFilter {
            LogiCenter.shared.executeSmartShiftToggleForTests(productIDFilter: pidFilter)
        } else {
            LogiCenter.shared.executeSmartShiftToggle()
        }
        pumpMainRunLoop(for: 0.5)

        guard let afterRestore = probeHardwareSmartShift(productIDFilter: pidFilter, timeout: 8.0) else {
            XCTFail("SmartShift read-back after second executeSmartShiftToggle() timed out")
            return
        }
        lastConfirmedMode = afterRestore.mode
        XCTAssertEqual(
            afterRestore.mode,
            initial.mode,
            "Hardware SmartShift mode must restore exactly to \(initial.mode)"
        )
        print("[LogiDeviceTest] Hardware SmartShift round-trip PASSED (\(initial.enhanced ? "0x2111" : "0x2110")): mode \(initial.mode) -> \(afterToggle.mode) -> \(afterRestore.mode)")
    }
}
