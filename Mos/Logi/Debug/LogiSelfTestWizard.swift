//
//  LogiSelfTestWizard.swift
//  Mos
//
//  DEBUG-only compact floating HUD panel for human-in-the-loop Logitech HID++
//  physical button verification. Matches LogiDebugPanel's vibrantDark HUD design
//  language, reacts in real time to physical down/up transitions, auto-advances
//  steps without requiring mouse clicks, and mirrors progress to JSON for agents.
//

#if DEBUG
import Cocoa

final class LogiSelfTestWizard: NSObject, NSWindowDelegate {

    static let shared = LogiSelfTestWizard()

    // MARK: - Design Tokens (Aligned with LogiDebugPanel)

    private struct Theme {
        static let panelWidth: CGFloat = 356
        static let accentBlue = NSColor(calibratedRed: 0.40, green: 0.60, blue: 1.00, alpha: 1.0)
        static let accentAmber = NSColor(calibratedRed: 1.00, green: 0.78, blue: 0.22, alpha: 1.0)
        static let accentGreen = NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.42, alpha: 1.0)
        static let accentRed = NSColor(calibratedRed: 1.00, green: 0.34, blue: 0.34, alpha: 1.0)
        static let cardFill = NSColor(calibratedWhite: 1.0, alpha: 0.055)
        static let cardBorder = NSColor(calibratedWhite: 1.0, alpha: 0.09)
        static let listFill = NSColor(calibratedWhite: 0.0, alpha: 0.26)
        static let listBorder = NSColor(calibratedWhite: 1.0, alpha: 0.07)
        static let pillTrack = NSColor(calibratedWhite: 1.0, alpha: 0.11)
    }

    // MARK: - State

    private var panel: NSPanel?
    private var hudView: LogiInteractiveTestHUDView?
    let runner = LogiSelfTestRunner()

    private override init() {
        super.init()
        runner.onProgressChange = { [weak self] snapshot in
            self?.hudView?.apply(snapshot: snapshot)
            self?.resizePanelToFitContentIfNeeded()
        }
    }

    var statusFileURL: URL { runner.statusFileURL }

    // MARK: - Public Entry Points

    /// Opens the compact floating HUD and starts auto-detected physical button verification.
    func show(anchoredTo parentWindow: NSWindow? = nil, timeoutPerStep: TimeInterval = 30.0) {
        ensurePanel(anchoredTo: parentWindow)
        runner.startAutoDetected(timeoutPerStep: timeoutPerStep)
        presentPanel()
    }

    /// Opens the HUD driven by explicit steps (used by `LogiBridgeDeviceTests` / `--interactive`).
    func startInteractiveSession(
        steps: [InteractiveButtonStep],
        deviceName: String,
        connectionMode: String,
        autoManageDivert: Bool = true,
        anchoredTo parentWindow: NSWindow? = nil,
        completion: ((InteractiveSessionProgressSnapshot) -> Void)? = nil
    ) {
        ensurePanel(anchoredTo: parentWindow)
        runner.start(
            steps: steps,
            deviceName: deviceName,
            connectionMode: connectionMode,
            autoManageDivert: autoManageDivert,
            completion: completion
        )
        presentPanel()
    }

    func dismiss() {
        runner.cancel()
        panel?.orderOut(nil)
    }

    /// Preview helper for offscreen layout verification (`UILayoutSmokeTests`).
    static func makeContentViewForPreview(snapshot: InteractiveSessionProgressSnapshot) -> NSView {
        let view = LogiInteractiveTestHUDView(frame: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 320))
        view.apply(snapshot: snapshot)
        return view
    }

    // MARK: - Panel Construction

    private func ensurePanel(anchoredTo parentWindow: NSWindow?) {
        if let existing = panel {
            reposition(existing, relativeTo: parentWindow)
            return
        }

        let contentView = LogiInteractiveTestHUDView(frame: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 320))
        contentView.onSkip = { [weak self] in self?.runner.skipCurrentStep() }
        contentView.onRetry = { [weak self] in
            guard let self else { return }
            if self.runner.currentSnapshot.status == .running || self.runner.currentSnapshot.status == .failed {
                if self.runner.currentSnapshot.currentStepIndex > 0 {
                    self.runner.retryCurrentStep()
                } else {
                    self.runner.startAutoDetected()
                }
            } else {
                self.runner.startAutoDetected()
            }
        }
        contentView.onClose = { [weak self] in
            self?.dismiss()
        }

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 320))
        effect.autoresizingMask = [.width, .height]
        effect.state = .active
        effect.blendingMode = .behindWindow
        if #available(macOS 10.14, *) {
            effect.material = .hudWindow
        } else {
            effect.material = .dark
        }
        contentView.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: effect.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])

        let win = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 320),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "HID++ Interactive Test"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.hasShadow = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.appearance = NSAppearance(named: .vibrantDark)
        if #available(macOS 11.0, *) {
            win.titlebarSeparatorStyle = .none
        }
        win.contentView = effect
        win.delegate = self

        self.hudView = contentView
        self.panel = win
        reposition(win, relativeTo: parentWindow)
    }

    private func presentPanel() {
        guard let win = panel else { return }
        resizePanelToFitContentIfNeeded()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func resizePanelToFitContentIfNeeded() {
        guard let win = panel, let content = hudView else { return }
        content.layoutSubtreeIfNeeded()
        let targetContentHeight = ceil(content.fittingSize.height)
        guard targetContentHeight > 0 else { return }
        let currentContentHeight = win.contentRect(forFrameRect: win.frame).height
        guard abs(currentContentHeight - targetContentHeight) > 2 else { return }
        let targetFrameSize = win.frameRect(
            forContentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: targetContentHeight)
        ).size
        var nextFrame = win.frame
        let deltaY = targetFrameSize.height - nextFrame.height
        nextFrame.origin.y -= deltaY
        nextFrame.size = targetFrameSize
        win.setFrame(nextFrame, display: true, animate: false)
    }

    private func reposition(_ win: NSPanel, relativeTo parentWindow: NSWindow?) {
        if let parent = parentWindow, parent.isVisible {
            let pf = parent.frame
            let wf = win.frame
            let x = pf.midX - wf.width / 2
            let y = pf.midY - wf.height / 2 + 24
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            win.center()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if runner.currentSnapshot.status == .running {
            runner.cancel()
        }
    }
}

// MARK: - Compact Interactive HUD View

final class LogiInteractiveTestHUDView: NSView {

    private struct Palette {
        static let blue = NSColor(calibratedRed: 0.40, green: 0.60, blue: 1.00, alpha: 1.0)
        static let amber = NSColor(calibratedRed: 1.00, green: 0.78, blue: 0.22, alpha: 1.0)
        static let green = NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.42, alpha: 1.0)
        static let red = NSColor(calibratedRed: 1.00, green: 0.34, blue: 0.34, alpha: 1.0)
        static let muted = NSColor(calibratedWhite: 1.0, alpha: 0.30)
        static let textSecondary = NSColor(calibratedWhite: 1.0, alpha: 0.72)
        static let textMuted = NSColor(calibratedWhite: 1.0, alpha: 0.50)
        static let cardBg = NSColor(calibratedWhite: 0.0, alpha: 0.18)
        static let cardBorder = NSColor(calibratedWhite: 1.0, alpha: 0.09)
        static let listBg = NSColor(calibratedWhite: 0.0, alpha: 0.26)
        static let listBorder = NSColor(calibratedWhite: 1.0, alpha: 0.08)
        static let trackBg = NSColor(calibratedWhite: 1.0, alpha: 0.14)
    }

    var onSkip: (() -> Void)?
    var onRetry: (() -> Void)?
    var onClose: (() -> Void)?

    // Header
    private let statusDot = NSView()
    private let deviceTitleLabel = NSTextField(labelWithString: "")
    private let transportBadgeContainer = NSView()
    private let transportBadgeLabel = NSTextField(labelWithString: "")
    private let stepCounterLabel = NSTextField(labelWithString: "")

    // Segmented progress strip
    private let progressStrip = NSStackView()

    // Hero interactive target card
    private let heroCard = NSView()
    private let keycapPill = NSView()
    private let keycapIconView = NSImageView()
    private let keycapFallbackDot = NSView()
    private let keycapTitleLabel = NSTextField(labelWithString: "")
    private let cidMetaLabel = NSTextField(labelWithString: "")
    private let feedbackLabel = NSTextField(wrappingLabelWithString: "")

    // Compact step checklist
    private let stepsCard = NSView()
    private let stepsStack = NSStackView()

    // Footer
    private let footerHintLabel = NSTextField(labelWithString: "")
    private let skipButton = NSButton()
    private let retryButton = NSButton()
    private let closeButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        appearance = NSAppearance(named: .vibrantDark)
        buildHierarchy()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildHierarchy() {
        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 32),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
        ])

        // 1. Header Row
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.layer?.backgroundColor = Palette.blue.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])

        deviceTitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        deviceTitleLabel.textColor = .labelColor
        deviceTitleLabel.lineBreakMode = .byTruncatingTail
        deviceTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        transportBadgeContainer.wantsLayer = true
        transportBadgeContainer.layer?.cornerRadius = 4
        transportBadgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.09).cgColor
        transportBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        transportBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        transportBadgeLabel.textColor = .secondaryLabelColor
        transportBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        transportBadgeContainer.addSubview(transportBadgeLabel)
        NSLayoutConstraint.activate([
            transportBadgeLabel.leadingAnchor.constraint(equalTo: transportBadgeContainer.leadingAnchor, constant: 5),
            transportBadgeLabel.trailingAnchor.constraint(equalTo: transportBadgeContainer.trailingAnchor, constant: -5),
            transportBadgeLabel.topAnchor.constraint(equalTo: transportBadgeContainer.topAnchor, constant: 2),
            transportBadgeLabel.bottomAnchor.constraint(equalTo: transportBadgeContainer.bottomAnchor, constant: -2),
        ])

        let headerSpacer = NSView()
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        stepCounterLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        stepCounterLabel.textColor = .secondaryLabelColor
        stepCounterLabel.alignment = .right
        stepCounterLabel.setContentHuggingPriority(.required, for: .horizontal)

        headerRow.addArrangedSubview(statusDot)
        headerRow.addArrangedSubview(deviceTitleLabel)
        headerRow.addArrangedSubview(transportBadgeContainer)
        headerRow.addArrangedSubview(headerSpacer)
        headerRow.addArrangedSubview(stepCounterLabel)
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // 2. Segmented Progress Strip
        progressStrip.orientation = .horizontal
        progressStrip.distribution = .fillEqually
        progressStrip.spacing = 4
        progressStrip.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(progressStrip)
        NSLayoutConstraint.activate([
            progressStrip.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressStrip.heightAnchor.constraint(equalToConstant: 4),
        ])

        // 3. Hero Interactive Target Card (calm neutral surface matching LogiDebugPanel)
        heroCard.wantsLayer = true
        heroCard.layer?.cornerRadius = 10
        heroCard.layer?.backgroundColor = Palette.cardBg.cgColor
        heroCard.layer?.borderWidth = 1
        heroCard.layer?.borderColor = Palette.cardBorder.cgColor
        heroCard.translatesAutoresizingMaskIntoConstraints = false

        let heroInner = NSStackView()
        heroInner.orientation = .vertical
        heroInner.alignment = .centerX
        heroInner.spacing = 8
        heroInner.translatesAutoresizingMaskIntoConstraints = false
        heroCard.addSubview(heroInner)

        // Keycap Pill (direct Auto Layout constraints — avoids nested NSStackView hugging ambiguity)
        keycapPill.wantsLayer = true
        keycapPill.layer?.cornerRadius = 10
        keycapPill.layer?.borderWidth = 1.5
        keycapPill.translatesAutoresizingMaskIntoConstraints = false

        keycapIconView.translatesAutoresizingMaskIntoConstraints = false
        keycapIconView.imageScaling = .scaleProportionallyDown

        keycapFallbackDot.wantsLayer = true
        keycapFallbackDot.layer?.cornerRadius = 4
        keycapFallbackDot.translatesAutoresizingMaskIntoConstraints = false

        keycapTitleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        keycapTitleLabel.textColor = .labelColor
        keycapTitleLabel.lineBreakMode = .byTruncatingTail
        keycapTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        keycapTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        keycapTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let leadingVisual: NSView
        let visualSize: CGFloat
        if #available(macOS 11.0, *) {
            keycapFallbackDot.isHidden = true
            leadingVisual = keycapIconView
            visualSize = 16
        } else {
            keycapIconView.isHidden = true
            leadingVisual = keycapFallbackDot
            visualSize = 8
        }
        keycapPill.addSubview(leadingVisual)
        keycapPill.addSubview(keycapTitleLabel)

        NSLayoutConstraint.activate([
            leadingVisual.leadingAnchor.constraint(equalTo: keycapPill.leadingAnchor, constant: 16),
            leadingVisual.centerYAnchor.constraint(equalTo: keycapPill.centerYAnchor),
            leadingVisual.widthAnchor.constraint(equalToConstant: visualSize),
            leadingVisual.heightAnchor.constraint(equalToConstant: visualSize),

            keycapTitleLabel.leadingAnchor.constraint(equalTo: leadingVisual.trailingAnchor, constant: 8),
            keycapTitleLabel.trailingAnchor.constraint(equalTo: keycapPill.trailingAnchor, constant: -16),
            keycapTitleLabel.topAnchor.constraint(equalTo: keycapPill.topAnchor, constant: 9),
            keycapTitleLabel.bottomAnchor.constraint(equalTo: keycapPill.bottomAnchor, constant: -9),
        ])

        cidMetaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        cidMetaLabel.textColor = Palette.textMuted
        cidMetaLabel.alignment = .center

        feedbackLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        feedbackLabel.textColor = NSColor(calibratedWhite: 1.0, alpha: 0.78)
        feedbackLabel.alignment = .center
        feedbackLabel.maximumNumberOfLines = 2
        feedbackLabel.preferredMaxLayoutWidth = 290

        heroInner.addArrangedSubview(keycapPill)
        heroInner.addArrangedSubview(cidMetaLabel)
        heroInner.addArrangedSubview(feedbackLabel)
        keycapPill.widthAnchor.constraint(lessThanOrEqualTo: heroInner.widthAnchor).isActive = true

        heroInner.setHuggingPriority(.required, for: .vertical)

        NSLayoutConstraint.activate([
            heroCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 118),
            heroInner.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: 14),
            heroInner.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -14),
            heroInner.centerYAnchor.constraint(equalTo: heroCard.centerYAnchor),
            heroInner.topAnchor.constraint(greaterThanOrEqualTo: heroCard.topAnchor, constant: 16),
            heroInner.bottomAnchor.constraint(lessThanOrEqualTo: heroCard.bottomAnchor, constant: -16),
        ])

        rootStack.addArrangedSubview(heroCard)
        heroCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // 4. Compact Step Checklist Card
        stepsCard.wantsLayer = true
        stepsCard.layer?.cornerRadius = 10
        stepsCard.layer?.backgroundColor = Palette.listBg.cgColor
        stepsCard.layer?.borderWidth = 1
        stepsCard.layer?.borderColor = Palette.listBorder.cgColor
        stepsCard.translatesAutoresizingMaskIntoConstraints = false

        stepsStack.orientation = .vertical
        stepsStack.alignment = .leading
        stepsStack.spacing = 4
        stepsStack.translatesAutoresizingMaskIntoConstraints = false
        stepsCard.addSubview(stepsStack)
        NSLayoutConstraint.activate([
            stepsStack.leadingAnchor.constraint(equalTo: stepsCard.leadingAnchor, constant: 10),
            stepsStack.trailingAnchor.constraint(equalTo: stepsCard.trailingAnchor, constant: -10),
            stepsStack.topAnchor.constraint(equalTo: stepsCard.topAnchor, constant: 8),
            stepsStack.bottomAnchor.constraint(equalTo: stepsCard.bottomAnchor, constant: -8),
        ])

        rootStack.addArrangedSubview(stepsCard)
        stepsCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // 5. Minimal Footer Row
        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 6
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        footerHintLabel.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        footerHintLabel.textColor = Palette.textMuted
        footerHintLabel.stringValue = LogiInteractiveCopy.footerHint
        footerHintLabel.lineBreakMode = .byTruncatingTail
        footerHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footerSpacer = NSView()
        footerSpacer.translatesAutoresizingMaskIntoConstraints = false
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configurePillButton(skipButton, title: LogiInteractiveCopy.skipTitle, tint: NSColor(calibratedWhite: 1.0, alpha: 0.7), action: #selector(skipPressed))
        configurePillButton(retryButton, title: LogiInteractiveCopy.retryTitle, tint: Palette.amber, action: #selector(retryPressed))
        configurePillButton(closeButton, title: LogiInteractiveCopy.cancelTitle, tint: Palette.blue, action: #selector(closePressed))

        footerRow.addArrangedSubview(footerHintLabel)
        footerRow.addArrangedSubview(footerSpacer)
        footerRow.addArrangedSubview(retryButton)
        footerRow.addArrangedSubview(skipButton)
        footerRow.addArrangedSubview(closeButton)

        rootStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func configurePillButton(_ btn: NSButton, title: String, tint: NSColor, action: Selector) {
        btn.title = title
        btn.target = self
        btn.action = action
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.layer?.cornerRadius = 5
        btn.layer?.borderWidth = 1
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.setContentHuggingPriority(.required, for: .horizontal)
        applyButtonStyle(btn, tint: tint, emphasized: false)
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 24),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 54),
        ])
    }

    private func applyButtonStyle(_ btn: NSButton, tint: NSColor, emphasized: Bool) {
        btn.layer?.backgroundColor = tint.withAlphaComponent(emphasized ? 0.24 : 0.12).cgColor
        btn.layer?.borderColor = tint.withAlphaComponent(emphasized ? 0.48 : 0.24).cgColor
        if #available(macOS 10.14, *) {
            btn.contentTintColor = emphasized ? .white : .labelColor
        }
    }

    // MARK: - Live State Rendering

    func apply(snapshot: InteractiveSessionProgressSnapshot) {
        // Header
        deviceTitleLabel.stringValue = snapshot.deviceName.isEmpty ? "Logitech HID++" : snapshot.deviceName
        let modeText: String = {
            switch snapshot.connectionMode {
            case "ble-direct": return "BLE"
            case "usb-receiver": return "Receiver"
            default: return snapshot.connectionMode.uppercased()
            }
        }()
        transportBadgeLabel.stringValue = modeText
        transportBadgeContainer.isHidden = modeText.isEmpty || modeText == "NONE"

        if snapshot.totalSteps > 0 {
            let shownStep = snapshot.currentStepIndex > 0 ? snapshot.currentStepIndex : snapshot.totalSteps
            stepCounterLabel.stringValue = "\(shownStep) / \(snapshot.totalSteps)"
        } else {
            stepCounterLabel.stringValue = "--"
        }

        // Active step & semantic accent color
        let activeStep: InteractiveStepSnapshot? = {
            guard snapshot.currentStepIndex > 0, snapshot.currentStepIndex <= snapshot.steps.count else { return nil }
            return snapshot.steps[snapshot.currentStepIndex - 1]
        }()

        let accent: NSColor
        let symbolName: String
        switch snapshot.status {
        case .passed:
            accent = Palette.green
            symbolName = "checkmark.circle.fill"
        case .partial:
            accent = Palette.amber
            symbolName = "checkmark.circle"
        case .cancelled:
            accent = Palette.muted
            symbolName = "xmark.circle"
        case .failed:
            accent = Palette.red
            symbolName = "exclamationmark.triangle.fill"
        case .idle, .running:
            switch activeStep?.state {
            case .runningAuto:
                accent = Palette.blue
                symbolName = "arrow.triangle.2.circlepath"
            case .pressedDown:
                accent = Palette.amber
                symbolName = "hand.tap.fill"
            case .passed:
                accent = Palette.green
                symbolName = "checkmark.circle.fill"
            case .failed:
                accent = Palette.red
                symbolName = "clock.badge.exclamationmark"
            default:
                accent = Palette.blue
                symbolName = "computermouse.fill"
            }
        }

        statusDot.layer?.backgroundColor = accent.cgColor

        // Segmented Progress Strip
        rebuildProgressStrip(steps: snapshot.steps)

        // Hero Card keeps neutral LogiDebugPanel border; only keycap pill carries live state accent.
        heroCard.layer?.borderColor = Palette.cardBorder.cgColor
        keycapPill.layer?.backgroundColor = accent.withAlphaComponent(activeStep?.state == .pressedDown ? 0.22 : 0.14).cgColor
        keycapPill.layer?.borderColor = accent.withAlphaComponent(activeStep?.state == .pressedDown ? 0.85 : 0.45).cgColor
        keycapFallbackDot.layer?.backgroundColor = accent.cgColor
        if #available(macOS 11.0, *) {
            keycapIconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            keycapIconView.contentTintColor = accent
        }

        if let step = activeStep {
            keycapTitleLabel.stringValue = step.title
            let timerSuffix = (snapshot.remainingSeconds > 0 && step.state != .passed && step.state != .runningAuto)
                ? " · \(snapshot.remainingSeconds)s"
                : ""
            switch step.kind {
            case .autoDivertVerify, .autoDivertRestore:
                cidMetaLabel.stringValue = "HID++ · GetControlReporting"
            case .nativeMouseButton:
                cidMetaLabel.stringValue = "\(step.channel) · CID \(step.cid)\(timerSuffix)"
            case .hidppButton:
                cidMetaLabel.stringValue = "HID++ · CID \(step.cid) · #\(step.mosCode)\(timerSuffix)"
            }
            cidMetaLabel.isHidden = false
            feedbackLabel.stringValue = snapshot.liveFeedback.isEmpty ? snapshot.promptText : snapshot.liveFeedback
            feedbackLabel.textColor = (step.state == .pressedDown)
                ? Palette.amber
                : (step.state == .passed ? Palette.green : (step.state == .failed ? Palette.red : NSColor(calibratedWhite: 1.0, alpha: 0.82)))
        } else {
            switch snapshot.status {
            case .passed:
                keycapTitleLabel.stringValue = LogiInteractiveCopy.prefersChinese ? "全部通过" : "All Verified"
            case .partial:
                keycapTitleLabel.stringValue = LogiInteractiveCopy.prefersChinese ? "部分通过" : "Partially Verified"
            case .cancelled:
                keycapTitleLabel.stringValue = LogiInteractiveCopy.prefersChinese ? "已取消" : "Cancelled"
            default:
                keycapTitleLabel.stringValue = LogiInteractiveCopy.prefersChinese ? "未通过" : "Incomplete"
            }
            cidMetaLabel.stringValue = ""
            cidMetaLabel.isHidden = true
            feedbackLabel.stringValue = snapshot.promptText
            feedbackLabel.textColor = (snapshot.status == .passed) ? Palette.green : (snapshot.status == .partial ? Palette.textSecondary : Palette.red)
        }

        // Compact Step Checklist
        rebuildStepsList(steps: snapshot.steps)
        stepsCard.isHidden = snapshot.steps.isEmpty

        // Footer Buttons
        let isStepTimedOut = (snapshot.status == .running && activeStep?.state == .failed)
        let isFinished = (snapshot.status == .passed || snapshot.status == .partial || snapshot.status == .failed || snapshot.status == .cancelled)

        skipButton.isHidden = isFinished || snapshot.totalSteps == 0
        retryButton.isHidden = !(isStepTimedOut || isFinished)
        retryButton.title = isFinished ? LogiInteractiveCopy.runAgainTitle : LogiInteractiveCopy.retryTitle
        applyButtonStyle(retryButton, tint: isStepTimedOut ? Palette.amber : Palette.blue, emphasized: isStepTimedOut)

        closeButton.title = isFinished ? LogiInteractiveCopy.doneTitle : LogiInteractiveCopy.cancelTitle
        applyButtonStyle(closeButton, tint: isFinished ? Palette.blue : NSColor(calibratedWhite: 1.0, alpha: 0.55), emphasized: isFinished)
    }

    private func rebuildProgressStrip(steps: [InteractiveStepSnapshot]) {
        for view in progressStrip.arrangedSubviews {
            progressStrip.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let count = max(steps.count, 1)
        for i in 0..<count {
            let seg = NSView()
            seg.wantsLayer = true
            seg.layer?.cornerRadius = 2
            seg.translatesAutoresizingMaskIntoConstraints = false
            let color: NSColor
            if i < steps.count {
                switch steps[i].state {
                case .passed: color = Palette.green
                case .pressedDown: color = Palette.amber
                case .waitingDown, .runningAuto: color = Palette.blue
                case .failed: color = Palette.red
                case .skipped: color = Palette.muted
                case .pending: color = Palette.trackBg
                }
            } else {
                color = Palette.trackBg
            }
            seg.layer?.backgroundColor = color.cgColor
            progressStrip.addArrangedSubview(seg)
            seg.heightAnchor.constraint(equalToConstant: 4).isActive = true
        }
    }

    private func rebuildStepsList(steps: [InteractiveStepSnapshot]) {
        for view in stepsStack.arrangedSubviews {
            stepsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for step in steps {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false

            let glyph: String
            let glyphColor: NSColor
            switch step.state {
            case .passed: glyph = "✓"; glyphColor = Palette.green
            case .pressedDown: glyph = "◉"; glyphColor = Palette.amber
            case .waitingDown, .runningAuto: glyph = "●"; glyphColor = Palette.blue
            case .failed: glyph = "✕"; glyphColor = Palette.red
            case .skipped: glyph = "⊘"; glyphColor = Palette.muted
            case .pending: glyph = "○"; glyphColor = NSColor(calibratedWhite: 1.0, alpha: 0.28)
            }

            let iconLabel = NSTextField(labelWithString: glyph)
            iconLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            iconLabel.textColor = glyphColor
            iconLabel.alignment = .center
            iconLabel.translatesAutoresizingMaskIntoConstraints = false
            iconLabel.widthAnchor.constraint(equalToConstant: 14).isActive = true

            let titleLabel = NSTextField(labelWithString: step.title)
            titleLabel.font = NSFont.systemFont(ofSize: 11, weight: (step.state == .waitingDown || step.state == .pressedDown || step.state == .runningAuto) ? .semibold : .regular)
            titleLabel.textColor = (step.state == .pending || step.state == .skipped) ? .secondaryLabelColor : .labelColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let tagText = step.kind == .hidppButton ? "\(step.cid) · HID++" : step.channel
            let cidLabel = NSTextField(labelWithString: tagText)
            cidLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
            cidLabel.textColor = Palette.textMuted
            cidLabel.setContentHuggingPriority(.required, for: .horizontal)
            cidLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let badgeLabel = NSTextField(labelWithString: LogiInteractiveCopy.statusBadge(for: step.state, durationMs: step.durationMs))
            badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            badgeLabel.textColor = (step.state == .pending) ? Palette.textMuted : glyphColor
            badgeLabel.alignment = .right
            badgeLabel.setContentHuggingPriority(.required, for: .horizontal)

            row.addArrangedSubview(iconLabel)
            row.addArrangedSubview(titleLabel)
            row.addArrangedSubview(cidLabel)
            row.addArrangedSubview(spacer)
            row.addArrangedSubview(badgeLabel)

            stepsStack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: stepsStack.widthAnchor),
                row.heightAnchor.constraint(equalToConstant: 20),
            ])
        }
    }

    // MARK: - Actions

    @objc private func skipPressed() { onSkip?() }
    @objc private func retryPressed() { onRetry?() }
    @objc private func closePressed() { onClose?() }
}
#endif
