//
//  CLIHelp.swift
//  Mos
//  Help 渲染器: 命令语法为静态段, settings/exit-codes 段由 registry 与 CLIExitCode 生成.
//  Help 是 CLI 功能的单一信源 (skill 只引用, 不复制).
//  英文单语: agent-facing 界面, 不走 NSLocalizedString (见 LOCALIZATION.md 豁免记录).
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

extension CLIExitCode {
    /// help 的 exit-codes 段由此生成 (与枚举同源, 不会漂移)
    var summary: String {
        switch self {
        case .success: return "Success"
        case .argumentError: return "Argument or validation error (nothing was applied)"
        case .ipcFailed: return "IPC failed: Mos runs without a CLI port, or the request timed out"
        case .notRunning: return "--live was given but Mos is not running"
        case .operationFailed: return "Operation failed (unknown app path, import rejected, server-side rejection)"
        case .writeFailed: return "Write failed (preferences/encode I/O)"
        }
    }
    static let allCases: [CLIExitCode] = [.success, .argumentError, .ipcFailed, .notRunning, .operationFailed, .writeFailed]
}

enum CLIHelp {

    /// 命令目录 (名称, 用法, 摘要) — 与 CLIMain.knownCommands 一一对应 (覆盖测试校验)
    static let commandCatalog: [(name: String, usage: String, summary: String)] = [
        ("help", "help [<command>|settings|exit-codes]", "Show help; 'help settings' lists every setting key"),
        ("version", "version", "Show app version, build and CLI protocol version"),
        ("status", "status", "Show mode (ipc/offline), app state, accessibility and config domain"),
        ("get", "get [<key> ...]", "Read settings (all global settings when no key is given)"),
        ("set", "set <key>=<value> ...", "Write settings; validates everything before applying anything"),
        ("app", "app list|add|get|set|remove ...", "Manage per-application exception entries"),
        ("config", "config export|import ...", "Export or import the full configuration as JSON"),
        ("schema", "schema [--json]", "Machine-readable registry dump (keys, types, ranges, defaults)"),
        ("skill", "skill install|print", "Install or print the companion agent skill"),
        ("debug", "debug status|doctor|capture|off", "Collect opt-in sanitized diagnostics for troubleshooting and bug reports"),
    ]

    /// 每个命令的详细帮助
    static let commandDetails: [String: String] = [
        "help": """
        Usage: mos help [<command>|settings|exit-codes]

        Without arguments, prints the command overview. 'mos help settings' lists
        every addressable setting key with type, range, default and description.
        'mos help exit-codes' explains the semantic exit codes.
        """,
        "version": """
        Usage: mos version

        Prints the Mos version, build number, and CLI protocol version.
        """,
        "status": """
        Usage: mos [--json] status

        Reports how the CLI would talk to Mos right now:
          mode         ipc (app running, immediate effect) | offline (writes apply on
                       next launch) | unreachable (app runs but has no CLI port)
          appRunning   whether a Mos instance is running
          accessibility  app's accessibility permission (ipc mode only, else null)
          domain       preferences domain the CLI reads/writes
          seeded       whether the domain holds a saved configuration
          installedSkill  whether the agent skill copy at the default install
                       location matches this CLI (in-sync | out-of-sync |
                       not-installed); out-of-sync appears after app updates
        Always exits 0.
        """,
        "get": """
        Usage: mos [--json] get [<key> ...]

        Reads setting values. Without keys, prints all global settings.
        With the app running, values come from the live instance over IPC;
        otherwise they are read from the preferences domain on disk.
        Run 'mos help settings' for the list of keys.
        """,
        "set": """
        Usage: mos [--json] [--live] set <key>=<value> ...

        Writes one or more settings. All assignments are validated first; if any
        is invalid, nothing is applied (exit 1).

        Values: true|false for booleans, decimal numbers, null to clear a nullable
        key, and JSON (starting with { or [) for hotkeys and bindings, e.g.
          mos set scroll.speed=3.2 scroll.smooth=true
          mos set 'scroll.dash={"type":"keyboard","code":58}'
          mos set scroll.toggle=null

        Effect timing: with Mos running, changes take effect immediately (scroll
        parameters on the next scroll gesture); with Mos closed, changes apply on
        next launch. The CLI never launches the app, and the running app's panels
        refresh to show CLI-applied values. Use --live to require the running
        instance (exit 3 when it is not running). One exceptional state: when Mos
        runs without a CLI port (older Mos version), writes are refused (exit 2)
        because the running app would overwrite them; follow the error guidance.
        """,
        "app": """
        Usage: mos [--json] app list
               mos [--json] app add <path> [<key>=<value> ...]
               mos [--json] app get <path> [<key> ...]
               mos [--json] app set <path> <key>=<value> ...
               mos [--json] app remove <path>

        Manages per-application exception entries. <path> is the identity key and
        should be the app bundle path (e.g. /Applications/Safari.app) or the
        executable path; Mos matches a frontmost app by either.

        'app add' upserts an entry (existing entry with the same path is updated).
        New entries copy current global scroll.* values as their starting point
        (Copy-on-Fork), then apply any passed overrides.
        Keys accepted by add/set: displayName, bundleIdentifier, scrollMode,
        includedInScrollAllowlist, buttonMode, buttons.binding, and every
        scroll.* key listed under 'mos help settings' (PER-APP section included).
        Scroll and button policies are independent:
          scrollMode=inherit|custom|disabled
          buttonMode=inherit|custom|disabled
        Switching a mode preserves the stored draft configuration.

        Examples:
          mos --json app list
          mos app add /Applications/Xcode.app scrollMode=custom scroll.smooth=false
          mos app set /Applications/Xcode.app scroll.speed=2.5
          mos app remove /Applications/Xcode.app
        """,
        "config": """
        Usage: mos [--json] config export [--file <path>]
               mos [--json] config import [--file <path>] [--merge|--replace] [--lenient]

        export writes the full configuration (settings and per-app entries) as a
        versioned JSON document to stdout or --file (~ is expanded).

        import applies such a document from stdin or --file. The document is
        strictly validated before anything is written; on validation failure
        nothing is applied (exit 4).
          --merge    (default) upsert present settings and per-app entries by path
          --replace  replace all settings and the entire per-app list
          --lenient  skip unknown keys with a warning instead of failing
        Offline import on a fresh machine seeds defaults first, so a later first
        app launch cannot overwrite the imported values.

        Examples:
          mos config export --file ~/Desktop/mos-config.json
          mos config import --file ~/Desktop/mos-config.json
        """,
        "schema": """
        Usage: mos schema [--json]

        Dumps the setting registry: key, type, scope, nullability, range, default
        and description, plus the command catalog. With --json, output is a
        machine-readable envelope for agents; without it, same content as
        'mos help settings'.
        """,
        "skill": """
        Usage: mos skill install|print

        install writes the companion agent skill to ~/.claude/skills/mos-cli/
        so AI agents can operate Mos through this CLI. print writes the skill
        text to stdout. The skill only references 'mos --help' style discovery;
        the CLI help remains the single source of truth.

        The skill ships inside the app binary and stays paired with it. After
        a Mos update, run 'mos skill install' again (or re-read 'mos skill
        print' for a copy installed elsewhere). 'mos status' reports the
        default location's sync state as installedSkill.
        """,
        "debug": """
        Usage: mos [--json] debug status
               mos [--json] debug doctor [--file <path>]
               mos [--json] debug capture [--seconds <1..30>] [--scope scroll|button|all] [--file <path>]
               mos [--json] debug off

        Collects privacy-sanitized diagnostics from the running Mos instance.
        Diagnostic capture is OFF by default for zero runtime overhead and
        cannot be turned on by the CLI: the user must explicitly enable
        Allow Diagnostic Capture in Mos Preferences -> General -> Agent
        Integration (click "Show Me How…"). It automatically turns off after
        15 minutes of inactivity, on sleep/user switch, or when Mos quits,
        and 'mos debug off' turns it off immediately.

          status   Check whether Diagnostic Capture is currently enabled
          doctor   Snapshot sanitized system, displays, permissions, active
                   taps, frame clock, config summary, Logi sessions, and
                   known conflicting mouse tools (fixed allowlist only)
          capture  Record a bounded live scroll/mouse-button trace (default 5s,
                   scope scroll; never captures keyboard keystrokes, window
                   titles, personal file paths, or raw PIDs)
          off      Turn Diagnostic Capture off immediately (one-way safe)

        Examples:
          mos --json debug status
          mos --json debug doctor
          mos --json debug capture --seconds 8 --scope scroll
          mos --json debug off
        """,
    ]

    // MARK: - did-you-mean

    /// 最近词建议 (编辑距离 ≤ 2, 取最小者): agent 输错命令/键名时的引导
    static func nearest(_ word: String, in candidates: [String]) -> String? {
        var best: (candidate: String, distance: Int)?
        for candidate in candidates {
            guard let distance = editDistance(word.lowercased(), candidate.lowercased(), limit: 2) else { continue }
            if best == nil || distance < best!.distance {
                best = (candidate, distance)
            }
        }
        return best?.candidate
    }

    /// 错误消息尾部的建议片段: "" 或 " (did you mean 'x'?)"
    static func didYouMean(_ word: String, in candidates: [String]) -> String {
        guard let match = nearest(word, in: candidates), match != word else { return "" }
        return " (did you mean '\(match)'?)"
    }

    /// 带阈值的 Levenshtein 距离 (超过 limit 剪枝返回 nil)
    private static func editDistance(_ a: String, _ b: String, limit: Int) -> Int? {
        let aChars = Array(a)
        let bChars = Array(b)
        if abs(aChars.count - bChars.count) > limit { return nil }
        var previous = Array(0...bChars.count)
        for (i, charA) in aChars.enumerated() {
            var current = [i + 1]
            current.reserveCapacity(bChars.count + 1)
            var rowMin = i + 1
            for (j, charB) in bChars.enumerated() {
                let cost = charA == charB ? 0 : 1
                let value = min(previous[j] + cost, previous[j + 1] + 1, current[j] + 1)
                current.append(value)
                rowMin = min(rowMin, value)
            }
            if rowMin > limit { return nil }
            previous = current
        }
        return previous[bChars.count] <= limit ? previous[bChars.count] : nil
    }

    // MARK: - 渲染

    static func mainText() -> String {
        var lines: [String] = []
        lines.append("Usage: mos [--json] [--live] <command> [arguments]")
        lines.append("")
        lines.append("Mos command line interface: read and modify every interactive Mos setting,")
        lines.append("including per-application exceptions, from scripts and AI agents.")
        lines.append("")
        lines.append("Commands:")
        let width = commandCatalog.map { $0.usage.count }.max() ?? 0
        for command in commandCatalog {
            lines.append("  \(command.usage.padding(toLength: width + 2, withPad: " ", startingAt: 0))\(command.summary)")
        }
        lines.append("")
        lines.append("Global flags:")
        lines.append("  --json   Machine-readable output: single-line {\"ok\",\"error\",\"data\"} on stdout")
        lines.append("  --live   Require the running Mos instance (exit 3 if not running)")
        lines.append("")
        lines.append("Run 'mos help <command>' for details, 'mos help settings' for every setting")
        lines.append("key, 'mos help exit-codes' for exit codes, or 'mos schema --json' for a")
        lines.append("machine-readable schema.")
        lines.append("Docs: https://mos.caldis.me/kb/en/cli/")
        return lines.joined(separator: "\n")
    }

    static func settingsText() -> String {
        var lines: [String] = []
        lines.append("Settings (get/set by key; generated from the registry):")
        lines.append("")
        let fresh = Options()
        let global = CLIOptionRegistry.globalSettings
        let keyWidth = (global.map { $0.keyPath.count } + CLIOptionRegistry.perAppOnlySettings.map { $0.keyPath.count + 10 }).max() ?? 0
        lines.append("GLOBAL (mos get/set; scope 'both' also per-app via 'mos app set'):")
        for setting in global {
            lines.append(renderSetting(setting, keyWidth: keyWidth, fresh: fresh))
        }
        lines.append("")
        lines.append("PER-APP ONLY (mos app set <path> <key>=<value>):")
        for setting in CLIOptionRegistry.perAppOnlySettings {
            lines.append(renderSetting(setting, keyWidth: keyWidth, fresh: fresh))
        }
        lines.append("")
        lines.append("Hotkey JSON: {\"type\":\"keyboard\"|\"mouse\",\"code\":<uint16>}; null clears.")
        lines.append("Bindings: JSON array of ButtonBinding objects; read one with 'mos get buttons.binding' as a template.")
        return lines.joined(separator: "\n")
    }

    private static func renderSetting(_ setting: CLISetting, keyWidth: Int, fresh: Options) -> String {
        var kind = setting.kind.rawValue
        if setting.nullable { kind += "?" }
        var columns = "  \(setting.keyPath.padding(toLength: keyWidth + 2, withPad: " ", startingAt: 0))"
        columns += kind.padding(toLength: 10, withPad: " ", startingAt: 0)
        let rangeText = setting.range.map { CLIOptionRegistry.rangeDescription($0) } ?? ""
        columns += rangeText.padding(toLength: 10, withPad: " ", startingAt: 0)
        let defaultText = "default \(renderValue(CLIOptionRegistry.defaultValue(for: setting, fresh: fresh)))"
        // 不截断长 JSON 默认值 (如 hotkey 对象): 仅在短于列宽时补齐空格
        if defaultText.count < 18 {
            columns += defaultText.padding(toLength: 18, withPad: " ", startingAt: 0)
        } else {
            columns += defaultText + "  "
        }
        columns += " \(setting.help)"
        let scopeSuffix = setting.scope == .both ? "  [both]" : ""
        return columns + scopeSuffix
    }

    static func exitCodesText() -> String {
        var lines = ["Exit codes:"]
        for code in CLIExitCode.allCases {
            lines.append("  \(code.rawValue)  \(code.summary)")
        }
        return lines.joined(separator: "\n")
    }

    static func text(forTopic topic: String?) -> String? {
        guard let topic = topic, !topic.isEmpty else { return mainText() }
        switch topic {
        case "settings": return settingsText()
        case "exit-codes": return exitCodesText()
        default: return commandDetails[topic]
        }
    }

    /// 人类可读的值渲染 (与 --json 的值形一致)
    static func renderValue(_ value: Any) -> String {
        switch value {
        case is NSNull:
            return "null"
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return CLIOptionRegistry.cleanNumber(number.doubleValue)
        case let text as String:
            return text
        default:
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
                return String(describing: value)
            }
            return String(data: data, encoding: .utf8) ?? String(describing: value)
        }
    }
}

extension CLIOptionRegistry {

    /// schema payload: CLI `schema --json` 与 KB 快照守门 (CLIKnowledgeSyncTests)
    /// 共用同一组装路径, 保证生成器与守门零漂移
    static func schemaPayload() -> [String: Any] {
        let fresh = Options()
        func describe(_ setting: CLISetting, appOnly: Bool) -> [String: Any] {
            var item: [String: Any] = [
                "keyPath": setting.keyPath,
                "kind": setting.kind.rawValue,
                "scope": appOnly ? "perApp" : (setting.scope == .both ? "both" : "global"),
                "nullable": setting.nullable,
                "default": defaultValue(for: setting, fresh: fresh),
                "help": setting.help,
            ]
            if let range = setting.range {
                item["range"] = ["min": range.lowerBound, "max": range.upperBound]
            }
            if let allowedValues = setting.allowedValues {
                item["allowedValues"] = allowedValues
            }
            return item
        }
        let settings = globalSettings.map { describe($0, appOnly: false) }
            + perAppOnlySettings.map { describe($0, appOnly: true) }
        let commands = CLIHelp.commandCatalog.map { ["name": $0.name, "usage": $0.usage, "summary": $0.summary] }
        return [
            "protocolVersion": CLIRemoteServer.protocolVersion,
            "settings": settings,
            "commands": commands,
        ]
    }

    /// 默认值 (help/schema 展示; 全局条目机械取自 fresh 容器, per-app-only 条目按语义)
    static func defaultValue(for setting: CLISetting, fresh: Options) -> Any {
        guard let storage = setting.storage else {
            switch setting.keyPath {
            case "scrollMode": return ScrollAppPolicyMode.inherit.rawValue
            case "includedInScrollAllowlist": return true
            case "buttonMode": return ButtonAppPolicyMode.inherit.rawValue
            default: return NSNull()
            }
        }
        switch storage {
        case let .loginItem(path):
            return fresh[keyPath: path]
        case let .bool(_, _, path):
            return fresh[keyPath: path]
        case let .double(_, _, _, path):
            return fresh[keyPath: path]
        case let .hotkey(_, _, path):
            guard let hotkey = fresh[keyPath: path], let canonical = canonicalJSON(of: hotkey) else { return NSNull() }
            return canonical
        case .buttonBindings, .applications:
            return [Any]()
        }
    }
}
