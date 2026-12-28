//
//  CLIIntegrationViewController.swift
//  Mos
//  「基础」页智能体集成 sheet:
//  顶部功能介绍卡片 + 命令行工具 (PATH 安装/移除 + 复制手动安装命令) +
//  智能体技能 (主流 AI Agent 快捷安装/更新/卸载 + 其他智能体复制手动安装指令).
//  Created by Caldis on 2026/9/1.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

class CLIIntegrationViewController: NSViewController {

    private struct CapabilityItem {
        let symbol: String
        let fallbackGlyph: String
        let title: String
        let detail: String
        let prompt: String
    }

    private let pathStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let pathActionButton = NSButton(title: "", target: nil, action: nil)
    private let copyCommandButton = NSButton(title: "", target: nil, action: nil)
    private let manageSkillsButton = NSButton(title: "", target: nil, action: nil)
    private let skillStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let copyPromptButton = NSButton(title: "", target: nil, action: nil)
    private let diagnosticToggleCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let diagnosticStatusLabel = NSTextField(labelWithString: "")
    private let copyDiagnosticPromptButton = NSButton(title: "", target: nil, action: nil)
    private var diagnosticStateObserver: NSObjectProtocol?

    /// user-facing manual skill install prompt: localized in the user's current app language;
    /// keeps the actual CLI command (`mos skill print` / executable path) verbatim.
    private var agentPrompt: String {
        let executable = CLIInstaller.executablePathProvider()
        return String(
            format: NSLocalizedString(
                "Run `mos skill print` (or \"%@\" skill print when mos is not on PATH) to read the Mos CLI agent skill. Install it into your own skill directory following your agent's conventions, then reply with the installed path.",
                comment: "Manual skill install prompt sent to AI agents"
            ),
            executable
        )
    }

    /// user-facing short troubleshooting prompt: localized in the user's current app language;
    /// invokes the embedded English `mos-cli` skill rather than duplicating the long workflow inline.
    private var diagnosticPrompt: String {
        NSLocalizedString(
            "Use the mos-cli skill (run `mos skill print` first if it is not installed) to help me troubleshoot a Mos issue and prepare a GitHub issue report.",
            comment: "Short localized prompt invoking the built-in mos-cli skill for issue diagnostics and GitHub reporting"
        )
    }

    private var diagnoseCapabilityItem: CapabilityItem {
        CapabilityItem(
            symbol: "stethoscope",
            fallbackGlyph: "◎",
            title: NSLocalizedString("Inspect & Diagnose", comment: "Capability card title: inspect and diagnose"),
            detail: NSLocalizedString("Diagnose issues and draft bug reports", comment: "Capability card detail: inspect and diagnose"),
            prompt: diagnosticPrompt
        )
    }

    deinit {
        if let observer = diagnosticStateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 0))

        // MARK: 顶部标题
        let title = NSTextField(labelWithString: NSLocalizedString("Agent Integration", comment: "Agent integration sheet title"))
        title.font = NSFont.systemFont(ofSize: 16, weight: .semibold)

        let intro = wrappingLabel(
            NSLocalizedString("Let AI agents read and configure Mos scrolling and button settings directly", comment: "Agent integration sheet subtitle")
        )

        // MARK: 能力介绍卡片 (2x2 网格)
        let capabilitiesBox = makeCapabilitiesBox()

        // MARK: 命令行工具卡片
        let pathHeading = sectionHeading(NSLocalizedString("Command-Line Tool", comment: "CLI tool section heading"))
        let pathBody = wrappingLabel(
            NSLocalizedString("Add the mos command to PATH for Terminal and AI agents", comment: "CLI tool section description")
        )

        pathActionButton.target = self
        pathActionButton.action = #selector(pathActionClick)
        pathActionButton.bezelStyle = .rounded
        pathActionButton.controlSize = .small
        pathActionButton.font = NSFont.systemFont(ofSize: 12)
        pathActionButton.setContentHuggingPriority(.required, for: .horizontal)

        pathStatusLabel.font = NSFont.systemFont(ofSize: 11)
        pathStatusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        pathStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyCommandButton.title = NSLocalizedString("Copy Manual Install Command", comment: "Copy manual CLI install command button")
        copyCommandButton.target = self
        copyCommandButton.action = #selector(copyCommandClick)
        copyCommandButton.bezelStyle = .rounded
        copyCommandButton.controlSize = .small
        copyCommandButton.font = NSFont.systemFont(ofSize: 11)
        copyCommandButton.setContentHuggingPriority(.required, for: .horizontal)
        applyCopyButtonIcon(copyCommandButton)

        let pathActionRow = NSStackView(views: [pathActionButton, pathStatusLabel, copyCommandButton])
        pathActionRow.orientation = .horizontal
        pathActionRow.alignment = .centerY
        pathActionRow.spacing = 8

        let pathBox = sectionBox(views: [pathHeading, pathBody, pathActionRow])

        // MARK: 智能体技能卡片 (紧凑摘要 + 二级弹窗管理安装列表)
        let skillHeading = sectionHeading(NSLocalizedString("Agent Skills", comment: "Agent skills section heading"))
        let skillBody = wrappingLabel(
            NSLocalizedString("Install the built-in skill so AI agents can control Mos via mos", comment: "Agent skills section description")
        )

        manageSkillsButton.title = NSLocalizedString("Manage…", comment: "Open agent skills management sheet button")
        manageSkillsButton.target = self
        manageSkillsButton.action = #selector(manageSkillsClick)
        manageSkillsButton.bezelStyle = .rounded
        manageSkillsButton.controlSize = .small
        manageSkillsButton.font = NSFont.systemFont(ofSize: 12)
        manageSkillsButton.setContentHuggingPriority(.required, for: .horizontal)

        skillStatusLabel.font = NSFont.systemFont(ofSize: 11)
        skillStatusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        skillStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyPromptButton.title = NSLocalizedString("Copy Manual Install Prompt", comment: "Copy manual skill install prompt button")
        copyPromptButton.target = self
        copyPromptButton.action = #selector(copyPromptClick)
        copyPromptButton.bezelStyle = .rounded
        copyPromptButton.controlSize = .small
        copyPromptButton.font = NSFont.systemFont(ofSize: 11)
        copyPromptButton.setContentHuggingPriority(.required, for: .horizontal)
        applyCopyButtonIcon(copyPromptButton)

        let skillActionRow = NSStackView(views: [manageSkillsButton, skillStatusLabel, copyPromptButton])
        skillActionRow.orientation = .horizontal
        skillActionRow.alignment = .centerY
        skillActionRow.spacing = 8

        let skillBox = sectionBox(views: [skillHeading, skillBody, skillActionRow])

        // MARK: 诊断采集开关卡片 (默认关闭, 零运行时性能开销, 仅用户主动开启)
        let diagnosticsHeading = sectionHeading(
            NSLocalizedString("Diagnostic Capture", comment: "Diagnostic capture section heading")
        )
        diagnosticsHeading.setContentHuggingPriority(.required, for: .horizontal)

        diagnosticStatusLabel.font = NSFont.systemFont(ofSize: 11)
        diagnosticStatusLabel.alignment = .right
        diagnosticStatusLabel.setContentHuggingPriority(.required, for: .horizontal)
        diagnosticStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let diagnosticsHeaderSpacer = NSView()
        diagnosticsHeaderSpacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let diagnosticsHeaderRow = NSStackView(views: [diagnosticsHeading, diagnosticsHeaderSpacer, diagnosticStatusLabel])
        diagnosticsHeaderRow.orientation = .horizontal
        diagnosticsHeaderRow.alignment = .centerY
        diagnosticsHeaderRow.spacing = 8

        let diagnosticsBody = wrappingLabel(
            NSLocalizedString(
                "Allow AI agents to access Mos diagnostic info for troubleshooting",
                comment: "Diagnostic capture section description"
            )
        )

        diagnosticToggleCheckbox.title = NSLocalizedString(
            "Allow Diagnostic Capture",
            comment: "Checkbox enabling opt-in diagnostic capture for AI agents"
        )
        diagnosticToggleCheckbox.font = NSFont.systemFont(ofSize: 12)
        diagnosticToggleCheckbox.target = self
        diagnosticToggleCheckbox.action = #selector(diagnosticToggleClick)
        diagnosticToggleCheckbox.setContentHuggingPriority(.required, for: .horizontal)

        let diagnosticsControlSpacer = NSView()
        diagnosticsControlSpacer.setContentHuggingPriority(.init(1), for: .horizontal)

        copyDiagnosticPromptButton.title = NSLocalizedString(
            "Copy Report Prompt",
            comment: "Copy short localized troubleshooting prompt button"
        )
        copyDiagnosticPromptButton.target = self
        copyDiagnosticPromptButton.action = #selector(copyDiagnosticPromptClick)
        copyDiagnosticPromptButton.bezelStyle = .rounded
        copyDiagnosticPromptButton.controlSize = .small
        copyDiagnosticPromptButton.font = NSFont.systemFont(ofSize: 11)
        copyDiagnosticPromptButton.setContentHuggingPriority(.required, for: .horizontal)
        applyCopyButtonIcon(copyDiagnosticPromptButton)

        let diagnosticsActionRow = NSStackView(views: [
            diagnosticToggleCheckbox,
            diagnosticsControlSpacer,
            copyDiagnosticPromptButton,
        ])
        diagnosticsActionRow.orientation = .horizontal
        diagnosticsActionRow.alignment = .centerY
        diagnosticsActionRow.spacing = 8

        let diagnosticsBox = sectionBox(views: [diagnosticsHeaderRow, diagnosticsBody, diagnosticsActionRow])

        // MARK: 底部 (左: 查看文档; 右: 完成)
        let doneButton = NSButton(title: NSLocalizedString("Done", comment: ""), target: self, action: #selector(doneClick))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        let docsButton = NSButton(title: "", target: self, action: #selector(docsClick))
        docsButton.isBordered = false
        docsButton.attributedTitle = NSAttributedString(
            string: NSLocalizedString("View Documentation", comment: "Open knowledge base documentation link"),
            attributes: [
                .foregroundColor: NSColor.systemBlue,
                .font: NSFont.systemFont(ofSize: 12),
            ]
        )
        docsButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [title, intro, capabilitiesBox, pathBox, skillBox, diagnosticsBox, doneButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: title)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        container.addSubview(docsButton)
        NSLayoutConstraint.activate([
            docsButton.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            docsButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            container.widthAnchor.constraint(equalToConstant: 520),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor),
            capabilitiesBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pathBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            skillBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            diagnosticsBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            doneButton.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        diagnosticStateObserver = NotificationCenter.default.addObserver(
            forName: .mosDiagnosticCaptureStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshDiagnosticState()
        }
        view = container
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
    }

    // MARK: - 状态同步

    private func refresh() {
        refreshPathState()
        refreshSkillSummary()
        refreshDiagnosticState()
    }

    private func refreshDiagnosticState() {
        let controller = DiagnosticCaptureController.shared
        controller.expireIfNeeded()
        diagnosticToggleCheckbox.state = controller.isEnabled ? .on : .off
        if controller.isCapturing {
            diagnosticStatusLabel.textColor = .systemOrange
            diagnosticStatusLabel.stringValue = NSLocalizedString(
                "Capturing…",
                comment: "Diagnostic capture active recording status"
            )
        } else if controller.isEnabled {
            diagnosticStatusLabel.textColor = .systemOrange
            diagnosticStatusLabel.stringValue = NSLocalizedString(
                "On · auto-off in 15 min or on quit",
                comment: "Diagnostic capture enabled status"
            )
        } else {
            diagnosticStatusLabel.textColor = .secondaryLabelColor
            diagnosticStatusLabel.stringValue = NSLocalizedString(
                "Off",
                comment: "Diagnostic capture disabled status"
            )
        }
    }

    private func refreshPathState() {
        switch CLIInstaller.state() {
        case .notInstalled:
            pathActionButton.title = NSLocalizedString("Add", comment: "")
            pathActionButton.isEnabled = true
            pathStatusLabel.textColor = .secondaryLabelColor
            pathStatusLabel.stringValue = NSLocalizedString("Not installed", comment: "CLI or skill not installed status")
        case .installed:
            pathActionButton.title = NSLocalizedString("Remove", comment: "")
            pathActionButton.isEnabled = true
            pathStatusLabel.textColor = .systemGreen
            pathStatusLabel.stringValue = String(
                format: NSLocalizedString("%@ added", comment: ""), CLIInstaller.linkPath
            )
        case .installedElsewhere:
            pathActionButton.title = NSLocalizedString("Add", comment: "")
            pathActionButton.isEnabled = true
            pathStatusLabel.textColor = .systemOrange
            pathStatusLabel.stringValue = NSLocalizedString("The command points to another Mos location. Click Add to update it.", comment: "")
        case .foreignFile:
            pathActionButton.title = NSLocalizedString("Add", comment: "")
            pathActionButton.isEnabled = false
            pathStatusLabel.textColor = .systemRed
            pathStatusLabel.stringValue = String(
                format: NSLocalizedString("%@ exists and is not managed by Mos. Remove it in Finder first.", comment: ""),
                CLIInstaller.linkPath
            )
        }
    }

    func refreshSkillSummary() {
        let targets = CLISkillCommand.detectedTargets()
        guard !targets.isEmpty else {
            manageSkillsButton.isEnabled = false
            skillStatusLabel.textColor = .secondaryLabelColor
            skillStatusLabel.stringValue = NSLocalizedString(
                "No installed agents detected",
                comment: "Agent skills summary when no supported agents are installed"
            )
            skillStatusLabel.toolTip = nil
            return
        }

        var inSyncCount = 0
        var outOfSyncCount = 0
        var installedNames: [String] = []
        for target in targets {
            switch CLISkillCommand.installedState(for: target) {
            case .notInstalled:
                break
            case .inSync:
                inSyncCount += 1
                installedNames.append(target.displayName)
            case .outOfSync:
                outOfSyncCount += 1
                installedNames.append(target.displayName)
            }
        }
        let installedCount = inSyncCount + outOfSyncCount
        manageSkillsButton.isEnabled = true

        if outOfSyncCount > 0 {
            skillStatusLabel.textColor = .systemOrange
            skillStatusLabel.stringValue = String(
                format: NSLocalizedString(
                    "%d / %d installed · %d update",
                    comment: "Agent skills summary count with updates available"
                ),
                installedCount,
                targets.count,
                outOfSyncCount
            )
        } else if installedCount > 0 {
            skillStatusLabel.textColor = .systemGreen
            skillStatusLabel.stringValue = String(
                format: NSLocalizedString(
                    "%d / %d installed",
                    comment: "Agent skills summary count: installed out of detected"
                ),
                installedCount,
                targets.count
            )
        } else {
            skillStatusLabel.textColor = .secondaryLabelColor
            skillStatusLabel.stringValue = String(
                format: NSLocalizedString(
                    "%d / %d installed",
                    comment: "Agent skills summary count: installed out of detected"
                ),
                0,
                targets.count
            )
        }
        skillStatusLabel.toolTip = installedNames.isEmpty ? nil : installedNames.joined(separator: ", ")
    }

    #if DEBUG
    var skillSummaryTextForTests: String { skillStatusLabel.stringValue }
    var manageSkillsButtonEnabledForTests: Bool { manageSkillsButton.isEnabled }
    var copyButtonsForTests: [NSButton] { [copyCommandButton, copyPromptButton, copyDiagnosticPromptButton] }
    #endif

    // MARK: - 交互

    @objc private func pathActionClick(_ sender: NSButton) {
        let result: Result<Void, CLIInstaller.InstallError>
        switch CLIInstaller.state() {
        case .installed:
            result = CLIInstaller.uninstall()
        default:
            result = CLIInstaller.install()
        }
        if case let .failure(error) = result, case let .failed(message) = error {
            pathStatusLabel.textColor = .systemRed
            pathStatusLabel.stringValue = message
            return
        }
        refreshPathState()
    }

    @objc private func manageSkillsClick(_ sender: NSButton) {
        presentAsSheet(makeAgentSkillsSheetController())
    }

    @objc private func copyCommandClick(_ sender: NSButton) {
        presentAsSheet(makeManualInstallCommandPreviewController())
    }

    @objc private func copyPromptClick(_ sender: NSButton) {
        presentAsSheet(makeManualSkillPromptPreviewController())
    }

    @objc private func diagnosticToggleClick(_ sender: NSButton) {
        DiagnosticCaptureController.shared.setEnabledFromUI(sender.state == .on)
        refreshDiagnosticState()
    }

    @objc private func copyDiagnosticPromptClick(_ sender: NSButton) {
        presentAsSheet(makeDiagnosticPromptPreviewController())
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

    private func makeCapabilitiesBox() -> NSBox {
        let items: [CapabilityItem] = [
            CapabilityItem(
                symbol: "slider.horizontal.3",
                fallbackGlyph: "≡",
                title: NSLocalizedString("Tune Scrolling", comment: "Capability card title: tune scrolling"),
                detail: NSLocalizedString("Adjust smooth scroll, speed, and step", comment: "Capability card detail: tune scrolling"),
                prompt: NSLocalizedString("Use mos to inspect my current scrolling settings (step, speed, duration, and smooth scrolling), suggest a responsive setup tailored to my workflow, apply the changes, and verify the result.", comment: "Recommended prompt: tune scrolling")
            ),
            CapabilityItem(
                symbol: "square.grid.2x2",
                fallbackGlyph: "⊞",
                title: NSLocalizedString("App Exceptions", comment: "Capability card title: app exceptions"),
                detail: NSLocalizedString("Configure per-app scroll and button rules", comment: "Capability card detail: app exceptions"),
                prompt: NSLocalizedString("Scan the apps installed on my Mac, compare them with my current Mos exception list via mos, ask which apps should have custom smooth-scrolling or direction rules, and batch-configure them after I confirm.", comment: "Recommended prompt: app exceptions")
            ),
            CapabilityItem(
                symbol: "arrow.triangle.2.circlepath",
                fallbackGlyph: "↻",
                title: NSLocalizedString("Sync & Backup", comment: "Capability card title: sync and backup"),
                detail: NSLocalizedString("Export or import full settings across Macs", comment: "Capability card detail: sync and backup"),
                prompt: NSLocalizedString("Use mos to export my full Mos configuration (global settings and per-app exceptions) to a JSON file on my Desktop, and tell me how to import it on another Mac.", comment: "Recommended prompt: sync and backup")
            ),
            diagnoseCapabilityItem,
        ]

        let tileViews = items.map { makeCapabilityTile($0) }
        let row1 = makeTwoColumnRow(left: tileViews[0], right: tileViews[1])
        let row2 = makeTwoColumnRow(left: tileViews[2], right: tileViews[3])
        return sectionBox(views: [row1, row2], spacing: 6)
    }

    private func makeTwoColumnRow(left: NSView, right: NSView) -> NSStackView {
        let row = NSStackView(views: [left, right])
        row.orientation = .horizontal
        row.alignment = .top
        row.distribution = .fillEqually
        row.spacing = 8
        return row
    }

    private func makeCapabilityTile(_ item: CapabilityItem) -> NSView {
        let iconView: NSView
        if #available(macOS 11.0, *),
           let image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) {
            let imageView = NSImageView(image: image)
            imageView.contentTintColor = .controlAccentColor
            imageView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                imageView.widthAnchor.constraint(equalToConstant: 16),
                imageView.heightAnchor.constraint(equalToConstant: 16),
            ])
            iconView = imageView
        } else {
            let glyph = NSTextField(labelWithString: item.fallbackGlyph)
            glyph.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            glyph.textColor = .systemBlue
            glyph.alignment = .center
            glyph.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                glyph.widthAnchor.constraint(equalToConstant: 16),
            ])
            iconView = glyph
        }

        let titleLabel = NSTextField(labelWithString: item.title)
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let detailLabel = NSTextField(labelWithString: item.detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let tile = CapabilityTileView { [weak self] in
            self?.presentCapabilityPrompt(item)
        }
        tile.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: tile.topAnchor, constant: 6),
            row.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -6),
            row.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -6),
            detailLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])
        return tile
    }

    func makeManualInstallCommandPreviewController() -> CopyPreviewSheetController {
        CopyPreviewSheetController(
            symbol: "terminal",
            fallbackGlyph: ">_",
            title: NSLocalizedString("Manual Install Command", comment: "Manual CLI install command preview sheet title"),
            subtitle: NSLocalizedString(
                "Copy this command and run it in Terminal",
                comment: "Manual CLI install command preview sheet subtitle"
            ),
            content: CLIInstaller.manualInstallCommand,
            copyButtonTitle: NSLocalizedString("Copy Command", comment: "Copy shell command button in preview sheet"),
            isMonospace: true
        )
    }

    func makeManualSkillPromptPreviewController() -> CopyPreviewSheetController {
        CopyPreviewSheetController(
            symbol: "sparkles",
            fallbackGlyph: "✦",
            title: NSLocalizedString("Manual Install Prompt", comment: "Manual skill install prompt preview sheet title"),
            content: agentPrompt
        )
    }

    func makeAgentSkillsSheetController(
        targets: [CLISkillCommand.AgentTarget]? = nil
    ) -> AgentSkillsSheetController {
        AgentSkillsSheetController(
            targets: targets ?? CLISkillCommand.detectedTargets(),
            onSkillsChanged: { [weak self] in
                self?.refreshSkillSummary()
            }
        )
    }

    func makeDiagnosticPromptPreviewController() -> CopyPreviewSheetController {
        makeCapabilityPreviewController(for: diagnoseCapabilityItem)
    }

    private func makeCapabilityPreviewController(for item: CapabilityItem) -> CopyPreviewSheetController {
        CopyPreviewSheetController(
            symbol: item.symbol,
            fallbackGlyph: item.fallbackGlyph,
            title: item.title,
            content: item.prompt
        )
    }

    private func presentCapabilityPrompt(_ item: CapabilityItem) {
        presentAsSheet(makeCapabilityPreviewController(for: item))
    }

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

    private func applyCopyButtonIcon(_ button: NSButton) {
        guard #available(macOS 11.0, *),
              let symbol = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) else {
            return
        }
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular)
        button.image = symbol.withSymbolConfiguration(config) ?? symbol
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
    }

    /// 卡片: NSBox 内嵌垂直 stack, 全部显式约束
    /// (直接替换 contentView 会让 box 高度坍缩、文本互相叠压 —— 真实踩过的坑)
    private func sectionBox(views: [NSView], spacing: CGFloat = 8) -> NSBox {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        let box = NSBox()
        box.titlePosition = .noTitle
        box.contentViewMargins = .zero
        let host = box.contentView ?? box
        host.addSubview(stack)
        var constraints = [
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 11),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -11),
        ]
        // 文本、分隔线与横向行占满卡片宽度 (换行宽度由约束决定)
        for view in views where view is NSTextField || view is NSStackView || view is NSBox {
            constraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return box
    }
}

// MARK: - 可点击的能力用例卡片 (悬停高亮 + 手型光标)

private final class CapabilityTileView: NSView {
    private let onClick: () -> Void
    private var isHovered = false {
        didSet { updateHighlight() }
    }
    private var trackingArea: NSTrackingArea?

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        NSCursor.pointingHand.push()
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            NSCursor.pop()
        }
        isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick()
        }
    }

    @available(macOS 10.14, *)
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHighlight()
    }

    private func updateHighlight() {
        layer?.backgroundColor = isHovered
            ? NSColor.labelColor.withAlphaComponent(0.06).cgColor
            : NSColor.clear.cgColor
    }
}

// MARK: - 指令 / 命令预览复制弹窗

final class CopyPreviewSheetController: NSViewController {
    private let symbol: String
    private let fallbackGlyph: String
    let sheetTitle: String
    let subtitleText: String
    let contentText: String
    let copyButtonTitle: String
    private let isMonospace: Bool
    private let copyButton = NSButton(title: "", target: nil, action: nil)
    private var copyResetTimer: Timer?

    init(
        symbol: String,
        fallbackGlyph: String,
        title: String,
        subtitle: String = NSLocalizedString(
            "Copy this prompt and send it to your AI agent",
            comment: "Capability prompt sheet subtitle"
        ),
        content: String,
        copyButtonTitle: String = NSLocalizedString("Copy Prompt", comment: ""),
        isMonospace: Bool = false
    ) {
        self.symbol = symbol
        self.fallbackGlyph = fallbackGlyph
        self.sheetTitle = title
        self.subtitleText = subtitle
        self.contentText = content
        self.copyButtonTitle = copyButtonTitle
        self.isMonospace = isMonospace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        copyResetTimer?.invalidate()
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 0))

        let iconView: NSView
        if #available(macOS 11.0, *),
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let imageView = NSImageView(image: image)
            imageView.contentTintColor = .controlAccentColor
            imageView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                imageView.widthAnchor.constraint(equalToConstant: 18),
                imageView.heightAnchor.constraint(equalToConstant: 18),
            ])
            iconView = imageView
        } else {
            let glyph = NSTextField(labelWithString: fallbackGlyph)
            glyph.font = NSFont.systemFont(ofSize: 15, weight: .medium)
            glyph.textColor = .systemBlue
            glyph.setContentHuggingPriority(.required, for: .horizontal)
            iconView = glyph
        }

        let titleLabel = NSTextField(labelWithString: sheetTitle)
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [iconView, titleLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let subtitle = NSTextField(wrappingLabelWithString: subtitleText)
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let contentLabel = NSTextField(wrappingLabelWithString: contentText)
        if isMonospace {
            if #available(macOS 10.15, *) {
                contentLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            } else {
                contentLabel.font = NSFont.userFixedPitchFont(ofSize: 12) ?? NSFont.systemFont(ofSize: 12)
            }
        } else {
            contentLabel.font = NSFont.systemFont(ofSize: 12)
        }
        contentLabel.textColor = .labelColor
        contentLabel.isSelectable = true
        contentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contentLabel.translatesAutoresizingMaskIntoConstraints = false

        let contentBox = NSBox()
        contentBox.titlePosition = .noTitle
        contentBox.contentViewMargins = .zero
        let host = contentBox.contentView ?? contentBox
        host.addSubview(contentLabel)
        NSLayoutConstraint.activate([
            contentLabel.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
            contentLabel.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            contentLabel.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            contentLabel.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
        ])

        copyButton.title = copyButtonTitle
        copyButton.target = self
        copyButton.action = #selector(copyClick)
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"

        let closeButton = NSButton(
            title: NSLocalizedString("Close", comment: "Close prompt preview sheet button"),
            target: self,
            action: #selector(closeClick)
        )
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let footerRow = NSStackView(views: [spacer, closeButton, copyButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let stack = NSStackView(views: [headerRow, subtitle, contentBox, footerRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: headerRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            container.widthAnchor.constraint(equalToConstant: 440),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor),
            contentBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        view = container
    }

    @objc private func copyClick(_ sender: NSButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(contentText, forType: .string)
        copyButton.title = NSLocalizedString("Copied", comment: "")
        copyResetTimer?.invalidate()
        copyResetTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.copyButton.title = self.copyButtonTitle
        }
    }

    @objc private func closeClick(_ sender: NSButton) {
        dismiss(self)
    }
}

// MARK: - 智能体技能管理二级弹窗

final class AgentSkillsSheetController: NSViewController {

    private struct SkillRowControls {
        let target: CLISkillCommand.AgentTarget
        let statusLabel: NSTextField
        let actionButton: NSButton
    }

    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private static let scrollThresholdCount = 10
    private static let maxScrollViewportHeight: CGFloat = 310

    private let targets: [CLISkillCommand.AgentTarget]
    private let onSkillsChanged: (() -> Void)?
    private var skillRows: [SkillRowControls] = []
    private weak var listScrollView: NSScrollView?

    init(
        targets: [CLISkillCommand.AgentTarget],
        onSkillsChanged: (() -> Void)? = nil
    ) {
        self.targets = targets
        self.onSkillsChanged = onSkillsChanged
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 0))

        let iconView: NSView
        if #available(macOS 11.0, *),
           let image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil) {
            let imageView = NSImageView(image: image)
            imageView.contentTintColor = .controlAccentColor
            imageView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                imageView.widthAnchor.constraint(equalToConstant: 18),
                imageView.heightAnchor.constraint(equalToConstant: 18),
            ])
            iconView = imageView
        } else {
            let glyph = NSTextField(labelWithString: "✦")
            glyph.font = NSFont.systemFont(ofSize: 15, weight: .medium)
            glyph.textColor = .systemBlue
            glyph.setContentHuggingPriority(.required, for: .horizontal)
            iconView = glyph
        }

        let titleLabel = NSTextField(
            labelWithString: NSLocalizedString("Agent Skills", comment: "Agent skills section heading")
        )
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [iconView, titleLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let subtitle = NSTextField(
            wrappingLabelWithString: NSLocalizedString(
                "Install the built-in skill so AI agents can control Mos via mos",
                comment: "Agent skills section description"
            )
        )
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let contentBox = makeSkillsContentBox()

        var stackViews: [NSView] = [headerRow, subtitle, contentBox]

        if !targets.isEmpty {
            let footnote = NSTextField(
                wrappingLabelWithString: NSLocalizedString(
                    "Showing installed agents only",
                    comment: "Footnote below detected agents list"
                )
            )
            footnote.font = NSFont.systemFont(ofSize: 10.5)
            footnote.textColor = .tertiaryLabelColor
            footnote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stackViews.append(footnote)
        }

        let doneButton = NSButton(
            title: NSLocalizedString("Done", comment: ""),
            target: self,
            action: #selector(doneClick)
        )
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let footerRow = NSStackView(views: [spacer, doneButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        stackViews.append(footerRow)

        let stack = NSStackView(views: stackViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(4, after: headerRow)
        stack.setCustomSpacing(6, after: contentBox)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        var constraints = [
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            container.widthAnchor.constraint(equalToConstant: 440),
        ]
        for subview in stackViews {
            constraints.append(subview.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        view = container
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshSkillStates()
        scrollListToTop()
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss(self)
    }

    func refreshSkillStates() {
        for row in skillRows {
            switch CLISkillCommand.installedState(for: row.target) {
            case .notInstalled:
                row.statusLabel.textColor = .secondaryLabelColor
                row.statusLabel.stringValue = NSLocalizedString("Not installed", comment: "CLI or skill not installed status")
                row.actionButton.title = NSLocalizedString("Install", comment: "Install agent skill button")
            case .inSync:
                row.statusLabel.textColor = .systemGreen
                row.statusLabel.stringValue = NSLocalizedString("Installed", comment: "Agent skill installed status")
                row.actionButton.title = NSLocalizedString("Uninstall", comment: "Uninstall agent skill button")
            case .outOfSync:
                row.statusLabel.textColor = .systemOrange
                row.statusLabel.stringValue = NSLocalizedString("Update available", comment: "Agent skill update available status")
                row.actionButton.title = NSLocalizedString("Update", comment: "Update agent skill button")
            }
        }
    }

    private func scrollListToTop() {
        guard let scrollView = listScrollView else { return }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func makeSkillsContentBox() -> NSBox {
        let box = NSBox()
        box.titlePosition = .noTitle
        box.contentViewMargins = .zero
        let host = box.contentView ?? box

        skillRows = []
        guard !targets.isEmpty else {
            let emptyLabel = NSTextField(
                wrappingLabelWithString: NSLocalizedString(
                    "No installed agents detected",
                    comment: "Agent skills summary when no supported agents are installed"
                )
            )
            emptyLabel.font = NSFont.systemFont(ofSize: 12)
            emptyLabel.textColor = .secondaryLabelColor
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyLabel.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
                emptyLabel.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
                emptyLabel.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
                emptyLabel.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
            ])
            return box
        }

        var rowViews: [NSView] = []
        for (index, target) in targets.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                rowViews.append(separator)
            }
            let (rowView, controls) = makeSkillRow(for: target, tag: index)
            skillRows.append(controls)
            rowViews.append(rowView)
        }

        let rowsStack = NSStackView(views: rowViews)
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 6
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        var rowConstraints: [NSLayoutConstraint] = []
        for item in rowViews {
            rowConstraints.append(item.widthAnchor.constraint(equalTo: rowsStack.widthAnchor))
        }

        if targets.count > Self.scrollThresholdCount {
            let scrollView = OverlayScrollView(frame: .zero)
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            scrollView.borderType = .noBorder
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.contentView.drawsBackground = false

            let documentView = FlippedDocumentView(frame: .zero)
            documentView.translatesAutoresizingMaskIntoConstraints = false
            documentView.addSubview(rowsStack)
            scrollView.documentView = documentView
            host.addSubview(scrollView)
            listScrollView = scrollView

            rowConstraints.append(contentsOf: [
                scrollView.topAnchor.constraint(equalTo: host.topAnchor),
                scrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                scrollView.heightAnchor.constraint(equalToConstant: Self.maxScrollViewportHeight),
                documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
                documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
                documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
                rowsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 10),
                rowsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 14),
                rowsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -14),
                rowsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -10),
            ])
        } else {
            host.addSubview(rowsStack)
            rowConstraints.append(contentsOf: [
                rowsStack.topAnchor.constraint(equalTo: host.topAnchor, constant: 10),
                rowsStack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
                rowsStack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
                rowsStack.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -10),
            ])
        }

        NSLayoutConstraint.activate(rowConstraints)
        return box
    }

    private func makeSkillRow(for target: CLISkillCommand.AgentTarget, tag: Int) -> (NSView, SkillRowControls) {
        let nameLabel = NSTextField(labelWithString: target.displayName)
        nameLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let actionButton = NSButton(title: "", target: self, action: #selector(skillActionClick))
        actionButton.tag = tag
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .small
        actionButton.font = NSFont.systemFont(ofSize: 11)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [nameLabel, statusLabel, actionButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        NSLayoutConstraint.activate([
            nameLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 125),
        ])
        return (row, SkillRowControls(target: target, statusLabel: statusLabel, actionButton: actionButton))
    }

    @objc private func skillActionClick(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < skillRows.count else { return }
        let row = skillRows[sender.tag]
        let target = row.target
        switch CLISkillCommand.installedState(for: target) {
        case .inSync:
            if case let .failure(error) = CLISkillCommand.uninstall(for: target) {
                row.statusLabel.textColor = .systemRed
                row.statusLabel.stringValue = error.localizedDescription
                return
            }
        case .notInstalled, .outOfSync:
            if case let .failure(error) = CLISkillCommand.install(for: target) {
                row.statusLabel.textColor = .systemRed
                row.statusLabel.stringValue = error.localizedDescription
                return
            }
        }
        refreshSkillStates()
        onSkillsChanged?()
    }

    @objc private func doneClick(_ sender: NSButton) {
        dismiss(self)
    }

    #if DEBUG
    var rowCountForTests: Int { skillRows.count }
    var usesScrollViewForTests: Bool { listScrollView != nil }
    #endif
}
