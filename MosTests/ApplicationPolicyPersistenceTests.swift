import XCTest
@testable import Mos_Debug

final class ApplicationPolicyPersistenceTests: XCTestCase {

    private func makeBinding(code: UInt16 = 3, action: String = "copy") -> ButtonBinding {
        let trigger = RecordedEvent(type: .mouse, code: code, modifiers: 0, deviceFilter: nil)
        return ButtonBinding(triggerEvent: trigger, systemShortcutName: action, isEnabled: true)
    }

    // MARK: - Copy-on-Fork Reference Isolation

    func testApplicationInitClonesGlobalScrollAndButtonsContainers() {
        let originalSpeed = Options.shared.scroll.speed
        let originalBindings = Options.shared.buttons.binding
        defer {
            Options.shared.withReadingLockForTests {
                Options.shared.scroll.speed = originalSpeed
                Options.shared.buttons.binding = originalBindings
            }
        }

        Options.shared.withReadingLockForTests {
            Options.shared.scroll.speed = 4.2
            Options.shared.buttons.binding = [makeBinding(code: 3, action: "copy")]
        }

        let app = Application(
            path: "/Applications/IsolationTest.app",
            scroll: Options.shared.scroll,
            buttons: Options.shared.buttons
        )

        XCTAssertFalse(app.scroll === Options.shared.scroll, "Application.scroll must not alias Options.shared.scroll")
        XCTAssertFalse(app.buttons === Options.shared.buttons, "Application.buttons must not alias Options.shared.buttons")
        XCTAssertEqual(app.scroll.speed, 4.2, accuracy: 1e-9)
        XCTAssertEqual(app.buttons.binding.count, 1)

        // Mutating per-app containers must leave global containers untouched
        app.scroll.speed = 1.5
        app.buttons.binding = [makeBinding(code: 4, action: "paste")]

        XCTAssertEqual(Options.shared.scroll.speed, 4.2, accuracy: 1e-9)
        XCTAssertEqual(Options.shared.buttons.binding.first?.systemShortcutName, "copy")
    }

    func testPerAppContainerMutationRoutesMarkChangedToApplicationGroup() {
        let options = Options()
        var received: [OptionsGroup] = []
        options.observe([.scroll, .buttons, .application]) { received.append($0) }

        let app = Application(
            path: "/Applications/RoutingTest.app",
            scroll: options.scroll,
            buttons: options.buttons
        )
        options.markChanged(scrollContainer: app.scroll)
        options.markChanged(buttonsContainer: app.buttons)
        XCTAssertEqual(received, [.application, .application])
    }

    // MARK: - Independent Scroll & Button Modes + Draft Preservation (Plan B)

    func testScrollAndButtonModesAreIndependentAndPreserveDrafts() throws {
        let app = Application(path: "/Applications/Photoshop.app")
        app.scroll.smooth = false
        app.scroll.speed = 6.0
        app.buttons.binding = [makeBinding(code: 3, action: "copy"), makeBinding(code: 4, action: "paste")]

        // Enable custom buttons while keeping scroll inherited
        app.buttonMode = .custom
        XCTAssertEqual(app.scrollMode, .inherit)
        XCTAssertTrue(app.inherit)
        XCTAssertEqual(app.getButtonBindings().count, 2)

        // Switching buttons to disabled or inherit must preserve the custom binding draft
        app.buttonMode = .disabled
        XCTAssertEqual(app.getButtonBindings().count, 0)
        XCTAssertEqual(app.buttons.binding.count, 2, "disabled mode must keep draft bindings")

        app.buttonMode = .inherit
        XCTAssertEqual(app.buttons.binding.count, 2, "inherit mode must keep draft bindings")

        app.buttonMode = .custom
        XCTAssertEqual(app.getButtonBindings().count, 2)

        // Switching scrollMode must never alter buttonMode or buttons draft
        app.scrollMode = .disabled
        XCTAssertFalse(app.isSmooth(false))
        XCTAssertFalse(app.isReverse())
        XCTAssertEqual(app.buttonMode, .custom)
        XCTAssertEqual(app.buttons.binding.count, 2)

        // Round-trip through JSON preserves both modes, drafts, and legacy inherit mirror
        let data = try JSONEncoder().encode(app)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, OptionsSchemaVersion.current)
        XCTAssertEqual(json["scrollMode"] as? String, "disabled")
        XCTAssertEqual(json["inherit"] as? Bool, false)
        XCTAssertEqual(json["buttonMode"] as? String, "custom")

        let restored = try JSONDecoder().decode(Application.self, from: data)
        XCTAssertEqual(restored.scrollMode, .disabled)
        XCTAssertEqual(restored.scroll.speed, 6.0, accuracy: 1e-9)
        XCTAssertEqual(restored.buttonMode, .custom)
        XCTAssertEqual(restored.buttons.binding.count, 2)
    }

    // MARK: - B5: Scroll Allowlist Membership Isolation

    func testPureButtonEntryDoesNotEnterScrollAllowlistWhenExcluded() {
        let app = Application(
            path: "/System/Applications/Utilities/Terminal.app",
            scrollMode: .inherit,
            includedInScrollAllowlist: false,
            buttonMode: .custom
        )

        // Under allowlist=true: excluded from scrolling
        XCTAssertFalse(app.appliesScroll(allowlistEnabled: true))
        // Under allowlist=false: still inherits normal scrolling
        XCTAssertTrue(app.appliesScroll(allowlistEnabled: false))

        // Explicit scrollMode == .disabled disables scrolling regardless of allowlist
        app.includedInScrollAllowlist = true
        app.scrollMode = .disabled
        XCTAssertFalse(app.appliesScroll(allowlistEnabled: true))
        XCTAssertFalse(app.appliesScroll(allowlistEnabled: false))
    }

    // MARK: - Layered Fault Tolerance & Order Preservation

    func testSingleUnknownBindingInsideAppPreservesValidBindingsAndOrder() throws {
        let appJSON: [String: Any] = [
            "schemaVersion": 2,
            "path": "/Applications/MixedBindings.app",
            "scrollMode": "inherit",
            "buttonMode": "custom",
            "buttons": [
                "binding": [
                    ["id": "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "futureUnknown": "first"],
                    [
                        "id": "11111111-1111-1111-1111-111111111111",
                        "triggerEvent": ["type": "mouse", "code": 3, "modifiers": 0, "deviceFilter": NSNull()],
                        "systemShortcutName": "copy",
                        "isEnabled": true,
                        "createdAt": 0,
                    ],
                    ["id": "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", "futureUnknown": "last"],
                ],
            ],
        ]
        let inputData = try JSONSerialization.data(withJSONObject: [appJSON])
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: inputData)
        XCTAssertEqual(decoded.applications.count, 1)
        XCTAssertEqual(decoded.unknownElements.count, 0)

        let app = try XCTUnwrap(decoded.applications.first)
        XCTAssertEqual(app.buttons.binding.count, 1)
        XCTAssertEqual(app.preservedUnknownButtonBindings.count, 2)

        // Re-encode and verify unknowns remain at their original relative indices (0 and 2)
        let reencoded = try OptionsCodec.encodeApplications(decoded.applications, mergingUnknowns: decoded.unknownElements)
        let reencodedArray = try XCTUnwrap(try JSONSerialization.jsonObject(with: reencoded) as? [[String: Any]])
        let rawButtons = try XCTUnwrap(reencodedArray.first?["buttons"] as? [String: Any])
        let rawBindings = try XCTUnwrap(rawButtons["binding"] as? [[String: Any]])
        XCTAssertEqual(rawBindings.count, 3)
        XCTAssertEqual(rawBindings[0]["futureUnknown"] as? String, "first")
        XCTAssertEqual(rawBindings[1]["systemShortcutName"] as? String, "copy")
        XCTAssertEqual(rawBindings[2]["futureUnknown"] as? String, "last")
    }

    func testEnhanceArrayEnforcesUniquePathOnAppendAndInit() {
        let list = EnhanceArray<Application>(
            withArray: [
                Application(path: "/Applications/A.app", scrollMode: .inherit),
                Application(path: "/Applications/A.app", scrollMode: .custom),
            ],
            matchKey: "path",
            keyExtractor: { $0.path },
            uniqueKey: true
        )
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.get(by: "/Applications/A.app")?.scrollMode, .custom)

        list.append(Application(path: "/Applications/A.app", scrollMode: .disabled))
        XCTAssertEqual(list.count, 1, "append with duplicate path must upsert instead of duplicating")
        XCTAssertEqual(list.get(by: "/Applications/A.app")?.scrollMode, .disabled)
    }

    func testBatchUpdateCoalescesObserverNotifications() {
        let options = Options()
        var notifications: [OptionsGroup] = []
        options.observe([.application, .scroll]) { notifications.append($0) }

        options.performBatchUpdate {
            options.markChanged(.application)
            options.markChanged(.application)
            options.markChanged(.scroll)
            options.markChanged(.application)
        }

        XCTAssertEqual(notifications, [.scroll, .application])
    }

    func testFutureExtraFieldsInApplicationAndButtonsSurviveRoundTrip() throws {
        let appJSON: [String: Any] = [
            "schemaVersion": 3,
            "path": "/Applications/FutureApp.app",
            "scrollMode": "custom",
            "buttonMode": "custom",
            "devicePolicies": ["046D:B034": ["scrollMode": "disabled"]],
            "buttons": [
                "binding": [],
                "perDeviceOverrides": ["046D:B034": []],
            ],
        ]
        let inputData = try JSONSerialization.data(withJSONObject: [appJSON])
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: inputData)
        XCTAssertEqual(decoded.applications.count, 1)

        let app = try XCTUnwrap(decoded.applications.first)
        // Mutate a known field and re-encode -> future fields must remain intact
        app.displayName = "Future App Renamed"
        let reencoded = try OptionsCodec.encodeApplications(decoded.applications, mergingUnknowns: decoded.unknownElements)
        let arr = try XCTUnwrap(try JSONSerialization.jsonObject(with: reencoded) as? [[String: Any]])
        let first = try XCTUnwrap(arr.first)
        XCTAssertEqual(first["schemaVersion"] as? Int, 3)
        XCTAssertEqual(first["displayName"] as? String, "Future App Renamed")
        let devicePolicies = try XCTUnwrap(first["devicePolicies"] as? [String: [String: String]])
        XCTAssertEqual(devicePolicies["046D:B034"]?["scrollMode"], "disabled")
        let buttons = try XCTUnwrap(first["buttons"] as? [String: Any])
        XCTAssertNotNil(buttons["perDeviceOverrides"])
    }
}
