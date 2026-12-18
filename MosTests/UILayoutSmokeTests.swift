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

    private func writePNG(
        _ view: NSView,
        window: NSWindow,
        name: String,
        lightOnly: Bool = false
    ) throws {
        try FileManager.default.createDirectory(at: renderDirectory, withIntermediateDirectories: true)
        var appearances: [(String, NSAppearance.Name)] = [("light", .aqua)]
        if !lightOnly, #available(macOS 10.14, *) {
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

    func testCopyPreviewSheetsLayout() throws {
        let savedProvider = CLIInstaller.executablePathProvider
        defer { CLIInstaller.executablePathProvider = savedProvider }

        let parent = CLIIntegrationViewController()

        CLIInstaller.executablePathProvider = { "/Applications/Mos.app/Contents/MacOS/Mos" }
        let commandSheet = parent.makeManualInstallCommandPreviewController()
        XCTAssertEqual(commandSheet.contentText, CLIInstaller.manualInstallCommand)
        let commandView = commandSheet.view
        let commandWindow = layoutInWindow(commandView, width: 440)
        defer { commandWindow.orderOut(nil) }
        let commandHeight = commandView.fittingSize.height
        XCTAssert((140...320).contains(commandHeight), "command preview sheet height \(commandHeight) out of sane range")
        assertNoAmbiguity(in: commandView)
        assertNoCollapsedText(in: commandView)
        try writePNG(commandView, window: commandWindow, name: "cli-copy-command-sheet")

        CLIInstaller.executablePathProvider = {
            "/Users/example/Library/Developer/Xcode/DerivedData/Mos-abcdefghijklmnop/Build/Products/Debug/Mos Debug.app/Contents/MacOS/Mos Debug"
        }
        let longCommandSheet = parent.makeManualInstallCommandPreviewController()
        let longCommandView = longCommandSheet.view
        let longCommandWindow = layoutInWindow(longCommandView, width: 440)
        defer { longCommandWindow.orderOut(nil) }
        let longCommandHeight = longCommandView.fittingSize.height
        XCTAssert((150...380).contains(longCommandHeight), "long command preview sheet height \(longCommandHeight) out of sane range")
        assertNoAmbiguity(in: longCommandView)
        assertNoCollapsedText(in: longCommandView)
        try writePNG(longCommandView, window: longCommandWindow, name: "cli-copy-command-long-sheet")

        let diagnosticSheet = parent.makeDiagnosticPromptPreviewController()
        XCTAssertTrue(diagnosticSheet.contentText.contains("mos-cli"))
        let diagnosticView = diagnosticSheet.view
        let diagnosticWindow = layoutInWindow(diagnosticView, width: 440)
        defer { diagnosticWindow.orderOut(nil) }
        let diagnosticHeight = diagnosticView.fittingSize.height
        XCTAssert((140...320).contains(diagnosticHeight), "diagnostic preview sheet height \(diagnosticHeight) out of sane range")
        assertNoAmbiguity(in: diagnosticView)
        assertNoCollapsedText(in: diagnosticView)
        try writePNG(diagnosticView, window: diagnosticWindow, name: "cli-copy-diagnostic-sheet")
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

    func testButtonsAndApplicationCrossTabAlignmentAndOverlayScroller() throws {
        let savedGlobal = Options.shared.buttons.binding
        let savedApps = Options.shared.application.applications.allElements
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.buttons.binding = savedGlobal
                Options.shared.application.applications = EnhanceArray<Application>(
                    withArray: savedApps,
                    matchKey: "path",
                    keyExtractor: { $0.path },
                    uniqueKey: true,
                    forObserver: { Options.shared.markChanged(.application) }
                )
            }
        }
        let sampleBindings = [
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 4, modifiers: 0, deviceFilter: nil), systemShortcutName: "moveSpaceLeft", isEnabled: true),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil), systemShortcutName: "moveSpaceRight", isEnabled: true),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 1001, modifiers: 0, deviceFilter: nil), systemShortcutName: "missionControl", isEnabled: true),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 1002, modifiers: 0, deviceFilter: nil), systemShortcutName: "launchpad", isEnabled: true),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 1003, modifiers: 0, deviceFilter: nil), systemShortcutName: "missionControl", isEnabled: true),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 1004, modifiers: 0, deviceFilter: nil), systemShortcutName: "", isEnabled: false),
            ButtonBinding(triggerEvent: RecordedEvent(type: .mouse, code: 1005, modifiers: 0, deviceFilter: nil), systemShortcutName: "", isEnabled: false),
        ]
        let sampleApps = [
            ("/System/Applications/Calculator.app", "Calculator", ScrollAppPolicyMode.inherit, ButtonAppPolicyMode.inherit),
            ("/Applications/Xcode.app", "Xcode", .custom, .custom),
            ("/System/Applications/Utilities/Terminal.app", "Terminal", .disabled, .disabled),
            ("/System/Applications/Calendar.app", "Calendar", .inherit, .inherit),
            ("/System/Applications/Notes.app", "Notes", .inherit, .inherit),
            ("/System/Applications/Mail.app", "Mail", .inherit, .inherit),
            ("/System/Applications/Preview.app", "Preview", .inherit, .inherit),
        ].map { path, name, sMode, bMode -> Application in
            let app = Application(path: path, scrollMode: sMode, buttonMode: bMode)
            app.displayName = name
            return app
        }
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = sampleBindings
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: sampleApps,
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesButtonsViewController.self))
        guard let btnVC = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.buttons) as? PreferencesButtonsViewController,
              let appVC = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController else {
            return XCTFail("cannot instantiate buttons/application scenes")
        }

        let btnView = btnVC.view
        btnVC.viewWillAppear()
        let btnWin = layoutInWindow(btnView, width: 450)
        defer { btnWin.orderOut(nil) }
        btnVC.tableView.reloadData()
        btnVC.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        btnView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        btnView.layoutSubtreeIfNeeded()

        let appView = appVC.view
        appVC.viewWillAppear()
        let appWin = layoutInWindow(appView, width: 450)
        defer { appWin.orderOut(nil) }
        appVC.tableView.reloadData()
        appVC.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        appView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        appView.layoutSubtreeIfNeeded()

        guard let btnSV = btnVC.tableView.enclosingScrollView,
              let appSV = appVC.tableView.enclosingScrollView else {
            return XCTFail("missing scroll views")
        }

        // Overlay scroller stays locked even with 7 rows and never shrinks clipView below 450pt
        XCTAssertTrue(btnSV is OverlayScrollView)
        XCTAssertTrue(appSV is OverlayScrollView)
        XCTAssertEqual(btnSV.scrollerStyle, .overlay)
        XCTAssertEqual(appSV.scrollerStyle, .overlay)
        XCTAssertEqual(btnSV.contentView.bounds.width, 450, accuracy: 0.5)
        XCTAssertEqual(appSV.contentView.bounds.width, 450, accuracy: 0.5)
        if let btnVS = btnSV.verticalScroller, let appVS = appSV.verticalScroller {
            XCTAssertEqual(btnVS.frame.minY, appVS.frame.minY, accuracy: 0.5, "verticalScroller top must align flush with header divider on both tabs")
            XCTAssertEqual(btnVS.frame.height, appVS.frame.height, accuracy: 0.5, "verticalScroller height must match across tabs")
        }
        // Zero horizontal overflow preserves macOS .inset rounded pill selection
        XCTAssertLessThanOrEqual(btnVC.tableView.frame.width, btnSV.contentView.bounds.width + 0.5)
        XCTAssertLessThanOrEqual(appVC.tableView.frame.width, appSV.contentView.bounds.width + 0.5)

        guard let btnRV = btnVC.tableView.rowView(atRow: 0, makeIfNecessary: true),
              let appRV = appVC.tableView.rowView(atRow: 0, makeIfNecessary: true),
              let btnCell = btnVC.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ButtonTableCellView,
              let appCell = appVC.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView,
              let appIcon = appCell.imageView,
              let btnLeftHead = btnVC.tableHead.subviews.compactMap({ $0 as? NSTextField }).sorted(by: { $0.frame.minX < $1.frame.minX }).first,
              let appLeftHead = appVC.headerLabelsForTests.application else {
            return XCTFail("missing row views or header labels")
        }

        let btnRowFrame = btnRV.convert(btnRV.bounds, to: nil)
        let appRowFrame = appRV.convert(appRV.bounds, to: nil)
        let btnKeyFrame = btnCell.keyDisplayContainerView.convert(btnCell.keyDisplayContainerView.bounds, to: nil)
        let appIconFrame = appIcon.convert(appIcon.bounds, to: nil)
        let btnHeadFrame = btnLeftHead.convert(btnLeftHead.bounds, to: nil)
        let appHeadFrame = appLeftHead.convert(appLeftHead.bounds, to: nil)

        // Cross-tab alignment parity: identical left header, left row content, row 0 top Y, and row height
        XCTAssertEqual(btnHeadFrame.minX, appHeadFrame.minX, accuracy: 0.5, "left header misaligned between tabs")
        XCTAssertEqual(btnKeyFrame.minX, appIconFrame.minX, accuracy: 0.5, "left row content misaligned between tabs")
        XCTAssertEqual(btnRowFrame.maxY, appRowFrame.maxY, accuracy: 0.5, "first row top Y misaligned between tabs")
        XCTAssertEqual(btnRowFrame.height, appRowFrame.height, accuracy: 0.5, "row height misaligned between tabs")

        assertNoAmbiguity(in: btnView)
        assertNoCollapsedText(in: btnView)
        assertNoAmbiguity(in: appView)
        assertNoCollapsedText(in: appView)

        btnRV.isEmphasized = true
        appRV.isEmphasized = true
        try writePNG(btnView, window: btnWin, name: "buttons-tab-7rows")
        try writePNG(appView, window: appWin, name: "application-tab-7rows")
    }

    func testApplicationTabAllLocalesAlignmentAndRender() throws {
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

        let appBundle = Bundle(for: PreferencesApplicationViewController.self)
        let locales = appBundle.localizations.filter { $0 != "Base" }.sorted()
        XCTAssertGreaterThanOrEqual(locales.count, 15, "expected all 15 compiled locales, got \(locales)")

        let storyboard = NSStoryboard(name: "Main", bundle: appBundle)
        guard let controller = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController else {
            return XCTFail("cannot instantiate application scene")
        }
        let view = controller.view
        controller.viewWillAppear()
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }

        for locale in locales {
            guard let lprojPath = appBundle.path(forResource: locale, ofType: "lproj"),
                  let localeBundle = Bundle(path: lprojPath) else {
                XCTFail("missing lproj bundle for \(locale)")
                continue
            }
            let appTitle = localeBundle.localizedString(forKey: "89F-B4-NIY.title", value: "Application", table: "Main")
            let allowlistTitle = localeBundle.localizedString(forKey: "Ksp-g1-48g.title", value: "Allow list Mode", table: "Main")
            let scrollTitle = localeBundle.localizedString(forKey: "app_column_scrolling", value: "Scrolling", table: "Localizable")
            let buttonsTitle = localeBundle.localizedString(forKey: "app_column_buttons", value: "Buttons", table: "Localizable")

            controller.allowlistModeCheckBox.title = allowlistTitle
            controller.applyLocalizedHeaderTitlesForTests(
                application: appTitle,
                scrolling: scrollTitle,
                buttons: buttonsTitle
            )
            controller.tableView.reloadData()
            view.layoutSubtreeIfNeeded()
            controller.viewDidLayout()
            view.layoutSubtreeIfNeeded()

            assertNoAmbiguity(in: view)
            assertNoCollapsedText(in: view)

            let labels = controller.headerLabelsForTests
            guard let appLabel = labels.application,
                  let scrollLabel = labels.scrolling,
                  let buttonsLabel = labels.buttons,
                  let scrollCell = controller.tableView.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTableCellView,
                  let buttonsCell = controller.tableView.view(atColumn: 2, row: 0, makeIfNecessary: true) as? NSTableCellView,
                  let scrollButton = scrollCell.subviews.first(where: { $0 is NSButton }),
                  let buttonsButton = buttonsCell.subviews.first(where: { $0 is NSButton }) else {
                XCTFail("missing header labels or row buttons for \(locale)")
                continue
            }

            let appFrame = appLabel.convert(appLabel.bounds, to: nil)
            let scrollHeaderFrame = scrollLabel.convert(scrollLabel.bounds, to: nil)
            let buttonsHeaderFrame = buttonsLabel.convert(buttonsLabel.bounds, to: nil)
            let scrollIconFrame = scrollButton.convert(scrollButton.bounds, to: nil)
            let buttonsIconFrame = buttonsButton.convert(buttonsButton.bounds, to: nil)

            let scrollDelta = scrollHeaderFrame.midX - scrollIconFrame.midX
            let buttonsDelta = buttonsHeaderFrame.midX - buttonsIconFrame.midX
            let headerGap = buttonsHeaderFrame.minX - scrollHeaderFrame.maxX
            let leftGap = scrollHeaderFrame.minX - appFrame.maxX
            let rightMargin = 450.0 - buttonsHeaderFrame.maxX
            let colW = controller.tableView.tableColumns[1].width

            print(String(
                format: "[AppColumnsI18n] locale=%@ colW=%.0f scroll='%@'(%.0f) btn='%@'(%.0f) scrollDelta=%.2f btnDelta=%.2f gap=%.1f leftGap=%.1f rightMargin=%.1f",
                locale, colW, scrollTitle, scrollHeaderFrame.width, buttonsTitle, buttonsHeaderFrame.width,
                scrollDelta, buttonsDelta, headerGap, leftGap, rightMargin
            ))

            XCTAssertLessThanOrEqual(abs(scrollDelta), 1.0, "\(locale): scrolling header center (\(scrollHeaderFrame.midX)) misaligned with icon center (\(scrollIconFrame.midX))")
            XCTAssertLessThanOrEqual(abs(buttonsDelta), 1.0, "\(locale): buttons header center (\(buttonsHeaderFrame.midX)) misaligned with icon center (\(buttonsIconFrame.midX))")
            XCTAssertLessThanOrEqual(buttonsIconFrame.maxX, 450.0, "\(locale): buttons icon clipped outside 450pt viewport (\(buttonsIconFrame.maxX))")
            XCTAssertGreaterThanOrEqual(headerGap, 5.5, "\(locale): headers too close (gap=\(headerGap))")
            XCTAssertGreaterThanOrEqual(leftGap, 8.0, "\(locale): scrolling header too close to application header (leftGap=\(leftGap))")
            XCTAssertGreaterThanOrEqual(rightMargin, 7.0, "\(locale): buttons header too close to right edge (rightMargin=\(rightMargin))")

            try writePNG(view, window: window, name: "application-tab-locale-\(locale)", lightOnly: true)
        }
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
