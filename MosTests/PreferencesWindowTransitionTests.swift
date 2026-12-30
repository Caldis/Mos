import Cocoa
import XCTest
@testable import Mos_Debug

final class PreferencesWindowTransitionTests: XCTestCase {
    private var controller: PreferencesWindowController!
    private var window: NSWindow!
    private var tabs: PreferencesTabViewController!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesWindowController.self))
        controller = try XCTUnwrap(storyboard.instantiateController(withIdentifier: "preferencesWindowController") as? PreferencesWindowController)
        window = try XCTUnwrap(controller.window)
        tabs = try XCTUnwrap(window.contentViewController as? PreferencesTabViewController)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.center()
        window.orderBack(nil)
        settle()
    }

    override func tearDown() {
        window?.orderOut(nil)
        tabs = nil
        window = nil
        controller = nil
        super.tearDown()
    }

    private func settle(_ interval: TimeInterval = 0.5) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: interval))
    }

    private func assertFitsSelection(file: StaticString = #filePath, line: UInt = #line) throws {
        let pane = try XCTUnwrap(tabs.tabView.selectedTabViewItem?.viewController?.view, file: file, line: line)
        XCTAssertEqual(window.contentLayoutRect.height, pane.fittingSize.height, accuracy: 1, file: file, line: line)
        XCTAssertEqual(window.contentLayoutRect.width, pane.fittingSize.width, accuracy: 1, file: file, line: line)
    }

    func testAllTabsFitTheirContentWithAndWithoutTheToolbar() throws {
        try assertFitsSelection()
        let toolbar = try XCTUnwrap(window.toolbar)
        for visible in [true, false] {
            toolbar.isVisible = visible
            settle()
            let top = window.frame.maxY
            for index in 0..<tabs.tabViewItems.count {
                tabs.selectedTabViewItemIndex = index
                settle()
                try assertFitsSelection()
                XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
            }
        }
    }

    func testBackdropExtendsBehindTheTransparentToolbarDuringAResize() throws {
        let backdrop = try XCTUnwrap(tabs.view.subviews.compactMap { $0 as? NSVisualEffectView }.first)
        for index in [0, 1, 0] {
            tabs.selectedTabViewItemIndex = index
            for interval in [0.08, 0.42] {
                settle(interval)
                let coverage = backdrop.convert(backdrop.bounds, to: nil)
                XCTAssertGreaterThanOrEqual(coverage.maxY, window.frame.height)
                XCTAssertLessThanOrEqual(coverage.minY, window.contentLayoutRect.minY)
            }
        }
    }

    func testReversingAResizeFinishesWithoutBouncingPastTheShortPane() throws {
        let shortHeight = window.frame.height
        let top = window.frame.maxY
        tabs.selectedTabViewItemIndex = 1
        settle(0.09)
        var heights = [window.frame.height]
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: nil) { [window] _ in
            if let frame = window?.frame { heights.append(frame.height) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        tabs.selectedTabViewItemIndex = 0
        settle()
        try assertFitsSelection()
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
        XCTAssertEqual(window.frame.height, shortHeight, accuracy: 1)
        XCTAssertTrue(heights.allSatisfy { $0 >= shortHeight - 1 }, "Resize samples \(heights)")
        // Allow the one display frame that may already have been submitted when the click arrived.
        let tallest = try XCTUnwrap(heights.max())
        let peak = try XCTUnwrap(heights.firstIndex(of: tallest))
        XCTAssertLessThanOrEqual(peak, 1, "Resize samples \(heights)")
        XCTAssertTrue(zip(heights.dropFirst(peak), heights.dropFirst(peak + 1)).allSatisfy { $1 <= $0 + 1 }, "Resize samples \(heights)")
    }

    func testScrollingLayoutChangesOnlyResizeTheWindowWhileSelected() throws {
        tabs.selectedTabViewItemIndex = 1
        settle()
        let scrolling = try XCTUnwrap(tabs.tabView.selectedTabViewItem?.viewController as? PreferencesScrollingViewController)
        let height = try XCTUnwrap(scrolling.resetButtonHeightConstraint)
        let top = window.frame.maxY
        let initial = window.contentLayoutRect.height
        height.constant += 24
        tabs.updateWindowSize(for: scrolling)
        settle()
        try assertFitsSelection()
        XCTAssertEqual(window.contentLayoutRect.height, initial + 24, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)

        tabs.selectedTabViewItemIndex = 0
        height.constant += 24
        tabs.updateWindowSize(for: scrolling)
        settle()
        try assertFitsSelection()
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
    }

    func testRapidTabChangesKeepTheTopEdgeAndFinishAtTheLastSelection() throws {
        let anchor = window.frame
        var frames: [NSRect] = []
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: nil) { [window] _ in
            if let frame = window?.frame { frames.append(frame) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        for index in [1, 2, 3, 4, 5, 0, 1, 0, 2] {
            tabs.selectedTabViewItemIndex = index
            settle(0.03)
        }
        settle()
        try assertFitsSelection()
        XCTAssertFalse(frames.isEmpty)
        XCTAssertTrue(frames.allSatisfy { abs($0.maxY - anchor.maxY) <= 1 && abs($0.minX - anchor.minX) <= 1 })
        XCTAssertEqual(window.frame.maxY, anchor.maxY, accuracy: 1)
    }
}
