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
    // 表头动态列对齐引用
    private weak var headerInnerView: NSView?
    private weak var applicationHeaderLabel: NSTextField?
    private weak var scrollingHeaderLabel: NSTextField?
    private weak var buttonsHeaderLabel: NSTextField?
    private var scrollingHeaderCenterXConstraint: NSLayoutConstraint?
    private var buttonsHeaderCenterXConstraint: NSLayoutConstraint?
    private var clipViewFrameObserver: NSObjectProtocol?
    #if DEBUG
    var popoverPresentationObserverForTests: ((NSViewController, NSButton, Int) -> Void)?
    #endif
    private lazy var rowContextMenu: NSMenu = {
        let menu = NSMenu(title: "")
        menu.delegate = self
        return menu
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        // 为 "Running Applications" 菜单项动态创建 submenu (避免 Storyboard 中的 menu 父子关系警告)
        runningAndInstalledMenuChildrenContainer = NSMenu(title: "")
        runningAndInstalledManuItem.submenu = runningAndInstalledMenuChildrenContainer
        // 设置图标
        Utils.attachImage(to: runningAndInstalledManuItem, withImage: #imageLiteral(resourceName: "SF.wand.and.rays.inverse"))
        Utils.attachImage(to: manuallySelectFromFinderMenuItem, withImage: #imageLiteral(resourceName: "SF.tray"))
        // 扩展 [应用程序] 表格为三列 (Application / Scrolling / Buttons)
        tableView.intercellSpacing = .zero
        configureButtonsColumnAndHeader()
        if let scrollView = tableView.enclosingScrollView {
            // 多列 .inset 表格默认顶部留白 5 pt, 单列 [按键] 表格为 10 pt;
            // 补 5 pt 顶部 contentInsets 让两页首行胶囊顶距保持 10 pt 一致,
            // 同时用 scrollerInsets.top = -5 抵消滚动条下移, 使滚动条顶边与表头分割线齐平.
            if #available(macOS 11.0, *) {
                scrollView.automaticallyAdjustsContentInsets = false
                scrollView.contentInsets = NSEdgeInsets(top: 5, left: 0, bottom: 0, right: 0)
                scrollView.scrollerInsets = NSEdgeInsets(top: -5, left: 0, bottom: 0, right: 0)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: -5))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            let clipView = scrollView.contentView
            clipView.postsFrameChangedNotifications = true
            clipViewFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                self?.applyActionColumnLayout()
            }
        }
        // 设置表格代理与右键菜单
        tableView.delegate = self
        tableView.menu = rowContextMenu
        // 读取设置
        syncViewWithOptions()
        // 初始化按钮状态
        updateDelButtonState()
        // 外部通道 (CLI) 修改设置后刷新面板与列表
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally, object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let observer = clipViewFrameObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @objc private func handleExternalOptionsChange() {
        syncViewWithOptions()
        tableView.reloadData()
        toggleNoDataHint()
        updateDelButtonState()
    }
    override func viewWillAppear() {
        // 检查表格数据
        toggleNoDataHint()
        // 设置添加按钮回调
        setupAddButtonCallback()
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        // 重新计算表格尺寸并同步表头与列图标中心对齐
        tableView.tile()
        syncHeaderLabelPositions()
    }
    
    // 主添加按钮
    private func setupAddButtonCallback() {
        createButton.onMouseDown = { [weak self] _ in
            guard let self = self else { return }
            guard let sender = self.createButton else { return }
            let position = NSPoint(x: sender.frame.origin.x - 40, y: sender.frame.origin.y - 44)
            self.openRunningApplicationPanel(sender, position)
            self.tableView.reloadData()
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
        // 重新加载
        tableView.reloadData()
    }
    @IBAction func addItemFromFinderClick(_ sender: NSMenuItem) {
        // 添加
        openFileSelectionPanel()
        // 重新加载
        tableView.reloadData()
    }
    @IBAction func removeItemClick(_ sender: NSButton) {
        removeApplication(at: tableView.selectedRow)
    }

    private func removeApplication(at index: Int) {
        guard index >= 0, index < Options.shared.application.applications.count else { return }
        // 删除 (appScroll 用量清理由 LogiUsageBootstrap 的 Options 订阅自动完成)
        Options.shared.application.applications.remove(at: index)
        // 重新加载
        tableView.reloadData()
        // 立即更新空状态显示
        toggleNoDataHint()
        // 更新删除按钮状态
        updateDelButtonState()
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
    // 每一列在表格中的 identifier
    enum CellIdentifiers {
        static let applicationCell = "applicationCell"
        static let scrollingCell = "scrollingCell"
        static let buttonsCell = "buttonsCell"
    }

    private static let baseActionColumnWidth: CGFloat = 56
    private static let minActionColumnHeaderGap: CGFloat = 6
    private static let minActionColumnTrailingMargin: CGFloat = 8

    static func computeActionColumnWidth(
        scrollingTitleWidth: CGFloat,
        buttonsTitleWidth: CGFloat,
        insetMargin: CGFloat
    ) -> CGFloat {
        let minForGap = ceil((scrollingTitleWidth + buttonsTitleWidth) / 2.0 + minActionColumnHeaderGap)
        let minForRightEdge = ceil(buttonsTitleWidth - 2.0 * (insetMargin - minActionColumnTrailingMargin))
        return max(baseActionColumnWidth, minForGap, minForRightEdge)
    }

    private func configureButtonsColumnAndHeader() {
        let buttonsIdentifier = NSUserInterfaceItemIdentifier(CellIdentifiers.buttonsCell)
        if let scrollCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(CellIdentifiers.scrollingCell)) {
            scrollCol.minWidth = 44
        }
        if tableView.tableColumn(withIdentifier: buttonsIdentifier) == nil {
            let buttonsCol = NSTableColumn(identifier: buttonsIdentifier)
            buttonsCol.width = Self.baseActionColumnWidth
            buttonsCol.minWidth = 44
            buttonsCol.maxWidth = 120
            buttonsCol.resizingMask = []
            buttonsCol.title = NSLocalizedString("app_column_buttons", comment: "Application table column header: Buttons")
            tableView.addTableColumn(buttonsCol)
        }

        // 在表头内将 Scrolling 标签移至第 2 列中心, 并在第 3 列中心添加 Buttons 标签
        guard let innerHeader = tableHead.subviews.first(where: { $0 is NSVisualEffectView }) ?? tableHead else {
            return
        }
        let headerLabels = innerHeader.subviews.compactMap { $0 as? NSTextField }
        guard headerLabels.count == 2 else { return }
        let sortedLabels = headerLabels.sorted { $0.frame.minX < $1.frame.minX }
        let applicationLabel = sortedLabels[0]
        let scrollingLabel = sortedLabels[1]
        scrollingLabel.stringValue = NSLocalizedString("app_column_scrolling", comment: "Application table column header: Scrolling")
        scrollingLabel.alignment = .center

        for constraint in innerHeader.constraints {
            if (constraint.firstItem as? NSView) === scrollingLabel,
               constraint.firstAttribute == .centerX,
               constraint.secondAttribute == .centerX {
                scrollingHeaderCenterXConstraint = constraint
                break
            }
        }

        let buttonsLabel = NSTextField(labelWithString: NSLocalizedString("app_column_buttons", comment: "Application table column header: Buttons"))
        buttonsLabel.translatesAutoresizingMaskIntoConstraints = false
        buttonsLabel.font = scrollingLabel.font
        buttonsLabel.textColor = scrollingLabel.textColor
        buttonsLabel.alignment = .center
        buttonsLabel.lineBreakMode = .byClipping
        buttonsLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        innerHeader.addSubview(buttonsLabel)

        let buttonsCenterX = buttonsLabel.centerXAnchor.constraint(equalTo: innerHeader.centerXAnchor, constant: 181)
        buttonsCenterX.priority = .defaultHigh
        buttonsHeaderCenterXConstraint = buttonsCenterX
        NSLayoutConstraint.activate([
            buttonsLabel.centerYAnchor.constraint(equalTo: innerHeader.centerYAnchor),
            buttonsCenterX,
            buttonsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scrollingLabel.trailingAnchor, constant: Self.minActionColumnHeaderGap),
            buttonsLabel.trailingAnchor.constraint(lessThanOrEqualTo: innerHeader.trailingAnchor, constant: -Self.minActionColumnTrailingMargin),
        ])

        headerInnerView = innerHeader
        applicationHeaderLabel = applicationLabel
        scrollingHeaderLabel = scrollingLabel
        buttonsHeaderLabel = buttonsLabel

        applyActionColumnLayout()
    }

    private func applyActionColumnLayout() {
        guard let scrollingLabel = scrollingHeaderLabel,
              let buttonsLabel = buttonsHeaderLabel else {
            return
        }
        let insetMargin: CGFloat
        if #available(macOS 11.0, *) {
            insetMargin = 16
        } else {
            insetMargin = 0
        }
        let actionColWidth = Self.computeActionColumnWidth(
            scrollingTitleWidth: ceil(scrollingLabel.fittingSize.width),
            buttonsTitleWidth: ceil(buttonsLabel.fittingSize.width),
            insetMargin: insetMargin
        )
        let viewportWidth: CGFloat
        if let clipWidth = tableView.enclosingScrollView?.contentView.bounds.width, clipWidth > 0 {
            viewportWidth = clipWidth
        } else if let headerWidth = headerInnerView?.bounds.width, headerWidth > 0 {
            viewportWidth = headerWidth
        } else {
            viewportWidth = 450
        }
        let totalColumnsWidth = viewportWidth - insetMargin * 2
        if let appCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(CellIdentifiers.applicationCell)) {
            appCol.width = max(120, totalColumnsWidth - actionColWidth * 2)
        }
        if let scrollCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(CellIdentifiers.scrollingCell)) {
            scrollCol.width = actionColWidth
        }
        if let buttonsCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(CellIdentifiers.buttonsCell)) {
            buttonsCol.width = actionColWidth
        }
        tableView.tile()
        syncHeaderLabelPositions()
    }

    private func columnCellCenterX(at columnIndex: Int) -> CGFloat? {
        guard columnIndex >= 0, columnIndex < tableView.numberOfColumns else { return nil }
        if tableView.numberOfRows > 0 {
            let cellRect = tableView.frameOfCell(atColumn: columnIndex, row: 0)
            if cellRect.width > 0 {
                return cellRect.midX
            }
        }
        let colRect = tableView.rect(ofColumn: columnIndex)
        guard colRect.width > 0 else { return nil }
        let colWidth = tableView.tableColumns[columnIndex].width
        // On macOS 11+ inset tables, rect(ofColumn:) on the last column includes
        // trailing inset padding outside the cell view frame.
        if columnIndex == tableView.numberOfColumns - 1, colRect.width > colWidth {
            return colRect.minX + colWidth / 2.0
        }
        return colRect.midX
    }

    private func syncHeaderLabelPositions() {
        guard let innerHeader = headerInnerView,
              let scrollCenterX = columnCellCenterX(at: 1),
              let buttonsCenterX = columnCellCenterX(at: 2) else {
            return
        }
        let headerMidX = innerHeader.bounds.width > 0 ? innerHeader.bounds.midX : 225
        let scrollCenterXInHeader: CGFloat
        let buttonsCenterXInHeader: CGFloat
        if tableView.window != nil, innerHeader.window != nil {
            scrollCenterXInHeader = innerHeader.convert(NSPoint(x: scrollCenterX, y: 0), from: tableView).x
            buttonsCenterXInHeader = innerHeader.convert(NSPoint(x: buttonsCenterX, y: 0), from: tableView).x
        } else {
            scrollCenterXInHeader = scrollCenterX
            buttonsCenterXInHeader = buttonsCenterX
        }
        scrollingHeaderCenterXConstraint?.constant = scrollCenterXInHeader - headerMidX
        buttonsHeaderCenterXConstraint?.constant = buttonsCenterXInHeader - headerMidX
    }

    #if DEBUG
    func applyLocalizedHeaderTitlesForTests(application: String, scrolling: String, buttons: String) {
        applicationHeaderLabel?.stringValue = application
        scrollingHeaderLabel?.stringValue = scrolling
        buttonsHeaderLabel?.stringValue = buttons
        applyActionColumnLayout()
    }

    var headerLabelsForTests: (application: NSTextField?, scrolling: NSTextField?, buttons: NSTextField?) {
        (applicationHeaderLabel, scrollingHeaderLabel, buttonsHeaderLabel)
    }
    #endif

    // 切换无数据显示
    func toggleNoDataHint() {
        let hasData = Options.shared.application.applications.count != 0
        updateViewVisibility(view: createButton, visible: !hasData)
        updateViewVisibility(view: tableEmpty, visible: !hasData)
        updateViewVisibility(view: tableHead, visible: hasData)
        updateViewVisibility(view: tableFoot, visible: hasData)
    }
    private func updateViewVisibility(view: NSView, visible: Bool) {
        view.isHidden = !visible
        if view.window != nil {
            view.animator().alphaValue = visible ? 1 : 0
        } else {
            view.alphaValue = visible ? 1 : 0
        }
    }
    // 点击设置: 滚动
    @objc func settingScrollingButtonClick(_ sender: NSButton!) {
        presentScrollingPopover(forRow: sender.tag, from: sender)
    }
    // 点击设置: 按键 (直接复用 PreferencesButtonsViewController)
    @objc func settingButtonsButtonClick(_ sender: NSButton!) {
        presentButtonsPopover(forRow: sender.tag, from: sender)
    }

    private func actionButton(forRow row: Int, columnIdentifier: String) -> NSButton? {
        guard row >= 0, row < tableView.numberOfRows else { return nil }
        let columnIndex = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(columnIdentifier))
        guard columnIndex >= 0,
              let cell = tableView.view(atColumn: columnIndex, row: row, makeIfNecessary: true) as? NSTableCellView else {
            return nil
        }
        return cell.subviews.first(where: { $0 is NSButton }) as? NSButton
    }

    private func presentScrollingPopover(forRow row: Int, from anchorButton: NSButton) {
        guard let application = Options.shared.application.applications.get(by: row) else { return }
        let scrollingWithApplicationViewController = Utils.instantiateControllerFromStoryboard(withIdentifier: PANEL_IDENTIFIER.scrollingWithApplication) as PreferencesScrollingWithApplicationViewController
        scrollingWithApplicationViewController.updateTargetApplication(with: application)
        scrollingWithApplicationViewController.updateParentData(with: tableView, for: row)
        #if DEBUG
        popoverPresentationObserverForTests?(scrollingWithApplicationViewController, anchorButton, row)
        #endif
        present(
            scrollingWithApplicationViewController,
            asPopoverRelativeTo: anchorButton.bounds,
            of: anchorButton,
            preferredEdge: .maxX,
            behavior: .transient
        )
    }

    private func presentButtonsPopover(forRow row: Int, from anchorButton: NSButton) {
        guard let application = Options.shared.application.applications.get(by: row) else { return }
        let buttonsWithApplicationViewController = PreferencesButtonsWithApplicationViewController()
        buttonsWithApplicationViewController.updateTargetApplication(with: application)
        buttonsWithApplicationViewController.updateParentData(with: tableView, for: row)
        #if DEBUG
        popoverPresentationObserverForTests?(buttonsWithApplicationViewController, anchorButton, row)
        #endif
        present(
            buttonsWithApplicationViewController,
            asPopoverRelativeTo: anchorButton.bounds,
            of: anchorButton,
            preferredEdge: .maxX,
            behavior: .transient
        )
    }
    // 构建表格数据 (循环生成行)
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumnIdentifier = tableColumn?.identifier,
              let application = Options.shared.application.applications.get(by: row) else {
            return nil
        }
        // 生成每行的 Cell
        switch tableColumnIdentifier.rawValue {
            // 应用
            case CellIdentifiers.applicationCell:
                guard let cell = tableView.makeView(withIdentifier: tableColumnIdentifier, owner: self) as? NSTableCellView else {
                    return nil
                }
                cell.imageView?.image = application.getIcon()
                cell.imageView?.toolTip = application.path
                cell.textField?.stringValue = application.getName()
                return cell
            // 设定: 滚动
            case CellIdentifiers.scrollingCell:
                guard let cell = tableView.makeView(withIdentifier: tableColumnIdentifier, owner: self) as? NSTableCellView,
                      let button = cell.subviews.first as? NSButton else {
                    return nil
                }
                button.tag = row
                button.target = self
                button.action = #selector(settingScrollingButtonClick)
                ApplicationPolicyModeUI.applyModeButtonStyle(
                    button,
                    mode: ApplicationPolicyModeOption(scrollMode: application.scrollMode),
                    domainTitle: NSLocalizedString("app_column_scrolling", comment: "Application table column header: Scrolling")
                )
                return cell
            // 设定: 按键
            case CellIdentifiers.buttonsCell:
                let cell = makeOrReuseActionButtonCell(
                    in: tableView,
                    identifier: tableColumnIdentifier,
                    imageName: "SF.button.horizontal.top.press",
                    verticalOpticalOffset: -1.5
                )
                if let button = cell.subviews.first as? NSButton {
                    button.tag = row
                    button.target = self
                    button.action = #selector(settingButtonsButtonClick)
                    let activeCount = application.buttons.binding.filter { $0.isEnabled }.count
                    ApplicationPolicyModeUI.applyModeButtonStyle(
                        button,
                        mode: ApplicationPolicyModeOption(buttonMode: application.buttonMode),
                        domainTitle: NSLocalizedString("app_column_buttons", comment: "Application table column header: Buttons"),
                        customDetailCount: activeCount
                    )
                }
                return cell
            default: break
        }
        return nil
    }

    private func makeOrReuseActionButtonCell(
        in tableView: NSTableView,
        identifier: NSUserInterfaceItemIdentifier,
        imageName: String,
        verticalOpticalOffset: CGFloat = 0
    ) -> NSTableCellView {
        if let existing = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return existing
        }
        let initialWidth = tableView.tableColumn(withIdentifier: identifier)?.width ?? Self.baseActionColumnWidth
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 44))
        cell.identifier = identifier
        let button = NSButton(frame: .zero)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = .roundRect
        button.isBordered = false
        button.image = NSImage(named: NSImage.Name(imageName))
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.title = ""
        cell.addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 39),
            button.heightAnchor.constraint(equalToConstant: 22),
            button.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: verticalOpticalOffset),
        ])
        return cell
    }
    // 行高 (与 [按键] 页保持一致的 44 pt 步距和首行顶距)
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        return 44
    }
    // 行数
    func numberOfRows(in tableView: NSTableView) -> Int {
        return Options.shared.application.applications.count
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === rowContextMenu else { return }
        populateRowContextMenu(menu, forRow: tableView.clickedRow)
    }

    func populateRowContextMenu(_ menu: NSMenu, forRow row: Int) {
        menu.removeAllItems()
        guard row >= 0, let application = Options.shared.application.applications.get(by: row) else {
            return
        }
        let scrollingItem = NSMenuItem(
            title: NSLocalizedString("app_column_scrolling", comment: "Application table column header: Scrolling"),
            action: #selector(openScrollingContextMenuItemClick(_:)),
            keyEquivalent: ""
        )
        scrollingItem.target = self
        scrollingItem.representedObject = application
        menu.addItem(scrollingItem)

        let buttonsItem = NSMenuItem(
            title: NSLocalizedString("app_column_buttons", comment: "Application table column header: Buttons"),
            action: #selector(openButtonsContextMenuItemClick(_:)),
            keyEquivalent: ""
        )
        buttonsItem.target = self
        buttonsItem.representedObject = application
        menu.addItem(buttonsItem)

        menu.addItem(.separator())

        let removeItem = NSMenuItem(
            title: NSLocalizedString("Remove", comment: "Context menu item to remove a table row"),
            action: #selector(removeContextMenuItemClick(_:)),
            keyEquivalent: ""
        )
        if #available(macOS 11.0, *) {
            removeItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        }
        removeItem.target = self
        removeItem.representedObject = application
        menu.addItem(removeItem)
    }

    private func resolvedApplicationIndex(for application: Application) -> Int? {
        let elements = Options.shared.application.applications.allElements
        return elements.firstIndex(where: { $0 === application })
            ?? elements.firstIndex(where: { $0.path == application.path })
    }

    @objc private func openScrollingContextMenuItemClick(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? Application else { return }
        // 等右键菜单收起后再在目标行滚动图标处弹出 transient popover, 避免菜单关闭中断 popover
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let index = self.resolvedApplicationIndex(for: application) else { return }
            self.tableView.scrollRowToVisible(index)
            guard let anchor = self.actionButton(forRow: index, columnIdentifier: CellIdentifiers.scrollingCell) else { return }
            anchor.tag = index
            self.presentScrollingPopover(forRow: index, from: anchor)
        }
    }

    @objc private func openButtonsContextMenuItemClick(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? Application else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let index = self.resolvedApplicationIndex(for: application) else { return }
            self.tableView.scrollRowToVisible(index)
            guard let anchor = self.actionButton(forRow: index, columnIdentifier: CellIdentifiers.buttonsCell) else { return }
            anchor.tag = index
            self.presentButtonsPopover(forRow: index, from: anchor)
        }
    }

    @objc private func removeContextMenuItemClick(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? Application,
              let index = resolvedApplicationIndex(for: application) else { return }
        removeApplication(at: index)
    }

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
    
    // 添加应用 (Copy-on-Fork: 以当前全局滚动与按键设置深拷贝作为初始草案; 已存在路径直接选中不覆写原配置)
    func appendApplicationWith(path: String, bundleIdentifier: String? = nil) {
        if let existingIndex = Options.shared.application.applications.allElements.firstIndex(where: { $0.path == path }) {
            tableView.selectRowIndexes(IndexSet(integer: existingIndex), byExtendingSelection: false)
            tableView.scrollRowToVisible(existingIndex)
            return
        }
        let resolvedBundleID = bundleIdentifier ?? Bundle(path: path)?.bundleIdentifier
        let application = Application(
            path: path,
            bundleIdentifier: resolvedBundleID,
            scroll: Options.shared.scroll,
            buttons: Options.shared.buttons
        )
        Options.shared.application.applications.append(application)
        tableView.reloadData()
        toggleNoDataHint()
    }
    @objc func appendApplicationWithRunningApplication(_ sender: NSMenuItem!) {
        guard let runningApplication = sender.representedObject as? NSRunningApplication else { return }
        guard let executablePath = runningApplication.executableURL?.path else { return }
        appendApplicationWith(path: executablePath, bundleIdentifier: runningApplication.bundleIdentifier)
    }
}
