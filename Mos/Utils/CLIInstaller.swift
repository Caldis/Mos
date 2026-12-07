//
//  CLIInstaller.swift
//  Mos
//  GUI 侧 "mos" 命令安装器: /usr/local/bin/mos → app 可执行文件的 symlink.
//  直建优先 (目录可写时零弹窗), 失败经 AppleScript 升权 (系统管理员授权弹窗,
//  Tailscale 同款交互). 仅管理 symlink, 绝不覆盖或删除非 symlink 的占位文件.
//  Created by Caldis on 2026/9/1.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

enum CLIInstaller {

    // MARK: - 状态

    enum State: Equatable {
        /// 未安装
        case notInstalled
        /// 已安装且指向当前 app 的可执行文件
        case installed
        /// 已安装但指向其他位置 (旧安装路径或另一份 Mos)
        case installedElsewhere(String)
        /// 路径被非 symlink 文件占用 (不由 Mos 管理)
        case foreignFile
    }

    enum InstallError: Error, Equatable {
        /// 用户取消了管理员授权
        case cancelled
        case failed(String)
    }

    static let commandName = "mos"

    /// 测试可注入: 安装目录与可执行文件路径
    static var binDirectory = "/usr/local/bin"
    static var executablePathProvider: () -> String = {
        Bundle.main.executablePath ?? ""
    }

    static var linkPath: String { binDirectory + "/" + commandName }

    /// 供用户手动在终端执行的安装命令 (复制到剪贴板, 不在界面平铺长路径)
    static var manualInstallCommand: String {
        let executable = executablePathProvider()
        return "sudo mkdir -p \(shellQuoted(binDirectory)) && sudo ln -sfn \(shellQuoted(executable)) \(shellQuoted(linkPath))"
    }

    static func state() -> State {
        let manager = FileManager.default
        // symlink 目标失效时 fileExists 为 false, 必须用 attributes 判断 link 本身
        guard let attributes = try? manager.attributesOfItem(atPath: linkPath) else {
            return .notInstalled
        }
        guard attributes[.type] as? FileAttributeType == .typeSymbolicLink,
              let destination = try? manager.destinationOfSymbolicLink(atPath: linkPath) else {
            return .foreignFile
        }
        return destination == executablePathProvider() ? .installed : .installedElsewhere(destination)
    }

    // MARK: - 安装 / 移除

    static func install() -> Result<Void, InstallError> {
        let executable = executablePathProvider()
        guard !executable.isEmpty else {
            return .failure(.failed("cannot locate the app executable"))
        }
        if case .foreignFile = state() {
            return .failure(.failed("\(linkPath) exists and is not managed by Mos"))
        }
        let manager = FileManager.default
        if manager.isWritableFile(atPath: binDirectory) {
            try? manager.removeItem(atPath: linkPath)
            if (try? manager.createSymbolicLink(atPath: linkPath, withDestinationPath: executable)) != nil {
                return .success(())
            }
        }
        let command = "mkdir -p \(shellQuoted(binDirectory)) && ln -sfn \(shellQuoted(executable)) \(shellQuoted(linkPath))"
        return runPrivileged(command)
    }

    static func uninstall() -> Result<Void, InstallError> {
        switch state() {
        case .notInstalled:
            return .success(())
        case .foreignFile:
            return .failure(.failed("\(linkPath) is not a Mos symlink"))
        case .installed, .installedElsewhere:
            let manager = FileManager.default
            if manager.isWritableFile(atPath: binDirectory),
               (try? manager.removeItem(atPath: linkPath)) != nil {
                return .success(())
            }
            return runPrivileged("rm -f \(shellQuoted(linkPath))")
        }
    }

    // MARK: - 升权执行

    /// 经 AppleScript 以管理员权限执行 shell 命令 (系统标准授权弹窗)
    private static func runPrivileged(_ shellCommand: String) -> Result<Void, InstallError> {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
            return .failure(.failed("cannot build the privileged command"))
        }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        if let errorInfo = errorInfo {
            // -128 = 用户在授权弹窗点了取消
            if errorInfo[NSAppleScript.errorNumber] as? Int == -128 {
                return .failure(.cancelled)
            }
            let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "authorization failed"
            return .failure(.failed(message))
        }
        return .success(())
    }

    private static func shellQuoted(_ path: String) -> String {
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
