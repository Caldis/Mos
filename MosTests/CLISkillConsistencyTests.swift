import XCTest
@testable import Mos_Debug

/// skill 三副本一致性 + "skill 只引用 help, 不复制命令表" 的机械守卫.
final class CLISkillConsistencyTests: XCTestCase {

    /// 仓库根 (相对本测试文件定位)
    private static let repoRoot = URL(fileURLWithPath: #file)
        .deletingLastPathComponent()  // MosTests/
        .deletingLastPathComponent()  // repo root

    private static let skillPaths = [
        "Mos/CLI/Skill/SKILL.md",       // canonical (随 app 资源分发)
        ".agents/skills/mos-cli/SKILL.md",
        ".claude/skills/mos-cli/SKILL.md",
    ]

    private func skillContents() throws -> [(path: String, data: Data)] {
        return try Self.skillPaths.map { relative in
            let url = Self.repoRoot.appendingPathComponent(relative)
            return (relative, try Data(contentsOf: url))
        }
    }

    /// 三份副本字节级一致 (canonical: Mos/CLI/Skill/SKILL.md)
    func testSkillCopiesAreByteIdentical() throws {
        let contents = try skillContents()
        for copy in contents.dropFirst() {
            XCTAssertEqual(
                copy.data, contents[0].data,
                "\(copy.path) differs from \(contents[0].path). Edit the canonical file and re-copy: cp Mos/CLI/Skill/SKILL.md \(copy.path)"
            )
        }
    }

    /// app 资源里打包的 skill 与仓库 canonical 一致 (skill install 的分发源)
    func testBundledSkillMatchesCanonical() throws {
        let canonical = try String(contentsOf: Self.repoRoot.appendingPathComponent(Self.skillPaths[0]), encoding: .utf8)
        guard let bundled = CLISkillCommand.bundledSkillText() else {
            XCTFail("SKILL.md is not bundled into the app resources — check the synchronized group / resources phase")
            return
        }
        XCTAssertEqual(bundled, canonical)
    }

    /// skill 不得复制任何具体 setting key (help 是单一信源, skill 仅引用)
    func testSkillContainsNoSettingKeyPaths() throws {
        let text = try String(contentsOf: Self.repoRoot.appendingPathComponent(Self.skillPaths[0]), encoding: .utf8)
        for setting in CLIOptionRegistry.globalSettings + CLIOptionRegistry.perAppOnlySettings {
            XCTAssertFalse(
                text.contains(setting.keyPath),
                "SKILL.md must not list concrete setting keys (found \"\(setting.keyPath)\") — the CLI help is the single source of truth; point to 'mos help settings' instead."
            )
        }
        // skill 必须指向 help 作为发现机制
        XCTAssertTrue(text.contains("mos --help") || text.contains("mos help"), "SKILL.md must reference the CLI help for discovery")
        XCTAssertTrue(text.contains("schema"), "SKILL.md should mention 'mos schema --json' for machine-readable discovery")
    }
}
