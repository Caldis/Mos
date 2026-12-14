//
//  CLICommands.swift
//  Mos
//  CLI 命令实现: 模式解析 (ipc/offline 混合) 与各命令逻辑
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import AppKit

/// 模式解析失败: 语义退出码 + 用户可读信息
struct CLIFailure: Error {
    let code: CLIExitCode
    let message: String
}

enum CLICommands {

    // MARK: - 模式解析 (混合模式核心规则)

    enum Intent { case read, write }

    enum Mode {
        case ipc(CLIRemoteClient)
        case offline(CLIOfflineStore)
    }

    struct ResolvedMode {
        let mode: Mode
        /// 面向人类的告警 (e.g. app 在跑但读的是盘上旧值)
        let warning: String?
    }

    static func isAppRunning() -> Bool {
        return !NSRunningApplication.runningApplications(withBundleIdentifier: CLIOfflineStore.compiledDomain).isEmpty
    }

    /// 混合模式解析:
    /// - 端口可达 → ipc (立即生效)
    /// - --live 且不可达 → exit 3
    /// - app 在跑但端口不可达: 写 → exit 2 (运行实例的下次落盘会覆盖离线写); 读 → offline + 告警
    /// - app 未运行 → offline (下次启动生效)
    static func resolveMode(intent: Intent, env: CLIEnvironment) -> Result<ResolvedMode, CLIFailure> {
        if let client = CLIRemoteClient.connect() {
            return .success(ResolvedMode(mode: .ipc(client), warning: nil))
        }
        if env.live {
            return .failure(CLIFailure(code: .notRunning, message: "Mos is not running (--live requires the running app)"))
        }
        let running = isAppRunning()
        if running && intent == .write {
            return .failure(CLIFailure(code: .ipcFailed, message: "Mos is running but its CLI port is unreachable (older Mos version, or the app is busy). Update/restart Mos, or quit it to edit settings offline."))
        }
        guard let store = CLIOfflineStore.resolve() else {
            return .failure(CLIFailure(code: .writeFailed, message: "cannot access preferences domain \(CLIOfflineStore.compiledDomain)"))
        }
        let warning = running ? "Mos is running without a CLI port; values are read from disk and may be stale." : nil
        return .success(ResolvedMode(mode: .offline(store), warning: warning))
    }

    // MARK: - help / version / schema / status

    static func help(arguments: [String], output: CLIOutput) -> Int32 {
        let topic = arguments.first
        guard let text = CLIHelp.text(forTopic: topic) else {
            let candidates = CLIHelp.commandCatalog.map { $0.name } + ["settings", "exit-codes"]
            let suggestion = CLIHelp.didYouMean(topic ?? "", in: candidates)
            return output.fail(.argumentError, error: "unknown help topic '\(topic ?? "")'\(suggestion) (topics: \(candidates.joined(separator: ", ")))")
        }
        if output.json {
            return output.succeed(data: ["text": text])
        }
        print(text)
        return CLIExitCode.success.rawValue
    }

    static func version(env: CLIEnvironment) -> Int32 {
        let info = CLIOfflineStore.resolvedAppBundle.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return env.output.succeed(
            data: ["version": version, "build": build, "protocolVersion": CLIRemoteServer.protocolVersion],
            human: "Mos \(version) (\(build)) — CLI protocol \(CLIRemoteServer.protocolVersion)"
        )
    }

    static func schema(env: CLIEnvironment) -> Int32 {
        guard env.json else {
            // 人类模式下 schema 即 settings help
            print(CLIHelp.settingsText())
            return CLIExitCode.success.rawValue
        }
        return env.output.succeed(data: CLIOptionRegistry.schemaPayload())
    }

    static func status(env: CLIEnvironment) -> Int32 {
        var data: [String: Any] = [
            "domain": CLIOfflineStore.compiledDomain,
            "protocolVersion": CLIRemoteServer.protocolVersion,
        ]
        let info = CLIOfflineStore.resolvedAppBundle.infoDictionary
        data["cliVersion"] = info?["CFBundleShortVersionString"] as? String ?? "unknown"

        if let client = CLIRemoteClient.connect(), case let .success(hello) = client.request(op: "hello") {
            data["mode"] = "ipc"
            data["appRunning"] = true
            data["appVersion"] = hello["appVersion"] ?? "unknown"
            data["accessibility"] = hello["accessibility"] ?? NSNull()
            data["diagnosticCapture"] = hello["diagnosticCapture"] ?? false
            data["seeded"] = true
            if let remoteProtocol = hello["protocolVersion"] as? Int, remoteProtocol != CLIRemoteServer.protocolVersion {
                env.output.note("warning: CLI protocol \(CLIRemoteServer.protocolVersion) != app protocol \(remoteProtocol); update the mos symlink or Mos itself")
            }
        } else {
            let running = isAppRunning()
            data["mode"] = running ? "unreachable" : "offline"
            data["appRunning"] = running
            data["accessibility"] = NSNull()
            data["diagnosticCapture"] = false
            data["seeded"] = CLIOfflineStore.resolve()?.isSeeded ?? false
        }
        // skill 与二进制一对一 (随 app 资源分发): 检查全部受支持智能体目录的同步状态
        let skillOverview = CLISkillCommand.overallInstalledState()
        let skillState = skillOverview.summary
        data["installedSkill"] = skillState.rawValue
        data["installedSkills"] = skillOverview.byAgent
        if skillState == .outOfSync {
            env.output.note("note: an installed agent skill differs from this CLI (app updated?); refresh it in Preferences -> General -> Agent Integration or via 'mos skill install'")
        }
        let human = [
            "mode:          \(data["mode"] ?? "?")",
            "appRunning:    \(CLIHelp.renderValue(data["appRunning"] ?? NSNull()))",
            "accessibility: \(CLIHelp.renderValue(data["accessibility"] ?? NSNull()))",
            "domain:        \(data["domain"] ?? "?")",
            "seeded:        \(CLIHelp.renderValue(data["seeded"] ?? NSNull()))",
            "skill:         \(skillState.rawValue)",
            "version:       \(data["appVersion"] ?? data["cliVersion"] ?? "?")",
        ].joined(separator: "\n")
        return env.output.succeed(data: data, human: human)
    }

    // MARK: - get / set

    static func get(arguments: [String], env: CLIEnvironment) -> Int32 {
        var settings: [CLISetting] = []
        if arguments.isEmpty {
            settings = CLIOptionRegistry.globalSettings
        } else {
            for keyPath in arguments {
                guard let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
                    let suggestion = CLIHelp.didYouMean(keyPath, in: CLIOptionRegistry.globalSettings.map { $0.keyPath })
                    return env.output.fail(.argumentError, error: "unknown setting '\(keyPath)'\(suggestion); run 'mos help settings'")
                }
                settings.append(setting)
            }
        }
        switch resolveMode(intent: .read, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            if let warning = resolved.warning { env.output.note("warning: \(warning)") }
            var values: [String: Any] = [:]
            let modeName: String
            switch resolved.mode {
            case let .ipc(client):
                modeName = "ipc"
                switch client.request(op: "get", payload: ["keyPaths": arguments]) {
                case let .success(data):
                    values = data["values"] as? [String: Any] ?? [:]
                case let .failure(error):
                    return fail(env: env, requestError: error)
                }
            case let .offline(store):
                modeName = "offline"
                for setting in settings { values[setting.keyPath] = store.readValue(for: setting) }
            }
            let human = settings
                .compactMap { setting -> String? in
                    guard let value = values[setting.keyPath] else { return nil }
                    return "\(setting.keyPath) = \(CLIHelp.renderValue(value))"
                }
                .joined(separator: "\n")
            return env.output.succeed(data: ["mode": modeName, "values": values], human: human)
        }
    }

    static func set(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard !arguments.isEmpty else {
            return env.output.fail(.argumentError, error: "set: expects <key>=<value> assignments (run 'mos help set')")
        }
        // 解析并全量校验 (任一失败 → 零写入)
        var validated: [(setting: CLISetting, canonical: Any)] = []
        for argument in arguments {
            guard let separator = argument.firstIndex(of: "="), separator != argument.startIndex else {
                return env.output.fail(.argumentError, error: "set: '\(argument)' is not a <key>=<value> assignment; run 'mos help set'")
            }
            let keyPath = String(argument[..<separator])
            let rawValue = String(argument[argument.index(after: separator)...])
            guard let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
                let suggestion = CLIHelp.didYouMean(keyPath, in: CLIOptionRegistry.globalSettings.map { $0.keyPath })
                return env.output.fail(.argumentError, error: "unknown setting '\(keyPath)'\(suggestion); run 'mos help settings'")
            }
            switch CLIOptionRegistry.validate(CLIValue.parse(rawValue), for: setting) {
            case let .failure(error):
                return env.output.fail(.argumentError, error: error.message)
            case let .success(canonical):
                validated.append((setting, canonical))
            }
        }
        switch resolveMode(intent: .write, env: env) {
        case let .failure(failure):
            return env.output.fail(failure.code, error: failure.message)
        case let .success(resolved):
            switch resolved.mode {
            case let .ipc(client):
                let assignments = validated.map { ["keyPath": $0.setting.keyPath, "value": $0.canonical] }
                switch client.request(op: "set", payload: ["assignments": assignments]) {
                case let .success(data):
                    let applied = data["applied"] as? [String: Any] ?? [:]
                    return env.output.succeed(
                        data: ["mode": "ipc", "applied": applied],
                        human: renderApplied(applied, order: validated.map { $0.setting.keyPath })
                    )
                case let .failure(error):
                    return fail(env: env, requestError: error)
                }
            case let .offline(store):
                store.seedIfNeeded()
                for (setting, canonical) in validated {
                    if let error = store.writeValue(canonical, for: setting) {
                        return env.output.fail(.writeFailed, error: error)
                    }
                }
                var applied: [String: Any] = [:]
                for (setting, _) in validated { applied[setting.keyPath] = store.readValue(for: setting) }
                env.output.note("Mos is not running; changes apply on next launch.")
                return env.output.succeed(
                    data: ["mode": "offline", "applied": applied, "note": "applied on next launch"],
                    human: renderApplied(applied, order: validated.map { $0.setting.keyPath })
                )
            }
        }
    }

    private static func renderApplied(_ applied: [String: Any], order: [String]) -> String {
        return order
            .compactMap { keyPath -> String? in
                guard let value = applied[keyPath] else { return nil }
                return "\(keyPath) = \(CLIHelp.renderValue(value))"
            }
            .joined(separator: "\n")
    }

    static func fail(env: CLIEnvironment, requestError: CLIRemoteClient.RequestError) -> Int32 {
        switch requestError {
        case let .transport(message):
            return env.output.fail(.ipcFailed, error: message)
        case let .server(message):
            return env.output.fail(.operationFailed, error: message)
        }
    }

    // MARK: - app / config / skill (Phase 4-6 实现)

    static func app(arguments: [String], env: CLIEnvironment) -> Int32 {
        return CLIAppCommands.run(arguments: arguments, env: env)
    }

    static func config(arguments: [String], env: CLIEnvironment) -> Int32 {
        return CLIConfigCommands.run(arguments: arguments, env: env)
    }

    static func skill(arguments: [String], env: CLIEnvironment) -> Int32 {
        return CLISkillCommand.run(arguments: arguments, env: env)
    }

    static func debug(arguments: [String], env: CLIEnvironment) -> Int32 {
        return CLIDebugCommands.run(arguments: arguments, env: env)
    }
}
