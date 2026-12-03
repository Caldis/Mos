//
//  main.swift
//  Mos
//  进程入口: 先处理权限探针与 CLI 调用, 再进入 GUI (NSApplicationMain)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

// Resolve the probe before AppKit starts or checks for another Mos instance.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == InputPermissionProbe.argument {
    _exit(InputPermissionProbe.checkCurrentProcess() ? EXIT_SUCCESS : EXIT_FAILURE)
}

// 顺序约束: CLI 拦截必须发生在 NSApplicationMain 之前 ——
// applicationWillFinishLaunching 的 preventMultiRunning(killExist: true)
// 会杀掉已在运行的实例, CLI 调用绝不能走到那一步.
// XCTest 宿主进程不拦截 (测试参数不是 CLI 命令).
if !AppRuntime.isRunningXCTest, let exitCode = CLIMain.runIfCLIInvocation(CommandLine.arguments) {
    exit(exitCode)
}

// GUI 启动 (storyboard 经 NSMainStoryboardFile 接线 AppDelegate)
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
