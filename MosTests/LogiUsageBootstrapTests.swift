import XCTest
@testable import Mos_Debug

final class LogiUsageBootstrapTests: XCTestCase {

    /// Smoke: refreshAll runs without crashing and reads Options without trapping.
    /// Cannot deterministically assert registry content because Options.shared has live state.
    func testRefreshAll_runsWithoutCrash() {
        LogiUsageBootstrap.refreshAll()
        XCTAssertNotNil(LogiCenter.shared)
    }

    /// app 从列表移除后, refreshAll 应推送空集清理其 appScroll 用量 (防注册表残留)
    func testRefreshAllClearsUsageForRemovedApp() {
        let key = "/tmp/MosUsageBootstrapTest.app"
        let code: UInt16 = 1006  // Logi Back 的 MosCode (与 LogiCenterDeviceIntegrationTests 一致)
        let app = Application(path: key)
        app.inherit = false
        app.scroll.dash = ScrollHotkey(type: .mouse, code: code)
        Options.shared.application.applications.append(app)
        defer {
            if Options.shared.application.applications.get(by: key) != nil {
                Options.shared.application.applications.remove(from: key)
            }
            LogiUsageBootstrap.refreshAll()
        }

        LogiUsageBootstrap.refreshAll()
        XCTAssertTrue(LogiCenter.shared.usages(of: code).contains(.appScroll(key: key, role: .dash)),
                      "注册后应能查询到 appScroll 用量")

        Options.shared.application.applications.remove(from: key)
        LogiUsageBootstrap.refreshAll()
        XCTAssertFalse(LogiCenter.shared.usages(of: code).contains(.appScroll(key: key, role: .dash)),
                       "app 移除后用量应被清理")
    }

    /// 分应用按钮自定义策略应静态聚合为 .appButton(key:), 切回 inherit/disabled 或移除 app 后应自动清理,
    /// 且过滤主键 (Left/Right) 与不可解析未来动作.
    func testRefreshAll_tracksPerAppButtonStaticUsageAndFiltersInvalidEntries() {
        let key = "/tmp/MosAppButtonUsageTest.app"
        let validGestureCode: UInt16 = 1000  // Logi Gesture
        let primaryLeftCode: UInt16 = 1003   // Primary Left (must NEVER be requested)
        let unknownActionCode: UInt16 = 1001 // SmartShift button with unknown future action

        let appButtons = OPTIONS_BUTTONS_DEFAULT()
        appButtons.binding = [
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: validGestureCode, modifiers: 0, displayComponents: ["Gesture"], deviceFilter: nil),
                systemShortcutName: "copy",
                isEnabled: true
            ),
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: primaryLeftCode, modifiers: 0, displayComponents: ["Left"], deviceFilter: nil),
                systemShortcutName: "copy",
                isEnabled: true
            ),
            ButtonBinding(
                triggerEvent: RecordedEvent(type: .mouse, code: unknownActionCode, modifiers: 0, displayComponents: ["SmartShift"], deviceFilter: nil),
                systemShortcutName: "futureActionV99",
                isEnabled: true
            ),
        ]

        let app = Application(
            path: key,
            buttons: appButtons,
            buttonMode: .custom
        )
        Options.shared.application.applications.append(app)
        defer {
            if Options.shared.application.applications.get(by: key) != nil {
                Options.shared.application.applications.remove(from: key)
            }
            LogiUsageBootstrap.refreshAll()
        }

        LogiUsageBootstrap.refreshAll()
        XCTAssertTrue(LogiCenter.shared.usages(of: validGestureCode).contains(.appButton(key: key)))
        XCTAssertFalse(LogiCenter.shared.usages(of: primaryLeftCode).contains(.appButton(key: key)),
                       "Primary mouse button codes must never be registered for normal-mode HID++ divert")
        XCTAssertFalse(LogiCenter.shared.usages(of: unknownActionCode).contains(.appButton(key: key)),
                       "Unresolvable future actions must not request hardware divert")

        // Switching buttonMode to .disabled (while keeping draft bindings!) clears .appButton usage
        app.buttonMode = .disabled
        LogiUsageBootstrap.refreshAll()
        XCTAssertFalse(LogiCenter.shared.usages(of: validGestureCode).contains(.appButton(key: key)))

        // Switching back to .custom restores .appButton usage from preserved draft
        app.buttonMode = .custom
        LogiUsageBootstrap.refreshAll()
        XCTAssertTrue(LogiCenter.shared.usages(of: validGestureCode).contains(.appButton(key: key)))

        // Removing the app cleans up .appButton usage
        Options.shared.application.applications.remove(from: key)
        LogiUsageBootstrap.refreshAll()
        XCTAssertFalse(LogiCenter.shared.usages(of: validGestureCode).contains(.appButton(key: key)))
    }
}
