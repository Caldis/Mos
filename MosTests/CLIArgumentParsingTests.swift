import XCTest
@testable import Mos_Debug

/// 分发决策 (防误杀 GUI)、值解析与退出码契约.
final class CLIArgumentParsingTests: XCTestCase {

    private var originalTerminalCheck: (() -> Bool)!

    override func setUp() {
        super.setUp()
        originalTerminalCheck = CLIMain.isInteractiveTerminal
    }

    override func tearDown() {
        CLIMain.isInteractiveTerminal = originalTerminalCheck
        super.tearDown()
    }

    // MARK: 分发决策

    /// GUI 启动路径绝不被拦截: 裸启动 (无 tty)、LaunchServices/Xcode 注入参数
    func testGUILaunchesAreNeverIntercepted() {
        CLIMain.isInteractiveTerminal = { false }
        XCTAssertNil(CLIMain.runIfCLIInvocation(["/Applications/Mos.app/Contents/MacOS/Mos"]))
        XCTAssertNil(CLIMain.runIfCLIInvocation(["Mos", "-psn_0_12345"]))
        XCTAssertNil(CLIMain.runIfCLIInvocation(["Mos", "-NSDocumentRevisionsDebugMode", "YES"]))
        XCTAssertNil(CLIMain.runIfCLIInvocation(["Mos", "-AppleLanguages", "(en)"]))
        // 未知参数 + 无 tty (open --args 等场景) → GUI
        XCTAssertNil(CLIMain.runIfCLIInvocation(["Mos", "somefile"]))
    }

    /// 终端里的未知命令绝不 fallback 到 GUI (那会杀掉运行中的实例)
    func testUnknownCommandOnTerminalErrorsInsteadOfLaunchingGUI() {
        CLIMain.isInteractiveTerminal = { true }
        XCTAssertEqual(CLIMain.runIfCLIInvocation(["Mos", "bogus"]), CLIExitCode.argumentError.rawValue)
        // 裸调用 + tty → 提示并退出 (不启动 GUI)
        XCTAssertEqual(CLIMain.runIfCLIInvocation(["Mos"]), CLIExitCode.success.rawValue)
    }

    /// 已知命令进入 CLI (与 tty 无关)
    func testKnownCommandsDispatchToCLI() {
        CLIMain.isInteractiveTerminal = { false }
        XCTAssertEqual(CLIMain.runIfCLIInvocation(["Mos", "version"]), CLIExitCode.success.rawValue)
        XCTAssertEqual(CLIMain.runIfCLIInvocation(["Mos", "--help"]), CLIExitCode.success.rawValue)
        XCTAssertEqual(CLIMain.runIfCLIInvocation(["Mos", "--json", "help"]), CLIExitCode.success.rawValue)
    }

    /// 命令层参数错误 → exit 1 (不触碰任何存储)
    func testCommandLayerArgumentErrors() {
        XCTAssertEqual(CLIMain.run(["set"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["set", "notanassignment"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["set", "=value"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["get", "no.such.key"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["app"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["app", "frobnicate"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["config"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["skill"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["debug"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["debug", "bogus"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["debug", "capture", "--seconds", "99"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["debug", "capture", "--scope", "keyboard"]), CLIExitCode.argumentError.rawValue)
        XCTAssertEqual(CLIMain.run(["help", "nonexistent-topic"]), CLIExitCode.argumentError.rawValue)
    }

    // MARK: agent 友好性 (help 通路与 did-you-mean)

    /// 每个已知命令都有详细帮助, 且 `mos <cmd> --help` / `-h` 直达并退 0
    func testPerCommandHelpFlagAndDetailCoverage() {
        for command in CLIMain.knownCommands {
            XCTAssertNotNil(CLIHelp.text(forTopic: command), "commandDetails missing for '\(command)' — add it to CLIHelp.commandDetails")
            XCTAssertEqual(CLIMain.run([command, "--help"]), CLIExitCode.success.rawValue, "'\(command) --help' must print help and exit 0")
            XCTAssertEqual(CLIMain.run([command, "-h"]), CLIExitCode.success.rawValue, "'\(command) -h' must print help and exit 0")
        }
    }

    /// unknown command/key 的 did-you-mean 建议
    func testDidYouMeanSuggestions() {
        XCTAssertEqual(CLIHelp.nearest("stauts", in: Array(CLIMain.knownCommands)), "status")
        XCTAssertEqual(CLIHelp.nearest("exprot", in: ["export", "import"]), "export")
        XCTAssertNil(CLIHelp.nearest("zzzzzz", in: Array(CLIMain.knownCommands)), "far-off words must not produce a suggestion")
        XCTAssertTrue(CLIHelp.didYouMean("stauts", in: Array(CLIMain.knownCommands)).contains("status"))
        XCTAssertEqual(CLIHelp.didYouMean("zzzzzz", in: Array(CLIMain.knownCommands)), "")
    }

    // MARK: skill 与二进制配对 (安装副本失同步检测)

    /// installedState: 缺失 / 一致 / 失同步 三态 (注入临时目录, 不触碰真实 ~/.claude)
    func testInstalledSkillStateDetection() throws {
        let original = CLISkillCommand.installDirectory
        defer { CLISkillCommand.installDirectory = original }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mos-skill-state-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        CLISkillCommand.installDirectory = temp
        XCTAssertEqual(CLISkillCommand.installedState(), .notInstalled)
        guard let bundled = CLISkillCommand.bundledSkillText() else {
            return XCTFail("bundled skill resource missing")
        }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let target = temp.appendingPathComponent("SKILL.md")
        try Data(bundled.utf8).write(to: target)
        XCTAssertEqual(CLISkillCommand.installedState(), .inSync)
        try Data((bundled + "\nstale marker\n").utf8).write(to: target)
        XCTAssertEqual(CLISkillCommand.installedState(), .outOfSync, "app 更新后旧副本必须判为 out-of-sync")
    }

    // MARK: 值解析

    func testCLIValueParsing() {
        if case .bool(true) = CLIValue.parse("true") {} else { XCTFail("true") }
        if case .bool(false) = CLIValue.parse("false") {} else { XCTFail("false") }
        if case .null = CLIValue.parse("null") {} else { XCTFail("null") }
        if case let .number(value) = CLIValue.parse("3.25") { XCTAssertEqual(value, 3.25) } else { XCTFail("number") }
        if case .json = CLIValue.parse("{\"a\":1}") {} else { XCTFail("json object") }
        if case .json = CLIValue.parse("[1,2]") {} else { XCTFail("json array") }
        if case .invalidJSON = CLIValue.parse("{broken") {} else { XCTFail("invalid json must be flagged") }
        if case .string("hello") = CLIValue.parse("hello") {} else { XCTFail("string") }
    }

    // MARK: 退出码契约 (对外语义, 不可变更)

    func testExitCodeContract() {
        XCTAssertEqual(CLIExitCode.success.rawValue, 0)
        XCTAssertEqual(CLIExitCode.argumentError.rawValue, 1)
        XCTAssertEqual(CLIExitCode.ipcFailed.rawValue, 2)
        XCTAssertEqual(CLIExitCode.notRunning.rawValue, 3)
        XCTAssertEqual(CLIExitCode.operationFailed.rawValue, 4)
        XCTAssertEqual(CLIExitCode.writeFailed.rawValue, 5)
        XCTAssertEqual(CLIExitCode.allCases.count, 6, "new exit codes need summaries and doc updates")
    }
}
