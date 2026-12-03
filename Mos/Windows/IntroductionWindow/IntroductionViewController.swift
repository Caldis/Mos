//
//  IntroductionViewController.swift
//  Mos
//
//  Created by Caldis on 15/11/2019.
//  Copyright © 2019 Caldis. All rights reserved.
//

import Cocoa

class IntroductionViewController: NSViewController {

    // 帮助弹窗
    var isViewFirstActive = true
    var isHelpPopoverShowed = false
    // 是否从偏好设置手动打开的标识
    var isManuallyOpened = false
    
    // 设置手动打开标识的方法
    func setManuallyOpened(_ manually: Bool) {
        isManuallyOpened = manually
        if isViewLoaded { updateButtonState() }
    }
    
    // 更新按钮状态
    func updateButtonState() {
        if InputPermissionMonitor.shared.isAuthorized {
            // 如果有权限
            authButton.title = NSLocalizedString("Authorized", comment: "")
            authButton.isEnabled = false
        } else {
            // 如果没权限
            authButton.title = NSLocalizedString("Auth", comment: "")
            authButton.isEnabled = true
        }
    }
    @IBOutlet weak var helpButton: NSButton!
    @IBOutlet weak var helpDragAppArrow: NSImageView!
    @IBOutlet weak var helpDragAppSparkle: NSImageView!
    
    // UI Elements
    @IBOutlet weak var authButton: NSButton!
    
    override func viewWillAppear() {
        super.viewWillAppear()
        updateButtonState()
        NotificationCenter.default.addObserver(
            self, selector: #selector(permissionChanged),
            name: .mosInputPermissionChanged, object: nil
        )
        InputPermissionMonitor.shared.requestCheck()
        // 检查获得焦点
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }
    
    override func viewWillDisappear() {
        super.viewWillDisappear()
        NotificationCenter.default.removeObserver(self)
    }
    
    @IBAction func handleHelpButtonClick(_ sender: Any) {
        helpDragAppArrow.isHidden = false
        helpDragAppSparkle.isHidden = false
    }
    
}

/*
 * 帮助界面处理
 */
extension IntroductionViewController {
    // 切换回帮助视图 (用户没授权成功)
    @objc private func handleAppActive() {
        // Guard: skip first
        if (isViewFirstActive) {
            isViewFirstActive = false
            return
        }
        // Guard: 如果显示过就不再主动触发显示了
        if (isHelpPopoverShowed) { return }
        // 显示帮助弹窗
        isHelpPopoverShowed = true
        helpDragAppArrow.isHidden = false
        helpDragAppSparkle.isHidden = false
        helpButton.performClick(self)
    }
}

/*
 * 权限处理
 */
extension IntroductionViewController {
    // 检查是否有访问 accessibility 权限, 并设置对应按钮
    @objc private func permissionChanged() {
        updateButtonState()
        if InputPermissionMonitor.shared.isAuthorized && !isManuallyOpened {
            view.window?.close()
        }
    }
    // 请求获取权限
    @IBAction func authButtonClick(_ sender: NSButton) {
        Utils.requireAccessibilityPermissions()
    }
}
