//
//  ApplicationSwitcherMonitorTests.swift
//  MosTests
//

import ApplicationServices
import AppKit
import XCTest
@testable import Mos_Debug

private final class SwitcherTestClock: ScrollFrameClock {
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
}

private final class GridTestSink: ScrollOutputSink {
    var vertical: [Double] = []
    func frame(y: Double, x: Double, at location: CGPoint) { vertical.append(y) }
    func end(at location: CGPoint) {}
}

final class ApplicationSwitcherMonitorTests: XCTestCase {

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
        ApplicationIndex.shared.invalidate()
        resetTrackpadSampling()
    }

    override func tearDown() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll = savedScroll
            Options.shared.scrollNormalizeTiming = savedNormalize
            Options.shared.application = savedApplication
        }
        ApplicationIndex.shared.invalidate()
        ScrollEvent.isTrackpadCallCount = savedTrackpadCount
        ScrollEvent.isTrackpadCallCache = savedTrackpadCache
        ScrollAdapterCenter.shared.setPassthroughTimestampForTests(0, armed: false)
        ScrollMonitorTrace.shared.setRecording(false, for: .diagnosticCapture)
        _ = ScrollMonitorTrace.shared.clearDiagnostic()
        super.tearDown()
    }

    private func resetTrackpadSampling() {
        ScrollEvent.isTrackpadCallCount = ScrollEvent.isTrackpadCallSamplingRate - 1
        ScrollEvent.isTrackpadCallCache = false
    }

    private func makeScrollHarness() -> (
        core: ScrollCore,
        poster: ScrollPoster,
        clock: SwitcherTestClock,
        deliveredCount: () -> Int
    ) {
        let clock = SwitcherTestClock()
        let ctx = ScrollDispatchContext()
        let phase = ScrollPhase()
        var delivered = 0
        ctx.nowProviderForTests = { 100.0 }
        ctx.synchronousDeliveryForTests = true
        ctx.deliveryInterceptorForTests = { _, _, isCompanion in
            if !isCompanion { delivered += 1 }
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
        poster.nowProviderForTests = { 100.0 }
        poster.stopDispatcherForTests = { $0() }

        let core = ScrollCore()
        core.scrollPosterForTests = poster
        core.activeVirtualModifierFlagsProvider = { 0 }
        core.keyStateProvider = { _ in false }
        core.pressedMouseButtonsProvider = { 0 }
        return (core, poster, clock, { delivered })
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

    // MARK: - State Tracker Unit Tests

    func testStateTrackerSingleDisplayLifecycle() {
        var tracker = ApplicationSwitcherStateTracker<String>()
        XCTAssertFalse(tracker.isActive)

        XCTAssertFalse(tracker.handleCreated("dock-tile", isSwitcherElement: false))
        XCTAssertFalse(tracker.isActive)

        XCTAssertTrue(tracker.handleCreated("switcher-display-1", isSwitcherElement: true))
        XCTAssertTrue(tracker.isActive)

        // Duplicate creation for the same element does not re-emit activation.
        XCTAssertFalse(tracker.handleCreated("switcher-display-1", isSwitcherElement: true))
        XCTAssertTrue(tracker.isActive)

        XCTAssertEqual(tracker.handleDestroyed("switcher-display-1"), .removed(becameInactive: true))
        XCTAssertFalse(tracker.isActive)
    }

    func testStateTrackerMultiDisplayStaysActiveUntilLastElementDestroyed() {
        var tracker = ApplicationSwitcherStateTracker<String>()

        XCTAssertTrue(tracker.handleCreated("switcher-display-1", isSwitcherElement: true))
        XCTAssertFalse(tracker.handleCreated("switcher-display-2", isSwitcherElement: true))
        XCTAssertTrue(tracker.isActive)

        XCTAssertEqual(tracker.handleDestroyed("switcher-display-1"), .removed(becameInactive: false))
        XCTAssertTrue(tracker.isActive)

        XCTAssertEqual(tracker.handleDestroyed("switcher-display-2"), .removed(becameInactive: true))
        XCTAssertFalse(tracker.isActive)
    }

    func testStateTrackerDestroyBehaviorWhenUntracked() {
        var tracker = ApplicationSwitcherStateTracker<String>()

        // Unrelated Dock element destroyed while inactive requires zero reconciliation.
        XCTAssertEqual(tracker.handleDestroyed("unrelated-tile"), .ignored)
        XCTAssertFalse(tracker.isActive)

        // While active, an unrecognized destroy token requests cold-path reconciliation.
        XCTAssertTrue(tracker.handleCreated("switcher-1", isSwitcherElement: true))
        XCTAssertEqual(tracker.handleDestroyed("mismatched-token"), .untrackedWhileActive)
        XCTAssertTrue(tracker.isActive)

        // Reconciliation against empty live Dock children clears stale state.
        XCTAssertEqual(tracker.applyReconcile(.empty), false)
        XCTAssertFalse(tracker.isActive)
    }

    func testStateTrackerTransientFailurePreservesSingleDropAndClearsAfterThreshold() {
        var tracker = ApplicationSwitcherStateTracker<String>()

        // Transient failure while inactive is ignored.
        XCTAssertNil(tracker.applyReconcile(.transientFailure))
        XCTAssertFalse(tracker.isActive)

        // Activate, then simulate one transient timeout: stays active.
        XCTAssertTrue(tracker.handleCreated("switcher-1", isSwitcherElement: true))
        XCTAssertNil(tracker.applyReconcile(.transientFailure, maxConsecutiveFailures: 2))
        XCTAssertTrue(tracker.isActive)
        XCTAssertEqual(tracker.consecutiveTransientFailures, 1)

        // A live probe resets the consecutive failure counter.
        XCTAssertNil(tracker.applyReconcile(.liveElements(["switcher-1"]), maxConsecutiveFailures: 2))
        XCTAssertEqual(tracker.consecutiveTransientFailures, 0)
        XCTAssertTrue(tracker.isActive)

        // Two consecutive transient failures fail-safe to inactive so it never sticks true.
        XCTAssertNil(tracker.applyReconcile(.transientFailure, maxConsecutiveFailures: 2))
        XCTAssertTrue(tracker.isActive)
        XCTAssertEqual(tracker.applyReconcile(.transientFailure, maxConsecutiveFailures: 2), false)
        XCTAssertFalse(tracker.isActive)
        XCTAssertEqual(tracker.consecutiveTransientFailures, 0)
    }

    func testStateTrackerTerminalFailureAndResetClearImmediately() {
        var tracker = ApplicationSwitcherStateTracker<String>()

        XCTAssertEqual(tracker.applyReconcile(.liveElements(["switcher-live"])), true)
        XCTAssertTrue(tracker.isActive)

        XCTAssertEqual(tracker.applyReconcile(.terminalFailure), false)
        XCTAssertFalse(tracker.isActive)

        XCTAssertEqual(tracker.applyReconcile(.liveElements(["switcher-live-2"])), true)
        XCTAssertTrue(tracker.reset())
        XCTAssertFalse(tracker.isActive)
        XCTAssertFalse(tracker.reset())
    }

    func testSubroleProbeClassificationDistinguishesTransientFailures() {
        XCTAssertEqual(
            ApplicationSwitcherStateTracker<String>.classifySubroleProbe(
                status: .success, subrole: ApplicationSwitcherMonitor.switcherSubrole
            ),
            .switcher
        )
        XCTAssertEqual(
            ApplicationSwitcherStateTracker<String>.classifySubroleProbe(
                status: .success, subrole: "AXApplicationDockItem"
            ),
            .other
        )
        XCTAssertEqual(
            ApplicationSwitcherStateTracker<String>.classifySubroleProbe(
                status: .attributeUnsupported, subrole: nil
            ),
            .other
        )
        XCTAssertEqual(
            ApplicationSwitcherStateTracker<String>.classifySubroleProbe(
                status: .noValue, subrole: nil
            ),
            .other
        )
        XCTAssertEqual(
            ApplicationSwitcherStateTracker<String>.classifySubroleProbe(
                status: .cannotComplete, subrole: nil
            ),
            .transientFailure
        )
    }

    func testAXElementKeyUsesCFEqualityAndHashing() {
        let pid = getpid()
        let first = AXElementKey(element: AXUIElementCreateApplication(pid))
        let second = AXElementKey(element: AXUIElementCreateApplication(pid))
        let other = AXElementKey(element: AXUIElementCreateApplication(1))

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.hashValue, second.hashValue)
        XCTAssertNotEqual(first, other)

        var set: Set<AXElementKey> = [first]
        XCTAssertTrue(set.contains(second))
        XCTAssertNotNil(set.remove(second))
        XCTAssertTrue(set.isEmpty)
    }

    func testReduceChildProbesPreservesTimedOutTrackedElementOnMultiDisplay() {
        let tracked: Set<String> = ["display-1", "display-2"]

        // display-1 confirmed live while display-2 transiently timed out: keep both.
        let partial = ApplicationSwitcherStateTracker<String>.reduceChildProbes(
            [("display-1", .switcher), ("display-2", .transientFailure)],
            trackedElements: tracked
        )
        XCTAssertEqual(partial, .liveElements(["display-1", "display-2"]))

        // No element freshly confirmed and display-2 timed out: treat as transient failure
        // so consecutive timeouts still clear active state.
        let onlyFailures = ApplicationSwitcherStateTracker<String>.reduceChildProbes(
            [("display-2", .transientFailure)],
            trackedElements: tracked
        )
        XCTAssertEqual(onlyFailures, .transientFailure)
    }

    func testSharedStateDropsStaleTransitionSequenceAfterQuickDeactivation() {
        let state = ApplicationSwitcherSharedState()
        let gen = state.beginSession()

        let activeSeq = state.update(true, forGeneration: gen)
        XCTAssertNotNil(activeSeq)
        XCTAssertTrue(state.isActive)
        XCTAssertTrue(state.isCurrentTransition(activeSeq!, forGeneration: gen, expectedActive: true))

        // Switcher closes before the queued main-thread activation callback runs.
        let inactiveSeq = state.update(false, forGeneration: gen)
        XCTAssertNotNil(inactiveSeq)
        XCTAssertFalse(state.isActive)

        // The earlier activation callback sees a stale sequence and must be ignored.
        XCTAssertFalse(state.isCurrentTransition(activeSeq!, forGeneration: gen, expectedActive: true))
        XCTAssertTrue(state.isCurrentTransition(inactiveSeq!, forGeneration: gen, expectedActive: false))

        // Ending the session invalidates all prior sequences and blocks stale worker updates.
        _ = state.endSession()
        XCTAssertFalse(state.isCurrentTransition(inactiveSeq!, forGeneration: gen, expectedActive: false))
        XCTAssertNil(state.update(true, forGeneration: gen))
        XCTAssertFalse(state.isActive)
    }

    func testMonitorStartStopLifecycleReleasesMonitorWithoutRetainCycle() {
        weak var weakMonitor: ApplicationSwitcherMonitor?
        autoreleasepool {
            let monitor = ApplicationSwitcherMonitor()
            weakMonitor = monitor
            for _ in 0..<3 {
                monitor.start()
                monitor.start() // idempotent
                XCTAssertFalse(monitor.isActive)
                monitor.stop()
                monitor.stop() // idempotent
                XCTAssertFalse(monitor.isActive)
            }
        }
        // Pump main RunLoop briefly to let worker shutdown blocks finish and verify no retain cycle.
        let deadline = Date().addingTimeInterval(0.5)
        while weakMonitor != nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(weakMonitor, "ApplicationSwitcherMonitor must deallocate cleanly after stop()")
    }

    // MARK: - ScrollCore & ScrollAdapterCenter Integration Tests

    func testHandleScrollPassesThroughWithoutSmoothingWhenSwitcherIsActive() {
        let h = makeScrollHarness()

        let event = makeMouseWheelEvent(y: 3)
        let result = h.core.handleScroll(event, route: .standard, scene: .globalNative)

        XCTAssertNotNil(result, "Wheel events must pass through to WindowServer while Application Switcher is active")
        XCTAssertEqual(h.clock.startCount, 0, "ScrollPoster must not start while Application Switcher is active")
        XCTAssertEqual(h.deliveredCount(), 0, "No synthetic CGEventPostToPid frames may be sent during Application Switcher")
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), 3)

        // Once switcher closes, normal smoothing resumes immediately.
        resetTrackpadSampling()
        let nextEvent = makeMouseWheelEvent(y: 3)
        let nextResult = h.core.handleScroll(nextEvent, route: .standard)
        XCTAssertNil(nextResult, "Normal smooth scrolling must resume once Application Switcher closes")
        XCTAssertEqual(h.clock.startCount, 1)
    }

    func testHandleScrollRespectsGlobalReverseAndIgnoresBackgroundAppExceptionsDuringSwitcher() {
        let currentAppPath = NSRunningApplication.current.executableURL?.path ?? "/usr/bin/xctest"
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.reverseHorizontal = true
            Options.shared.application.allowlist = false

            // Background app under cursor disables scrolling/reversing; switcher should not inherit it.
            let backgroundApp = Application(path: currentAppPath)
            backgroundApp.scrollMode = .disabled
            backgroundApp.scroll.reverse = false
            Options.shared.application.applications.append(backgroundApp)
        }
        ApplicationIndex.shared.invalidate()

        let h = makeScrollHarness()
        let event = makeMouseWheelEvent(y: 4, x: -2)
        let result = h.core.handleScroll(event, route: .standard, scene: .globalNative)

        XCTAssertNotNil(result)
        XCTAssertEqual(h.clock.startCount, 0)
        XCTAssertNil(h.core.application, "Switcher passthrough must not latch the background window as ScrollCore's target app")
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), -4)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis2), 2)
    }

    func testHandleScrollDoesNotReverseDuringSwitcherWhenAllowlistIsEnabled() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.reverseHorizontal = true
            Options.shared.application.allowlist = true
        }

        let h = makeScrollHarness()
        let event = makeMouseWheelEvent(y: 5, x: -3)
        let result = h.core.handleScroll(event, route: .standard, scene: .globalNative)

        XCTAssertNotNil(result)
        XCTAssertEqual(h.clock.startCount, 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), 5)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis2), -3)
    }

    func testHandleScrollUsesVerticalReversePreferenceDuringCmdShiftTab() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseVertical = true
            Options.shared.scroll.reverseHorizontal = false
            Options.shared.application.allowlist = false
        }

        let h = makeScrollHarness()
        h.core.toggleScroll = true
        let event = makeMouseWheelEvent(y: 3, flags: [.maskCommand, .maskShift])
        let result = h.core.handleScroll(event, route: .standard, scene: .globalNative)

        XCTAssertNotNil(result)
        XCTAssertEqual(h.clock.startCount, 0)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), -3)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis2), 0)
    }

    func testHandleScrollRecordsApplicationSwitcherDiagnosticDecision() {
        ScrollMonitorTrace.shared.setRecording(true, for: .diagnosticCapture, diagnosticScope: .scroll)
        _ = ScrollMonitorTrace.shared.clearDiagnostic()

        let h = makeScrollHarness()
        let event = makeMouseWheelEvent(y: 2)
        _ = h.core.handleScroll(event, route: .standard, scene: .globalNative)

        var events: [MonitorEvent] = []
        var decisions: [ScrollDiagnosticDecisionSample] = []
        _ = ScrollMonitorTrace.shared.drainDiagnostic(into: &events, decisions: &decisions)

        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.decision, .passthroughApplicationSwitcher)
    }

    func testScreenStandardScrollDeduplicatesAdapterPassthroughEvenIfSwitcherActivatesBetweenTaps() {
        let event = makeMouseWheelEvent(y: 4)
        event.timestamp = 987_654_321

        ScrollAdapterCenter.shared.setPassthroughTimestampForTests(event.timestamp, armed: true)
        MosScrollSceneSetGlobal(true)
        defer { MosScrollSceneSetGlobal(false) }

        // Even though the switcher became active after the session tap already reversed and
        // passed this event through, the annotated session tap must still deduplicate it.
        XCTAssertTrue(ScrollAdapterCenter.shared.didHandleInSession(event))

        // A distinct new event while switcher is active is not deduplicated and flows to ScrollCore.
        let freshEvent = makeMouseWheelEvent(y: 4)
        freshEvent.timestamp = 987_654_322
        XCTAssertFalse(ScrollAdapterCenter.shared.didHandleInSession(freshEvent))
    }

    func testDockGridSmoothsReversedWheelOnlyThroughItsSink() {
        Options.shared.withReadingLockForTests { Options.shared.scroll.reverse = true }
        let h = makeScrollHarness()
        let sink = GridTestSink()
        let route = ScrollRoute.adapter(ScrollAdapterRoute(application: .current, sink: sink))
        XCTAssertNil(h.core.handleScroll(makeMouseWheelEvent(y: 3), route: route, scene: .ownerAdapter))
        XCTAssertEqual(h.clock.startCount, 1)
        for i in 1...8 {
            h.clock.onTick?(FrameTick(timestamp: 100.0 + Double(i) / 60, interval: 1.0 / 60))
        }
        XCTAssertGreaterThan(sink.vertical.filter { $0 < 0 }.count, 1)
        XCTAssertTrue(sink.vertical.allSatisfy { $0 <= 0 })
        XCTAssertEqual(h.deliveredCount(), 0)
    }

    func testDockGridRespectsSmoothingAndAllowlistPreferences() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.scroll.smooth = false
        }
        let h = makeScrollHarness()
        let route = ScrollRoute.adapter(ScrollAdapterRoute(application: .current, sink: GridTestSink()))
        let wheel = makeMouseWheelEvent(y: 3)
        XCTAssertNotNil(h.core.handleScroll(wheel, route: route, scene: .ownerAdapter))
        XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1), -3)
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smooth = true
            Options.shared.application.allowlist = true
        }
        let excluded = makeMouseWheelEvent(y: 3)
        XCTAssertNotNil(h.core.handleScroll(excluded, route: route, scene: .ownerAdapter))
        XCTAssertEqual(excluded.getIntegerValueField(.scrollWheelEventDeltaAxis1), 3)
        XCTAssertEqual(h.clock.startCount, 0)
    }

    func testNativeCaptureAndGridFallbackApplyTargetDirectionOnceAndResumeSmoothingAfterExit() {
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.scroll.reverseHorizontal = false
        }
        let h = makeScrollHarness()
        for action in [ScrollSceneAction.underlyingNative, .ownerAdapter] {
            let wheel = makeMouseWheelEvent(y: 3, x: -2)
            let original = h.core.handleScroll(wheel, route: .nativeSession(.current), scene: action)
            XCTAssertNotNil(original)
            XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1), -3)
            XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis2), -2)
            XCTAssertEqual(h.clock.startCount, 0)
            XCTAssertEqual(h.deliveredCount(), 0)
        }
        XCTAssertNil(h.core.handleScroll(makeMouseWheelEvent(y: 3), route: .standard))
        XCTAssertEqual(h.clock.startCount, 1)
    }

    func testNativeRegionsPreserveAllowlistAndTrackpadAndUseRawFallbackForUnknownTargets() {
        let h = makeScrollHarness()
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            Options.shared.application.allowlist = true
        }
        let excluded = makeMouseWheelEvent(y: 4)
        XCTAssertNotNil(h.core.handleScroll(excluded, route: .nativeSession(.current), scene: .underlyingNative))
        XCTAssertEqual(excluded.getIntegerValueField(.scrollWheelEventDeltaAxis1), 4)
        Options.shared.withReadingLockForTests { Options.shared.application.allowlist = false }
        let late = makeMouseWheelEvent(y: 4)
        XCTAssertNotNil(h.core.handleScroll(late, route: .standard, scene: .underlyingNative))
        XCTAssertEqual(late.getIntegerValueField(.scrollWheelEventDeltaAxis1), 4)
        let trackpad = makeMouseWheelEvent(y: 4)
        trackpad.setDoubleValueField(.scrollWheelEventScrollPhase, value: 2)
        resetTrackpadSampling()
        XCTAssertNotNil(h.core.handleScroll(trackpad, route: .nativeSession(.current), scene: .ownerAdapter))
        XCTAssertEqual(trackpad.getIntegerValueField(.scrollWheelEventDeltaAxis1), 4)
        XCTAssertEqual(h.clock.startCount, 0)
    }

    func testRegionUsesConfirmedApplicationInsteadOfForegroundPID() throws {
        let path = try XCTUnwrap(NSRunningApplication.current.executableURL?.path)
        let target = Application(path: path)
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.reverse = true
            target.scrollMode = .disabled
            Options.shared.application.applications.append(target)
        }
        ApplicationIndex.shared.invalidate()
        let h = makeScrollHarness()
        let wheel = makeMouseWheelEvent(y: 2)
        wheel.setIntegerValueField(.eventTargetUnixProcessID, value: 1)
        XCTAssertNotNil(h.core.handleScroll(wheel, route: .nativeSession(.current), scene: .underlyingNative))
        XCTAssertTrue(h.core.application === target)
        XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1), 2)
        XCTAssertEqual(h.clock.startCount, 0)
    }

    func testInFlightSmoothMomentumStopsWhenSwitcherActivates() {
        let h = makeScrollHarness()

        // Start an active smoothing session.
        let initialEvent = makeMouseWheelEvent(y: 5)
        XCTAssertNil(h.core.handleScroll(initialEvent, route: .standard))
        XCTAssertTrue(h.clock.isRunning)

        // Simulate switcher activation callback stopping the active poster.
        h.poster.stop(.TrackingEnd)
        XCTAssertFalse(h.clock.isRunning)
        XCTAssertEqual(h.clock.stopCount, 1)

        // Subsequent scroll events pass through cleanly without restarting the clock.
        resetTrackpadSampling()
        let duringSwitcher = makeMouseWheelEvent(y: 2)
        XCTAssertNotNil(h.core.handleScroll(duringSwitcher, route: .standard, scene: .globalNative))
        XCTAssertFalse(h.clock.isRunning)
        XCTAssertEqual(h.clock.startCount, 1)
    }
}
