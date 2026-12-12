//
//  ButtonOptionsContextProviding.swift
//  Mos
//  Shared helpers for view controllers that operate on global or per-application button bindings.
//

import Cocoa

protocol ButtonOptionsContextProviding: AnyObject {
    var currentTargetApplication: Application? { get set }

    func targetApplicationButtonMode() -> ButtonAppPolicyMode?
    func canEditButtonBindings() -> Bool
    func effectiveDisplayedButtonBindings() -> [ButtonBinding]
    func persistButtonBindings(_ bindings: [ButtonBinding])
}

extension ButtonOptionsContextProviding {
    func targetApplicationButtonMode() -> ButtonAppPolicyMode? {
        return currentTargetApplication?.buttonMode
    }

    func canEditButtonBindings() -> Bool {
        guard let application = currentTargetApplication else { return true }
        return application.buttonMode == .custom
    }

    func effectiveDisplayedButtonBindings() -> [ButtonBinding] {
        guard let application = currentTargetApplication else {
            return Options.shared.buttons.binding
        }
        switch application.buttonMode {
        case .inherit:
            return Options.shared.buttons.binding
        case .custom:
            return application.buttons.binding
        case .disabled:
            return []
        }
    }

    func persistButtonBindings(_ bindings: [ButtonBinding]) {
        guard let application = currentTargetApplication else {
            Options.shared.buttons.binding = bindings
            return
        }
        guard application.buttonMode == .custom else { return }
        application.buttons.binding = bindings
    }
}
