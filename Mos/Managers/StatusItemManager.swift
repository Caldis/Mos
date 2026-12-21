//
//  StatusItemManager.swift
//  Mos
//  管理状态栏图标以及初始化
//  Created by Caldis on 2018/3/7.
//  Copyright © 2018年 Caldis. All rights reserved.
//
import Cocoa

class StatusItemManager: NSMenu, NSMenuDelegate {
    
    // 状态栏引用
    static let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let item = StatusItemManager.statusItem
    
    // 初始化
    override func awakeFromNib() {
        NSLog("Module initialized: StatusItemManager")
        if AppRuntime.isOnboardingPreview {
            StatusItemManager.hideStatusItem()
            return
        }
        // 设置图标/行为
        item.button?.image = #imageLiteral(resourceName: "AppStatusBarIcon")
        #if DEBUG
        if let button = item.button {
            Self.attachDebugBadge(to: button)
        }
        #endif
        // 设置事件响应
        item.menu = self
        item.menu?.delegate = self
    }

    #if DEBUG
    private final class DebugBadgeDotView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private static func attachDebugBadge(to button: NSStatusBarButton) {
        let badgeID = NSUserInterfaceItemIdentifier("MosDebugStatusBadge")
        guard !button.subviews.contains(where: { $0.identifier == badgeID }) else { return }

        button.toolTip = "Mos Debug"
        let dotSize: CGFloat = 5.5
        let dot = DebugBadgeDotView()
        dot.identifier = badgeID
        dot.wantsLayer = true
        dot.layer?.cornerRadius = dotSize / 2
        dot.layer?.backgroundColor = NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.0, alpha: 1.0).cgColor
        dot.layer?.borderWidth = 0.75
        dot.layer?.borderColor = NSColor(calibratedWhite: 0.0, alpha: 0.35).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(dot)

        // Centered 16x16 icon's top-right shoulder (diagonally opposite Mos logo's bottom-left dot).
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: dotSize),
            dot.heightAnchor.constraint(equalToConstant: dotSize),
            dot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 7.5),
            dot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -6.5),
        ])
    }
    #endif
    
}

/**
 * 菜单响应
 **/
extension StatusItemManager {
    // 打开菜单
    func menuWillOpen(_ menu: NSMenu) {
        onMenuClick()
    }
    @objc func onMenuClick()  {
        if let event = NSApp.currentEvent {
            // 无辅助功能选项显示要求权限菜单
            guard InputPermissionMonitor.shared.isAuthorized else {
                buildRequireAccessibilityMenu()
                return
            }
            // DEBUG: 直接弹出设置窗口
            #if DEBUG
            buildOptionMenu()
            #else
            // 当按下 option 键显示特殊菜单
            guard !event.modifierFlags.contains(.option) else {
                buildOptionMenu()
                return
            }
            // 弹出菜单
            buildNormalMenu()
            #endif
        }
    }
}

/**
 * 菜单构建
 **/
extension StatusItemManager {
    // 无辅助功能访问权限菜单
    @objc func buildRequireAccessibilityMenu() {
        if let menu = item.menu {
            menu.removeAllItems()
            menu.addItem(withTitle: NSLocalizedString("Needs access to Accessibility controls", comment: ""), action: #selector(accessibilityRequire), keyEquivalent: "").target = self
            // Quit
            Utils.addMenuItemWithSeparator(to: menu, title: NSLocalizedString("Quit", comment: ""), icon: #imageLiteral(resourceName: "SF.escape"), action: #selector(quitClick))
        }
    }
    @objc func accessibilityRequire() {
        WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.introductionWindowController)
    }
    // 按下 Option 按钮的菜单
    @objc func buildOptionMenu() {
        if let menu = item.menu {
            // Reset
            menu.removeAllItems()
            // Monitor
            Utils.addMenuItem(to: menu, title: "Debug: Monitor", action: #selector(monitorClick))
            // HID++ Debug
            Utils.addMenuItem(to: menu, title: "Debug: HID++", action: #selector(hidDebugClick))
            // Toast Debug
            Utils.addMenuItem(to: menu, title: "Debug: Toast", action: #selector(toastDebugClick))
            // Preferences
            Utils.addMenuItem(to: menu, title: NSLocalizedString("Preferences", comment: ""), icon: #imageLiteral(resourceName: "SF.gauge"), action: #selector(preferencesClick))
            // Quit
            Utils.addMenuItemWithSeparator(to: menu, title: NSLocalizedString("Quit", comment: ""), icon: #imageLiteral(resourceName: "SF.escape"), action: #selector(quitClick))
        }
    }
    // 常规菜单
    @objc func buildNormalMenu() {
        if let menu = item.menu {
            // Reset
            menu.removeAllItems()
            // Preferences
            Utils.addMenuItem(to: menu, title: NSLocalizedString("Preferences", comment: ""), icon: #imageLiteral(resourceName: "SF.gauge"), action: #selector(preferencesClick))
            // Quit
            Utils.addMenuItemWithSeparator(to: menu, title: NSLocalizedString("Quit", comment: ""), icon: #imageLiteral(resourceName: "SF.escape"), action: #selector(quitClick))
        }
    }
    @objc func monitorClick() {
        WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.monitorWindowController)
    }
    @objc func hidDebugClick() {
        LogiCenter.shared.showDebugPanel()
    }
    @objc func toastDebugClick() {
        Toast.showTestPanel()
    }
    @objc func preferencesClick() {
        WindowManager.shared.showWindow(withIdentifier: WINDOW_IDENTIFIER.preferencesWindowController)
    }
    @objc func quitClick() {
        NSApplication.shared.terminate(self)
    }
}

/**
 * 图标显示
 **/
extension StatusItemManager {
    // 显示状态栏图标
    class func showStatusItem() {
        if #available(OSX 10.12, *) {
            self.statusItem.isVisible = true
        } else {
            self.statusItem.length = NSStatusItem.variableLength
        }
    }
    // 隐藏状态栏图标
    class func hideStatusItem() {
        if #available(OSX 10.12, *) {
            self.statusItem.isVisible = false
        } else {
            self.statusItem.length = 0.0
        }
    }
}
