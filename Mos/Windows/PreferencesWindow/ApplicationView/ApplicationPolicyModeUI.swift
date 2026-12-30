//
//  ApplicationPolicyModeUI.swift
//  Mos
//  Shared 3-state policy mode controls and table button styling for per-application Scrolling & Buttons settings.
//

import Cocoa

enum ApplicationPolicyModeOption: Int, CaseIterable {
    case inherit = 0
    case custom = 1
    case disabled = 2

    init(scrollMode: ScrollAppPolicyMode) {
        switch scrollMode {
        case .inherit: self = .inherit
        case .custom: self = .custom
        case .disabled: self = .disabled
        }
    }

    init(buttonMode: ButtonAppPolicyMode) {
        switch buttonMode {
        case .inherit: self = .inherit
        case .custom: self = .custom
        case .disabled: self = .disabled
        }
    }

    var scrollMode: ScrollAppPolicyMode {
        switch self {
        case .inherit: return .inherit
        case .custom: return .custom
        case .disabled: return .disabled
        }
    }

    var buttonMode: ButtonAppPolicyMode {
        switch self {
        case .inherit: return .inherit
        case .custom: return .custom
        case .disabled: return .disabled
        }
    }

    var localizedTitle: String {
        switch self {
        case .inherit:
            return NSLocalizedString("app_policy_mode_inherit", comment: "Per-app policy mode: inherit global settings")
        case .custom:
            return NSLocalizedString("app_policy_mode_custom", comment: "Per-app policy mode: custom settings for this app")
        case .disabled:
            return NSLocalizedString("app_policy_mode_disabled", comment: "Per-app policy mode: disabled for this app")
        }
    }
}

enum ApplicationPolicyModeUI {

    static func makePolicyModePopUpButton(target: AnyObject, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        popup.setContentHuggingPriority(.required, for: .horizontal)
        popup.setContentCompressionResistancePriority(.required, for: .horizontal)
        for option in ApplicationPolicyModeOption.allCases {
            let item = NSMenuItem(title: option.localizedTitle, action: nil, keyEquivalent: "")
            item.tag = option.rawValue
            popup.menu?.addItem(item)
        }
        popup.target = target
        popup.action = action
        return popup
    }

    static func select(_ option: ApplicationPolicyModeOption, in popup: NSPopUpButton?) {
        popup?.selectItem(withTag: option.rawValue)
    }

    static func selectedOption(in popup: NSPopUpButton) -> ApplicationPolicyModeOption? {
        guard let tag = popup.selectedItem?.tag else { return nil }
        return ApplicationPolicyModeOption(rawValue: tag)
    }

    static func applyModeButtonStyle(
        _ button: NSButton,
        mode: ApplicationPolicyModeOption,
        domainTitle: String,
        customDetailCount: Int? = nil
    ) {
        if #available(macOS 10.14, *) {
            switch mode {
            case .inherit:
                button.contentTintColor = nil
            case .custom:
                button.contentTintColor = .controlAccentColor
            case .disabled:
                button.contentTintColor = .tertiaryLabelColor
            }
        }
        button.alphaValue = mode == .disabled ? 0.45 : 1.0

        let statusText: String
        if mode == .custom, let count = customDetailCount {
            statusText = "\(mode.localizedTitle) (\(count))"
        } else {
            statusText = mode.localizedTitle
        }
        let summary = "\(domainTitle): \(statusText)"
        button.toolTip = summary
        button.setAccessibilityTitle(summary)
    }
}
