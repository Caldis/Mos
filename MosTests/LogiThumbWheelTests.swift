import XCTest
@testable import Mos_Debug

/// Thumb wheel (HID++ 0x2150) as two virtual buttons: Thumb Wheel Left / Right.
final class LogiThumbWheelTests: XCTestCase {

    // MARK: - Gesture quantization

    func test_smallDeltasFireExactlyOnceWhenThresholdIsCrossed() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertNil(gesture.feed(rotation: 10, isNewTurn: true))
        XCTAssertNil(gesture.feed(rotation: 10, isNewTurn: false))
        XCTAssertEqual(gesture.feed(rotation: 10, isNewTurn: false), .left)
        XCTAssertNil(gesture.feed(rotation: 5, isNewTurn: false), "Partial rotation after a trigger must not fire")
    }

    /// MX Master 3 over BLE (2026-12-06): turning the wheel left reports positive rotation.
    func test_positiveRotationIsLeftAsMeasuredOnMXMaster3() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertEqual(gesture.feed(rotation: 43, isNewTurn: true), .left)
        XCTAssertEqual(gesture.feed(rotation: -45, isNewTurn: true), .right)
    }

    func test_largeSingleRotationFiresOnceWithoutBurst() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertEqual(gesture.feed(rotation: -100, isNewTurn: true), .right)
        XCTAssertNil(gesture.feed(rotation: -20, isNewTurn: false), "Remainder of a large rotation is dropped")
    }

    func test_continuedRotationFiresAgainAfterAnotherFullThreshold() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertEqual(gesture.feed(rotation: 30, isNewTurn: true), .left)
        XCTAssertNil(gesture.feed(rotation: 29, isNewTurn: false))
        XCTAssertEqual(gesture.feed(rotation: 1, isNewTurn: false), .left)
    }

    func test_directionReversalDiscardsOppositePartialRotation() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertNil(gesture.feed(rotation: 25, isNewTurn: true))
        XCTAssertNil(gesture.feed(rotation: -25, isNewTurn: false), "Reversal must not cancel out to a right trigger early")
        XCTAssertEqual(gesture.feed(rotation: -5, isNewTurn: false), .right)
    }

    func test_newTurnDiscardsPartialRotationFromPreviousTurn() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertNil(gesture.feed(rotation: 25, isNewTurn: true))
        XCTAssertNil(gesture.feed(rotation: 10, isNewTurn: true))
    }

    func test_resetDiscardsPartialRotation() {
        var gesture = LogiThumbWheelGesture(threshold: 30)
        XCTAssertNil(gesture.feed(rotation: 25, isNewTurn: true))
        gesture.reset()
        XCTAssertNil(gesture.feed(rotation: 10, isNewTurn: false))
    }

    // MARK: - Notification parsing

    /// Long report: id, devIdx, featureIdx, fn<<4|swid, rotation(BE int16), timestamp(2), status, flags
    private func report(rotation: Int16, status: UInt8, functionByte: UInt8 = 0x00) -> [UInt8] {
        let raw = UInt16(bitPattern: rotation)
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 0x11
        bytes[1] = 0xFF
        bytes[2] = 0x0E
        bytes[3] = functionByte
        bytes[4] = UInt8(raw >> 8)
        bytes[5] = UInt8(raw & 0xFF)
        bytes[8] = status
        return bytes
    }

    func test_parseNotificationReadsSignedBigEndianRotationAndTurnStart() {
        let start = LogiThumbWheelGesture.parseNotification(report(rotation: -10, status: 0x01))
        XCTAssertEqual(start?.rotation, -10)
        XCTAssertEqual(start?.isNewTurn, true)

        let active = LogiThumbWheelGesture.parseNotification(report(rotation: 300, status: 0x02))
        XCTAssertEqual(active?.rotation, 300)
        XCTAssertEqual(active?.isNewTurn, false)
    }

    func test_parseNotificationRejectsResponsesAndShortReports() {
        // Software id != 0 means a response to Mos's own request, not a device notification.
        XCTAssertNil(LogiThumbWheelGesture.parseNotification(report(rotation: 10, status: 2, functionByte: 0x01)))
        // Function 1 (getReporting) response.
        XCTAssertNil(LogiThumbWheelGesture.parseNotification(report(rotation: 10, status: 2, functionByte: 0x11)))
        XCTAssertNil(LogiThumbWheelGesture.parseNotification(Array(report(rotation: 10, status: 2).prefix(8))))
    }

    // MARK: - Divert decision and packets

    func test_shouldDivertOnlyWhenBoundOrRecording() {
        let left = LogiCIDDirectory.thumbWheelLeftCode
        let right = LogiCIDDirectory.thumbWheelRightCode
        XCTAssertTrue(LogiThumbWheelGesture.shouldDivert(boundMosCodes: [left], isRecording: false))
        XCTAssertTrue(LogiThumbWheelGesture.shouldDivert(boundMosCodes: [right], isRecording: false))
        XCTAssertTrue(LogiThumbWheelGesture.shouldDivert(boundMosCodes: [], isRecording: true))
        XCTAssertFalse(LogiThumbWheelGesture.shouldDivert(boundMosCodes: [1006, 2000 + 0x00C3], isRecording: false),
                       "Other Logi bindings must leave the thumb wheel scrolling natively")
    }

    func test_reportingParamsPreserveInvertByte() {
        XCTAssertEqual(LogiThumbWheelGesture.reportingParams(divert: true, invertByte: 0x01), [0x01, 0x01])
        XCTAssertEqual(LogiThumbWheelGesture.reportingParams(divert: false, invertByte: 0x01), [0x00, 0x01])
        XCTAssertEqual(LogiThumbWheelGesture.reportingParams(divert: true, invertByte: 0x00), [0x01, 0x00])
    }

    func test_directionsMapToVirtualMosCodes() {
        XCTAssertEqual(LogiThumbWheelGesture.mosCode(for: .left), LogiCIDDirectory.thumbWheelLeftCode)
        XCTAssertEqual(LogiThumbWheelGesture.mosCode(for: .right), LogiCIDDirectory.thumbWheelRightCode)
    }

    // MARK: - Virtual codes in the CID directory

    func test_virtualCodesAreLogiCodesWithNamesButNoCID() {
        for code in [LogiCIDDirectory.thumbWheelLeftCode, LogiCIDDirectory.thumbWheelRightCode] {
            XCTAssertTrue(LogiCIDDirectory.isLogitechCode(code))
            XCTAssertNil(LogiCIDDirectory.toCID(code), "No REPROG control exists, so divert planning must skip it")
        }
        XCTAssertEqual(LogiCIDDirectory.name(forMosCode: LogiCIDDirectory.thumbWheelLeftCode), "Thumb Wheel Left")
        XCTAssertEqual(LogiCIDDirectory.name(forMosCode: LogiCIDDirectory.thumbWheelRightCode), "Thumb Wheel Right")
    }

    func test_noRealCIDMapsOntoVirtualCodes() {
        let virtual: Set<UInt16> = [LogiCIDDirectory.thumbWheelLeftCode, LogiCIDDirectory.thumbWheelRightCode]
        for cid in UInt16(0)...UInt16(0x1FFF) {
            XCTAssertFalse(virtual.contains(LogiCIDDirectory.toMosCode(cid)), "CID 0x\(String(cid, radix: 16)) collides")
        }
    }
}
