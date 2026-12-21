import XCTest
@testable import Mos_Debug

final class LogiDiscoveryAndDPITests: XCTestCase {

    private func makeBLETestSession() -> LogiDeviceSession {
        let device = InputDevice(vendorId: 0x046D, productId: 0xB01F, name: "MX Anywhere 2S")
        return LogiDeviceSession(
            testingDeviceInfo: device,
            connectionMode: .bleDirect,
            initialSlot: 0xFF
        )
    }

    private func injectReport(_ session: LogiDeviceSession, _ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { buffer in
            session.handleInputReport(buffer)
        }
    }

    // MARK: - Serialized FIFO IRoot.getFeature discovery

    func testDiscoverFeature_serializesConcurrentRequestsFIFOAndDeduplicates() {
        let session = makeBLETestSession()
        var sentReports: [[UInt8]] = []
        session.testingReportSink = { sentReports.append($0) }
        defer { session.teardown() }

        var results: [(UInt16, UInt8?)] = []
        session.discoverFeatureForTests(featureId: 0x0005) { results.append((0x0005, $0)) }
        session.discoverFeatureForTests(featureId: 0x2201) { results.append((0x2201, $0)) }
        session.discoverFeatureForTests(featureId: 0x2201) { results.append((0x2201, $0)) }

        // Only the first request may be sent on the wire while in flight.
        XCTAssertEqual(sentReports.count, 1)
        XCTAssertEqual(sentReports[0][2], 0x00)
        XCTAssertEqual(sentReports[0][3] >> 4, 0x00)
        XCTAssertEqual(sentReports[0][4], 0x00)
        XCTAssertEqual(sentReports[0][5], 0x05)

        // Reply for 0x0005 -> index 0x04; must resolve 0x0005 and dequeue 0x2201.
        injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x04, 0x00, 0x00])
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].0, 0x0005)
        XCTAssertEqual(results[0].1, 0x04)

        XCTAssertEqual(sentReports.count, 2)
        XCTAssertEqual(sentReports[1][4], 0x22)
        XCTAssertEqual(sentReports[1][5], 0x01)

        // Reply for 0x2201 -> index 0x09; must resolve BOTH deduplicated callbacks without a 3rd wire packet.
        injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x09, 0x00, 0x00])
        XCTAssertEqual(sentReports.count, 2)
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results[1].0, 0x2201)
        XCTAssertEqual(results[1].1, 0x09)
        XCTAssertEqual(results[2].0, 0x2201)
        XCTAssertEqual(results[2].1, 0x09)
    }

    func testDiscoverFeature_ignoresPingResponseAndUnrelatedHIDPPError() {
        let session = makeBLETestSession()
        session.testingReportSink = { _ in }
        defer { session.teardown() }

        var resolved: [UInt8?] = []
        session.discoverFeatureForTests(featureId: 0x2201) { resolved.append($0) }

        // Stray IRoot.Ping (functionId = 1, protocol 4.5) must NOT complete getFeature discovery.
        injectReport(session, [0x11, 0xFF, 0x00, 0x11, 0x04, 0x05, 0x00])
        XCTAssertTrue(resolved.isEmpty)

        // Unrelated HID++ 2.0 error from feature 0x08 func 2 must NOT abort IRoot.getFeature.
        injectReport(session, [0x11, 0xFF, 0xFF, 0x08, 0x21, 0x00, 0x02])
        XCTAssertTrue(resolved.isEmpty)

        // Actual IRoot.getFeature response resolves cleanly.
        injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x0A, 0x00, 0x00])
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0], 0x0A)
    }

    func testDiscoverFeature_hidpp20ErrorOnIRootFailsActiveAndAdvancesQueue() {
        let session = makeBLETestSession()
        var sentReports: [[UInt8]] = []
        session.testingReportSink = { sentReports.append($0) }
        defer { session.teardown() }

        var firstResult: UInt8?? = nil
        var secondResult: UInt8?? = nil
        session.discoverFeatureForTests(featureId: 0x19B0) { firstResult = .some($0) }
        session.discoverFeatureForTests(featureId: 0x2201) { secondResult = .some($0) }
        XCTAssertEqual(sentReports.count, 1)

        // HID++ 2.0 error specifically for IRoot.getFeature (feature 0x00, func 0)
        injectReport(session, [0x11, 0xFF, 0xFF, 0x00, 0x01, 0x00, 0x02])
        XCTAssertEqual(firstResult, .some(nil))
        XCTAssertTrue(secondResult == nil)
        XCTAssertEqual(sentReports.count, 2)
        XCTAssertEqual(sentReports[1][4], 0x22)
        XCTAssertEqual(sentReports[1][5], 0x01)

        injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x0B, 0x00, 0x00])
        XCTAssertEqual(secondResult, .some(0x0B))
    }

    // MARK: - AdjustableDPI (0x2201) parsing and currentDPI sync

    func testParseSensorDPIList_rangeModeAndDiscreteMode() {
        // Range mode: min=200 (0x00C8), step=50 (0xE032), max=4000 (0x0FA0), end=0x0000
        let rangeReport: [UInt8] = [
            0x11, 0xFF, 0x0B, 0x11, 0x00,
            0x00, 0xC8, 0xE0, 0x32, 0x0F, 0xA0, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        let parsedRange = LogiDeviceSession.parseSensorDPIListForTests(rangeReport)
        XCTAssertEqual(parsedRange.stepSize, 50)
        XCTAssertEqual(parsedRange.steps.first, 200)
        XCTAssertEqual(parsedRange.steps.last, 4000)
        XCTAssertEqual(parsedRange.steps.count, 77)

        // Discrete mode: 400, 800, 1600, 3200
        let discreteReport: [UInt8] = [
            0x11, 0xFF, 0x0B, 0x11, 0x00,
            0x01, 0x90, 0x03, 0x20, 0x06, 0x40, 0x0C, 0x80, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        let parsedDiscrete = LogiDeviceSession.parseSensorDPIListForTests(discreteReport)
        XCTAssertEqual(parsedDiscrete.stepSize, 0)
        XCTAssertEqual(parsedDiscrete.steps, [400, 800, 1600, 3200])
    }

    func testExecuteDPICycle_updatesCurrentDPIWhenSendingSetSensorDpi() {
        let session = makeBLETestSession()
        var sentReports: [[UInt8]] = []
        session.testingReportSink = { sentReports.append($0) }
        defer { session.teardown() }

        // 1. Trigger DPI up -> sends IRoot.getFeature(0x2201)
        session.executeDPICycle(direction: .up)
        XCTAssertEqual(sentReports.count, 1)

        // 2. Reply feature 0x2201 at index 0x0B -> sends getSensorDpiList (fn 1)
        injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x0B, 0x00, 0x00])
        XCTAssertEqual(sentReports.count, 2)
        XCTAssertEqual(sentReports[1][2], 0x0B)
        XCTAssertEqual(sentReports[1][3] >> 4, 1)

        // 3. Reply discrete list [400, 800, 1600] -> sends getSensorDpi (fn 2)
        injectReport(session, [
            0x11, 0xFF, 0x0B, 0x11, 0x00,
            0x01, 0x90, 0x03, 0x20, 0x06, 0x40, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ])
        XCTAssertEqual(sentReports.count, 3)
        XCTAssertEqual(sentReports[2][2], 0x0B)
        XCTAssertEqual(sentReports[2][3] >> 4, 2)

        // 4. Reply currentDPI = 800 (0x0320) -> sends setSensorDpi (fn 3) = 1600 (0x0640)
        injectReport(session, [0x11, 0xFF, 0x0B, 0x21, 0x00, 0x03, 0x20])
        XCTAssertEqual(sentReports.count, 4)
        XCTAssertEqual(sentReports[3][2], 0x0B)
        XCTAssertEqual(sentReports[3][3] >> 4, 3)
        XCTAssertEqual(sentReports[3][5], 0x06)
        XCTAssertEqual(sentReports[3][6], 0x40)
        XCTAssertEqual(session.debugCurrentDPI, 1600, "currentDPI must update to newDPI after setSensorDpi succeeds")

        // 5. Echo ACK for setSensorDpi (fn 3) keeps currentDPI synced
        injectReport(session, [0x11, 0xFF, 0x0B, 0x31, 0x00, 0x06, 0x40])
        XCTAssertEqual(session.debugCurrentDPI, 1600)
    }

    // MARK: - Feature cache bijection validation & SmartShift Enhanced (0x2111)

    func testSanitizeFeatureIndexMap_rejectsDuplicateAndZeroIndices() {
        let valid: [UInt16: UInt8] = [0x0005: 0x03, 0x1B04: 0x0A, 0x2201: 0x0E]
        XCTAssertEqual(LogiDeviceSession.sanitizeFeatureIndexMapForTests(valid), valid)

        // Exact corruption pattern observed on MX Anywhere 3S before discovery serialization
        let duplicate: [UInt16: UInt8] = [0x19C0: 0x0E, 0x8060: 0x0E, 0x1B04: 0x0A]
        XCTAssertNil(LogiDeviceSession.sanitizeFeatureIndexMapForTests(duplicate))

        // Index 0 is reserved for IRoot and must never appear in feature map
        let zeroIdx: [UInt16: UInt8] = [0x1B04: 0x00]
        XCTAssertNil(LogiDeviceSession.sanitizeFeatureIndexMapForTests(zeroIdx))
    }

    func testExecuteSmartShiftToggle_supportsEnhanced0x2111AndLegacy0x2110Fallback() {
        // Case A: MX Anywhere 3S / Master 3S / Master 4 with SmartShift Enhanced (0x2111)
        do {
            let session = makeBLETestSession()
            var sentReports: [[UInt8]] = []
            session.testingReportSink = { sentReports.append($0) }
            defer { session.teardown() }

            session.executeSmartShiftToggle()
            XCTAssertEqual(sentReports.count, 1)
            XCTAssertEqual(sentReports[0][4], 0x21)
            XCTAssertEqual(sentReports[0][5], 0x11)

            // IRoot replies 0x2111 at index 0x0F -> sends fn1 getStatus
            injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x0F, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 2)
            XCTAssertEqual(sentReports[1][2], 0x0F)
            XCTAssertEqual(sentReports[1][3] >> 4, 1)

            // fn1 status replies mode=2 (ratchet), autoDisengage=0x10, torque=50 -> sends fn2 setState [1, 0, 0]
            injectReport(session, [0x11, 0xFF, 0x0F, 0x11, 0x02, 0x10, 0x32])
            XCTAssertEqual(sentReports.count, 3)
            XCTAssertEqual(sentReports[2][2], 0x0F)
            XCTAssertEqual(sentReports[2][3] >> 4, 2)
            XCTAssertEqual(sentReports[2][4], 0x01)
            XCTAssertEqual(sentReports[2][5], 0x00)
            XCTAssertEqual(sentReports[2][6], 0x00)
            XCTAssertEqual(session.debugScrollForceStatus?.mode, 1)
        }

        // Case B: Older device without 0x2111 falls back cleanly to 0x2110
        do {
            let session = makeBLETestSession()
            var sentReports: [[UInt8]] = []
            session.testingReportSink = { sentReports.append($0) }
            defer { session.teardown() }

            session.executeSmartShiftToggle()
            XCTAssertEqual(sentReports.count, 1)
            // 0x2111 not found (index 0) -> automatically queries 0x2110
            injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x00, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 2)
            XCTAssertEqual(sentReports[1][4], 0x21)
            XCTAssertEqual(sentReports[1][5], 0x10)

            // 0x2110 found at index 0x0C -> sends fn0 getMode
            injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x0C, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 3)
            XCTAssertEqual(sentReports[2][2], 0x0C)
            XCTAssertEqual(sentReports[2][3] >> 4, 0)

            // fn0 mode=1 (freewheel) -> sends fn1 setMode [2]
            injectReport(session, [0x11, 0xFF, 0x0C, 0x01, 0x01, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 4)
            XCTAssertEqual(sentReports[3][2], 0x0C)
            XCTAssertEqual(sentReports[3][3] >> 4, 1)
            XCTAssertEqual(sentReports[3][4], 0x02)
        }
    }

    func testHiResScrollThumbWheelAndPointerSpeedUseUnshifted4BitFunctionIDs() {
        // HiResScroll (0x2121): getWheelMode=fn1 (byte3=0x11), setWheelMode=fn2 (byte3=0x21)
        do {
            let session = makeBLETestSession()
            var sentReports: [[UInt8]] = []
            session.testingReportSink = { sentReports.append($0) }
            defer { session.teardown() }

            session.executeLogiActionForTests("logiHiResScrollToggle")
            XCTAssertEqual(sentReports.count, 1)
            injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x07, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 2)
            XCTAssertEqual(sentReports[1][2], 0x07)
            XCTAssertEqual(sentReports[1][3] >> 4, 1, "HiResWheel getWheelMode must use functionId=1, not pre-shifted 0x10")

            injectReport(session, [0x11, 0xFF, 0x07, 0x11, 0x02, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 3)
            XCTAssertEqual(sentReports[2][2], 0x07)
            XCTAssertEqual(sentReports[2][3] >> 4, 2, "HiResWheel setWheelMode must use functionId=2, not pre-shifted 0x20")
            XCTAssertEqual(sentReports[2][4], 0x00)
        }

        // PointerSpeed (0x2205): getPointerSpeed=fn0 (byte3=0x01), setPointerSpeed=fn1 (byte3=0x11)
        do {
            let session = makeBLETestSession()
            var sentReports: [[UInt8]] = []
            session.testingReportSink = { sentReports.append($0) }
            defer { session.teardown() }

            session.executeLogiActionForTests("logiPointerSpeedCycle")
            XCTAssertEqual(sentReports.count, 1)
            injectReport(session, [0x11, 0xFF, 0x00, 0x01, 0x08, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 2)
            XCTAssertEqual(sentReports[1][2], 0x08)
            XCTAssertEqual(sentReports[1][3] >> 4, 0)

            injectReport(session, [0x11, 0xFF, 0x08, 0x01, 0x01, 0x00, 0x00])
            XCTAssertEqual(sentReports.count, 3)
            XCTAssertEqual(sentReports[2][2], 0x08)
            XCTAssertEqual(sentReports[2][3] >> 4, 1, "PointerSpeed setPointerSpeed must use functionId=1, not pre-shifted 0x10")
            XCTAssertEqual(sentReports[2][4], 0x01)
            XCTAssertEqual(sentReports[2][5], 0x80)
        }
    }
}
