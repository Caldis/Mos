import XCTest
@testable import Mos_Debug

/// P1 (容器纯数据化) 的回归锚点.
///
/// OPTIONS_GENERAL_DEFAULT 的系统副作用 (登录项/状态栏图标) 已外移到
/// GeneralOptionsEffects 的 .general 组观察者. 容器属性赋值只做变更传播,
/// 因此本测试可以在测试进程中安全地实例化并赋值 —— P1 之前 autoLaunch 的
/// willSet 会直接写系统登录项, 这类测试根本无法编写.
///
/// GeneralOptionsEffects.applyAll 本体触碰 NSStatusBar 与 LoginServiceKit,
/// 不适合单元测试; 人工验证路径: 偏好设置中勾选/取消 "隐藏状态栏图标" 与
/// "开机启动", 确认图标即时显隐、系统设置的登录项同步增删.
final class GeneralOptionsEffectsTests: XCTestCase {

    /// 容器 didSet 固定路由到 Options.shared 的 .general 组
    /// (XCTest 下 flushPendingSaves 跳过真实写入, 观察者未注册副作用, 安全)
    func testGeneralContainerMutationRoutesToSharedGeneralGroup() {
        var received: [OptionsGroup] = []
        Options.shared.observe([.general]) { received.append($0) }
        let container = OPTIONS_GENERAL_DEFAULT()
        container.hideStatusItem = true
        container.autoLaunch = true
        XCTAssertEqual(received, [.general, .general])
    }

    /// Regression test for #1028: resolving session login items must skip mounting
    /// stale network volumes (AFP/SMB) and suppress interactive mount dialogs.
    func testLoginServiceKitResolveURLFlagsPreventVolumeMountingAndUserInteraction() {
        let flags = LoginServiceKit.resolveURLFlags
        XCTAssertNotEqual(flags & UInt32(kLSSharedFileListNoUserInteraction), 0)
        XCTAssertNotEqual(flags & UInt32(kLSSharedFileListDoNotMountVolumes), 0)
    }
}
