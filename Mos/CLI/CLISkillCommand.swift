//
//  CLISkillCommand.swift
//  Mos
//  配套 agent skill 的安装/输出 (SKILL.md 随 app 资源分发, 仓库副本字节级一致)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

enum CLISkillCommand {

    static let skillDirectoryName = "mos-cli"

    /// 支持一键安装 skill 的主流 AI 智能体及其全局技能目录
    enum AgentTarget: String, CaseIterable, Equatable {
        case claudeCode
        case codex
        case antigravity
        case deepSeekHarness
        case pi
        case copilotCLI
        case openCode
        case kimiCode
        case zcode

        var displayName: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex"
            case .antigravity: return "Antigravity"
            case .deepSeekHarness: return "DeepSeek Harness"
            case .pi: return "Pi"
            case .copilotCLI: return "Copilot CLI"
            case .openCode: return "OpenCode"
            case .kimiCode: return "Kimi Code"
            case .zcode: return "ZCode"
            }
        }

        /// 相对用户主目录的 skill 文件夹路径
        /// Antigravity 应用与 agy CLI 共用 ~/.gemini/config/skills/ (官方统一全局配置目录)
        var relativeDirectoryPath: String {
            switch self {
            case .claudeCode: return ".claude/skills/\(CLISkillCommand.skillDirectoryName)"
            case .codex: return ".codex/skills/\(CLISkillCommand.skillDirectoryName)"
            case .antigravity: return ".gemini/config/skills/\(CLISkillCommand.skillDirectoryName)"
            case .deepSeekHarness: return ".dsh/skills/\(CLISkillCommand.skillDirectoryName)"
            case .pi: return ".pi/agent/skills/\(CLISkillCommand.skillDirectoryName)"
            case .copilotCLI: return ".copilot/skills/\(CLISkillCommand.skillDirectoryName)"
            case .openCode: return ".config/opencode/skills/\(CLISkillCommand.skillDirectoryName)"
            case .kimiCode: return ".kimi/skills/\(CLISkillCommand.skillDirectoryName)"
            case .zcode: return ".zcode/skills/\(CLISkillCommand.skillDirectoryName)"
            }
        }

        /// 仅通过本地目录/应用/CLI 二进制存在性做轻量检测 (不读取任何用户文件内容)
        var configMarkerPaths: [String] {
            switch self {
            case .claudeCode: return [".claude"]
            case .codex: return [".codex"]
            case .antigravity: return [".gemini/antigravity", ".gemini/antigravity-cli"]
            case .deepSeekHarness: return [".dsh"]
            case .pi: return [".pi"]
            case .copilotCLI: return [".copilot"]
            case .openCode: return [".config/opencode"]
            case .kimiCode: return [".kimi"]
            case .zcode: return [".zcode"]
            }
        }

        var appBundleNames: [String] {
            switch self {
            case .codex: return ["Codex.app"]
            case .antigravity: return ["Antigravity.app"]
            case .zcode: return ["ZCode.app"]
            case .claudeCode, .deepSeekHarness, .pi, .copilotCLI, .openCode, .kimiCode: return []
            }
        }

        var binaryNames: [String] {
            switch self {
            case .claudeCode: return ["claude"]
            case .codex: return ["codex"]
            case .antigravity: return ["agy"]
            case .deepSeekHarness: return ["dsh"]
            case .pi: return ["pi"]
            case .copilotCLI: return ["copilot"]
            case .openCode: return ["opencode"]
            case .kimiCode: return ["kimi"]
            case .zcode: return ["zcode"]
            }
        }

        func directoryURL(homeDirectory: URL = CLISkillCommand.homeDirectoryProvider()) -> URL {
            return homeDirectory.appendingPathComponent(relativeDirectoryPath, isDirectory: true)
        }

        func skillFileURL(homeDirectory: URL = CLISkillCommand.homeDirectoryProvider()) -> URL {
            return directoryURL(homeDirectory: homeDirectory).appendingPathComponent("SKILL.md")
        }
    }

    enum SkillError: LocalizedError {
        case bundledSkillMissing

        var errorDescription: String? {
            switch self {
            case .bundledSkillMissing:
                return "Bundled skill resource is missing."
            }
        }
    }

    /// 测试可注入: 用户主目录、应用目录与常见 CLI 搜索路径
    static var homeDirectoryProvider: () -> URL = {
        FileManager.default.homeDirectoryForCurrentUser
    }

    static var applicationsDirectoryProvider: () -> URL = {
        URL(fileURLWithPath: "/Applications", isDirectory: true)
    }

    static var binarySearchDirectoriesProvider: () -> [URL] = {
        let home = CLISkillCommand.homeDirectoryProvider()
        return [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            home.appendingPathComponent(".local/bin", isDirectory: true),
        ]
    }

    /// 检测目标智能体是否已安装在当前机器 (或已安装 Mos skill)
    static func isAgentInstalled(_ target: AgentTarget) -> Bool {
        if installedState(for: target) != .notInstalled {
            return true
        }
        let manager = FileManager.default
        let home = homeDirectoryProvider()
        for relative in target.configMarkerPaths {
            if manager.fileExists(atPath: home.appendingPathComponent(relative).path) {
                return true
            }
        }
        let appsDir = applicationsDirectoryProvider()
        for bundleName in target.appBundleNames {
            if manager.fileExists(atPath: appsDir.appendingPathComponent(bundleName).path) {
                return true
            }
        }
        let binDirs = binarySearchDirectoriesProvider()
        for binName in target.binaryNames {
            for dir in binDirs {
                if manager.isExecutableFile(atPath: dir.appendingPathComponent(binName).path) {
                    return true
                }
            }
        }
        return false
    }

    /// 仅返回当前机器已检测到的智能体列表 (保持固定展示顺序)
    static func detectedTargets() -> [AgentTarget] {
        return AgentTarget.allCases.filter { isAgentInstalled($0) }
    }

    /// 默认安装位置 (测试可注入)
    static var installDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/skills/\(skillDirectoryName)", isDirectory: true)

    /// 已安装副本与内置 skill 的同步状态 (字节比对; skill 与二进制一对一, 无独立版本)
    enum InstalledState: String {
        case notInstalled = "not-installed"
        case inSync = "in-sync"
        case outOfSync = "out-of-sync"
    }

    static func installedState() -> InstalledState {
        return installedState(at: installDirectory.appendingPathComponent("SKILL.md"))
    }

    static func installedState(for target: AgentTarget) -> InstalledState {
        return installedState(at: target.skillFileURL())
    }

    /// 汇总全部受支持智能体目录的 skill 同步状态 (供 mos status 使用)
    static func overallInstalledState() -> (summary: InstalledState, byAgent: [String: String]) {
        var byAgent: [String: String] = [:]
        var hasInSync = false
        var hasOutOfSync = false

        for target in AgentTarget.allCases {
            let state = installedState(for: target)
            guard state != .notInstalled else { continue }
            byAgent[target.rawValue] = state.rawValue
            if state == .outOfSync { hasOutOfSync = true }
            if state == .inSync { hasInSync = true }
        }

        // 兼容测试注入自定义 installDirectory 的路径
        let defaultState = installedState()
        if defaultState == .outOfSync { hasOutOfSync = true }
        if defaultState == .inSync { hasInSync = true }

        let summary: InstalledState = hasOutOfSync ? .outOfSync : (hasInSync ? .inSync : .notInstalled)
        return (summary, byAgent)
    }

    private static func installedState(at fileURL: URL) -> InstalledState {
        guard let bundled = bundledSkillText() else { return .notInstalled }
        guard let installed = try? String(contentsOf: fileURL, encoding: .utf8) else { return .notInstalled }
        return installed == bundled ? .inSync : .outOfSync
    }

    /// 为指定智能体写入物理 SKILL.md 副本 (避免部分智能体对 symlink 索引异常)
    static func install(for target: AgentTarget) -> Result<URL, Error> {
        guard let content = bundledSkillText() else {
            return .failure(SkillError.bundledSkillMissing)
        }
        let directory = target.directoryURL()
        let fileURL = target.skillFileURL()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            return .success(fileURL)
        } catch {
            return .failure(error)
        }
    }

    /// 移除指定智能体的 SKILL.md; 若 mos-cli 目录已空则顺带清理
    static func uninstall(for target: AgentTarget) -> Result<Void, Error> {
        let manager = FileManager.default
        let directory = target.directoryURL()
        let fileURL = target.skillFileURL()
        do {
            if manager.fileExists(atPath: fileURL.path) {
                try manager.removeItem(at: fileURL)
            }
            if let remaining = try? manager.contentsOfDirectory(atPath: directory.path), remaining.isEmpty {
                try? manager.removeItem(at: directory)
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    static func run(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let subcommand = arguments.first else {
            return env.output.fail(.argumentError, error: "skill: expects a subcommand (install|print); run 'mos help skill'")
        }
        guard let content = bundledSkillText() else {
            return env.output.fail(.operationFailed, error: "bundled skill resource is missing (reinstall Mos, or fetch .agents/skills/mos-cli/SKILL.md from the Mos repository)")
        }
        switch subcommand {
        case "print":
            if env.json {
                return env.output.succeed(data: ["text": content])
            }
            print(content)
            return CLIExitCode.success.rawValue
        case "install":
            let directory = installDirectory
            let target = directory.appendingPathComponent("SKILL.md")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data(content.utf8).write(to: target)
            } catch {
                return env.output.fail(.writeFailed, error: "cannot write \(target.path): \(error.localizedDescription)")
            }
            return env.output.succeed(
                data: ["installed": target.path],
                human: "installed skill to \(target.path)"
            )
        default:
            let suggestion = CLIHelp.didYouMean(subcommand, in: ["install", "print"])
            return env.output.fail(.argumentError, error: "skill: unknown subcommand '\(subcommand)'\(suggestion); run 'mos help skill'")
        }
    }

    /// 读取随 app 打包的 SKILL.md 资源 (经软链调用时通过 resolvedAppBundle 定位)
    static func bundledSkillText() -> String? {
        guard let url = CLIOfflineStore.resolvedAppBundle.url(forResource: "SKILL", withExtension: "md"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return content
    }
}
