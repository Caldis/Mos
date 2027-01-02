import XCTest
import Cocoa
@testable import Mos_Debug

/// Fast, zero-PNG universal interaction reachability audit across real Mos UI scenes.
///
/// Designed to catch an entire class of silent UI regressions in ~1 second without writing
/// bitmaps or requiring per-button one-off unit tests:
///   1. Geometry & visibility: no ambiguous Auto Layout, no collapsed labels, visible controls have
///      positive frames inside their visible ancestor bounds.
///   2. Visible-enabled consistency: every visible non-dimmed NSControl must have `isEnabled == true`
///      unless explicitly listed in `expectedDisabled` for the audited state (catches Storyboard
///      <customView> NSControl decoding `isEnabled == false` while rendering at `alphaValue == 1.0`).
///   3. Real wiring verification: every visible enabled interactive control must have a valid
///      action + responding target/responder chain, a click gesture recognizer, or a wired custom
///      handler (e.g. PrimaryButton.onMouseDown).
///   4. Real AppKit hit-testing: converting each visible enabled control's midpoint into window/root
///      coordinates and running `rootView.hitTest(_:)` must hit the control or one of its descendants
///      (catches z-order occlusion, transparent blockers, and overlay views swallowing clicks).
///   5. Real state transitions: walks PreferencesWindowController tabs and empty <-> populated flows.
final class UIInteractionAuditTests: XCTestCase {

    struct AuditSummary {
        let scene: String
        var totalControls: Int = 0
        var enabledInteractiveChecked: Int = 0
        var expectedDisabledMatched: Int = 0
        var hitTestsPassed: Int = 0
    }

    private var savedGlobalBindings: [ButtonBinding] = []
    private var savedApplications: [Application] = []
    private var savedAllowlist: Bool = false

    override func setUp() {
        super.setUp()
        savedGlobalBindings = Options.shared.buttons.binding
        savedApplications = Options.shared.application.applications.allElements
        savedAllowlist = Options.shared.application.allowlist
    }

    override func tearDown() {
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = savedGlobalBindings
            Options.shared.application.allowlist = savedAllowlist
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: savedApplications,
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }
        ButtonUtils.shared.invalidateCache()
        super.tearDown()
    }

    // MARK: - Universal Recursive Auditor

    private func isVisuallyDisplayed(_ view: NSView) -> Bool {
        var cursor: NSView? = view
        while let current = cursor {
            if current.isHidden || current.alphaValue <= 0.01 {
                return false
            }
            if current.bounds.width <= 0.5 || current.bounds.height <= 0.5 {
                return false
            }
            cursor = current.superview
        }
        return true
    }

    private func isInteractiveControl(_ control: NSControl) -> Bool {
        if let textField = control as? NSTextField {
            return textField.isEditable
        }
        if let imageView = control as? NSImageView {
            return imageView.isEditable
        }
        if control is NSTableView || control is NSScroller {
            return false
        }
        return true
    }

    private func describe(_ view: NSView, path: String) -> String {
        var details: [String] = [String(describing: type(of: view))]
        if let id = view.identifier?.rawValue, !id.isEmpty {
            details.append("id=\(id)")
        }
        if let button = view as? NSButton, !button.title.isEmpty {
            details.append("title='\(button.title)'")
        }
        return "\(details.joined(separator: " ")) @ \(path)"
    }

    private func hasValidWiring(_ control: NSControl, in window: NSWindow) -> Bool {
        if let primary = control as? PrimaryButton {
            return primary.onMouseDown != nil
        }
        if let scrubbable = control as? ScrubbableNumberField {
            return scrubbable.onValueChange != nil
        }
        if control is NSTextField {
            // Editable NSTextField may either have an action or a delegate handling textDidEndEditing.
            let field = control as! NSTextField
            if field.delegate != nil { return true }
        }
        if let popUp = control as? NSPopUpButton,
           let items = popUp.menu?.items,
           items.contains(where: { $0.action != nil || $0.hasSubmenu }) {
            return true
        }
        if control.gestureRecognizers.contains(where: { $0 is NSClickGestureRecognizer }) {
            return true
        }
        if let action = control.action {
            if let target = control.target {
                return target.responds(to: action)
            }
            // Nil-targeted action walks the responder chain (view -> superviews -> VC -> window -> windowController -> NSApp).
            var responder: NSResponder? = control
            while let current = responder {
                if current.responds(to: action) {
                    return true
                }
                responder = current.nextResponder
            }
            if let vc = window.contentViewController, vc.responds(to: action) {
                return true
            }
            if NSApp.responds(to: action) {
                return true
            }
            return false
        }
        return false
    }

    private func isDescendantOrSelf(_ candidate: NSView?, of target: NSView) -> Bool {
        var cursor = candidate
        while let current = cursor {
            if current === target { return true }
            cursor = current.superview
        }
        return false
    }

    @discardableResult
    private func auditInteractiveTree(
        in rootView: NSView,
        window: NSWindow,
        scene: String,
        expectedDisabled: Set<ObjectIdentifier> = [],
        skipWiringCheck: Set<ObjectIdentifier> = [],
        skipHitTest: Set<ObjectIdentifier> = [],
        checkLayoutAmbiguity: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> AuditSummary {
        var summary = AuditSummary(scene: scene)
        rootView.layoutSubtreeIfNeeded()

        func walk(_ view: NSView, path: String) {
            if checkLayoutAmbiguity {
                XCTAssertFalse(
                    view.hasAmbiguousLayout,
                    "[\(scene)] ambiguous layout at \(describe(view, path: path))",
                    file: file,
                    line: line
                )
            }

            if let field = view as? NSTextField, isVisuallyDisplayed(field), !field.stringValue.isEmpty {
                XCTAssertGreaterThan(
                    field.frame.width, 8,
                    "[\(scene)] collapsed text width at \(describe(field, path: path)): '\(field.stringValue)'",
                    file: file,
                    line: line
                )
                XCTAssertGreaterThan(
                    field.frame.height, 8,
                    "[\(scene)] collapsed text height at \(describe(field, path: path)): '\(field.stringValue)'",
                    file: file,
                    line: line
                )
            }

            if let control = view as? NSControl, isInteractiveControl(control), isVisuallyDisplayed(control) {
                summary.totalControls += 1
                let oid = ObjectIdentifier(control)
                let desc = describe(control, path: path)

                if expectedDisabled.contains(oid) {
                    XCTAssertFalse(
                        control.isEnabled,
                        "[\(scene)] control listed in expectedDisabled was actually enabled: \(desc)",
                        file: file,
                        line: line
                    )
                    summary.expectedDisabledMatched += 1
                } else {
                    XCTAssertTrue(
                        control.isEnabled,
                        "[\(scene)] visible control is unexpectedly disabled (alpha=\(control.alphaValue)): \(desc)",
                        file: file,
                        line: line
                    )
                    summary.enabledInteractiveChecked += 1

                    // Must have positive clickable area and stay within rootView's visible bounds.
                    let rectInRoot = rootView.convert(control.bounds, from: control)
                    XCTAssertGreaterThanOrEqual(rectInRoot.width, 10, "[\(scene)] control too narrow: \(desc)", file: file, line: line)
                    XCTAssertGreaterThanOrEqual(rectInRoot.height, 10, "[\(scene)] control too short: \(desc)", file: file, line: line)
                    let visibleIntersection = rectInRoot.intersection(rootView.bounds)
                    XCTAssertFalse(
                        visibleIntersection.isEmpty,
                        "[\(scene)] control lies outside rootView bounds (\(rectInRoot) vs \(rootView.bounds)): \(desc)",
                        file: file,
                        line: line
                    )

                    // Real AppKit hitTest at control's visible center must land on control or a descendant.
                    // Note: NSView.hitTest(_:) expects coordinates in the receiver's superview coordinate system.
                    if !skipHitTest.contains(oid) {
                        let probeInRoot = NSPoint(x: visibleIntersection.midX, y: visibleIntersection.midY)
                        let hitRoot = window.contentView ?? rootView
                        let probeInHitSuperview: NSPoint
                        if let superview = hitRoot.superview {
                            probeInHitSuperview = superview.convert(probeInRoot, from: rootView)
                        } else {
                            probeInHitSuperview = hitRoot.convert(probeInRoot, from: rootView)
                        }
                        let hitView = hitRoot.hitTest(probeInHitSuperview)
                        XCTAssertTrue(
                            isDescendantOrSelf(hitView, of: control),
                            "[\(scene)] hitTest at \(probeInRoot) for \(desc) was intercepted by \(hitView.map { String(describing: type(of: $0)) } ?? "nil")",
                            file: file,
                            line: line
                        )
                        summary.hitTestsPassed += 1
                    }

                    // Real wiring check: action+target/responder chain, click gesture, or PrimaryButton handler.
                    if !skipWiringCheck.contains(oid) {
                        XCTAssertTrue(
                            hasValidWiring(control, in: window),
                            "[\(scene)] visible enabled control has no valid action/target or handler: \(desc)",
                            file: file,
                            line: line
                        )
                    }
                }
            }

            for (index, subview) in view.subviews.enumerated() {
                walk(subview, path: "\(path)/\(index):\(type(of: subview))")
            }
        }

        walk(rootView, path: "root")
        print(
            "[UIAudit] scene=\(summary.scene) controls=\(summary.totalControls) " +
            "enabled=\(summary.enabledInteractiveChecked) expectedDisabled=\(summary.expectedDisabledMatched) " +
            "hits=\(summary.hitTestsPassed) OK"
        )
        return summary
    }

    private func makeOffscreenWindow(for controller: NSViewController, width: CGFloat? = nil) -> NSWindow {
        let view = controller.view
        view.layoutSubtreeIfNeeded()
        let fitted = view.fittingSize
        let size = NSSize(
            width: width ?? max(fitted.width, view.frame.width, 320),
            height: max(fitted.height, view.frame.height, 200)
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func syntheticClickEvent(at locationInWindow: NSPoint, windowNumber: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
    }

    private func setApplications(_ apps: [Application]) {
        Options.shared.withReadingLockForTests {
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: apps,
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }
    }

    private func setGlobalBindings(_ bindings: [ButtonBinding]) {
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = bindings
        }
    }

    // MARK: - 1. Real PreferencesWindowController Tab Walk (All 6 Tabs)

    func testAllPreferencesTabsInteractiveReachability() throws {
        setApplications([])
        setGlobalBindings([])

        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesWindowController.self))
        let windowController = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: WINDOW_IDENTIFIER.preferencesWindowController) as? PreferencesWindowController
        )
        let window = try XCTUnwrap(windowController.window)
        let tabVC = try XCTUnwrap(windowController.contentViewController as? PreferencesTabViewController)
        defer { window.close() }

        XCTAssertEqual(tabVC.tabViewItems.count, 6, "Expected all 6 Preferences tabs to be audited")
        tabVC.viewDidAppear()

        for index in 0..<tabVC.tabViewItems.count {
            tabVC.selectedTabViewItemIndex = index
            let item = tabVC.tabViewItems[index]
            let paneVC = try XCTUnwrap(item.viewController)
            let paneName = paneVC.title ?? String(describing: type(of: paneVC))
            paneVC.viewWillAppear()
            paneVC.view.layoutSubtreeIfNeeded()
            tabVC.updateWindowSize(for: paneVC, animated: false)
            window.layoutIfNeeded()
            paneVC.view.layoutSubtreeIfNeeded()

            var expectedDisabled = Set<ObjectIdentifier>()
            // On Scrolling tab with default values, resetToDefaultsButton collapses to height 0 / alpha 0
            // and is already skipped by isVisuallyDisplayed; if user defaults happen to differ, it's enabled.
            if let appVC = paneVC as? PreferencesApplicationViewController, !appVC.tableFoot.isHidden {
                expectedDisabled.insert(ObjectIdentifier(appVC.delButton))
            }
            if let btnVC = paneVC as? PreferencesButtonsViewController, !btnVC.tableFoot.isHidden {
                expectedDisabled.insert(ObjectIdentifier(btnVC.delButton))
            }

            let summary = auditInteractiveTree(
                in: paneVC.view,
                window: window,
                scene: "Preferences.\(paneName)(empty)",
                expectedDisabled: expectedDisabled,
                // PreferencesTabViewController intentionally leaves tabView trailing/bottom unconstrained
                // so scroll-backed panes size dynamically; standalone tests assert full layout ambiguity.
                checkLayoutAmbiguity: !(paneVC is PreferencesApplicationViewController || paneVC is PreferencesButtonsViewController)
            )
            XCTAssertGreaterThan(
                summary.enabledInteractiveChecked, 0,
                "Preferences tab '\(paneName)' should expose at least one reachable enabled interactive control"
            )
            XCTAssertTrue((320...600).contains(window.contentLayoutRect.width), "Unexpected window width for '\(paneName)'")
            XCTAssertTrue((120...600).contains(window.contentLayoutRect.height), "Unexpected window height for '\(paneName)'")
        }
    }

    // MARK: - 2. Application Tab State-Machine Flow (Empty -> Add -> Select -> Delete -> Empty)

    func testApplicationTabEmptyAndPopulatedInteractiveLifecycle() throws {
        setApplications([])
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        let appVC = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController
        )
        let window = makeOffscreenWindow(for: appVC, width: 450)
        defer { window.close() }

        // State A: Empty -> createButton must be visible, enabled, wired, hit-testable, and click-responsive.
        appVC.viewWillAppear()
        let emptySummary = auditInteractiveTree(in: appVC.view, window: window, scene: "Application(empty)")
        XCTAssertEqual(emptySummary.enabledInteractiveChecked, 1, "Empty Application tab should expose createButton")

        var createClicks = 0
        appVC.createButton.onMouseDown = { _ in createClicks += 1 }
        let centerInWindow = appVC.createButton.convert(
            NSPoint(x: appVC.createButton.bounds.midX, y: appVC.createButton.bounds.midY),
            to: nil
        )
        let hitTarget = appVC.view.hitTest(appVC.view.superview?.convert(centerInWindow, from: nil) ?? centerInWindow)
        XCTAssertNotNil(hitTarget)
        let clickEvent = try syntheticClickEvent(at: centerInWindow, windowNumber: window.windowNumber)
        hitTarget?.mouseDown(with: clickEvent)
        XCTAssertEqual(createClicks, 1, "Real hitTest -> mouseDown on Application empty-state createButton must fire")

        // State B: Populated (no row selected) -> tableFoot visible, addButton & allowlist enabled, delButton disabled.
        appVC.appendApplicationWith(path: "/Applications/Safari.app", bundleIdentifier: "com.apple.Safari")
        appVC.tableView.reloadData()
        appVC.view.layoutSubtreeIfNeeded()
        _ = auditInteractiveTree(
            in: appVC.view,
            window: window,
            scene: "Application(populated-unselected)",
            expectedDisabled: [ObjectIdentifier(appVC.delButton)]
        )

        // State C: Row selected -> delButton transitions to enabled and passes reachability audit.
        appVC.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        appVC.updateDelButtonState()
        appVC.view.layoutSubtreeIfNeeded()
        _ = auditInteractiveTree(
            in: appVC.view,
            window: window,
            scene: "Application(populated-selected)"
        )

        // State D: Delete row -> returns to Empty, createButton becomes visible & clickable again.
        appVC.removeItemClick(appVC.delButton)
        appVC.view.layoutSubtreeIfNeeded()
        _ = auditInteractiveTree(in: appVC.view, window: window, scene: "Application(back-to-empty)")
    }

    // MARK: - 3. Buttons Tab (Global Empty/Populated + Per-App Inherit/Custom/Disabled)

    func testButtonsTabAndPerAppPopoversInteractiveReachability() throws {
        setGlobalBindings([])
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesButtonsViewController.self))
        let btnVC = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.buttons) as? PreferencesButtonsViewController
        )
        let window = makeOffscreenWindow(for: btnVC, width: 450)
        defer { window.close() }

        // Global empty state: createButton clickable via real hitTest -> mouseDown.
        btnVC.viewWillAppear()
        _ = auditInteractiveTree(in: btnVC.view, window: window, scene: "Buttons(global-empty)")

        var createClicks = 0
        btnVC.createButton.onMouseDown = { _ in createClicks += 1 }
        let centerInWindow = btnVC.createButton.convert(
            NSPoint(x: btnVC.createButton.bounds.midX, y: btnVC.createButton.bounds.midY),
            to: nil
        )
        let clickEvent = try syntheticClickEvent(at: centerInWindow, windowNumber: window.windowNumber)
        let btnHitTarget = btnVC.view.hitTest(btnVC.view.superview?.convert(centerInWindow, from: nil) ?? centerInWindow)
        btnHitTarget?.mouseDown(with: clickEvent)
        XCTAssertEqual(createClicks, 1, "Real hitTest -> mouseDown on Buttons empty-state createButton must fire")

        // Global populated state: delButton disabled until row selected.
        setGlobalBindings([
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
                systemShortcutName: "missionControl",
                isEnabled: true
            )
        ])
        btnVC.viewWillAppear()
        // Flush animator() alpha transitions from toggleNoDataHint() so tableFoot and row cells are visible.
        btnVC.tableFoot.alphaValue = 1
        btnVC.tableHead.alphaValue = 1
        btnVC.tableView.reloadData()
        btnVC.view.layoutSubtreeIfNeeded()
        let populatedBtnSummary = auditInteractiveTree(
            in: btnVC.view,
            window: window,
            scene: "Buttons(global-populated)",
            expectedDisabled: [ObjectIdentifier(btnVC.delButton)]
        )
        XCTAssertGreaterThanOrEqual(
            populatedBtnSummary.totalControls, 3,
            "Populated Buttons tab should audit tableFoot (+, -) and row controls"
        )

        // Per-app Custom empty state popover.
        let customApp = Application(path: "/Applications/TestCustom.app", scrollMode: .custom, buttonMode: .custom)
        customApp.buttons.binding = []
        let perAppButtonsVC = PreferencesButtonsWithApplicationViewController()
        perAppButtonsVC.updateTargetApplication(with: customApp)
        let popoverWin = makeOffscreenWindow(for: perAppButtonsVC, width: 450)
        defer { popoverWin.close() }
        perAppButtonsVC.viewWillAppear()
        perAppButtonsVC.currentContentViewController?.viewWillAppear()
        _ = auditInteractiveTree(in: perAppButtonsVC.view, window: popoverWin, scene: "PerAppButtons(custom-empty)")
    }

    // MARK: - 4. Scrolling Detail Popovers, CLI Sheets & Welcome (26.0 + 27.3+)

    func testPopoversSheetsAndWelcomeInteractiveReachability() throws {
        // CLI integration sheet
        let cliVC = CLIIntegrationViewController()
        let cliWin = makeOffscreenWindow(for: cliVC, width: 520)
        defer { cliWin.close() }
        cliVC.viewWillAppear()
        var cliDisabled = Set<ObjectIdentifier>()
        if !cliVC.manageSkillsButtonEnabledForTests {
            // Find manage skills button if no agents detected in test env.
            func findDisabledButtons(_ view: NSView) {
                if let btn = view as? NSButton, !btn.isHidden, !btn.isEnabled {
                    cliDisabled.insert(ObjectIdentifier(btn))
                }
                view.subviews.forEach(findDisabledButtons)
            }
            findDisabledButtons(cliVC.view)
        }
        _ = auditInteractiveTree(
            in: cliVC.view,
            window: cliWin,
            scene: "CLIIntegrationSheet",
            expectedDisabled: cliDisabled
        )

        // Per-app scrolling popover (custom editable mode)
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingWithApplicationViewController.self))
        let scrollAppVC = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.scrollingWithApplication)
                as? PreferencesScrollingWithApplicationViewController
        )
        let customApp = Application(path: "/Applications/TestScroll.app", scrollMode: .custom, buttonMode: .inherit)
        scrollAppVC.updateTargetApplication(with: customApp)
        let scrollWin = makeOffscreenWindow(for: scrollAppVC, width: 450)
        defer { scrollWin.close() }
        scrollAppVC.viewWillAppear()
        _ = auditInteractiveTree(in: scrollAppVC.view, window: scrollWin, scene: "PerAppScrolling(custom)")

        // Donate sheet from Main.storyboard
        let donateVC = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: "donate") as? PreferencesDonateViewController
        )
        let donateWin = makeOffscreenWindow(for: donateVC, width: 320)
        defer { donateWin.close() }
        donateVC.viewWillAppear()
        _ = auditInteractiveTree(in: donateVC.view, window: donateWin, scene: "PreferencesDonate")

        // Welcome window across macOS 26.0 and macOS 27.3+ (unauthorized & authorized)
        for (tag, caps) in [
            ("Welcome(26.0)", WelcomeCapabilities.simulated(macOS: 26, 0, reduceMotion: true)),
            ("Welcome(27.3)", WelcomeCapabilities.simulated(macOS: 27, 3, reduceMotion: true)),
        ] {
            WelcomeCapabilities.withCurrent(caps) {
                let welcomeVC = WelcomeViewController(initialAuthorized: false)
                let win = NSWindow(
                    contentRect: NSRect(origin: .zero, size: WelcomeWindowController.windowSize),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                win.isReleasedWhenClosed = false
                win.contentViewController = welcomeVC
                defer {
                    welcomeVC.finish()
                    win.close()
                }
                welcomeVC.view.layoutSubtreeIfNeeded()
                let s1 = auditInteractiveTree(in: welcomeVC.view, window: win, scene: "\(tag)-unauth")
                XCTAssertEqual(s1.enabledInteractiveChecked, 1)

                welcomeVC.enterWaitingStateForTests()
                welcomeVC.view.layoutSubtreeIfNeeded()
                let sWait = auditInteractiveTree(in: welcomeVC.view, window: win, scene: "\(tag)-waiting")
                XCTAssertEqual(sWait.enabledInteractiveChecked, 2, "Waiting state must expose both Grant Access and Reset permission record")

                welcomeVC.updateAuthorization(true)
                welcomeVC.view.layoutSubtreeIfNeeded()
                let s2 = auditInteractiveTree(in: welcomeVC.view, window: win, scene: "\(tag)-auth")
                XCTAssertEqual(s2.enabledInteractiveChecked, 1)
            }
        }
    }

    func testMenuItemAttachImageAdaptsSpacingByMacOSVersionAndRequestsVisibleIconOnMacOS27() throws {
        // Legacy macOS (< 26): keep a single leading space and deduplicate any space baked into Localizable.xcstrings.
        XCTAssertEqual(Utils.menuDisplayTitle("Preferences", hasIcon: true, usesModernMenuSpacing: false), " Preferences")
        XCTAssertEqual(Utils.menuDisplayTitle(" 偏好设置", hasIcon: true, usesModernMenuSpacing: false), " 偏好设置")
        XCTAssertEqual(Utils.menuDisplayTitle("Debug: Monitor", hasIcon: false, usesModernMenuSpacing: false), "Debug: Monitor")

        // macOS 26+ (Tahoe Liquid Glass menus): omit leading space, including legacy spaces baked into Localizable.xcstrings.
        XCTAssertEqual(Utils.menuDisplayTitle("Preferences", hasIcon: true, usesModernMenuSpacing: true), "Preferences")
        XCTAssertEqual(Utils.menuDisplayTitle(" 偏好设置", hasIcon: true, usesModernMenuSpacing: true), "偏好设置")
        XCTAssertEqual(Utils.menuDisplayTitle("Debug: Monitor", hasIcon: false, usesModernMenuSpacing: true), "Debug: Monitor")

        let menu = NSMenu()
        let icon = NSImage(size: NSSize(width: 24, height: 24))
        let withIcon = Utils.addMenuItem(to: menu, title: " Preferences", icon: icon, action: nil)
        let withoutIcon = Utils.addMenuItem(to: menu, title: "Debug: Monitor", action: nil)

        if #available(macOS 26.0, *) {
            XCTAssertEqual(withIcon.title, "Preferences")
        } else {
            XCTAssertEqual(withIcon.title, " Preferences")
        }
        XCTAssertEqual(withoutIcon.title, "Debug: Monitor")
        XCTAssertEqual(withIcon.image?.size, NSSize(width: 13, height: 13))
        XCTAssertNil(withoutIcon.image)

        if withIcon.responds(to: NSSelectorFromString("preferredImageVisibility")) {
            let visibility = withIcon.value(forKey: "preferredImageVisibility") as? Int
            XCTAssertEqual(visibility, 1, "macOS 27+ menu items with icons must opt into NSMenuItemImageVisibilityVisible (1)")
        }
    }
}
