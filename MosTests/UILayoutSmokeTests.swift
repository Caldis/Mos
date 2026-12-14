import XCTest
@testable import Mos_Debug

/// 偏好设置 UI 的离屏布局冒烟:
/// - 全子树无约束歧义 (hasAmbiguousLayout)
/// - 无坍缩文本 (可见 NSTextField 的尺寸必须为正)
/// - 高度落在合理区间
/// - 渲染 PNG 供人工核验 (路径打印在测试日志; MOS_UI_RENDER_DIR 可重定向)
final class UILayoutSmokeTests: XCTestCase {

    private var renderDirectory: URL {
        let base = ProcessInfo.processInfo.environment["MOS_UI_RENDER_DIR"]
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("mos-ui-render")
        return URL(fileURLWithPath: base, isDirectory: true)
    }

    private func layoutInWindow(_ view: NSView, width: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let height = max(view.fittingSize.height, 24)
        window.setContentSize(NSSize(width: width, height: height))
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func assertNoAmbiguity(in view: NSView, path: String = "root",
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(view.hasAmbiguousLayout, "ambiguous layout at \(path)", file: file, line: line)
        for (index, subview) in view.subviews.enumerated() {
            assertNoAmbiguity(in: subview, path: "\(path)/\(index):\(type(of: subview))", file: file, line: line)
        }
    }

    private func assertNoCollapsedText(in view: NSView, path: String = "root",
                                       file: StaticString = #filePath, line: UInt = #line) {
        if let field = view as? NSTextField, !field.isHidden, !field.stringValue.isEmpty {
            XCTAssertGreaterThan(field.frame.width, 8, "collapsed text width at \(path): '\(field.stringValue)'", file: file, line: line)
            XCTAssertGreaterThan(field.frame.height, 8, "collapsed text height at \(path): '\(field.stringValue)'", file: file, line: line)
        }
        for (index, subview) in view.subviews.enumerated() {
            assertNoCollapsedText(in: subview, path: "\(path)/\(index):\(type(of: subview))", file: file, line: line)
        }
    }

    private func writePNG(_ view: NSView, window: NSWindow, name: String) throws {
        try FileManager.default.createDirectory(at: renderDirectory, withIntermediateDirectories: true)
        var appearances: [(String, NSAppearance.Name)] = [("light", .aqua)]
        if #available(macOS 10.14, *) {
            appearances.insert(("dark", .darkAqua), at: 0)
        }
        for (suffix, appearanceName) in appearances {
            window.appearance = NSAppearance(named: appearanceName)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                XCTFail("cannot build bitmap rep for \(name)")
                return
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            // 垫窗口底色后输出 (无背景视图的产物带透明通道, 暗色文字直接看不可读).
            // 关键: NSBitmapImageRep.draw(in:) 默认 copy 语义, 会连 alpha 一起覆盖
            // 底色 —— 必须显式 .sourceOver (真实踩过的坑).
            let backdrop = suffix == "dark"
                ? NSColor(calibratedWhite: 0.16, alpha: 1)
                : NSColor(calibratedWhite: 0.93, alpha: 1)
            guard let backed = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ), let context = NSGraphicsContext(bitmapImageRep: backed) else {
                XCTFail("cannot build compose context for \(name)")
                return
            }
            let pixelBounds = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            backdrop.setFill()
            pixelBounds.fill()
            rep.draw(in: pixelBounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            guard let png = backed.representation(using: .png, properties: [:]) else {
                XCTFail("cannot encode png for \(name)")
                return
            }
            let url = renderDirectory.appendingPathComponent("\(name)-\(suffix).png")
            try png.write(to: url)
            print("[UILayoutSmoke] rendered \(url.path)")
        }
    }

    func testCLIIntegrationSheetLayout() throws {
        let controller = CLIIntegrationViewController()
        let view = controller.view
        controller.viewWillAppear()
        let window = layoutInWindow(view, width: 520)
        defer { window.orderOut(nil) }
        let height = view.fittingSize.height
        XCTAssert((320...900).contains(height), "sheet height \(height) out of sane range")
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "cli-sheet")
    }

    func testGeneralTabLayout() throws {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: CLIIntegrationViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: "general") as? NSViewController else {
            return XCTFail("cannot instantiate the general scene")
        }
        let view = controller.view
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }
        let height = view.fittingSize.height
        XCTAssert((120...220).contains(height), "general tab height \(height) out of sane range")
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "general-tab")
    }

    func testApplicationTabThreeColumnLayout() throws {
        let savedApps = Options.shared.application.applications.allElements
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.application.applications = EnhanceArray<Application>(
                    withArray: savedApps,
                    matchKey: "path",
                    keyExtractor: { $0.path },
                    uniqueKey: true,
                    forObserver: { Options.shared.markChanged(.application) }
                )
            }
        }

        let app1 = Application(path: "/System/Applications/Calculator.app", scrollMode: .inherit, buttonMode: .inherit)
        app1.displayName = "Calculator"
        let app2 = Application(
            path: "/Applications/Xcode.app",
            scrollMode: .custom,
            buttons: OPTIONS_BUTTONS_DEFAULT(binding: [
                ButtonBinding(
                    triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
                    systemShortcutName: "copy",
                    isEnabled: true
                ),
            ]),
            buttonMode: .custom
        )
        app2.displayName = "Xcode"
        let app3 = Application(path: "/System/Applications/Utilities/Terminal.app", scrollMode: .disabled, buttonMode: .disabled)
        app3.displayName = "Terminal"

        Options.shared.withReadingLockForTests {
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: [app1, app2, app3],
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController else {
            return XCTFail("cannot instantiate application scene")
        }
        let view = controller.view
        controller.viewWillAppear()
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }
        controller.tableView.reloadData()
        view.layoutSubtreeIfNeeded()
        let height = view.fittingSize.height
        XCTAssert((300...420).contains(height), "application tab height \(height) out of sane range")
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "application-tab")
    }

    func testPerAppButtonsPopoversLayout() throws {
        let savedGlobal = Options.shared.buttons.binding
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.buttons.binding = savedGlobal
            }
        }

        let sampleGlobal = [
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
                systemShortcutName: "missionControl",
                isEnabled: true
            ),
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: 4, modifiers: 0, deviceFilter: nil),
                systemShortcutName: "moveSpaceLeft",
                isEnabled: true
            ),
        ]
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = sampleGlobal
        }

        let cases: [(name: String, mode: ButtonAppPolicyMode, bindings: [ButtonBinding])] = [
            ("app-buttons-popover-inherit", .inherit, []),
            ("app-buttons-popover-custom", .custom, [
                ButtonBinding(
                    triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
                    systemShortcutName: "custom::8:1048576",
                    isEnabled: true
                ),
            ]),
            ("app-buttons-popover-disabled", .disabled, sampleGlobal),
        ]

        for entry in cases {
            let app = Application(
                path: "/Applications/Xcode.app",
                buttons: OPTIONS_BUTTONS_DEFAULT(binding: entry.bindings),
                buttonMode: entry.mode
            )
            app.displayName = "Xcode"

            let controller = PreferencesButtonsWithApplicationViewController()
            controller.updateTargetApplication(with: app)
            let view = controller.view
            controller.currentContentViewController?.viewWillAppear()
            let window = layoutInWindow(view, width: 450)
            defer { window.orderOut(nil) }
            let height = view.fittingSize.height
            XCTAssert((360...460).contains(height), "\(entry.name) height \(height) out of sane range")
            assertNoAmbiguity(in: view)
            assertNoCollapsedText(in: view)
            try writePNG(view, window: window, name: entry.name)
        }
    }

    func testPerAppScrollingPopoverLayout() throws {
        let app = Application(path: "/Applications/Xcode.app", scrollMode: .custom)
        app.displayName = "Xcode"
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingWithApplicationViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.scrollingWithApplication) as? PreferencesScrollingWithApplicationViewController else {
            return XCTFail("cannot instantiate scrollingWithApplication scene")
        }
        controller.updateTargetApplication(with: app)
        let view = controller.view
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }
        let height = view.fittingSize.height
        XCTAssert((400...560).contains(height), "scrolling popover height \(height) out of sane range")
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "app-scrolling-popover")
    }
}
