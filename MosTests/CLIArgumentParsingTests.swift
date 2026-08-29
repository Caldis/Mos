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
        XCTAssertEqual(CLIMain.run(["help", "nonexistent-topic"]), CLIExitCode.argumentError.rawValue)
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
