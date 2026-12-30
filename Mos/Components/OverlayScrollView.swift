//
//  OverlayScrollView.swift
//  Mos
//  固定使用 macOS 原生 .overlay 悬浮细滚动条, 防止外接鼠标接入时被系统回切到
//  17 pt 占位式 .legacy 滚动条导致右侧内容挤压、列头错位或 inset 选中胶囊退化.
//

import Cocoa

class OverlayScrollView: NSScrollView {
    private var preferredStyleObserver: NSObjectProtocol?

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        enforceOverlayStyle()
        registerPreferredStyleObserver()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        enforceOverlayStyle()
        registerPreferredStyleObserver()
    }

    deinit {
        if let observer = preferredStyleObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func awakeFromNib() {
        super.awakeFromNib()
        enforceOverlayStyle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceOverlayStyle()
    }

    override func tile() {
        enforceOverlayStyle()
        super.tile()
    }

    private func enforceOverlayStyle() {
        if super.scrollerStyle != .overlay {
            super.scrollerStyle = .overlay
        }
        if let vScroller = verticalScroller, vScroller.scrollerStyle != .overlay {
            vScroller.scrollerStyle = .overlay
        }
        if let hScroller = horizontalScroller, hScroller.scrollerStyle != .overlay {
            hScroller.scrollerStyle = .overlay
        }
        autohidesScrollers = true
    }

    private func registerPreferredStyleObserver() {
        preferredStyleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.enforceOverlayStyle()
            self.tile()
        }
    }
}
