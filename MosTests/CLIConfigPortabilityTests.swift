import XCTest
@testable import Mos_Debug

/// config export/import: 幂等、未知字段穿透、merge/replace、播种防覆写、严格拒绝.
/// 操作真实 UserDefaults.standard, setUp/tearDown 快照恢复.
final class CLIConfigPortabilityTests: XCTestCase {

    private var snapshot: [String: Any] = [:]
    private var store: CLIOfflineStore!

    private static let touchedKeys: [String] = [
        OptionItem.General.OptionsExist, OptionItem.General.SchemaVersion, OptionItem.General.HideStatusItem,
        OptionItem.Update.CheckOnAppStart, OptionItem.Update.IncludingBetaVersion,
        OptionItem.Scroll.Smooth, OptionItem.Scroll.Reverse,
        OptionItem.Scroll.ReverseVertical, OptionItem.Scroll.ReverseHorizontal,
        OptionItem.Scroll.Dash, OptionItem.Scroll.Toggle, OptionItem.Scroll.Block,
        OptionItem.Scroll.Step, OptionItem.Scroll.Speed, OptionItem.Scroll.Duration,
        OptionItem.Scroll.DeadZone, OptionItem.Scroll.SmoothSimTrackpad,
        OptionItem.Scroll.SmoothVertical, OptionItem.Scroll.SmoothHorizontal,
        OptionItem.Button.Bindings,
        OptionItem.Application.Allowlist, OptionItem.Application.Applications,
        OptionItem.Application.LegacyV1Backup,
    ] + ScrollSceneID.allCases.map(\.preferenceKey)

    override func setUp() {
        super.setUp()
        snapshot = [:]
        for key in Self.touchedKeys { snapshot[key] = UserDefaults.standard.object(forKey: key) }
        store = CLIOfflineStore(defaults: .standard, domain: CLIOfflineStore.compiledDomain)
    }

    override func tearDown() {
        for key in Self.touchedKeys {
            if let value = snapshot[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    /// 全新域: 播种 → 导出 → 改值 → 导入 → 值还原 (导入导出互逆)
    func testExportImportIdempotence() {
        for key in Self.touchedKeys { UserDefaults.standard.removeObject(forKey: key) }
        store.seedIfNeeded()

        let speed = CLIOptionRegistry.globalSetting(named: "scroll.speed")!
        let mirror = CLIOptionRegistry.globalSetting(named: "scenes.iPhoneMirroring")!
        XCTAssertNil(store.writeValue(false, for: mirror))
        XCTAssertNil(store.writeValue(3.5, for: speed))
        let document = CLIConfigDocument.build(from: store)
        XCTAssertEqual(document["version"] as? Int, CLIConfigDocument.version)
        XCTAssertEqual((document["settings"] as? [String: Any])?["scroll.speed"] as? Double, 3.5)

        // 改值后 merge 导入应还原
        XCTAssertNil(store.writeValue(9.9, for: speed))
        XCTAssertNil(store.writeValue(true, for: mirror))
        guard case let .success(validated) = CLIConfigDocument.validate(document, lenient: false) else {
            XCTFail("exported document must validate")
            return
        }
        for (setting, canonical) in validated.assignments where setting.keyPath != "general.autoLaunch" {
            XCTAssertNil(store.writeValue(canonical, for: setting), "\(setting.keyPath): import write failed")
        }
        XCTAssertEqual(store.readValue(for: speed) as? Double, 3.5, "import must restore the exported value")
        XCTAssertEqual(store.readValue(for: mirror) as? Bool, false)
    }

    /// 导出包含未知 binding 元素; --replace 导入逐字写回 (未来版本数据穿透保留)
    func testUnknownBindingElementsSurviveExportImport() {
        store.seedIfNeeded()
        let unknownElement: [String: Any] = ["futureField": "keep-me"]
        let blob = try! JSONSerialization.data(withJSONObject: [unknownElement])
        UserDefaults.standard.set(blob, forKey: OptionItem.Button.Bindings)

        let document = CLIConfigDocument.build(from: store)
        let exportedBindings = (document["settings"] as? [String: Any])?["buttons.binding"] as? [[String: Any]]
        XCTAssertEqual(exportedBindings?.first?["futureField"] as? String, "keep-me", "export must carry unknown elements verbatim")

        // 清掉 → replace 语义写回 (writeRawButtonBindings 即 import 的落盘路径)
        UserDefaults.standard.removeObject(forKey: OptionItem.Button.Bindings)
        XCTAssertNil(store.writeRawButtonBindings(exportedBindings ?? []))
        let written = UserDefaults.standard.object(forKey: OptionItem.Button.Bindings) as? Data
        let array = try! JSONSerialization.jsonObject(with: written!) as! [[String: Any]]
        XCTAssertEqual(array.first?["futureField"] as? String, "keep-me", "import must write unknown elements back")
    }

    /// 校验拒绝: 版本缺失/未知键 strict vs lenient/坏 applications
    func testStrictValidation() {
        // 版本缺失
        if case .success = CLIConfigDocument.validate(["settings": [String: Any]()], lenient: false) {
            XCTFail("missing version must be rejected")
        }
        // 未知键: strict 拒绝, lenient 警告跳过
        let unknownKeyDocument: [String: Any] = ["version": 1, "settings": ["no.such.key": true]]
        if case .success = CLIConfigDocument.validate(unknownKeyDocument, lenient: false) {
            XCTFail("unknown key must be rejected in strict mode")
        }
        guard case let .success(lenientResult) = CLIConfigDocument.validate(unknownKeyDocument, lenient: true) else {
            XCTFail("lenient mode must accept and warn")
            return
        }
        XCTAssertEqual(lenientResult.warnings.count, 1)
        // 结构非法的 applications
        let badApplications: [String: Any] = ["version": 1, "applications": [["path": 123]]]
        if case .success = CLIConfigDocument.validate(badApplications, lenient: false) {
            XCTFail("applications the app would reject must be rejected")
        }
        // 空 path
        let emptyPath: [String: Any] = ["version": 1, "applications": [["inherit": true]]]
        if case .success = CLIConfigDocument.validate(emptyPath, lenient: false) {
            XCTFail("application entries without a path must be rejected")
        }
        // 越界设置值
        let outOfRange: [String: Any] = ["version": 1, "settings": ["scroll.speed": 999]]
        if case .success = CLIConfigDocument.validate(outOfRange, lenient: false) {
            XCTFail("out-of-range values must be rejected")
        }
    }

    /// replace 语义: 文档未携带的设置回落默认值
    func testReplaceFillsDefaults() {
        let sparse: [String: Any] = ["version": 1, "settings": ["scroll.speed": 3.0]]
        guard case let .success(validated) = CLIConfigDocument.validate(sparse, lenient: false) else {
            XCTFail("sparse document must validate")
            return
        }
        let filled = CLIConfigDocument.fillingDefaults(validated.assignments)
        for id in ScrollSceneID.allCases {
            XCTAssertEqual(filled.first { $0.setting.keyPath == id.preferenceKey }?.canonical as? Bool, true)
        }
        let filledKeyPaths = Set(filled.map { $0.setting.keyPath })
        for setting in CLIOptionRegistry.globalSettings where setting.keyPath != "buttons.binding" {
            XCTAssertTrue(filledKeyPaths.contains(setting.keyPath), "replace must fill \(setting.keyPath) with its default")
        }
        let speed = filled.first { $0.setting.keyPath == "scroll.speed" }
        XCTAssertEqual(speed?.canonical as? Double, 3.0, "document values win over defaults")
    }

    /// applications merge: 按 path upsert, 不动未提及的条目
    func testApplicationsMergeByPath() {
        store.seedIfNeeded()
        let existing: [[String: Any]] = [["path": "/A.app", "inherit": true], ["path": "/B.app", "inherit": true]]
        XCTAssertNil(store.writeApplicationsArray(existing))

        // 模拟 merge: 文档含 /B.app (改) 与 /C.app (增)
        var merged = store.readApplicationsArray()
        let documentApplications: [[String: Any]] = [["path": "/B.app", "inherit": false], ["path": "/C.app", "inherit": true]]
        for entry in documentApplications {
            guard let path = entry["path"] as? String else { continue }
            if let index = merged.firstIndex(where: { $0["path"] as? String == path }) {
                merged[index] = entry
            } else {
                merged.append(entry)
            }
        }
        XCTAssertNil(store.writeApplicationsArray(merged))
        let result = store.readApplicationsArray()
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.first { $0["path"] as? String == "/B.app" }?["scrollMode"] as? String, "custom")
        XCTAssertEqual(result.first { $0["path"] as? String == "/B.app" }?["inherit"] as? Bool, false)
        XCTAssertEqual(result.first { $0["path"] as? String == "/A.app" }?["scrollMode"] as? String, "inherit")
        XCTAssertEqual(result.first { $0["path"] as? String == "/A.app" }?["inherit"] as? Bool, true, "unmentioned entries stay untouched")
    }
}
