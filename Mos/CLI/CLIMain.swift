//
//  CLIMain.swift
//  Mos
//  CLI 分发决策与命令路由 (退出码权威定义)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

/// 语义化退出码 (唯一权威, help 的 exit-codes 段由此生成)
enum CLIExitCode: Int32 {
    /// Success
    case success = 0
    /// Argument or validation error (nothing was applied)
    case argumentError = 1
    /// IPC failed: app running without CLI port, or request timed out
    case ipcFailed = 2
    /// --live given but Mos is not running
    case notRunning = 3
    /// Operation failed (unknown app path, import rejected, server-side rejection)
    case operationFailed = 4
    /// Write failed (defaults/encode I/O)
    case writeFailed = 5
}

enum CLIMain {

    /// 已知子命令表 (分发白名单)
    static let knownCommands: Set<String> = ["help", "version", "status", "get", "set", "app", "config", "schema", "skill", "debug"]
    /// 首位即可识别的全局 flag
    static let knownGlobalFlags: Set<String> = ["--json", "--live", "--help", "-h"]

    /// 测试可注入的 tty 判定 (Finder/launchd 启动无 tty; 终端调用有 tty)
    static var isInteractiveTerminal: () -> Bool = {
        isatty(STDOUT_FILENO) != 0 || isatty(STDIN_FILENO) != 0
    }

    /// 分发决策: 返回退出码表示 CLI 已处理, 返回 nil 表示继续 GUI 启动.
    ///
    /// 规则 (封死"CLI 误入 GUI 路径杀掉运行实例"):
    /// - 首参 ∈ 已知命令/全局 flag → CLI
    /// - 首参形如 -psn_* / -NS* / -Apple* (LaunchServices/Xcode 注入) → GUI
    /// - 首参未知 + 有 tty → 报错 exit 1, 绝不 fallback GUI
    /// - 首参未知 + 无 tty → GUI (无法确认来源, 保持 open --args 等场景可用)
    /// - 无参数 + 有 tty → 打印用法提示后退出; 无 tty → GUI (Finder/launchd)
    static func runIfCLIInvocation(_ argv: [String]) -> Int32? {
        let args = Array(argv.dropFirst())
        guard let first = args.first else {
            if isInteractiveTerminal() {
                let hint = "Mos smooths mouse-wheel scrolling and remaps mouse buttons on macOS.\n"
                    + "Run 'mos help' for CLI usage; launch the Mos app from Finder for the GUI.\n"
                FileHandle.standardError.write(Data(hint.utf8))
                return CLIExitCode.success.rawValue
            }
            return nil
        }
        if first.hasPrefix("-psn_") || first.hasPrefix("-NS") || first.hasPrefix("-Apple") {
            return nil
        }
        if knownCommands.contains(first) || knownGlobalFlags.contains(first) {
            return run(args)
        }
        if isInteractiveTerminal() {
            let suggestion = CLIHelp.didYouMean(first, in: Array(knownCommands))
            FileHandle.standardError.write(Data("mos: unknown command '\(first)'\(suggestion). Run 'mos help' for usage.\n".utf8))
            return CLIExitCode.argumentError.rawValue
        }
        return nil
    }

    /// 命令路由 (args 不含可执行路径)
    static func run(_ args: [String]) -> Int32 {
        // 解析全局 flag (允许出现在子命令之前)
        var rest = args
        var json = false
        var live = false
        while let first = rest.first {
            switch first {
            case "--json": json = true
            case "--live": live = true
            case "--help", "-h": return CLICommands.help(arguments: [], output: CLIOutput(json: json))
            default:
                // 子命令后的 --json/--live 同样接受 (剥离到 environment)
                rest = stripGlobalFlags(from: rest, json: &json, live: &live)
                let output = CLIOutput(json: json)
                let env = CLIEnvironment(json: json, live: live, output: output)
                return dispatch(command: first, arguments: Array(rest.dropFirst()), env: env)
            }
            rest.removeFirst()
        }
        // 只有全局 flag 没有命令: 视为 help
        return CLICommands.help(arguments: [], output: CLIOutput(json: json))
    }

    /// 从参数列表中剥离出现在任意位置的全局 flag
    private static func stripGlobalFlags(from args: [String], json: inout Bool, live: inout Bool) -> [String] {
        var result: [String] = []
        for arg in args {
            switch arg {
            case "--json": json = true
            case "--live": live = true
            default: result.append(arg)
            }
        }
        return result
    }

    private static func dispatch(command: String, arguments: [String], env: CLIEnvironment) -> Int32 {
        // <command> --help / -h (任意位置) → 该命令的详细帮助
        if arguments.contains("--help") || arguments.contains("-h") {
            return CLICommands.help(arguments: [command], output: env.output)
        }
        switch command {
        case "help":    return CLICommands.help(arguments: arguments, output: env.output)
        case "version": return CLICommands.version(env: env)
        case "status":  return CLICommands.status(env: env)
        case "get":     return CLICommands.get(arguments: arguments, env: env)
        case "set":     return CLICommands.set(arguments: arguments, env: env)
        case "app":     return CLICommands.app(arguments: arguments, env: env)
        case "config":  return CLICommands.config(arguments: arguments, env: env)
        case "schema":  return CLICommands.schema(env: env)
        case "skill":   return CLICommands.skill(arguments: arguments, env: env)
        case "debug":   return CLICommands.debug(arguments: arguments, env: env)
        default:
            let suggestion = CLIHelp.didYouMean(command, in: Array(knownCommands))
            return env.output.fail(.argumentError, error: "unknown command '\(command)'\(suggestion); run 'mos help'")
        }
    }
}

/// 单次调用的全局环境
struct CLIEnvironment {
    let json: Bool
    let live: Bool
    let output: CLIOutput
}
