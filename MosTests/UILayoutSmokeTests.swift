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
        XCTAssert((320...820).contains(height), "sheet height \(height) out of sane range")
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
    func testApplicationsTabSearchLayout() throws {
        let previous = Options.shared.application.applications
        let example = Application(path: "/System/Applications/Calendar.app")
        Options.shared.application.applications = EnhanceArray(withArray: [example], matchKey: "path")
        defer { Options.shared.application.applications = previous }

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        let controller = try XCTUnwrap(storyboard.instantiateController(withIdentifier: "application") as? PreferencesApplicationViewController)
        let view = controller.view
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }

        let search = try XCTUnwrap(controller.searchField)
        let header = try XCTUnwrap(search.superview)
        let labels = header.subviews.compactMap { $0 as? NSTextField }.filter { $0 !== search }
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(search.frame.midX, header.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(search.frame.height, 28, accuracy: 1)
        for label in labels {
            XCTAssertEqual(label.frame.midY, search.frame.midY, accuracy: 0.5)
            XCTAssertFalse(label.frame.intersects(search.frame))
        }
        assertNoAmbiguity(in: header)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "applications-tab")
    }

}
