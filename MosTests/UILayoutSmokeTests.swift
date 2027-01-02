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
        XCTAssert((320...560).contains(height), "compact CLI integration sheet height \(height) out of sane range")
        if #available(macOS 11.0, *) {
            for copyButton in controller.copyButtonsForTests {
                XCTAssertNotNil(copyButton.image, "copy button '\(copyButton.title)' should display an SF Symbol icon on macOS 11+")
            }
        }
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "cli-sheet")
    }

    func testAgentSkillsSheetLayoutAndSummary() throws {
        let savedHome = CLISkillCommand.homeDirectoryProvider
        let savedApps = CLISkillCommand.applicationsDirectoryProvider
        let savedBins = CLISkillCommand.binarySearchDirectoriesProvider
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mos-skills-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            CLISkillCommand.homeDirectoryProvider = savedHome
            CLISkillCommand.applicationsDirectoryProvider = savedApps
            CLISkillCommand.binarySearchDirectoriesProvider = savedBins
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let fakeApps = tempRoot.appendingPathComponent("apps", isDirectory: true)
        let fakeBins = tempRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBins, withIntermediateDirectories: true)

        CLISkillCommand.homeDirectoryProvider = { fakeHome }
        CLISkillCommand.applicationsDirectoryProvider = { fakeApps }
        CLISkillCommand.binarySearchDirectoriesProvider = { [fakeBins] }

        let parent = CLIIntegrationViewController()
        _ = parent.view

        // 0 detected agents
        parent.refreshSkillSummary()
        XCTAssertFalse(parent.manageSkillsButtonEnabledForTests)
        XCTAssertEqual(
            parent.skillSummaryTextForTests,
            NSLocalizedString("No installed agents detected", comment: "")
        )

        // 2 detected agents, 0 installed
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        parent.refreshSkillSummary()
        XCTAssertTrue(parent.manageSkillsButtonEnabledForTests)
        XCTAssertEqual(
            parent.skillSummaryTextForTests,
            String(format: NSLocalizedString("%d / %d installed", comment: ""), 0, 2)
        )

        // 1 in-sync installed
        let installResult = CLISkillCommand.install(for: .claudeCode)
        if case let .failure(err) = installResult {
            XCTFail("expected skill install to succeed: \(err)")
        }
        parent.refreshSkillSummary()
        XCTAssertEqual(
            parent.skillSummaryTextForTests,
            String(format: NSLocalizedString("%d / %d installed", comment: ""), 1, 2)
        )

        // 1 out-of-sync update available
        let codexSkillFile = CLISkillCommand.AgentTarget.codex.skillFileURL(homeDirectory: fakeHome)
        try FileManager.default.createDirectory(at: codexSkillFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "stale skill content".write(to: codexSkillFile, atomically: true, encoding: .utf8)
        parent.refreshSkillSummary()
        XCTAssertEqual(
            parent.skillSummaryTextForTests,
            String(format: NSLocalizedString("%d / %d installed · %d update", comment: ""), 2, 2, 1)
        )

        // Compact secondary sheet (3 agents -> no scroll view)
        let compactSheet = parent.makeAgentSkillsSheetController(targets: [.claudeCode, .codex, .antigravity])
        let compactView = compactSheet.view
        compactSheet.viewWillAppear()
        let compactWindow = layoutInWindow(compactView, width: 440)
        defer { compactWindow.orderOut(nil) }
        XCTAssertEqual(compactSheet.rowCountForTests, 3)
        XCTAssertFalse(compactSheet.usesScrollViewForTests)
        let compactHeight = compactView.fittingSize.height
        XCTAssert((180...320).contains(compactHeight), "compact skills sheet height \(compactHeight) out of sane range")
        assertNoAmbiguity(in: compactView)
        assertNoCollapsedText(in: compactView)
        try writePNG(compactView, window: compactWindow, name: "cli-skills-sheet-compact")

        // Full secondary sheet (all 9 current agents fit cleanly without clipping)
        let fullSheet = parent.makeAgentSkillsSheetController(targets: CLISkillCommand.AgentTarget.allCases)
        let fullView = fullSheet.view
        fullSheet.viewWillAppear()
        let fullWindow = layoutInWindow(fullView, width: 440)
        defer { fullWindow.orderOut(nil) }
        XCTAssertEqual(fullSheet.rowCountForTests, CLISkillCommand.AgentTarget.allCases.count)
        XCTAssertFalse(fullSheet.usesScrollViewForTests)
        let fullHeight = fullView.fittingSize.height
        XCTAssert((360...480).contains(fullHeight), "9-agent skills sheet height \(fullHeight) out of sane range")
        assertNoAmbiguity(in: fullView)
        assertNoCollapsedText(in: fullView)
        try writePNG(fullView, window: fullWindow, name: "cli-skills-sheet-9agents")

        // Overflow secondary sheet (>10 agents -> capped OverlayScrollView)
        let overflowTargets = CLISkillCommand.AgentTarget.allCases + [.claudeCode, .codex]
        let overflowSheet = parent.makeAgentSkillsSheetController(targets: overflowTargets)
        let overflowView = overflowSheet.view
        overflowSheet.viewWillAppear()
        let overflowWindow = layoutInWindow(overflowView, width: 440)
        defer { overflowWindow.orderOut(nil) }
        XCTAssertEqual(overflowSheet.rowCountForTests, overflowTargets.count)
        XCTAssertTrue(overflowSheet.usesScrollViewForTests)
        let overflowHeight = overflowView.fittingSize.height
        XCTAssert((400...500).contains(overflowHeight), "overflow skills sheet height \(overflowHeight) out of sane range")
        assertNoAmbiguity(in: overflowView)
        assertNoCollapsedText(in: overflowView)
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

        let manualSkillSheet = parent.makeManualSkillPromptPreviewController()
        XCTAssertTrue(manualSkillSheet.contentText.contains("mos skill print"))
        XCTAssertTrue(manualSkillSheet.contentText.contains("Mos Debug.app/Contents/MacOS/Mos Debug"))
        let manualSkillView = manualSkillSheet.view
        let manualSkillWindow = layoutInWindow(manualSkillView, width: 440)
        defer { manualSkillWindow.orderOut(nil) }
        let manualSkillHeight = manualSkillView.fittingSize.height
        XCTAssert((140...320).contains(manualSkillHeight), "manual skill prompt preview sheet height \(manualSkillHeight) out of sane range")
        assertNoAmbiguity(in: manualSkillView)
        assertNoCollapsedText(in: manualSkillView)
        try writePNG(manualSkillView, window: manualSkillWindow, name: "cli-copy-skill-prompt-sheet")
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

    func testPreferencesWindowInitialToolbarLayout() throws {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesWindowController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: "preferencesWindowController") as? PreferencesWindowController,
              let window = controller.window,
              let contentView = window.contentView,
              let themeFrame = contentView.superview else {
            return XCTFail("cannot instantiate preferencesWindowController")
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
        window.orderBack(nil)
        window.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssert((200...320).contains(window.frame.height), "preferences initial window height \(window.frame.height) out of sane range")
        assertNoAmbiguity(in: contentView)
        assertNoCollapsedText(in: contentView)
        try writePNG(themeFrame, window: window, name: "preferences-window-toolbar")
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

        let cases: [(name: String, mode: ButtonAppPolicyMode, globalBindings: [ButtonBinding], appBindings: [ButtonBinding], expectCenteredEmpty: Bool)] = [
            ("app-buttons-popover-inherit", .inherit, sampleGlobal, [], false),
            ("app-buttons-popover-inherit-empty", .inherit, [], [], true),
            ("app-buttons-popover-custom", .custom, sampleGlobal, [
                ButtonBinding(
                    triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
                    systemShortcutName: "custom::8:1048576",
                    isEnabled: true
                ),
            ], false),
            ("app-buttons-popover-custom-empty", .custom, sampleGlobal, [], false),
            ("app-buttons-popover-disabled", .disabled, sampleGlobal, sampleGlobal, true),
        ]

        for entry in cases {
            Options.shared.withReadingLockForTests {
                Options.shared.buttons.binding = entry.globalBindings
            }
            let app = Application(
                path: "/Applications/Xcode.app",
                buttons: OPTIONS_BUTTONS_DEFAULT(binding: entry.appBindings),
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
            if let buttonsVC = controller.currentContentViewController, !buttonsVC.tableEmpty.isHidden {
                let emptyMidY = buttonsVC.tableEmpty.convert(buttonsVC.tableEmpty.bounds, to: buttonsVC.view).midY
                let contentMidY = buttonsVC.view.bounds.midY
                if entry.expectCenteredEmpty {
                    XCTAssertLessThanOrEqual(
                        abs(emptyMidY - contentMidY),
                        1.0,
                        "\(entry.name): read-only empty state must be vertically centered in embedded content area (emptyMidY=\(emptyMidY), contentMidY=\(contentMidY))"
                    )
                } else {
                    XCTAssertGreaterThan(
                        emptyMidY,
                        contentMidY + 20.0,
                        "\(entry.name): editable empty state with createButton must sit above vertical center (emptyMidY=\(emptyMidY), contentMidY=\(contentMidY))"
                    )
                }
            }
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

    func testApplicationTableRowContextMenu() throws {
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

        let appA = Application(path: "/Applications/Safari.app", scrollMode: .custom, buttonMode: .inherit)
        appA.displayName = "Safari"
        let appB = Application(path: "/Applications/Xcode.app", scrollMode: .inherit, buttonMode: .custom)
        appB.displayName = "Xcode"
        Options.shared.withReadingLockForTests {
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: [appA, appB],
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController else {
            return XCTFail("cannot instantiate PreferencesApplicationViewController")
        }
        let view = controller.view
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }
        controller.tableView.reloadData()
        view.layoutSubtreeIfNeeded()
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        let menu = try XCTUnwrap(controller.tableView.menu, "Application table must attach a row context menu")
        XCTAssertTrue(menu.delegate === controller)

        // Empty-area or out-of-bounds right-click produces no menu items.
        controller.populateRowContextMenu(menu, forRow: -1)
        XCTAssertTrue(menu.items.isEmpty)
        controller.populateRowContextMenu(menu, forRow: 2)
        XCTAssertTrue(menu.items.isEmpty)

        // Unrelated add-source menu is untouched by menuNeedsUpdate.
        let sourceItemCount = controller.applicationSourceMenuControl.items.count
        controller.menuNeedsUpdate(controller.applicationSourceMenuControl)
        XCTAssertEqual(controller.applicationSourceMenuControl.items.count, sourceItemCount)

        // Right-clicking unselected row 1 exposes Scrolling, Buttons, separator, Remove.
        controller.populateRowContextMenu(menu, forRow: 1)
        XCTAssertEqual(menu.items.count, 4)
        XCTAssertEqual(menu.items[0].title, NSLocalizedString("app_column_scrolling", comment: ""))
        XCTAssertEqual(menu.items[1].title, NSLocalizedString("app_column_buttons", comment: ""))
        XCTAssertTrue(menu.items[2].isSeparatorItem)
        XCTAssertEqual(menu.items[3].title, NSLocalizedString("Remove", comment: ""))
        if #available(macOS 11.0, *) {
            XCTAssertNotNil(menu.items[3].image)
        }

        let expectedScrollCell = try XCTUnwrap(controller.tableView.view(atColumn: 1, row: 1, makeIfNecessary: true) as? NSTableCellView)
        let expectedScrollButton = try XCTUnwrap(expectedScrollCell.subviews.first(where: { $0 is NSButton }) as? NSButton)
        let expectedButtonsCell = try XCTUnwrap(controller.tableView.view(atColumn: 2, row: 1, makeIfNecessary: true) as? NSTableCellView)
        let expectedButtonsButton = try XCTUnwrap(expectedButtonsCell.subviews.first(where: { $0 is NSButton }) as? NSButton)

        // Clicking Scrolling from context menu pops up from row 1's Scrolling icon button.
        var presented: (vc: NSViewController, anchor: NSButton, row: Int)?
        controller.popoverPresentationObserverForTests = { vc, anchor, row in
            presented = (vc, anchor, row)
        }
        menu.performActionForItem(at: 0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(presented?.vc is PreferencesScrollingWithApplicationViewController)
        XCTAssertEqual(presented?.row, 1)
        XCTAssertTrue(presented?.anchor === expectedScrollButton, "Scrolling context menu must anchor popover to row's Scrolling icon button")
        if let vc = presented?.vc {
            controller.dismiss(vc)
        }

        // Clicking Buttons from context menu pops up from row 1's Buttons icon button.
        presented = nil
        menu.performActionForItem(at: 1)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(presented?.vc is PreferencesButtonsWithApplicationViewController)
        XCTAssertEqual(presented?.row, 1)
        XCTAssertTrue(presented?.anchor === expectedButtonsButton, "Buttons context menu must anchor popover to row's Buttons icon button")
        if let vc = presented?.vc {
            controller.dismiss(vc)
        }
        controller.popoverPresentationObserverForTests = nil

        // Clicking Remove removes row 1 while keeping row 0.
        menu.performActionForItem(at: 3)

        XCTAssertEqual(Options.shared.application.applications.allElements.map(\.path), ["/Applications/Safari.app"])
        XCTAssertEqual(controller.tableView.numberOfRows, 1)

        // Removing the last remaining app disables delete button and reveals empty state.
        controller.populateRowContextMenu(menu, forRow: 0)
        XCTAssertEqual(menu.items.count, 4)
        menu.performActionForItem(at: 3)
        XCTAssertEqual(Options.shared.application.applications.count, 0)
        XCTAssertFalse(controller.delButton.isEnabled)
        XCTAssertFalse(controller.tableEmpty.isHidden)
    }

    func testButtonsTableRowContextMenu() throws {
        let savedGlobal = Options.shared.buttons.binding
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.buttons.binding = savedGlobal
            }
        }

        let bindingA = ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
            systemShortcutName: "missionControl",
            isEnabled: true
        )
        let bindingB = ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: 4, modifiers: 0, deviceFilter: nil),
            systemShortcutName: "moveSpaceLeft",
            isEnabled: true
        )
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = [bindingA, bindingB]
        }

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesButtonsViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.buttons) as? PreferencesButtonsViewController else {
            return XCTFail("cannot instantiate PreferencesButtonsViewController")
        }
        _ = controller.view
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        let menu = try XCTUnwrap(controller.tableView.menu, "Buttons table must attach a row context menu")
        XCTAssertTrue(menu.delegate === controller)

        // Empty area right-click produces no items.
        controller.populateRowContextMenu(menu, forRow: -1)
        XCTAssertTrue(menu.items.isEmpty)

        // Right-clicking unselected row 1 removes only bindingB and preserves bindingA.
        controller.populateRowContextMenu(menu, forRow: 1)
        XCTAssertEqual(menu.items.count, 1)
        XCTAssertEqual(menu.items[0].title, NSLocalizedString("Remove", comment: ""))
        if #available(macOS 11.0, *) {
            XCTAssertNotNil(menu.items[0].image)
        }
        menu.performActionForItem(at: 0)
        XCTAssertEqual(Options.shared.buttons.binding.map(\.id), [bindingA.id])
        XCTAssertEqual(controller.tableView.numberOfRows, 1)

        // Per-app inherit and disabled modes must NOT expose a Remove context menu item.
        let inheritedApp = Application(path: "/Applications/Notes.app", buttons: OPTIONS_BUTTONS_DEFAULT(binding: []), buttonMode: .inherit)
        controller.currentTargetApplication = inheritedApp
        controller.populateRowContextMenu(menu, forRow: 0)
        XCTAssertTrue(menu.items.isEmpty, "Inherited per-app buttons must be read-only")

        let disabledApp = Application(path: "/Applications/Notes.app", buttons: OPTIONS_BUTTONS_DEFAULT(binding: [bindingA]), buttonMode: .disabled)
        controller.currentTargetApplication = disabledApp
        controller.populateRowContextMenu(menu, forRow: 0)
        XCTAssertTrue(menu.items.isEmpty, "Disabled per-app buttons must be read-only")

        // Per-app custom mode allows removing its custom binding via context menu.
        let customBinding = ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
            systemShortcutName: "custom::8:1048576",
            isEnabled: true
        )
        let customApp = Application(path: "/Applications/Xcode.app", buttons: OPTIONS_BUTTONS_DEFAULT(binding: [customBinding]), buttonMode: .custom)
        controller.currentTargetApplication = customApp
        controller.populateRowContextMenu(menu, forRow: 0)
        XCTAssertEqual(menu.items.count, 1)
        menu.performActionForItem(at: 0)
        XCTAssertTrue(customApp.buttons.binding.isEmpty)
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
    }

    func testLogiSelfTestWizardHUDLayout() throws {
        func makeStep(
            _ index: Int,
            kind: InteractiveStepKind,
            title: String,
            channel: String,
            cid: String,
            mosCode: UInt16 = 0,
            nativeButton: UInt16? = nil,
            state: InteractiveStepState,
            down: Bool = false,
            up: Bool = false,
            bridgeResult: String? = nil,
            cleanRelease: Bool? = nil,
            durationMs: Int? = nil,
            note: String? = nil
        ) -> InteractiveStepSnapshot {
            InteractiveStepSnapshot(
                index: index,
                kind: kind,
                title: title,
                channel: channel,
                cid: cid,
                mosCode: mosCode,
                nativeButton: nativeButton,
                state: state,
                downObserved: down,
                upObserved: up,
                bridgeResult: bridgeResult,
                cleanRelease: cleanRelease,
                durationMs: durationMs,
                note: note
            )
        }

        let autoSteps = [
            makeStep(1, kind: .autoDivertVerify, title: LogiInteractiveCopy.autoDivertVerifyTitle, channel: "AUTO", cid: "--", state: .runningAuto),
            makeStep(2, kind: .hidppButton, title: "Smart Shift", channel: "HID++", cid: "0x00C4", mosCode: 1001, state: .pending),
            makeStep(3, kind: .nativeMouseButton, title: "Middle", channel: "Native #2", cid: "0x0052", mosCode: 1005, nativeButton: 2, state: .pending),
            makeStep(4, kind: .nativeMouseButton, title: "Back", channel: "Native #3", cid: "0x0053", mosCode: 1006, nativeButton: 3, state: .pending),
            makeStep(5, kind: .nativeMouseButton, title: "Forward", channel: "Native #4", cid: "0x0056", mosCode: 1007, nativeButton: 4, state: .pending),
            makeStep(6, kind: .autoDivertRestore, title: LogiInteractiveCopy.autoDivertRestoreTitle, channel: "AUTO", cid: "--", state: .pending),
        ]
        let autoSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "preview-auto",
            status: .running,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            currentStepIndex: 1,
            totalSteps: 6,
            passedCount: 0,
            failedCount: 0,
            skippedCount: 0,
            promptText: LogiInteractiveCopy.autoDivertVerifyTitle,
            liveFeedback: LogiInteractiveCopy.autoDivertVerifyFeedback(),
            remainingSeconds: 10,
            timeoutSeconds: 10,
            lastObservedEvent: nil,
            updatedAt: "2026-12-21T12:00:00.000+08:00",
            steps: autoSteps
        )

        let waitingSteps = [
            makeStep(1, kind: .autoDivertVerify, title: LogiInteractiveCopy.autoDivertVerifyTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 840, note: "HID++ bit0=1 · BLE Native bit0=0"),
            makeStep(2, kind: .hidppButton, title: "Smart Shift", channel: "HID++", cid: "0x00C4", mosCode: 1001, state: .waitingDown),
            makeStep(3, kind: .nativeMouseButton, title: "Middle", channel: "Native #2", cid: "0x0052", mosCode: 1005, nativeButton: 2, state: .pending),
            makeStep(4, kind: .nativeMouseButton, title: "Back", channel: "Native #3", cid: "0x0053", mosCode: 1006, nativeButton: 3, state: .pending),
            makeStep(5, kind: .nativeMouseButton, title: "Forward", channel: "Native #4", cid: "0x0056", mosCode: 1007, nativeButton: 4, state: .pending),
            makeStep(6, kind: .autoDivertRestore, title: LogiInteractiveCopy.autoDivertRestoreTitle, channel: "AUTO", cid: "--", state: .pending),
        ]
        let waitingSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "preview-waiting",
            status: .running,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            currentStepIndex: 2,
            totalSteps: 6,
            passedCount: 1,
            failedCount: 0,
            skippedCount: 0,
            promptText: LogiInteractiveCopy.pressPrompt(button: "Smart Shift"),
            liveFeedback: LogiInteractiveCopy.waitingFeedback(kind: .hidppButton),
            remainingSeconds: 26,
            timeoutSeconds: 30,
            lastObservedEvent: nil,
            updatedAt: "2026-12-21T12:00:02.000+08:00",
            steps: waitingSteps
        )

        let pressedNativeSteps = [
            makeStep(1, kind: .autoDivertVerify, title: LogiInteractiveCopy.autoDivertVerifyTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 840, note: "HID++ bit0=1 · BLE Native bit0=0"),
            makeStep(2, kind: .hidppButton, title: "Smart Shift", channel: "HID++", cid: "0x00C4", mosCode: 1001, state: .passed, down: true, up: true, bridgeResult: "consumed", cleanRelease: true, durationMs: 128, note: "bridge:consumed · 无残留"),
            makeStep(3, kind: .nativeMouseButton, title: "Middle", channel: "Native #2", cid: "0x0052", mosCode: 1005, nativeButton: 2, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 96, note: "Native CGEvent · 无残留"),
            makeStep(4, kind: .nativeMouseButton, title: "Back", channel: "Native #3", cid: "0x0053", mosCode: 1006, nativeButton: 3, state: .pressedDown, down: true),
            makeStep(5, kind: .nativeMouseButton, title: "Forward", channel: "Native #4", cid: "0x0056", mosCode: 1007, nativeButton: 4, state: .pending),
            makeStep(6, kind: .autoDivertRestore, title: LogiInteractiveCopy.autoDivertRestoreTitle, channel: "AUTO", cid: "--", state: .pending),
        ]
        let pressedNativeSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "preview-native",
            status: .running,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            currentStepIndex: 4,
            totalSteps: 6,
            passedCount: 3,
            failedCount: 0,
            skippedCount: 0,
            promptText: LogiInteractiveCopy.pressedDownPrompt(button: "Back"),
            liveFeedback: LogiInteractiveCopy.pressedDownPrompt(button: "Back"),
            remainingSeconds: 18,
            timeoutSeconds: 30,
            lastObservedEvent: InteractiveObservedEvent(
                channel: "Native #3",
                cid: "0x0053",
                mosCode: 1006,
                nativeButton: 3,
                name: "Back",
                phase: "down",
                bridgeResult: "intercepted",
                timestamp: "2026-12-21T12:00:05.000+08:00"
            ),
            updatedAt: "2026-12-21T12:00:05.000+08:00",
            steps: pressedNativeSteps
        )

        let partialSteps = [
            makeStep(1, kind: .autoDivertVerify, title: LogiInteractiveCopy.autoDivertVerifyTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 840),
            makeStep(2, kind: .hidppButton, title: "Smart Shift", channel: "HID++", cid: "0x00C4", mosCode: 1001, state: .passed, down: true, up: true, bridgeResult: "consumed", cleanRelease: true, durationMs: 116),
            makeStep(3, kind: .nativeMouseButton, title: "Middle", channel: "Native #2", cid: "0x0052", mosCode: 1005, nativeButton: 2, state: .skipped, note: "skipped"),
            makeStep(4, kind: .nativeMouseButton, title: "Back", channel: "Native #3", cid: "0x0053", mosCode: 1006, nativeButton: 3, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 92),
            makeStep(5, kind: .nativeMouseButton, title: "Forward", channel: "Native #4", cid: "0x0056", mosCode: 1007, nativeButton: 4, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 88),
            makeStep(6, kind: .autoDivertRestore, title: LogiInteractiveCopy.autoDivertRestoreTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 620),
        ]
        let partialSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "preview-partial",
            status: .partial,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            currentStepIndex: 0,
            totalSteps: 6,
            passedCount: 5,
            failedCount: 0,
            skippedCount: 1,
            promptText: LogiInteractiveCopy.completedPrompt(passed: 5, total: 6, skipped: 1, failed: 0),
            liveFeedback: "",
            remainingSeconds: 0,
            timeoutSeconds: 30,
            lastObservedEvent: nil,
            updatedAt: "2026-12-21T12:00:08.000+08:00",
            steps: partialSteps
        )

        let doneSteps = [
            makeStep(1, kind: .autoDivertVerify, title: LogiInteractiveCopy.autoDivertVerifyTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 840),
            makeStep(2, kind: .hidppButton, title: "Smart Shift", channel: "HID++", cid: "0x00C4", mosCode: 1001, state: .passed, down: true, up: true, bridgeResult: "consumed", cleanRelease: true, durationMs: 128),
            makeStep(3, kind: .nativeMouseButton, title: "Middle", channel: "Native #2", cid: "0x0052", mosCode: 1005, nativeButton: 2, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 96),
            makeStep(4, kind: .nativeMouseButton, title: "Back", channel: "Native #3", cid: "0x0053", mosCode: 1006, nativeButton: 3, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 91),
            makeStep(5, kind: .nativeMouseButton, title: "Forward", channel: "Native #4", cid: "0x0056", mosCode: 1007, nativeButton: 4, state: .passed, down: true, up: true, bridgeResult: "native-cgevent", cleanRelease: true, durationMs: 85),
            makeStep(6, kind: .autoDivertRestore, title: LogiInteractiveCopy.autoDivertRestoreTitle, channel: "AUTO", cid: "--", state: .passed, durationMs: 615),
        ]
        let doneSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "preview-done",
            status: .passed,
            deviceName: "MX Anywhere 3S",
            connectionMode: "ble-direct",
            currentStepIndex: 0,
            totalSteps: 6,
            passedCount: 6,
            failedCount: 0,
            skippedCount: 0,
            promptText: LogiInteractiveCopy.completedPrompt(passed: 6, total: 6, skipped: 0, failed: 0),
            liveFeedback: "",
            remainingSeconds: 0,
            timeoutSeconds: 30,
            lastObservedEvent: nil,
            updatedAt: "2026-12-21T12:00:10.000+08:00",
            steps: doneSteps
        )

        let cases: [(String, InteractiveSessionProgressSnapshot)] = [
            ("logi-interactive-hud-auto", autoSnapshot),
            ("logi-interactive-hud-waiting", waitingSnapshot),
            ("logi-interactive-hud-native", pressedNativeSnapshot),
            ("logi-interactive-hud-partial", partialSnapshot),
            ("logi-interactive-hud-done", doneSnapshot),
        ]

        for (name, snap) in cases {
            let view = LogiSelfTestWizard.makeContentViewForPreview(snapshot: snap)
            let window = layoutInWindow(view, width: 356)
            window.appearance = NSAppearance(named: .vibrantDark)
            view.layoutSubtreeIfNeeded()
            assertNoAmbiguity(in: view)
            assertNoCollapsedText(in: view)
            XCTAssertGreaterThan(view.frame.height, 260)
            XCTAssertLessThan(view.frame.height, 480)
            try writePNG(view, window: window, name: name)
        }
    }

    func testWelcomeWindowMacOS273OverrideLayout() throws {
        let scenarios: [(String, WelcomeCapabilities, Bool, Bool)] = [
            ("welcome-legacy-26-unauth", .simulated(macOS: 26, 0, reduceMotion: true), false, false),
            ("welcome-legacy-26-waiting", .simulated(macOS: 26, 0, reduceMotion: true), false, true),
            ("welcome-27-3-unauth", .simulated(macOS: 27, 3, reduceMotion: true), false, false),
            ("welcome-27-3-waiting", .simulated(macOS: 27, 3, reduceMotion: true), false, true),
            ("welcome-27-3-auth", .simulated(macOS: 27, 3, reduceMotion: true), true, false),
        ]

        for (name, capabilities, authorized, waiting) in scenarios {
            try WelcomeCapabilities.withCurrent(capabilities) {
                let controller = WelcomeViewController(initialAuthorized: authorized)
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: WelcomeWindowController.windowSize),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentViewController = controller
                defer {
                    controller.finish()
                    window.orderOut(nil)
                    window.close()
                }

                if waiting {
                    controller.enterWaitingStateForTests()
                }
                controller.view.layoutSubtreeIfNeeded()
                assertNoAmbiguity(in: controller.view)
                assertNoCollapsedText(in: controller.view)
                XCTAssertEqual(controller.view.frame.size, WelcomeWindowController.windowSize)
                let footer = try XCTUnwrap(findFirstSubview(of: WelcomeFooterStatusView.self, in: controller.view))
                let footerFrame = footer.convert(footer.bounds, to: controller.view)
                let leadingInset = footerFrame.minX
                let trailingInset = controller.view.bounds.width - footerFrame.maxX
                let bottomInset = footerFrame.minY
                XCTAssertEqual(leadingInset, trailingInset, accuracy: 0.5, "\(name): footer horizontal insets should be symmetric")
                XCTAssertEqual(bottomInset, leadingInset - 2, accuracy: 1.0, "\(name): footer bottom inset should visually match horizontal insets")
                try writePNG(controller.view, window: window, name: name)
            }
        }
    }

    private func findFirstSubview<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T {
            return match
        }
        for subview in root.subviews {
            if let match = findFirstSubview(of: type, in: subview) {
                return match
            }
        }
        return nil
    }

    func testScrollingTabLayout() throws {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingViewController.self))
        guard let controller = storyboard.instantiateController(withIdentifier: "scrolling") as? NSViewController else {
            return XCTFail("cannot instantiate the scrolling scene")
        }
        let view = controller.view
        let window = layoutInWindow(view, width: 450)
        defer { window.orderOut(nil) }
        let height = view.fittingSize.height
        XCTAssert((300...560).contains(height), "scrolling tab height \(height) out of sane range")
        assertNoAmbiguity(in: view)
        assertNoCollapsedText(in: view)
        try writePNG(view, window: window, name: "scrolling-tab")
    }
}
