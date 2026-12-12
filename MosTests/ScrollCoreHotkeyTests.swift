//
//  ScrollCoreHotkeyTests.swift
//  MosTests
//
//  ScrollCore.handleScrollHotkey 热键匹配测试 (Task 9)
//
//  注意: 这些测试直接操作 ScrollCore.shared 的热键状态,
//  由于 handleScrollHotkey 内部会调用 ScrollUtils.shared 和
//  NSWorkspace 来获取热键配置, 在 CI 环境中配置可能为 nil。
//  因此仅测试 key-up 释放逻辑 (不依赖热键配置) 和基本返回值。
//

import XCTest
@testable import Mos_Debug

final class ScrollCoreHotkeyTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // 重置 ScrollCore 热键状态
        ScrollCore.shared.clearCGHotkeyStates()
        ScrollCore.shared.dashScroll = false
        ScrollCore.shared.dashAmplification = 1.0
        ScrollCore.shared.toggleScroll = false
        ScrollCore.shared.blockSmooth = false
        ScrollCore.shared.dashKeyHeld = false
        ScrollCore.shared.toggleKeyHeld = false
        ScrollCore.shared.blockKeyHeld = false
        ScrollCore.shared.activeVirtualModifierFlagsProvider = { InputProcessor.shared.activeModifierFlags }
        ScrollCore.shared.keyStateProvider = { CGEventSource.keyState(.combinedSessionState, key: $0) }
        ScrollCore.shared.pressedMouseButtonsProvider = { NSEvent.pressedMouseButtons }
    }

    override func tearDown() {
        // 清理状态
        ScrollCore.shared.clearCGHotkeyStates()
        ScrollCore.shared.dashScroll = false
        ScrollCore.shared.dashAmplification = 1.0
        ScrollCore.shared.toggleScroll = false
        ScrollCore.shared.blockSmooth = false
        ScrollCore.shared.dashKeyHeld = false
        ScrollCore.shared.toggleKeyHeld = false
        ScrollCore.shared.blockKeyHeld = false
        ScrollCore.shared.activeVirtualModifierFlagsProvider = { InputProcessor.shared.activeModifierFlags }
        ScrollCore.shared.keyStateProvider = { CGEventSource.keyState(.combinedSessionState, key: $0) }
        ScrollCore.shared.pressedMouseButtonsProvider = { NSEvent.pressedMouseButtons }
        super.tearDown()
    }

    func testDisableClearsHeldStateEvenWhenCoreIsAlreadyInactive() {
        let core = ScrollCore()
        core.dashKeyHeld = true
        core.toggleKeyHeld = true
        core.blockKeyHeld = true
        core.handleMosScrollAction(role: .dash, isDown: true)
        core.handleMosScrollAction(role: .toggle, isDown: true)
        core.handleMosScrollAction(role: .block, isDown: true)
        core.disable()
        XCTAssertFalse(core.dashKeyHeld)
        XCTAssertFalse(core.toggleKeyHeld)
        XCTAssertFalse(core.blockKeyHeld)
        XCTAssertFalse(core.dashScroll)
        XCTAssertFalse(core.toggleScroll)
        XCTAssertFalse(core.blockSmooth)
    }

    // MARK: - key-up: 无已激活状态时

    func testKeyUp_withNoHeldCodes_returnsFalse() {
        let result = ScrollCore.shared.handleScrollHotkey(code: 42, isDown: false)
        XCTAssertFalse(result, "key-up with no held codes should return false")
    }

    // MARK: - key-up: 释放已跟踪的 code

    func testKeyUp_releasesTrackedDashCode() {
        // 模拟 dash 已被 HID++ 按下
        ScrollCore.shared.dashScroll = true
        ScrollCore.shared.dashAmplification = 5.0
        ScrollCore.shared.dashKeyHeld = true

        // 直接设置私有的 hidDashHeldCode (通过模拟一次完整的 down-up)
        // 由于 hidDashHeldCode 是 private, 我们需要通过正常的 key-down 路径设置
        // 但 key-down 依赖 Options 配置, 所以这里测试 key-up 对不匹配的 code 不会误清除
        let result = ScrollCore.shared.handleScrollHotkey(code: 999, isDown: false)
        XCTAssertFalse(result, "key-up with non-matching code should return false")

        // 验证状态没有被错误清除
        XCTAssertTrue(ScrollCore.shared.dashScroll, "dashScroll should not be cleared by non-matching key-up")
        XCTAssertEqual(ScrollCore.shared.dashAmplification, 5.0, "dashAmplification should not be cleared")
    }

    // MARK: - key-down: 无热键配置时

    func testKeyDown_withNoHotkeyConfig_returnsFalse() {
        // 在没有配置 HID++ 鼠标按键热键时 (默认热键是键盘修饰键),
        // mouse type 的 code 不会匹配, 应返回 false
        // 默认: dash=optionL(keyboard), toggle=shiftL(keyboard), block=commandL(keyboard)
        let result = ScrollCore.shared.handleScrollHotkey(code: 100, isDown: true)
        // 由于默认热键是 keyboard 类型, 而 HID++ 匹配要求 type == .mouse,
        // 所以不会匹配
        XCTAssertFalse(result, "keyboard-type hotkey should not match mouse code from HID++")
    }

    // MARK: - key-down 后 key-up 完整流程 (需要配置 mouse 类型热键)

    func testKeyDown_thenKeyUp_withMouseHotkey() {
        // 临时配置 dash 热键为 mouse 按键 code=50
        let originalDash = Options.shared.scroll.dash
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 50)
        defer { Options.shared.scroll.dash = originalDash }

        // key-down
        let downResult = ScrollCore.shared.handleScrollHotkey(code: 50, isDown: true)
        XCTAssertTrue(downResult, "mouse hotkey matching code should return true on key-down")
        XCTAssertTrue(ScrollCore.shared.dashScroll, "dashScroll should be set on key-down")
        XCTAssertTrue(ScrollCore.shared.dashKeyHeld, "dashKeyHeld should be set")
        XCTAssertEqual(ScrollCore.shared.dashAmplification, 5.0, "dashAmplification should be 5.0")

        // key-up
        let upResult = ScrollCore.shared.handleScrollHotkey(code: 50, isDown: false)
        XCTAssertTrue(upResult, "key-up of tracked code should return true")
        XCTAssertFalse(ScrollCore.shared.dashScroll, "dashScroll should be cleared on key-up")
        XCTAssertFalse(ScrollCore.shared.dashKeyHeld, "dashKeyHeld should be cleared")
        XCTAssertEqual(ScrollCore.shared.dashAmplification, 1.0, "dashAmplification should reset to 1.0")
    }

    func testKeyDown_thenKeyUp_toggleHotkey() {
        let originalToggle = Options.shared.scroll.toggle
        Options.shared.scroll.toggle = ScrollHotkey(type: .mouse, code: 60)
        defer { Options.shared.scroll.toggle = originalToggle }

        let downResult = ScrollCore.shared.handleScrollHotkey(code: 60, isDown: true)
        XCTAssertTrue(downResult)
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertTrue(ScrollCore.shared.toggleKeyHeld)

        let upResult = ScrollCore.shared.handleScrollHotkey(code: 60, isDown: false)
        XCTAssertTrue(upResult)
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
        XCTAssertFalse(ScrollCore.shared.toggleKeyHeld)
    }

    func testKeyDown_thenKeyUp_blockHotkey() {
        let originalBlock = Options.shared.scroll.block
        Options.shared.scroll.block = ScrollHotkey(type: .mouse, code: 70)
        defer { Options.shared.scroll.block = originalBlock }

        let downResult = ScrollCore.shared.handleScrollHotkey(code: 70, isDown: true)
        XCTAssertTrue(downResult)
        XCTAssertTrue(ScrollCore.shared.blockSmooth)
        XCTAssertTrue(ScrollCore.shared.blockKeyHeld)

        let upResult = ScrollCore.shared.handleScrollHotkey(code: 70, isDown: false)
        XCTAssertTrue(upResult)
        XCTAssertFalse(ScrollCore.shared.blockSmooth)
        XCTAssertFalse(ScrollCore.shared.blockKeyHeld)
    }

    // MARK: - 多个热键同时按下

    func testMultipleHotkeys_simultaneouslyPressed() {
        let originalDash = Options.shared.scroll.dash
        let originalToggle = Options.shared.scroll.toggle
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 50)
        Options.shared.scroll.toggle = ScrollHotkey(type: .mouse, code: 60)
        defer {
            Options.shared.scroll.dash = originalDash
            Options.shared.scroll.toggle = originalToggle
        }

        // 按下 dash
        ScrollCore.shared.handleScrollHotkey(code: 50, isDown: true)
        XCTAssertTrue(ScrollCore.shared.dashScroll)

        // 同时按下 toggle
        ScrollCore.shared.handleScrollHotkey(code: 60, isDown: true)
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertTrue(ScrollCore.shared.dashScroll, "dash should still be active")

        // 释放 dash
        ScrollCore.shared.handleScrollHotkey(code: 50, isDown: false)
        XCTAssertFalse(ScrollCore.shared.dashScroll, "dash should be released")
        XCTAssertTrue(ScrollCore.shared.toggleScroll, "toggle should still be active")

        // 释放 toggle
        ScrollCore.shared.handleScrollHotkey(code: 60, isDown: false)
        XCTAssertFalse(ScrollCore.shared.toggleScroll, "toggle should be released")
    }

    // MARK: - key-up 不依赖当前 app 配置 (防止焦点切换状态卡死)

    func testKeyUp_releasesRegardlessOfCurrentConfig() {
        // 配置 dash 为 mouse code=50 并按下
        let originalDash = Options.shared.scroll.dash
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 50)
        ScrollCore.shared.handleScrollHotkey(code: 50, isDown: true)
        XCTAssertTrue(ScrollCore.shared.dashScroll)

        // 改变配置 (模拟焦点切换到不同 app)
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 999)

        // key-up 仍然应该按照跟踪的 code 释放
        let upResult = ScrollCore.shared.handleScrollHotkey(code: 50, isDown: false)
        XCTAssertTrue(upResult, "key-up should release by tracked code, not current config")
        XCTAssertFalse(ScrollCore.shared.dashScroll)

        Options.shared.scroll.dash = originalDash
    }

    // MARK: - 同一 code 配置给多个热键

    func testSameCode_matchesAllConfiguredHotkeys() {
        let originalDash = Options.shared.scroll.dash
        let originalToggle = Options.shared.scroll.toggle
        let originalBlock = Options.shared.scroll.block
        // 配置所有热键为同一 code
        Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 80)
        Options.shared.scroll.toggle = ScrollHotkey(type: .mouse, code: 80)
        Options.shared.scroll.block = ScrollHotkey(type: .mouse, code: 80)
        defer {
            Options.shared.scroll.dash = originalDash
            Options.shared.scroll.toggle = originalToggle
            Options.shared.scroll.block = originalBlock
        }

        let downResult = ScrollCore.shared.handleScrollHotkey(code: 80, isDown: true)
        XCTAssertTrue(downResult)
        XCTAssertTrue(ScrollCore.shared.dashScroll)
        XCTAssertTrue(ScrollCore.shared.toggleScroll)
        XCTAssertTrue(ScrollCore.shared.blockSmooth)

        let upResult = ScrollCore.shared.handleScrollHotkey(code: 80, isDown: false)
        XCTAssertTrue(upResult)
        XCTAssertFalse(ScrollCore.shared.dashScroll)
        XCTAssertFalse(ScrollCore.shared.toggleScroll)
        XCTAssertFalse(ScrollCore.shared.blockSmooth)
    }

    // MARK: - CGEventTap 修饰键热键: 左右两侧均可触发 (#840)

    /// 设备相关的左右修饰键位 (IOKit NX_DEVICE*KEYMASK), 真实 flagsChanged 事件会携带
    private static let deviceRightShiftMask: UInt64 = 0x04
    private static let deviceLeftShiftMask: UInt64 = 0x02
    private static let deviceRightCommandMask: UInt64 = 0x10
    private static let deviceRightAlternateMask: UInt64 = 0x40
    private static let deviceRightControlMask: UInt64 = 0x2000

    private func sendFlagsChanged(keyCode: UInt16, flags: UInt64) throws {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) else {
            throw XCTSkip("CGEvent construction failed on this environment")
        }
        event.type = .flagsChanged
        event.flags = CGEventFlags(rawValue: flags)
        _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, .flagsChanged, event, nil)
    }

    private func sendKeyEvent(keyCode: UInt16, isDown: Bool, flags: UInt64 = 0) throws {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: isDown) else {
            throw XCTSkip("CGEvent construction failed on this environment")
        }
        event.flags = CGEventFlags(rawValue: flags)
        let type: CGEventType = isDown ? .keyDown : .keyUp
        _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, type, event, nil)
    }

    private func sendOtherMouseEvent(button: Int64, isDown: Bool) throws {
        let type: CGEventType = isDown ? .otherMouseDown : .otherMouseUp
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: .zero,
            mouseButton: .center
        ) else {
            throw XCTSkip("CGEvent construction failed on this environment")
        }
        event.setIntegerValueField(.mouseEventButtonNumber, value: button)
        _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, type, event, nil)
    }

    private func makeScrollEvent(flags: CGEventFlags = []) throws -> CGEvent {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: -1,
            wheel2: 0,
            wheel3: 0
        ) else {
            throw XCTSkip("CGEvent scroll construction failed on this environment")
        }
        event.flags = flags
        return event
    }

    /// 使用左侧修饰键作为 dash/toggle/block 热键 (与默认配置一致), 并清空按钮绑定避免 defer 分支
    private func withLeftModifierHotkeys(_ body: () throws -> Void) rethrows {
        let originalDash = Options.shared.scroll.dash
        let originalToggle = Options.shared.scroll.toggle
        let originalBlock = Options.shared.scroll.block
        let originalBindings = Options.shared.buttons.binding
        let originalApplication = ScrollCore.shared.application
        Options.shared.scroll.dash = ScrollHotkey(type: .keyboard, code: KeyCode.optionL)
        Options.shared.scroll.toggle = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL)
        Options.shared.scroll.block = ScrollHotkey(type: .keyboard, code: KeyCode.commandL)
        Options.shared.buttons.binding = []
        ButtonUtils.shared.invalidateCache()
        ScrollCore.shared.application = nil
        defer {
            Options.shared.scroll.dash = originalDash
            Options.shared.scroll.toggle = originalToggle
            Options.shared.scroll.block = originalBlock
            Options.shared.buttons.binding = originalBindings
            ButtonUtils.shared.invalidateCache()
            ScrollCore.shared.application = originalApplication
        }
        try body()
    }

    func testEventTap_rightShift_triggersLeftShiftToggleHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.shiftR, flags: CGEventFlags.maskShift.rawValue | Self.deviceRightShiftMask)
            XCTAssertTrue(ScrollCore.shared.toggleScroll, "right Shift down should activate toggle")

            try sendFlagsChanged(keyCode: KeyCode.shiftR, flags: 0)
            XCTAssertFalse(ScrollCore.shared.toggleScroll, "right Shift up should release toggle")
        }
    }

    func testEventTap_rightCommand_triggersLeftCommandBlockHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.commandR, flags: CGEventFlags.maskCommand.rawValue | Self.deviceRightCommandMask)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "right Command down should activate block")
            XCTAssertFalse(ScrollCore.shared.toggleScroll, "right Command must not activate the Shift toggle")

            try sendFlagsChanged(keyCode: KeyCode.commandR, flags: 0)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
        }
    }

    func testEventTap_rightOption_triggersLeftOptionDashHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.optionR, flags: CGEventFlags.maskAlternate.rawValue | Self.deviceRightAlternateMask)
            XCTAssertTrue(ScrollCore.shared.dashScroll, "right Option down should activate dash")
            XCTAssertEqual(ScrollCore.shared.dashAmplification, 5.0)

            try sendFlagsChanged(keyCode: KeyCode.optionR, flags: 0)
            XCTAssertFalse(ScrollCore.shared.dashScroll)
            XCTAssertEqual(ScrollCore.shared.dashAmplification, 1.0)
        }
    }

    func testEventTap_rightControlAndFn_triggerLeftSideToggleHotkey() throws {
        let cases: [(name: String, left: UInt16, right: UInt16, flags: UInt64)] = [
            ("Control", KeyCode.controlL, KeyCode.controlR, CGEventFlags.maskControl.rawValue | Self.deviceRightControlMask),
            ("Fn", KeyCode.fnL, KeyCode.fnR, CGEventFlags.maskSecondaryFn.rawValue),
        ]
        try withLeftModifierHotkeys {
            for c in cases {
                Options.shared.scroll.toggle = ScrollHotkey(type: .keyboard, code: c.left)

                try sendFlagsChanged(keyCode: c.right, flags: c.flags)
                XCTAssertTrue(ScrollCore.shared.toggleScroll, "right \(c.name) down should activate a left \(c.name) toggle")

                try sendFlagsChanged(keyCode: c.right, flags: 0)
                XCTAssertFalse(ScrollCore.shared.toggleScroll, "right \(c.name) up should release toggle")
            }
        }
    }

    func testEventTap_releasingOneShiftWhileOtherHeld_keepsToggleActive() throws {
        try withLeftModifierHotkeys {
            let shift = CGEventFlags.maskShift.rawValue
            try sendFlagsChanged(keyCode: KeyCode.shiftL, flags: shift | Self.deviceLeftShiftMask)
            try sendFlagsChanged(keyCode: KeyCode.shiftR, flags: shift | Self.deviceLeftShiftMask | Self.deviceRightShiftMask)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)

            // 松开右 Shift, 左 Shift 仍按住
            try sendFlagsChanged(keyCode: KeyCode.shiftR, flags: shift | Self.deviceLeftShiftMask)
            XCTAssertTrue(ScrollCore.shared.toggleScroll, "toggle should stay active while left Shift is still held")

            try sendFlagsChanged(keyCode: KeyCode.shiftL, flags: 0)
            XCTAssertFalse(ScrollCore.shared.toggleScroll)
        }
    }

    // MARK: - 防热键锁死回归 (#978 / #850 / #453)

    func testEventTap_syntheticFlagsChangedWithZeroKeyCode_releasesLatchedBlockHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            // Synthetic shortcut reset often clears flags with keyCode == 0.
            try sendFlagsChanged(keyCode: 0, flags: 0)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
            XCTAssertFalse(ScrollCore.shared.blockKeyHeld)
        }
    }

    func testEventTap_unrelatedModifierFlagsChangedClearingCommand_releasesLatchedBlockHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            // Voice-input Fn release carrying cleared flags must also clear latched Command.
            try sendFlagsChanged(keyCode: KeyCode.fnL, flags: 0)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
        }
    }

    func testEventTap_modifierReleasedAsKeyUp_clearsLatchedBlockHotkey() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            try sendKeyEvent(keyCode: KeyCode.commandL, isDown: false, flags: 0)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
        }
    }

    func testScrollReconciliation_healsDroppedModifierReleaseOnNextScroll() throws {
        try withLeftModifierHotkeys {
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            try sendFlagsChanged(keyCode: KeyCode.optionL, flags: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue)
            try sendFlagsChanged(keyCode: KeyCode.shiftL, flags: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)
            XCTAssertTrue(ScrollCore.shared.dashScroll)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)

            // No release flagsChanged arrives (e.g. swallowed upstream or during Secure Input).
            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
            XCTAssertFalse(ScrollCore.shared.dashScroll)
            XCTAssertEqual(ScrollCore.shared.dashAmplification, 1.0)
            XCTAssertFalse(ScrollCore.shared.toggleScroll)

            // Scroll carrying Command activates block even if flagsChanged down was missed.
            let commandScroll = try makeScrollEvent(flags: .maskCommand)
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: nil)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)
            XCTAssertFalse(ScrollCore.shared.dashScroll)
            XCTAssertFalse(ScrollCore.shared.toggleScroll)

            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
        }
    }

    func testHandleScroll_healsDroppedCommandReleaseOnVeryFirstScrollTick() throws {
        try withLeftModifierHotkeys {
            let originalSmooth = Options.shared.scroll.smooth
            let originalSmoothVertical = Options.shared.scroll.smoothVertical
            let originalAllowlist = Options.shared.application.allowlist
            let originalTrackpadCount = ScrollEvent.isTrackpadCallCount
            let originalTrackpadCache = ScrollEvent.isTrackpadCallCache
            Options.shared.scroll.smooth = true
            Options.shared.scroll.smoothVertical = true
            Options.shared.application.allowlist = false
            defer {
                ScrollPoster.shared.stop()
                Options.shared.scroll.smooth = originalSmooth
                Options.shared.scroll.smoothVertical = originalSmoothVertical
                Options.shared.application.allowlist = originalAllowlist
                ScrollEvent.isTrackpadCallCount = originalTrackpadCount
                ScrollEvent.isTrackpadCallCache = originalTrackpadCache
            }

            // Simulate third-party tool latching Command without delivering a release flagsChanged.
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            // First standard mouse scroll without Command must heal and enter smooth pipeline (return nil).
            ScrollEvent.isTrackpadCallCount = ScrollEvent.isTrackpadCallSamplingRate - 1
            let cleanScroll = try makeScrollEvent(flags: [])
            let firstResult = ScrollCore.shared.handleScroll(cleanScroll, route: .standard)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
            if ScrollPoster.shared.isAvailable {
                XCTAssertNil(firstResult, "first mouse scroll after dropped Command release should be smoothed")
            }

            // Holding Command on a standard mouse scroll must bypass smoothing (return passthrough event).
            ScrollEvent.isTrackpadCallCount = ScrollEvent.isTrackpadCallSamplingRate - 1
            let commandScroll = try makeScrollEvent(flags: .maskCommand)
            let blockedResult = ScrollCore.shared.handleScroll(commandScroll, route: .standard)
            XCTAssertNotNil(blockedResult, "mouse scroll with Command held should bypass smooth pipeline")
            XCTAssertTrue(ScrollCore.shared.blockSmooth)
        }
    }

    func testHandleScroll_passthroughOtherAppDoesNotFlipPreviousAppPosterShifting() throws {
        try withLeftModifierHotkeys {
            let appA = Application(path: "/Applications/TestPosterShiftA.app")
            appA.inherit = false
            appA.scroll.smooth = true
            appA.scroll.toggle = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL)

            let appB = Application(path: "/Applications/TestPosterShiftB.app")
            appB.inherit = false
            appB.scroll.smooth = false
            appB.scroll.toggle = nil

            defer {
                ScrollPoster.shared.updateShifting(enable: false)
            }

            ScrollCore.shared.application = appA
            try sendFlagsChanged(keyCode: KeyCode.shiftL, flags: CGEventFlags.maskShift.rawValue)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)
            XCTAssertEqual(ScrollPoster.shared.shift(with: (y: 10.0, x: 0.0)).x, 10.0)

            // Reconciling a different non-smoothed app with syncPosterShifting == false must not flip
            // App A's in-flight ScrollPoster shifting axis.
            let shiftScroll = try makeScrollEvent(flags: .maskShift)
            ScrollCore.shared.reconcileHotkeyStatesForScroll(
                event: shiftScroll,
                application: appB,
                syncPosterShifting: false
            )
            XCTAssertFalse(ScrollCore.shared.toggleScroll, "App B itself has toggle == nil")
            XCTAssertEqual(
                ScrollPoster.shared.shift(with: (y: 10.0, x: 0.0)).x,
                10.0,
                "App A's in-flight ScrollPoster shifting should stay horizontal until App B takes over or Shift releases"
            )
        }
    }

    func testScrollReconciliation_ignoresMosVirtualOnlyModifierButHonorsPhysicalModifier() throws {
        try withLeftModifierHotkeys {
            // Simulate ShortcutExecutor.executeCustom posting a Mos-tagged synthetic Command flagsChanged.
            guard let syntheticCmd = CGEvent(keyboardEventSource: nil, virtualKey: KeyCode.commandL, keyDown: true) else {
                throw XCTSkip("CGEvent construction failed on this environment")
            }
            syntheticCmd.type = .flagsChanged
            syntheticCmd.flags = .maskCommand
            syntheticCmd.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
            _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, .flagsChanged, syntheticCmd, nil)

            let commandScroll = try makeScrollEvent(flags: .maskCommand)
            ScrollCore.shared.activeVirtualModifierFlagsProvider = { CGEventFlags.maskCommand.rawValue }
            let virtualModifiers = ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "Mos synthetic virtual Command should not trigger scroll block")
            XCTAssertFalse(PinchGesture.matchesModifiers(virtualModifiers), "A virtual-only Command must not start a pinch")

            // Physical Command (untagged) pressed alongside virtual Command must still activate block.
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            let physicalModifiers = ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: nil)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "physical Command held alongside virtual Command should trigger scroll block")
            XCTAssertTrue(PinchGesture.matchesModifiers(physicalModifiers), "Physical Command should still start a pinch")
        }
    }

    func testScrollReconciliation_preservesDeferralWhenModifierMatchesMosScrollButtonBinding() throws {
        try withLeftModifierHotkeys {
            let trigger = RecordedEvent(
                type: .keyboard,
                code: KeyCode.commandL,
                modifiers: UInt(CGEventFlags.maskCommand.rawValue),
                displayComponents: ["⌘"],
                deviceFilter: nil
            )
            let binding = ButtonBinding(triggerEvent: trigger, systemShortcutName: "mosScrollDash", isEnabled: true)
            Options.shared.buttons.binding = [binding]
            ButtonUtils.shared.invalidateCache()

            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "deferred Command press should not activate legacy block")

            let commandScroll = try makeScrollEvent(flags: .maskCommand)
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "scroll reconciliation must keep deferred Command suppressed until release")

            // Once Command clears on scroll, deferral resets cleanly.
            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)
            Options.shared.buttons.binding = []
            ButtonUtils.shared.invalidateCache()

            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: nil)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "Command block should work again after deferred press ends")
        }
    }

    func testEventTap_tapDisabledClearsCGHoldsWithoutDisturbingHIDOrMosScrollActions() throws {
        try withLeftModifierHotkeys {
            Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 50)
            defer {
                ScrollCore.shared.handleScrollHotkey(code: 50, isDown: false)
                ScrollCore.shared.handleMosScrollAction(role: .toggle, isDown: false)
            }

            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.handleScrollHotkey(code: 50, isDown: true))
            ScrollCore.shared.handleMosScrollAction(role: .toggle, isDown: true)

            XCTAssertTrue(ScrollCore.shared.blockSmooth)
            XCTAssertTrue(ScrollCore.shared.dashScroll)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)

            guard let dummyEvent = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                throw XCTSkip("CGEvent construction failed on this environment")
            }
            _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, .tapDisabledByTimeout, dummyEvent, nil)

            XCTAssertFalse(ScrollCore.shared.blockSmooth, "CG block hold should clear on tapDisabledByTimeout")
            XCTAssertTrue(ScrollCore.shared.dashScroll, "HID++ dash hold should remain active across CG tap disable")
            XCTAssertTrue(ScrollCore.shared.toggleScroll, "Mos scroll action toggle should remain active across CG tap disable")

            // Re-latch block and verify tapDisabledByUserInput behaves identically.
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)
            _ = ScrollCore.shared.hotkeyEventCallBack(CGEventTapProxy(bitPattern: 1)!, .tapDisabledByUserInput, dummyEvent, nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
            XCTAssertTrue(ScrollCore.shared.dashScroll)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)
        }
    }

    func testScrollReconciliation_preservesMosScrollActionAndHIDHold() throws {
        try withLeftModifierHotkeys {
            Options.shared.scroll.dash = ScrollHotkey(type: .mouse, code: 50)
            defer {
                ScrollCore.shared.handleScrollHotkey(code: 50, isDown: false)
                ScrollCore.shared.handleMosScrollAction(role: .block, isDown: false)
            }

            XCTAssertTrue(ScrollCore.shared.handleScrollHotkey(code: 50, isDown: true))
            ScrollCore.shared.handleMosScrollAction(role: .block, isDown: true)

            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)

            XCTAssertTrue(ScrollCore.shared.dashScroll, "HID++ mouse hotkey should not be cleared by modifier/CG reconciliation")
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "Mos scroll block action should remain active when Command is not pressed")
        }
    }

    func testScrollReconciliation_releasesStuckCGMouseHotkeyWhenPhysicalButtonIsUp() throws {
        try withLeftModifierHotkeys {
            Options.shared.scroll.block = ScrollHotkey(type: .mouse, code: 3)
            try sendOtherMouseEvent(button: 3, isDown: true)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.pressedMouseButtonsProvider = { 1 << 3 }
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "CG mouse hotkey stays active while physical button is pressed")

            ScrollCore.shared.pressedMouseButtonsProvider = { 0 }
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: nil)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "CG mouse hotkey clears once physical button is released")
        }
    }

    func testScrollReconciliation_releasesStuckNonModifierKeyWhenSameHotkeyUsedAcrossApps() throws {
        try withLeftModifierHotkeys {
            let appA = Application(path: "/Applications/TestSpaceA.app")
            appA.inherit = false
            appA.scroll.block = ScrollHotkey(type: .keyboard, code: 49) // Space
            let appB = Application(path: "/Applications/TestSpaceB.app")
            appB.inherit = false
            appB.scroll.block = ScrollHotkey(type: .keyboard, code: 49) // Space

            Options.shared.scroll.block = ScrollHotkey(type: .keyboard, code: 49)
            ScrollCore.shared.application = appA
            try sendKeyEvent(keyCode: 49, isDown: true)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            // Key still physically held while scrolling in appB stays blocked.
            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.keyStateProvider = { $0 == 49 }
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: appB)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            // Dropped keyUp: OS key state reports released -> scrolling in appB heals blockSmooth.
            ScrollCore.shared.keyStateProvider = { _ in false }
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: appB)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)
        }
    }

    func testCrossAppSwitch_preservesContinuousMouseHoldAcrossA_B_A_andReleasesTrackedKey() throws {
        try withLeftModifierHotkeys {
            let appWithMouseBlock = Application(path: "/Applications/TestMouseBlockA.app")
            appWithMouseBlock.inherit = false
            appWithMouseBlock.scroll.block = ScrollHotkey(type: .mouse, code: 3)

            let appWithoutBlock = Application(path: "/Applications/TestNoBlockB.app")
            appWithoutBlock.inherit = false
            appWithoutBlock.scroll.block = nil

            // 1. Hold mouse button 3 across A -> B -> A without releasing.
            ScrollCore.shared.application = appWithMouseBlock
            ScrollCore.shared.pressedMouseButtonsProvider = { 1 << 3 }
            try sendOtherMouseEvent(button: 3, isDown: true)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            let cleanScroll = try makeScrollEvent(flags: [])
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: appWithMouseBlock)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "app A should be blocked while button 3 is held")

            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: appWithoutBlock)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "app B with block == nil should not be blocked")

            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: cleanScroll, application: appWithMouseBlock)
            XCTAssertTrue(ScrollCore.shared.blockSmooth, "returning to app A while still holding button 3 should restore block")

            try sendOtherMouseEvent(button: 3, isDown: false)
            XCTAssertFalse(ScrollCore.shared.blockSmooth)

            // 2. Non-modifier key pressed in global app, released after switching to app with block == nil.
            Options.shared.scroll.block = ScrollHotkey(type: .keyboard, code: 49) // Space
            ScrollCore.shared.application = nil
            try sendKeyEvent(keyCode: 49, isDown: true)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            ScrollCore.shared.application = appWithoutBlock
            try sendKeyEvent(keyCode: 49, isDown: false)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "tracked non-modifier keyUp should release regardless of current app config")

            // 3. Modifier pressed in global app, scrolling over app with block == nil clears block.
            Options.shared.scroll.block = ScrollHotkey(type: .keyboard, code: KeyCode.commandL)
            ScrollCore.shared.application = nil
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            let commandScroll = try makeScrollEvent(flags: .maskCommand)
            ScrollCore.shared.reconcileHotkeyStatesForScroll(event: commandScroll, application: appWithoutBlock)
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "app with block == nil must not remain blocked")
        }
    }

    func testOptionsObserver_replacingAndDeletingAppExceptionUpdatesCachedTargetAndActiveState() throws {
        try withLeftModifierHotkeys {
            ScrollCore.shared.installOptionsObserverIfNeeded()

            guard let currentPath = NSRunningApplication.current.bundleURL?.path
                    ?? NSRunningApplication.current.executableURL?.path else {
                throw XCTSkip("Current test host running application has no bundle or executable path")
            }

            let originalSmooth = Options.shared.scroll.smooth
            let originalTrackpadCount = ScrollEvent.isTrackpadCallCount
            let originalTrackpadCache = ScrollEvent.isTrackpadCallCache
            let existingAppForPath = Options.shared.application.applications.get(by: currentPath)

            let exceptionApp = Application(path: currentPath)
            exceptionApp.inherit = false
            exceptionApp.scroll.smooth = false
            exceptionApp.scroll.toggle = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL)
            Options.shared.scroll.toggle = nil
            Options.shared.application.applications.remove(from: currentPath)
            Options.shared.application.applications.append(exceptionApp)
            defer {
                ScrollPoster.shared.stop()
                Options.shared.application.applications.remove(from: currentPath)
                if let existing = existingAppForPath {
                    Options.shared.application.applications.append(existing)
                }
                Options.shared.scroll.smooth = originalSmooth
                ScrollEvent.isTrackpadCallCount = originalTrackpadCount
                ScrollEvent.isTrackpadCallCache = originalTrackpadCache
            }

            // Populate ScrollCore's cached running-application target via real handleScroll path.
            ScrollEvent.isTrackpadCallCount = ScrollEvent.isTrackpadCallSamplingRate - 1
            let targetScroll = try makeScrollEvent(flags: .maskShift)
            targetScroll.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(ProcessInfo.processInfo.processIdentifier))
            _ = ScrollCore.shared.handleScroll(targetScroll, route: .standard)
            XCTAssertTrue(ScrollCore.shared.application === exceptionApp)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)

            // 1. Replacing the exception at the same path must rebind `application` to the new instance.
            let replacementApp = Application(path: currentPath)
            replacementApp.inherit = false
            replacementApp.scroll.smooth = false
            replacementApp.scroll.toggle = nil
            _ = Options.shared.application.applications.set(by: currentPath, of: replacementApp)
            XCTAssertTrue(ScrollCore.shared.application === replacementApp, "same-path replacement should rebind cached target application")
            XCTAssertFalse(ScrollCore.shared.toggleScroll, "replacement app with toggle == nil should immediately clear toggleScroll")

            // 2. Restore toggle on replacement, then delete exception to verify fallback to global toggle (nil).
            replacementApp.scroll.toggle = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL)
            XCTAssertTrue(ScrollCore.shared.toggleScroll)
            Options.shared.application.applications.remove(from: currentPath)
            XCTAssertNil(ScrollCore.shared.application, "deleted exception app should no longer stay cached")
            XCTAssertFalse(ScrollCore.shared.toggleScroll, "deleting app exception with global toggle == nil should immediately clear toggleScroll")

            // 3. Clearing global block hotkey via Options immediately clears latched blockSmooth.
            ScrollCore.shared.application = nil
            try sendFlagsChanged(keyCode: KeyCode.commandL, flags: CGEventFlags.maskCommand.rawValue)
            XCTAssertTrue(ScrollCore.shared.blockSmooth)

            Options.shared.scroll.block = nil
            XCTAssertFalse(ScrollCore.shared.blockSmooth, "clearing global block hotkey should immediately release blockSmooth")
        }
    }
}
