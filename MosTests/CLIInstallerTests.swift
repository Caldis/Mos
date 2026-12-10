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

    /// 手动安装命令包含当前可执行路径与目标 symlink 路径
    func testManualInstallCommandIncludesExecutableAndLink() {
        let cmd = CLIInstaller.manualInstallCommand
        XCTAssertTrue(cmd.contains(fakeExecutable.path))
        XCTAssertTrue(cmd.contains(CLIInstaller.linkPath))
        XCTAssertTrue(cmd.contains("ln -sfn"))
    }

    /// 全部智能体技能目标: 安装 → inSync → 篡改触发 outOfSync → 重新安装恢复 → 卸载清理
    func testAgentSkillInstallUpdateUninstallLifecycle() throws {
        let originalHome = CLISkillCommand.homeDirectoryProvider
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        CLISkillCommand.homeDirectoryProvider = { fakeHome }
        defer { CLISkillCommand.homeDirectoryProvider = originalHome }

        for target in CLISkillCommand.AgentTarget.allCases {
            XCTAssertEqual(CLISkillCommand.installedState(for: target), .notInstalled, "\(target)")

            let installResult = CLISkillCommand.install(for: target)
            if case let .failure(error) = installResult {
                XCTFail("install failed for \(target): \(error)")
            }
            XCTAssertEqual(CLISkillCommand.installedState(for: target), .inSync, "\(target)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.skillFileURL(homeDirectory: fakeHome).path))

            // 模拟旧版本 skill
            try Data("outdated".utf8).write(to: target.skillFileURL(homeDirectory: fakeHome))
            XCTAssertEqual(CLISkillCommand.installedState(for: target), .outOfSync, "\(target)")

            // 更新恢复同步
            if case let .failure(error) = CLISkillCommand.install(for: target) {
                XCTFail("update failed for \(target): \(error)")
            }
            XCTAssertEqual(CLISkillCommand.installedState(for: target), .inSync, "\(target)")

            // 卸载并清理空目录
            if case let .failure(error) = CLISkillCommand.uninstall(for: target) {
                XCTFail("uninstall failed for \(target): \(error)")
            }
            XCTAssertEqual(CLISkillCommand.installedState(for: target), .notInstalled, "\(target)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.directoryURL(homeDirectory: fakeHome).path))
        }
    }

    /// 仅检测本地目录/应用/二进制存在性, 返回已安装的智能体子集
    func testDetectedTargetsReflectsLocalPresence() throws {
        let originalHome = CLISkillCommand.homeDirectoryProvider
        let originalApps = CLISkillCommand.applicationsDirectoryProvider
        let originalBins = CLISkillCommand.binarySearchDirectoriesProvider

        let fakeHome = tempDir.appendingPathComponent("detect-home", isDirectory: true)
        let fakeApps = tempDir.appendingPathComponent("detect-apps", isDirectory: true)
        let fakeBin = tempDir.appendingPathComponent("detect-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)

        CLISkillCommand.homeDirectoryProvider = { fakeHome }
        CLISkillCommand.applicationsDirectoryProvider = { fakeApps }
        CLISkillCommand.binarySearchDirectoriesProvider = { [fakeBin] }
        defer {
            CLISkillCommand.homeDirectoryProvider = originalHome
            CLISkillCommand.applicationsDirectoryProvider = originalApps
            CLISkillCommand.binarySearchDirectoriesProvider = originalBins
        }

        XCTAssertEqual(CLISkillCommand.detectedTargets(), [])

        // 模拟 ~/.claude 与 /Applications/Antigravity.app 存在
        try FileManager.default.createDirectory(
            at: fakeHome.appendingPathComponent(".claude", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: fakeApps.appendingPathComponent("Antigravity.app", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(CLISkillCommand.detectedTargets(), [.claudeCode, .antigravity])
    }
}
