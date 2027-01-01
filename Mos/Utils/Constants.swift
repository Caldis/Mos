//
//  Constants.swift
//  Mos
//  常量
//  Created by Caldis on 2019/3/4.
//  Copyright © 2019 Caldis. All rights reserved.
//

import Cocoa

// 动画
struct ANIMATION {
    static let duration = 0.3
}

// 窗口
struct WINDOW_IDENTIFIER {
    static let introductionWindowController = "introductionWindowController"
    static let welcomeWindowController = "welcomeWindowController"
    static let monitorWindowController = "monitorWindowController"
    static let preferencesWindowController = "preferencesWindowController"
}
struct VIEW_IDENTIFIER {
    static let introductionStepOneViewController = "introductionStepOneViewController"
    static let introductionStepTwoViewController = "introductionStepTwoViewController"
    static let introductionStepThreeViewController = "introductionStepThreeViewController"
}

// 视图
struct PANEL_IDENTIFIER {
    static let general = "general"
    static let scrolling = "scrolling"
    static let scrollingWithApplication = "scrollingWithApplication"
    static let buttons = "buttons"
    static let application = "application"
    static let list = [general, scrolling, buttons, application]
}
let PANEL_PADDING = CGFloat(42.0) // 顶部导航栏高度

// 气泡弹窗
struct POPOVER_IDENTIFIER {
    static let statusItemPopoverViewController = "statusItemPopoverViewController"
    static let statusItemMainPanelViewController = "statusItemMainPanelViewController"
}

// 合成事件标记 (用于 eventSourceUserData 字段, 区分 Mos 合成事件与物理事件)
enum MosEventMarker {
    /// ShortcutExecutor.executeCustom 发出的合成键盘/修饰键事件
    static let syntheticCustom: Int64 = 0x4D6F73  // "Mos" ASCII
}

// 事件处理应用
struct SPECIAL_EVENT_SOURCE_APPLICATION {
    static let logitechOptions = "com.logitech.manager.daemon"
}

// 远程桌面应用标识列表（用于检测 VNC 等远程滚动事件）
struct REMOTE_CONTROL_APPLICATION {
    // 可执行文件路径关键字（用于系统守护进程）
    static let executableKeywords = [
        "screensharingd",          // macOS 屏幕共享守护进程
        "ScreensharingAgent",     // macOS 屏幕共享用户会话代理
        "ARDAgent",                // Apple Remote Desktop
    ]
    // Bundle Identifier（用于第三方应用）
    static let bundleIdentifiers = [
        "com.teamviewer.TeamViewer",
        "com.teamviewer.TeamViewerHost",
        "com.anydesk.anydesk",
        "com.parsec.www",
        "com.rustdesk.RustDesk",
        "com.microsoft.rdc.macos",  // Microsoft Remote Desktop
        "com.realvnc.vncviewer",
        "com.tigervnc.vncviewer",
        "com.netease.uuremote",  // UU 远程桌面
        "com.rc.remote-control",  // Remote Control
    ]
}

/// 默认设置项
// 常规
// 纯数据容器: 系统副作用 (登录项/状态栏图标) 由 GeneralOptionsEffects 订阅 .general 组对账执行,
// 保证非 GUI 进程 (如 CLI 模式) 可安全实例化与赋值
class OPTIONS_GENERAL_DEFAULT {
    // 自启 (不持久化到 UserDefaults, 状态源是系统登录项)
    var autoLaunch = false {
        didSet {Options.shared.markChanged(.general)}
    }
    // 隐藏
    var hideStatusItem = false {
        didSet {Options.shared.markChanged(.general)}
    }
}

// 更新
class OPTIONS_UPDATE_DEFAULT {
    // 启动时自动检查更新
    var checkOnAppStart = false {
        didSet { Options.shared.markChanged(.update) }
    }

    // 包含 beta 版本
    var includingBetaVersion = false {
        didSet { Options.shared.markChanged(.update) }
    }
}

// 按键
class OPTIONS_BUTTONS_DEFAULT: Codable {
    // 防抖是全局设置。分应用的 buttons JSON 仍然只保存绑定。
    private enum CodingKeys: String, CodingKey { case binding }
    static let debounceRange = 0.0...100.0
    var debounceMs = 0.0 {
        didSet { Options.shared.markChanged(buttonsContainer: self) }
    }

    var binding:[ButtonBinding] = [] {
        // 容器被全局/per-app 复用, 由 Options 按引用身份路由归属组
        didSet { Options.shared.markChanged(buttonsContainer: self) }
    }

    init(binding: [ButtonBinding] = []) {
        self.binding = binding
    }

    init(copying other: OPTIONS_BUTTONS_DEFAULT) {
        self.debounceMs = other.debounceMs
        self.binding = other.binding
    }

    func clone() -> OPTIONS_BUTTONS_DEFAULT {
        return OPTIONS_BUTTONS_DEFAULT(copying: self)
    }
}

// 滚动
// 容器被全局配置与 per-app (Application.scroll) 复用, didSet 经 Options 按引用身份路由归属组
class OPTIONS_SCROLL_DEFAULT: Codable {
    var smooth = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var reverse = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var reverseVertical = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var reverseHorizontal = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var dash: ScrollHotkey? = ScrollHotkey(type: .keyboard, code: KeyCode.optionL) {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var toggle: ScrollHotkey? = ScrollHotkey(type: .keyboard, code: KeyCode.shiftL) {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var block: ScrollHotkey? = ScrollHotkey(type: .keyboard, code: KeyCode.commandL) {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var step = 33.6 {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var speed = 2.70 {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var duration = 4.35 {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var durationTransition: Double {
        OPTIONS_SCROLL_DEFAULT.generateDurationTransition(with: duration)
    }
    var deadZone = 1.00 {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var smoothSimTrackpad = false {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var smoothVertical = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    var smoothHorizontal = true {
        didSet {Options.shared.markChanged(scrollContainer: self)}
    }
    // Older per-app presets stored their unlocked duration in this Codable field.
    var durationBeforeSimTrackpadLock: Double?

    init() {}

    init(copying other: OPTIONS_SCROLL_DEFAULT) {
        self.smooth = other.smooth
        self.reverse = other.reverse
        self.reverseVertical = other.reverseVertical
        self.reverseHorizontal = other.reverseHorizontal
        self.dash = other.dash
        self.toggle = other.toggle
        self.block = other.block
        self.step = other.step
        self.speed = other.speed
        self.duration = other.duration
        self.deadZone = other.deadZone
        self.smoothSimTrackpad = other.smoothSimTrackpad
        self.smoothVertical = other.smoothVertical
        self.smoothHorizontal = other.smoothHorizontal
        self.durationBeforeSimTrackpadLock = other.durationBeforeSimTrackpadLock
    }

    func clone() -> OPTIONS_SCROLL_DEFAULT {
        return OPTIONS_SCROLL_DEFAULT(copying: self)
    }

    func restoreLegacyTrackpadDuration() {
        guard let savedDuration = durationBeforeSimTrackpadLock else { return }
        duration = savedDuration
        durationBeforeSimTrackpadLock = nil
    }
    // 工具
    static func generateDurationTransition(with duration: Double) -> Double {
        // 上界, 此处需要与界面的 Slider 上界保持同步, 并添加 0.2 的偏移令结果不为 0
        let upperLimit = 5.0 + 0.2
        // 生成数据 (https://www.wolframalpha.com/input/?i=1+-+(sqrt+x%2F5)+%3D+y)
        let val = 1-(duration/upperLimit).squareRoot()
        // 三位小数
        return Double(round(1000 * val)/1000)
    }
}
extension OPTIONS_SCROLL_DEFAULT: Equatable {
    static func == (l: OPTIONS_SCROLL_DEFAULT, r: OPTIONS_SCROLL_DEFAULT) -> Bool {
        return (
            l.smooth == r.smooth &&
            l.reverse == r.reverse &&
            l.reverseVertical == r.reverseVertical &&
            l.reverseHorizontal == r.reverseHorizontal &&
            l.dash == r.dash &&
            l.toggle == r.toggle &&
            l.block == r.block &&
            l.step == r.step &&
            l.speed == r.speed &&
            l.duration == r.duration &&
            l.deadZone == r.deadZone &&
            l.smoothSimTrackpad == r.smoothSimTrackpad &&
            l.smoothVertical == r.smoothVertical &&
            l.smoothHorizontal == r.smoothHorizontal &&
            l.durationBeforeSimTrackpadLock == r.durationBeforeSimTrackpadLock
        )
    }
}

// 例外应用
class OPTIONS_APPLICATION_DEFAULT {
    var allowlist = false {
        didSet {Options.shared.markChanged(.application)}
    }
    var applications = EnhanceArray<Application>(
        matchKey: "path",
        keyExtractor: { $0.path },
        uniqueKey: true,
        forObserver: {() in Options.shared.markChanged(.application)}
    )
}

// MARK: - Notification Names
extension Notification.Name {
    /// 辅助功能权限在运行时被撤销
    static let mosAccessibilityPermissionLost = Notification.Name("mosAccessibilityPermissionLost")
    /// 外部通道 (CLI/IPC) 修改了 Options, 可见的偏好面板应重新同步
    static let mosOptionsChangedExternally = Notification.Name("mosOptionsChangedExternally")
    /// 诊断采集开关状态发生变化 (GUI 开关 / 自动超时 / CLI 关闭)
    static let mosDiagnosticCaptureStateChanged = Notification.Name("mosDiagnosticCaptureStateChanged")
}
