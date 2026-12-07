//
//  ShortcutExecutor.swift
//  Mos
//  系统快捷键执行器 - 发送快捷键事件
//  Created by Claude on 2025/8/10.
//  Copyright © 2025年 Caldis. All rights reserved.
//

import Cocoa
import IOKit.hidsystem

enum MouseButtonActionKind {
    case left
    case right
    case middle
    case back
    case forward

    init?(shortcutIdentifier: String) {
        switch shortcutIdentifier {
        case "mouseLeftClick":
            self = .left
        case "mouseRightClick":
            self = .right
        case "mouseMiddleClick":
            self = .middle
        case "mouseBackClick":
            self = .back
        case "mouseForwardClick":
            self = .forward
        default:
            return nil
        }
    }

    init?(buttonNumber: UInt16) {
        switch buttonNumber {
        case 0:
            self = .left
        case 1:
            self = .right
        case 2:
            self = .middle
        case 3:
            self = .back
        case 4:
            self = .forward
        default:
            return nil
        }
    }
}

enum MosScrollActionKind {
    case dash
    case toggle
    case block

    init?(shortcutIdentifier: String) {
        switch shortcutIdentifier {
        case "mosScrollDash":
            self = .dash
        case "mosScrollToggle":
            self = .toggle
        case "mosScrollBlock":
            self = .block
        default:
            return nil
        }
    }

    var role: ScrollRole {
        switch self {
        case .dash:
            return .dash
        case .toggle:
            return .toggle
        case .block:
            return .block
        }
    }
}

enum ResolvedAction {
    case customKey(code: UInt16, modifiers: UInt64)
    case customMouseButton(buttonNumber: UInt16, modifiers: UInt64)
    case mouseButton(kind: MouseButtonActionKind)
    case mosScroll(role: ScrollRole)
    case mediaKey(keyType: Int32)
    case systemShortcut(identifier: String)
    case logiAction(identifier: String)
    case openTarget(payload: OpenTargetPayload)

    var executionMode: ActionExecutionMode {
        switch self {
        case .customKey, .customMouseButton, .mouseButton, .mosScroll:
            return .stateful
        case .mediaKey, .logiAction, .openTarget:
            return .trigger
        case .systemShortcut(let identifier):
            return SystemShortcut.getShortcut(named: identifier)?.executionMode ?? .trigger
        }
    }
}


struct ActionExecutionResult {
    let mouseSessionID: UUID?

    static let none = ActionExecutionResult(mouseSessionID: nil)
}

struct MouseTapReplayContext {
    let buttonNumber: Int64
    let location: CGPoint?
    let modifiers: CGEventFlags
}

class ShortcutExecutor {

    // 单例
    static let shared = ShortcutExecutor()
    init() {
        NSLog("Module initialized: ShortcutExecutor")
    }

    /// Mos 滚动动作端口 (启动期注入 ScrollCore.shared)。weak: 端口为永生单例, 避免强引用环。
    weak var scrollActionPort: ScrollActionPort?

    /// 修饰键 provider (启动期注入 InputProcessor.shared)。weak: provider 为永生单例。
    weak var modifierFlagsProvider: ModifierFlagsProviding?

    private var testingMouseEventObserver: ((CGEvent) -> Void)?
    #if DEBUG
    var testingKeyboardEventObserver: ((CGEvent) -> Void)?
    var testingMediaKeyObserver: ((Int32) -> Void)?
    #endif

    /// 快速识别 Mos Scroll 三个 stateful 动作, 供事件热路径避免完整 action 解析。
    static func isMosScrollActionIdentifier(_ shortcutName: String) -> Bool {
        MosScrollActionKind(shortcutIdentifier: shortcutName) != nil
    }

    // MARK: - 执行快捷键 (统一接口)

    /// 执行快捷键 (底层接口, 使用原始flags)
    /// - Parameters:
    ///   - code: 虚拟键码
    ///   - flags: 修饰键flags (UInt64原始值)
    ///   - preserveFlagsOnKeyUp: KeyUp 时是否保留修饰键 flags (默认 false)
    func execute(code: CGKeyCode, flags: UInt64, preserveFlagsOnKeyUp: Bool = false) {
        // 创建事件源
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return
        }

        // 发送按键按下事件
        if let keyDown = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) {
            keyDown.flags = CGEventFlags(rawValue: flags)
            postKeyboardEvent(keyDown)
        }

        // 发送按键抬起事件
        if let keyUp = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
            if preserveFlagsOnKeyUp {
                keyUp.flags = CGEventFlags(rawValue: flags)
            }
            postKeyboardEvent(keyUp)
        }
    }

    private func postKeyboardEvent(_ event: CGEvent) {
        #if DEBUG
        if let testingKeyboardEventObserver {
            testingKeyboardEventObserver(event)
            return
        }
        #endif
        event.post(tap: .cghidEventTap)
    }

    /// 执行系统快捷键 (从SystemShortcut.Shortcut对象)
    /// - Parameter shortcut: SystemShortcut.Shortcut对象
    func execute(_ shortcut: SystemShortcut.Shortcut) {
        execute(code: shortcut.code, flags: UInt64(shortcut.modifiers.rawValue), preserveFlagsOnKeyUp: shortcut.preserveFlagsOnKeyUp)
    }

    /// 执行系统快捷键 (从名称解析, 支持动态读取系统配置)
    /// - Parameters:
    ///   - shortcutName: 快捷键名称
    ///   - phase: 事件阶段 (down/up), 默认 .down
    ///   - binding: 可选的 ButtonBinding (用于访问预解析的 custom cache)
    func execute(named shortcutName: String, phase: InputPhase = .down, binding: ButtonBinding? = nil, inputModifiers: CGEventFlags? = nil) {
        guard let action = resolveAction(named: shortcutName, binding: binding) else { return }
        _ = execute(action: action, phase: phase, inputModifiers: inputModifiers)
    }

    @discardableResult
    func execute(
        action: ResolvedAction,
        phase: InputPhase,
        mouseSessionID: UUID? = nil,
        inputModifiers: CGEventFlags? = nil
    ) -> ActionExecutionResult {
        switch action {
        case .customKey(let code, let modifiers):
            executeCustom(code: code, modifiers: modifiers, phase: phase)
            return .none
        case .customMouseButton(let buttonNumber, let modifiers):
            return ActionExecutionResult(
                mouseSessionID: executeCustomMouseButton(
                    buttonNumber: buttonNumber,
                    modifiers: modifiers,
                    phase: phase,
                    mouseSessionID: mouseSessionID
                )
            )
        case .mouseButton(let kind):
            return ActionExecutionResult(
                mouseSessionID: executeMouseButton(
                    kind,
                    phase: phase,
                    mouseSessionID: mouseSessionID,
                    inputModifiers: inputModifiers
                )
            )
        case .mosScroll(let role):
            scrollActionPort?.handleMosScrollAction(role: role, isDown: phase == .down)
            return .none
        case .mediaKey(let keyType):
            guard phase == .down else { return .none }
            postMediaKey(keyType)
            return .none
        case .logiAction(let identifier):
            guard phase == .down else { return .none }
            executeLogiAction(identifier)
            return .none
        case .openTarget(let payload):
            guard phase == .down else { return .none }
            executeOpenTarget(payload)
            return .none
        case .systemShortcut(let identifier):
            guard phase == .down else { return .none }
            executeResolvedSystemShortcut(named: identifier)
            return .none
        }
    }

    func resolveAction(named shortcutName: String, binding: ButtonBinding? = nil) -> ResolvedAction? {
        // 优先: 结构化 payload (在 cachedCustomCode 之前判定, 避免命名冲突)
        if let payload = binding?.openTarget,
           shortcutName == ButtonBinding.openTargetSentinel {
            return .openTarget(payload: payload)
        }
        if let code = binding?.cachedCustomCode {
            let modifiers = binding?.cachedCustomModifiers ?? 0
            switch binding?.cachedCustomType ?? .keyboard {
            case .keyboard:
                return .customKey(code: code, modifiers: modifiers)
            case .mouse:
                if let kind = MouseButtonActionKind(buttonNumber: code), modifiers == 0 {
                    return .mouseButton(kind: kind)
                }
                if let nativeCode = LogiStandardMouseButtonAlias.nativeButtonCode(forMosCode: code),
                   let kind = MouseButtonActionKind(buttonNumber: nativeCode),
                   modifiers == 0 {
                    return .mouseButton(kind: kind)
                }
                return .customMouseButton(buttonNumber: code, modifiers: modifiers)
            }
        }
        if let code = SystemShortcut.predefinedModifierCode(for: shortcutName) {
            return .customKey(code: code, modifiers: 0)
        }
        if let kind = MouseButtonActionKind(shortcutIdentifier: shortcutName) {
            return .mouseButton(kind: kind)
        }
        if let scrollAction = MosScrollActionKind(shortcutIdentifier: shortcutName) {
            return .mosScroll(role: scrollAction.role)
        }
        if let keyType = Self.mediaKeyTypes[shortcutName] {
            return .mediaKey(keyType: keyType)
        }
        if shortcutName.hasPrefix("logi") {
            return .logiAction(identifier: shortcutName)
        }
        guard !shortcutName.isEmpty else { return nil }
        return .systemShortcut(identifier: shortcutName)
    }

    // MARK: - Media Keys

    /// Next / Previous use FAST / REWIND, the codes Apple keyboards send; a tap skips a track.
    private static let mediaKeyTypes: [String: Int32] = [
        SystemShortcut.mediaPlayPause.identifier: NX_KEYTYPE_PLAY,
        SystemShortcut.mediaPreviousTrack.identifier: NX_KEYTYPE_REWIND,
        SystemShortcut.mediaNextTrack.identifier: NX_KEYTYPE_FAST,
        SystemShortcut.volumeUp.identifier: NX_KEYTYPE_SOUND_UP,
        SystemShortcut.volumeDown.identifier: NX_KEYTYPE_SOUND_DOWN,
    ]

    /// Posts a system media key, like pressing it on the keyboard (volume shows the system HUD).
    private func postMediaKey(_ keyType: Int32) {
        #if DEBUG
        if let testingMediaKeyObserver {
            testingMediaKeyObserver(keyType)
            return
        }
        #endif
        postMediaKeyEvent(keyType, isDown: true)
        // macOS drops a down/up pair posted in the same run loop turn (found in PR #1059), so delay the up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.postMediaKeyEvent(keyType, isDown: false)
        }
    }

    private func postMediaKeyEvent(_ keyType: Int32, isDown: Bool) {
        let state = isDown ? 0xA : 0xB
        NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
            data1: (Int(keyType) << 16) | (state << 8),
            data2: -1
        )?.cgEvent?.post(tap: .cghidEventTap)
    }

    private func executeResolvedSystemShortcut(named shortcutName: String) {
        // 优先使用系统实际配置 (对于Mission Control相关快捷键)
        if let resolved = SystemShortcut.resolveSystemShortcut(shortcutName) {
            execute(code: resolved.code, flags: resolved.modifiers)
            return
        }

        // Fallback到内置快捷键定义
        guard let shortcut = SystemShortcut.getShortcut(named: shortcutName) else {
            return
        }

        execute(shortcut)
    }

    // MARK: - Custom Binding Execution

    /// 执行自定义绑定 (1:1 down/up 映射)
    private func executeCustom(code: UInt16, modifiers: UInt64, phase: InputPhase) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let isModifierKey = KeyCode.modifierKeys.contains(code)

        if isModifierKey {
            // 修饰键: 使用 flagsChanged 事件类型
            guard let event = CGEvent(source: source) else { return }
            event.type = .flagsChanged
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(code))
            if phase == .down {
                // 按下: 设置所有修饰键 flags (自身 + 附加修饰键)
                let keyMask = KeyCode.getKeyMask(code)
                event.flags = CGEventFlags(rawValue: modifiers | keyMask.rawValue)
            } else {
                // 松开: 清除所有 flags (释放全部修饰键)
                event.flags = CGEventFlags(rawValue: 0)
            }
            // 标记为 Mos 合成事件, 避免被 ScrollCore/ButtonCore/KeyRecorder 误处理
            event.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
            postKeyboardEvent(event)
        } else {
            // 普通键: 使用 keyDown/keyUp
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: phase == .down) else { return }
            event.flags = CGEventFlags(rawValue: modifiers)
            // 标记为 Mos 合成事件
            event.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
            postKeyboardEvent(event)
        }
    }

    private func executeCustomMouseButton(
        buttonNumber: UInt16,
        modifiers: UInt64,
        phase: InputPhase,
        mouseSessionID: UUID?
    ) -> UUID? {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return nil }
        let number = Int64(buttonNumber)
        let spec = mouseEventSpec(buttonNumber: number, phase: phase)
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: spec.type,
            mouseCursorPosition: currentMouseLocationForCGEvent(),
            mouseButton: spec.button
        ) else {
            return nil
        }

        let createdSessionID: UUID?
        if phase == .down {
            createdSessionID = MouseInteractionSessionController.shared.beginSession(target: syntheticTarget(buttonNumber: number))
        } else {
            createdSessionID = nil
            if let mouseSessionID {
                MouseInteractionSessionController.shared.endSession(id: mouseSessionID)
            } else {
                MouseInteractionSessionController.shared.clearAllSessions()
            }
        }

        if let buttonNumber = spec.buttonNumber {
            event.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        event.flags = CGEventFlags(rawValue: modifiers)
        event.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
        notifyOrPostMouseEvent(event)
        return createdSessionID
    }

    // MARK: - Mouse Actions

    /// 执行鼠标按键动作 (1:1 down/up 映射)
    private func executeMouseButton(
        _ kind: MouseButtonActionKind,
        phase: InputPhase,
        mouseSessionID: UUID?,
        inputModifiers: CGEventFlags?
    ) -> UUID? {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return nil }
        let location = NSEvent.mouseLocation
        // 转换坐标: NSEvent 用左下角原点, CGEvent 用左上角原点
        let screenHeight = NSScreen.main?.frame.height ?? 0
        let point = CGPoint(x: location.x, y: screenHeight - location.y)
        let spec = mouseEventSpec(for: kind, phase: phase)
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: spec.type,
            mouseCursorPosition: point,
            mouseButton: spec.button
        ) else {
            return nil
        }

        let createdSessionID: UUID?
        if phase == .down {
            createdSessionID = MouseInteractionSessionController.shared.beginSession(target: syntheticTarget(for: kind))
        } else {
            createdSessionID = nil
            if let mouseSessionID {
                MouseInteractionSessionController.shared.endSession(id: mouseSessionID)
            } else {
                MouseInteractionSessionController.shared.clearAllSessions()
            }
        }

        if let buttonNumber = spec.buttonNumber {
            event.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        event.flags = modifierFlagsProvider?.combinedModifierFlags(physicalModifiers: inputModifiers)
            ?? inputModifiers
            ?? CGEventSource.flagsState(.combinedSessionState)
        event.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
        notifyOrPostMouseEvent(event)
        return createdSessionID
    }

    func setTestingMouseEventObserver(_ observer: @escaping (CGEvent) -> Void = { _ in }) {
        testingMouseEventObserver = observer
    }

    func clearTestingMouseEventObserver() {
        testingMouseEventObserver = nil
    }

    func mouseTapReplayContext(for event: InputEvent) -> MouseTapReplayContext? {
        guard event.type == .mouse,
              let buttonNumber = mouseButtonNumberForTapReplay(event) else {
            return nil
        }
        let location: CGPoint?
        if case .cgEvent(let cgEvent) = event.source {
            location = cgEvent.location
        } else {
            location = nil
        }
        return MouseTapReplayContext(
            buttonNumber: buttonNumber,
            location: location,
            modifiers: event.modifiers
        )
    }

    func replayMouseTap(_ context: MouseTapReplayContext) {
        replayMouseEvent(context, phase: .down)
        replayMouseEvent(context, phase: .up)
    }

    private func syntheticTarget(for kind: MouseButtonActionKind) -> SyntheticMouseTarget {
        switch kind {
        case .left:
            return .left
        case .right:
            return .right
        case .middle:
            return .other(buttonNumber: 2)
        case .back:
            return .other(buttonNumber: 3)
        case .forward:
            return .other(buttonNumber: 4)
        }
    }

    private func syntheticTarget(buttonNumber: Int64) -> SyntheticMouseTarget {
        switch buttonNumber {
        case 0:
            return .left
        case 1:
            return .right
        default:
            return .other(buttonNumber: buttonNumber)
        }
    }

    private func mouseButtonNumberForTapReplay(_ event: InputEvent) -> Int64? {
        switch event.code {
        case 2...20:
            return Int64(event.code)
        case 1003:
            return 0
        case 1004:
            return 1
        case 1005:
            return 2
        case 1006:
            return 3
        case 1007:
            return 4
        default:
            return nil
        }
    }

    private func replayMouseEvent(
        _ context: MouseTapReplayContext,
        phase: InputPhase
    ) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let spec = mouseEventSpec(buttonNumber: context.buttonNumber, phase: phase)
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: spec.type,
            mouseCursorPosition: context.location ?? currentMouseLocationForCGEvent(),
            mouseButton: spec.button
        ) else {
            return
        }

        if let buttonNumber = spec.buttonNumber {
            event.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        // context.modifiers 非可选, provider 未接线时直接退化为它
        event.flags = modifierFlagsProvider?.combinedModifierFlags(physicalModifiers: context.modifiers)
            ?? context.modifiers
        event.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
        notifyOrPostMouseEvent(event)
    }

    private func mouseEventSpec(for kind: MouseButtonActionKind, phase: InputPhase) -> (type: CGEventType, button: CGMouseButton, buttonNumber: Int64?) {
        switch kind {
        case .left:
            return (phase == .down ? .leftMouseDown : .leftMouseUp, .left, nil)
        case .right:
            return (phase == .down ? .rightMouseDown : .rightMouseUp, .right, nil)
        case .middle:
            return (phase == .down ? .otherMouseDown : .otherMouseUp, .center, 2)
        case .back:
            return (phase == .down ? .otherMouseDown : .otherMouseUp, .center, 3)
        case .forward:
            return (phase == .down ? .otherMouseDown : .otherMouseUp, .center, 4)
        }
    }

    private func mouseEventSpec(buttonNumber: Int64, phase: InputPhase) -> (type: CGEventType, button: CGMouseButton, buttonNumber: Int64?) {
        switch buttonNumber {
        case 0:
            return (phase == .down ? .leftMouseDown : .leftMouseUp, .left, nil)
        case 1:
            return (phase == .down ? .rightMouseDown : .rightMouseUp, .right, nil)
        default:
            return (phase == .down ? .otherMouseDown : .otherMouseUp, .center, buttonNumber)
        }
    }

    private func currentMouseLocationForCGEvent() -> CGPoint {
        let location = NSEvent.mouseLocation
        let screenHeight = NSScreen.main?.frame.height ?? 0
        return CGPoint(x: location.x, y: screenHeight - location.y)
    }

    // MARK: - Logi HID++ Actions

    /// 执行 Logitech HID++ 动作
    private func executeLogiAction(_ name: String) {
        switch name {
        case "logiSmartShiftToggle":
            LogiCenter.shared.executeSmartShiftToggle()
        case "logiDPICycleUp":
            LogiCenter.shared.executeDPICycle(direction: .up)
        case "logiDPICycleDown":
            LogiCenter.shared.executeDPICycle(direction: .down)
        default:
            break
        }
    }

    // MARK: - Open Target Actions

    /// 专用串行后台队列, 用于把 OpenTarget 实际执行 (NSWorkspace/Process/FileManager)
    /// 调离 CGEvent tap 回调链.
    private static let openTargetQueue = DispatchQueue(
        label: "com.caldis.Mos.openTarget",
        qos: .userInitiated
    )

    private func executeOpenTarget(_ payload: OpenTargetPayload) {
        // CRITICAL: dispatch to background queue.
        // 调用栈: ButtonCore CGEvent tap → InputProcessor → ShortcutExecutor.execute(action:phase:).
        // CGEvent tap 有严格的回调延迟约束 (默认 1s 超时), 超时后系统会自动禁用 tap, 整个
        // 鼠标事件流断掉. NSWorkspace.openApplication / Process.run() / FileManager 都可能
        // 卡在 LaunchServices RPC、网络盘 stat、fork+exec、文件系统查询上, 同步执行有真实风险.
        Self.openTargetQueue.async { [payload] in
            switch payload.kind {
            case .application: self.launchApplication(payload)
            case .script:      self.runScript(payload)
            case .file:        self.openFile(payload)
            }
        }
    }

    /// 用系统默认 app 打开任意文件 (PNG / PDF / 文本 / etc.).
    /// NSWorkspace.open(_:) 不支持参数, payload.arguments 在此忽略.
    private func openFile(_ payload: OpenTargetPayload) {
        let url = URL(fileURLWithPath: payload.path)
        let fileName = url.lastPathComponent

        guard FileManager.default.fileExists(atPath: url.path) else {
            Toast.show(
                String(format: NSLocalizedString("openTargetFileNotFound", comment: ""), fileName),
                style: .error
            )
            NSLog("OpenTarget: file not found: \(payload.path)")
            return
        }

        if !NSWorkspace.shared.open(url) {
            Toast.show(
                String(format: NSLocalizedString("openTargetFileFailed", comment: ""), fileName),
                style: .error
            )
            NSLog("OpenTarget: NSWorkspace.open returned false for: \(payload.path)")
        }
    }

    private func launchApplication(_ payload: OpenTargetPayload) {
        let workspace = NSWorkspace.shared
        // Bundle ID 优先 (即便 .app 被移动到别的目录也能找到), 其次绝对路径.
        let resolvedURL: URL? = {
            if let bundleID = payload.bundleID,
               let url = workspace.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
            let url = URL(fileURLWithPath: payload.path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }()

        guard let resolvedURL else {
            let appName = (payload.path as NSString).lastPathComponent
            Toast.show(
                String(format: NSLocalizedString("openTargetAppNotFound", comment: ""), appName),
                style: .error
            )
            NSLog("OpenTarget: cannot resolve application path=\(payload.path) bundleID=\(payload.bundleID ?? "-")")
            return
        }

        // 走 NSWorkspace 而不是 Process(/usr/bin/open):
        // - LaunchServices 路径, 目标 App 由 launchd 启动, 拿到 launchd 的干净 env;
        //   不会继承 Mos 自身的 DYLD_*/__XPC_DYLD_* 等调试器注入 env vars.
        // - 这是 OS 层面的隔离, 不依赖 sanitize 黑名单.
        let appArguments = ArgumentSplitter.split(payload.arguments)
        let appName = resolvedURL.deletingPathExtension().lastPathComponent

        if #available(macOS 10.15, *) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true   // 已运行则置前 (不重启)
            configuration.arguments = appArguments
            workspace.openApplication(at: resolvedURL, configuration: configuration) { _, error in
                if let error = error {
                    Toast.show(
                        String(format: NSLocalizedString("openTargetAppLaunchFailed", comment: ""), appName),
                        style: .error
                    )
                    NSLog("OpenTarget: NSWorkspace.openApplication failed: \(error.localizedDescription)")
                }
            }
        } else {
            // macOS 10.13 / 10.14 fallback: legacy launchApplication. 同样走 LaunchServices,
            // 同样隔离 env. Deprecated 但在现代 macOS 上仍然工作.
            var configuration: [NSWorkspace.LaunchConfigurationKey: Any] = [:]
            if !appArguments.isEmpty {
                configuration[.arguments] = appArguments
            }
            do {
                _ = try workspace.launchApplication(
                    at: resolvedURL,
                    options: [.default],
                    configuration: configuration
                )
            } catch {
                Toast.show(
                    String(format: NSLocalizedString("openTargetAppLaunchFailed", comment: ""), appName),
                    style: .error
                )
                NSLog("OpenTarget: launchApplication (legacy) failed: \(error.localizedDescription)")
            }
        }
    }

    /// 在 Mos 自身进程启动后, 立刻 unsetenv 掉污染 keys.
    ///
    /// 必须这么做的原因: 当 Mos Debug 由 Xcode 启动时, env 里带 DYLD_INSERT_LIBRARIES=
    /// .../libViewDebuggerSupport.dylib, 还有 __XPC_DYLD_* 等. 这些 keys 即使通过
    /// NSWorkspace.openApplication (XPC 到 launchservicesd) 启动子 App, 仍会被 macOS
    /// 沿着 XPC 链路传递到 launchservicesd 再到目标 App, 导致依赖 AVKit 的 sealed
    /// system app 加载 libViewDebuggerSupport 时找不到符号, dyld halt → SIGABRT.
    ///
    /// `Process.environment = sanitizedSubprocessEnvironment()` 只能堵 Process 这一条
    /// 路径; XPC 走的是 libxpc 内部读 live env, 必须从源头 unsetenv 才能根治.
    ///
    /// 调用时机: AppDelegate.applicationWillFinishLaunching 最早调一次. dyld 已经在
    /// app 启动时读完 DYLD_*, 之后 unsetenv 不会卸载已加载的 dylib (Xcode 视图调试
    /// 在 Mos 自身进程里继续工作), 但任何之后启动的子进程都拿不到这些 vars 了.
    ///
    /// Release 版本环境里这些 keys 本来就不存在, unsetenv 是 no-op. 安全无副作用.
    static func sanitizeOwnLaunchEnvironment() {
        for key in ProcessInfo.processInfo.environment.keys where shouldStripEnvKey(key) {
            unsetenv(key)
        }
    }

    /// 已 unsetenv 后再读, 返回当前 env 的副本 (供 Process.environment 显式赋值用).
    /// 双重保险: sanitizeOwnLaunchEnvironment 已经清干净源头, 这里再过滤一遍兜底.
    static func sanitizedSubprocessEnvironment() -> [String: String] {
        return filterEnvironment(ProcessInfo.processInfo.environment)
    }

    /// 纯函数: 输入一个 env dict, 输出剥离了污染 keys 的副本. 暴露出来供单测用控制输入验证.
    static func filterEnvironment(_ env: [String: String]) -> [String: String] {
        var out = env
        for key in env.keys where shouldStripEnvKey(key) {
            out.removeValue(forKey: key)
        }
        return out
    }

    private static func shouldStripEnvKey(_ key: String) -> Bool {
        // dyld 注入 / fallback 路径 / 框架路径
        if key.hasPrefix("DYLD_") { return true }
        // Xcode 通过 launchd XPC 传递的 dyld 注入 (会跨 XPC 边界变成子进程的 DYLD_*)
        if key.hasPrefix("__XPC_DYLD_") { return true }
        // Xcode 调试器附加 (LLVM profile / SwiftUI 视图调试 等)
        if key.hasPrefix("__XPC_LLVM_") { return true }
        if key == "SWIFTUI_VIEW_DEBUG" { return true }
        if key.hasPrefix("OS_ACTIVITY_DT_") { return true }
        // 内存分析器
        if key.hasPrefix("MallocStack") { return true }
        if key == "NSZombieEnabled" { return true }
        if key == "NSDeallocateZombies" { return true }
        // Sanitizer ABI shim
        if key.hasPrefix("LSAN_") || key.hasPrefix("ASAN_") || key.hasPrefix("TSAN_") || key.hasPrefix("UBSAN_") { return true }
        return false
    }

    private func runScript(_ payload: OpenTargetPayload) {
        let url = URL(fileURLWithPath: payload.path)
        let scriptName = url.lastPathComponent

        guard FileManager.default.fileExists(atPath: url.path) else {
            Toast.show(
                String(format: NSLocalizedString("openTargetScriptNotFound", comment: ""), scriptName),
                style: .error
            )
            NSLog("OpenTarget: script not found: \(payload.path)")
            return
        }

        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            Toast.show(
                String(format: NSLocalizedString("openTargetScriptNotExecutable", comment: ""), scriptName),
                style: .warning
            )
            NSLog("OpenTarget: script not executable: \(payload.path)")
            return
        }

        let process = Process()
        process.executableURL = url
        process.arguments = ArgumentSplitter.split(payload.arguments)
        process.environment = Self.sanitizedSubprocessEnvironment()
        do {
            try process.run()
        } catch {
            Toast.show(
                String(format: NSLocalizedString("openTargetScriptFailed", comment: ""), scriptName),
                style: .error
            )
            NSLog("OpenTarget: script execution failed: \(error.localizedDescription)")
        }
    }

    private func notifyOrPostMouseEvent(_ event: CGEvent) {
        if let testingMouseEventObserver {
            testingMouseEventObserver(event)
            return
        }
        event.post(tap: .cghidEventTap)
    }
}
