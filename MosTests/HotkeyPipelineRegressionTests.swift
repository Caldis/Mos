//
//  HotkeyPipelineRegressionTests.swift
//  MosTests
//
//  Tier 1 热键与分应用策略全链路端到端确定性回归守门 (对标 ScrollPipelineRegressionTests):
//  - 驱动真实 ButtonCore.buttonEventCallBack / ButtonUtils / CompiledButtonPolicy /
//    FrontmostApplicationTracker / ApplicationMatcher / InputProcessor / ShortcutExecutor /
//    ScrollCore.hotkeyEventCallBack / ScrollCore.handleScrollHotkey / LogiIntegrationBridge /
//    LogiDeviceSession / UsageRegistry / LogiUsageBootstrap 全链路组件;
//  - 严格校验 scripts/qa/hotkey-pipeline/scenario-matrix.json 全场景 1:1 覆盖及枚举穷举契约
//    (ScrollAppPolicyMode x ButtonAppPolicyMode 3x3、ScrollRole、InputReleaseReason);
//  - 当设置 MOS_HOTKEY_REPORT_OUT / TEST_RUNNER_MOS_HOTKEY_REPORT_OUT 时导出结构化 JSON
//    供 scripts/qa/hotkey-pipeline/report.py 生成可视化矩阵报告.
//

import CoreGraphics
import XCTest
@testable import Mos_Debug

final class HotkeyPipelineRegressionTests: XCTestCase {

    // MARK: - Canonical Matrix Model

    private struct ScenarioMatrixSpec: Codable {
        let schemaVersion: Int
        let scenarios: [ScenarioSpec]
    }

    private struct ScenarioSpec: Codable {
        let id: String
        let dimension: String
        let title: String
        let scopes: [String]
        let sources: [String]
    }

    private struct ScenarioExecutionRecord: Codable {
        let id: String
        let dimension: String
        let title: String
        let passed: Bool
        let durationMs: Double
        let assertionsCount: Int
        let trace: [String]
    }

    private struct ExecutionReport: Codable {
        let schemaVersion: Int
        let generatedAtISO8601: String
        let totalScenarios: Int
        let passedScenarios: Int
        let matrixCoverage3x3Count: Int
        let scrollRolesCoveredCount: Int
        let releaseReasonsCoveredCount: Int
        let results: [ScenarioExecutionRecord]
    }

    private final class FakeTapHandle: ButtonTapHandle {
        var onRestart: (() -> Void)?
        private(set) var stopCount = 0
        func stop() { stopCount += 1 }
    }

    // MARK: - Saved Global State

    private var savedGlobalBindings: [ButtonBinding] = []
    private var savedApplications: [Application] = []
    private var savedAllowlist = false
    private var savedDash: ScrollHotkey?
    private var savedToggle: ScrollHotkey?
    private var savedBlock: ScrollHotkey?
    private var savedScrollPort: ScrollActionPort?
    private var savedModifierProvider: ModifierFlagsProviding?
    private var savedBridge: LogiExternalBridge!

    // Captured synthetic OS outputs (never touches live desktop)
    private var emittedKeyEvents: [CGEvent] = []
    private var emittedMouseEvents: [CGEvent] = []

    override func setUp() {
        super.setUp()
        savedGlobalBindings = Options.shared.buttons.binding
        savedApplications = Options.shared.application.applications.allElements
        savedAllowlist = Options.shared.application.allowlist
        savedDash = Options.shared.scroll.dash
        savedToggle = Options.shared.scroll.toggle
        savedBlock = Options.shared.scroll.block
        savedScrollPort = ShortcutExecutor.shared.scrollActionPort
        savedModifierProvider = ShortcutExecutor.shared.modifierFlagsProvider
        savedBridge = LogiCenter.shared.externalBridge

        resetPipelineState()
    }

    override func tearDown() {
        resetPipelineState()
        ShortcutExecutor.shared.testingKeyboardEventObserver = nil
        ShortcutExecutor.shared.clearTestingMouseEventObserver()
        MouseInteractionSessionController.shared.clearTestingMotionTapHooks()
        ShortcutExecutor.shared.scrollActionPort = savedScrollPort
        ShortcutExecutor.shared.modifierFlagsProvider = savedModifierProvider
        LogiCenter.shared.installBridge(savedBridge)

        Options.shared.application.allowlist = savedAllowlist
        Options.shared.scroll.dash = savedDash
        Options.shared.scroll.toggle = savedToggle
        Options.shared.scroll.block = savedBlock
        Options.shared.buttons.binding = savedGlobalBindings
        clearApplications()
        for app in savedApplications {
            Options.shared.application.applications.append(app)
        }
        ButtonUtils.shared.invalidateCache()
        LogiUsageBootstrap.refreshAll()
        super.tearDown()
    }

    private func resetPipelineState() {
        emittedKeyEvents.removeAll()
        emittedMouseEvents.removeAll()

        LogiCenter.shared.endKeyRecording()
        LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        LogiIntegrationBridge.shared.resetForTests()

        MouseInteractionSessionController.shared.setTestingMotionTapHooks()
        MouseInteractionSessionController.shared.clearAllSessions()
        ShortcutExecutor.shared.scrollActionPort = ScrollCore.shared
        ShortcutExecutor.shared.modifierFlagsProvider = InputProcessor.shared
        ShortcutExecutor.shared.testingKeyboardEventObserver = { [weak self] event in
            self?.emittedKeyEvents.append(event)
        }
        ShortcutExecutor.shared.setTestingMouseEventObserver { [weak self] event in
            self?.emittedMouseEvents.append(event)
        }

        InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
        ScrollCore.shared.disable()
        ScrollCore.shared.application = nil
        ScrollCore.shared.activeVirtualModifierFlagsProvider = { InputProcessor.shared.activeModifierFlags }
        ScrollCore.shared.keyStateProvider = { _ in true }
        ScrollCore.shared.pressedMouseButtonsProvider = { 0 }

        FrontmostApplicationTracker.shared.resetForTests()
        Options.shared.application.allowlist = false
        Options.shared.buttons.binding = []
        Options.shared.scroll.dash = ScrollHotkey(type: .keyboard, code: KeyCode.optionL)
        Options.shared.scroll.toggle = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL)
        Options.shared.scroll.block = ScrollHotkey(type: .keyboard, code: KeyCode.commandL)
        clearApplications()
        ApplicationIndex.shared.invalidate()
        ButtonUtils.shared.invalidateCache()
        LogiUsageBootstrap.refreshAll()
    }

    private func clearApplications() {
        while Options.shared.application.applications.count > 0 {
            Options.shared.application.applications.remove(at: 0)
        }
        ApplicationIndex.shared.invalidate()
    }

    // MARK: - Event & Binding Factories

    private func makeBinding(
        type: EventType = .mouse,
        code: UInt16,
        modifiers: CGEventFlags = [],
        action: String,
        deviceFilter: DeviceFilter? = nil,
        openTarget: OpenTargetPayload? = nil,
        isEnabled: Bool = true
    ) -> ButtonBinding {
        let trigger = RecordedEvent(
            type: type,
            code: code,
            modifiers: UInt(modifiers.rawValue),
            displayComponents: [],
            deviceFilter: deviceFilter
        )
        if let openTarget {
            return ButtonBinding(triggerEvent: trigger, openTarget: openTarget, isEnabled: isEnabled)
        }
        return ButtonBinding(triggerEvent: trigger, systemShortcutName: action, isEnabled: isEnabled)
    }

    private func makeCGMouse(
        _ phase: InputPhase,
        button: UInt16,
        number: Int64 = 1,
        modifiers: CGEventFlags = [],
        location: CGPoint = CGPoint(x: 100, y: 100)
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: phase == .down ? .otherMouseDown : .otherMouseUp,
            mouseCursorPosition: location,
            mouseButton: .center
        ))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.setIntegerValueField(.mouseEventNumber, value: number)
        event.flags = modifiers
        return event
    }

    private func makeCGKey(
        _ phase: InputPhase,
        code: UInt16,
        modifiers: CGEventFlags = [],
        autorepeat: Bool = false
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: code,
            keyDown: phase == .down
        ))
        event.flags = modifiers
        if autorepeat {
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        }
        return event
    }

    private func makeCGFlagsChanged(code: UInt16, flags: CGEventFlags) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.type = .flagsChanged
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(code))
        event.flags = flags
        return event
    }

    @discardableResult
    private func sendThroughButtonCoreTap(_ event: CGEvent, overrideType: CGEventType? = nil) -> Bool {
        let proxy = CGEventTapProxy(bitPattern: 1)!
        let type = overrideType ?? event.type
        // Returns true if event passed through, false if consumed
        return ButtonCore.shared.buttonEventCallBack(proxy, type, event, nil) != nil
    }

    private func sendThroughScrollHotkeyTap(_ event: CGEvent, overrideType: CGEventType? = nil) {
        let proxy = CGEventTapProxy(bitPattern: 1)!
        let type = overrideType ?? event.type
        _ = ScrollCore.shared.hotkeyEventCallBack(proxy, type, event, nil)
    }

    private func makeReceiverSession(
        receiverPID: UInt16 = 0xC548,
        slot1WirelessPID: UInt16 = 0xB034,
        slot2WirelessPID: UInt16 = 0xB025,
        divertedSlot1: Set<UInt16> = [0x0052, 0x0053, 0x0056, 0x00C3, 0x00C4],
        divertedSlot2: Set<UInt16> = [0x0052, 0x0053, 0x0056, 0x00C3]
    ) -> LogiDeviceSession {
        let session = LogiDeviceSession(
            testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: receiverPID, name: "Logi Bolt Receiver"),
            connectionMode: .receiver,
            initialSlot: 1
        )
        session.testingReportSink = { _ in }
        session.configureSlotForTests(
            slot: 1,
            divertableCIDs: [0x0050, 0x0051, 0x0052, 0x0053, 0x0056, 0x00C3, 0x00C4],
            divertedCIDs: divertedSlot1,
            wirelessPID: slot1WirelessPID
        )
        session.configureSlotForTests(
            slot: 2,
            divertableCIDs: [0x0050, 0x0051, 0x0052, 0x0053, 0x0056, 0x00C3, 0x00C4],
            divertedCIDs: divertedSlot2,
            wirelessPID: slot2WirelessPID
        )
        return session
    }

    private func repoRootURL() -> URL {
        // MosTests/HotkeyPipelineRegressionTests.swift -> repo root
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func loadCanonicalMatrix() throws -> ScenarioMatrixSpec {
        let matrixURL = repoRootURL().appendingPathComponent("scripts/qa/hotkey-pipeline/scenario-matrix.json")
        let data = try Data(contentsOf: matrixURL)
        return try JSONDecoder().decode(ScenarioMatrixSpec.self, from: data)
    }

    // MARK: - Master Self-Enforcing E2E Matrix Runner

    func testFullHotkeyPipelineRegressionMatrixAndExhaustivenessContract() throws {
        let spec = try loadCanonicalMatrix()
        XCTAssertGreaterThanOrEqual(spec.scenarios.count, 20, "Canonical matrix must cover all 7 dimensions")

        var coveredScrollxButtonCells: Set<String> = []
        var coveredScrollRoles: Set<ScrollRole> = []
        var coveredReleaseReasons: Set<InputReleaseReason> = []

        let runners: [String: () throws -> (assertions: Int, trace: [String])] = [
            "scope.global.cg_mouse_and_key": { try self.runScopeGlobalCGMouseAndKey() },
            "scope.app_3x3_matrix": { try self.runScopeApp3x3Matrix(&coveredScrollxButtonCells) },
            "scope.allowlist_interaction": { try self.runScopeAllowlistInteraction() },
            "scope.identity_precedence": { try self.runScopeIdentityPrecedence() },
            "scope.device_filter_and_slot_reservation": { try self.runScopeDeviceFilterAndSlotReservation() },
            "trigger.cg_mouse_all_actions": { try self.runTriggerCGMouseAllActions() },
            "trigger.cg_keyboard_and_autorepeat": { try self.runTriggerCGKeyboardAndAutorepeat() },
            "trigger.cg_scroll_hotkeys_all_roles": { try self.runTriggerCGScrollHotkeysAllRoles(&coveredScrollRoles) },
            "trigger.hidpp_receiver_full_chain": { try self.runTriggerHIDPPReceiverFullChain() },
            "arbitration.modifier_over_logi_and_device": { try self.runArbitrationModifierOverLogiAndDevice() },
            "arbitration.button_binding_beats_scroll_hotkey": { try self.runArbitrationButtonBeatsScrollHotkey() },
            "arbitration.receiver_native_alias_fallback": { try self.runArbitrationReceiverNativeAliasFallback() },
            "arbitration.scroll_hotkey_suppresses_replay": { try self.runArbitrationScrollHotkeySuppressesReplay() },
            "arbitration.unowned_divert_never_replays": { try self.runArbitrationUnownedDivertNeverReplays() },
            "session.cross_app_hold_all_types": { try self.runSessionCrossAppHoldAllTypes() },
            "session.multi_slot_virtual_modifiers": { try self.runSessionMultiSlotVirtualModifiers() },
            "session.multi_slot_scroll_hotkeys": { try self.runSessionMultiSlotScrollHotkeys() },
            "cancel.all_release_reasons_closure": { try self.runCancelAllReleaseReasons(&coveredReleaseReasons) },
            "cancel.recording_takeover_and_primary_guard": { try self.runCancelRecordingTakeoverAndPrimaryGuard() },
            "cancel.tap_timeout_and_multi_slot_teardown": { try self.runCancelTapTimeoutAndMultiSlotTeardown() },
            "lifecycle.tap_pause_antiloop_and_static_usage": { try self.runLifecycleTapPauseAntiLoopAndStaticUsage() },
        ]

        // 1. Strict 1:1 parity between canonical scenario-matrix.json and registered E2E runners
        let specIDs = Set(spec.scenarios.map(\.id))
        let runnerIDs = Set(runners.keys)
        XCTAssertEqual(specIDs, runnerIDs,
                       "Scenario matrix drift: missing runners=\(specIDs.subtracting(runnerIDs)) extra runners=\(runnerIDs.subtracting(specIDs))")

        // 2. Execute every scenario with clean isolated state
        var records: [ScenarioExecutionRecord] = []
        for scenario in spec.scenarios {
            resetPipelineState()
            let start = CFAbsoluteTimeGetCurrent()
            let runner = try XCTUnwrap(runners[scenario.id])
            let outcome = try runner()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            records.append(ScenarioExecutionRecord(
                id: scenario.id,
                dimension: scenario.dimension,
                title: scenario.title,
                passed: true,
                durationMs: elapsedMs,
                assertionsCount: outcome.assertions,
                trace: outcome.trace
            ))
        }

        // 3. Exhaustive Enum Coverage Contract (fails automatically when new enum cases are added without E2E tests!)
        let expected3x3Count = ScrollAppPolicyMode.allCases.count * ButtonAppPolicyMode.allCases.count
        XCTAssertEqual(coveredScrollxButtonCells.count, expected3x3Count,
                       "Every ScrollAppPolicyMode x ButtonAppPolicyMode cell must be covered end-to-end")
        XCTAssertEqual(coveredScrollRoles, Set(ScrollRole.allCases),
                       "Every ScrollRole must be covered end-to-end")
        XCTAssertEqual(coveredReleaseReasons, Set(InputReleaseReason.allCases),
                       "Every InputReleaseReason must be covered end-to-end")

        // 4. Optional structured report export for scripts/qa/check-hotkey-pipeline.sh
        let env = ProcessInfo.processInfo.environment
        if let reportPath = env["MOS_HOTKEY_REPORT_OUT"] ?? env["TEST_RUNNER_MOS_HOTKEY_REPORT_OUT"],
           !reportPath.isEmpty {
            let formatter = ISO8601DateFormatter()
            let report = ExecutionReport(
                schemaVersion: spec.schemaVersion,
                generatedAtISO8601: formatter.string(from: Date()),
                totalScenarios: records.count,
                passedScenarios: records.filter(\.passed).count,
                matrixCoverage3x3Count: coveredScrollxButtonCells.count,
                scrollRolesCoveredCount: coveredScrollRoles.count,
                releaseReasonsCoveredCount: coveredReleaseReasons.count,
                results: records
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            let outURL = URL(fileURLWithPath: reportPath)
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: outURL, options: .atomic)
        }
    }

    // MARK: - Dim 1: Scope & Policy Independence

    private func runScopeGlobalCGMouseAndKey() throws -> (Int, [String]) {
        Options.shared.buttons.binding = [
            makeBinding(type: .mouse, code: 3, action: "copy"),
            makeBinding(type: .keyboard, code: 12, modifiers: [.maskCommand, .maskShift], action: "paste"),
        ]
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/UnlistedApp.app",
            bundleIdentifier: "com.example.unlisted"
        )

        // Mouse Back (3) -> copy (Cmd+C = keyCode 8)
        let mDown = try makeCGMouse(.down, button: 3, number: 11)
        let mUp = try makeCGMouse(.up, button: 3, number: 11)
        XCTAssertFalse(sendThroughButtonCoreTap(mDown))
        XCTAssertFalse(sendThroughButtonCoreTap(mUp))
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8])

        // Keyboard Cmd+Shift+Q (12) -> paste (Cmd+V = keyCode 9)
        emittedKeyEvents.removeAll()
        let kDown = try makeCGKey(.down, code: 12, modifiers: [.maskCommand, .maskShift])
        let kUp = try makeCGKey(.up, code: 12, modifiers: [.maskCommand, .maskShift])
        XCTAssertFalse(sendThroughButtonCoreTap(kDown))
        XCTAssertFalse(sendThroughButtonCoreTap(kUp))
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [9, 9])

        // Unmatched modifier keyboard event passes through
        let unmatched = try makeCGKey(.down, code: 12, modifiers: [])
        XCTAssertTrue(sendThroughButtonCoreTap(unmatched))
        return (7, ["Global CG mouse 3 -> copy(8)", "Global CG Cmd+Shift+Q -> paste(9)", "Unmatched key -> passthrough"])
    }

    private func runScopeApp3x3Matrix(_ coveredCells: inout Set<String>) throws -> (Int, [String]) {
        // Global: Scroll Dash = HID++ 1007 (Forward), Button Back(3) = copy (key 8)
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 1007)
        Options.shared.buttons.binding = [makeBinding(type: .mouse, code: 3, action: "copy")]

        var assertions = 0
        var trace: [String] = []
        let session = makeReceiverSession()

        for scrollMode in ScrollAppPolicyMode.allCases {
            for buttonMode in ButtonAppPolicyMode.allCases {
                let cellKey = "\(scrollMode.rawValue)x\(buttonMode.rawValue)"
                coveredCells.insert(cellKey)

                let path = "/Applications/Matrix_\(cellKey).app"
                let bid = "com.example.matrix.\(cellKey)"

                let customScroll = OPTIONS_SCROLL_DEFAULT()
                customScroll.dash = ScrollHotkey(type: .mouse, code: 1000) // Gesture -> app-specific Dash
                let customButtons = OPTIONS_BUTTONS_DEFAULT()
                customButtons.binding = [makeBinding(type: .mouse, code: 3, action: "paste")] // key 9

                let app = Application(
                    path: path,
                    bundleIdentifier: bid,
                    scroll: customScroll,
                    scrollMode: scrollMode,
                    includedInScrollAllowlist: true,
                    buttons: customButtons,
                    buttonMode: buttonMode
                )
                Options.shared.application.applications.append(app)
                FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: path, bundleIdentifier: bid)

                // Verify Button domain independently
                emittedKeyEvents.removeAll()
                let btnDown = try makeCGMouse(.down, button: 3, number: 100 + Int64(assertions))
                let btnUp = try makeCGMouse(.up, button: 3, number: 100 + Int64(assertions))
                let passedThrough = sendThroughButtonCoreTap(btnDown)
                _ = sendThroughButtonCoreTap(btnUp)

                switch buttonMode {
                case .inherit:
                    XCTAssertFalse(passedThrough, "[\(cellKey)] inherit button must fire global copy")
                    XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8], "[\(cellKey)]")
                case .custom:
                    XCTAssertFalse(passedThrough, "[\(cellKey)] custom button must fire app paste")
                    XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [9, 9], "[\(cellKey)]")
                case .disabled:
                    XCTAssertTrue(passedThrough, "[\(cellKey)] disabled button must pass through")
                    XCTAssertTrue(emittedKeyEvents.isEmpty, "[\(cellKey)]")
                }
                assertions += 2

                // Verify Scroll hotkey domain independently via real LogiDeviceSession
                // Test global Dash code 1007 (CID 0x0056) and custom Dash code 1000 (CID 0x00C3)
                session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0056, isDown: true)
                let globalDashActive = ScrollCore.shared.dashScroll
                session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0056, isDown: false)

                session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C3, isDown: true)
                let customDashActive = ScrollCore.shared.dashScroll
                session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C3, isDown: false)

                switch scrollMode {
                case .inherit:
                    XCTAssertTrue(globalDashActive, "[\(cellKey)] inherit scroll must use global dash (1007)")
                    XCTAssertFalse(customDashActive, "[\(cellKey)] inherit scroll must ignore retained custom dash draft (1000)")
                case .custom:
                    XCTAssertFalse(globalDashActive, "[\(cellKey)] custom scroll must not use global dash (1007)")
                    XCTAssertTrue(customDashActive, "[\(cellKey)] custom scroll must use app dash (1000)")
                case .disabled:
                    XCTAssertFalse(globalDashActive, "[\(cellKey)] disabled scroll must block global dash")
                    XCTAssertFalse(customDashActive, "[\(cellKey)] disabled scroll must block custom dash")
                }
                assertions += 2
                trace.append("cell \(cellKey): button=\(buttonMode.rawValue) scroll=\(scrollMode.rawValue) OK")
            }
        }

        // Verify Plan B draft preservation: toggling custom -> inherit -> disabled -> custom preserves drafts
        let draftApp = try XCTUnwrap(Options.shared.application.applications.get(by: "/Applications/Matrix_customxcustom.app"))
        draftApp.scrollMode = .inherit
        draftApp.buttonMode = .disabled
        XCTAssertEqual(draftApp.scroll.dash?.code, 1000)
        XCTAssertEqual(draftApp.buttons.binding.first?.systemShortcutName, "paste")
        draftApp.scrollMode = .custom
        draftApp.buttonMode = .custom
        XCTAssertEqual(draftApp.scroll.dash?.code, 1000)
        XCTAssertEqual(draftApp.buttons.binding.first?.systemShortcutName, "paste")
        assertions += 4

        return (assertions, trace)
    }

    private func runScopeAllowlistInteraction() throws -> (Int, [String]) {
        Options.shared.application.allowlist = true
        Options.shared.scroll.toggle = ScrollHotkey(type: .mouse, code: 1006) // Global scroll toggle = Logi Back
        Options.shared.buttons.binding = [makeBinding(type: .mouse, code: 4, action: "copy")] // Forward = copy

        let excludedApp = Application(
            path: "/Applications/ExcludedScroll.app",
            bundleIdentifier: "com.example.excluded",
            scrollMode: .inherit,
            includedInScrollAllowlist: false,
            buttonMode: .inherit
        )
        let includedApp = Application(
            path: "/Applications/IncludedScroll.app",
            bundleIdentifier: "com.example.included",
            scrollMode: .inherit,
            includedInScrollAllowlist: true,
            buttonMode: .disabled
        )
        Options.shared.application.applications.append(excludedApp)
        Options.shared.application.applications.append(includedApp)

        let session = makeReceiverSession()

        // 1. Excluded from scroll allowlist: scroll hotkey 1006 MUST NOT activate, AND receiver Back replays natively!
        //    Meanwhile button binding (code 4 -> copy) STILL works independently!
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/ExcludedScroll.app",
            bundleIdentifier: "com.example.excluded"
        )
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        XCTAssertFalse(ScrollCore.shared.toggleScroll, "Excluded allowlist app must not activate HID++ scroll hotkey")
        XCTAssertEqual(emittedMouseEvents.count, 1, "Excluded allowlist app must fall through to native Back replay")
        XCTAssertEqual(emittedMouseEvents[0].getIntegerValueField(.mouseEventButtonNumber), 3)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertEqual(emittedMouseEvents.count, 2)

        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 4, number: 21)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 4, number: 21)))
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8], "Button policy must stay active regardless of scroll allowlist")

        // 2. Included in scroll allowlist with buttonMode == .disabled: scroll hotkey activates (NO native Back replay), buttons disabled!
        emittedMouseEvents.removeAll()
        emittedKeyEvents.removeAll()
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/IncludedScroll.app",
            bundleIdentifier: "com.example.included"
        )
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertTrue(emittedMouseEvents.isEmpty, "Active scroll hotkey in allowlisted app must suppress native Back replay")
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertFalse(ScrollCore.shared.toggleScroll)

        XCTAssertTrue(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 4, number: 22)),
                      "buttonMode == .disabled must pass through even when included in scroll allowlist")
        return (10, ["Allowlist-excluded app: scroll hotkey blocked + Back replayed + global button active",
                     "Allowlist-included + buttonDisabled app: scroll hotkey active + Back not replayed + button passthrough"])
    }

    private func runScopeIdentityPrecedence() throws -> (Int, [String]) {
        Options.shared.buttons.binding = [makeBinding(type: .mouse, code: 3, action: "copy")]

        let bPaste = OPTIONS_BUTTONS_DEFAULT(); bPaste.binding = [makeBinding(type: .mouse, code: 3, action: "paste")]
        let bCut = OPTIONS_BUTTONS_DEFAULT(); bCut.binding = [makeBinding(type: .mouse, code: 3, action: "cut")]
        let bUndo = OPTIONS_BUTTONS_DEFAULT(); bUndo.binding = [makeBinding(type: .mouse, code: 3, action: "undo")]

        // Ambiguous bundleID pair + unique bundleID + exact path inherit
        Options.shared.application.applications.append(
            Application(path: "/Applications/DupA.app", bundleIdentifier: "com.example.dup", buttons: bPaste, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Users/dev/DupB.app", bundleIdentifier: "com.example.dup", buttons: bCut, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/Moved.app", bundleIdentifier: "com.example.unique", buttons: bUndo, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/LegacyInherit.app", bundleIdentifier: nil, buttonMode: .inherit)
        )

        let event = InputEvent(type: .mouse, code: 3, modifiers: [], phase: .down, source: .hidPP, device: nil)

        // 1. Ambiguous bundleID at third path -> falls back to global copy
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Volumes/Disk/DupC.app", bundleIdentifier: "com.example.dup")
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "copy")

        // 2. Exact bundlePath wins even with ambiguous bundleID
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Users/dev/DupB.app", bundleIdentifier: "com.example.dup")
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "cut")

        // 3. Unique bundleID matches moved bundle
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Users/me/Desktop/Moved.app", bundleIdentifier: "com.example.unique")
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "undo")

        // 4. Exact path .inherit stops fallback to another copy's unique bundleID
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/LegacyInherit.app", bundleIdentifier: "com.example.unique")
        XCTAssertEqual(ButtonUtils.shared.resolveWinningBinding(for: event)?.systemShortcutName, "copy")

        return (4, ["Ambiguous bundleID -> global", "Exact bundlePath -> cut", "Unique bundleID -> undo", "Exact path inherit -> global"])
    }

    private func runScopeDeviceFilterAndSlotReservation() throws -> (Int, [String]) {
        // Unified wirelessPID matching across UsageRegistry and runtime LogiDeviceSession dispatch (P1-1)
        let mxMasterFilter = DeviceFilter(vendorId: 0x046D, productId: 0xB034)
        Options.shared.buttons.binding = [
            makeBinding(type: .mouse, code: 1006, action: "paste", deviceFilter: mxMasterFilter),
            makeBinding(type: .mouse, code: 1006, action: "copy", deviceFilter: nil),
        ]

        let session = makeReceiverSession(slot1WirelessPID: 0xB034, slot2WirelessPID: 0xB025)

        // Slot 1 (MX Master 0xB034) matches device-filtered paste (key 9)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [9, 9])

        // Slot 2 (MX Anywhere 0xB025) falls back to generic copy (key 8)
        emittedKeyEvents.removeAll()
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0053, isDown: false)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8])

        // ActivePolicyTable byDevice reservation resolves device override in O(1)
        let devKey = DeviceProfileKey(vendorId: 0x046D, productId: 0xB034)
        let table = ActivePolicyTable(
            defaultPolicy: CompiledButtonPolicy.compile(mode: .custom, rawBindings: [makeBinding(code: 3, action: "copy")]),
            byDevice: [devKey: CompiledButtonPolicy.compile(mode: .custom, rawBindings: [makeBinding(code: 3, action: "cut")])]
        )
        let probe = InputEvent(type: .mouse, code: 3, modifiers: [], phase: .down, source: .hidPP, device: nil)
        XCTAssertEqual(table.policy(for: devKey).winningBinding(for: probe)?.systemShortcutName, "cut")
        XCTAssertEqual(table.policy(for: nil).winningBinding(for: probe)?.systemShortcutName, "copy")
        return (4, ["Slot 1 wirelessPID 0xB034 -> paste", "Slot 2 wirelessPID 0xB025 -> copy", "ActivePolicyTable byDevice -> cut"])
    }

    // MARK: - Dim 2: Triggers & Action Types

    private func runTriggerCGMouseAllActions() throws -> (Int, [String]) {
        Options.shared.buttons.binding = [
            makeBinding(code: 3, action: "copy"),                             // systemShortcut (trigger)
            makeBinding(code: 4, action: "custom::12:1048576"),               // customKey stateful
            makeBinding(code: 5, action: "mouseMiddleClick"),                 // mouseButton stateful
            makeBinding(code: 6, action: "custom::mouse:5:131072"),           // customMouseButton stateful
            makeBinding(code: 7, action: "mosScrollToggle"),                  // mosScroll stateful
            makeBinding(code: 8, action: "futureUnknownActionV99"),           // unknown -> filtered out
        ]

        // 1. systemShortcut
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 3, number: 31)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 3, number: 31)))
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8])

        // 2. customKey
        emittedKeyEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 4, number: 32)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 4, number: 32)))
        XCTAssertEqual(emittedKeyEvents.map(\.type), [.keyDown, .keyUp])
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [12, 12])

        // 3. mouseButton
        emittedMouseEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 5, number: 33)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 5, number: 33)))
        XCTAssertEqual(emittedMouseEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(emittedMouseEvents.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [2, 2])

        // 4. customMouseButton
        emittedMouseEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 6, number: 34)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 6, number: 34)))
        XCTAssertEqual(emittedMouseEvents.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [5, 5])

        // 5a. mosScroll WITHOUT scroll -> physical UP replays tap click
        emittedMouseEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 7, number: 35)))
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 7, number: 35)))
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
        XCTAssertEqual(emittedMouseEvents.count, 2, "Unscrolled mosScroll tap must replay mouse down+up")

        // 5b. mosScroll WITH scroll -> physical UP suppresses tap replay
        emittedMouseEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 7, number: 36)))
        InputProcessor.shared.markMosScrollActionSessionsUsedForScroll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 7, number: 36)))
        XCTAssertTrue(emittedMouseEvents.isEmpty, "Scrolled mosScroll release must NOT replay tap click")

        // 6. unknown future action -> passes through untouched
        XCTAssertTrue(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 8, number: 37)))
        return (14, ["All CG mouse action kinds verified end-to-end"])
    }

    private func runTriggerCGKeyboardAndAutorepeat() throws -> (Int, [String]) {
        // App A: key 12 (Q) with Cmd -> stateful customKey (key 13)
        // App B: buttonMode == .disabled
        let bA = OPTIONS_BUTTONS_DEFAULT()
        bA.binding = [makeBinding(type: .keyboard, code: 12, modifiers: .maskCommand, action: "custom::13:0")]
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppA.app", bundleIdentifier: "com.example.appa", buttons: bA, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppB.app", bundleIdentifier: "com.example.appb", buttonMode: .disabled)
        )

        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppA.app", bundleIdentifier: "com.example.appa")
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGKey(.down, code: 12, modifiers: .maskCommand)))
        XCTAssertEqual(emittedKeyEvents.count, 1)

        // Switch to disabled App B while key 12 is still held -> autorepeat MUST stay consumed and NOT leak raw keyDown!
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppB.app", bundleIdentifier: "com.example.appb")
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGKey(.down, code: 12, modifiers: .maskCommand, autorepeat: true)),
                       "Autorepeat of held binding must stay consumed after switching to disabled App B")
        XCTAssertEqual(emittedKeyEvents.count, 1, "Autorepeat must not re-fire or replace held stateful session")

        // Release UP in App B unwinds cleanly
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGKey(.up, code: 12, modifiers: [])))
        XCTAssertEqual(emittedKeyEvents.count, 2)
        XCTAssertEqual(emittedKeyEvents.map(\.type), [.keyDown, .keyUp])

        // Conversely: autorepeat of an UNBOUND key switched into App A must NOT trigger App A's binding!
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppA.app", bundleIdentifier: "com.example.appa")
        emittedKeyEvents.removeAll()
        XCTAssertTrue(sendThroughButtonCoreTap(try makeCGKey(.down, code: 12, modifiers: .maskCommand, autorepeat: true)),
                      "Autorepeat without initial consumed down must pass through")
        XCTAssertTrue(emittedKeyEvents.isEmpty)
        return (7, ["Held keyboard autorepeat locked across App A -> disabled App B", "Unbound autorepeat passes through"])
    }

    private func runTriggerCGScrollHotkeysAllRoles(_ coveredRoles: inout Set<ScrollRole>) throws -> (Int, [String]) {
        // Test all 3 ScrollRoles: Dash (Right Option modifier), Toggle (non-modifier key 15 'R'), Block (CG mouse button 4)
        Options.shared.scroll.dash = ScrollHotkey(type: .keyboard, code: KeyCode.optionL)
        Options.shared.scroll.toggle = ScrollHotkey(type: .keyboard, code: 15)
        Options.shared.scroll.block = ScrollHotkey(type: .mouse, code: 4)
        ScrollCore.shared.application = nil

        // 1. Dash via Right Option flagsChanged
        sendThroughScrollHotkeyTap(try makeCGFlagsChanged(code: KeyCode.optionR, flags: .maskAlternate))
        XCTAssertTrue(ScrollCore.shared.dashScroll)
        XCTAssertEqual(ScrollCore.shared.dashAmplification, 5.0)
        sendThroughScrollHotkeyTap(try makeCGFlagsChanged(code: KeyCode.optionR, flags: []))
        XCTAssertFalse(ScrollCore.shared.dashScroll)
        coveredRoles.insert(.dash)

        // 2. Toggle via non-modifier key 15
        sendThroughScrollHotkeyTap(try makeCGKey(.down, code: 15))
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        sendThroughScrollHotkeyTap(try makeCGKey(.up, code: 15))
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
        coveredRoles.insert(.toggle)

        // 3. Block via CG mouse button 4
        sendThroughScrollHotkeyTap(try makeCGMouse(.down, button: 4, number: 41))
        XCTAssertTrue(ScrollCore.shared.blockSmooth)
        sendThroughScrollHotkeyTap(try makeCGMouse(.up, button: 4, number: 41))
        XCTAssertFalse(ScrollCore.shared.blockSmooth)
        coveredRoles.insert(.block)

        // 4. Deferral to mosScroll* button binding: bind CG mouse 4 -> mosScrollDash; scroll hotkey tap defers!
        Options.shared.buttons.binding = [makeBinding(type: .mouse, code: 4, action: "mosScrollDash")]
        sendThroughScrollHotkeyTap(try makeCGMouse(.down, button: 4, number: 42))
        XCTAssertFalse(ScrollCore.shared.blockSmooth, "ScrollCore hotkey tap must defer when winning ButtonBinding is mosScroll*")
        return (8, ["Dash (Right Option), Toggle (key 15), Block (mouse 4) + mosScroll deferral verified"])
    }

    private func runTriggerHIDPPReceiverFullChain() throws -> (Int, [String]) {
        // Real LogiDeviceSession -> LogiIntegrationBridge full chain
        Options.shared.buttons.binding = [
            makeBinding(code: 1000, action: "copy"),                  // Gesture -> copy
            makeBinding(code: 1001, action: "logiSmartShiftToggle"),  // SmartShift -> Logi hardware action
            makeBinding(code: 1007, action: "mosScrollDash"),         // Forward -> mosScrollDash
        ]
        var txReports: [[UInt8]] = []
        let session = makeReceiverSession()
        session.testingReportSink = { txReports.append($0) }

        // 1. Gesture (0x00C3 -> 1000) -> copy
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C3, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C3, isDown: false)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8])

        // 2. SmartShift (0x00C4 -> 1001) -> routed back to LogiDeviceSession.executeLogiAction (emits HID++ TX)
        txReports.removeAll()
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C4, isDown: true)
        XCTAssertFalse(txReports.isEmpty, "Logi hardware action must dispatch HID++ command on originating session")

        // 3. Forward (0x0056 -> 1007) -> mosScrollDash
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0056, isDown: true)
        XCTAssertTrue(ScrollCore.shared.dashScroll)
        InputProcessor.shared.markMosScrollActionSessionsUsedForScroll()
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0056, isDown: false)
        XCTAssertFalse(ScrollCore.shared.dashScroll)
        XCTAssertTrue(emittedMouseEvents.isEmpty)
        return (5, ["HID++ Gesture -> copy", "HID++ SmartShift -> TX report", "HID++ Forward -> mosScrollDash"])
    }

    // MARK: - Dim 3: Unified Arbitration & Conflict Precedence

    private func runArbitrationModifierOverLogiAndDevice() throws -> (Int, [String]) {
        let devFilter = DeviceFilter(vendorId: 0x046D, productId: 0xB034)
        Options.shared.buttons.binding = [
            makeBinding(code: 1006, modifiers: [], action: "logiSmartShiftToggle", deviceFilter: devFilter),
            makeBinding(code: 1006, modifiers: .maskCommand, action: "custom::8:1048576", deviceFilter: nil),
        ]
        let mxDevice = InputDevice(vendorId: 0x046D, productId: 0xB034, name: "MX Master 3S")
        let cmdBack = InputEvent(type: .mouse, code: 1006, modifiers: .maskCommand, phase: .down, source: .hidPP, device: mxDevice)
        let bareBack = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .down, source: .hidPP, device: mxDevice)

        // Cmd+Back beats bare device-filtered logiSmartShiftToggle
        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(cmdBack, allowNativeStandardReplay: true), .consumed)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8])
        _ = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(
            InputEvent(type: .mouse, code: 1006, modifiers: .maskCommand, phase: .up, source: .hidPP, device: mxDevice),
            allowNativeStandardReplay: true
        )

        // Bare Back selects logiSmartShiftToggle
        XCTAssertEqual(
            LogiIntegrationBridge.shared.dispatchLogiButtonEvent(bareBack, allowNativeStandardReplay: true),
            .logiAction(name: "logiSmartShiftToggle")
        )
        return (3, ["Cmd+Back custom beats bare device-filtered logiSmartShiftToggle", "Bare Back -> logiSmartShiftToggle"])
    }

    private func runArbitrationButtonBeatsScrollHotkey() throws -> (Int, [String]) {
        // Conflicting configuration: Logi Back (1006) is BOTH Scroll Dash AND Button mosScrollToggle
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 1006)
        Options.shared.buttons.binding = [makeBinding(code: 1006, action: "mosScrollToggle")]
        let session = makeReceiverSession()

        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        XCTAssertTrue(ScrollCore.shared.toggleScroll, "Button binding winner must activate Toggle")
        XCTAssertFalse(ScrollCore.shared.dashScroll, "Conflicting ScrollCore Dash hotkey must NOT fire simultaneously")

        InputProcessor.shared.markMosScrollActionSessionsUsedForScroll()
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
        XCTAssertFalse(ScrollCore.shared.dashScroll)
        return (4, ["Button mosScrollToggle won cleanly; conflicting Scroll Dash did not fire"])
    }

    private func runArbitrationReceiverNativeAliasFallback() throws -> (Int, [String]) {
        // P1-4 critical scenario:
        // Global has NATIVE mouse Back (code 3) -> copy (key 8)
        // App A has Logi Back (code 1006) -> paste (key 9) (forces static receiver divert!)
        // App B is inherit (expects global native Back -> copy!)
        // App C is buttonMode == .disabled (expects native Back click replay!)
        Options.shared.buttons.binding = [makeBinding(code: 3, action: "copy")]

        let bA = OPTIONS_BUTTONS_DEFAULT()
        bA.binding = [makeBinding(code: 1006, action: "paste")]
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppA.app", bundleIdentifier: "com.example.appa", buttons: bA, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppB.app", bundleIdentifier: "com.example.appb", buttonMode: .inherit)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppC.app", bundleIdentifier: "com.example.appc", buttonMode: .disabled)
        )

        let session = makeReceiverSession()

        // App A -> exact Logi 1006 -> paste (key 9)
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppA.app", bundleIdentifier: "com.example.appa")
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [9, 9])

        // App B -> native-alias fallback (1006 -> 3) -> global copy (key 8)!
        emittedKeyEvents.removeAll()
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppB.app", bundleIdentifier: "com.example.appb")
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertEqual(emittedKeyEvents.map(\.keyCode), [8, 8], "Static receiver divert must preserve global native Back binding in App B")
        XCTAssertTrue(emittedMouseEvents.isEmpty)

        // App C (disabled) -> replays native Back mouse button 3 down + up!
        emittedKeyEvents.removeAll()
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppC.app", bundleIdentifier: "com.example.appc")
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertTrue(emittedKeyEvents.isEmpty)
        XCTAssertEqual(emittedMouseEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(emittedMouseEvents.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [3, 3])
        return (6, ["App A -> Logi paste", "App B -> native alias global copy", "App C (disabled) -> native Back replay"])
    }

    private func runArbitrationScrollHotkeySuppressesReplay() throws -> (Int, [String]) {
        Options.shared.scroll.block = ScrollHotkey(type: .mouse, code: 1006)
        let device = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
        let down = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .down, source: .hidPP, device: nil, runtimeDeviceID: device)
        let up = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .up, source: .hidPP, device: nil, runtimeDeviceID: device)

        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(down, allowNativeStandardReplay: true), .consumed)
        XCTAssertTrue(ScrollCore.shared.blockSmooth)
        XCTAssertTrue(emittedMouseEvents.isEmpty)

        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(up, allowNativeStandardReplay: true), .consumed)
        XCTAssertFalse(ScrollCore.shared.blockSmooth)
        XCTAssertTrue(emittedMouseEvents.isEmpty)
        return (6, ["HID++ Back consumed by ScrollCore Block -> .consumed + 0 native Back clicks"])
    }

    private func runArbitrationUnownedDivertNeverReplays() throws -> (Int, [String]) {
        // BLE direct session OR receiver session where CID is NOT in divertedCIDs/lastApplied
        let bleSession = LogiDeviceSession(
            testingDeviceInfo: InputDevice(vendorId: 0x046D, productId: 0xB034, name: "MX Master 3S BLE"),
            connectionMode: .bleDirect,
            usagePage: 0x0001,
            usage: 0x0002,
            transport: "BluetoothLowEnergy",
            initialSlot: 0xFF
        )
        bleSession.testingReportSink = { _ in }
        bleSession.configureSlotForTests(slot: 0xFF, divertableCIDs: [0x0053], divertedCIDs: [0x0053])

        bleSession.injectDivertedButtonEventForTests(slot: 0xFF, cid: 0x0053, isDown: true)
        bleSession.injectDivertedButtonEventForTests(slot: 0xFF, cid: 0x0053, isDown: false)
        XCTAssertTrue(emittedMouseEvents.isEmpty, "BLE session must NOT trigger receiver native standard-button software replay")

        // Receiver session where CID 0x0053 is NOT owned by Mos (divertedCIDs & lastApplied empty)
        let unownedReceiver = makeReceiverSession(divertedSlot1: [])
        unownedReceiver.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        unownedReceiver.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertTrue(emittedMouseEvents.isEmpty, "Unowned receiver CID must NOT synthesize native Back click")
        return (2, ["BLE direct -> 0 spurious replay", "Unowned receiver CID -> 0 spurious replay"])
    }

    // MARK: - Dim 4: Cross-App Holds & Multi-Slot Concurrency

    private func runSessionCrossAppHoldAllTypes() throws -> (Int, [String]) {
        let bA = OPTIONS_BUTTONS_DEFAULT()
        bA.binding = [
            makeBinding(code: 3, action: "modifierCommand"),
            makeBinding(code: 4, action: "copy"),
        ]
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppA.app", bundleIdentifier: "com.example.appa", buttons: bA, buttonMode: .custom)
        )
        Options.shared.application.applications.append(
            Application(path: "/Applications/AppB.app", bundleIdentifier: "com.example.appb", buttonMode: .disabled)
        )

        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppA.app", bundleIdentifier: "com.example.appa")
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 3, number: 51)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 4, number: 52)))
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskCommand.rawValue)

        // Switch to App B (disabled) BEFORE releasing
        FrontmostApplicationTracker.shared.setSnapshotForTests(bundlePath: "/Applications/AppB.app", bundleIdentifier: "com.example.appb")

        // While modifier is still held, keyboard passthrough gets virtual Cmd injected
        let typedC = try makeCGKey(.down, code: 8, modifiers: [])
        XCTAssertTrue(sendThroughButtonCoreTap(typedC))
        XCTAssertTrue(typedC.flags.contains(.maskCommand))

        // Releasing both buttons in disabled App B consumes both UPs cleanly
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 3, number: 51)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 4, number: 52)))
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        XCTAssertFalse(InputProcessor.shared.hasPendingSessions)

        // Subsequent new clicks in App B pass straight through
        XCTAssertTrue(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 3, number: 53)))
        XCTAssertTrue(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 4, number: 54)))
        return (11, ["Cross-app hold (virtual modifier + trigger click) released cleanly in disabled App B"])
    }

    private func runSessionMultiSlotVirtualModifiers() throws -> (Int, [String]) {
        // Slot 1: Back(1006) -> modifierCommand; Slot 2: Forward(1007) -> modifierShift
        Options.shared.buttons.binding = [
            makeBinding(code: 1006, action: "modifierCommand"),
            makeBinding(code: 1007, action: "modifierShift"),
        ]
        let session = makeReceiverSession()

        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true) // Cmd
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0056, isDown: true) // Cmd|Shift
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false) // Shift ONLY (must NOT send 0!)
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0056, isDown: false) // 0

        let cmd = CGEventFlags.maskCommand.rawValue
        let shift = CGEventFlags.maskShift.rawValue
        XCTAssertEqual(emittedKeyEvents.map { $0.flags.rawValue }, [cmd, cmd | shift, shift, 0],
                       "Multi-slot distinct virtual modifiers must transition Cmd -> Cmd|Shift -> Shift -> 0")
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        return (2, ["Multi-slot virtual modifier sequence: Cmd -> Cmd|Shift -> Shift -> 0"])
    }

    private func runSessionMultiSlotScrollHotkeys() throws -> (Int, [String]) {
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 1006)
        let session = makeReceiverSession()

        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0053, isDown: true)
        XCTAssertTrue(ScrollCore.shared.dashScroll)

        // Slot 1 releases -> Slot 2 STILL holds Dash!
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: false)
        XCTAssertTrue(ScrollCore.shared.dashScroll, "Releasing slot 1 must keep Dash active while slot 2 is still held")

        // Slot 2 releases -> Dash deactivates cleanly
        session.injectDivertedButtonEventForTests(slot: 2, cid: 0x0053, isDown: false)
        XCTAssertFalse(ScrollCore.shared.dashScroll)
        return (3, ["Slot 1 + Slot 2 Dash hold -> Slot 1 release keeps Dash -> Slot 2 release clears Dash"])
    }

    // MARK: - Dim 5: Explicit Cancellation, Recording Takeover & Recovery

    private func runCancelAllReleaseReasons(_ coveredReasons: inout Set<InputReleaseReason>) throws -> (Int, [String]) {
        Options.shared.buttons.binding = [makeBinding(code: 1006, action: "mosScrollToggle")]
        var assertions = 0

        for reason in InputReleaseReason.allCases {
            coveredReasons.insert(reason)
            emittedMouseEvents.removeAll()
            let device = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
            let down = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .down, source: .hidPP, device: nil, runtimeDeviceID: device)
            let up = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .up, source: .hidPP, device: nil, runtimeDeviceID: device)

            XCTAssertEqual(InputProcessor.shared.process(down), .consumed)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)

            if reason == .physicalUp {
                XCTAssertEqual(InputProcessor.shared.process(up), .consumed)
                XCTAssertEqual(emittedMouseEvents.count, 2, "physicalUp without scroll must replay tap")
            } else {
                XCTAssertTrue(InputProcessor.shared.cancelSession(device: device, type: .mouse, code: 1006, reason: reason))
                XCTAssertTrue(emittedMouseEvents.isEmpty, "Cancel reason \(reason) must NOT emit phantom tap replay")
            }
            XCTAssertFalse(ScrollCore.shared.toggleScroll)
            assertions += 4
        }
        return (assertions, ["All \(InputReleaseReason.allCases.count) InputReleaseReason cases verified"])
    }

    private func runCancelRecordingTakeoverAndPrimaryGuard() throws -> (Int, [String]) {
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 1006)
        Options.shared.buttons.binding = [makeBinding(code: 1000, action: "modifierShift")]

        var txReports: [[UInt8]] = []
        let session = makeReceiverSession()
        session.testingReportSink = { txReports.append($0) }

        // Hold: virtual modifier (1000), HID++ scroll Dash (1006), AND replayed native Middle (1005)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x00C3, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0053, isDown: true)
        session.injectDivertedButtonEventForTests(slot: 1, cid: 0x0052, isDown: true)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskShift.rawValue)
        XCTAssertTrue(ScrollCore.shared.dashScroll)
        XCTAssertEqual(emittedMouseEvents.count, 1)

        // Enter recording -> cancels ALL active holds (virtual modifier, scroll hotkey, native replay)
        LogiCenter.shared.beginKeyRecording(includingPrimaryButtons: false)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        XCTAssertFalse(ScrollCore.shared.dashScroll, "Recording takeover must cancel held HID++ scroll hotkeys (P0-5)")
        XCTAssertEqual(emittedMouseEvents.count, 2, "Recording takeover must emit UP for replayed native Middle")

        // Mid-recording applyUsage must be deferred
        txReports.removeAll()
        session.applyUsage([1006])
        XCTAssertTrue(txReports.isEmpty)

        // Primary mouse buttons must NOT be recordable as singleKey ScrollHotkey (P1-13)
        let primaryLogiLeft = InputEvent(type: .mouse, code: 1003, modifiers: [], phase: .down, source: .hidPP, device: nil)
        let primaryLogiRight = InputEvent(type: .mouse, code: 1004, modifiers: [], phase: .down, source: .hidPP, device: nil)
        XCTAssertFalse(primaryLogiLeft.isRecordableAsSingleKey)
        XCTAssertFalse(primaryLogiRight.isRecordableAsSingleKey)

        LogiCenter.shared.endKeyRecording()
        return (9, ["Recording takeover unwound modifier + scroll Dash + native Middle", "applyUsage deferred", "Primary Logi buttons rejected in singleKey"])
    }

    private func runCancelTapTimeoutAndMultiSlotTeardown() throws -> (Int, [String]) {
        // 1. tapDisabledByTimeout clears pending CG sessions
        Options.shared.buttons.binding = [makeBinding(code: 3, action: "modifierOption")]
        let down = try makeCGMouse(.down, button: 3, number: 61)
        XCTAssertFalse(sendThroughButtonCoreTap(down))
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskAlternate.rawValue)
        XCTAssertTrue(sendThroughButtonCoreTap(down, overrideType: .tapDisabledByTimeout))
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        XCTAssertFalse(InputProcessor.shared.hasPendingSessions)

        // 2. Multi-slot teardown cancels active holds and undiverts ALL slots + FIFO ACK queue + failed OFF guard
        var txReports: [[UInt8]] = []
        let session = makeReceiverSession()
        session.testingReportSink = { txReports.append($0) }

        // FIFO ACK queue for rapid OFF -> ON
        session.applyUsage([])
        session.applyUsage([1006])
        XCTAssertTrue(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x02))
        XCTAssertTrue(session.consumeAckForTests(slot: 1, cid: 0x0053, flagsByte: 0x03))

        // Failed OFF retains divertedCIDs
        session.testingSendRequestShouldSucceed = false
        session.applyUsage([])
        XCTAssertTrue(session.divertedCIDsForSlotForTests(1).contains(0x0053))
        session.testingSendRequestShouldSucceed = true

        // Teardown undiverts both Slot 1 and Slot 2
        txReports.removeAll()
        session.teardown()
        let undivertedSlots = Set(txReports.filter { $0.count >= 7 && $0[2] == 0x09 && ($0[3] >> 4) == 3 }.map { $0[1] })
        XCTAssertEqual(undivertedSlots, [1, 2])
        XCTAssertEqual(session.remainingSlotCountForTests, 0)
        return (10, ["tapDisabledByTimeout cleared sessions", "FIFO ACK OFF->ON passed", "Failed OFF retained state", "Teardown undiverted slots 1 & 2"])
    }

    // MARK: - Dim 6: Tap Lifecycle, Synthetic Anti-Loop & Static Usage

    private func runLifecycleTapPauseAntiLoopAndStaticUsage() throws -> (Int, [String]) {
        // 1. ButtonCore empty-binding tap pause/resume driven by real ButtonUtils + InputProcessor
        var handles: [FakeTapHandle] = []
        let core = ButtonCore(
            observeSharedRuntime: false,
            hasEnabledBindingsProvider: { ButtonUtils.shared.hasAnyEnabledBindingAcrossAllScopes },
            hasPendingSessionsProvider: { InputProcessor.shared.hasPendingSessions },
            tapFactory: { _, _, _ in
                let h = FakeTapHandle()
                handles.append(h)
                return h
            }
        )
        core.enable()
        XCTAssertFalse(core.isTapRunning, "Zero global & per-app bindings must create 0 taps")

        // Enable single per-app custom binding -> tap starts
        let appButtons = OPTIONS_BUTTONS_DEFAULT()
        appButtons.binding = [makeBinding(code: 1000, action: "copy")]
        let app = Application(path: "/Applications/OnlyPerApp.app", bundleIdentifier: "com.example.only", buttons: appButtons, buttonMode: .custom)
        Options.shared.application.applications.append(app)
        core.reconcileTapLifecycle()
        XCTAssertTrue(core.isTapRunning)
        XCTAssertEqual(handles.count, 1)

        // 2. LogiUsageBootstrap static aggregation + cleanup
        LogiUsageBootstrap.refreshAll()
        XCTAssertTrue(LogiCenter.shared.usages(of: 1000).contains(.appButton(key: "/Applications/OnlyPerApp.app")))
        app.buttonMode = .disabled
        LogiUsageBootstrap.refreshAll()
        XCTAssertFalse(LogiCenter.shared.usages(of: 1000).contains(.appButton(key: "/Applications/OnlyPerApp.app")))

        core.reconcileTapLifecycle()
        XCTAssertFalse(core.isTapRunning, "Disabling last binding with 0 pending sessions must stop tap")
        XCTAssertEqual(handles[0].stopCount, 1)

        // 3. Synthetic anti-loop: emitted events carry syntheticCustom and bypass ButtonCore + ScrollCore taps
        Options.shared.buttons.binding = [
            makeBinding(type: .mouse, code: 3, action: "copy"),
            makeBinding(type: .keyboard, code: 8, modifiers: .maskCommand, action: "paste"),
        ]
        emittedKeyEvents.removeAll()
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.down, button: 3, number: 71)))
        XCTAssertFalse(sendThroughButtonCoreTap(try makeCGMouse(.up, button: 3, number: 71)))
        XCTAssertEqual(emittedKeyEvents.count, 2)
        for syntheticKey in emittedKeyEvents {
            XCTAssertEqual(syntheticKey.getIntegerValueField(.eventSourceUserData), MosEventMarker.syntheticCustom)
            XCTAssertTrue(sendThroughButtonCoreTap(syntheticKey),
                          "Synthetic systemShortcut key must pass straight through ButtonCore without looping into Cmd+C -> paste")
        }
        return (12, ["Empty-binding tap pause/resume verified", "Static .appButton usage lifecycle verified", "Synthetic anti-loop verified"])
    }
}
