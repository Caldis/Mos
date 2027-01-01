//
//  PreferencesButtonsViewController.swift
//  Mos
//  按钮绑定配置界面
//  Created by Claude on 2025/8/10.
//  Copyright © 2025年 Caldis. All rights reserved.
//

import Cocoa

class PreferencesButtonsViewController: NSViewController, ButtonOptionsContextProviding {

    // MARK: - Target Application (nil = global Buttons tab)
    var currentTargetApplication: Application? {
        didSet {
            if isViewLoaded {
                stopActiveInteractions()
                loadOptionsToView()
            }
        }
    }
    var onBindingsChanged: (() -> Void)?

    // MARK: - Recorder
    private var recorder = KeyRecorder()

    // MARK: - Data
    private var buttonBindings: [ButtonBinding] = []
    private var currentOpenTargetPopover: OpenTargetConfigPopover?
    private var pendingRecordedCommitWorkItem: DispatchWorkItem?
    private var pendingRecordedCommitAction: (() -> Void)?
    private weak var emptyTitleLabel: NSTextField?
    private weak var emptySubtitleLabel: NSTextField?
    private var tableEmptyTopConstraint: NSLayoutConstraint?
    private var tableEmptyCenterYConstraint: NSLayoutConstraint?
    private var defaultEmptyTitle: String = ""
    private var defaultEmptySubtitle: String = ""
    private lazy var rowContextMenu: NSMenu = {
        let menu = NSMenu(title: "")
        menu.delegate = self
        return menu
    }()

    // MARK: - UI Elements
    private let debounceRow = NSStackView()
    private let debounceField = NSTextField()
    private let debounceStepper = NSStepper()

    // 表格
    @IBOutlet weak var tableHead: NSVisualEffectView!
    @IBOutlet weak var tableView: NSTableView!
    @IBOutlet weak var tableEmpty: NSView!
    @IBOutlet weak var tableFoot: NSView!
    // 按钮
    @IBOutlet weak var createButton: PrimaryButton!
    @IBOutlet weak var addButton: NSButton!
    @IBOutlet weak var delButton: NSButton!
    // Logi HID 活动指示器 (底部右下角 spinner, 仅与 UI 呈现相关, 不参与业务逻辑判定)
    @IBOutlet weak var activityIndicator: NSProgressIndicator!

    // MARK: - Activity Indicator State (UI-only)
    /// 最短可见时长 (秒): 防止快速结束的查询让 spinner 只闪一下造成困惑.
    private static let activityIndicatorMinVisibleDuration: TimeInterval = 0.5
    /// popover 可见时的轮询间隔 (秒); 只在 popover show 期间开启, 关闭即停.
    private static let activityPopoverPollInterval: TimeInterval = 0.25
    /// 热区 overlay 尺寸 (pt). spinner 本身只有 12pt, 直接作为 hover 热区太小;
    /// 和冲突图标 ButtonTableCellView.conflictHitSize=28 取齐, hover 体验一致.
    private static let activityHitSize: CGFloat = 28
    /// 透明热区容器, 覆盖在 spinner 中心位置, 承担 tracking area — spinner 本身不做事件.
    private var activityHitOverlay: NSView?
    /// spinner 开始动画的时间戳 (主线程读写).
    private var activityIndicatorShownAt: Date?
    /// busy 翻回 false 但未满最短时长时的延迟停止任务; 若中途再次 busy=true 则取消.
    private var pendingActivityStopWorkItem: DispatchWorkItem?
    /// hover popover 与其 content VC (懒创建, 仅在首次 hover 时产生).
    /// content VC 复用 AdaptivePopover, 自动算尺寸 — 本 VC 只管文案更新.
    private var activityPopover: NSPopover?
    private var activityPopoverContent: ActivityPopoverViewController?
    /// popover 展示期间的轮询 timer; 关闭时必须 invalidate.
    private var activityPopoverPollTimer: Timer?
    /// spinner 上的 tracking area, bounds 变化时需重建.
    private var activityTrackingArea: NSTrackingArea?

    override func viewDidLoad() {
        super.viewDidLoad()
        // 缓存空态标题/副标题的原始 Storyboard 本地化文案, 供全局与自定义空态恢复
        captureEmptyStateLabels()
        captureEmptyStateConstraints()
        // 设置代理与右键菜单
        recorder.delegate = self
        tableView.delegate = self
        tableView.dataSource = self
        tableView.menu = rowContextMenu
        tableView.intercellSpacing = .zero
        syncColumnWidthToViewport()
        setupDebounceControl()
        // 读取设置
        loadOptionsToView()
        // 指示器: tooltip + 订阅 Manager 活动状态变化通知
        setupActivityIndicator()
        // 外部通道 (CLI) 修改设置后刷新面板
        // 注意方向: 此处必须用 loadOptionsToView (Options → 视图);
        // syncViewWithOptions 是反向写入, 会拿旧视图数据覆盖外部改动
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally, object: nil
        )
    }

    @objc private func handleExternalOptionsChange() {
        loadOptionsToView()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        // 检查表格数据与可编辑态
        loadOptionsToView()
        // 设置录制按钮回调
        setupRecordButtonCallback()
        // 触发一次冲突状态刷新 (30s 内最多跑一次,异步)
        LogiCenter.shared.refreshReportingStates()
        // 面板出现时同步一次当前 busy 状态, 避免错过此前发出的通知
        syncActivityIndicatorWithManager()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        syncColumnWidthToViewport()
        tableView.tile()
    }

    private func syncColumnWidthToViewport() {
        guard let column = tableView.tableColumns.first else { return }
        let insetMargin: CGFloat
        if #available(macOS 11.0, *) {
            insetMargin = 16
        } else {
            insetMargin = 0
        }
        let viewportWidth: CGFloat
        if let clipWidth = tableView.enclosingScrollView?.contentView.bounds.width, clipWidth > 0 {
            viewportWidth = clipWidth
        } else if tableHead.bounds.width > 0 {
            viewportWidth = tableHead.bounds.width
        } else {
            viewportWidth = 450
        }
        let targetWidth = max(120, viewportWidth - insetMargin * 2)
        if abs(column.width - targetWidth) > 0.5 {
            column.width = targetWidth
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopActiveInteractions(flushPendingRecord: true)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        pendingActivityStopWorkItem?.cancel()
        pendingRecordedCommitWorkItem?.cancel()
        activityPopoverPollTimer?.invalidate()
        activityPopover?.performClose(nil)
        currentOpenTargetPopover?.hide()
    }

    func stopActiveInteractions(flushPendingRecord: Bool = false) {
        if flushPendingRecord {
            flushPendingRecordedCommitIfNeeded()
        } else {
            cancelPendingRecordedCommit()
        }
        recorder.stopRecording()
        currentOpenTargetPopover?.hide()
        currentOpenTargetPopover = nil
        closeActivityPopoverIfNeeded()
        if isViewLoaded {
            for row in 0..<tableView.numberOfRows {
                if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ButtonTableCellView {
                    cell.stopActiveRecordingIfNeeded()
                }
            }
        }
    }

    func flushPendingRecordedCommitIfNeeded() {
        pendingRecordedCommitWorkItem?.cancel()
        pendingRecordedCommitWorkItem = nil
        if let commit = pendingRecordedCommitAction {
            pendingRecordedCommitAction = nil
            commit()
        }
    }

    private func cancelPendingRecordedCommit() {
        pendingRecordedCommitWorkItem?.cancel()
        pendingRecordedCommitWorkItem = nil
        pendingRecordedCommitAction = nil
    }

    // 添加
    @IBAction func addItemClick(_ sender: NSButton) {
        guard canEditButtonBindings() else { return }
        recorder.startRecording(from: sender)
    }
    // 删除
    @IBAction func removeItemClick(_ sender: NSButton) {
        guard canEditButtonBindings() else { return }
        // 确保选择了行
        let selectedRow = tableView.selectedRow
        guard selectedRow >= 0, selectedRow < buttonBindings.count else { return }
        // 统一通过 removeButtonBinding 处理删除逻辑
        let binding = buttonBindings[selectedRow]
        removeButtonBinding(id: binding.id)
    }
}

/**
 * 数据持久化
 **/
extension PreferencesButtonsViewController {
    private func setupDebounceControl() {
        let title = NSLocalizedString("Side button debounce", comment: "Time in milliseconds to ignore side button bounce after release")
        let label = NSTextField(labelWithString: title)
        let unit = NSTextField(labelWithString: "ms")
        let range = OPTIONS_BUTTONS_DEFAULT.debounceRange
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        debounceField.formatter = formatter
        debounceField.alignment = .right
        debounceField.cell?.sendsActionOnEndEditing = true
        debounceStepper.minValue = range.lowerBound
        debounceStepper.maxValue = range.upperBound
        debounceStepper.valueWraps = false
        for control in [label, debounceField, unit] {
            control.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        for control: NSControl in [debounceField, debounceStepper] {
            control.controlSize = .small
            control.target = self
            control.action = #selector(changeDebounce(_:))
            control.setAccessibilityLabel(title)
        }
        debounceRow.orientation = .horizontal
        debounceRow.alignment = .centerY
        debounceRow.spacing = 5
        debounceRow.toolTip = NSLocalizedString("Ignore repeated side button actions after release. Set to 0 to turn off.", comment: "Side button debounce tooltip")
        [label, debounceField, debounceStepper, unit].forEach { debounceRow.addArrangedSubview($0) }
        debounceRow.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(debounceRow)
        NSLayoutConstraint.activate([
            debounceField.widthAnchor.constraint(equalToConstant: 50),
            debounceRow.centerYAnchor.constraint(equalTo: tableFoot.centerYAnchor),
            debounceRow.leadingAnchor.constraint(greaterThanOrEqualTo: delButton.trailingAnchor, constant: 8),
            debounceRow.trailingAnchor.constraint(equalTo: activityIndicator.leadingAnchor, constant: -16)
        ])
    }

    @objc private func changeDebounce(_ sender: NSControl) {
        guard currentTargetApplication == nil else { return }
        let value = sender.doubleValue
        if OPTIONS_BUTTONS_DEFAULT.debounceRange.contains(value) {
            Options.shared.buttons.debounceMs = value
        }
        refreshDebounceControl()
    }

    private func refreshDebounceControl() {
        debounceRow.isHidden = currentTargetApplication != nil
        debounceField.doubleValue = Options.shared.buttons.debounceMs
        debounceStepper.doubleValue = Options.shared.buttons.debounceMs
    }

    // 从 Options (全局或目标应用) 加载到界面
    func loadOptionsToView() {
        refreshDebounceControl()
        if !canEditButtonBindings() {
            stopActiveInteractions()
        }
        buttonBindings = effectiveDisplayedButtonBindings()
        updateEmptyStateCopy()
        applyEditabilityState()
        tableView.reloadData()
        toggleNoDataHint()
        updateDelButtonState()
    }

    // 保存界面到 Options (全局或目标应用草案)
    // 缓存失效与 HID++ divert 用量同步由 Options 订阅自动完成 (ButtonUtils / LogiUsageBootstrap)
    func syncViewWithOptions() {
        guard canEditButtonBindings() else { return }
        persistButtonBindings(buttonBindings)
        onBindingsChanged?()
    }

    // 更新删除按钮状态
    func updateDelButtonState() {
        delButton.isEnabled = canEditButtonBindings() && tableView.selectedRow != -1
    }

    private func captureEmptyStateLabels() {
        let labels = tableEmpty.subviews.compactMap { $0 as? NSTextField }
            .sorted { ($0.font?.pointSize ?? 0) > ($1.font?.pointSize ?? 0) }
        if labels.count >= 2 {
            emptyTitleLabel = labels[0]
            emptySubtitleLabel = labels[1]
            defaultEmptyTitle = labels[0].stringValue
            defaultEmptySubtitle = labels[1].stringValue
        }
    }

    private func captureEmptyStateConstraints() {
        tableEmptyTopConstraint = view.constraints.first { constraint in
            (constraint.firstItem === tableEmpty && constraint.firstAttribute == .top)
                || (constraint.secondItem === tableEmpty && constraint.secondAttribute == .top)
        }
        tableEmptyCenterYConstraint = tableEmpty.centerYAnchor.constraint(equalTo: view.centerYAnchor)
    }

    private func updateEmptyStateVerticalAlignment(centered: Bool) {
        guard let topConstraint = tableEmptyTopConstraint,
              let centerYConstraint = tableEmptyCenterYConstraint else { return }
        if centered {
            topConstraint.isActive = false
            centerYConstraint.isActive = true
        } else {
            centerYConstraint.isActive = false
            topConstraint.isActive = true
        }
    }

    private func updateEmptyStateCopy() {
        guard let titleLabel = emptyTitleLabel, let subtitleLabel = emptySubtitleLabel else { return }
        guard let mode = targetApplicationButtonMode() else {
            titleLabel.stringValue = defaultEmptyTitle
            subtitleLabel.stringValue = defaultEmptySubtitle
            return
        }
        switch mode {
        case .custom:
            titleLabel.stringValue = defaultEmptyTitle
            subtitleLabel.stringValue = defaultEmptySubtitle
        case .inherit:
            titleLabel.stringValue = NSLocalizedString(
                "app_buttons_inherit_empty_title",
                comment: "Empty state title when app inherits empty global button bindings"
            )
            subtitleLabel.stringValue = NSLocalizedString(
                "app_buttons_inherit_empty_subtitle",
                comment: "Empty state subtitle when app inherits empty global button bindings"
            )
        case .disabled:
            titleLabel.stringValue = NSLocalizedString(
                "app_buttons_disabled_title",
                comment: "Empty state title when button remapping is disabled for an app"
            )
            subtitleLabel.stringValue = NSLocalizedString(
                "app_buttons_disabled_subtitle",
                comment: "Empty state subtitle when button remapping is disabled for an app"
            )
        }
    }

    private func applyEditabilityState() {
        let editable = canEditButtonBindings()
        addButton.isEnabled = editable
        createButton.isEnabled = editable
        tableView.isEnabled = editable
        if !editable {
            tableView.deselectAll(nil)
        }
    }

    // 设置录制按钮回调
    private func setupRecordButtonCallback() {
        createButton.onMouseDown = { [weak self] target in
            guard let self = self, self.canEditButtonBindings() else { return }
            self.recorder.startRecording(from: target)
        }
    }
    
    private func addRecordedEvent(_ event: InputEvent, isDuplicate: Bool) {
        guard canEditButtonBindings() else { return }
        let recordedEvent = normalizedRecordedEventForButtonBinding(from: event)
        let normalizedDuplicate = buttonBindings.contains(where: { $0.triggerEvent == recordedEvent })

        if normalizedDuplicate {
            if let existing = buttonBindings.first(where: { $0.triggerEvent == recordedEvent }) {
                highlightExistingRow(with: existing.id)
            }
            return
        }

        let binding = ButtonBinding(triggerEvent: recordedEvent, systemShortcutName: "", isEnabled: false)
        buttonBindings.append(binding)
        tableView.reloadData()
        toggleNoDataHint()
        notifyBLEHIDPPUnstableIfNeeded(for: recordedEvent)
        syncViewWithOptions()
    }

    private func notifyBLEHIDPPUnstableIfNeeded(for event: RecordedEvent) {
        guard event.type == .mouse,
              LogiCenter.shared.isLogiCode(event.code) else { return }
        let status = ButtonCapturePresentationStatus.from(
            LogiCenter.shared.buttonCaptureDiagnosis(forMosCode: event.code)
        )
        guard status == .bleHIDPPUnstable else { return }
        LogiCenter.shared.showBLEHIDPPUnstableToast(forMosCode: event.code)
    }

    // 高亮已存在的行 (用于重复录制的视觉反馈)
    private func highlightExistingRow(with id: UUID) {
        guard let row = buttonBindings.firstIndex(where: { $0.id == id }) else { return }
        tableView.deselectAll(nil)
        tableView.scrollRowToVisible(row)
        if let cellView = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ButtonTableCellView {
            cellView.highlight()
        }
    }

    // 删除按钮绑定
    func removeButtonBinding(id: UUID) {
        guard canEditButtonBindings() else { return }
        stopActiveInteractions()
        buttonBindings.removeAll(where: { $0.id == id })
        tableView.reloadData()
        toggleNoDataHint()
        syncViewWithOptions()
        updateDelButtonState()
    }

    /// 更新按钮绑定
    /// - Parameters:
    ///   - id: 绑定记录的唯一标识
    ///   - shortcut: 系统快捷键对象,nil 表示清除绑定
    func updateButtonBinding(id: UUID, with shortcut: SystemShortcut.Shortcut?) {
        guard canEditButtonBindings() else { return }
        guard let index = buttonBindings.firstIndex(where: { $0.id == id }) else { return }

        let oldBinding = buttonBindings[index]

        let updatedBinding: ButtonBinding
        if let shortcut = shortcut {
            // 绑定快捷键:直接使用快捷键的 identifier
            updatedBinding = ButtonBinding(
                id: oldBinding.id,
                triggerEvent: oldBinding.triggerEvent,
                systemShortcutName: shortcut.identifier,
                isEnabled: true
            )
        } else {
            // 清除绑定:保持触发事件,清空快捷键名称并禁用
            updatedBinding = ButtonBinding(
                id: oldBinding.id,
                triggerEvent: oldBinding.triggerEvent,
                systemShortcutName: "",
                isEnabled: false
            )
        }

        buttonBindings[index] = updatedBinding
        syncViewWithOptions()
    }

    /// 更新按钮绑定 (自定义快捷键)
    func updateButtonBinding(id: UUID, withCustomName name: String) {
        guard canEditButtonBindings() else { return }
        guard let index = buttonBindings.firstIndex(where: { $0.id == id }) else { return }
        let old = buttonBindings[index]
        buttonBindings[index] = ButtonBinding(
            id: old.id,
            triggerEvent: old.triggerEvent,
            systemShortcutName: name,
            isEnabled: true,
            createdAt: old.createdAt
        )
        syncViewWithOptions()
    }

    /// 更新按钮绑定 ("打开应用" 动作)
    func updateButtonBinding(id: UUID, withOpenTarget payload: OpenTargetPayload) {
        guard canEditButtonBindings() else { return }
        guard let index = buttonBindings.firstIndex(where: { $0.id == id }) else { return }
        let old = buttonBindings[index]
        buttonBindings[index] = ButtonBinding(
            id: old.id,
            triggerEvent: old.triggerEvent,
            openTarget: payload,
            isEnabled: true,
            createdAt: old.createdAt
        )
        syncViewWithOptions()
        tableView.reloadData()
    }

    func replaceButtonBinding(_ binding: ButtonBinding) {
        guard canEditButtonBindings() else { return }
        guard buttonBindings.contains(where: { $0.id == binding.id }) else { return }
        buttonBindings = ButtonBindingReplacement.replacing(binding, in: buttonBindings)
        tableView.reloadData()
        toggleNoDataHint()
        syncViewWithOptions()
    }

    private func presentOpenTargetPopover(forBindingID id: UUID) {
        guard canEditButtonBindings() else { return }
        guard let index = buttonBindings.firstIndex(where: { $0.id == id }) else { return }
        guard let row = tableView.row(forBinding: id, in: buttonBindings) else { return }
        guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ButtonTableCellView else { return }

        let existing = buttonBindings[index].openTarget

        let popover = OpenTargetConfigPopover()
        currentOpenTargetPopover = popover
        popover.onCommit = { [weak self] payload in
            self?.updateButtonBinding(id: id, withOpenTarget: payload)
            self?.currentOpenTargetPopover = nil
        }
        popover.onCancel = { [weak self] in
            self?.currentOpenTargetPopover = nil
        }
        popover.show(at: cell.actionPopUpButton, existing: existing)
    }
}

/**
 * 表格区域渲染及操作
 **/
extension PreferencesButtonsViewController: NSTableViewDelegate, NSTableViewDataSource {
    // 无数据
    func toggleNoDataHint() {
        let hasData = !buttonBindings.isEmpty
        let canEdit = canEditButtonBindings()
        let showsCreateButton = !hasData && canEdit
        updateViewVisibility(view: createButton, visible: showsCreateButton)
        updateViewVisibility(view: tableEmpty, visible: !hasData)
        updateViewVisibility(view: tableHead, visible: hasData)
        updateViewVisibility(view: tableFoot, visible: hasData)
        updateEmptyStateVerticalAlignment(centered: !hasData && !showsCreateButton)
    }
    private func updateViewVisibility(view: NSView, visible: Bool) {
        view.isHidden = !visible
        if view.window != nil {
            view.animator().alphaValue = visible ? 1 : 0
        } else {
            view.alphaValue = visible ? 1 : 0
        }
    }
    
    // 表格数据源
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumnIdentifier = tableColumn?.identifier else { return nil }

        // 创建 Cell
        if let cell = tableView.makeView(withIdentifier: tableColumnIdentifier, owner: self) as? ButtonTableCellView {
            let binding = buttonBindings[row]

            cell.configure(
                with: binding,
                isEditable: canEditButtonBindings(),
                onShortcutSelected: { [weak self] shortcut in
                    self?.updateButtonBinding(id: binding.id, with: shortcut)
                },
                onCustomShortcutRecorded: { [weak self] customName in
                    self?.updateButtonBinding(id: binding.id, withCustomName: customName)
                },
                onOpenTargetSelectionRequested: { [weak self] in
                    self?.presentOpenTargetPopover(forBindingID: binding.id)
                },
                onDeleteRequested: { [weak self] in
                    self?.removeButtonBinding(id: binding.id)
                },
                onBindingUpdated: { [weak self] updated in
                    self?.replaceButtonBinding(updated)
                }
            )
            return cell
        }

        return nil
    }
    
    // 行高
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        return 44
    }
    
    // 行数
    func numberOfRows(in tableView: NSTableView) -> Int {
        return buttonBindings.count
    }

    // 选择变化
    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDelButtonState()
    }

    // Type Selection 支持
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard row < buttonBindings.count else { return nil }
        let components = buttonBindings[row].triggerEvent.displayComponents
        // 去掉第一项（修饰键），只保留实际按键用于匹配
        let keyOnly = components.count > 1 ? Array(components.dropFirst()) : components
        return keyOnly.joined(separator: " ")
    }
}

// MARK: - Logi Activity Indicator
extension PreferencesButtonsViewController {
    /// 一次性配置: tooltip + tracking area + 订阅 Manager 的活动状态通知.
    /// 通知回调 (main-thread post) 直接驱动 NSProgressIndicator, 不做任何 HID 查询,
    /// 保证视图层与检测逻辑彻底解耦.
    fileprivate func setupActivityIndicator() {
        // 不设 toolTip: 自定义 NSPopover 信息更丰富 (phase / 设备 / 进度),
        // 两者并存会在 hover 时同时弹出系统黄色 tooltip + popover, 视觉冲突.
        activityIndicator.isDisplayedWhenStopped = false
        // 程序化加一个 28pt 透明热区 overlay 覆盖 spinner 中心 (对齐 ButtonTableCellView 的 conflictHitSize=28).
        // spinner 改 mini (12pt) 后热区需独立外扩, 否则 hover 很难命中.
        setupActivityHitOverlay()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleActivityStateChanged(_:)),
            name: LogiCenter.activityChanged,
            object: nil
        )
    }

    /// 在 spinner 中心覆盖一个不绘制内容的 NSView 做热区载体, tracking area 挂它上面.
    /// overlay 一次性加入 root view, 约束跟随 spinner center, 生命周期与 VC 一致, 无需 layout 回调重建.
    private func setupActivityHitOverlay() {
        let overlay = NSView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.centerXAnchor.constraint(equalTo: activityIndicator.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: activityIndicator.centerYAnchor),
            overlay.widthAnchor.constraint(equalToConstant: Self.activityHitSize),
            overlay.heightAnchor.constraint(equalToConstant: Self.activityHitSize)
        ])
        activityHitOverlay = overlay

        let area = NSTrackingArea(
            rect: .zero,  // .inVisibleRect 模式下忽略 rect, 自动用 overlay 可见区域
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        overlay.addTrackingArea(area)
        activityTrackingArea = area
    }

    @objc private func handleActivityStateChanged(_ note: Notification) {
        syncActivityIndicatorWithManager()
    }

    /// 把当前 Manager.isBusy 映射到 spinner 的可见性, 带 500ms 最短显示;
    /// 同时把 busy=false 同步到 popover (若正在展示, 立即关闭).
    fileprivate func syncActivityIndicatorWithManager() {
        let busy = LogiCenter.shared.isBusy
        if busy {
            pendingActivityStopWorkItem?.cancel()
            pendingActivityStopWorkItem = nil
            if activityIndicatorShownAt == nil {
                activityIndicatorShownAt = Date()
                activityIndicator.startAnimation(nil)
            }
        } else {
            // 用户要求: loading 结束时 popover 同步回收 (即使还在 hover).
            closeActivityPopoverIfNeeded()
            scheduleActivityIndicatorStop()
        }
    }

    private func scheduleActivityIndicatorStop() {
        guard let shownAt = activityIndicatorShownAt else { return }
        let elapsed = Date().timeIntervalSince(shownAt)
        let minDuration = Self.activityIndicatorMinVisibleDuration
        if elapsed >= minDuration {
            stopActivityIndicatorNow()
            return
        }
        pendingActivityStopWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopActivityIndicatorNow()
        }
        pendingActivityStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (minDuration - elapsed), execute: work)
    }

    private func stopActivityIndicatorNow() {
        pendingActivityStopWorkItem = nil
        activityIndicatorShownAt = nil
        activityIndicator.stopAnimation(nil)
    }

    // MARK: - Hover Popover

    override func mouseEntered(with event: NSEvent) {
        // 只对 spinner 的 tracking area 响应; 其他未来可能加的 tracking 不干扰.
        guard event.trackingArea === activityTrackingArea else {
            super.mouseEntered(with: event)
            return
        }
        // 不忙时不弹 (即便 tracking area 理论上已 hidden 了也兜一层)
        guard LogiCenter.shared.isBusy else { return }
        showActivityPopover()
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === activityTrackingArea else {
            super.mouseExited(with: event)
            return
        }
        closeActivityPopoverIfNeeded()
    }

    /// 参考 `ButtonTableCellView.showConflictPopover` 的极简模式:
    /// - 每次 hover 进入新建一个 NSPopover, 不复用;
    /// - 用 `conflictPopover == nil` 作为互斥守卫;
    /// - hide 时同步 `close() + popover = nil`, 不依赖 delegate 回调.
    /// 这样避免 `performClose` 关闭动画或 `.transient` 自动行为引入的中间态,
    /// 用户 mouseExit 后立即重入时 guard 放行, popover 能即刻出现.
    private func showActivityPopover() {
        guard activityPopover == nil else { return }
        let popover = makeActivityPopover()
        activityPopover = popover
        refreshActivityPopoverContent()
        popover.show(relativeTo: activityIndicator.bounds,
                     of: activityIndicator,
                     preferredEdge: .maxY)
        // 打开轮询 (main RunLoop .common, menu tracking 期间也保持节奏);
        // 关闭由 closeActivityPopoverIfNeeded 统一收口, 不依赖 popoverDidClose.
        let timer = Timer(timeInterval: Self.activityPopoverPollInterval, repeats: true) { [weak self] _ in
            self?.refreshActivityPopoverContent()
        }
        RunLoop.main.add(timer, forMode: .common)
        activityPopoverPollTimer = timer
    }

    private func closeActivityPopoverIfNeeded() {
        activityPopoverPollTimer?.invalidate()
        activityPopoverPollTimer = nil
        activityPopover?.close()
        activityPopover = nil
        activityPopoverContent = nil
    }

    /// 从 Manager 拉快照并渲染. 没有活跃 session 时展示兜底文案 (过渡态).
    /// 尺寸自适应完全由 AdaptivePopover (content VC 的父类) 负责, 本方法只推文案.
    private func refreshActivityPopoverContent() {
        guard let content = activityPopoverContent else { return }
        let summary = LogiCenter.shared.currentActivitySummary
        content.setMessage(Self.formatActivitySummary(summary))
    }

    /// 聚合多个 session 成一行或多行简短文字.
    /// 单设备: "正在刷新冲突状态 · MX Master 3S · 5/12"
    /// 多设备: 每个设备一行
    private static func formatActivitySummary(_ summary: [SessionActivityStatus]) -> String {
        guard !summary.isEmpty else {
            return NSLocalizedString("button_activity_popover_fallback",
                                     comment: "Shown when busy state ends while popover is closing")
        }
        return summary.map { status -> String in
            let phaseLabel: String
            switch status.phase {
            case .discovery:
                phaseLabel = NSLocalizedString("button_activity_phase_discovery",
                                               comment: "Phase: initial handshake / feature discovery")
            case .reportingQuery:
                phaseLabel = NSLocalizedString("button_activity_phase_reporting",
                                               comment: "Phase: refreshing per-button conflict state")
            }
            var line = "\(phaseLabel) · \(status.deviceName)"
            if let progress = status.progress {
                line += " · \(progress.current)/\(progress.total)"
            }
            return line
        }.joined(separator: "\n")
    }

    private func makeActivityPopover() -> NSPopover {
        let popover = NSPopover()
        // .applicationDefined: 开合完全由 mouseEnter/Exit 控制, 无点击外部自动关闭的副作用,
        // 和 ButtonTableCellView 冲突图标 popover 行为对齐.
        popover.behavior = .applicationDefined
        popover.animates = true
        let content = ActivityPopoverViewController()
        popover.contentViewController = content
        activityPopoverContent = content
        return popover
    }
}

private extension NSTableView {
    func row(forBinding id: UUID, in bindings: [ButtonBinding]) -> Int? {
        return bindings.firstIndex(where: { $0.id == id })
    }
}

// MARK: - EventRecorderDelegate
extension PreferencesButtonsViewController: KeyRecorderDelegate {
    func validateRecordedEvent(_ recorder: KeyRecorder, event: InputEvent) -> Bool {
        let recordedEvent = normalizedRecordedEventForButtonBinding(from: event)
        return !buttonBindings.contains(where: { $0.triggerEvent == recordedEvent })
    }

    func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
        cancelPendingRecordedCommit()
        let commitAction: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.pendingRecordedCommitWorkItem = nil
            self.pendingRecordedCommitAction = nil
            self.addRecordedEvent(event, isDuplicate: isDuplicate)
        }
        // 仅非重复录制需要保留待提交闭包, 切换模式或关窗时提前落盘不丢刚录好的按键
        if !isDuplicate {
            pendingRecordedCommitAction = commitAction
        }
        let work = DispatchWorkItem(block: commitAction)
        pendingRecordedCommitWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + KeyRecorder.recordingFeedbackDelay(isDuplicate: isDuplicate),
            execute: work
        )
    }

    private func normalizedRecordedEventForButtonBinding(from event: InputEvent) -> RecordedEvent {
        let recordedEvent = RecordedEvent(from: event)
        let diagnosis = LogiCenter.shared.buttonCaptureDiagnosis(forMosCode: event.code)
        return recordedEvent.normalizedForButtonBinding(diagnosis: diagnosis)
    }
}

// MARK: - Row Context Menu
extension PreferencesButtonsViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === rowContextMenu else { return }
        populateRowContextMenu(menu, forRow: tableView.clickedRow)
    }

    func populateRowContextMenu(_ menu: NSMenu, forRow row: Int) {
        menu.removeAllItems()
        guard canEditButtonBindings(), row >= 0, row < buttonBindings.count else {
            return
        }
        let binding = buttonBindings[row]
        let removeItem = NSMenuItem(
            title: NSLocalizedString("Remove", comment: "Context menu item to remove a table row"),
            action: #selector(removeContextMenuItemClick(_:)),
            keyEquivalent: ""
        )
        if #available(macOS 11.0, *) {
            removeItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        }
        removeItem.target = self
        removeItem.representedObject = binding.id
        menu.addItem(removeItem)
    }

    @objc private func removeContextMenuItemClick(_ sender: NSMenuItem) {
        guard canEditButtonBindings(), let id = sender.representedObject as? UUID else { return }
        removeButtonBinding(id: id)
    }
}
