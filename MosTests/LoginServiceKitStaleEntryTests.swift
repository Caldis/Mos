import XCTest
@testable import Mos_Debug

/// Regression anchor for "launch at login silently does nothing after moving Mos.app".
///
/// After the app is moved (or migrated to a new Mac), the old login item no longer resolves.
/// The system de-duplicates login items per app, so inserting the new URL keeps the dead
/// entry. addLoginItems now removes such stale entries first; this covers the matching rule.
/// The system calls themselves are not unit-testable (they write real login items); manual
/// check: move Mos.app, toggle "Launch at login", confirm `sfltool dumpbtm` shows the new path.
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
        XCTAssertFalse(LoginServiceKit.isStaleEntry(displayName: "Mos", resolvedPath: nil, appPath: debugPath))
    }
}
