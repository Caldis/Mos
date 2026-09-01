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
        guard let bundled = bundledSkillText() else { return .notInstalled }
        let target = installDirectory.appendingPathComponent("SKILL.md")
        guard let installed = try? String(contentsOf: target, encoding: .utf8) else { return .notInstalled }
        return installed == bundled ? .inSync : .outOfSync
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

    /// 读取随 app 打包的 SKILL.md 资源
    static func bundledSkillText() -> String? {
        guard let url = Bundle.main.url(forResource: "SKILL", withExtension: "md"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return content
    }
}
