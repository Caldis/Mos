import Cocoa
import Foundation

// Minimal support stubs for compiling the real 6-file hotkey hot-path slice with
// `swiftc -O -whole-module-optimization`:
// - Mos/ButtonCore/CompiledButtonPolicy.swift
// - Mos/Options/ApplicationPolicyContext.swift
// - Mos/InputEvent/InputEvent.swift
// - Mos/Keys/KeyCode.swift
// - Mos/Windows/PreferencesWindow/ButtonsView/RecordedEvent.swift
// - Mos/Utils/EnhanceArray.swift

enum ButtonAppPolicyMode: String, Codable, CaseIterable, Equatable {
    case inherit
    case custom
    case disabled
}

struct ButtonBindingTriggerKey: Hashable {
    let type: EventType
    let code: UInt16
}

struct OpenTargetPayload: Codable, Equatable {
    let target: String
}

enum ResolvedAction {
    case customKey(code: UInt16, modifiers: UInt64)
    case customMouseButton(code: UInt16, modifiers: UInt64)
    case mouseButton(code: UInt16, modifiers: UInt64)
    case systemShortcut(Int)
    case openTarget(OpenTargetPayload)
    case mosScroll(Int)
    case logiAction(Int)
}

final class ShortcutExecutor {
    static let shared = ShortcutExecutor()

    func resolveAction(named name: String, binding: ButtonBinding) -> ResolvedAction? {
        if name == ButtonBinding.openTargetSentinel, let payload = binding.openTarget {
            return .openTarget(payload)
        }
        if let code = binding.cachedCustomCode, let mods = binding.cachedCustomModifiers {
            if binding.cachedCustomType == .mouse {
                return .customMouseButton(code: code, modifiers: mods)
            }
            return .customKey(code: code, modifiers: mods)
        }
        if name == "mosScrollDash" || name == "mosScrollToggle" || name == "mosScrollBlock" {
            return .mosScroll(1)
        }
        if name.hasPrefix("logi") {
            return .logiAction(1)
        }
        return name.isEmpty ? nil : .systemShortcut(1)
    }
}

final class Application: Codable {
    var path: String
    var bundleIdentifier: String?

    init(path: String, bundleIdentifier: String? = nil) {
        self.path = path
        self.bundleIdentifier = bundleIdentifier
    }
}

enum OptionsDomain: Hashable {
    case application
}

final class OPTIONS_APPLICATION_DEFAULT {
    var applications: EnhanceArray<Application> = EnhanceArray(
        withArray: [],
        matchKey: "path",
        keyExtractor: { $0.path }
    )
}

final class Options {
    static let shared = Options()
    var application = OPTIONS_APPLICATION_DEFAULT()
    private var observers: [(Set<OptionsDomain>) -> Void] = []

    func observe(_ domains: Set<OptionsDomain>, _ handler: @escaping (Set<OptionsDomain>) -> Void) {
        observers.append(handler)
    }

    func notifyApplicationChanged() {
        for observer in observers {
            observer([.application])
        }
    }
}

func assertMainThread() {}

extension CGEvent {
    var isKeyboardEvent: Bool {
        type == .keyDown || type == .keyUp
    }

    var keyCode: UInt16 {
        UInt16(getIntegerValueField(.keyboardEventKeycode))
    }

    var mouseCode: UInt16 {
        UInt16(getIntegerValueField(.mouseEventButtonNumber))
    }

    var isKeyDown: Bool {
        type == .keyDown || type == .otherMouseDown || type == .leftMouseDown || type == .rightMouseDown
    }
}

final class LogiCenter {
    static let shared = LogiCenter()
    func isLogiCode(_ code: UInt16) -> Bool { code >= 1000 }
    func name(forMosCode code: UInt16) -> String? { "Logi(\(code))" }
    static func isPrimaryMouseButton(_ code: UInt16) -> Bool { code == 1001 || code == 1002 }
}

struct LogiButtonCaptureDiagnosis {
    let usesNativeEvents: Bool
}

enum LogiStandardMouseButtonAlias {
    static func convertedRecordedEvent(from event: RecordedEvent) -> RecordedEvent? { nil }
    static func convertedBinding(from binding: ButtonBinding) -> ButtonBinding? { nil }
}

enum SystemShortcut {
    struct Shortcut {}
    static func getShortcut(named name: String) -> Shortcut? { nil }
}
