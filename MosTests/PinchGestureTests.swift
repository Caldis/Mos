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

    func testCommandKeyUpEndsPinchOnlyAfterBothCommandKeysAreReleased() throws {
        for code in [KeyCode.commandL, KeyCode.commandR] {
            let release = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false))
            release.flags = []
            XCTAssertTrue(PinchGesture.shouldEnd(on: .keyUp, event: release))
            release.flags = .maskCommand
            XCTAssertFalse(PinchGesture.shouldEnd(on: .keyUp, event: release))
        }
        let shiftRelease = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: KeyCode.shiftL, keyDown: false))
        shiftRelease.flags = []
        XCTAssertFalse(PinchGesture.shouldEnd(on: .keyUp, event: shiftRelease))
        XCTAssertTrue(PinchGesture.shouldEnd(on: .flagsChanged, event: shiftRelease))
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
        XCTAssertFalse(output.contains(where: \.usesHIDTap))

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

    func testChromeFirstWheelDeltaCrossesThresholdInBothDirections() throws {
        for wheelDelta in [1.0, -1.0, 20.0, -20.0] {
            var gesture = PinchGesture()
            let first = try XCTUnwrap(gesture.advance(
                by: wheelDelta, at: .zero, to: 101, bundleIdentifier: "com.google.Chrome"
            ))
            XCTAssertTrue(first.events.allSatisfy(\.usesHIDTap))
            let events = try first.events.map { try XCTUnwrap(NSEvent(cgEvent: $0.event)) }
            XCTAssertEqual(events.map(\.phase), [.began, .changed, .changed])
            let primingScale = Float(1 + events[1].magnification)
            let wheelScale = Float(1 + events[2].magnification)
            XCTAssertGreaterThan(primingScale, 0.667)
            XCTAssertLessThan(primingScale, 1.5)
            if wheelDelta > 0 {
                XCTAssertGreaterThan(primingScale * wheelScale, 1.5)
            } else {
                XCTAssertLessThan(primingScale * wheelScale, 0.667)
            }
            XCTAssertEqual(1 + events[2].magnification, exp(wheelDelta * 0.01), accuracy: 0.000001)

            let next = try XCTUnwrap(gesture.advance(
                by: wheelDelta, at: .zero, to: 101, bundleIdentifier: "com.google.Chrome"
            ))
            XCTAssertEqual(next.events.count, 1)
            XCTAssertTrue(next.events[0].usesHIDTap)
            XCTAssertEqual(gesture.end()?.usesHIDTap, true)
        }
    }

    func testWeChatGestureUsesHIDTapWithRegularMagnification() throws {
        var gesture = PinchGesture()
        let first = try XCTUnwrap(gesture.advance(
            by: 3, at: .zero, to: 101, bundleIdentifier: "com.tencent.xinWeChat"
        ))
        let end = try XCTUnwrap(gesture.end())
        let output = first.events + [end]
        XCTAssertTrue(output.allSatisfy(\.usesHIDTap))
        let events = try output.map { try XCTUnwrap(NSEvent(cgEvent: $0.event)) }
        XCTAssertEqual(events.map(\.phase), [.began, .changed, .ended])
        XCTAssertEqual(events[1].magnification, expm1(0.03), accuracy: 0.000001)
    }

    func testHIDGestureDoesNotReplaceTheLiveCursorLocationWithItsAnchor() throws {
        for bundleID in ["com.google.Chrome", "com.tencent.xinWeChat"] {
            let anchor = CGPoint(x: 60, y: 80)
            var cursor = anchor
            var gesture = PinchGesture {
                let event = CGEvent(source: nil)
                event?.location = cursor
                return event
            }
            _ = try XCTUnwrap(gesture.advance(by: 3, at: anchor, to: 101, bundleIdentifier: bundleID))

            let changedLocation = CGPoint(x: 110, y: 160)
            cursor = changedLocation
            let change = try XCTUnwrap(gesture.advance(by: 3, at: changedLocation, to: 101))
            XCTAssertEqual(change.events.map { $0.event.location }, [changedLocation])

            let releasedLocation = CGPoint(x: 140, y: 170)
            cursor = releasedLocation
            let ended = try XCTUnwrap(gesture.end())
            XCTAssertEqual(ended.event.location, releasedLocation)
        }
    }

    func testHIDDeliveryDropsOldEndWhenWheelTargetsAnotherApp() throws {
        var gesture = PinchGesture()
        var delivery = PinchDelivery()
        let chrome = try XCTUnwrap(gesture.advance(
            by: 3, at: .zero, to: 101, bundleIdentifier: "com.google.Chrome"
        ))
        XCTAssertTrue(chrome.events.allSatisfy { delivery.canDeliver($0, to: 101) })

        let wechat = try XCTUnwrap(gesture.advance(
            by: 3, at: .zero, to: 102, bundleIdentifier: "com.tencent.xinWeChat"
        ))
        XCTAssertEqual(wechat.events.map(\.phase), [.ended, .began, .changed])
        XCTAssertEqual(wechat.events.map { delivery.canDeliver($0, to: 102) }, [false, true, true])
        XCTAssertTrue(delivery.canDeliver(try XCTUnwrap(gesture.end()), to: 102))
    }

    func testHIDDeliveryDoesNotSendOrphanedPhasesAfterLeavingTarget() throws {
        var gesture = PinchGesture()
        var delivery = PinchDelivery()
        let opening = try XCTUnwrap(gesture.advance(
            by: 3, at: .zero, to: 101, bundleIdentifier: "com.tencent.xinWeChat"
        ))
        XCTAssertTrue(opening.events.allSatisfy { delivery.canDeliver($0, to: 101) })

        let update = try XCTUnwrap(gesture.advance(by: 3, at: .zero, to: 101))
        XCTAssertFalse(delivery.canDeliver(update.events[0], to: 102))
        XCTAssertFalse(delivery.canDeliver(update.events[0], to: 101))
        XCTAssertFalse(delivery.canDeliver(try XCTUnwrap(gesture.end()), to: 101))
    }

    func testHIDEndIsDroppedIfPointerLeavesBeforeCommandRelease() throws {
        var gesture = PinchGesture()
        var delivery = PinchDelivery()
        let opening = try XCTUnwrap(gesture.advance(
            by: 3, at: .zero, to: 101, bundleIdentifier: "com.tencent.xinWeChat"
        ))
        XCTAssertTrue(opening.events.allSatisfy { delivery.canDeliver($0, to: 101) })
        XCTAssertFalse(delivery.canDeliver(try XCTUnwrap(gesture.end()), to: 102))
    }

    func testInvalidDeltaDoesNotStartGesture() {
        var gesture = PinchGesture()
        XCTAssertNil(gesture.advance(by: 0, at: .zero, to: 101))
        XCTAssertNil(gesture.advance(by: .infinity, at: .zero, to: 101))
        XCTAssertNil(gesture.end())
    }
}
