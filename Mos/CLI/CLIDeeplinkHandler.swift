//
//  CLIDeeplinkHandler.swift
//  Mos
//  处理 mos:// URL Scheme 预设导入 (强校验 + 强制弹窗二次确认, 绝不静默改写本地设置).
//  支持形态 (与 CLI 键名 100% 同构):
//    - mos://set?label=...&scroll.smooth=true&scroll.duration=1.8
//    - mos://app/add?path=/Applications/Figma.app&label=Figma&inherit=false&scroll.smooth=false
//  Created by Caldis on 2026/12/7.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

enum CLIDeeplinkHandler {

    struct ValidatedAssignment {
        let keyPath: String
        let canonical: Any
        let displayValue: String
    }

    enum ParsedAction {
        case setGlobal(label: String?, assignments: [(setting: CLISetting, item: ValidatedAssignment)])
        case addApp(path: String, label: String?, assignments: [ValidatedAssignment])
    }

    enum ParseError: LocalizedError, Equatable {
        case unsupportedScheme
        case unsupportedRoute(String)
        case missingAppPath
        case emptyAssignments
        case invalidAssignment(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme:
                return NSLocalizedString("Unsupported URL scheme.", comment: "Deeplink parse error")
            case let .unsupportedRoute(route):
                return String(
                    format: NSLocalizedString("Unsupported Mos link action: %@", comment: "Deeplink parse error"),
                    route
                )
            case .missingAppPath:
                return NSLocalizedString("Missing application path in Mos link.", comment: "Deeplink parse error")
            case .emptyAssignments:
                return NSLocalizedString("No valid settings found in Mos link.", comment: "Deeplink parse error")
            case let .invalidAssignment(message):
                return message
            }
        }
    }

    // MARK: - 解析与严格白名单校验 (纯逻辑, 供单测直接覆盖)

    static func parse(_ url: URL) -> Result<ParsedAction, ParseError> {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "mos" else {
            return .failure(.unsupportedScheme)
        }
        let host = (components.host ?? "").lowercased()
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let queryItems = components.queryItems ?? []

        if host == "set" && path.isEmpty {
            return parseSetGlobal(queryItems: queryItems)
        }
        if host == "app" && path == "add" {
            return parseAddApp(queryItems: queryItems)
        }
        let route = path.isEmpty ? host : "\(host)/\(path)"
        return .failure(.unsupportedRoute(route))
    }

    private static func parseSetGlobal(queryItems: [URLQueryItem]) -> Result<ParsedAction, ParseError> {
        var label: String?
        var validated: [(setting: CLISetting, item: ValidatedAssignment)] = []
        for item in queryItems {
            if item.name == "label" {
                label = item.value
                continue
            }
            guard let rawValue = item.value else {
                return .failure(.invalidAssignment("Missing value for '\(item.name)'"))
            }
            guard let setting = CLIOptionRegistry.globalSetting(named: item.name) else {
                return .failure(.invalidAssignment("Unknown setting '\(item.name)'"))
            }
            switch CLIOptionRegistry.validate(CLIValue.parse(rawValue), for: setting) {
            case let .failure(error):
                return .failure(.invalidAssignment(error.message))
            case let .success(canonical):
                validated.append((
                    setting: setting,
                    item: ValidatedAssignment(
                        keyPath: setting.keyPath,
                        canonical: canonical,
                        displayValue: CLIHelp.renderValue(canonical)
                    )
                ))
            }
        }
        guard !validated.isEmpty else {
            return .failure(.emptyAssignments)
        }
        return .success(.setGlobal(label: label, assignments: validated))
    }

    private static func parseAddApp(queryItems: [URLQueryItem]) -> Result<ParsedAction, ParseError> {
        var appPath: String?
        var label: String?
        var validated: [ValidatedAssignment] = []
        for item in queryItems {
            if item.name == "path" {
                appPath = item.value
                continue
            }
            if item.name == "label" {
                label = item.value
                continue
            }
            guard let rawValue = item.value else {
                return .failure(.invalidAssignment("Missing value for '\(item.name)'"))
            }
            switch CLIAppEntryEditor.validate(CLIValue.parse(rawValue), keyPath: item.name) {
            case let .failure(error):
                return .failure(.invalidAssignment(error.message))
            case let .success(canonical):
                validated.append(ValidatedAssignment(
                    keyPath: item.name,
                    canonical: canonical,
                    displayValue: CLIHelp.renderValue(canonical)
                ))
            }
        }
        guard let resolvedPath = appPath, !resolvedPath.isEmpty else {
            return .failure(.missingAppPath)
        }
        guard !validated.isEmpty else {
            return .failure(.emptyAssignments)
        }
        return .success(.addApp(path: resolvedPath, label: label, assignments: validated))
    }

    // MARK: - 交互入口 (强确认后才写入)

    static func handle(urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "mos" {
            DispatchQueue.main.async {
                handleOnMain(url)
            }
        }
    }

    private static func handleOnMain(_ url: URL) {
        NSApp.activate(ignoringOtherApps: true)
        switch parse(url) {
        case let .failure(error):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = NSLocalizedString("Invalid Mos Link", comment: "Invalid deeplink alert title")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
        case let .success(action):
            confirmAndApply(action)
        }
    }

    private static func confirmAndApply(_ action: ParsedAction) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("Apply Mos Preset?", comment: "Deeplink confirmation alert title")

        var detailLines: [String] = []
        switch action {
        case let .setGlobal(label, assignments):
            if let label = label, !label.isEmpty {
                detailLines.append(String(
                    format: NSLocalizedString("Preset: %@", comment: "Deeplink preset label line"),
                    label
                ))
            }
            detailLines.append(NSLocalizedString("Target: Global Settings", comment: "Deeplink global target line"))
            detailLines.append("")
            for entry in assignments {
                detailLines.append("• \(entry.item.keyPath) = \(entry.item.displayValue)")
            }
        case let .addApp(path, label, assignments):
            let title = (label?.isEmpty == false) ? "\(label!) (\(path))" : path
            detailLines.append(String(
                format: NSLocalizedString("Application: %@", comment: "Deeplink application target line"),
                title
            ))
            detailLines.append("")
            for entry in assignments {
                detailLines.append("• \(entry.keyPath) = \(entry.displayValue)")
            }
        }

        alert.informativeText = detailLines.joined(separator: "\n")
        alert.addButton(withTitle: NSLocalizedString("Apply", comment: "Deeplink apply button"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        if let errorMessage = apply(action) {
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            errAlert.messageText = NSLocalizedString("Failed to Apply Preset", comment: "Deeplink apply failure title")
            errAlert.informativeText = errorMessage
            errAlert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            errAlert.runModal()
        }
    }

    /// 执行已校验的动作 (复用 CLILiveBridge + Copy-on-Fork)
    @discardableResult
    static func apply(_ action: ParsedAction) -> String? {
        switch action {
        case let .setGlobal(_, assignments):
            for entry in assignments {
                if let error = CLILiveBridge.apply(entry.item.canonical, for: entry.setting) {
                    return error
                }
            }
            Options.shared.flushPendingSaves()
            return nil
        case let .addApp(path, _, assignments):
            let applications = Options.shared.application.applications
            let existing = applications.get(by: path)
            guard var dict = (existing.flatMap { CLIAppEntryEditor.encodeEntry($0) })
                    ?? CLIAppEntryEditor.encodeEntry(Application(path: path, scroll: Options.shared.scroll)) else {
                return "Failed to encode application entry."
            }
            for entry in assignments {
                CLIAppEntryEditor.apply(entry.canonical, keyPath: entry.keyPath, to: &dict)
            }
            switch CLIAppEntryEditor.decodeEntry(dict) {
            case let .failure(error):
                return error.message
            case let .success(application):
                if existing != nil {
                    _ = applications.set(by: path, of: application)
                } else {
                    applications.append(application)
                }
                Options.shared.flushPendingSaves()
                return nil
            }
        }
    }
}
