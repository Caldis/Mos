import XCTest
@testable import Mos_Debug

final class ButtonCoreLifecycleTests: XCTestCase {

    private var savedGlobalBindings: [ButtonBinding] = []
    private var savedApplications: [Application] = []
    private var savedScrollPort: ScrollActionPort?
    private var savedModifierProvider: ModifierFlagsProviding?

    private final class FakeTapHandle: ButtonTapHandle {
        var onRestart: (() -> Void)?
        private(set) var stopCount = 0
        func stop() {
            stopCount += 1
        }
    }

    private final class RecordingScrollActionPort: ScrollActionPort {
        var events: [(role: ScrollRole, isDown: Bool)] = []
        func handleMosScrollAction(role: ScrollRole, isDown: Bool) {
            events.append((role, isDown))
        }
    }

    override func setUp() {
        super.setUp()
        savedGlobalBindings = Options.shared.buttons.binding
        savedApplications = Options.shared.application.applications.allElements
        savedScrollPort = ShortcutExecutor.shared.scrollActionPort
        savedModifierProvider = ShortcutExecutor.shared.modifierFlagsProvider

        FrontmostApplicationTracker.shared.resetForTests()
        InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
        LogiIntegrationBridge.shared.resetForTests()
        Options.shared.buttons.binding = []
        clearApplications()
        ButtonUtils.shared.invalidateCache()
    }

    override func tearDown() {
        ShortcutExecutor.shared.clearTestingMouseEventObserver()
        ShortcutExecutor.shared.testingKeyboardEventObserver = nil
        ShortcutExecutor.shared.scrollActionPort = savedScrollPort
        ShortcutExecutor.shared.modifierFlagsProvider = savedModifierProvider
        InputProcessor.shared.clearActiveBindings(reason: .cancelTapRecovery)
        LogiIntegrationBridge.shared.resetForTests()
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
        isEnabled: Bool = true
    ) -> ButtonBinding {
        return ButtonBinding(
            triggerEvent: RecordedEvent(
                type: .mouse,
                code: code,
                modifiers: modifiers,
                displayComponents: ["🖱\(code + 1)"],
                deviceFilter: nil
            ),
            systemShortcutName: action,
            isEnabled: isEnabled
        )
    }

    // MARK: - 1. Cross-app hold pairing invariant

    func testCrossAppHold_releasesHeldVirtualModifierWhenSwitchingToDisabledApp() throws {
        var capturedKeyEvents: [CGEvent] = []
        ShortcutExecutor.shared.testingKeyboardEventObserver = { capturedKeyEvents.append($0) }

        let customButtons = OPTIONS_BUTTONS_DEFAULT()
        customButtons.binding = [makeMouseBinding(code: 3, action: "modifierCommand")]
        let appA = Application(
            path: "/Applications/AppA.app",
            bundleIdentifier: "com.example.appa",
            buttons: customButtons,
            buttonMode: .custom
        )
        let appB = Application(
            path: "/Applications/AppB.app",
            bundleIdentifier: "com.example.appb",
            buttonMode: .disabled
        )
        Options.shared.application.applications.append(appA)
        Options.shared.application.applications.append(appB)

        // Press Back DOWN in App A -> activates virtual Command modifier
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/AppA.app",
            bundleIdentifier: "com.example.appa"
        )
        let downEvent = InputEvent(
            type: .mouse,
            code: 3,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: .cgEvent
        )
        XCTAssertEqual(InputProcessor.shared.process(downEvent), .consumed)
        XCTAssertTrue(InputProcessor.shared.hasPendingSessions)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskCommand.rawValue)

        // Switch frontmost app to App B (disabled) BEFORE releasing Back
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/AppB.app",
            bundleIdentifier: "com.example.appb"
        )
        XCTAssertTrue(ButtonUtils.shared.activePolicy().isPassthrough)

        // Release Back UP in App B -> MUST still be consumed and unwind activeModifierFlags cleanly
        let upEvent = InputEvent(
            type: .mouse,
            code: 3,
            modifiers: [],
            phase: .up,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: .cgEvent
        )
        XCTAssertEqual(InputProcessor.shared.process(upEvent), .consumed)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        XCTAssertFalse(InputProcessor.shared.hasPendingSessions)

        // Subsequent NEW Back DOWN in App B -> passes through cleanly
        XCTAssertEqual(InputProcessor.shared.process(downEvent), .passthrough)
        XCTAssertEqual(capturedKeyEvents.count, 2, "Should emit paired flagsChanged down and up")
    }

    // MARK: - 2. Explicit cancel semantics (no phantom mosScroll tap replay)

    func testCancelSession_onMosScrollDoesNotEmitPhantomMouseTapReplay() {
        let scrollPort = RecordingScrollActionPort()
        ShortcutExecutor.shared.scrollActionPort = scrollPort
        var replayedMouseEvents: [CGEvent] = []
        ShortcutExecutor.shared.setTestingMouseEventObserver { replayedMouseEvents.append($0) }

        Options.shared.buttons.binding = [makeMouseBinding(code: 1006, action: "mosScrollToggle")]

        let deviceID = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
        let downEvent = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )

        // First: verify baseline physical UP without scroll DOES replay mouse tap (down + up)
        XCTAssertEqual(InputProcessor.shared.process(downEvent), .consumed)
        let physicalUp = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .up,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )
        XCTAssertEqual(InputProcessor.shared.process(physicalUp), .consumed)
        XCTAssertEqual(replayedMouseEvents.count, 2, "Physical tap release without scroll must replay mouse tap")

        // Second: press again and cancel via LogiIntegrationBridge (config removal / disconnect / recording takeover)
        replayedMouseEvents.removeAll()
        scrollPort.events.removeAll()
        XCTAssertEqual(InputProcessor.shared.process(downEvent), .consumed)
        XCTAssertEqual(scrollPort.events.count, 1)
        XCTAssertTrue(scrollPort.events[0].isDown)

        LogiIntegrationBridge.shared.cancelLogiButtonEvent(physicalUp, reason: .cancelConfigChange)

        XCTAssertEqual(scrollPort.events.count, 2, "Cancel must still release mosScroll active state")
        XCTAssertFalse(scrollPort.events[1].isDown)
        XCTAssertTrue(replayedMouseEvents.isEmpty, "Cancel must NOT replay phantom mouse click")
        XCTAssertFalse(InputProcessor.shared.hasPendingSessions)
    }

    // MARK: - 3. Multi-device / multi-slot press session isolation

    func testMultiDevicePressSessions_isolateSameButtonCodeAcrossSlotsAndAggregateFlagsChanged() {
        var emittedKeyEvents: [CGEvent] = []
        ShortcutExecutor.shared.testingKeyboardEventObserver = { emittedKeyEvents.append($0) }
        Options.shared.buttons.binding = [makeMouseBinding(code: 1006, action: "modifierShift")]

        let sessionID = UUID()
        let slot1 = RuntimeDeviceID.hidPP(sessionID: sessionID, slot: 1)
        let slot2 = RuntimeDeviceID.hidPP(sessionID: sessionID, slot: 2)

        let slot1Down = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .down, source: .hidPP, device: nil, runtimeDeviceID: slot1)
        let slot2Down = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .down, source: .hidPP, device: nil, runtimeDeviceID: slot2)
        let slot1Up = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .up, source: .hidPP, device: nil, runtimeDeviceID: slot1)
        let slot2Up = InputEvent(type: .mouse, code: 1006, modifiers: [], phase: .up, source: .hidPP, device: nil, runtimeDeviceID: slot2)

        XCTAssertEqual(InputProcessor.shared.process(slot1Down), .consumed)
        XCTAssertEqual(emittedKeyEvents.count, 1)
        XCTAssertEqual(emittedKeyEvents[0].flags.rawValue, CGEventFlags.maskShift.rawValue)

        XCTAssertEqual(InputProcessor.shared.process(slot2Down), .consumed)
        XCTAssertEqual(emittedKeyEvents.count, 1, "Second device holding identical modifier must not emit duplicate flagsChanged")
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskShift.rawValue)

        // Cancel slot 1 (e.g. slot 1 mouse disconnected) -> slot 2 MUST remain held with ZERO premature release flagsChanged
        InputProcessor.shared.cancelSessions(forDevice: slot1, reason: .cancelDeviceDisconnect)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskShift.rawValue)
        XCTAssertEqual(emittedKeyEvents.count, 1, "Releasing first of two held virtual modifiers must NOT send premature flagsChanged(0)")
        XCTAssertTrue(InputProcessor.shared.hasPendingSessions)

        // Releasing slot 1 up now passes through (already cancelled) while slot 2 stays held
        XCTAssertEqual(InputProcessor.shared.process(slot1Up), .passthrough)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, CGEventFlags.maskShift.rawValue)

        // Releasing slot 2 unwinds the last session and emits final flagsChanged(0)
        XCTAssertEqual(InputProcessor.shared.process(slot2Up), .consumed)
        XCTAssertEqual(InputProcessor.shared.activeModifierFlags, 0)
        XCTAssertEqual(emittedKeyEvents.count, 2)
        XCTAssertEqual(emittedKeyEvents[1].flags.rawValue, 0)
        XCTAssertFalse(InputProcessor.shared.hasPendingSessions)
    }

    // MARK: - 4. Receiver standard-button software replay & unified arbitration

    func testLogiBridge_replaysDivertedStandardButtonWhenUnhandledAndNotConsumedByScrollHotkey() {
        var replayedMouseEvents: [CGEvent] = []
        ShortcutExecutor.shared.setTestingMouseEventObserver { replayedMouseEvents.append($0) }

        // Only Cmd+Back is bound globally; naked Back is unbound
        Options.shared.buttons.binding = [
            makeMouseBinding(code: 1006, modifiers: UInt(CGEventFlags.maskCommand.rawValue), action: "copy")
        ]

        let deviceID = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
        let nakedBackDown = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )
        let nakedBackUp = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .up,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )

        let downResult = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(nakedBackDown, allowNativeStandardReplay: true)
        XCTAssertEqual(downResult, .consumed)
        XCTAssertEqual(replayedMouseEvents.count, 1)
        XCTAssertEqual(replayedMouseEvents[0].type, .otherMouseDown)
        XCTAssertEqual(replayedMouseEvents[0].getIntegerValueField(.mouseEventButtonNumber), 3)
        XCTAssertEqual(replayedMouseEvents[0].getIntegerValueField(.eventSourceUserData), MosEventMarker.syntheticCustom)

        // Even if app switches to a custom app binding Back before release, UP pairs with native Back UP
        let customButtons = OPTIONS_BUTTONS_DEFAULT()
        customButtons.binding = [makeMouseBinding(code: 1006, action: "paste")]
        Options.shared.application.applications.append(
            Application(path: "/Applications/Custom.app", bundleIdentifier: "com.example.custom", buttons: customButtons, buttonMode: .custom)
        )
        FrontmostApplicationTracker.shared.setSnapshotForTests(
            bundlePath: "/Applications/Custom.app",
            bundleIdentifier: "com.example.custom"
        )

        let upResult = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(nakedBackUp, allowNativeStandardReplay: true)
        XCTAssertEqual(upResult, .consumed)
        XCTAssertEqual(replayedMouseEvents.count, 2)
        XCTAssertEqual(replayedMouseEvents[1].type, .otherMouseUp)
        XCTAssertEqual(replayedMouseEvents[1].getIntegerValueField(.mouseEventButtonNumber), 3)
    }

    func testLogiBridge_doesNotReplayStandardButtonWhenConsumedByScrollHotkey() {
        var replayedMouseEvents: [CGEvent] = []
        ShortcutExecutor.shared.setTestingMouseEventObserver { replayedMouseEvents.append($0) }
        let savedToggle = Options.shared.scroll.toggle
        Options.shared.scroll.toggle = ScrollHotkey(type: .mouse, code: 1006)
        defer {
            Options.shared.scroll.toggle = savedToggle
            ScrollCore.shared.cancelAllHIDScrollHotkeys()
        }

        let deviceID = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
        let backDown = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )
        let backUp = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .up,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )

        let result = LogiIntegrationBridge.shared.dispatchLogiButtonEvent(backDown, allowNativeStandardReplay: true)
        XCTAssertEqual(result, .consumed, "ScrollCore hotkey consumption must return .consumed")
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertTrue(replayedMouseEvents.isEmpty, "Button consumed by ScrollCore hotkey must not replay native Back click")

        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(backUp, allowNativeStandardReplay: true), .consumed)
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
    }

    func testLogiBridge_cancelAllSessionsUnwindsReplayedNativeButtonAndScrollHotkeysOnRecordingTakeover() {
        var replayedMouseEvents: [CGEvent] = []
        ShortcutExecutor.shared.setTestingMouseEventObserver { replayedMouseEvents.append($0) }
        let savedDash = Options.shared.scroll.dash
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 1006)
        defer {
            Options.shared.scroll.dash = savedDash
            ScrollCore.shared.cancelAllHIDScrollHotkeys()
        }

        let deviceID = RuntimeDeviceID.hidPP(sessionID: UUID(), slot: 1)
        let middleDown = InputEvent(
            type: .mouse,
            code: 1005,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )
        let dashDown = InputEvent(
            type: .mouse,
            code: 1006,
            modifiers: [],
            phase: .down,
            source: .hidPP,
            device: nil,
            runtimeDeviceID: deviceID
        )

        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(middleDown, allowNativeStandardReplay: true), .consumed)
        XCTAssertEqual(LogiIntegrationBridge.shared.dispatchLogiButtonEvent(dashDown, allowNativeStandardReplay: true), .consumed)
        XCTAssertTrue(ScrollCore.shared.dashScroll)
        XCTAssertEqual(replayedMouseEvents.count, 1)
        XCTAssertEqual(replayedMouseEvents[0].type, .otherMouseDown)
        XCTAssertEqual(replayedMouseEvents[0].getIntegerValueField(.mouseEventButtonNumber), 2)

        LogiIntegrationBridge.shared.cancelAllActiveButtonSessions(reason: .cancelRecordingTakeover)

        XCTAssertEqual(replayedMouseEvents.count, 2)
        XCTAssertEqual(replayedMouseEvents[1].type, .otherMouseUp)
        XCTAssertEqual(replayedMouseEvents[1].getIntegerValueField(.mouseEventButtonNumber), 2)
        XCTAssertFalse(ScrollCore.shared.dashScroll, "Recording takeover must cancel held HID++ scroll hotkeys")
    }

    // MARK: - 5. ButtonInterceptionPlan & empty-binding tap pause/resume

    func testButtonCore_pausesTapWhenNoEnabledBindingsAndResumesWhenBindingAdded() {
        var hasEnabled = false
        var hasPending = false
        var createdHandles: [FakeTapHandle] = []

        let core = ButtonCore(
            observeSharedRuntime: false,
            hasEnabledBindingsProvider: { hasEnabled },
            hasPendingSessionsProvider: { hasPending },
            tapFactory: { mask, _, _ in
                XCTAssertEqual(mask, ButtonCore.shared.dispatchEventMask)
                let handle = FakeTapHandle()
                createdHandles.append(handle)
                return handle
            }
        )

        // Enable service with zero bindings -> 0 taps created
        core.enable()
        XCTAssertTrue(core.isActive)
        XCTAssertFalse(core.isTapRunning)
        XCTAssertEqual(createdHandles.count, 0)

        // Add first binding (global or per-app) -> tap starts
        hasEnabled = true
        core.reconcileTapLifecycle()
        XCTAssertTrue(core.isTapRunning)
        XCTAssertEqual(createdHandles.count, 1)
        XCTAssertEqual(createdHandles[0].stopCount, 0)

        // Delete last binding while a press session is still held -> tap stays running until drained
        hasEnabled = false
        hasPending = true
        core.reconcileTapLifecycle()
        XCTAssertTrue(core.isTapRunning)
        XCTAssertEqual(createdHandles[0].stopCount, 0)

        // Session drains -> tap pauses cleanly
        hasPending = false
        core.reconcileTapLifecycle()
        XCTAssertFalse(core.isTapRunning)
        XCTAssertEqual(createdHandles[0].stopCount, 1)

        // Re-enable binding -> tap resumes
        hasEnabled = true
        core.reconcileTapLifecycle()
        XCTAssertTrue(core.isTapRunning)
        XCTAssertEqual(createdHandles.count, 2)

        // Disable service -> tap stops
        core.disable()
        XCTAssertFalse(core.isActive)
        XCTAssertFalse(core.isTapRunning)
        XCTAssertEqual(createdHandles[1].stopCount, 1)
    }
}
