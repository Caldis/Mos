import XCTest
import Cocoa
@testable import Mos_Debug

final class ScrollFinderColumnViewTests: XCTestCase {

    private final class MockBrowserDelegate: NSObject, NSBrowserDelegate {
        func browser(_ browser: NSBrowser, numberOfChildrenOfItem item: Any?) -> Int { 30 }
        func browser(_ browser: NSBrowser, child index: Int, ofItem item: Any?) -> Any { "Item \(index)" }
        func browser(_ browser: NSBrowser, isLeafItem item: Any?) -> Bool { false }
        func browser(_ browser: NSBrowser, objectValueForItem item: Any?) -> Any? { item }
    }

    private final class ControlledClock: ScrollFrameClock {
        let kind: ScrollFrameClockKind = .displayLink
        var onTick: ((FrameTick) -> Void)?
        var isAvailable: Bool { true }
        private(set) var isRunning = false
        func prepare() {}
        func start() -> Bool { isRunning = true; return true }
        func stop() { isRunning = false }
        func rebuild() -> Bool { true }
        func startMonitoring() {}
        func stopMonitoring() {}
    }

    private func findViews(in root: NSView, matching predicate: (NSView) -> Bool) -> [NSView] {
        var result: [NSView] = []
        if predicate(root) { result.append(root) }
        for subview in root.subviews {
            result.append(contentsOf: findViews(in: subview, matching: predicate))
        }
        return result
    }

    @MainActor
    private func runBrowserHorizontalScrollScenario(
        name: String,
        simTrackpad: Bool,
        normalized: Bool,
        interval: Double,
        convertedFromVertical: Bool,
        modifierFlags: CGEventFlags = [],
        releaseModifierMidGesture: Bool = false,
        doubleNotchBeforeFirstTick: Bool = false
    ) throws {
        let savedScroll = Options.shared.scroll
        let savedNormalize = Options.shared.scrollNormalizeTiming
        let savedScrollCoreApp = ScrollCore.shared.application
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.scroll = savedScroll
                Options.shared.scrollNormalizeTiming = savedNormalize
            }
            ScrollCore.shared.application = savedScrollCoreApp
        }

        ScrollCore.shared.application = nil
        Options.shared.withReadingLockForTests {
            Options.shared.scroll.smoothSimTrackpad = simTrackpad
            Options.shared.scrollNormalizeTiming = normalized
        }

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 450, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let browser = NSBrowser(frame: NSRect(x: 0, y: 0, width: 450, height: 300))
        let delegate = MockBrowserDelegate()
        browser.delegate = delegate
        browser.maxVisibleColumns = 3
        browser.minColumnWidth = 180
        browser.setDefaultColumnWidth(200)
        browser.hasHorizontalScroller = true
        browser.autohidesScroller = false
        window.contentView = browser
        browser.loadColumnZero()
        for col in 0..<4 {
            browser.selectRow(0, inColumn: col)
        }
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        browser.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        defer { window.orderOut(nil) }

        let hScroll = try XCTUnwrap(
            findViews(in: browser) { String(describing: type(of: $0)) == "_NSBrowserScrollView" }.first as? NSScrollView
        )
        let colViews = findViews(in: browser) {
            String(describing: type(of: $0)) == "_NSBrowserColumnView"
        }.compactMap { $0 as? NSScrollView }
        XCTAssertGreaterThanOrEqual(colViews.count, 4)

        hScroll.scrollerStyle = .overlay
        colViews[0].scrollerStyle = .overlay
        hScroll.contentView.scroll(to: .zero)
        hScroll.reflectScrolledClipView(hScroll.contentView)
        colViews[0].contentView.scroll(to: .zero)
        colViews[0].reflectScrolledClipView(colViews[0].contentView)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let hitPoint = NSPoint(x: 100, y: 150)
        let hitView = try XCTUnwrap(window.contentView?.hitTest(hitPoint))
        let screenPoint = window.convertPoint(toScreen: hitPoint)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let cgLocation = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)

        let clock = ControlledClock()
        let context = ScrollDispatchContext()
        context.synchronousDeliveryForTests = true
        var now: CFTimeInterval = 500.0
        context.nowProviderForTests = { now }
        let poster = ScrollPoster(
            clockOverride: .displayLink,
            makeDisplayClock: { clock },
            dispatchContext: context,
            scrollPhase: ScrollPhase()
        )
        poster.nowProviderForTests = { now }
        poster.stopDispatcherForTests = { $0() }
        defer { poster.stop() }

        var deliveredScrollCount = 0
        var firstScrollPhases: [Double] = []
        context.deliveryInterceptorForTests = { event, _, isCompanion in
            guard !isCompanion else { return }
            deliveredScrollCount += 1
            if deliveredScrollCount <= 3 {
                firstScrollPhases.append(event.getDoubleValueField(.scrollWheelEventScrollPhase))
            }
            if let copy = event.copy() {
                copy.location = cgLocation
                if let nsEvent = NSEvent(cgEvent: copy) {
                    hitView.scrollWheel(with: nsEvent)
                }
            }
        }

        let input = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: convertedFromVertical ? -1 : 0,
            wheel2: convertedFromVertical ? 0 : -1,
            wheel3: 0
        ))
        input.flags = modifierFlags
        input.location = cgLocation
        input.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))

        if convertedFromVertical {
            poster.updateShifting(enable: true)
        }

        let yInput: Double = convertedFromVertical ? -33.6 : 0.0
        let xInput: Double = convertedFromVertical ? 0.0 : -33.6

        poster.update(event: input, duration: 0.115, y: yInput, x: xInput, speed: 2.7, targetPID: getpid()).tryStart()
        if doubleNotchBeforeFirstTick {
            now += 0.004
            poster.update(event: input, duration: 0.115, y: yInput, x: xInput, speed: 2.7, targetPID: getpid()).tryStart()
        }

        for tick in 0..<24 {
            now += interval
            if releaseModifierMidGesture && tick == 4 {
                poster.updateShifting(enable: false)
            }
            clock.onTick?(FrameTick(timestamp: now, interval: interval))
            if simTrackpad {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.004))
            }
        }
        poster.stop()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

        let horizontalOffset = hScroll.contentView.bounds.origin.x
        let verticalOffset = colViews[0].contentView.bounds.origin.y

        XCTAssertGreaterThan(
            horizontalOffset,
            25.0,
            "\(name): Finder-style NSBrowser Column View ignored horizontal scroll (dH=\(horizontalOffset), dV=\(verticalOffset), frames=\(deliveredScrollCount))"
        )
        XCTAssertEqual(
            verticalOffset,
            0.0,
            accuracy: 0.5,
            "\(name): horizontal scroll leaked vertical movement into column table (dV=\(verticalOffset))"
        )
        if simTrackpad {
            XCTAssertEqual(
                firstScrollPhases.first,
                1.0,
                "\(name): first emitted frame under simTrackpad must carry TrackingBegin (1.0), got \(firstScrollPhases)"
            )
        }

        // Verify a second separated horizontal scroll after TrackingEnd/stop still scrolls cleanly.
        if !convertedFromVertical {
            now += 0.6
            poster.update(event: input, duration: 0.115, y: 0.0, x: -33.6, speed: 2.7, targetPID: getpid()).tryStart()
            for _ in 0..<20 {
                now += interval
                clock.onTick?(FrameTick(timestamp: now, interval: interval))
                if simTrackpad {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.004))
                }
            }
            poster.stop()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
            XCTAssertGreaterThan(
                hScroll.contentView.bounds.origin.x,
                horizontalOffset + 25.0,
                "\(name): second separated horizontal scroll stopped advancing (\(horizontalOffset) -> \(hScroll.contentView.bounds.origin.x))"
            )
        }
    }

    @MainActor
    func testFinderColumnViewRespondsToNativeAndConvertedHorizontalScroll() throws {
        try runBrowserHorizontalScrollScenario(
            name: "native_horiz_60hz_noSim",
            simTrackpad: false,
            normalized: false,
            interval: 1.0 / 60.0,
            convertedFromVertical: false
        )
        try runBrowserHorizontalScrollScenario(
            name: "native_horiz_120hz_normalized_noSim",
            simTrackpad: false,
            normalized: true,
            interval: 1.0 / 120.0,
            convertedFromVertical: false
        )
        try runBrowserHorizontalScrollScenario(
            name: "native_horiz_60hz_simTrackpad",
            simTrackpad: true,
            normalized: false,
            interval: 1.0 / 60.0,
            convertedFromVertical: false
        )
        try runBrowserHorizontalScrollScenario(
            name: "native_horiz_120hz_normalized_simTrackpad_fastDoubleNotch",
            simTrackpad: true,
            normalized: true,
            interval: 1.0 / 120.0,
            convertedFromVertical: false,
            doubleNotchBeforeFirstTick: true
        )
        try runBrowserHorizontalScrollScenario(
            name: "shift_converted_60hz_noSim_releaseMidTail",
            simTrackpad: false,
            normalized: false,
            interval: 1.0 / 60.0,
            convertedFromVertical: true,
            modifierFlags: .maskShift,
            releaseModifierMidGesture: true
        )
        try runBrowserHorizontalScrollScenario(
            name: "option_converted_60hz_simTrackpad_releaseMidTail",
            simTrackpad: true,
            normalized: false,
            interval: 1.0 / 60.0,
            convertedFromVertical: true,
            modifierFlags: .maskAlternate,
            releaseModifierMidGesture: true
        )
    }
}
