import XCTest
import Cocoa
@testable import Mos_Debug

final class PinchGestureTests: XCTestCase {
    func testShortcutMatchesCommandAloneAmongShortcutModifiers() {
        XCTAssertTrue(PinchGesture.matchesModifiers(.maskCommand))
        XCTAssertTrue(PinchGesture.matchesModifiers([.maskCommand, .maskAlphaShift]))
        XCTAssertFalse(PinchGesture.matchesModifiers([]))
        XCTAssertFalse(PinchGesture.matchesModifiers(.maskShift))
        for modifier: CGEventFlags in [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn] {
            XCTAssertFalse(PinchGesture.matchesModifiers([.maskCommand, modifier]))
        }
    }

    func testWheelProducesAppKitMagnifyPhasesAtOriginalLocation() throws {
        var gesture = PinchGesture()
        let anchor = CGPoint(x: 120, y: 250)
        let first = try XCTUnwrap(gesture.advance(by: 10, at: anchor, to: 101))
        let next = try XCTUnwrap(gesture.advance(by: -10, at: .zero, to: 101))
        let end = try XCTUnwrap(gesture.end())

        XCTAssertTrue(first.startsGesture)
        XCTAssertFalse(next.startsGesture)
        let output = first.events + next.events + [end]
        XCTAssertEqual(output.map { $0.pid }, [101, 101, 101, 101])
        XCTAssertTrue(output.allSatisfy { $0.event.location == anchor && $0.event.flags.isEmpty })

        let events = try output.map { try XCTUnwrap(NSEvent(cgEvent: $0.event)) }
        XCTAssertEqual(events.map(\.type), [.magnify, .magnify, .magnify, .magnify])
        XCTAssertEqual(events.map(\.phase), [.began, .changed, .changed, .ended])
        XCTAssertGreaterThan(events[1].magnification, 0)
        XCTAssertLessThan(events[2].magnification, 0)
        XCTAssertEqual((1 + events[1].magnification) * (1 + events[2].magnification), 1, accuracy: 0.000001)
        XCTAssertNil(gesture.end())
    }

    func testChangingTargetsEndsOldGestureBeforeOpeningNewOne() throws {
        var gesture = PinchGesture()
        let oldLocation = CGPoint(x: 80, y: 30)
        let newLocation = CGPoint(x: 170, y: 40)
        _ = gesture.advance(by: 3, at: oldLocation, to: 101)
        let output = try XCTUnwrap(gesture.advance(by: 3, at: newLocation, to: 102))

        XCTAssertTrue(output.startsGesture)
        XCTAssertEqual(output.events.map { $0.pid }, [101, 102, 102])
        XCTAssertEqual(output.events.map { $0.event.location }, [oldLocation, newLocation, newLocation])
        XCTAssertEqual(output.events.compactMap { NSEvent(cgEvent: $0.event)?.phase }, [.ended, .began, .changed])
    }

    func testInvalidDeltaDoesNotStartGesture() {
        var gesture = PinchGesture()
        XCTAssertNil(gesture.advance(by: 0, at: .zero, to: 101))
        XCTAssertNil(gesture.advance(by: .infinity, at: .zero, to: 101))
        XCTAssertNil(gesture.end())
    }
}
