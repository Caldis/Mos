//
//  ScrollCoreHandleScrollTests.swift
//  MosTests
//
//  Upstream ScrollCore.handleScroll regression & synchronous input-latency budget tests:
//  Covers the tap-to-poster segment (Segment 1) including synthetic marker bypass,
//  trackpad passthrough, direction reverse, step normalization, partial-axis smoothing,
//  Shift vertical-to-horizontal axis shifting, blockSmooth suppression, and p95 callback latency.
//

import AppKit
import QuartzCore
import XCTest
@testable import Mos_Debug

private final class HandleScrollVirtualClock: ScrollFrameClock {
    let kind: ScrollFrameClockKind = .displayLink
    var onTick: ((FrameTick) -> Void)?
    var isAvailable: Bool = true
    var isRunning: Bool = false
    var startCount: Int = 0
    var stopCount: Int = 0

    func prepare() {}
    @discardableResult
    func start() -> Bool {
        startCount += 1
        isRunning = true
        return true
    }
    func stop() {
        stopCount += 1
        isRunning = false
    }
    @discardableResult
    func rebuild() -> Bool { true }
    func startMonitoring() {}
    func stopMonitoring() {}

    func fire(at timestamp: CFTimeInterval, interval: CFTimeInterval = 1.0 / 60.0) {
        guard isRunning else { return }
        onTick?(FrameTick(timestamp: timestamp, interval: interval))
    }
}

final class ScrollCoreHandleScrollTests: XCTestCase {

    private var savedScroll: OPTIONS_SCROLL_DEFAULT!
    private var savedNormalize = false
    private var savedApplication: OPTIONS_APPLICATION_DEFAULT!
    private var savedTrackpadCount = 2
    private var savedTrackpadCache = true

    override func setUp() {
        super.setUp()
        savedScroll = Options.shared.scroll
        savedNormalize = Options.shared.scrollNormalizeTiming
        savedApplication = Options.shared.application
        savedTrackpadCount = ScrollEvent.isTrackpadCallCount
        savedTrackpadCache = ScrollEvent.isTrackpadCallCache

        Options.shared.configureFixedDefaultsForTests(normalized: false, simTrackpad: false)
        Options.shared.withReadingLockForTests {
            let freshApps = OPTIONS_APPLICATION_DEFAULT()
            freshApps.allowlist = false
            Options.shared.application = freshApps
            Options.shared.scroll.smooth = true
            Options.shared.scroll.smoothVertical = true
            Options.shared.scroll.smoothHorizontal = true
            Options.shared.scroll.reverse = false
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.reverseHorizontal = true
            Options.shared.scroll.step = 35.0
            Options.shared.scroll.speed = 3.0
            Options.shared.scroll.duration = 3.9
        }
        ScrollUtils.shared.remoteSourceResolverForTests = nil
        ScrollUtils.shared.resetRemoteSourceCacheForTests()
        resetTrackpadSampling()
    }

    override func tearDown() {
        ScrollUtils.shared.remoteSourceResolverForTests = nil
        ScrollUtils.shared.resetRemoteSourceCacheForTests()
        Options.shared.withReadingLockForTests {
            Options.shared.scroll = savedScroll
            Options.shared.scrollNormalizeTiming = savedNormalize
            Options.shared.application = savedApplication
        }
        ScrollEvent.isTrackpadCallCount = savedTrackpadCount
        ScrollEvent.isTrackpadCallCache = savedTrackpadCache
        super.tearDown()
    }

    private func resetTrackpadSampling() {
        // Ensure next isTrackpad(with:) evaluates the event directly instead of returning a cached value
        ScrollEvent.isTrackpadCallCount = ScrollEvent.isTrackpadCallSamplingRate - 1
        ScrollEvent.isTrackpadCallCache = false
    }

    private func makeHarness() -> (core: ScrollCore, poster: ScrollPoster, clock: HandleScrollVirtualClock, advanceTime: (CFTimeInterval) -> CFTimeInterval, delivered: () -> [(y: Double, x: Double)]) {
        let clock = HandleScrollVirtualClock()
        let ctx = ScrollDispatchContext()
        let phase = ScrollPhase()
        var currentTime: CFTimeInterval = 100.0
        var frames: [(y: Double, x: Double)] = []
        ctx.nowProviderForTests = { currentTime }
        ctx.synchronousDeliveryForTests = true
        ctx.deliveryInterceptorForTests = { event, _, isCompanion in
            guard !isCompanion else { return }
            let y = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let x = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            frames.append((y: y, x: x))
        }
        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            makeFixedClock: { clock },
            makeScreenClock: { _, _ in nil },
            displayLayout: { ScrollDisplayLayout(screens: []) },
            dispatchContext: ctx,
            scrollPhase: phase
        )
        poster.nowProviderForTests = { currentTime }
        poster.stopDispatcherForTests = { (work: @escaping () -> Void) in work() }

        let core = ScrollCore()
        core.scrollPosterForTests = poster
        core.activeVirtualModifierFlagsProvider = { 0 }
        core.keyStateProvider = { _ in false }
        core.pressedMouseButtonsProvider = { 0 }
        let advance: (CFTimeInterval) -> CFTimeInterval = { dt in
            currentTime += dt
            return currentTime
        }
        return (core, poster, clock, advance, { frames })
    }

    private func makeMouseWheelEvent(y: Int32, x: Int32 = 0, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: x != 0 ? 2 : 1,
            wheel1: y,
            wheel2: x,
            wheel3: 0
        )!
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
        event.setDoubleValueField(.scrollWheelEventScrollPhase, value: 0.0)
        event.setDoubleValueField(.scrollWheelEventMomentumPhase, value: 0.0)
        event.setDoubleValueField(.scrollWheelEventScrollCount, value: 0.0)
        return event
    }

    // MARK: - 1. Synthetic smooth event marker prevents tap callback re-entry loopback

    func testSyntheticSmoothEventBypassesScrollEventCallback() {
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 3)
        XCTAssertFalse(ScrollUtils.shared.isSyntheticSmoothEvent(event))
        ScrollUtils.shared.markSyntheticSmoothEvent(event)
        XCTAssertTrue(ScrollUtils.shared.isSyntheticSmoothEvent(event),
                      "Synthetic smooth events must carry Mos marker to avoid tap re-entry loopback")
        let dummyProxy = OpaquePointer(bitPattern: 1)!
        let returned = h.core.scrollEventCallBack(dummyProxy, .scrollWheel, event, nil)
        XCTAssertNotNil(returned, "scrollEventCallBack must pass Mos-synthesized smooth events straight through")
        XCTAssertEqual(h.clock.startCount, 0, "Synthetic smooth events must never re-enter ScrollPoster")
    }

    // MARK: - 2. Trackpad scroll events pass through untouched

    func testTrackpadEventPassesThroughWithoutStartingPoster() {
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 5)
        event.setDoubleValueField(.scrollWheelEventScrollPhase, value: 2.0)
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNotNil(result, "Trackpad events must pass through unmodified")
        XCTAssertEqual(h.clock.startCount, 0, "Trackpad events must not activate ScrollPoster")
    }

    // MARK: - 3. Mouse wheel smooth + reverse + step normalization

    func testMouseWheelReverseAndStepNormalizationConsumesRawEvent() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.step = 35.0
        }
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 1) // small positive notch -> reversed to negative, normalized to -35
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNil(result, "Smoothed mouse wheel event must be consumed (return nil)")
        XCTAssertEqual(h.clock.startCount, 1, "ScrollPoster frame clock must start")

        // Drive a few virtual ticks and verify reversed smooth output arrives
        for stepIdx in 1...10 {
            h.clock.fire(at: 100.0 + Double(stepIdx) * (1.0 / 60.0), interval: 1.0 / 60.0)
        }
        let delivered = h.delivered()
        XCTAssertFalse(delivered.isEmpty, "Virtual clock ticks must deliver smooth frames")
        let totalY = delivered.reduce(0.0) { $0 + $1.y }
        XCTAssertLessThan(totalY, -10.0, "Reversed positive wheel input must produce negative smooth Y output (got \(totalY))")
        h.poster.stop()
    }

    // MARK: - 4. Reverse-only (smooth OFF) reverses raw event in place and passes through

    func testReverseWithoutSmoothPassesThroughReversedEvent() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = false
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
        }
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 4)
        let beforeDelta = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        XCTAssertEqual(beforeDelta, 4)
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNotNil(result, "Non-smoothed event must pass through")
        XCTAssertEqual(h.clock.startCount, 0, "ScrollPoster must not start when smooth is OFF")
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), -4,
                       "Raw wheel axis1 delta must be reversed in place")
    }

    // MARK: - 5. Partial-axis smoothing clears smoothed axis and passes unsmoothed axis through

    func testPartialAxisSmoothClearsVerticalAndPassesHorizontalThrough() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.smoothVertical = true
            Options.shared.scroll.smoothHorizontal = false
            Options.shared.scroll.reverse = false
        }
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 3, x: 2)
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNotNil(result, "Event with an unsmoothed axis must still pass through")
        XCTAssertEqual(h.clock.startCount, 1, "Smoothed Y axis must start ScrollPoster")
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), 0,
                       "Smoothed Y axis must be cleared on the passthrough event")
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis2), 2,
                       "Unsmoothed X axis must remain intact on the passthrough event")
        h.poster.stop()
    }

    // MARK: - 6. Shift (toggleScroll) redirects vertical scroll into horizontal output

    func testToggleScrollShiftsVerticalInputToHorizontalOutput() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.smoothVertical = true
            Options.shared.scroll.smoothHorizontal = true
            Options.shared.scroll.reverse = false
        }
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 2, flags: .maskShift)
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNil(result, "Shift-toggled smooth wheel event must be consumed")
        XCTAssertTrue(h.core.toggleScroll, "Shift flag must engage toggleScroll during scroll reconciliation")

        for stepIdx in 1...10 {
            h.clock.fire(at: 100.0 + Double(stepIdx) * (1.0 / 60.0), interval: 1.0 / 60.0)
        }
        let delivered = h.delivered()
        let totalY = delivered.reduce(0.0) { $0 + abs($1.y) }
        let totalX = delivered.reduce(0.0) { $0 + $1.x }
        XCTAssertEqual(totalY, 0.0, accuracy: 1e-6, "Shift-toggled output must have zero Y displacement")
        XCTAssertGreaterThan(totalX, 10.0, "Shift-toggled vertical input must produce positive X displacement")
        h.poster.stop()
    }

    // MARK: - 7. Block hotkey suppresses smoothing

    func testBlockSmoothSuppressesSmoothing() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.reverse = false
        }
        let h = makeHarness()
        // Command key (KeyCode.commandL) is the default block hotkey in OPTIONS_SCROLL_DEFAULT
        let event = makeMouseWheelEvent(y: 2, flags: .maskCommand)
        resetTrackpadSampling()

        let result = h.core.handleScroll(event, route: .standard)
        XCTAssertNotNil(result, "Block hotkey must bypass smoothing and pass event through")
        XCTAssertEqual(h.clock.startCount, 0, "ScrollPoster must not start while block hotkey is held")
    }

    // MARK: - 8. Segment 1 synchronous tap-callback input latency budget

    func testHandleScrollSynchronousCallbackLatencyBudget() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.reverse = false
        }
        let h = makeHarness()
        let event = makeMouseWheelEvent(y: 1)

        // Warm up caches (running app lookup, Options snapshot, Launchpad check)
        for _ in 0..<20 {
            resetTrackpadSampling()
            _ = h.core.handleScroll(event, route: .standard)
        }

        let iterations = 400
        var samplesUs = [Double]()
        samplesUs.reserveCapacity(iterations)
        for _ in 0..<iterations {
            _ = h.advanceTime(1.0 / 80.0)
            let t0 = CACurrentMediaTime()
            let res = h.core.handleScroll(event, route: .standard)
            let elapsedUs = (CACurrentMediaTime() - t0) * 1e6
            XCTAssertNil(res)
            samplesUs.append(elapsedUs)
        }
        h.poster.stop()

        samplesUs.sort()
        let p50 = samplesUs[samplesUs.count / 2]
        let p95 = samplesUs[min(samplesUs.count - 1, Int(Double(samplesUs.count) * 0.95))]
        // Even in unoptimized Debug (-Onone) on shared CI runners, steady-state handleScroll must stay well under 1.5 ms
        XCTAssertLessThan(p95, 1500.0,
                          "Upstream handleScroll p95 synchronous latency regressed: p50=\(String(format: "%.1f", p50))µs p95=\(String(format: "%.1f", p95))µs")
    }

    // MARK: - 9. Remote desktop source detection & skipping double-reversal

    func testRemoteControlProcessClassificationCoversHelperExecutablesAndBundleIDs() {
        XCTAssertTrue(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: "com.netease.uuremote",
                executablePath: "/Applications/UURemote.app/Contents/MacOS/UURemote"
            )
        )
        XCTAssertTrue(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: nil,
                executablePath: "/Applications/UURemote.app/Contents/Helpers/UURemoteServer"
            ),
            "UURemoteServer helper process has nil bundleIdentifier and must still be matched via executable path"
        )
        XCTAssertTrue(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: nil,
                executablePath: "/Applications/UURemote.app/Contents/MacOS/UURemoteDaemon"
            )
        )
        XCTAssertTrue(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: nil,
                executablePath: "/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent"
            )
        )
        XCTAssertTrue(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: "com.parsec.www",
                executablePath: nil
            )
        )
        XCTAssertFalse(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: "com.apple.Safari",
                executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
            )
        )
        XCTAssertFalse(
            ScrollUtils.isRemoteControlProcess(
                bundleIdentifier: nil,
                executablePath: nil
            )
        )
    }

    func testDiscreteRemoteWheelEventSkipsDoubleReversalWhileLocalWheelStillReverses() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = false
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.reverseHorizontal = true
        }
        let remotePID: pid_t = 42424
        ScrollUtils.shared.remoteSourceResolverForTests = { $0 == remotePID }
        let h = makeHarness()

        // Local physical mouse wheel (eventSourceUnixProcessID == 0) still reverses both axes
        let localEvent = makeMouseWheelEvent(y: 4, x: -3)
        resetTrackpadSampling()
        let localResult = h.core.handleScroll(localEvent, route: .standard)
        XCTAssertNotNil(localResult)
        XCTAssertEqual(localEvent.getIntegerValueField(.scrollWheelEventDeltaAxis1), -4)
        XCTAssertEqual(localEvent.getIntegerValueField(.scrollWheelEventDeltaAxis2), 3)

        // Discrete wheel event injected by a remote desktop process must not be reversed again
        let remoteEvent = makeMouseWheelEvent(y: 4, x: -3)
        remoteEvent.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(remotePID))
        remoteEvent.setDoubleValueField(.scrollWheelEventIsContinuous, value: 0.0)
        resetTrackpadSampling()
        let remoteResult = h.core.handleScroll(remoteEvent, route: .standard)
        XCTAssertNotNil(remoteResult)
        XCTAssertEqual(h.clock.startCount, 0)
        XCTAssertEqual(remoteEvent.getIntegerValueField(.scrollWheelEventDeltaAxis1), 4)
        XCTAssertEqual(remoteEvent.getIntegerValueField(.scrollWheelEventDeltaAxis2), -3)
    }

    func testContinuousRemoteWheelEventBypassesBothSmoothingAndReversal() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.scroll.smoothVertical = true
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
        }
        let remotePID: pid_t = 42425
        ScrollUtils.shared.remoteSourceResolverForTests = { $0 == remotePID }
        let h = makeHarness()

        let remoteEvent = makeMouseWheelEvent(y: 5, x: -2)
        remoteEvent.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(remotePID))
        remoteEvent.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        resetTrackpadSampling()

        let result = h.core.handleScroll(remoteEvent, route: .standard)
        XCTAssertNotNil(result, "Continuous remote scroll events must pass through untouched")
        XCTAssertEqual(h.clock.startCount, 0, "Continuous remote scroll events must not start ScrollPoster")
        XCTAssertEqual(remoteEvent.getIntegerValueField(.scrollWheelEventDeltaAxis1), 5)
        XCTAssertEqual(remoteEvent.getIntegerValueField(.scrollWheelEventDeltaAxis2), -2)
    }
}
