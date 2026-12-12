//
//  PreferencesScrollingWithApplicationViewController.swift
//  Mos
//  滚动窗口容器
//  Created by Caldis on 31/10/2019.
//  Copyright © 2019 Caldis. All rights reserved.
//

import Cocoa

class PreferencesScrollingWithApplicationViewController: NSViewController {
    
    // Parent view
    private weak var parentTableView: NSTableView?
    private var parentTableRow: Int?
    // Target application
    private var currentTargetApplication: Application?
    private(set) var currentContentViewController: PreferencesScrollingViewController?
    // UI Elements
    @IBOutlet weak var currentTargetApplicationIcon: NSImageView!
    @IBOutlet weak var currentTargetApplicationName: NSTextField!
    @IBOutlet weak var inheritGlobalSettingCheckBox: NSButton!
    private(set) var modePopUpButton: NSPopUpButton?
    
    override func viewDidLoad() {
        super.viewDidLoad()
        installThreeStateModeControl()
        // 读取设置
        syncViewWithOptions()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleExternalOptionsChange() {
        if let path = currentTargetApplication?.path {
            if let latest = Options.shared.application.applications.get(by: path) {
                currentTargetApplication = latest
                currentContentViewController?.currentTargetApplication = latest
            } else {
                dismiss(nil)
                return
            }
        }
        syncViewWithOptions()
        currentContentViewController?.syncViewWithOptions()
        reloadParentRow()
    }
    
    override func prepare(for segue: NSStoryboardSegue, sender: Any?) {
        currentContentViewController = (segue.destinationController as! PreferencesScrollingViewController)
        if let vaildContentViewController = currentContentViewController, let validTargetApplication = currentTargetApplication {
            vaildContentViewController.currentTargetApplication = validTargetApplication
        }
    }
    
    public func updateTargetApplication(with target: Application?) {
        currentTargetApplication = target
        if let vaildContentViewController = currentContentViewController, let validTargetApplication = currentTargetApplication {
            vaildContentViewController.currentTargetApplication = validTargetApplication
        }
        if isViewLoaded {
            syncViewWithOptions()
        }
    }
    public func updateParentData(with target: NSTableView, for row: Int) {
        parentTableView = target
        parentTableRow = row
    }
    
    // 名称
    @IBAction func currentTargetApplicationNameChange(_ sender: NSTextField) {
        let name = sender.stringValue
        if name.count > 0 {
            currentTargetApplication?.displayName = name
            reloadParentRow()
        }
    }
    
    // 兼容旧 Storyboard/测试调用入口: 切换继承与自定义模式, 保留滚动草稿
    @IBAction func inheritGlobalSettingClick(_ sender: NSButton) {
        if let vaildContentViewController = currentContentViewController, let validTargetApplication = currentTargetApplication {
            let newInherit = sender.state.rawValue == 0 ? false : true
            // Plan B: 切换继承模式仅修改 scrollMode, 保留已配置滚动草稿不覆写
            validTargetApplication.inherit = newInherit
            syncViewWithOptions()
            vaildContentViewController.syncViewWithOptions()
            reloadParentRow()
        }
    }

    // 三态模式切换 (跟随全局 / 自定义 / 禁用)
    // Logi divert 用量同步由 LogiUsageBootstrap 的 Options 订阅自动完成 (scrollMode didSet → .application)
    @objc func policyModeDidChange(_ sender: NSPopUpButton) {
        guard let target = currentTargetApplication,
              let option = ApplicationPolicyModeUI.selectedOption(in: sender) else {
            return
        }
        // Plan B: 切换模式仅修改 scrollMode, 完整保留已配置滚动草稿不覆写
        target.scrollMode = option.scrollMode
        currentContentViewController?.syncViewWithOptions()
        reloadParentRow()
    }

    private func installThreeStateModeControl() {
        guard let legacyCheckBox = inheritGlobalSettingCheckBox,
              let headerContent = legacyCheckBox.superview else {
            return
        }
        legacyCheckBox.removeFromSuperview()

        let popup = ApplicationPolicyModeUI.makePolicyModePopUpButton(
            target: self,
            action: #selector(policyModeDidChange(_:))
        )
        headerContent.addSubview(popup)
        currentTargetApplicationName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            popup.trailingAnchor.constraint(equalTo: headerContent.trailingAnchor, constant: -12),
            popup.centerYAnchor.constraint(equalTo: headerContent.centerYAnchor),
            currentTargetApplicationName.trailingAnchor.constraint(equalTo: popup.leadingAnchor, constant: -12),
        ])
        self.modePopUpButton = popup
    }

    private func reloadParentRow() {
        guard let validParentTableView = parentTableView,
              let validParentTableRow = parentTableRow,
              validParentTableRow >= 0,
              validParentTableRow < validParentTableView.numberOfRows else {
            return
        }
        let columns = IndexSet(integersIn: 0..<validParentTableView.numberOfColumns)
        validParentTableView.reloadData(forRowIndexes: IndexSet(integer: validParentTableRow), columnIndexes: columns)
    }
}

/**
 * 工具函数
 **/
extension PreferencesScrollingWithApplicationViewController {
    // 同步界面与设置
    func syncViewWithOptions() {
        currentTargetApplicationIcon?.image = currentTargetApplication?.getIcon()
        currentTargetApplicationIcon?.toolTip = currentTargetApplication?.path
        currentTargetApplicationName?.stringValue = currentTargetApplication?.getName() ?? ""
        let mode = currentTargetApplication?.scrollMode ?? .inherit
        ApplicationPolicyModeUI.select(ApplicationPolicyModeOption(scrollMode: mode), in: modePopUpButton)
        inheritGlobalSettingCheckBox?.state = NSControl.StateValue(rawValue: mode == .inherit ? 1 : 0)
    }
}
