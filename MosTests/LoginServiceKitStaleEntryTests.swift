import XCTest
@testable import Mos_Debug

/// Regression tests for #981 and #989: stale login items left after moving or migrating
/// Mos.app block re-enabling "Launch at Login" until cleared.
final class LoginServiceKitStaleEntryTests: XCTestCase {

    private let appPath = "/Applications/Utilities/Mos.app"

    func testUnresolvableEntryWithSameNameIsStale() {
        XCTAssertTrue(LoginServiceKit.isStaleEntry(displayName: "Mos", resolvedPath: nil, appPath: appPath))
        XCTAssertTrue(LoginServiceKit.isStaleEntry(displayName: "Mos.app", resolvedPath: nil, appPath: appPath))
    }

    func testResolvableEntryIsNeverStale() {
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "Mos", resolvedPath: "/Applications/Mos.app", appPath: appPath))
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "Mos", resolvedPath: appPath, appPath: appPath))
    }

    func testOtherAppsAreNeverStale() {
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "iStat Menus.app", resolvedPath: nil, appPath: appPath))
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "Mosaic", resolvedPath: nil, appPath: appPath))
    }

    func testDebugBuildNameIsMatchedExactly() {
        let debugPath = "/tmp/Build/Mos Debug.app"
        XCTAssertTrue(LoginServiceKit.isStaleEntry(displayName: "Mos Debug", resolvedPath: nil, appPath: debugPath))
        XCTAssertTrue(LoginServiceKit.isStaleEntry(displayName: "Mos Debug.app", resolvedPath: nil, appPath: debugPath))
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "Mos", resolvedPath: nil, appPath: debugPath))
    }

    func testResolveURLFlagsStillPreventVolumeMounts() {
        let flags = LoginServiceKit.resolveURLFlags
        XCTAssertNotEqual(flags & UInt32(kLSSharedFileListNoUserInteraction), 0)
        XCTAssertNotEqual(flags & UInt32(kLSSharedFileListDoNotMountVolumes), 0)
    }
}
