//
//  CLIAppCommands.swift
//  Mos
//  per-app 例外配置命令族: entry 以 JSON 形态编辑, 复用 Application 自身 Codable 校验
//  (校验准则 = "app 的 loadApplicationsData 是否会接受该 blob", 与运行时行为一致)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

// MARK: - Entry JSON 编辑器 (CLI 客户端与 IPC 服务端共用)

enum CLIAppEntryEditor {

    /// 校验 app 作用域赋值.
    static func validate(jsonValue: Any, keyPath: String) -> Result<Any, CLIError> {
        guard let setting = CLIOptionRegistry.appSetting(named: keyPath) else {
            let suggestion = CLIHelp.didYouMean(keyPath, in: CLIOptionRegistry.appSettings.map { $0.keyPath })
            return .failure("unknown per-app setting '\(keyPath)'\(suggestion); run 'mos help app'")
        }
        return CLIOptionRegistry.validate(jsonValue: jsonValue, for: setting)
    }

    static func validate(_ value: CLIValue, keyPath: String) -> Result<Any, CLIError> {
        guard let setting = CLIOptionRegistry.appSetting(named: keyPath) else {
            let suggestion = CLIHelp.didYouMean(keyPath, in: CLIOptionRegistry.appSettings.map { $0.keyPath })
            return .failure("unknown per-app setting '\(keyPath)'\(suggestion); run 'mos help app'")
        }
        return CLIOptionRegistry.validate(value, for: setting)
    }

    /// 把已校验赋值合入 entry JSON dict
    static func apply(_ canonical: Any, keyPath: String, to dict: inout [String: Any]) {
        if keyPath == "buttons.binding" {
            dict["buttons"] = ["binding": canonical]
            return
        }
        if keyPath == "scrollMode", let mode = canonical as? String {
            dict["scrollMode"] = mode
            dict["inherit"] = (mode == ScrollAppPolicyMode.inherit.rawValue)
            return
        }
        if keyPath.hasPrefix("scroll.") {
            let field = String(keyPath.dropFirst("scroll.".count))
            var scroll = dict["scroll"] as? [String: Any] ?? [:]
            scroll[field] = canonical
            dict["scroll"] = scroll
            return
        }
        dict[keyPath] = canonical
    }

    /// 从 entry dict 提取相对 key-path 的值 (app get <path> <key>)
    static func extract(_ keyPath: String, from dict: [String: Any]) -> Any {
        if keyPath == "buttons.binding" {
            guard let buttons = dict["buttons"] as? [String: Any], let binding = buttons["binding"] else { return [Any]() }
            return binding
        }
        if keyPath == "scrollMode" {
            if let mode = dict["scrollMode"] as? String { return mode }
            let legacyInherit = (dict["inherit"] as? Bool) ?? true
            return legacyInherit ? ScrollAppPolicyMode.inherit.rawValue : ScrollAppPolicyMode.custom.rawValue
        }
        if keyPath == "includedInScrollAllowlist" {
            return (dict["includedInScrollAllowlist"] as? Bool) ?? true
        }
        if keyPath == "buttonMode" {
            if let mode = dict["buttonMode"] as? String { return mode }
            if let buttons = dict["buttons"] as? [String: Any] {
                let bindings = buttons["binding"] as? [Any] ?? []
                return bindings.isEmpty ? ButtonAppPolicyMode.disabled.rawValue : ButtonAppPolicyMode.custom.rawValue
            }
            return ButtonAppPolicyMode.inherit.rawValue
        }
        if keyPath.hasPrefix("scroll.") {
            let field = String(keyPath.dropFirst("scroll.".count))
            guard let scroll = dict["scroll"] as? [String: Any], let value = scroll[field] else { return NSNull() }
            return value
        }
        return dict[keyPath] ?? NSNull()
    }

    /// entry dict → Application (结构校验: app 侧 loadApplicationsData 同款解码)
    static func decodeEntry(_ dict: [String: Any]) -> Result<Application, CLIError> {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let application = try? JSONDecoder().decode(Application.self, from: data) else {
            return .failure("entry would be rejected by Mos (invalid structure)")
        }
        guard !application.path.isEmpty else {
            return .failure("entry path must not be empty")
        }
        return .success(application)
    }

    static func encodeEntry(_ application: Application) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(application) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

// MARK: - 命令实现

enum CLIAppCommands {

    static func run(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let subcommand = arguments.first else {
            return env.output.fail(.argumentError, error: "app: expects a subcommand (list|add|get|set|remove); run 'mos help app'")
        }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "list": return list(env: env)
        case "add": return upsert(arguments: rest, env: env, requireExisting: false)
        case "set": return upsert(arguments: rest, env: env, requireExisting: true)
        case "get": return getEntry(arguments: rest, env: env)
        case "remove": return remove(arguments: rest, env: env)
        default:
            let suggestion = CLIHelp.didYouMean(subcommand, in: ["list", "add", "get", "set", "remove"])
            return env.output.fail(.argumentError, error: "app: unknown subcommand '\(subcommand)'\(suggestion); run 'mos help app'")
        }
    }

    // MARK: list / get

    private static func list(env: CLIEnvironment) -> Int32 {
        switch fetchEntries(intent: .read, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success((mode, entries, warning)):
            if let warning = warning { env.output.note("warning: \(warning)") }
            let human = entries.isEmpty
                ? "(no per-app entries)"
                : entries.map { renderEntrySummary($0) }.joined(separator: "\n")
            return env.output.succeed(data: ["mode": mode, "applications": entries], human: human)
        }
    }

    private static func getEntry(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let path = arguments.first else {
            return env.output.fail(.argumentError, error: "app get: expects <path>; run 'mos help app'")
        }
        let keys = Array(arguments.dropFirst())
        for key in keys where CLIOptionRegistry.appSetting(named: key) == nil {
            let suggestion = CLIHelp.didYouMean(key, in: CLIOptionRegistry.appSettings.map { $0.keyPath })
            return env.output.fail(.argumentError, error: "unknown per-app setting '\(key)'\(suggestion); run 'mos help app'")
        }
        switch fetchEntries(intent: .read, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success((mode, entries, warning)):
            if let warning = warning { env.output.note("warning: \(warning)") }
            guard let entry = entries.first(where: { $0["path"] as? String == path }) else {
                return env.output.fail(.operationFailed, error: "no per-app entry for '\(path)'; run 'mos app list' to see configured paths")
            }
            if keys.isEmpty {
                return env.output.succeed(data: ["mode": mode, "application": entry], human: CLIHelp.renderValue(entry))
            }
            var values: [String: Any] = [:]
            for key in keys { values[key] = CLIAppEntryEditor.extract(key, from: entry) }
            let human = keys.map { "\($0) = \(CLIHelp.renderValue(values[$0] ?? NSNull()))" }.joined(separator: "\n")
            return env.output.succeed(data: ["mode": mode, "path": path, "values": values], human: human)
        }
    }

    // MARK: add / set

    private static func upsert(arguments: [String], env: CLIEnvironment, requireExisting: Bool) -> Int32 {
        let verb = requireExisting ? "app set" : "app add"
        guard let path = arguments.first, !path.isEmpty, !path.contains("=") else {
            return env.output.fail(.argumentError, error: "\(verb): expects <path> [<key>=<value> ...]; run 'mos help app'")
        }
        if requireExisting && arguments.count < 2 {
            return env.output.fail(.argumentError, error: "app set: expects at least one <key>=<value> assignment; run 'mos help app'")
        }
        // 解析并全量校验
        var validated: [(keyPath: String, canonical: Any)] = []
        for argument in arguments.dropFirst() {
            guard let separator = argument.firstIndex(of: "="), separator != argument.startIndex else {
                return env.output.fail(.argumentError, error: "\(verb): '\(argument)' is not a <key>=<value> assignment; run 'mos help app'")
            }
            let keyPath = String(argument[..<separator])
            let rawValue = String(argument[argument.index(after: separator)...])
            switch CLIAppEntryEditor.validate(CLIValue.parse(rawValue), keyPath: keyPath) {
            case let .failure(error):
                return env.output.fail(.argumentError, error: error.message)
            case let .success(canonical):
                validated.append((keyPath, canonical))
            }
        }
        if !FileManager.default.fileExists(atPath: path) {
            env.output.note("note: '\(path)' does not exist on this machine (entry stored anyway; useful for provisioning)")
        }
        switch CLICommands.resolveMode(intent: .write, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            switch resolved.mode {
            case let .ipc(client):
                let assignments = validated.map { ["keyPath": $0.keyPath, "value": $0.canonical] }
                let payload: [String: Any] = ["path": path, "assignments": assignments, "requireExisting": requireExisting]
                switch client.request(op: "appUpsert", payload: payload) {
                case let .success(data):
                    let entry = data["application"] as? [String: Any] ?? [:]
                    warnIfScrollOverridesInherited(entry: entry, validated: validated, path: path, env: env)
                    return env.output.succeed(data: ["mode": "ipc", "application": entry], human: renderEntrySummary(entry))
                case let .failure(error):
                    return CLICommands.fail(env: env, requestError: error)
                }
            case let .offline(store):
                store.seedIfNeeded()
                var entries: [[String: Any]]
                switch store.readApplicationsForMutation() {
                case let .success(loaded):
                    entries = loaded
                case let .failure(error):
                    return env.output.fail(.writeFailed, error: error)
                }
                let index = entries.firstIndex { $0["path"] as? String == path }
                if requireExisting && index == nil {
                    return env.output.fail(.operationFailed, error: "no per-app entry for '\(path)' (use 'mos app add')")
                }
                var dict: [String: Any]
                if let index = index {
                    dict = entries[index]
                } else {
                    guard var fresh = CLIAppEntryEditor.encodeEntry(Application(path: path)) else {
                        return env.output.fail(.writeFailed, error: "failed to build a fresh entry")
                    }
                    // Copy-on-Fork: 新建条目先从当前全局 scroll.* 初始化, 再覆写传入的增量
                    for setting in CLIOptionRegistry.globalSettings where setting.keyPath.hasPrefix("scroll.") {
                        CLIAppEntryEditor.apply(store.readValue(for: setting), keyPath: setting.keyPath, to: &fresh)
                    }
                    dict = fresh
                }
                for (keyPath, canonical) in validated {
                    CLIAppEntryEditor.apply(canonical, keyPath: keyPath, to: &dict)
                }
                if case let .failure(error) = CLIAppEntryEditor.decodeEntry(dict) {
                    return env.output.fail(.argumentError, error: error.message)
                }
                if let index = index { entries[index] = dict } else { entries.append(dict) }
                if let error = store.writeApplicationsArray(entries) {
                    return env.output.fail(.writeFailed, error: error)
                }
                env.output.note("Mos is not running; changes apply on next launch.")
                warnIfScrollOverridesInherited(entry: dict, validated: validated, path: path, env: env)
                return env.output.succeed(
                    data: ["mode": "offline", "application": dict, "note": "applied on next launch"],
                    human: renderEntrySummary(dict)
                )
            }
        }
    }

    // MARK: remove

    private static func remove(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let path = arguments.first else {
            return env.output.fail(.argumentError, error: "app remove: expects <path>; run 'mos help app'")
        }
        switch CLICommands.resolveMode(intent: .write, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            switch resolved.mode {
            case let .ipc(client):
                switch client.request(op: "appRemove", payload: ["path": path]) {
                case .success:
                    return env.output.succeed(data: ["mode": "ipc", "removed": path], human: "removed \(path)")
                case let .failure(error):
                    return CLICommands.fail(env: env, requestError: error)
                }
            case let .offline(store):
                var entries: [[String: Any]]
                switch store.readApplicationsForMutation() {
                case let .success(loaded):
                    entries = loaded
                case let .failure(error):
                    return env.output.fail(.writeFailed, error: error)
                }
                let countBefore = entries.count
                entries.removeAll { $0["path"] as? String == path }
                guard entries.count < countBefore else {
                    return env.output.fail(.operationFailed, error: "no per-app entry for '\(path)'; run 'mos app list' to see configured paths")
                }
                if let error = store.writeApplicationsArray(entries) {
                    return env.output.fail(.writeFailed, error: error)
                }
                env.output.note("Mos is not running; changes apply on next launch.")
                return env.output.succeed(
                    data: ["mode": "offline", "removed": path, "note": "applied on next launch"],
                    human: "removed \(path)"
                )
            }
        }
    }

    // MARK: - 共用

    private static func fetchEntries(
        intent: CLICommands.Intent, env: CLIEnvironment
    ) -> Result<(mode: String, entries: [[String: Any]], warning: String?), CLIFailure> {
        switch CLICommands.resolveMode(intent: intent, env: env) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(resolved):
            switch resolved.mode {
            case let .ipc(client):
                switch client.request(op: "appList") {
                case let .success(data):
                    let entries = data["applications"] as? [[String: Any]] ?? []
                    return .success(("ipc", entries, resolved.warning))
                case let .failure(.transport(message)):
                    return .failure(CLIFailure(code: .ipcFailed, message: message))
                case let .failure(.server(message)):
                    return .failure(CLIFailure(code: .operationFailed, message: message))
                }
            case let .offline(store):
                return .success(("offline", store.readApplicationsArray(), resolved.warning))
            }
        }
    }

    private static func warnIfScrollOverridesInherited(
        entry: [String: Any],
        validated: [(keyPath: String, canonical: Any)],
        path: String,
        env: CLIEnvironment
    ) {
        let touchedScroll = validated.contains { $0.keyPath.hasPrefix("scroll.") }
        let scrollMode = CLIAppEntryEditor.extract("scrollMode", from: entry) as? String ?? ScrollAppPolicyMode.inherit.rawValue
        if touchedScroll && scrollMode != ScrollAppPolicyMode.custom.rawValue {
            env.output.note("note: scrollMode is '\(scrollMode)' for '\(path)'; per-app scroll.* settings only take effect when scrollMode=custom (run: mos app set '\(path)' scrollMode=custom)")
        }
        let touchedButtons = validated.contains { $0.keyPath == "buttons.binding" }
        let buttonMode = CLIAppEntryEditor.extract("buttonMode", from: entry) as? String ?? ButtonAppPolicyMode.inherit.rawValue
        if touchedButtons && buttonMode != ButtonAppPolicyMode.custom.rawValue {
            env.output.note("note: buttonMode is '\(buttonMode)' for '\(path)'; per-app buttons.binding only takes effect when buttonMode=custom (run: mos app set '\(path)' buttonMode=custom)")
        }
    }

    private static func renderEntrySummary(_ entry: [String: Any]) -> String {
        let path = entry["path"] as? String ?? "?"
        let scrollMode = CLIAppEntryEditor.extract("scrollMode", from: entry) as? String ?? ScrollAppPolicyMode.inherit.rawValue
        let buttonMode = CLIAppEntryEditor.extract("buttonMode", from: entry) as? String ?? ButtonAppPolicyMode.inherit.rawValue
        var summary = "\(path)  scroll=\(scrollMode)  buttons=\(buttonMode)"
        if let displayName = entry["displayName"] as? String, !displayName.isEmpty {
            summary += "  (\(displayName))"
        }
        return summary
    }
}
