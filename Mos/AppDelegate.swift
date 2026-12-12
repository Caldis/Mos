//
//  AppDelegate.swift
//  Mos
//
//  Created by Caldis on 2017/1/10.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

enum AppRuntime {
    static var isOnboardingPreview: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--mos-onboarding-preview")
        #else
        return false
        #endif
    }

    static var isRunningXCTest: Bool {
        isRunningXCTest(environment: ProcessInfo.processInfo.environment) || isXCTestLoaded
    }

    static func isRunningXCTest(environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil ||
        environment["XCTestBundlePath"] != nil ||
        environment.keys.contains { $0.hasPrefix("XCTest") }
    }

    static var shouldRunAppStartupSideEffects: Bool {
        shouldRunAppStartupSideEffects(
            environment: ProcessInfo.processInfo.environment,
            isXCTestLoaded: isXCTestLoaded
        )
    }

    static func shouldRunAppStartupSideEffects(
        environment: [String: String],
        isXCTestLoaded: Bool = false
    ) -> Bool {
        let isRunningTests = isRunningXCTest(environment: environment) || isXCTestLoaded
        guard isRunningTests else { return true }
        return environment["MOS_TEST_ENABLE_APP_STARTUP"] == "1"
    }

    private static var isXCTestLoaded: Bool {
        NSClassFromString("XCTestCase") != nil ||
        NSClassFromString("XCTest.XCTestCase") != nil
    }
}

// 入口在 main.swift (先拦截 CLI 调用再进入 NSApplicationMain)

struct InputPermissionFeedback {
    enum Prompt: Equatable {
        case welcome
        case pausedToast
    }

    private var previousAuthorization: Bool?

    mutating func update(_ state: InputPermissionGate.State) -> Prompt? {
        guard state != .unchecked else { return nil }
        let authorized = state == .available
        let previous = previousAuthorization
        previousAuthorization = authorized
        guard !authorized else { return nil }
        if previous == nil { return .welcome }
        if previous == true { return .pausedToast }
        return nil
    }
}

// 入口在 main.swift (先拦截 CLI 调用再进入 NSApplicationMain)
class AppDelegate: NSObject, NSApplicationDelegate {
    // 防抖定时器: 显示器参数变化通知
    private var screenChangeTimer: Timer?
    private var sessionIsActive = true
    private var inputServiceRetries = 0
    private let tccChange = CFNotificationName("com.apple.tcc.access.changed" as CFString)
    private var inputPermissionFeedback = InputPermissionFeedback()

    // 运行前预处理
    func applicationWillFinishLaunching(_ notification: Notification) {
        // 必须最早调用: 从 Mos 自身 env 移除 DYLD_INSERT_LIBRARIES / __XPC_DYLD_* 等
        // Xcode 调试器注入的 vars. 这些 vars 会沿 XPC 链路传到 launchservicesd 再传到
        // 任何 Mos 启动的子 App, 导致依赖 AVKit 的 system app (Maps/FindMy/Podcasts)
        // 加载 libViewDebuggerSupport 时找不到符号 → dyld halt. Mos 自身进程已加载完
        // 依赖, unsetenv 不影响自身, 只让之后启动的子进程拿到干净 env.
        ShortcutExecutor.sanitizeOwnLaunchEnvironment()

        guard AppRuntime.shouldRunAppStartupSideEffects, !AppRuntime.isOnboardingPreview else {
            NSLog("Test or onboarding preview; skipping app startup side effects")
            return
        }

        // 禁止重复运行, 结束正在运行的实例
        Utils.preventMultiRunning(killExist: true)
        
        // DEBUG: 清空用户设置
        // UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)
        
        // 读取用户设置
        Options.shared.readOptions()

        // 注册常规设置副作用观察者, 并做首次对账 (readOptions 期间变更通知被抑制)
        GeneralOptionsEffects.installOptionsObservers()
        GeneralOptionsEffects.applyAll()
        
        // DEBUG: 直接弹出设置窗口
        #if DEBUG
        WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.preferencesWindowController)
        #endif

        // 监听用户切换, 在切换用户 session 时停止运行
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(AppDelegate.sessionDidActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(AppDelegate.sessionDidResign),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        // 监听系统休眠/唤醒, 复用 session 生命周期方法
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(AppDelegate.sessionDidResign),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(AppDelegate.sessionDidActive),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        // 监听显示器参数变化 (热插拔/分辨率/显示器休眠唤醒), 延迟重建 CVDisplayLink
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            ScrollPoster.shared.invalidateDisplayLayout()
            self?.screenChangeTimer?.invalidate()
            self?.screenChangeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
                ScrollPoster.shared.recreateDisplayLink()
            }
        }
        for notification in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                             NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: notification, object: nil, queue: .main) { _ in
                ScrollPoster.shared.invalidateDisplayLayout()
            }
        }
        // 监听辅助功能权限检查结果
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInputPermissionChanged),
            name: .mosInputPermissionChanged,
            object: nil
        )
        // These optional hints vary by macOS version. The periodic tap check also runs independently.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(requestInputPermissionCheck),
            name: Notification.Name("com.apple.accessibility.api"), object: nil
        )
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, _, _, _, _ in InputPermissionMonitor.shared.requestCheck() },
            tccChange.rawValue, nil, .deliverImmediately
        )
    }
    // 运行后启动滚动处理
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        if AppRuntime.isOnboardingPreview {
            if #available(macOS 10.14, *),
               ProcessInfo.processInfo.arguments.contains("--mos-preview-light")
                || !WelcomeCapabilities.current.supports(macOS: 10, 14) {
                NSApp.appearance = NSAppearance(named: .aqua)
            }
            WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.introductionWindowController)
            return
        }
        guard AppRuntime.shouldRunAppStartupSideEffects else { return }
        // CLI 端口最早启动 (权限检查之前, onboarding 期间即可用)
        CLIRemoteServer.shared.start()
        LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        ShortcutExecutor.shared.scrollActionPort = ScrollCore.shared
        ShortcutExecutor.shared.modifierFlagsProvider = InputProcessor.shared
        LogiUsageBootstrap.installOptionsObservers()
        LogiUsageBootstrap.refreshAll()
        InputPermissionMonitor.shared.start()
        UpdateManager.shared.scheduleCheckOnAppStartIfNeeded()
    }

    // 处理 mos:// 外部预设导入链接 (强校验 + 弹窗二次确认)
    func application(_ application: NSApplication, open urls: [URL]) {
        guard AppRuntime.shouldRunAppStartupSideEffects, !AppRuntime.isOnboardingPreview else { return }
        CLIDeeplinkHandler.handle(urls: urls)
    }

    // 用户双击打开应用程序
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        InputPermissionMonitor.shared.requestCheck()
        guard !flag else {
            return true
        }
        let identifier = InputPermissionMonitor.shared.isAuthorized
            ? WINDOW_IDENTIFIER.preferencesWindowController : WINDOW_IDENTIFIER.introductionWindowController
        WindowManager.shared.showWindow(withIdentifier: identifier)
        return true
    }
    
    // 关闭前停止滚动处理
    func applicationWillTerminate(_ aNotification: Notification) {
        guard AppRuntime.shouldRunAppStartupSideEffects, !AppRuntime.isOnboardingPreview else { return }
        CLIRemoteServer.shared.stop()
        DistributedNotificationCenter.default().removeObserver(self)
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(), tccChange, nil
        )
        InputPermissionMonitor.shared.stop()
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
        // 写入尚未 flush 的脏配置组
        Options.shared.flushPendingSaves()
    }
    
    private func refreshInputServices() {
        guard sessionIsActive else { return }
        let state = InputPermissionMonitor.shared.gate.state
        let prompt = inputPermissionFeedback.update(state)
        if state == .available {
            ScrollCore.shared.enable()
            ButtonCore.shared.enable()
            LogiCenter.shared.start()
            inputServiceRetries = 0
            retryInputServicesIfNeeded()
        }
        switch prompt {
        case .welcome:
            WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.introductionWindowController)
        case .pausedToast:
            Toast.show(
                NSLocalizedString("Input access is unavailable. Mos is paused.", comment: "Shown when Mos cannot confirm input access before the last successful check expires."),
                style: .warning,
                duration: 5.0
            )
        case nil:
            break
        }
    }

    /// Tap creation can fail transiently while the permission gate still reports available.
    /// Nothing else would call enable() again, so retry a few times instead of staying off.
    private func retryInputServicesIfNeeded() {
        guard !(ScrollCore.shared.isActive && ButtonCore.shared.isActive), inputServiceRetries < 3 else { return }
        inputServiceRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.sessionIsActive,
                  InputPermissionMonitor.shared.gate.state == .available else { return }
            NSLog("Input services incomplete after enable, retrying (%d/3)", self.inputServiceRetries)
            ScrollCore.shared.enable()
            ButtonCore.shared.enable()
            self.retryInputServicesIfNeeded()
        }
    }

    @objc func sessionDidActive(notification: NSNotification) {
        if sessionIsActive {
            InputPermissionMonitor.shared.requestCheck()
        } else {
            sessionIsActive = true
            InputPermissionMonitor.shared.start()
        }
    }

    @objc func sessionDidResign(notification: NSNotification) {
        sessionIsActive = false
        InputPermissionMonitor.shared.stop()
        stopInputServices()
    }

    private func stopInputServices() {
        // Recorders also exist when both cores are inactive.
        NotificationCenter.default.post(name: .mosAccessibilityPermissionLost, object: nil)
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
        InputProcessor.shared.clearActiveBindings()
        LogiCenter.shared.stop()
    }

    @objc private func requestInputPermissionCheck(_ notification: Notification) {
        InputPermissionMonitor.shared.requestCheck()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        InputPermissionMonitor.shared.requestCheck()
    }

    @objc private func handleInputPermissionChanged() {
        // Every lease transition discards old resources, including a quick revoke/regrant.
        stopInputServices()
        refreshInputServices()
    }
}
