//
//  KeyPopover.swift
//  Mos
//  录制按键时显示的 Popover UI 组件
//  Created by Claude on 2025/9/13.
//  Copyright © 2025年 Caldis. All rights reserved.
//

import Cocoa

class KeyPopover: NSObject, NSPopoverDelegate {
    private final class ContentView: NSView {
        // Keep the window at the constraints' current size while a hint changes.
        weak var resizingPopover: NSPopover?

        override func layout() {
            super.layout()
            guard let popover = resizingPopover, popover.isShown else { return }
            let size = fittingSize
            if popover.contentSize != size {
                popover.contentSize = size
            }
        }
    }

    enum RecordingHint {
        case escape
        case modifierFirst
        case primaryButtons
        case duplicate

        var localizedText: String {
            switch self {
            case .escape:
                return NSLocalizedString("Press ESC to cancel recording", comment: "ESC hint in key recording popover")
            case .modifierFirst:
                return NSLocalizedString("button-recording-modifier-first", comment: "Prompt to press a modifier before an ordinary key when recording a button binding")
            case .primaryButtons:
                return NSLocalizedString("monitor-button-capture-note", comment: "Primary clicks are reserved")
            case .duplicate:
                return NSLocalizedString("button-recording-duplicate-hint", comment: "Duplicate key hint in key recording popover")
            }
        }
    }

    // MARK: - Properties
    private var popover: NSPopover?
    var onDismiss: (() -> Void)?
    var keyPreview: KeyPreview!
    private var hintLabel: NSTextField?
    private var currentHint: RecordingHint?
    private var hintTransition = 0
    private var hintWidthConstraint: NSLayoutConstraint?
    private var hintHeightConstraint: NSLayoutConstraint?
    private var hintBottomConstraint: NSLayoutConstraint?
    private var contentView: ContentView?

    // MARK: - Constants
    private let hintHeight: CGFloat = 18
    private let minimumWidth: CGFloat = 165
    private let hintInset: CGFloat = 8
    private let hiddenHintBottomPadding: CGFloat = 10
    private let visibleHintBottomPadding: CGFloat = 5

    // MARK: - Visibility
    /// 显示录制 popover
    func show(at sourceView: NSView, behavior: NSPopover.Behavior = .transient) {
        hide() // 确保之前的 popover 被关闭
        setupPopover(behavior: behavior)
        popover?.show(relativeTo: sourceView.bounds, of: sourceView, preferredEdge: .maxY)
    }

    /// 隐藏 popover
    func hide() {
        popover?.delegate = nil
        popover?.close()
        popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        onDismiss?()
    }

    // MARK: - Public Methods
    func showHint(_ hint: RecordingHint?) {
        guard hint != currentHint, let label = hintLabel, let width = hintWidthConstraint,
              let height = hintHeightConstraint, let bottom = hintBottomConstraint else { return }
        func fittingWidth() -> CGFloat { max(minimumWidth, label.intrinsicContentSize.width + 2 * hintInset) }
        let wasVisible = currentHint != nil
        let visible = hint != nil
        let previousWidth = fittingWidth()
        let startingWidth = contentView?.bounds.width ?? minimumWidth
        currentHint = hint
        if let hint {
            label.stringValue = hint.localizedText
            label.isHidden = false
        }
        let targetWidth = visible ? fittingWidth() : minimumWidth
        let visibilityChanged = wasVisible != visible
        guard visibilityChanged || previousWidth != targetWidth else { return }

        let targetHeight = visible ? hintHeight : 0
        let targetBottom = -(visible ? visibleHintBottomPadding : hiddenHintBottomPadding)
        let targetAlpha: CGFloat = visible ? 1 : 0
        guard let popover, popover.isShown else {
            height.constant = targetHeight
            bottom.constant = targetBottom
            label.alphaValue = targetAlpha
            label.isHidden = !visible
            if !visible { label.stringValue = "" }
            updatePopoverContentSize()
            return
        }

        hintTransition += 1
        let transition = hintTransition
        // Keep the intrinsic text width from resizing the window ahead of its animation.
        if !width.isActive {
            width.constant = startingWidth
            width.isActive = true
        }
        contentView?.resizingPopover = popover
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = ANIMATION.duration
            context.allowsImplicitAnimation = true
            width.animator().constant = targetWidth
            if visibilityChanged {
                height.animator().constant = targetHeight
                bottom.animator().constant = targetBottom
                label.animator().alphaValue = targetAlpha
            }
        }, completionHandler: { [weak self, weak label] in
            guard let self, let label, self.hintLabel === label, self.hintTransition == transition else { return }
            label.isHidden = !visible
            if !visible { label.stringValue = "" }
            width.isActive = false
            self.updatePopoverContentSize()
            self.contentView?.resizingPopover = nil
        })
    }

#if DEBUG
    func testingPrepareContent() {
        hide()
        setupPopover()
    }

    var testingIsShown: Bool { popover?.isShown == true }

    var testingHintText: String? {
        currentHint == nil ? nil : hintLabel?.stringValue
    }

    var testingHintFontPointSize: CGFloat? {
        hintLabel?.font?.pointSize
    }

    var testingHintAlignment: NSTextAlignment? {
        hintLabel?.alignment
    }

    var testingHintBottomPadding: CGFloat? {
        hintBottomConstraint.map { abs($0.constant) }
    }
#endif

    // MARK: - Private Methods
    private func updatePopoverContentSize() {
        contentView?.layout()
        if let size = contentView?.fittingSize {
            popover?.contentSize = size
        }
    }

    private func getContentView() -> NSView {
        currentHint = nil
        let view = ContentView()
        view.wantsLayer = true
        contentView = view

        // 创建按键显示组件
        keyPreview = KeyPreview()
        keyPreview.translatesAutoresizingMaskIntoConstraints = false
        // 创建录制提示标签
        let hintLabel = NSTextField(labelWithString: "")
        hintLabel.font = NSFont.systemFont(ofSize: 10)
        hintLabel.textColor = NSColor.secondaryLabelColor
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.isHidden = true
        hintLabel.alphaValue = 0
        hintLabel.setContentHuggingPriority(.required, for: .vertical)
        self.hintLabel = hintLabel

        // 创建高度约束（初始为 0）
        let heightConstraint = hintLabel.heightAnchor.constraint(equalToConstant: 0)
        hintHeightConstraint = heightConstraint
        let bottomConstraint = hintLabel.bottomAnchor.constraint(
            equalTo: view.bottomAnchor,
            constant: -hiddenHintBottomPadding
        )
        hintBottomConstraint = bottomConstraint
        let widthConstraint = view.widthAnchor.constraint(equalToConstant: minimumWidth)
        widthConstraint.priority = NSLayoutConstraint.Priority(rawValue: 999)
        hintWidthConstraint = widthConstraint

        // 添加到内容视图
        view.addSubview(keyPreview)
        view.addSubview(hintLabel)

        // 设置约束
        NSLayoutConstraint.activate([
            // 按键显示约束
            keyPreview.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            keyPreview.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),

            // 录制提示约束
            hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: hintInset),
            hintLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: keyPreview.bottomAnchor, constant: 4),
            bottomConstraint,
            heightConstraint,

            // 内容视图宽度约束
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
        ])

        return view
    }

    private func setupPopover(behavior: NSPopover.Behavior = .transient) {
        let newPopover = NSPopover()
        newPopover.contentViewController = NSViewController()
        newPopover.contentViewController?.view = getContentView()
        newPopover.behavior = behavior
        newPopover.delegate = self
        popover = newPopover
    }
}
