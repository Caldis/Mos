import XCTest
import Cocoa
@testable import Mos_Debug

final class ApplicationButtonsUITests: XCTestCase {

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

    private func makeBinding(code: UInt16, action: String) -> ButtonBinding {
        ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: code, modifiers: 0, deviceFilter: nil),
            systemShortcutName: action,
            isEnabled: true
        )
    }

    private func instantiateApplicationVC() throws -> PreferencesApplicationViewController {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        let vc = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.application) as? PreferencesApplicationViewController
        )
        _ = vc.view
        return vc
    }

    private func instantiateScrollingWithAppVC() throws -> PreferencesScrollingWithApplicationViewController {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingWithApplicationViewController.self))
        return try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: PANEL_IDENTIFIER.scrollingWithApplication) as? PreferencesScrollingWithApplicationViewController
        )
    }

    // MARK: - 1. Embedded PreferencesButtonsViewController Reuse Across Modes

    func testButtonsWithAppReusesRealButtonsVCAndSwitchesModesPreservingDraft() throws {
        let globalCopy = makeBinding(code: 3, action: "copy")
        let appPaste = makeBinding(code: 4, action: "paste")
        let appUndo = makeBinding(code: 5, action: "undo")

        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = [globalCopy]
        }

        let app = Application(
            path: "/Applications/Safari.app",
            bundleIdentifier: "com.apple.Safari",
            buttons: OPTIONS_BUTTONS_DEFAULT(binding: [appPaste, appUndo]),
            buttonMode: .inherit
        )

        let container = PreferencesButtonsWithApplicationViewController()
        container.updateTargetApplication(with: app)
        _ = container.view

        // Reuses the real PreferencesButtonsViewController (no duplicate view controller class)
        let embedded = try XCTUnwrap(container.currentContentViewController)
        XCTAssertTrue(container.children.contains(where: { $0 === embedded }))
        XCTAssertTrue(embedded.currentTargetApplication === app)

        // Inherit mode: shows global bindings read-only, does not expose app's custom draft
        XCTAssertEqual(container.modePopUpButton.selectedItem?.tag, ApplicationPolicyModeOption.inherit.rawValue)
        XCTAssertFalse(embedded.canEditButtonBindings())
        XCTAssertEqual(embedded.numberOfRows(in: embedded.tableView), 1)
        XCTAssertFalse(embedded.addButton.isEnabled)
        XCTAssertFalse(embedded.createButton.isEnabled)
        XCTAssertFalse(embedded.tableView.isEnabled)

        // Attempt to mutate while in .inherit must be ignored
        embedded.removeButtonBinding(id: globalCopy.id)
        XCTAssertEqual(Options.shared.buttons.binding.count, 1, "Inherit mode must never mutate global bindings")
        XCTAssertEqual(app.buttons.binding.count, 2, "Inherit mode must preserve app draft")

        // Switch to Custom mode via mode popup
        container.modePopUpButton.selectItem(withTag: ApplicationPolicyModeOption.custom.rawValue)
        container.policyModeDidChange(container.modePopUpButton)

        XCTAssertEqual(app.buttonMode, .custom)
        XCTAssertTrue(embedded.canEditButtonBindings())
        XCTAssertEqual(embedded.numberOfRows(in: embedded.tableView), 2)
        XCTAssertTrue(embedded.addButton.isEnabled)
        XCTAssertTrue(embedded.tableView.isEnabled)

        // Edit in Custom mode mutates ONLY app.buttons, leaving global untouched
        embedded.removeButtonBinding(id: appUndo.id)
        XCTAssertEqual(app.buttons.binding.count, 1)
        XCTAssertEqual(app.buttons.binding.first?.id, appPaste.id)
        XCTAssertEqual(Options.shared.buttons.binding.count, 1)
        XCTAssertEqual(Options.shared.buttons.binding.first?.id, globalCopy.id)

        // Switch to Disabled mode: table displays 0 rows, createButton hidden, draft preserved (Plan B)
        container.modePopUpButton.selectItem(withTag: ApplicationPolicyModeOption.disabled.rawValue)
        container.policyModeDidChange(container.modePopUpButton)

        XCTAssertEqual(app.buttonMode, .disabled)
        XCTAssertFalse(embedded.canEditButtonBindings())
        XCTAssertEqual(embedded.numberOfRows(in: embedded.tableView), 0)
        XCTAssertTrue(embedded.createButton.isHidden, "Disabled mode must hide Record Button CTA")
        XCTAssertFalse(embedded.tableEmpty.isHidden)
        XCTAssertEqual(app.buttons.binding.count, 1, "Disabled mode must preserve custom draft (Plan B)")

        // Switch back to Custom mode: preserved draft reappears intact
        container.modePopUpButton.selectItem(withTag: ApplicationPolicyModeOption.custom.rawValue)
        container.policyModeDidChange(container.modePopUpButton)

        XCTAssertEqual(embedded.numberOfRows(in: embedded.tableView), 1)
        XCTAssertEqual(app.buttons.binding.first?.id, appPaste.id)
    }

    func testInheritModeWithEmptyGlobalHidesRecordButtonCTA() throws {
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = []
        }
        let app = Application(path: "/Applications/Notes.app", buttonMode: .inherit)
        let container = PreferencesButtonsWithApplicationViewController()
        container.updateTargetApplication(with: app)
        _ = container.view

        let embedded = try XCTUnwrap(container.currentContentViewController)
        XCTAssertEqual(embedded.numberOfRows(in: embedded.tableView), 0)
        XCTAssertFalse(embedded.tableEmpty.isHidden)
        XCTAssertTrue(embedded.createButton.isHidden, "Empty inherit state must not show Record Button CTA")
    }

    // MARK: - 2. Scrolling Popover Three-State Mode & Plan B Draft Preservation

    func testScrollingWithAppSupportsThreeStateModeAndPreservesDraft() throws {
        let app = Application(path: "/Applications/Xcode.app", scrollMode: .custom)
        app.scroll.speed = 6.2
        app.scroll.smooth = true

        let vc = try instantiateScrollingWithAppVC()
        vc.updateTargetApplication(with: app)
        _ = vc.view

        let modePopup = try XCTUnwrap(vc.modePopUpButton)
        let scrollingVC = try XCTUnwrap(vc.currentContentViewController)
        XCTAssertEqual(modePopup.selectedItem?.tag, ApplicationPolicyModeOption.custom.rawValue)
        XCTAssertTrue(scrollingVC.scrollSmoothCheckBox.isEnabled)
        XCTAssertEqual(scrollingVC.scrollSpeedSlider.doubleValue, 6.2, accuracy: 0.01)

        // Switch to Disabled: controls disabled & dimmed, draft preserved
        modePopup.selectItem(withTag: ApplicationPolicyModeOption.disabled.rawValue)
        vc.policyModeDidChange(modePopup)

        XCTAssertEqual(app.scrollMode, .disabled)
        XCTAssertFalse(scrollingVC.scrollSmoothCheckBox.isEnabled)
        XCTAssertFalse(scrollingVC.scrollReverseCheckBox.isEnabled)
        XCTAssertFalse(scrollingVC.scrollSpeedSlider.isEnabled)
        XCTAssertEqual(scrollingVC.scrollSmoothCheckBox.state, .off)
        XCTAssertEqual(app.scroll.speed, 6.2, accuracy: 0.01, "Disabled mode must preserve scroll draft")

        // Attempting edit in Disabled mode must not alter draft or global
        scrollingVC.setScrollSpeed(value: 1.1)
        XCTAssertEqual(app.scroll.speed, 6.2, accuracy: 0.01)

        // Switch to Inherit, then back to Custom: draft remains 6.2
        modePopup.selectItem(withTag: ApplicationPolicyModeOption.inherit.rawValue)
        vc.policyModeDidChange(modePopup)
        XCTAssertEqual(app.scrollMode, .inherit)
        XCTAssertFalse(scrollingVC.scrollSpeedSlider.isEnabled)

        modePopup.selectItem(withTag: ApplicationPolicyModeOption.custom.rawValue)
        vc.policyModeDidChange(modePopup)
        XCTAssertEqual(app.scrollMode, .custom)
        XCTAssertTrue(scrollingVC.scrollSpeedSlider.isEnabled)
        XCTAssertEqual(app.scroll.speed, 6.2, accuracy: 0.01)
        XCTAssertEqual(scrollingVC.scrollSpeedSlider.doubleValue, 6.2, accuracy: 0.01)
    }

    // MARK: - 3. Application Tab Three Columns, Copy-on-Fork & Duplicate Selection

    func testApplicationTabConfiguresThreeColumnsAndCopyOnFork() throws {
        let globalCopy = makeBinding(code: 3, action: "copy")
        Options.shared.withReadingLockForTests {
            Options.shared.buttons.binding = [globalCopy]
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: [],
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let appVC = try instantiateApplicationVC()
        XCTAssertEqual(appVC.tableView.tableColumns.count, 3)
        XCTAssertEqual(
            appVC.tableView.tableColumns.map { $0.identifier.rawValue },
            [
                PreferencesApplicationViewController.CellIdentifiers.applicationCell,
                PreferencesApplicationViewController.CellIdentifiers.scrollingCell,
                PreferencesApplicationViewController.CellIdentifiers.buttonsCell,
            ]
        )

        // Copy-on-Fork copies both scroll and buttons containers (independent references)
        appVC.appendApplicationWith(path: "/Applications/Terminal.app", bundleIdentifier: "com.apple.Terminal")
        XCTAssertEqual(Options.shared.application.applications.count, 1)
        let created = try XCTUnwrap(Options.shared.application.applications.get(by: 0))
        XCTAssertEqual(created.scrollMode, .inherit)
        XCTAssertEqual(created.buttonMode, .inherit)
        XCTAssertFalse(created.scroll === Options.shared.scroll)
        XCTAssertFalse(created.buttons === Options.shared.buttons)
        XCTAssertEqual(created.buttons.binding.count, 1)

        // Mutate app custom draft and re-add same path: must select existing row without overwriting
        created.buttonMode = .custom
        created.buttons.binding = [makeBinding(code: 4, action: "paste")]
        appVC.appendApplicationWith(path: "/Applications/Terminal.app", bundleIdentifier: "com.apple.Terminal")

        XCTAssertEqual(Options.shared.application.applications.count, 1)
        XCTAssertEqual(appVC.tableView.selectedRow, 0)
        XCTAssertEqual(Options.shared.application.applications.get(by: 0)?.buttonMode, .custom)
        XCTAssertEqual(Options.shared.application.applications.get(by: 0)?.buttons.binding.first?.systemShortcutName, "paste")

        // Verify buttons column cell creates valid button wired to settingButtonsButtonClick
        let buttonsCol = try XCTUnwrap(appVC.tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("buttonsCell")))
        let cell = try XCTUnwrap(appVC.tableView(appVC.tableView, viewFor: buttonsCol, row: 0) as? NSTableCellView)
        let btn = try XCTUnwrap(cell.subviews.first as? NSButton)
        XCTAssertEqual(btn.action, #selector(PreferencesApplicationViewController.settingButtonsButtonClick(_:)))
        XCTAssertEqual(btn.tag, 0)
        XCTAssertEqual(btn.alphaValue, 1.0, accuracy: 0.01)

        // Disabled buttonMode dims row button alpha
        created.buttonMode = .disabled
        let disabledCell = try XCTUnwrap(appVC.tableView(appVC.tableView, viewFor: buttonsCol, row: 0) as? NSTableCellView)
        let disabledBtn = try XCTUnwrap(disabledCell.subviews.first as? NSButton)
        XCTAssertEqual(disabledBtn.alphaValue, 0.45, accuracy: 0.01)
    }

    // MARK: - 4. PrimaryButton Disabled Guard

    func testPrimaryButtonIgnoresMouseDownWhenDisabled() {
        let button = PrimaryButton(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        var clicks = 0
        button.onMouseDown = { _ in clicks += 1 }
        button.isEnabled = false
        XCTAssertEqual(button.alphaValue, 0.45, accuracy: 0.01)

        if let fakeEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 10, y: 10),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ) {
            button.mouseDown(with: fakeEvent)
            XCTAssertEqual(clicks, 0, "Disabled PrimaryButton must not fire onMouseDown")
            button.isEnabled = true
            button.mouseDown(with: fakeEvent)
            XCTAssertEqual(clicks, 1, "Re-enabled PrimaryButton must fire onMouseDown")
        }
    }

    func testPrimaryButtonDecodedFromCustomViewArchiveDefaultsToEnabled() throws {
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: NSView(frame: NSRect(x: 0, y: 0, width: 370, height: 60)),
            requiringSecureCoding: false
        )
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = false
        unarchiver.setClass(PrimaryButton.self, forClassName: "NSView")
        let button = try XCTUnwrap(unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? PrimaryButton)
        unarchiver.finishDecoding()

        XCTAssertTrue(button.isEnabled, "Storyboard <customView> PrimaryButton must default to enabled")
        XCTAssertEqual(button.alphaValue, 1.0, accuracy: 0.01)

        var clicks = 0
        button.onMouseDown = { _ in clicks += 1 }
        let fakeEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 10, y: 10),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
        button.mouseDown(with: fakeEvent)
        XCTAssertEqual(clicks, 1, "Decoded PrimaryButton must fire onMouseDown without explicit isEnabled assignment")

        button.isEnabled = false
        XCTAssertEqual(button.alphaValue, 0.45, accuracy: 0.01)
        button.mouseDown(with: fakeEvent)
        XCTAssertEqual(clicks, 1, "Disabled decoded PrimaryButton must ignore clicks")
    }

    func testStoryboardApplicationCreateButtonIsEnabledAndFiresCallback() throws {
        Options.shared.withReadingLockForTests {
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: [],
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }
        let appVC = try instantiateApplicationVC()
        _ = appVC.view
        appVC.viewWillAppear()

        let createButton = try XCTUnwrap(appVC.createButton)
        XCTAssertFalse(createButton.isHidden, "Empty Application tab should display createButton")
        XCTAssertTrue(createButton.isEnabled, "Application tab createButton must be enabled on load")
        XCTAssertNotNil(createButton.onMouseDown, "viewWillAppear must wire createButton.onMouseDown")

        var clicked = false
        createButton.onMouseDown = { _ in clicked = true }
        let fakeEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
        createButton.mouseDown(with: fakeEvent)
        XCTAssertTrue(clicked, "Clicking Application tab createButton must invoke onMouseDown")
    }

    // MARK: - 5. Codex P4 Review Regression Tests

    func testExternalOptionsReplacementRebindsPopoversToFreshApplicationInstance() throws {
        let initial = Application(
            path: "/Applications/RebindTest.app",
            scrollMode: .inherit,
            buttonMode: .inherit
        )
        Options.shared.withReadingLockForTests {
            Options.shared.application.applications = EnhanceArray<Application>(
                withArray: [initial],
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let buttonsContainer = PreferencesButtonsWithApplicationViewController()
        buttonsContainer.updateTargetApplication(with: initial)
        _ = buttonsContainer.view

        let scrollingContainer = try instantiateScrollingWithAppVC()
        scrollingContainer.updateTargetApplication(with: initial)
        _ = scrollingContainer.view

        // Simulate CLI replacing the Application object for the same path
        let replaced = Application(
            path: "/Applications/RebindTest.app",
            scrollMode: .disabled,
            buttons: OPTIONS_BUTTONS_DEFAULT(binding: [makeBinding(code: 4, action: "paste")]),
            buttonMode: .custom
        )
        Options.shared.withReadingLockForTests {
            Options.shared.application.applications.upsert(replaced)
        }
        NotificationCenter.default.post(name: .mosOptionsChangedExternally, object: nil)

        XCTAssertTrue(buttonsContainer.currentContentViewController?.currentTargetApplication === replaced)
        XCTAssertEqual(buttonsContainer.modePopUpButton.selectedItem?.tag, ApplicationPolicyModeOption.custom.rawValue)
        XCTAssertEqual(buttonsContainer.currentContentViewController?.numberOfRows(in: buttonsContainer.currentContentViewController!.tableView), 1)

        XCTAssertTrue(scrollingContainer.currentContentViewController?.currentTargetApplication === replaced)
        XCTAssertEqual(scrollingContainer.modePopUpButton?.selectedItem?.tag, ApplicationPolicyModeOption.disabled.rawValue)
    }

    func testSwitchingModeDuringPostRecordFeedbackDelayFlushesNewBindingIntoDraft() throws {
        let app = Application(
            path: "/Applications/FlushRecordTest.app",
            buttons: OPTIONS_BUTTONS_DEFAULT(binding: []),
            buttonMode: .custom
        )
        let container = PreferencesButtonsWithApplicationViewController()
        container.updateTargetApplication(with: app)
        _ = container.view

        let embedded = try XCTUnwrap(container.currentContentViewController)
        let recorded = InputEvent(
            type: .mouse,
            code: 4,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil
        )
        embedded.onEventRecorded(KeyRecorder(), didRecordEvent: recorded, isDuplicate: false)

        // Immediately switch mode to Disabled before the 0.7s animation timer fires
        container.modePopUpButton.selectItem(withTag: ApplicationPolicyModeOption.disabled.rawValue)
        container.policyModeDidChange(container.modePopUpButton)

        XCTAssertEqual(app.buttonMode, .disabled)
        XCTAssertEqual(app.buttons.binding.count, 1, "Recorded binding must be flushed into draft before switching mode")
        XCTAssertEqual(app.buttons.binding.first?.triggerEvent.code, 4)
    }

    func testButtonsPopoverNameFieldCommitsOnEndEditingAndViewWillDisappear() throws {
        let app = Application(path: "/Applications/RenameTest.app", buttonMode: .inherit)
        let container = PreferencesButtonsWithApplicationViewController()
        container.updateTargetApplication(with: app)
        _ = container.view

        XCTAssertEqual(container.currentTargetApplicationName.cell?.sendsActionOnEndEditing, true)
        container.currentTargetApplicationName.stringValue = "My Custom Name"
        container.viewWillDisappear()
        XCTAssertEqual(app.displayName, "My Custom Name")
    }
}
