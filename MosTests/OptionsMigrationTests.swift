import XCTest
@testable import Mos_Debug

final class OptionsMigrationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "MosTests.OptionsMigration.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeBindingDict(id: String = "11111111-1111-1111-1111-111111111111", action: String = "copy") -> [String: Any] {
        return [
            "id": id,
            "triggerEvent": [
                "type": "mouse",
                "code": 3,
                "modifiers": 0,
                "deviceFilter": NSNull(),
            ],
            "systemShortcutName": action,
            "isEnabled": true,
            "createdAt": 0,
        ]
    }

    func testFreshInstallReportsNotMigratedAndWritesVersionOnSeed() {
        XCTAssertNil(OptionsMigrator.storedVersion(in: defaults))
        let report = OptionsMigrator.migrateIfNeeded(defaults: defaults)
        XCTAssertFalse(report.migrated)
        XCTAssertFalse(report.preservedFutureVersion)

        let store = CLIOfflineStore(defaults: defaults, domain: suiteName)
        store.seedIfNeeded()
        XCTAssertEqual(OptionsMigrator.storedVersion(in: defaults), OptionsSchemaVersion.current)
    }

    func testV1ToV2MigrationMapsLegacyFieldsBacksUpAndDeduplicates() throws {
        defaults.set("optionsExist", forKey: OptionItem.General.OptionsExist)

        let v1Apps: [[String: Any]] = [
            // Legacy inherit=true, buttons=nil
            [
                "path": "/Applications/Safari.app",
                "displayName": "Safari",
                "inherit": true,
            ],
            // Duplicate path (older) — should be superseded by later entry
            [
                "path": "/Applications/Terminal.app",
                "displayName": "Old Terminal",
                "inherit": true,
            ],
            // Duplicate path (newer) with inherit=false and buttons=[]
            [
                "path": "/Applications/Terminal.app",
                "displayName": "Terminal",
                "inherit": false,
                "buttons": ["binding": [Any]()],
            ],
            // Legacy app with non-empty buttons + unknown future binding
            [
                "path": "/Applications/Photoshop.app",
                "displayName": "Photoshop",
                "inherit": true,
                "buttons": [
                    "binding": [
                        makeBindingDict(id: "22222222-2222-2222-2222-222222222222", action: "paste"),
                        ["id": "99999999-9999-9999-9999-999999999999", "futureAction": ["cmd": "x"]],
                    ],
                ],
            ],
            // Unknown/corrupt future application entry
            [
                "path": 12345,
                "futureAppSchema": true,
            ],
        ]

        let rawData = try JSONSerialization.data(withJSONObject: v1Apps)
        defaults.set(rawData, forKey: OptionItem.Application.Applications)

        let report = OptionsMigrator.migrateIfNeeded(defaults: defaults)
        XCTAssertTrue(report.migrated)
        XCTAssertEqual(report.fromVersion, 1)
        XCTAssertEqual(report.toVersion, 2)
        XCTAssertTrue(report.backedUpLegacyApplications)
        XCTAssertEqual(report.deduplicatedPaths, ["/Applications/Terminal.app"])
        XCTAssertFalse(report.preservedFutureVersion)
        XCTAssertEqual(defaults.integer(forKey: OptionItem.General.SchemaVersion), 2)
        XCTAssertEqual(defaults.data(forKey: OptionItem.Application.LegacyV1Backup), rawData)

        let upgradedData = try XCTUnwrap(defaults.data(forKey: OptionItem.Application.Applications))
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: upgradedData)
        XCTAssertEqual(decoded.applications.count, 3)
        XCTAssertEqual(decoded.unknownElements.count, 1, "future/corrupt app entry must be preserved")

        let safari = try XCTUnwrap(decoded.applications.first { $0.path == "/Applications/Safari.app" })
        XCTAssertEqual(safari.scrollMode, .inherit)
        XCTAssertTrue(safari.includedInScrollAllowlist)
        XCTAssertEqual(safari.buttonMode, .inherit)
        XCTAssertEqual(safari.schemaVersion, 2)

        let terminal = try XCTUnwrap(decoded.applications.first { $0.path == "/Applications/Terminal.app" })
        XCTAssertEqual(terminal.displayName, "Terminal")
        XCTAssertEqual(terminal.scrollMode, .custom)
        XCTAssertTrue(terminal.includedInScrollAllowlist)
        XCTAssertEqual(terminal.buttonMode, .disabled)

        let photoshop = try XCTUnwrap(decoded.applications.first { $0.path == "/Applications/Photoshop.app" })
        XCTAssertEqual(photoshop.scrollMode, .inherit)
        XCTAssertEqual(photoshop.buttonMode, .custom)
        XCTAssertEqual(photoshop.buttons.binding.count, 1)
        XCTAssertEqual(photoshop.buttons.binding.first?.systemShortcutName, "paste")
        XCTAssertEqual(photoshop.preservedUnknownButtonBindings.count, 1)

        // Idempotence: second migration is a no-op and preserves the original backup
        let secondReport = OptionsMigrator.migrateIfNeeded(defaults: defaults)
        XCTAssertFalse(secondReport.migrated)
        XCTAssertFalse(secondReport.backedUpLegacyApplications)
        XCTAssertEqual(defaults.data(forKey: OptionItem.Application.LegacyV1Backup), rawData)
    }

    func testDowngradeSafetyPreservesNewerSchemaVersionAndData() throws {
        defaults.set("optionsExist", forKey: OptionItem.General.OptionsExist)
        defaults.set(99, forKey: OptionItem.General.SchemaVersion)
        let futureBlob = try JSONSerialization.data(withJSONObject: [["futureOnly": true]])
        defaults.set(futureBlob, forKey: OptionItem.Application.Applications)

        let report = OptionsMigrator.migrateIfNeeded(defaults: defaults)
        XCTAssertFalse(report.migrated)
        XCTAssertTrue(report.preservedFutureVersion)
        XCTAssertEqual(report.fromVersion, 99)
        XCTAssertEqual(report.toVersion, 99)
        XCTAssertEqual(defaults.integer(forKey: OptionItem.General.SchemaVersion), 99)
        XCTAssertEqual(defaults.data(forKey: OptionItem.Application.Applications), futureBlob)

        // Writing current version must not downgrade 99 -> 2
        OptionsMigrator.writeCurrentVersionIfNotDowngrading(to: defaults)
        XCTAssertEqual(defaults.integer(forKey: OptionItem.General.SchemaVersion), 99)
    }

    func testOfflineCLIMutationMigratesAndBacksUpV1AndAbortsOnCorruptBlob() throws {
        // 1. V1 store with legacy applications -> offline store migrates & backs up before mutation
        defaults.set("optionsExist", forKey: OptionItem.General.OptionsExist)
        let v1Apps: [[String: Any]] = [
            ["path": "/Applications/Safari.app", "inherit": false],
        ]
        let v1Data = try JSONSerialization.data(withJSONObject: v1Apps)
        defaults.set(v1Data, forKey: OptionItem.Application.Applications)

        let store = CLIOfflineStore(defaults: defaults, domain: suiteName)
        let loaded = store.readApplicationsForMutation()
        guard case let .success(entries) = loaded else {
            return XCTFail("Expected offline mutation read to succeed after v1->v2 migration")
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(defaults.data(forKey: OptionItem.Application.LegacyV1Backup), v1Data)
        XCTAssertEqual(defaults.integer(forKey: OptionItem.General.SchemaVersion), OptionsSchemaVersion.current)

        // 2. Corrupt non-array applications blob -> migration fails and offline mutation aborts
        let corruptSuite = "com.caldis.Mos.OptionsMigrationCorrupt.\(UUID().uuidString)"
        let corruptDefaults = UserDefaults(suiteName: corruptSuite)!
        defer { corruptDefaults.removePersistentDomain(forName: corruptSuite) }
        corruptDefaults.set("optionsExist", forKey: OptionItem.General.OptionsExist)
        let corruptData = Data("{\"not\": \"an array\"}".utf8)
        corruptDefaults.set(corruptData, forKey: OptionItem.Application.Applications)

        let failReport = OptionsMigrator.migrateIfNeeded(defaults: corruptDefaults)
        XCTAssertTrue(failReport.failed)
        XCTAssertFalse(failReport.migrated)
        XCTAssertEqual(corruptDefaults.object(forKey: OptionItem.General.SchemaVersion) as? Int, nil)

        let corruptStore = CLIOfflineStore(defaults: corruptDefaults, domain: corruptSuite)
        if case .success = corruptStore.readApplicationsForMutation() {
            XCTFail("Corrupt applications blob must abort offline mutation instead of returning empty array")
        }
        XCTAssertEqual(corruptDefaults.data(forKey: OptionItem.Application.Applications), corruptData)
    }
}
