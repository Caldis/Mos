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

        // MARK: 底部
        let doneButton = NSButton(title: NSLocalizedString("Done", comment: ""), target: self, action: #selector(doneClick))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        let bottomRow = NSStackView(views: [NSView(), doneButton])
        bottomRow.orientation = .horizontal

        let stack = NSStackView(views: [title, intro, pathBox, skillBox, bottomRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            container.widthAnchor.constraint(equalToConstant: 500),
            bottomRow.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            pathBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            skillBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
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

    // MARK: - 构件

    private func wrappingLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = 430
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
        label.preferredMaxLayoutWidth = 430
        return label
    }

    private func sectionBox(views: [NSView]) -> NSBox {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let box = NSBox()
        box.titlePosition = .noTitle
        box.contentView = stack
        box.contentViewMargins = NSSize(width: 12, height: 12)
        return box
    }
}
