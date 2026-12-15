//
//  PreferencesApplicationViewController.swift
//  Mos
//  分应用设置界面
//  Created by Caldis on 2017/1/29.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

class PreferencesApplicationViewController: NSViewController {
    
    // MARK: - UI Elements
    // 白名单
    @IBOutlet weak var allowlistModeCheckBox: NSButton!
    // 表格
    @IBOutlet weak var searchField: NSSearchField!
    @IBOutlet weak var tableHead: NSVisualEffectView!
    @IBOutlet weak var tableView: NSTableView!
    @IBOutlet weak var tableFoot: NSView!
    @IBOutlet weak var tableEmpty: NSView!
    // 按钮
    @IBOutlet weak var createButton: PrimaryButton!
    @IBOutlet weak var addButton: NSButton!
    @IBOutlet weak var delButton: NSButton!
    // 选项菜单
    @IBOutlet var applicationSourceMenuControl: NSMenu!
    @IBOutlet weak var runningAndInstalledManuItem: NSMenuItem!
    private var runningAndInstalledMenuChildrenContainer: NSMenu!
    @IBOutlet weak var manuallySelectFromFinderMenuItem: NSMenuItem!

    private var visibleApplications: [Application] = []
    private let noSearchResultsLabel = NSTextField(labelWithString: NSLocalizedString(
        "No matching applications", comment: "Empty results in the application list"
    ))

    override func viewDidLoad() {
        // 为 "Running Applications" 菜单项动态创建 submenu (避免 Storyboard 中的 menu 父子关系警告)
        runningAndInstalledMenuChildrenContainer = NSMenu(title: "")
        runningAndInstalledManuItem.submenu = runningAndInstalledMenuChildrenContainer
        // 设置图标
        Utils.attachImage(to: runningAndInstalledManuItem, withImage: #imageLiteral(resourceName: "SF.wand.and.rays.inverse"))
        Utils.attachImage(to: manuallySelectFromFinderMenuItem, withImage: #imageLiteral(resourceName: "SF.tray"))
        // 设置表格代理
        tableView.delegate = self
        // 读取设置
        syncViewWithOptions()
        setupSearch()
        reloadApplications()
        // 外部通道 (CLI) 修改设置后刷新面板与列表
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally, object: nil
        )
    }

    @objc private func handleExternalOptionsChange() {
        syncViewWithOptions()
        reloadApplications()
    }
    override func viewWillAppear() {
        // 检查表格数据
        reloadApplications()
        // 设置添加按钮回调
        setupAddButtonCallback()
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        // 重新计算表格尺寸
        tableView.tile()
    }
    
    // 主添加按钮
    private func setupAddButtonCallback() {
        createButton.onMouseDown = { [weak self] _ in
            guard let self = self else { return }
            guard let sender = self.createButton else { return }
            let position = NSPoint(x: sender.frame.origin.x - 40, y: sender.frame.origin.y - 44)
            self.openRunningApplicationPanel(sender, position)
        }
    }
    
    // 白名单模式
    @IBAction func allowListModeClick(_ sender: NSButton) {
        Options.shared.application.allowlist = sender.state.rawValue==0 ? false : true
        syncViewWithOptions()
    }
    
    // 列表底部按钮
    @IBAction func addItemClick(_ sender: NSButton) {
        // 添加
        let position = NSPoint(x: sender.frame.origin.x - 3, y: sender.frame.origin.y + 10)
        openRunningApplicationPanel(sender, position)
    }
    @IBAction func addItemFromFinderClick(_ sender: NSMenuItem) {
        // 添加
        openFileSelectionPanel()
    }
    @IBAction func removeItemClick(_ sender: NSButton) {
        let row = tableView.selectedRow
        guard visibleApplications.indices.contains(row) else { return }
        let selectedApplication = visibleApplications[row]
        let applications = Options.shared.application.applications
        guard let index = (0..<applications.count).first(where: {
            applications.get(by: $0) === selectedApplication
        }) else { return }
        // appScroll 用量清理由 LogiUsageBootstrap 的 Options 订阅自动完成
        applications.remove(at: index)
        reloadApplications()
    }
}

/**
 * 数据持久化
 **/
extension PreferencesApplicationViewController {
    // 同步界面与设置参数
    func syncViewWithOptions() {
        // 白名单
        allowlistModeCheckBox.state = NSControl.StateValue(rawValue: Options.shared.application.allowlist ? 1 : 0)
    }
    
    // 更新删除按钮状态
    func updateDelButtonState() {
        delButton.isEnabled = tableView.selectedRow != -1
    }
}

/**
 * 表格区域渲染及操作
 **/
extension PreferencesApplicationViewController: NSTableViewDelegate, NSTableViewDataSource {
    // 每一列在 Storybroad 中的 identifier
    fileprivate enum CellIdentifiers {
        static let applicationCell = "applicationCell"
        static let scrollingCell = "scrollingCell"
    }
    private func setupSearch() {
        searchField.textColor = .controlTextColor
        searchField.placeholderString = ""
        searchField.setAccessibilityLabel(NSLocalizedString(
            "Search applications", comment: "Search field in the application list"
        ))
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchApplications)

        guard let scrollView = tableView.enclosingScrollView else { return }
        noSearchResultsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noSearchResultsLabel)
        NSLayoutConstraint.activate([
            noSearchResultsLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            noSearchResultsLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            noSearchResultsLabel.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -40)
        ])
    }

    @objc private func searchApplications() {
        reloadApplications()
        if !visibleApplications.isEmpty {
            tableView.scrollRowToVisible(0)
        }
    }

    private var searchQuery: String {
        searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func reloadApplications() {
        let applications = Options.shared.application.applications
        let hasData = applications.count > 0
        if !hasData {
            searchField.stringValue = ""
        }
        let query = searchQuery
        visibleApplications = (0..<applications.count).compactMap { index in
            guard let application = applications.get(by: index),
                  query.isEmpty || application.getName().localizedStandardContains(query) else { return nil }
            return application
        }
        tableView.deselectAll(nil)
        tableView.reloadData()
        updateDelButtonState()
        noSearchResultsLabel.isHidden = !hasData || !visibleApplications.isEmpty
        updateViewVisibility(view: createButton, visible: !hasData)
        updateViewVisibility(view: tableEmpty, visible: !hasData)
        updateViewVisibility(view: tableHead, visible: hasData)
        updateViewVisibility(view: tableFoot, visible: hasData)
    }

    private func updateViewVisibility(view: NSView, visible: Bool) {
        view.isHidden = !visible
        view.animator().alphaValue = visible ? 1 : 0
    }
    // 点击设置
    @objc func settingScrollingButtonClick(_ sender: NSButton!) {
        // 行号
        let row = tableView.row(for: sender)
        guard visibleApplications.indices.contains(row) else { return }
        // 从 SB 构建内容
        let scrollingWithApplicationViewController = Utils.instantiateControllerFromStoryboard(withIdentifier: PANEL_IDENTIFIER.scrollingWithApplication) as PreferencesScrollingWithApplicationViewController
        // 更新目标数据
        let application = visibleApplications[row]
        scrollingWithApplicationViewController.updateTargetApplication(with: application)
        scrollingWithApplicationViewController.onNameChanged = { [weak self] in
            self?.applicationNameDidChange(application)
        }
        // 展示到指定位置
        present(scrollingWithApplicationViewController, asPopoverRelativeTo: sender.bounds, of: sender, preferredEdge: NSRectEdge.maxX, behavior: NSPopover.Behavior.transient)
    }
    private func applicationNameDidChange(_ application: Application) {
        guard let row = visibleApplications.firstIndex(where: { $0 === application }) else { return }
        let query = searchQuery
        guard query.isEmpty || application.getName().localizedStandardContains(query) else {
            reloadApplications()
            return
        }
        let column = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(CellIdentifiers.applicationCell))
        guard column >= 0 else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: column))
    }
    // 构建表格数据 (循环生成行)
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumnIdentifier = tableColumn?.identifier,
              let cell = tableView.makeView(withIdentifier: tableColumnIdentifier, owner: self) as? NSTableCellView,
              visibleApplications.indices.contains(row) else {
            return nil
        }
        let application = visibleApplications[row]
        // 生成每行的 Cell
        switch tableColumnIdentifier.rawValue {
            // 应用
            case CellIdentifiers.applicationCell:
                cell.imageView?.image = application.getIcon()
                cell.imageView?.toolTip = application.path
                cell.textField?.stringValue = application.getName()
                return cell
            // 设定: 滚动
            case CellIdentifiers.scrollingCell:
                let button = cell.subviews[0] as! NSButton
                button.target = self
                button.action = #selector(settingScrollingButtonClick)
                return cell
            default: break
        }
        return nil
    }
    // 行高
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        return 30
    }
    // 行数
    func numberOfRows(in tableView: NSTableView) -> Int {
        return visibleApplications.count
    }
    
    // 选择变化
    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDelButtonState()
    }
}



/**
 * 应用添加/删除控制
 */
extension PreferencesApplicationViewController: NSMenuDelegate {

    // 打开文件选择窗口
    func openFileSelectionPanel() {
        let openPanel = NSOpenPanel()
        // 默认打开的目录 (/Application)
        openPanel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first!
        // 禁止选择文件夹
        openPanel.canChooseDirectories = false
        // 允许选择文件
        openPanel.canChooseFiles = true
        // 不允许复数选择
        openPanel.allowsMultipleSelection = false
        // 允许的文件类型
        // openPanel.allowedFileTypes = ["app", "App", "APP"]
        // 打开文件选择窗口并读取文件添加到 Applications 列表中
        openPanel.beginSheetModal(for: view.window!, completionHandler: { result in
            if result.rawValue == NSApplication.ModalResponse.OK.rawValue && result == NSApplication.ModalResponse.OK {
                // 根据路径获取 application 信息并保存到 Applications 列表中
                if let bundlePath = openPanel.url?.path {
                    self.appendApplicationWith(path: bundlePath)
                }
            }
        })
    }

    // 初始化菜单
    func openRunningApplicationPanel(_ targetView: NSView, _ targetPosition: NSPoint) {
        // 清除已有
        runningAndInstalledMenuChildrenContainer.removeAllItems()
        // 初始化 Running 应用
        for runningApplication in NSWorkspace.shared.runningApplications {
            guard runningApplication.activationPolicy == .regular else { continue }
            let icon = Utils.getApplicationIcon(fromPath: runningApplication.bundleURL?.path)
            let name = Utils.getApplicationName(fromPath: runningApplication.executableURL?.path)
            let isExist = ApplicationMatcher.match(
                runningApplication: runningApplication,
                in: Options.shared.application.applications
            ) !== nil
            Utils.addMenuItem(
                to: runningAndInstalledMenuChildrenContainer,
                title: name,
                icon: icon,
                action: #selector(appendApplicationWithRunningApplication),
                target: isExist ? nil : self,
                represent: runningApplication
            )
        }
        // 显示菜单
        applicationSourceMenuControl.popUp(positioning: nil, at: targetPosition, in: targetView)
    }
    
    // 添加应用 (Copy-on-Fork: 以当前全局滚动设置深拷贝作为初始值)
    func appendApplicationWith(path: String, bundleIdentifier: String? = nil) {
        let resolvedBundleID = bundleIdentifier ?? Bundle(path: path)?.bundleIdentifier
        let application = Application(
            path: path,
            bundleIdentifier: resolvedBundleID,
            scroll: Options.shared.scroll
        )
        Options.shared.application.applications.append(application)
        reloadApplications()
    }
    @objc func appendApplicationWithRunningApplication(_ sender: NSMenuItem!) {
        guard let runningApplication = sender.representedObject as? NSRunningApplication else { return }
        guard let executablePath = runningApplication.executableURL?.path else { return }
        appendApplicationWith(path: executablePath, bundleIdentifier: runningApplication.bundleIdentifier)
    }
}
