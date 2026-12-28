import XCTest
@testable import Mos_Debug

/// Regression tests for #1116: remote control application matching.
final class ScrollUtilsRemoteControlTests: XCTestCase {

    func testRemoteControlApplicationMatchesRemoteControlAndSystemDaemons() {
        XCTAssertTrue(ScrollUtils.matchesRemoteControlApplication(
            executablePath: "/Applications/Remote Control.app/Contents/MacOS/remote-control",
            bundleIdentifier: "com.rc.remote-control"
        ))
        XCTAssertTrue(ScrollUtils.matchesRemoteControlApplication(
            executablePath: "/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent",
            bundleIdentifier: nil
        ))
        XCTAssertTrue(ScrollUtils.matchesRemoteControlApplication(
            executablePath: "/Applications/UURemote.app/Contents/MacOS/UURemote",
            bundleIdentifier: "com.netease.uuremote"
        ))
        XCTAssertFalse(ScrollUtils.matchesRemoteControlApplication(
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
            bundleIdentifier: "com.apple.Safari"
        ))
        XCTAssertFalse(ScrollUtils.matchesRemoteControlApplication(
            executablePath: nil,
            bundleIdentifier: nil
        ))
    }
}
