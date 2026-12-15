//
//  DockAdapter.swift
//  Mos
//  Dock (com.apple.dock) 文件夹网格的滚动适配器
//
//  macOS 26+ 的 Dock 文件夹 (以网格显示的叠放) 对 CGEventPostToPid 直投的连续滚动帧按行步进,
//  经 session 层投递时才能平滑滚动 (macOS 27.2 / 27.3 实测, 见 #878 #280)。
//  文件夹网格没有独立窗口, 绘制在 Dock 的全屏窗口 (layer = kCGDockWindowLevel) 中; 该窗口只在 Dock
//  显示时位于屏上, 透明区域不参与命中测试, 因此以 "窗口在屏上 + 该位置最上层窗口为 Dock" 判断接管。
//  macOS 26 以下 Dock 承载分页的 LaunchPad, 由 ScrollUtils.getLaunchpadActivity 屏蔽平滑, 不启用本适配器
//

import Cocoa

final class DockAdapter: ScrollAdapter {

    static let descriptor = ScrollAdapterDescriptor(
        identifier: "dock",
        bundleIdentifiers: ["com.apple.dock"],
        minimumSystemVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
    )

    var descriptor: ScrollAdapterDescriptor { Self.descriptor }

    private let sink = SessionScrollSink()
    private var application: NSRunningApplication?
    private var windowID: CGWindowID?
    /// Dock 窗口在屏上 (Dock 显示中, 或文件夹已打开)
    private var isWindowOnscreen = false {
        didSet { if oldValue != isWindowOnscreen { hitCache = nil } }
    }
    private var primaryScreenHeight: CGFloat = 0
    /// 最近一次最上层窗口判断; 同一位置在有效期内复用
    private var hitCache: (location: CGPoint, time: CFTimeInterval, isTopmost: Bool)?
    private let hitCacheLifetime: CFTimeInterval = 0.05
    private var screenObserver: NSObjectProtocol?
    /// 找不到 Dock 窗口时, 每隔若干次刷新才做一次全量窗口扫描
    private var missedScans = 0
    private let fullScanStride = 4

    func activate(_ application: NSRunningApplication) {
        self.application = application
        missedScans = 0
        ScrollUtils.shared.sessionOutputTargetPID = application.processIdentifier
        updatePrimaryScreenHeight()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updatePrimaryScreenHeight()
            self?.windowID = nil
            self?.missedScans = 0
            self?.refresh()
        }
        refresh()
    }

    func deactivate() {
        application = nil
        windowID = nil
        isWindowOnscreen = false
        ScrollUtils.shared.sessionOutputTargetPID = 0
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
    }

    private func updatePrimaryScreenHeight() {
        primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
    }

    func refresh() {
        guard let application = application else { return }
        if let id = windowID {
            switch Self.state(of: id) {
            case .onscreen:
                isWindowOnscreen = true
                return
            case .offscreen:
                isWindowOnscreen = false
                return
            case .gone:
                windowID = nil
                isWindowOnscreen = false
                missedScans = 0
            }
        }
        defer { missedScans += 1 }
        guard missedScans % fullScanStride == 0,
              let found = Self.dockWindow(pid: application.processIdentifier) else { return }
        windowID = found.id
        isWindowOnscreen = found.isOnscreen
    }

    /// Dock 隐藏时只读一个布尔值; 显示时再判断该位置最上层的窗口是否为 Dock
    func route(at location: CGPoint) -> ScrollAdapterRoute? {
        guard isWindowOnscreen, let application = application, let id = windowID,
              isTopmost(id, at: location) else {
            return nil
        }
        return ScrollAdapterRoute(application: application, sink: sink)
    }

    private func isTopmost(_ id: CGWindowID, at location: CGPoint) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if let cache = hitCache, cache.location == location, now - cache.time < hitCacheLifetime {
            return cache.isTopmost
        }
        let point = IPhoneMirroringAdapter.screenPoint(fromGlobal: location, primaryScreenHeight: primaryScreenHeight)
        let isTopmost = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == Int(id)
        hitCache = (location, now, isTopmost)
        return isTopmost
    }

    // MARK: - 窗口查询

    enum WindowState: Equatable {
        case onscreen
        case offscreen
        case gone
    }

    /// 只查询已知窗口
    private static func state(of windowID: CGWindowID) -> WindowState {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]])?.first else {
            return .gone
        }
        return (info[kCGWindowIsOnscreen as String] as? Bool) == true ? .onscreen : .offscreen
    }

    /// Dock 进程位于 Dock 窗口层的窗口中面积最大的一个 (Dock 隐藏时也存在, 因此不限屏上窗口)
    private static func dockWindow(pid: pid_t) -> (id: CGWindowID, isOnscreen: Bool)? {
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        return selectDockWindow(from: windows, pid: pid, dockLevel: Int(CGWindowLevelForKey(.dockWindow)))
    }

    static func selectDockWindow(from windows: [[String: Any]], pid: pid_t, dockLevel: Int) -> (id: CGWindowID, isOnscreen: Bool)? {
        var best: (id: CGWindowID, isOnscreen: Bool, area: CGFloat)?
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (window[kCGWindowLayer as String] as? Int) == dockLevel,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else {
                continue
            }
            let area = rect.width * rect.height
            if best.map({ area > $0.area }) ?? true {
                best = (id, (window[kCGWindowIsOnscreen as String] as? Bool) == true, area)
            }
        }
        return best.map { ($0.id, $0.isOnscreen) }
    }
}
