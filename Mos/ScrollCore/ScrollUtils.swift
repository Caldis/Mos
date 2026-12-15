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
        return event.getIntegerValueField(.eventSourceUserData) == syntheticSmoothEventMarker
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
    enum WheelSource {
        case localMouse, remote, other

        static func classify(bundleID: String?, path: String?) -> WheelSource {
            if bundleID == SPECIAL_EVENT_SOURCE_APPLICATION.logitechOptions || path?.hasSuffix("/WindowServer") == true {
                return .localMouse
            }
            if let id = bundleID, REMOTE_CONTROL_APPLICATION.bundleIdentifiers.contains(id) { return .remote }
            if let path = path, REMOTE_CONTROL_APPLICATION.executableKeywords.contains(where: { path.contains($0) }) {
                return .remote
            }
            return .other
        }
    }
    private var lastSource: WheelSource = .other

    /// 触控板已在上游排除。系统滚轮通常没有发送进程；未知注入进程不当作本地鼠标。
    func wheelSource(_ event: CGEvent) -> WheelSource {
        let sourcePID = pid_t(event.getIntegerValueField(.eventSourceUnixProcessID))
        if sourcePID == 0 { return .localMouse }

        if sourcePID != lastSourcePID {
            lastSourcePID = sourcePID
            let app = NSRunningApplication(processIdentifier: sourcePID)
            lastSource = .classify(bundleID: app?.bundleIdentifier, path: app?.executableURL?.path)
        }
        return lastSource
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
