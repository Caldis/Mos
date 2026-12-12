import XCTest
@testable import Mos_Debug

/// A display link that reports "running" but never calls back must not swallow wheel input,
/// and the frame pipeline must keep its distance across axis changes (2026-12 deep review, round 4).
@MainActor
final class ScrollClockWatchdogTests: XCTestCase {

    private var savedNormalize = false

    override func setUp() {
        super.setUp()
        savedNormalize = Options.shared.scrollNormalizeTiming
        Options.shared.scrollNormalizeTiming = false
    }

    override func tearDown() {
        Options.shared.scrollNormalizeTiming = savedNormalize
        super.tearDown()
    }

    // MARK: Watchdog

    func testSilentDisplayLinkFallsBackToTimerAndKeepsTheSession() throws {
        let display = FakeClock(.displayLink), timer = FakeClock(.fixedRate), sink = RecordingSink()
        let poster = makePoster(display: display, timer: timer)
        defer { poster.stop() }

        try input(to: poster, y: 100, sink: sink)
        XCTAssertEqual(poster.frameClockKindForTests, .displayLink)
        XCTAssertTrue(poster.ownsInput)

        spin(0.15)
        XCTAssertEqual(poster.frameClockKindForTests, .fixedRate, "no first frame within the timeout")
        XCTAssertTrue(timer.isRunning)
        XCTAssertFalse(display.isRunning)
        XCTAssertTrue(poster.ownsInput, "the pending scroll continues on the timer")

        XCTAssertEqual(flushed(sink).reduce(0) { $0 + $1.y }, 0, "nothing moved while the display link was silent")
        timer.tick(count: 3)
        XCTAssertGreaterThan(flushed(sink).reduce(0) { $0 + $1.y }, 0, "the swallowed distance is delivered by the timer")

        // Displays changed or woke: the back-off is cleared and the display link is tried again.
        poster.invalidateDisplayLayout()
        XCTAssertEqual(poster.requestedClockKindForTests, .displayLink)
    }

    func testTickingDisplayLinkIsKept() throws {
        let display = FakeClock(.displayLink), timer = FakeClock(.fixedRate)
        let poster = makePoster(display: display, timer: timer)
        defer { poster.stop() }

        try input(to: poster, y: 8)
        display.tick()
        spin(0.15)
        XCTAssertEqual(poster.frameClockKindForTests, .displayLink)
        XCTAssertFalse(timer.isRunning)
    }

    func testDisplayLinkThatStopsMidSessionIsReplacedOnTheNextWheelEvent() throws {
        let display = FakeClock(.displayLink), timer = FakeClock(.fixedRate)
        let poster = makePoster(display: display, timer: timer)
        defer { poster.stop() }

        try input(to: poster, y: 8)
        display.tick()
        spin(0.07)   // past the first-frame check
        XCTAssertEqual(poster.frameClockKindForTests, .displayLink)

        display.tick()
        try input(to: poster, y: 8)
        XCTAssertEqual(poster.frameClockKindForTests, .displayLink, "recent tick: still healthy")

        spin(0.12)   // longer than stallTimeout without any tick
        try input(to: poster, y: 8)
        XCTAssertEqual(poster.frameClockKindForTests, .fixedRate)
        XCTAssertTrue(timer.isRunning)
        XCTAssertTrue(poster.ownsInput)
    }

    func testNextSessionRetriesAFreshDisplayLinkThenBacksOffAfterRepeatedStalls() throws {
        var displaysMade = 0
        let timer = FakeClock(.fixedRate)
        let poster = ScrollPoster(makeDisplayClock: { displaysMade += 1; return FakeClock(.displayLink) },
                                  makeFixedClock: { timer })
        poster.firstFrameTimeout = 0.05
        poster.stallTimeout = 0.1
        defer { poster.stop() }
        XCTAssertEqual(displaysMade, 1)

        try input(to: poster, y: 8)
        spin(0.15)
        XCTAssertEqual(poster.frameClockKindForTests, .fixedRate)
        poster.stop()

        try input(to: poster, y: 8)
        XCTAssertEqual(poster.frameClockKindForTests, .displayLink, "a new session rebuilds the display link")
        XCTAssertEqual(displaysMade, 2)
        spin(0.15)
        XCTAssertEqual(poster.frameClockKindForTests, .fixedRate)
        poster.stop()

        // Second stall in a row: stay on the timer instead of stalling every session.
        XCTAssertEqual(poster.requestedClockKindForTests, .fixedRate)
        try input(to: poster, y: 8)
        XCTAssertEqual(poster.frameClockKindForTests, .fixedRate)
        XCTAssertEqual(displaysMade, 2)
    }

    func testFailedClockStartDoesNotOwnTheWheelEvent() throws {
        let display = FakeClock(.displayLink)
        display.startSucceeds = false
        let poster = makePoster(display: display, timer: FakeClock(.fixedRate))
        defer { poster.stop() }

        try input(to: poster, y: 8)
        XCTAssertFalse(poster.ownsInput, "caller must pass the original event through")

        display.startSucceeds = true
        try input(to: poster, y: 8)
        XCTAssertTrue(poster.ownsInput)
    }

    // MARK: Frame pipeline end to end (fake clock, adapter sink)

    func testOneNotchDeliversItsDistanceWithoutOvershoot() throws {
        let display = FakeClock(.displayLink), sink = RecordingSink()
        let poster = makePoster(display: display, timer: FakeClock(.fixedRate))
        defer { poster.stop() }

        try input(to: poster, y: 100, sink: sink)
        display.tick(count: 240)
        let frames = flushed(sink)
        let total = frames.reduce(0) { $0 + $1.y }
        XCTAssertGreaterThan(total, 90)
        XCTAssertLessThanOrEqual(total, 100.0001)
        XCTAssertTrue(frames.allSatisfy { $0.y >= 0 && $0.x == 0 })
    }

    func testThumbWheelInputKeepsThePendingVerticalDistance() throws {
        let display = FakeClock(.displayLink), sink = RecordingSink()
        let poster = makePoster(display: display, timer: FakeClock(.fixedRate))
        defer { poster.stop() }

        try input(to: poster, y: 100, sink: sink)
        display.tick(count: 4)
        try input(to: poster, y: 0, x: 60, sink: sink)   // horizontal only
        display.tick(count: 240)
        let frames = flushed(sink)
        XCTAssertGreaterThan(frames.reduce(0) { $0 + $1.y }, 90, "vertical animation must not be dropped")
        XCTAssertGreaterThan(frames.reduce(0) { $0 + $1.x }, 50)
    }

    func testReversalNeverEmitsAFrameInTheOldDirection() throws {
        let display = FakeClock(.displayLink), sink = RecordingSink()
        let poster = makePoster(display: display, timer: FakeClock(.fixedRate))
        defer { poster.stop() }

        try input(to: poster, y: 100, sink: sink)
        display.tick(count: 10)
        let before = flushed(sink).count
        XCTAssertGreaterThan(before, 0)

        try input(to: poster, y: -100, sink: sink)
        display.tick(count: 240)
        let after = Array(flushed(sink).dropFirst(before))
        XCTAssertFalse(after.isEmpty)
        XCTAssertTrue(after.allSatisfy { $0.y <= 0 }, "old-direction velocity leaked into the reversed scroll")
        XCTAssertLessThan(after.reduce(0) { $0 + $1.y }, -90)
    }

    // MARK: Helpers

    private func makePoster(display: FakeClock, timer: FakeClock) -> ScrollPoster {
        let poster = ScrollPoster(clockOverride: .displayLink, makeDisplayClock: { display }, makeFixedClock: { timer })
        poster.firstFrameTimeout = 0.05
        poster.stallTimeout = 0.1
        return poster
    }

    private func input(to poster: ScrollPoster, y: Double, x: Double = 0, sink: ScrollOutputSink = RecordingSink()) throws {
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 8, wheel2: 0, wheel3: 0
        ))
        poster.update(event: event, duration: 0.24, y: y, x: x, speed: 1,
                      route: .adapter(sink), targetPID: ProcessInfo.processInfo.processIdentifier).tryStart()
    }

    private func spin(_ seconds: TimeInterval) {
        let done = expectation(description: "spin")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 2)
    }

    private func flushed(_ sink: RecordingSink) -> [(y: Double, x: Double)] {
        let drained = expectation(description: "post queue drained")
        ScrollDispatchContext.shared.afterPendingAdapterOutput { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        return sink.frames
    }

    private final class FakeClock: ScrollFrameClock {
        let kind: ScrollFrameClockKind
        var onTick: ((FrameTick) -> Void)?
        let isAvailable = true
        var startSucceeds = true
        private(set) var isRunning = false

        init(_ kind: ScrollFrameClockKind) { self.kind = kind }

        func prepare() {}
        func start() -> Bool {
            isRunning = startSucceeds
            return isRunning
        }
        func stop() { isRunning = false }
        func rebuild() -> Bool { start() }
        func startMonitoring() {}
        func stopMonitoring() {}

        func tick(count: Int = 1) {
            for _ in 0..<count {
                onTick?(FrameTick(timestamp: CACurrentMediaTime(), interval: 1.0 / 120))
            }
        }
    }

    private final class RecordingSink: ScrollOutputSink {
        private let lock = NSLock()
        private var recorded: [(y: Double, x: Double)] = []
        var frames: [(y: Double, x: Double)] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }
        func frame(y: Double, x: Double, at location: CGPoint) {
            lock.lock(); recorded.append((y, x)); lock.unlock()
        }
        func end(at location: CGPoint) {}
    }
}
