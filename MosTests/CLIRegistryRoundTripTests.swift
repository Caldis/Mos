import XCTest
@testable import Mos_Debug

/// 离线存储的写→读往返与校验拒绝.
/// 操作真实 UserDefaults.standard, setUp/tearDown 快照恢复 (沿用 OptionsScrollDefaultsTests 模式).
final class CLIRegistryRoundTripTests: XCTestCase {

    private var snapshot: [String: Any] = [:]
    private var store: CLIOfflineStore!

    /// 全部会被触碰的 UserDefaults 键
    private static let touchedKeys: [String] = [
        OptionItem.General.OptionsExist,
        OptionItem.General.HideStatusItem,
        OptionItem.Update.CheckOnAppStart,
        OptionItem.Update.IncludingBetaVersion,
        OptionItem.Scroll.Smooth, OptionItem.Scroll.Reverse,
        OptionItem.Scroll.ReverseVertical, OptionItem.Scroll.ReverseHorizontal,
        OptionItem.Scroll.Dash, OptionItem.Scroll.Toggle, OptionItem.Scroll.Block,
        OptionItem.Scroll.Step, OptionItem.Scroll.Speed, OptionItem.Scroll.Duration,
        OptionItem.Scroll.DeadZone, OptionItem.Scroll.SmoothSimTrackpad,
        OptionItem.Scroll.SmoothVertical, OptionItem.Scroll.SmoothHorizontal,
        OptionItem.Button.Bindings,
        OptionItem.Application.Allowlist, OptionItem.Application.Applications,
    ]

    override func setUp() {
        super.setUp()
        snapshot = [:]
        for key in Self.touchedKeys {
            snapshot[key] = UserDefaults.standard.object(forKey: key)
        }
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

    private func setting(_ keyPath: String) -> CLISetting {
        guard let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
            XCTFail("missing registry entry for \(keyPath)")
            fatalError()
        }
        return setting
    }

    /// 每个可离线写入的全局条目: 写非默认值 → 读回一致
    func testWriteReadRoundTripForEveryOfflineSetting() {
        let fresh = Options()
        for entry in CLIOptionRegistry.globalSettings {
            guard let storage = entry.storage else { continue }
            switch storage {
            case .loginItem:
                // 不在测试中触碰系统登录项; 仅验证读取返回 Bool
                XCTAssertTrue(store.readValue(for: entry) is Bool, "\(entry.keyPath): read should return Bool")
            case .bool:
                let defaultValue = CLIOptionRegistry.defaultValue(for: entry, fresh: fresh) as? Bool ?? false
                XCTAssertNil(store.writeValue(!defaultValue, for: entry), "\(entry.keyPath): write failed")
                XCTAssertEqual(store.readValue(for: entry) as? Bool, !defaultValue, "\(entry.keyPath): round trip mismatch")
            case .double:
                let target = entry.range.map { ($0.lowerBound + $0.upperBound) / 2 } ?? 2.5
                XCTAssertNil(store.writeValue(target, for: entry), "\(entry.keyPath): write failed")
                XCTAssertEqual(store.readValue(for: entry) as? Double, target, "\(entry.keyPath): round trip mismatch")
            case .hotkey:
                let hotkey: [String: Any] = ["type": "mouse", "code": 3]
                XCTAssertNil(store.writeValue(hotkey, for: entry), "\(entry.keyPath): write failed")
                let read = store.readValue(for: entry) as? [String: Any]
                XCTAssertEqual(read?["type"] as? String, "mouse", "\(entry.keyPath): round trip mismatch")
                XCTAssertEqual((read?["code"] as? NSNumber)?.intValue, 3, "\(entry.keyPath): round trip mismatch")
                // null 清除
                XCTAssertNil(store.writeValue(NSNull(), for: entry))
                XCTAssertTrue(store.readValue(for: entry) is NSNull, "\(entry.keyPath): null should clear the hotkey")
            case .buttonBindings:
                XCTAssertNil(store.writeValue([Any](), for: entry), "\(entry.keyPath): write failed")
                XCTAssertEqual((store.readValue(for: entry) as? [Any])?.count, 0, "\(entry.keyPath): round trip mismatch")
            case .applications:
                XCTFail("collection entries must not appear in globalSettings")
            }
        }
    }

    func testPinchActionRoundTripsThroughButtonBindings() throws {
        let entry = setting("buttons.binding")
        let trigger = RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil)
        let binding = ButtonBinding(triggerEvent: trigger, systemShortcutName: "mosScrollPinch", isEnabled: true)
        let encoded = try JSONEncoder().encode([binding])
        let json = try JSONSerialization.jsonObject(with: encoded)
        let canonical = try CLIOptionRegistry.validate(jsonValue: json, for: entry).get()
        XCTAssertNil(store.writeValue(canonical, for: entry))

        let saved = try JSONSerialization.data(withJSONObject: store.readValue(for: entry))
        let restored = try XCTUnwrap(JSONDecoder().decode([ButtonBinding].self, from: saved).first)
        XCTAssertEqual(restored.id, binding.id)
        XCTAssertEqual(restored.triggerEvent, trigger)
        XCTAssertTrue(restored.isEnabled)
        guard case .mosScroll(role: .pinch)? = ShortcutExecutor.shared.resolveAction(
            named: restored.systemShortcutName, binding: restored
        ) else {
            return XCTFail("Expected the restored binding to resolve as pinch")
        }
    }

    /// bindings 写入保留既有 blob 中的未知元素 (未来版本数据不丢)
    func testBindingsWritePreservesUnknownElements() {
        let unknownElement: [String: Any] = ["futureField": "keep-me", "id": "F0000000-0000-0000-0000-000000000000"]
        let blob = try! JSONSerialization.data(withJSONObject: [unknownElement])
        UserDefaults.standard.set(blob, forKey: OptionItem.Button.Bindings)

        let entry = setting("buttons.binding")
        XCTAssertNil(store.writeValue([Any](), for: entry))

        let written = UserDefaults.standard.object(forKey: OptionItem.Button.Bindings) as? Data
        let array = try! JSONSerialization.jsonObject(with: written!) as! [[String: Any]]
        XCTAssertEqual(array.count, 1, "unknown element should survive a CLI bindings write")
        XCTAssertEqual(array.first?["futureField"] as? String, "keep-me")
    }

    /// 全新域播种: sentinel + 容器默认值 (而非 bool 缺键的 false 语义)
    func testSeedingWritesContainerDefaultsAndSentinel() {
        for key in Self.touchedKeys { UserDefaults.standard.removeObject(forKey: key) }
        XCTAssertFalse(store.isSeeded)

        store.seedIfNeeded()

        XCTAssertTrue(store.isSeeded, "seeding must set the optionsExist sentinel so a later app launch does not re-seed over CLI writes")
        // smooth 容器默认 true (若误用 bool 缺键语义会得到 false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: OptionItem.Scroll.Smooth) as? Bool, true)
        XCTAssertEqual(UserDefaults.standard.object(forKey: OptionItem.Scroll.Speed) as? Double, OPTIONS_SCROLL_DEFAULT().speed)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: OptionItem.Scroll.Dash) as? Data, "hotkey defaults must be seeded")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: OptionItem.Button.Bindings) as? Data)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: OptionItem.Application.Applications) as? Data)

        // 播种后写增量, sentinel 仍在 → app 首启不会再播种覆盖
        XCTAssertNil(store.writeValue(3.3, for: setting("scroll.speed")))
        XCTAssertTrue(store.isSeeded)
        XCTAssertEqual(store.readValue(for: setting("scroll.speed")) as? Double, 3.3)
    }

    /// 校验拒绝: 类型/范围/null/坏 JSON
    func testValidationRejections() {
        // 范围
        if case .success = CLIOptionRegistry.validate(CLIValue.parse("99"), for: setting("scroll.speed")) {
            XCTFail("out-of-range double must be rejected")
        }
        // 类型
        if case .success = CLIOptionRegistry.validate(CLIValue.parse("2.5"), for: setting("scroll.smooth")) {
            XCTFail("number for a bool key must be rejected")
        }
        // null 于不可空键
        if case .success = CLIOptionRegistry.validate(CLIValue.parse("null"), for: setting("scroll.speed")) {
            XCTFail("null for a non-nullable key must be rejected")
        }
        // 坏 JSON
        if case .success = CLIOptionRegistry.validate(CLIValue.parse("{broken"), for: setting("scroll.dash")) {
            XCTFail("malformed JSON must be rejected")
        }
        // hotkey 非法 type
        if case .success = CLIOptionRegistry.validate(CLIValue.parse("{\"type\":\"pedal\",\"code\":1}"), for: setting("scroll.dash")) {
            XCTFail("invalid hotkey type must be rejected")
        }
        // 合法值通过
        if case .failure = CLIOptionRegistry.validate(CLIValue.parse("true"), for: setting("scroll.smooth")) {
            XCTFail("valid bool must pass")
        }
        if case .failure = CLIOptionRegistry.validate(CLIValue.parse("{\"type\":\"keyboard\",\"code\":58}"), for: setting("scroll.dash")) {
            XCTFail("valid hotkey must pass")
        }
    }
}
