import XCTest
@testable import Mos_Debug

/// Regression anchors for the fixes from the 2026-12 deep review (local build).
final class ScrollDeepReviewFixTests: XCTestCase {

    // MARK: Axis accumulation (thumb wheel must not wipe the vertical animation)

    func testZeroInputKeepsPendingAnimation() {
        let r = ScrollPoster.accumulateAxis(input: 0, previousDirection: 1, buffer: 222, current: 80)
        XCTAssertEqual(r.buffer, 222)
        XCTAssertEqual(r.current, 80)
        XCTAssertFalse(r.reversed)
    }

    func testSameDirectionAccumulates() {
        let r = ScrollPoster.accumulateAxis(input: 222, previousDirection: 1, buffer: 222, current: 80)
        XCTAssertEqual(r.buffer, 444)
        XCTAssertEqual(r.current, 80)
        XCTAssertFalse(r.reversed)
    }

    func testReversalRestartsAxisAndReportsIt() {
        let r = ScrollPoster.accumulateAxis(input: -222, previousDirection: 1, buffer: 222, current: 80)
        XCTAssertEqual(r.buffer, -222)
        XCTAssertEqual(r.current, 0)
        XCTAssertTrue(r.reversed)
    }

    func testFirstInputStartsFreshWithoutReversal() {
        let r = ScrollPoster.accumulateAxis(input: 222, previousDirection: 0, buffer: 0, current: 0)
        XCTAssertEqual(r.buffer, 222)
        XCTAssertFalse(r.reversed)
    }

    // MARK: Filter axis reset

    func testFilterResetAxisClearsOnlyThatAxis() {
        let filter = ScrollFilter()
        _ = filter.fill(with: (y: 20, x: 10))
        _ = filter.fill(with: (y: 20, x: 10))
        filter.resetAxis(y: true, x: false)
        let out = filter.fill(with: (y: 0, x: 0))
        XCTAssertEqual(out.y, 0)
        XCTAssertGreaterThan(out.x, 0)
    }

    // MARK: Delta fields stay consistent

    func testWriteDeltaFieldsRewritesLinePointAndFixedPoint() throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 3, wheel2: 0, wheel3: 0))
        ScrollPoster.writeDeltaFields(event, y: -7.8, x: 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), -1)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -7)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), -0.7, accuracy: 0.001)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis2), 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 0)
    }

    func testZeroFrameClearsInheritedLineDelta() throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        ScrollPoster.writeDeltaFields(event, y: 0, x: 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), 0)
    }

    // MARK: Timeout re-enable shares the keeper's anti-lockout limit (3 per 60 s)

    func testTimeoutReenableUsesKeeperThrottle() {
        let now = Date()
        let three = [now.addingTimeInterval(-50), now.addingTimeInterval(-30), now.addingTimeInterval(-5)]
        XCTAssertTrue(Interceptor.isAutoRestartThrottled(history: three, now: now), "4th re-enable within 60 s must be refused")
        let expired = [now.addingTimeInterval(-70), now.addingTimeInterval(-30), now.addingTimeInterval(-5)]
        XCTAssertFalse(Interceptor.isAutoRestartThrottled(history: expired, now: now))
    }

    func testKeeperAndTimeoutShareOneBudget() {
        var history: [Date] = []
        let start = Date()
        // Mixed callers (timeout handler, keeper) draw from the same history: 3 pass, the 4th is refused.
        for offset in [0.0, 5, 10] {
            XCTAssertTrue(Interceptor.consumeAutoRestart(history: &history, now: start.addingTimeInterval(offset)))
        }
        XCTAssertFalse(Interceptor.consumeAutoRestart(history: &history, now: start.addingTimeInterval(20)))
        XCTAssertEqual(history.count, 3, "a refused restart must not be recorded")
        // The oldest record leaves the 60 s window: one more restart is allowed.
        XCTAssertTrue(Interceptor.consumeAutoRestart(history: &history, now: start.addingTimeInterval(61)))
        XCTAssertEqual(history.count, 3)
    }

    // MARK: Tap teardown runs on the owning run loop (#1092)

    func testPerformOnOwnerFromBackgroundRunsOnMainRunLoop() {
        let done = expectation(description: "ran on owner")
        let main = CFRunLoopGetMain()!
        DispatchQueue.global(qos: .userInitiated).async {
            Interceptor.performOnOwner(main) {
                XCTAssertTrue(Thread.isMainThread)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 2)
    }

    func testPerformOnOwnerOnSameRunLoopRunsImmediately() {
        var ran = false
        Interceptor.performOnOwner(CFRunLoopGetCurrent()) { ran = true }
        XCTAssertTrue(ran)
    }
}
