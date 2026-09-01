import XCTest
@testable import Mos_Debug

/// CLIInstaller 的 symlink 状态机与安装/移除 (临时目录注入, 不触碰真实 /usr/local/bin).
/// 升权分支 (AppleScript 管理员弹窗) 无法自动化, 留人工验证.
final class CLIInstallerTests: XCTestCase {

    private var tempDir: URL!
    private var originalBinDirectory: String!
    private var originalExecutableProvider: (() -> String)!
    private var fakeExecutable: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalBinDirectory = CLIInstaller.binDirectory
        originalExecutableProvider = CLIInstaller.executablePathProvider
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mos-cli-installer-\(UUID().uuidString)", isDirectory: true)
        let bin = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        fakeExecutable = tempDir.appendingPathComponent("Mos")
        try Data("stub".utf8).write(to: fakeExecutable)
        CLIInstaller.binDirectory = bin.path
        let executablePath = fakeExecutable.path
        CLIInstaller.executablePathProvider = { executablePath }
    }

    override func tearDownWithError() throws {
        CLIInstaller.binDirectory = originalBinDirectory
        CLIInstaller.executablePathProvider = originalExecutableProvider
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func assertSuccess(_ result: Result<Void, CLIInstaller.InstallError>,
                               _ message: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        if case let .failure(error) = result {
            XCTFail("\(message): \(error)", file: file, line: line)
        }
    }

    /// 完整生命周期: 未安装 → 安装 → 已安装 → 移除 → 未安装
    func testInstallLifecycle() {
        XCTAssertEqual(CLIInstaller.state(), .notInstalled)
        assertSuccess(CLIInstaller.install(), "install")
        XCTAssertEqual(CLIInstaller.state(), .installed)
        XCTAssertEqual(
            try? FileManager.default.destinationOfSymbolicLink(atPath: CLIInstaller.linkPath),
            fakeExecutable.path
        )
        assertSuccess(CLIInstaller.uninstall(), "uninstall")
        XCTAssertEqual(CLIInstaller.state(), .notInstalled)
        // 幂等: 未安装时移除依然成功
        assertSuccess(CLIInstaller.uninstall(), "uninstall when absent")
    }

    /// 指向其他位置的旧 symlink (含失效目标): 识别为 installedElsewhere, 安装即更新
    func testInstallReplacesStaleSymlink() throws {
        let stale = tempDir.appendingPathComponent("old-location")
        try FileManager.default.createSymbolicLink(
            atPath: CLIInstaller.linkPath, withDestinationPath: stale.path
        )
        XCTAssertEqual(CLIInstaller.state(), .installedElsewhere(stale.path))
        assertSuccess(CLIInstaller.install(), "install over stale link")
        XCTAssertEqual(CLIInstaller.state(), .installed)
    }

    /// 非 symlink 占位文件: 拒绝安装与移除, 文件保持原样
    func testForeignFileIsNeverTouched() throws {
        try Data("occupied".utf8).write(to: URL(fileURLWithPath: CLIInstaller.linkPath))
        XCTAssertEqual(CLIInstaller.state(), .foreignFile)
        if case .success = CLIInstaller.install() {
            XCTFail("install must refuse a foreign file")
        }
        if case .success = CLIInstaller.uninstall() {
            XCTFail("uninstall must refuse a foreign file")
        }
        XCTAssertEqual(
            try String(contentsOf: URL(fileURLWithPath: CLIInstaller.linkPath), encoding: .utf8),
            "occupied"
        )
    }
}
