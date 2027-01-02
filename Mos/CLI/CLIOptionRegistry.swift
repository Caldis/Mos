//
//  CLIOptionRegistry.swift
//  Mos
//  CLI 可寻址设置项注册表: 由 OptionsSchema 派生存储绑定, 追加 CLI 元数据 (help/范围/作用域).
//  help 与 schema 输出均由本表生成; CLIRegistryCoverageTests 强制其与容器属性一一对应.
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

/// 单个 CLI 可寻址设置
struct CLISetting {
    enum Kind: String {
        case bool
        case double
        case string
        /// JSON: {"type":"keyboard"|"mouse","code":<uint16>} 或 null
        case hotkey
        /// JSON: ButtonBinding 数组 (复用 app 自身 Codable 校验)
        case bindings
    }
    enum Scope {
        /// 仅全局 (mos get/set)
        case global
        /// 全局与 per-app 均可 (mos set 与 mos app set)
        case both
        /// 仅 per-app (mos app set; 相对 key-path 寻址)
        case perApp
    }
    let keyPath: String
    let kind: Kind
    let scope: Scope
    /// null 是否为合法值 (对应属性为 Optional)
    let nullable: Bool
    /// double 的取值范围 (与 GUI 控件一致; 无 GUI 控件的为建议范围)
    let range: ClosedRange<Double>?
    /// string 枚举型条目的允许取值列表 (nil 表示任意字符串)
    let allowedValues: [String]?
    let help: String
    /// 全局条目的存储绑定; per-app-only 条目为 nil (经 Application JSON 寻址)
    let storage: OptionsSchema.Storage?

    init(
        keyPath: String,
        kind: Kind,
        scope: Scope,
        nullable: Bool,
        range: ClosedRange<Double>?,
        allowedValues: [String]? = nil,
        help: String,
        storage: OptionsSchema.Storage?
    ) {
        self.keyPath = keyPath
        self.kind = kind
        self.scope = scope
        self.nullable = nullable
        self.range = range
        self.allowedValues = allowedValues
        self.help = help
        self.storage = storage
    }
}

enum CLIOptionRegistry {

    // MARK: - CLI 元数据 (与 OptionsSchema 以 "group.name" 连接, 覆盖测试保证 1:1)

    private struct Meta {
        let scope: CLISetting.Scope
        let nullable: Bool
        let range: ClosedRange<Double>?
        let help: String
        init(scope: CLISetting.Scope = .global, nullable: Bool = false, range: ClosedRange<Double>? = nil, help: String) {
            self.scope = scope
            self.nullable = nullable
            self.range = range
            self.help = help
        }
    }

    private static let metadata: [String: Meta] = [
        "general.autoLaunch": Meta(help: "Launch Mos at login (state lives in macOS login items)"),
        "general.hideStatusItem": Meta(help: "Hide the menu bar icon"),
        "update.checkOnAppStart": Meta(help: "Check for updates when the app starts"),
        "update.includingBetaVersion": Meta(help: "Include beta versions when checking for updates"),
        "scroll.smooth": Meta(scope: .both, help: "Enable smooth scrolling"),
        "scroll.reverse": Meta(scope: .both, help: "Enable scroll direction reversal"),
        "scroll.reverseVertical": Meta(scope: .both, help: "Reverse the vertical axis (effective while reverse is on)"),
        "scroll.reverseHorizontal": Meta(scope: .both, help: "Reverse the horizontal axis (effective while reverse is on)"),
        "scroll.dash": Meta(scope: .both, nullable: true, help: "Hold-to-accelerate hotkey; null clears it"),
        "scroll.toggle": Meta(scope: .both, nullable: true, help: "Hold-to-toggle-smoothing hotkey; null clears it"),
        "scroll.block": Meta(scope: .both, nullable: true, help: "Hold-to-bypass-Mos hotkey; null clears it"),
        "scroll.step": Meta(scope: .both, range: 0.01...100, help: "Scroll distance per wheel tick (larger = scrolls farther per tick)"),
        "scroll.speed": Meta(scope: .both, range: 1...10, help: "Scroll speed multiplier (larger = faster acceleration)"),
        "scroll.duration": Meta(scope: .both, range: 1...5, help: "Scroll animation duration factor (smaller = snappier stop, larger = longer glide)"),
        "scroll.deadZone": Meta(scope: .both, range: 0...100, help: "Residual momentum dead zone (expert; no GUI control, advisory range)"),
        "scroll.smoothSimTrackpad": Meta(scope: .both, help: "Emit trackpad-like phase events while smooth scrolling"),
        "scroll.smoothVertical": Meta(scope: .both, help: "Apply smooth scrolling to the vertical axis"),
        "scroll.smoothHorizontal": Meta(scope: .both, help: "Apply smooth scrolling to the horizontal axis"),
        "scenes.cmdTab": Meta(help: "Use step-by-step wheel selection in the Command-Tab app switcher"),
        "scenes.iShotManual": Meta(help: "Use native wheel events inside the manual scrolling capture area in iShot"),
        "scenes.dockGrid": Meta(help: "Apply smoothing and direction settings to Dock folders in Grid view"),
        "scenes.iPhoneMirroring": Meta(help: "Use virtual trackpad gestures in iPhone Mirroring on macOS 15 and later"),
        "buttons.binding": Meta(scope: .both, help: "Mouse button bindings array (per-app: stored draft used when buttonMode=custom)"),
        "application.allowlist": Meta(help: "Allowlist mode: only listed applications get processed"),
    ]

    /// 集合型条目 (经 `mos app` 命令族操作, 不作为可 set 键)
    static let collectionKeyPaths: Set<String> = ["application.applications"]

    /// 覆盖豁免表: 确因特殊原因不暴露给 CLI 的容器属性 (必须写明理由).
    /// 空表是常态 —— 新设置的正确做法是加 OptionsSchema/registry 条目, 不是加豁免.
    static let coverageExemptions: [(keyPath: String, reason: String)] = []

    /// per-app-only 条目 (无全局存储, 经 Application JSON 寻址)
    static let perAppOnlySettings: [CLISetting] = [
        CLISetting(keyPath: "displayName", kind: .string, scope: .perApp, nullable: true, range: nil,
                   help: "Display name shown in the applications list; null resets it", storage: nil),
        CLISetting(keyPath: "bundleIdentifier", kind: .string, scope: .perApp, nullable: true, range: nil,
                   help: "Optional bundle identifier used as a secondary matching fallback; null clears it", storage: nil),
        CLISetting(keyPath: "scrollMode", kind: .string, scope: .perApp, nullable: false, range: nil,
                   allowedValues: ScrollAppPolicyMode.allCases.map(\.rawValue),
                   help: "Per-app scrolling policy: inherit, custom, or disabled (independent of buttonMode)", storage: nil),
        CLISetting(keyPath: "includedInScrollAllowlist", kind: .bool, scope: .perApp, nullable: false, range: nil,
                   help: "Include this application in scroll allowlist matching when application.allowlist is true", storage: nil),
        CLISetting(keyPath: "buttonMode", kind: .string, scope: .perApp, nullable: false, range: nil,
                   allowedValues: ButtonAppPolicyMode.allCases.map(\.rawValue),
                   help: "Per-app button policy: inherit, custom, or disabled (preserves buttons.binding draft)", storage: nil),
        CLISetting(keyPath: "scroll.durationBeforeSimTrackpadLock", kind: .double, scope: .perApp, nullable: true, range: 0...10,
                   help: "Expert: per-app duration used before the simulated-trackpad lock engages; null unsets it", storage: nil),
    ]

    // MARK: - 派生表

    /// 全局可寻址条目 (由 OptionsSchema 派生; 顺序与 schema 一致)
    static let globalSettings: [CLISetting] = OptionsSchema.all.compactMap { entry in
        let keyPath = "\(groupName(entry.group)).\(entry.name)"
        guard !collectionKeyPaths.contains(keyPath) else { return nil }
        guard let meta = metadata[keyPath] else {
            // 覆盖测试会以处方式信息报告缺失; 这里保底不崩溃
            NSLog("CLIOptionRegistry: missing metadata for \(keyPath)")
            return nil
        }
        return CLISetting(
            keyPath: keyPath,
            kind: kind(of: entry.storage),
            scope: meta.scope,
            nullable: meta.nullable,
            range: meta.range,
            help: meta.help,
            storage: entry.storage
        )
    }

    /// app 作用域可寻址条目 (相对 key-path: scroll.* 与全局同名, 另加 per-app-only)
    static let appSettings: [CLISetting] = globalSettings.filter { $0.scope == .both } + perAppOnlySettings

    static func globalSetting(named keyPath: String) -> CLISetting? {
        return globalSettings.first { $0.keyPath == keyPath }
    }

    static func appSetting(named keyPath: String) -> CLISetting? {
        return appSettings.first { $0.keyPath == keyPath }
    }

    /// schema 元数据完整性 (供覆盖测试反向校验: metadata 不得含幽灵键)
    static let metadataKeyPaths: Set<String> = Set(metadata.keys)

    static func groupName(_ group: OptionsGroup) -> String {
        return String(describing: group)
    }

    private static func kind(of storage: OptionsSchema.Storage) -> CLISetting.Kind {
        switch storage {
        case .bool, .loginItem: return .bool
        case .double: return .double
        case .hotkey: return .hotkey
        case .buttonBindings: return .bindings
        case .applications: return .bindings // collection 已被排除, 不可达
        }
    }
}

// MARK: - 值解析与校验

/// 面向用户的校验错误 (字符串字面量/插值可直接构造)
struct CLIError: Error, ExpressibleByStringInterpolation {
    let message: String
    init(stringLiteral value: String) { self.message = value }
}

/// CLI 输入值 (字符串 argv → 类型化)
enum CLIValue {
    case bool(Bool)
    case number(Double)
    case string(String)
    case null
    case json(Any)
    case invalidJSON(String)

    static func parse(_ raw: String) -> CLIValue {
        switch raw {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null": return .null
        default: break
        }
        if let number = Double(raw) { return .number(number) }
        if raw.hasPrefix("{") || raw.hasPrefix("[") {
            if let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) {
                return .json(object)
            }
            return .invalidJSON(raw)
        }
        return .string(raw)
    }
}

extension CLIOptionRegistry {

    /// 校验 wire/JSON 值 (IPC 服务端防御性复验; NSNumber 需区分 CFBoolean 与数值)
    static func validate(jsonValue: Any, for setting: CLISetting) -> Result<Any, CLIError> {
        let value: CLIValue
        switch jsonValue {
        case is NSNull:
            value = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                value = .bool(number.boolValue)
            } else {
                value = .number(number.doubleValue)
            }
        case let text as String:
            value = .string(text)
        default:
            value = .json(jsonValue)
        }
        return validate(value, for: setting)
    }

    /// 校验并规范化输入值.
    /// 成功返回 JSON 兼容的规范值 (null → NSNull); 失败返回面向用户的错误描述.
    static func validate(_ value: CLIValue, for setting: CLISetting) -> Result<Any, CLIError> {
        if case .invalidJSON = value {
            return .failure("\(setting.keyPath): value is not valid JSON")
        }
        if case .null = value {
            guard setting.nullable else { return .failure("\(setting.keyPath): null is not allowed") }
            return .success(NSNull())
        }
        switch setting.kind {
        case .bool:
            guard case let .bool(flag) = value else { return .failure("\(setting.keyPath): expects true or false") }
            return .success(flag)
        case .double:
            guard case let .number(number) = value else { return .failure("\(setting.keyPath): expects a number") }
            if let range = setting.range, !range.contains(number) {
                return .failure("\(setting.keyPath): \(cleanNumber(number)) is out of range \(rangeDescription(range))")
            }
            return .success(number)
        case .string:
            guard case let .string(text) = value else { return .failure("\(setting.keyPath): expects a string") }
            if let allowed = setting.allowedValues, !allowed.contains(text) {
                return .failure("\(setting.keyPath): '\(text)' is not allowed (expected one of: \(allowed.joined(separator: ", ")))")
            }
            return .success(text)
        case .hotkey:
            guard case let .json(object) = value, object is [String: Any] else {
                return .failure("\(setting.keyPath): expects JSON like {\"type\":\"keyboard\",\"code\":58} or null")
            }
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let hotkey = try? JSONDecoder().decode(ScrollHotkey.self, from: data),
                  let canonical = canonicalJSON(of: hotkey) else {
                return .failure("\(setting.keyPath): invalid hotkey (type must be \"keyboard\" or \"mouse\", code a UInt16)")
            }
            return .success(canonical)
        case .bindings:
            guard case let .json(object) = value, object is [Any] else {
                return .failure("\(setting.keyPath): expects a JSON array of button bindings or null")
            }
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let bindings = try? JSONDecoder().decode([ButtonBinding].self, from: data),
                  let encoded = try? OptionsCodec.encodeButtonBindings(bindings, mergingUnknowns: []),
                  let canonical = try? JSONSerialization.jsonObject(with: encoded) else {
                return .failure("\(setting.keyPath): invalid button bindings (each element must decode as a ButtonBinding; run 'mos get buttons.binding' for a template)")
            }
            return .success(canonical)
        }
    }

    static func rangeDescription(_ range: ClosedRange<Double>) -> String {
        return "\(cleanNumber(range.lowerBound))..\(cleanNumber(range.upperBound))"
    }

    /// 数值展示: 整数不带小数点
    static func cleanNumber(_ value: Double) -> String {
        if value == value.rounded() && abs(value) < 1_000_000 {
            return String(Int(value))
        }
        return String(value)
    }

    /// Encodable → JSON 对象 (hotkey 等小对象的规范形)
    static func canonicalJSON<T: Encodable>(of value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}
