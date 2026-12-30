import XCTest
@testable import Mos_Debug

/// KB 知识库同步守门: 官网 CLI reference 由提交的 schema 快照渲染
/// (web CI 无法运行 mac 二进制), 本测试保证快照与 registry 永不漂移.
///
/// 快照与 CLI `schema --json` 共用 CLIOptionRegistry.schemaPayload() —
/// 生成器与守门是同一条代码路径.
///
/// 刷新快照: scripts/kb/sync-cli-schema.sh
/// (等价于 TEST_RUNNER_MOS_UPDATE_KB_SCHEMA=1 环境下运行本测试)
final class CLIKnowledgeSyncTests: XCTestCase {

    private static let repoRoot = URL(fileURLWithPath: #file)
        .deletingLastPathComponent()  // MosTests/
        .deletingLastPathComponent()  // repo root

    private static let snapshotURL = repoRoot
        .appendingPathComponent("website/lib/kb/cli-schema.json")

    func testCommittedSchemaSnapshotIsFresh() throws {
        let payload = CLIOptionRegistry.schemaPayload()
        let serialized = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .prettyPrinted]
        )
        var canonical = serialized
        canonical.append(Data("\n".utf8))

        if ProcessInfo.processInfo.environment["MOS_UPDATE_KB_SCHEMA"] == "1" {
            try FileManager.default.createDirectory(
                at: Self.snapshotURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try canonical.write(to: Self.snapshotURL)
        }

        let committed = try Data(contentsOf: Self.snapshotURL)
        XCTAssertEqual(
            committed, canonical,
            "KB sync gap: website/lib/kb/cli-schema.json no longer matches CLIOptionRegistry. " +
            "The website's CLI reference is rendered from this snapshot. " +
            "To fix: run scripts/kb/sync-cli-schema.sh and commit the refreshed snapshot " +
            "(and update KB pages if the change is user-visible). " +
            "See .agents/docs/quality-gates.md (知识库同步)."
        )
    }
}
