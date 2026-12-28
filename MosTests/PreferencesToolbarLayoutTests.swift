import XCTest
@testable import Mos_Debug

final class PreferencesToolbarLayoutTests: XCTestCase {

    private struct ToolbarSlotFrame: Equatable {
        let minX: CGFloat
        let width: CGFloat
    }

    private func collectTabSlotFrames(in window: NSWindow) -> [ToolbarSlotFrame] {
        guard let themeFrame = window.contentView?.superview else { return [] }
        var platters: [ToolbarSlotFrame] = []
        var viewers: [ToolbarSlotFrame] = []

        func walk(_ view: NSView) {
            let className = String(describing: type(of: view))
            if className == "NSToolbarPlatterView" {
                platters.append(ToolbarSlotFrame(minX: view.frame.minX, width: view.frame.width))
                return
            }
            if className == "NSToolbarItemViewer" {
                let isFlexibleSpace = view.subviews.contains {
                    String(describing: type(of: $0)).contains("FlexibleSpace")
                }
                if !isFlexibleSpace {
                    let frameInTheme = view.convert(view.bounds, to: themeFrame)
                    viewers.append(ToolbarSlotFrame(minX: frameInTheme.minX, width: frameInTheme.width))
                }
                return
            }
            for subview in view.subviews where subview !== window.contentView {
                walk(subview)
            }
        }

        walk(themeFrame)
        let active = platters.isEmpty ? viewers : platters
        return active.sorted { $0.minX < $1.minX }
    }

    private func assertSlotsMatch(
        _ lhs: [ToolbarSlotFrame],
        _ rhs: [ToolbarSlotFrame],
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.count, rhs.count, "\(context): slot count mismatch", file: file, line: line)
        for (index, pair) in zip(lhs, rhs).enumerated() {
            XCTAssertEqual(
                pair.0.minX,
                pair.1.minX,
                accuracy: 0.5,
                "\(context): tab \(index) minX shifted (\(pair.0.minX) -> \(pair.1.minX))",
                file: file,
                line: line
            )
            XCTAssertEqual(
                pair.0.width,
                pair.1.width,
                accuracy: 0.5,
                "\(context): tab \(index) width shifted (\(pair.0.width) -> \(pair.1.width))",
                file: file,
                line: line
            )
        }
    }

    func testInitialToolbarLayoutIsStableAcrossAppearancesAndTabSwitches() throws {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesWindowController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: "preferencesWindowController") as? PreferencesWindowController,
              let window = controller.window,
              let tabVC = controller.contentViewController as? PreferencesTabViewController else {
            return XCTFail("failed to instantiate preferencesWindowController")
        }
        defer {
            window.orderOut(nil)
            controller.close()
        }

        if #available(macOS 11.0, *) {
            XCTAssertEqual(window.toolbarStyle, .preference)
        }

        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertEqual(toolbar.visibleItems?.count, toolbar.items.count, "all toolbar items should fit without overflow")
        if #available(macOS 11.0, *) {
            XCTAssertEqual(toolbar.items.filter { $0.itemIdentifier == .flexibleSpace }.count, 4)
        }

        let initialSlots = collectTabSlotFrames(in: window)
        XCTAssertEqual(initialSlots.count, 6, "expected 6 tab items in preferences toolbar")
        for (index, slot) in initialSlots.enumerated() {
            XCTAssertGreaterThanOrEqual(
                slot.width,
                50,
                "initial tab \(index) collapsed to \(slot.width)pt before interaction"
            )
        }

        // Switching appearances must not collapse toolbar platter widths.
        if #available(macOS 10.14, *) {
            for (label, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua), ("light-again", .aqua)] {
                window.appearance = NSAppearance(named: name)
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
                let slots = collectTabSlotFrames(in: window)
                assertSlotsMatch(initialSlots, slots, context: "appearance \(label)")
            }
        }

        // Switching tabs and returning to General must preserve initial toolbar geometry.
        tabVC.selectedTabViewItemIndex = 1
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        let scrollingSlots = collectTabSlotFrames(in: window)
        assertSlotsMatch(initialSlots, scrollingSlots, context: "after selecting scrolling tab")

        tabVC.selectedTabViewItemIndex = 0
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        let returnedSlots = collectTabSlotFrames(in: window)
        assertSlotsMatch(initialSlots, returnedSlots, context: "after returning to general tab")
    }
}
