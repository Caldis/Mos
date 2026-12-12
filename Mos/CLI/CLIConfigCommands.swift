//
//  CLIConfigCommands.swift
//  Mos
//  批量配置: 版本化 JSON 文档的导出/导入 (构建与校验器供 CLI 与 IPC 服务端共用)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

// MARK: - 配置文档 (构建/校验, 双端共用)

enum CLIConfigDocument {

    static let version = OptionsSchemaVersion.current
    static let supportedImportVersions: Set<Int> = [OptionsSchemaVersion.legacyV1, OptionsSchemaVersion.current]

    /// 从存储构建导出文档 (服务端先 flush 再调用, 盘上即权威;
    /// buttons.binding 逐字导出, 含未来版本的未知元素)
    static func build(from store: CLIOfflineStore) -> [String: Any] {
        var settings: [String: Any] = [:]
        for setting in CLIOptionRegistry.globalSettings {
            if setting.keyPath == "buttons.binding" {
                if let data = store.defaults.object(forKey: OptionItem.Button.Bindings) as? Data,
                   let array = try? JSONSerialization.jsonObject(with: data) {
                    settings[setting.keyPath] = array
                } else {
                    settings[setting.keyPath] = [Any]()
                }
            } else {
                settings[setting.keyPath] = store.readValue(for: setting)
            }
        }
        return [
            "version": version,
            "domain": store.domain,
            "appVersion": CLIOfflineStore.resolvedAppBundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "settings": settings,
            "applications": store.readApplicationsArray(),
        ]
    }

    struct Validated {
        /// 标量/热键赋值 (不含 buttons.binding)
        var assignments: [(setting: CLISetting, canonical: Any)] = []
        /// bindings 数组逐字 (含未知元素; nil = 文档未携带)
        var bindingsArray: [Any]?
        /// 例外应用数组 (nil = 文档未携带)
        var applications: [[String: Any]]?
        var warnings: [String] = []
    }

    /// 严格校验文档; 失败零应用. lenient 时未知键降级为警告
    static func validate(_ document: [String: Any], lenient: Bool) -> Result<Validated, CLIError> {
        guard let docVersion = document["version"] as? Int, supportedImportVersions.contains(docVersion) else {
            return .failure("config: unsupported or missing version (expected \(version))")
        }
        var result = Validated()
        if let settings = document["settings"] {
            guard let settings = settings as? [String: Any] else {
                return .failure("config: 'settings' must be an object")
            }
            for (keyPath, value) in settings {
                guard let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
                    if lenient {
                        result.warnings.append("skipped unknown setting '\(keyPath)'")
                        continue
                    }
                    return .failure("config: unknown setting '\(keyPath)' (use --lenient to skip)")
                }
                if keyPath == "buttons.binding" {
                    guard let array = value as? [Any], array.allSatisfy({ $0 is [String: Any] }) else {
                        return .failure("config: buttons.binding must be an array of objects")
                    }
                    result.bindingsArray = array
                    continue
                }
                switch CLIOptionRegistry.validate(jsonValue: value, for: setting) {
                case let .failure(error):
                    if lenient {
                        result.warnings.append("skipped \(error.message)")
                        continue
                    }
                    return .failure(CLIError(stringLiteral: "config: \(error.message)"))
                case let .success(canonical):
                    result.assignments.append((setting, canonical))
                }
            }
        }
        if let applications = document["applications"] {
            guard let array = applications as? [[String: Any]] else {
                return .failure("config: 'applications' must be an array of objects")
            }
            guard JSONSerialization.isValidJSONObject(array),
                  let data = try? JSONSerialization.data(withJSONObject: array),
                  let decoded = try? JSONDecoder().decode([Application].self, from: data) else {
                return .failure("config: applications list would be rejected by Mos")
            }
            if decoded.contains(where: { $0.path.isEmpty }) {
                return .failure("config: every application entry needs a non-empty path")
            }
            result.applications = array
        }
        return .success(result)
    }

    /// replace 语义: 文档未携带的全局设置回落默认值 (bindings 单独处理)
    static func fillingDefaults(_ assignments: [(setting: CLISetting, canonical: Any)]) -> [(setting: CLISetting, canonical: Any)] {
        let present = Set(assignments.map { $0.setting.keyPath })
        let fresh = Options()
        var filled = assignments
        for setting in CLIOptionRegistry.globalSettings
        where !present.contains(setting.keyPath) && setting.keyPath != "buttons.binding" {
            filled.append((setting, CLIOptionRegistry.defaultValue(for: setting, fresh: fresh)))
        }
        return filled
    }
}

// MARK: - 命令实现

enum CLIConfigCommands {

    static func run(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let subcommand = arguments.first else {
            return env.output.fail(.argumentError, error: "config: expects a subcommand (export|import); run 'mos help config'")
        }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "export": return exportConfig(arguments: rest, env: env)
        case "import": return importConfig(arguments: rest, env: env)
        default:
            let suggestion = CLIHelp.didYouMean(subcommand, in: ["export", "import"])
            return env.output.fail(.argumentError, error: "config: unknown subcommand '\(subcommand)'\(suggestion); run 'mos help config'")
        }
    }

    // MARK: export

    private static func exportConfig(arguments: [String], env: CLIEnvironment) -> Int32 {
        var filePath: String?
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--file":
                guard let path = iterator.next() else {
                    return env.output.fail(.argumentError, error: "config export: --file expects a path; run 'mos help config'")
                }
                filePath = path
            default:
                return env.output.fail(.argumentError, error: "config export: unknown argument '\(argument)'; run 'mos help config'")
            }
        }
        let document: [String: Any]
        switch CLICommands.resolveMode(intent: .read, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            if let warning = resolved.warning { env.output.note("warning: \(warning)") }
            switch resolved.mode {
            case let .ipc(client):
                switch client.request(op: "exportConfig") {
                case let .success(data):
                    guard let remoteDocument = data["document"] as? [String: Any] else {
                        return env.output.fail(.ipcFailed, error: "malformed export reply")
                    }
                    document = remoteDocument
                case let .failure(error):
                    return CLICommands.fail(env: env, requestError: error)
                }
            case let .offline(store):
                document = CLIConfigDocument.build(from: store)
            }
        }
        guard JSONSerialization.isValidJSONObject(document),
              let data = try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys]) else {
            return env.output.fail(.writeFailed, error: "failed to serialize the config document")
        }
        if let filePath = filePath {
            let expandedPath = (filePath as NSString).expandingTildeInPath
            do {
                try data.write(to: URL(fileURLWithPath: expandedPath))
            } catch {
                return env.output.fail(.writeFailed, error: "cannot write \(expandedPath): \(error.localizedDescription)")
            }
            return env.output.succeed(data: ["file": expandedPath], human: "exported to \(expandedPath)")
        }
        if env.json {
            return env.output.succeed(data: ["document": document])
        }
        print(String(data: data, encoding: .utf8) ?? "{}")
        return CLIExitCode.success.rawValue
    }

    // MARK: import

    private static func importConfig(arguments: [String], env: CLIEnvironment) -> Int32 {
        var filePath: String?
        var replace = false
        var lenient = false
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--file":
                guard let path = iterator.next() else {
                    return env.output.fail(.argumentError, error: "config import: --file expects a path; run 'mos help config'")
                }
                filePath = path
            case "--replace": replace = true
            case "--merge": replace = false
            case "--lenient": lenient = true
            default:
                return env.output.fail(.argumentError, error: "config import: unknown argument '\(argument)'; run 'mos help config'")
            }
        }
        // 读取文档 (--file 或 stdin)
        let documentData: Data
        if let filePath = filePath {
            let expandedPath = (filePath as NSString).expandingTildeInPath
            guard let data = FileManager.default.contents(atPath: expandedPath) else {
                return env.output.fail(.argumentError, error: "cannot read \(expandedPath); verify the file exists and is readable (or omit --file to read JSON from stdin)")
            }
            documentData = data
        } else {
            documentData = FileHandle.standardInput.readDataToEndOfFile()
        }
        guard let document = (try? JSONSerialization.jsonObject(with: documentData)) as? [String: Any] else {
            return env.output.fail(.argumentError, error: "config import: input is not a JSON object; export a template with 'mos config export' or run 'mos help config'")
        }
        // 严格校验 (失败零应用)
        let validated: CLIConfigDocument.Validated
        switch CLIConfigDocument.validate(document, lenient: lenient) {
        case let .failure(error):
            return env.output.fail(.operationFailed, error: error.message)
        case let .success(result):
            validated = result
        }
        for warning in validated.warnings { env.output.note("warning: \(warning)") }

        switch CLICommands.resolveMode(intent: .write, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            switch resolved.mode {
            case let .ipc(client):
                let payload: [String: Any] = ["document": document, "replace": replace, "lenient": lenient]
                switch client.request(op: "importConfig", payload: payload, timeout: 10.0) {
                case let .success(data):
                    return env.output.succeed(data: mergedSummary(data, mode: "ipc"), human: renderSummary(data))
                case let .failure(error):
                    return CLICommands.fail(env: env, requestError: error)
                }
            case let .offline(store):
                store.seedIfNeeded()
                var assignments = validated.assignments
                if replace { assignments = CLIConfigDocument.fillingDefaults(assignments) }
                for (setting, canonical) in assignments {
                    if let error = store.writeValue(canonical, for: setting) {
                        return env.output.fail(.writeFailed, error: error)
                    }
                }
                var bindingsArray = validated.bindingsArray
                if replace && bindingsArray == nil { bindingsArray = [] }
                if let bindingsArray = bindingsArray,
                   let error = store.writeRawButtonBindings(bindingsArray) {
                    return env.output.fail(.writeFailed, error: error)
                }
                var applicationsCount = 0
                if let documentApplications = validated.applications {
                    let merged: [[String: Any]]
                    if replace {
                        merged = documentApplications
                    } else {
                        var existing: [[String: Any]]
                        switch store.readApplicationsForMutation() {
                        case let .success(loaded):
                            existing = loaded
                        case let .failure(error):
                            return env.output.fail(.writeFailed, error: error)
                        }
                        for entry in documentApplications {
                            guard let path = entry["path"] as? String else { continue }
                            if let index = existing.firstIndex(where: { $0["path"] as? String == path }) {
                                existing[index] = entry
                            } else {
                                existing.append(entry)
                            }
                        }
                        merged = existing
                    }
                    if let error = store.writeApplicationsArray(merged) {
                        return env.output.fail(.writeFailed, error: error)
                    }
                    applicationsCount = documentApplications.count
                }
                env.output.note("Mos is not running; changes apply on next launch.")
                let summary: [String: Any] = [
                    "mode": "offline",
                    "settingsApplied": assignments.count + (bindingsArray != nil ? 1 : 0),
                    "applicationsApplied": applicationsCount,
                    "note": "applied on next launch",
                ]
                return env.output.succeed(data: summary, human: renderSummary(summary))
            }
        }
    }

    private static func mergedSummary(_ data: [String: Any], mode: String) -> [String: Any] {
        var summary = data
        summary["mode"] = mode
        return summary
    }

    private static func renderSummary(_ data: [String: Any]) -> String {
        let settings = data["settingsApplied"] ?? 0
        let applications = data["applicationsApplied"] ?? 0
        return "applied \(settings) setting(s), \(applications) application entrie(s)"
    }
}
