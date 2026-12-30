//
//  PreferencesButtonsWithApplicationViewController.swift
//  Mos
//  分应用按键设置弹窗容器: 顶部展示应用身份与三态策略切换, 下方直接嵌入复用 PreferencesButtonsViewController.
//

import Cocoa

class PreferencesButtonsWithApplicationViewController: NSViewController {

    // Parent view
    private weak var parentTableView: NSTableView?
    private var parentTableRow: Int?
    // Target application
    private var currentTargetApplication: Application?
    private(set) var currentContentViewController: PreferencesButtonsViewController?

    // UI Elements
    private(set) var currentTargetApplicationIcon: NSImageView!
    private(set) var currentTargetApplicationName: NSTextField!
    private(set) var modePopUpButton: NSPopUpButton!
    private var headerBox: NSBox!

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 450, height: 391))
        root.blendingMode = .behindWindow
        if #available(macOS 10.14, *) {
            root.material = .toolTip
        } else {
            root.material = .popover
        }
        root.state = .active
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHeaderBox()
        embedButtonsViewController()
        syncViewWithOptions()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally,
            object: nil
        )
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        commitPendingNameEdit()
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
                currentContentViewController?.stopActiveInteractions()
                dismiss(nil)
                return
            }
        }
        syncViewWithOptions()
        currentContentViewController?.loadOptionsToView()
        reloadParentRow()
    }

    public func updateTargetApplication(with target: Application?) {
        currentTargetApplication = target
        if let contentVC = currentContentViewController {
            contentVC.currentTargetApplication = target
        }
        if isViewLoaded {
            syncViewWithOptions()
        }
    }

    public func updateParentData(with target: NSTableView, for row: Int) {
        parentTableView = target
        parentTableRow = row
    }

    // MARK: - Setup

    private func setupHeaderBox() {
        let box = NSBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.boxType = .primary
        box.borderType = .lineBorder
        box.titlePosition = .noTitle
        view.addSubview(box)
        self.headerBox = box

        guard let content = box.contentView else { return }

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        icon.refusesFirstResponder = true
        content.addSubview(icon)
        self.currentTargetApplicationIcon = icon

        let nameField = NSTextField()
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.isEditable = true
        nameField.isSelectable = true
        nameField.refusesFirstResponder = true
        nameField.usesSingleLineMode = true
        nameField.lineBreakMode = .byTruncatingTail
        nameField.cell?.sendsActionOnEndEditing = true
        nameField.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        nameField.textColor = .controlTextColor
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameField.target = self
        nameField.action = #selector(currentTargetApplicationNameChange(_:))
        content.addSubview(nameField)
        self.currentTargetApplicationName = nameField

        let modePopup = ApplicationPolicyModeUI.makePolicyModePopUpButton(
            target: self,
            action: #selector(policyModeDidChange(_:))
        )
        content.addSubview(modePopup)
        self.modePopUpButton = modePopup

        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            box.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            box.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            box.heightAnchor.constraint(equalToConstant: 38),

            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),

            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            nameField.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            nameField.trailingAnchor.constraint(equalTo: modePopup.leadingAnchor, constant: -12),

            modePopup.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            modePopup.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
    }

    private func embedButtonsViewController() {
        let separator = NSBox()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        view.addSubview(separator)

        let buttonsVC = Utils.instantiateControllerFromStoryboard(
            withIdentifier: PANEL_IDENTIFIER.buttons
        ) as PreferencesButtonsViewController
        buttonsVC.currentTargetApplication = currentTargetApplication
        buttonsVC.onBindingsChanged = { [weak self] in
            self?.reloadParentRow()
        }

        addChild(buttonsVC)
        let embeddedView = buttonsVC.view
        if let visualEffect = embeddedView as? NSVisualEffectView {
            visualEffect.state = .active
        }
        buttonsVC.tableHead?.state = .active
        embeddedView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(embeddedView)
        self.currentContentViewController = buttonsVC

        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            embeddedView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            embeddedView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            embeddedView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            embeddedView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    // MARK: - Actions

    @objc func currentTargetApplicationNameChange(_ sender: NSTextField) {
        let name = sender.stringValue
        if !name.isEmpty, currentTargetApplication?.displayName != name {
            currentTargetApplication?.displayName = name
            reloadParentRow()
        }
    }

    private func commitPendingNameEdit() {
        guard let nameField = currentTargetApplicationName else { return }
        let name = nameField.stringValue
        if !name.isEmpty,
           name != currentTargetApplication?.getName(),
           currentTargetApplication?.displayName != name {
            currentTargetApplication?.displayName = name
            reloadParentRow()
        }
    }

    @objc func policyModeDidChange(_ sender: NSPopUpButton) {
        guard let target = currentTargetApplication,
              let option = ApplicationPolicyModeUI.selectedOption(in: sender) else {
            return
        }
        // 若刚完成按键录制正处于 0.7s 反馈延迟内, 切换模式前先提交到当前草案避免丢失
        currentContentViewController?.flushPendingRecordedCommitIfNeeded()
        // Plan B: 切换策略模式仅更新 buttonMode, 完整保留应用 buttons 绑定草案
        target.buttonMode = option.buttonMode
        currentContentViewController?.loadOptionsToView()
        reloadParentRow()
    }

    func syncViewWithOptions() {
        currentTargetApplicationIcon?.image = currentTargetApplication?.getIcon()
        currentTargetApplicationIcon?.toolTip = currentTargetApplication?.path
        currentTargetApplicationName?.stringValue = currentTargetApplication?.getName() ?? ""
        let mode = currentTargetApplication?.buttonMode ?? .inherit
        ApplicationPolicyModeUI.select(ApplicationPolicyModeOption(buttonMode: mode), in: modePopUpButton)
    }

    private func reloadParentRow() {
        guard let tableView = parentTableView,
              let row = parentTableRow,
              row >= 0,
              row < tableView.numberOfRows else {
            return
        }
        let columns = IndexSet(integersIn: 0..<tableView.numberOfColumns)
        tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: columns)
    }
}
