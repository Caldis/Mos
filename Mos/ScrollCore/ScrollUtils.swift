//
//  ScrollUtils.swift
//  Mos
//  滚动事件截取与判断核心工具方法
//  Created by Caldis on 2018/2/19.
//  Copyright © 2018年 Caldis. All rights reserved.
//

import Cocoa
import QuartzCore

class ScrollUtils {
    
    // 单例
    static let shared = ScrollUtils()
    init() { NSLog("Module initialized: ScrollUtils") }
    private let syntheticSmoothEventMarker: Int64 = 0x4D4F53534D4F4F54
    
    // 判断事件目标是否变化
    var previousScrollTargetProcessID = 0.0 // 用于在鼠标移动到不同窗口时停止滚动
    var currentScrollTargetProcessID = 0.0
    func isTargetChanged(_ event: CGEvent) -> Bool {
        // 更新当前 ProcessID
        previousScrollTargetProcessID = currentScrollTargetProcessID
        currentScrollTargetProcessID = event.getDoubleValueField(.eventTargetUnixProcessID)
        // 判断是否变化
        return previousScrollTargetProcessID != currentScrollTargetProcessID && previousScrollTargetProcessID != 0.0
    }
    
    func markSyntheticSmoothEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticSmoothEventMarker)
    }

    func isSyntheticSmoothEvent(_ event: CGEvent) -> Bool {
        let marker = event.getIntegerValueField(.eventSourceUserData)
        return marker == syntheticSmoothEventMarker || marker == syntheticSessionEventMarker
    }

    // 经 session 层投递的适配器合成帧 (SessionScrollSink)
    // session 投递按光标重新命中窗口, 目标窗口关闭后 (如按 Esc 关闭 Dock 文件夹) 剩余惯性帧会落到下层应用
    private let syntheticSessionEventMarker: Int64 = 0x4D4F5353455353
    /// session 合成帧的预期接收进程, 由适配器在主线程设置; 0 表示不限制
    var sessionOutputTargetPID: pid_t = 0

    func markSyntheticSessionEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticSessionEventMarker)
    }

    /// 仅对 session 合成帧生效: Annotated Session 层已标注目标 pid, 不再是预期接收进程时丢弃
    func shouldDropSyntheticSessionEvent(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) == syntheticSessionEventMarker else {
            return false
        }
        let expected = sessionOutputTargetPID
        return expected != 0 && pid_t(event.getIntegerValueField(.eventTargetUnixProcessID)) != expected
    }
    
    // 从 CGEvent 中携带的 PID 获取应用信息
    private var lastEventTargetPID: pid_t = 1  // 事件的目标进程 PID (先前)
    private var currEventTargetPID: pid_t = 1  // 事件的目标进程 PID (当前)
    private var cachedRunningApplication: NSRunningApplication?
    func getRunningApplication(from event: CGEvent) -> NSRunningApplication? {
        // Guard
        let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        if pid == pid_t(1) { return nil }
        // 保存上次 PID
        lastEventTargetPID = currEventTargetPID
        // 更新当前 PID
        currEventTargetPID = pid
        // 使用 PID 获取 BID
        // 如果目标 PID 变化, 则重新获取一次窗口 BID
        if lastEventTargetPID != currEventTargetPID {
            cachedRunningApplication = NSRunningApplication.init(processIdentifier: pid)
        }
        return cachedRunningApplication
    }
    
    // 判断目标是否为 Chrome
    func isEventTargetingChrome(_ event: CGEvent?) -> Bool {
        guard let validEvent = event else {
            return false
        }
        guard let targetRunningApplication = getRunningApplication(from: validEvent) else {
            return false
        }
        if let targetBundleIdentifier = targetRunningApplication.bundleIdentifier, targetBundleIdentifier == "com.google.Chrome" {
            return true
        }
        return false
    }
    
    // 判断 LaunchPad 是否激活
    private static let dockExecutablePath = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
    private static let legacyLaunchpadWindowName = "LPSpringboard"
    var launchpadActiveCache = false
    var launchpadLastDetectTime = 0.0

    enum LaunchpadOSTier {
        case macOS26OrLater
        case macOS1015To25
        case legacyPre1015
    }

    func getLaunchpadActivity(withRunningApplication runningApplication: NSRunningApplication?) -> Bool {
        guard let validRunningApplication = runningApplication else {
            return false
        }
        // macOS 26+ LaunchPad 已无分页功能, 平滑滚动是预期行为, 无需特殊处理
        if #available(macOS 26.0, *) {
            return resolveLaunchpadActivity(
                osTier: .macOS26OrLater,
                executablePath: nil,
                now: 0.0,
                legacyHasLaunchpadWindow: { false }
            )
        }
        // 10.15 - 26 以下直接以目标进程是否为 Dock 判断 (LaunchPad 依附于 Dock 进程), 不再回落至 CGWindowListCopyWindowInfo IPC
        // FIXME: 当 Dock 的目录设置为 "叠放" 时, 应用对 Dock 的目录预览无法平滑, 且发送平滑后的滚动事件无法被识别, 需要找别的方式
        if #available(OSX 10.15, *) {
            return resolveLaunchpadActivity(
                osTier: .macOS1015To25,
                executablePath: validRunningApplication.executableURL?.path,
                now: 0.0,
                legacyHasLaunchpadWindow: { false }
            )
        }
        // 10.15 以下根据 windowList 判断 (1s 节流缓存, 避免高频 WindowServer IPC)
        return resolveLaunchpadActivity(
            osTier: .legacyPre1015,
            executablePath: nil,
            now: CACurrentMediaTime(),
            legacyHasLaunchpadWindow: Self.detectLegacyLaunchpadWindowOnScreen
        )
    }

    func resolveLaunchpadActivity(
        osTier: LaunchpadOSTier,
        executablePath: String?,
        now: TimeInterval,
        legacyHasLaunchpadWindow: () -> Bool
    ) -> Bool {
        switch osTier {
        case .macOS26OrLater:
            launchpadActiveCache = false
            return false
        case .macOS1015To25:
            let isDock = (executablePath == Self.dockExecutablePath)
            launchpadActiveCache = isDock
            return isDock
        case .legacyPre1015:
            if launchpadLastDetectTime <= 0.0 || (now - launchpadLastDetectTime) > 1.0 {
                launchpadActiveCache = legacyHasLaunchpadWindow()
                launchpadLastDetectTime = now
            }
            return launchpadActiveCache
        }
    }

    private static func detectLegacyLaunchpadWindowOnScreen() -> Bool {
        let rawList = CGWindowListCopyWindowInfo(.optionOnScreenOnly, CGWindowID(0)) as? [[String: Any]]
        return containsLegacyLaunchpadWindow(in: rawList)
    }

    static func containsLegacyLaunchpadWindow(in windowInfoList: [[String: Any]]?) -> Bool {
        guard let windowInfoList = windowInfoList else {
            return false
        }
        let nameKey = kCGWindowName as String
        for windowInfo in windowInfoList {
            if let windowName = windowInfo[nameKey] as? String,
               windowName == legacyLaunchpadWindowName {
                return true
            }
        }
        return false
    }

    // 从 Applications 中取回符合传入的 key 的 Application 对象
    // Key 在 applications 初始化时指定于 Application 中
    func getTargetApplication(from runningApplication: NSRunningApplication?) -> Application? {
        return ApplicationMatcher.match(
            runningApplication: runningApplication,
            in: Options.shared.application.applications
        )
    }

    // MARK: - 远程桌面事件检测
    // 远程桌面事件检测缓存
    private var lastSourcePID: pid_t = 0
    private var lastSourceIsRemoteControl: Bool = false

    /// 检测事件来源是否为远程桌面应用
    func isFromRemoteApplication(_ event: CGEvent) -> Bool {
        let sourcePID = pid_t(event.getIntegerValueField(.eventSourceUnixProcessID))
        if sourcePID == 0 { return false }

        if sourcePID != lastSourcePID {
            lastSourcePID = sourcePID
            lastSourceIsRemoteControl = false

            if let app = NSRunningApplication(processIdentifier: sourcePID) {
                // 检查可执行文件路径（系统守护进程）
                if let path = app.executableURL?.path {
                    for keyword in REMOTE_CONTROL_APPLICATION.executableKeywords {
                        if path.contains(keyword) {
                            lastSourceIsRemoteControl = true
                            break
                        }
                    }
                }
                // 检查 Bundle Identifier（第三方应用）
                if !lastSourceIsRemoteControl, let bundleId = app.bundleIdentifier {
                    lastSourceIsRemoteControl = REMOTE_CONTROL_APPLICATION.bundleIdentifiers.contains(bundleId)
                }
            }
        }
        return lastSourceIsRemoteControl
    }

    /// 检测事件是否来自已被平滑的远程源
    /// 返回 true 表示应跳过平滑处理
    func isRemoteSmoothedEvent(_ event: CGEvent) -> Bool {
        if !isFromRemoteApplication(event) { return false }
        // 检查 isContinuous 字段判断是否为连续的
        let isContinuous = event.getDoubleValueField(.scrollWheelEventIsContinuous)
        return isContinuous == 1.0  // 1.0 表示主控端已平滑
    }

    // MARK: - 滚动参数: 热键
    // 返回 ScrollHotkey? 供 ScrollCore 使用
    func optionsDashKey(application: Application?) -> ScrollHotkey? {
        guard let targetApplication = application else {
            return Options.shared.scroll.dash
        }
        switch targetApplication.scrollMode {
        case .inherit:
            return Options.shared.scroll.dash
        case .custom:
            return targetApplication.scroll.dash
        case .disabled:
            return nil
        }
    }
    func optionsToggleKey(application: Application?) -> ScrollHotkey? {
        guard let targetApplication = application else {
            return Options.shared.scroll.toggle
        }
        switch targetApplication.scrollMode {
        case .inherit:
            return Options.shared.scroll.toggle
        case .custom:
            return targetApplication.scroll.toggle
        case .disabled:
            return nil
        }
    }
    func optionsBlockKey(application: Application?) -> ScrollHotkey? {
        guard let targetApplication = application else {
            return Options.shared.scroll.block
        }
        switch targetApplication.scrollMode {
        case .inherit:
            return Options.shared.scroll.block
        case .custom:
            return targetApplication.scroll.block
        case .disabled:
            return nil
        }
    }
}
