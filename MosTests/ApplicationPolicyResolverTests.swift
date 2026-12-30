import XCTest
@testable import Mos_Debug

final class ApplicationPolicyResolverTests: XCTestCase {

    private var savedGlobalBindings: [ButtonBinding] = []
    private var savedApplications: [Application] = []

    override func setUp() {
        super.setUp()
        savedGlobalBindings = Options.shared.buttons.binding
        savedApplications = Options.shared.application.applications.allElements
        ShortcutExecutor.shared.testingKeyboardEventObserver = { _ in }
        ShortcutExecutor.shared.setTestingMouseEventObserver()
        FrontmostApplicationTracker.shared.resetForTests()
        Options.shared.buttons.binding = []
        clearApplications()
        ButtonUtils.shared.invalidateCache()
    }

    override func tearDown() {
        ShortcutExecutor.shared.clearTestingMouseEventObserver()
        ShortcutExecutor.shared.testingKeyboardEventObserver = nil
        FrontmostApplicationTracker.shared.resetForTests()
        Options.shared.buttons.binding = savedGlobalBindings
        clearApplications()
        for app in savedApplications {
            Options.shared.application.applications.append(app)
        }
        ButtonUtils.shared.invalidateCache()
        super.tearDown()
    }

    private func clearApplications() {
        while Options.shared.application.applications.count > 0 {
            Options.shared.application.applications.remove(at: 0)
        }
    }

    private func makeMouseBinding(
        code: UInt16,
        modifiers: UInt = 0,
        action: String,
        deviceFilter: DeviceFilter? = nil,
        isEnabled: Bool = true
    ) -> ButtonBinding {
        return ButtonBinding(
            triggerEvent: RecordedEvent(
                type: .mouse,
                code: code,
                modifiers: modifiers,
                displayComponents: ["🖱\(code + 1)"],
                deviceFilter: deviceFilter
            ),
            systemShortcutName: action,
            isEnabled: isEnabled
        )
    }

    private func makeMouseEvent(
        code: UInt16,
        modifiers: CGEventFlags = [],
        phase: InputPhase = .down,
        source: InputSource = .hidPP,
        device: InputDevice? = nil
    ) -> InputEvent {
        return InputEvent(
            type: .mouse,
            code: code,
            modifiers: modifiers,
            phase: phase,
            source: source,
            device: device
        )
    }

    // MARK: - ApplicationMatcher precedence

    func testApplicationMatcher_precedenceBundlePathOverExecutableOverUniqueBundleID() {
        let apps = EnhanceArray<Application>(keyExtractor: { $0.path }, uniqueKey: true)
        let byBundle = Application(path: "/Applications/Xcode.app", bundleIdentifier: "com.apple.dt.Xcode")
        let byExec = Application(path: "/Applications/Xcode.app/Contents/MacOS/Xcode", bundleIdentifier: "com.other.exec")
        let byUniqueID = Application(path: "/Applications/MovedApp.app", bundleIdentifier: "com.example.unique")
        apps.append(byBundle)
        apps.append(byExec)
        apps.append(byUniqueID)

        // Exact bundlePath wins over executablePath
        let hitBundle = ApplicationMatcher.match(
            bundlePath: "/Applications/Xcode.app",
            executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode",
            bundleIdentifier: "com.example.unique",
            in: apps
        )
        XCTAssertTrue(hitBundle === byBundle)

        // Exact executablePath wins when bundlePath does not match
        let hitExec = ApplicationMatcher.match(
            bundlePath: "/Applications/Other.app",
            executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode",
            bundleIdentifier: "com.example.unique",
            in: apps
        )
        XCTAssertTrue(hitExec === byExec)

        // Unique bundleIdentifier matches when paths moved
        let hitUniqueID = ApplicationMatcher.match(
            bundlePath: "/Users/test/Desktop/MovedApp.app",
            executablePath: "/Users/test/Desktop/MovedApp.app/Contents/MacOS/MovedApp",
            bundleIdentifier: "com.example.unique",
            in: apps
        )
        XCTAssertTrue(hitUniqueID === byUniqueID)
    }

    func testApplicationMatcher_ambiguousBundleIdentifierReturnsNil() {
        let apps = EnhanceArray<Application>(keyExtractor: { $0.path }, uniqueKey: true)
        apps.append(Application(path: "/Applications/Foo.app", bundleIdentifier: "com.example.foo"))
        apps.append(Application(path: "/Users/dev/Foo.app", bundleIdentifier: "com.example.foo"))

        // Ambiguous bundleID must NOT arbitrarily pick one when neither path matches
        let hit = ApplicationMatcher.match(
            bundlePath: "/Volumes/External/Foo.app",
            executablePath: nil,
            bundleIdentifier: "com.example.foo",
            in: apps
        )
        XCTAssertNil(hit)

        // Exact path still matches unambiguously
        let exactHit = ApplicationMatcher.match(
            bundlePath: "/Users/dev/Foo.app",
            executablePath: nil,
            bundleIdentifier: "com.example.foo",
            in: apps
        )
        XCTAssertEqual(exactHit?.path, "/Users/dev/Foo.app")
    }

    // MARK: - FrontmostApplicationTracker & ButtonUtils O(1) policy switching

    func testButtonUtils_switchesPolicyAcrossInheritCustomDisabledApps() {
        let globalBinding = makeMouseBinding(code: 3, action: "copy")
        let customBinding = makeMouseBinding(code: 3, action: "paste")
        Options.shared.buttons.binding = [globalBinding]

        let inheritButtons = OPTIONS_BUTTONS_DEFAULT()
        inheritButtons.binding = [makeMouseBinding(code: 3, action: "cut")]
        let inheritApp = Application(
            path: "/Applications/Inherit.app",
            bundleIdentifier: "com.example.inherit",
            buttons: inheritButtons,
            buttonMode: .inherit
        )
        let customButtons = OPTIONS_BUTTONS_DEFAULT()
        customButtons.binding = [customBinding]
        let customApp = Application(
            path: "/Applications/Custom.app",
            bundleIdentifier: "com.example.custom",
            buttons: customButtons,
            buttonMode: .custom
        )
        let disabledApp = Application(
            path: "/Applications/Disabled.app",
            bundleIdentifier: "com.example.disabled",
            buttons: customButtons,
            buttonMode: .disabled
        )
        Options.shared.application.applications.append(inheritApp)
        Options.shared.application.applications.append(customApp)
        Options.shared.application.applications.append(disabledApp)

        let event = makeMouseEvent(code: 3)

        // Unlisted app -> global policy
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Unlisted.app",
            bundleIdentifier: "com.example.unlisted"
        )
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "copy")

        // Inherit app -> global policy (ignores retained draft)
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Inherit.app",
            bundleIdentifier: "com.example.inherit"
        )
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "copy")

        // Custom app -> custom bindings
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Custom.app",
            bundleIdentifier: "com.example.custom"
        )
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "paste")

        // Disabled app -> passthrough (nil winner, ignores both global and retained draft)
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Disabled.app",
            bundleIdentifier: "com.example.disabled"
        )
        XCTAssertTrue(ButtonUtils.shared.activePolicy().isPassthrough)
        XCTAssertNil(ButtonUtils.shared.resolveWinningBinding(for: event))
    }

    func testButtonUtils_exactPathInheritDoesNotFallThroughToOtherAppWithSameBundleID() {
        // Legacy v1 entry at /Applications/Foo.app lacks bundleIdentifier and is .inherit,
        // while a second copy at /Users/dev/Foo.app has bundleIdentifier and is .custom.
        let globalBinding = makeMouseBinding(code: 3, action: "copy")
        let devBinding = makeMouseBinding(code: 3, action: "paste")
        Options.shared.buttons.binding = [globalBinding]

        let legacyInherit = Application(
            path: "/Applications/Foo.app",
            bundleIdentifier: nil,
            buttonMode: .inherit
        )
        let devButtons = OPTIONS_BUTTONS_DEFAULT()
        devButtons.binding = [devBinding]
        let devCustom = Application(
            path: "/Users/dev/Foo.app",
            bundleIdentifier: "com.example.foo",
            buttons: devButtons,
            buttonMode: .custom
        )
        Options.shared.application.applications.append(legacyInherit)
        Options.shared.application.applications.append(devCustom)

        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Foo.app",
            bundleIdentifier: "com.example.foo"
        )
        let winner = ButtonUtils.shared.resolveWinningBinding(for: makeMouseEvent(code: 3))
        XCTAssertEqual(winner?.systemShortcutName, "copy",
                       "Exact path .inherit entry must resolve to global policy instead of falling through to another copy's bundleID")
    }

    // MARK: - Unified winner precedence & unknown action filtering

    func testUnifiedWinner_modifierPriorityBeatsLowerPriorityLogiAction() {
        let baseLogi = makeMouseBinding(code: 3, modifiers: 0, action: "logiSmartShiftToggle")
        let cmdCustom = makeMouseBinding(
            code: 3,
            modifiers: UInt(CGEventFlags.maskCommand.rawValue),
            action: "custom::8:1048576"
        )
        Options.shared.buttons.binding = [baseLogi, cmdCustom]

        var capturedKeys: [CGEvent] = []
        ShortcutExecutor.shared.testingKeyboardEventObserver = { capturedKeys.append($0) }

        let cmdBackEvent = makeMouseEvent(code: 3, modifiers: .maskCommand, source: .hidPP)
        let winner = ButtonUtils.shared.resolveWinningBinding(for: cmdBackEvent)
        XCTAssertEqual(winner?.systemShortcutName, "custom::8:1048576")

        // LogiIntegrationBridge must NOT hijack Cmd+Back for logiSmartShiftToggle
        let bridgeResult = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(cmdBackEvent)
        if case .logiAction = bridgeResult {
            XCTFail("Lower-priority logiSmartShiftToggle must not hijack Cmd+Back custom binding")
        }
        XCTAssertEqual(bridgeResult, .consumed)
        // Release the held custom key session cleanly
        _ = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(
            makeMouseEvent(code: 3, modifiers: .maskCommand, phase: .up, source: .hidPP)
        )
        XCTAssertEqual(capturedKeys.count, 2, "Must emit synthetic keyDown and keyUp without touching live desktop")
        XCTAssertEqual(capturedKeys.map(\.keyCode), [8, 8])
    }

    func testUnifiedWinner_deviceFilterSpecificityBreaksModifierTie() {
        let logiFilter = DeviceFilter(vendorId: 0x046D, productId: 0xB034)
        let genericBinding = makeMouseBinding(code: 3, modifiers: 0, action: "copy", deviceFilter: nil)
        let deviceBinding = makeMouseBinding(code: 3, modifiers: 0, action: "paste", deviceFilter: logiFilter)
        Options.shared.buttons.binding = [genericBinding, deviceBinding]

        let mxDevice = InputDevice(vendorId: 0x046D, productId: 0xB034, name: "MX Master 3S")
        let otherDevice = InputDevice(vendorId: 0x1532, productId: 0x0084, name: "Other")

        XCTAssertEqual(
            ButtonUtils.shared.resolveWinningBinding(for: makeMouseEvent(code: 3, device: mxDevice))?.systemShortcutName,
            "paste"
        )
        XCTAssertEqual(
            ButtonUtils.shared.resolveWinningBinding(for: makeMouseEvent(code: 3, device: otherDevice))?.systemShortcutName,
            "copy"
        )
    }

    func testUnknownFutureAction_isFilteredOutAndNotConsumed() {
        let unknownSystem = makeMouseBinding(code: 3, action: "futureActionV99")
        let unknownLogi = makeMouseBinding(code: 4, action: "logiFutureModeV99")
        Options.shared.buttons.binding = [unknownSystem, unknownLogi]

        XCTAssertNil(ShortcutExecutor.shared.resolveAction(named: "futureActionV99"))
        XCTAssertNil(ShortcutExecutor.shared.resolveAction(named: "logiFutureModeV99"))

        let policy = ButtonUtils.shared.activePolicy()
        XCTAssertTrue(policy.isEmpty, "Unresolvable future actions must be filtered out during policy compilation")
        XCTAssertTrue(policy.isPassthrough)
        XCTAssertNil(ButtonUtils.shared.resolveWinningBinding(for: makeMouseEvent(code: 3)))
        XCTAssertNil(ButtonUtils.shared.resolveWinningBinding(for: makeMouseEvent(code: 4)))
    }

    // MARK: - ActivePolicyTable byDevice reservation

    func testActivePolicyTable_byDeviceReservation() {
        let defaultPolicy = CompiledButtonPolicy.compile(
            mode: .custom,
            rawBindings: [makeMouseBinding(code: 3, action: "copy")]
        )
        let deviceKey = DeviceProfileKey(vendorId: 0x046D, productId: 0xB034)
        let deviceOverride = CompiledButtonPolicy.compile(
            mode: .custom,
            rawBindings: [makeMouseBinding(code: 3, action: "paste")]
        )
        let table = ActivePolicyTable(defaultPolicy: defaultPolicy, byDevice: [deviceKey: deviceOverride])

        let event = makeMouseEvent(code: 3)
        XCTAssertEqual(table.policy(for: nil).winningBinding(for: event)?.systemShortcutName, "copy")
        XCTAssertEqual(table.policy(for: deviceKey).winningBinding(for: event)?.systemShortcutName, "paste")
        XCTAssertEqual(
            table.policy(for: DeviceProfileKey(vendorId: 0x1234, productId: 0x5678)).winningBinding(for: event)?.systemShortcutName,
            "copy"
        )
    }

    // MARK: - Synthetic keyboard event marker & RecordedEvent equality

    func testShortcutExecutor_executeCodeFlagsSetsSyntheticCustomMarker() {
        var captured: [CGEvent] = []
        ShortcutExecutor.shared.testingKeyboardEventObserver = { event in
            captured.append(event)
        }

        ShortcutExecutor.shared.execute(code: 8, flags: CGEventFlags.maskCommand.rawValue)

        XCTAssertEqual(captured.count, 2)
        for event in captured {
            XCTAssertEqual(
                event.getIntegerValueField(.eventSourceUserData),
                MosEventMarker.syntheticCustom,
                "System shortcut synthetic keyboard events must carry MosEventMarker.syntheticCustom"
            )
        }
    }

    func testRecordedEventEquality_considersDeviceFilter() {
        let a = RecordedEvent(
            type: .mouse,
            code: 3,
            modifiers: 0,
            displayComponents: ["🖱4"],
            deviceFilter: DeviceFilter(vendorId: 0x046D, productId: 0xB034)
        )
        let b = RecordedEvent(
            type: .mouse,
            code: 3,
            modifiers: 0,
            displayComponents: ["🖱4"],
            deviceFilter: nil
        )
        XCTAssertNotEqual(a, b)
    }
}
