//
//  CLIIntegrationViewController.swift
//  Mos
//  「基础」页 CLI integration sheet (Tailscale 同款交互):
//  加 mos 到 PATH (Add/Remove + 状态回显)、完整路径 fallback、
//  可复制的 agent skill 安装 prompt (应用不替 agent 装 skill,
//  由 agent 按自身约定安装, 避免在应用里处理各家差异).
//  Created by Caldis on 2026/9/1.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

class CLIIntegrationViewController: NSViewController {

    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let copyButton = NSButton(title: "", target: nil, action: nil)
    private var copyResetTimer: Timer?

    /// agent-facing prompt: 固定英文, 不本地化 (与 CLI 英文策略一致)
    private var agentPrompt: String {
        let executable = CLIInstaller.executablePathProvider()
        return "Run `mos skill print` (or \"\(executable)\" skill print when mos is not on PATH) "
            + "to read the Mos CLI agent skill. Install it into your own skill directory "
            + "following your agent's conventions, then reply with the installed path."
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 0))

        let title = NSTextField(labelWithString: NSLocalizedString("Command Line Integration", comment: ""))
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)

        let intro = wrappingLabel(
            NSLocalizedString("Use the mos command to read and modify every Mos setting from the Terminal, scripts, and AI agents.", comment: "")
        )

        // MARK: PATH 卡片
        let pathHeading = sectionHeading(NSLocalizedString("Add \"mos\" Command to PATH", comment: ""))
        let pathBody = wrappingLabel(
            NSLocalizedString("After adding the command, type mos (for example, mos status) instead of the full path to the Mos app location.", comment: "")
        )
        actionButton.target = self
        actionButton.action = #selector(actionClick)
        actionButton.bezelStyle = .rounded
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actionRow = NSStackView(views: [actionButton, statusLabel])
        actionRow.orientation = .horizontal
        actionRow.alignment = .firstBaseline
        actionRow.spacing = 10

        let fallbackBody = wrappingLabel(
            NSLocalizedString("You can always run commands with the full app location, like so:", comment: "")
        )
        let fallbackCode = codeLabel("\"\(CLIInstaller.executablePathProvider())\" status")

        let pathBox = sectionBox(views: [pathHeading, pathBody, actionRow, fallbackBody, fallbackCode])

        // MARK: Agent skill 卡片
        let skillHeading = sectionHeading(NSLocalizedString("AI Agent Skill", comment: ""))
        let skillBody = wrappingLabel(
            NSLocalizedString("Copy this prompt and send it to an AI agent. The agent reads the skill through the command line and installs the skill into its own skill directory.", comment: "")
        )
        let promptCode = codeLabel(agentPrompt)
        copyButton.title = NSLocalizedString("Copy Prompt", comment: "")
        copyButton.target = self
        copyButton.action = #selector(copyPromptClick)
        copyButton.bezelStyle = .rounded

        let skillBox = sectionBox(views: [skillHeading, skillBody, promptCode, copyButton])

        // MARK: 底部 (左: 知识库文档链接; 右: Done)
        let doneButton = NSButton(title: NSLocalizedString("Done", comment: ""), target: self, action: #selector(doneClick))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        let docsButton = NSButton(title: "", target: self, action: #selector(docsClick))
        docsButton.isBordered = false
        docsButton.attributedTitle = NSAttributedString(
            string: NSLocalizedString("View CLI Documentation", comment: ""),
            attributes: [
                .foregroundColor: NSColor.systemBlue,
                .font: NSFont.systemFont(ofSize: 12),
            ]
        )
        docsButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [title, intro, pathBox, skillBox, doneButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(8, after: title)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        container.addSubview(docsButton)
        NSLayoutConstraint.activate([
            docsButton.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            docsButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            container.widthAnchor.constraint(equalToConstant: 500),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pathBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            skillBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            // Done 右对齐 (leading 由 stack 对齐提供, 用 trailing 约束覆盖)
            doneButton.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
        // Done 不随 stack 的 leading 对齐拉伸: 抬高抗拉优先级
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        view = container
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    // MARK: - 状态同步

    private func refresh() {
        switch CLIInstaller.state() {
        case .notInstalled:
            actionButton.title = NSLocalizedString("Add", comment: "")
            actionButton.isEnabled = true
            statusLabel.stringValue = ""
        case .installed:
            actionButton.title = NSLocalizedString("Remove", comment: "")
            actionButton.isEnabled = true
            statusLabel.textColor = .systemGreen
            statusLabel.stringValue = String(
                format: NSLocalizedString("%@ added", comment: ""), CLIInstaller.linkPath
            )
        case .installedElsewhere:
            actionButton.title = NSLocalizedString("Add", comment: "")
            actionButton.isEnabled = true
            statusLabel.textColor = .systemOrange
            statusLabel.stringValue = NSLocalizedString("The command points to another Mos location. Click Add to update it.", comment: "")
        case .foreignFile:
            actionButton.title = NSLocalizedString("Add", comment: "")
            actionButton.isEnabled = false
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = String(
                format: NSLocalizedString("%@ exists and is not managed by Mos. Remove it in Finder first.", comment: ""),
                CLIInstaller.linkPath
            )
        }
    }

    // MARK: - 交互

    @objc private func actionClick(_ sender: NSButton) {
        let result: Result<Void, CLIInstaller.InstallError>
        switch CLIInstaller.state() {
        case .installed:
            result = CLIInstaller.uninstall()
        default:
            result = CLIInstaller.install()
        }
        if case let .failure(error) = result, case let .failed(message) = error {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = message
            return
        }
        // 成功或用户取消授权: 以真实状态回显
        refresh()
    }

    @objc private func copyPromptClick(_ sender: NSButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(agentPrompt, forType: .string)
        copyButton.title = NSLocalizedString("Copied", comment: "")
        copyResetTimer?.invalidate()
        copyResetTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            self?.copyButton.title = NSLocalizedString("Copy Prompt", comment: "")
        }
    }

    @objc private func doneClick(_ sender: NSButton) {
        dismiss(self)
    }

    /// KB 语言映射: 中文全部 → zh, 其他语言 → en
    @objc private func docsClick(_ sender: NSButton) {
        let preferred = Bundle.main.preferredLocalizations.first ?? "en"
        let language = preferred.hasPrefix("zh") ? "zh" : "en"
        guard let url = URL(string: "https://mos.caldis.me/kb/\(language)/cli/") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 构件

    private func wrappingLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func sectionHeading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func codeLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        if #available(macOS 10.15, *) {
            label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        } else {
            label.font = NSFont.userFixedPitchFont(ofSize: 11)
        }
        label.textColor = .secondaryLabelColor
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// 卡片: NSBox 内嵌垂直 stack, 全部显式约束
    /// (直接替换 contentView 会让 box 高度坍缩、文本互相叠压 —— 真实踩过的坑)
    private func sectionBox(views: [NSView]) -> NSBox {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let box = NSBox()
        box.titlePosition = .noTitle
        box.contentViewMargins = .zero
        let host = box.contentView ?? box
        host.addSubview(stack)
        var constraints = [
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
        ]
        // 文本与横向行占满卡片宽度 (换行宽度由约束决定)
        for view in views where view is NSTextField || view is NSStackView {
            constraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return box
    }
}
