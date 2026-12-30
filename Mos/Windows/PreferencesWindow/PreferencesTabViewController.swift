//
//  PreferencesTabViewController.swift
//  Mos
//  偏好设置的 TabViewController 容器
//  Created by Caldis on 2017/1/20.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

class PreferencesTabViewController: NSTabViewController {

    private let backdrop = NSVisualEffectView()
    private var requestedContentSize: NSSize?

    override func viewDidAppear() {
        super.viewDidAppear()
        if backdrop.superview == nil {
            // Let the selected pane keep its fitting size while the window animates below it.
            let tabConstraints = view.constraints.filter {
                $0.firstItem === tabView || $0.secondItem === tabView
            }
            NSLayoutConstraint.deactivate(tabConstraints)
            backdrop.blendingMode = .behindWindow
            if #available(macOS 10.14, *) { backdrop.material = .toolTip }
            view.addSubview(backdrop, positioned: .below, relativeTo: tabView)
            // Keep the existing material behind the transparent toolbar, including during a resize.
            backdrop.frame.size = NSSize(width: 1000, height: 1000)
            NSLayoutConstraint.activate([
                tabView.topAnchor.constraint(equalTo: view.topAnchor),
                tabView.leftAnchor.constraint(equalTo: view.leftAnchor),
                backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                backdrop.leftAnchor.constraint(equalTo: view.leftAnchor)
            ])
        }
        requestedContentSize = nil
        if let pane = tabView.selectedTabViewItem?.viewController {
            updateWindowSize(for: pane, animated: false)
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let pane = tabViewItem?.viewController {
            updateWindowSize(for: pane)
        }
    }

    // Declare flexible spacers via the toolbar delegate rather than mutating toolbar items in windowDidLoad
    // so macOS 26+ computes preference platter widths consistently on initial display and appearance changes.
    override func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var identifiers = super.toolbarDefaultItemIdentifiers(toolbar)
        if #available(macOS 11.0, *) {
            for index in stride(from: min(4, identifiers.count - 1), through: 1, by: -1) {
                identifiers.insert(.flexibleSpace, at: index)
            }
        } else if identifiers.count > 3 {
            identifiers.insert(.flexibleSpace, at: 3)
        }
        return identifiers
    }

    override func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var identifiers = super.toolbarAllowedItemIdentifiers(toolbar)
        if !identifiers.contains(.flexibleSpace) {
            identifiers.append(.flexibleSpace)
        }
        return identifiers
    }

    func updateWindowSize(for pane: NSViewController, animated: Bool = true) {
        guard backdrop.superview != nil, let window = view.window,
              pane === tabView.selectedTabViewItem?.viewController else { return }
        pane.view.layoutSubtreeIfNeeded()
        let size = pane.view.fittingSize
        guard size.width > 0, size.height > 0, size != requestedContentSize else { return }
        requestedContentSize = size

        // AppKit sizes the content below the toolbar and keeps the window's top edge in place.
        if animated && window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            Utils.groupAnimatorContainer { _ in window.setContentSize(size) }
        } else {
            window.setContentSize(size)
        }
    }
}
