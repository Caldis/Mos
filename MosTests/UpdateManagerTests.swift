import XCTest
@testable import Mos_Debug

#if DEBUG
final class UpdateManagerTests: XCTestCase {
    func testInstallFromReleaseNotesExplainsHowToUpdateEachBuild() throws {
        let response = DebugUpdateDriver.response(to: .install, stage: .notDownloaded)
        XCTAssertEqual(response.choice, .dismiss)
        let error = try XCTUnwrap(response.error)
        XCTAssertTrue(error.localizedDescription.contains("Mos Debug"))
        let recovery = try XCTUnwrap(error.localizedRecoverySuggestion)
        XCTAssertTrue(recovery.contains("Mos.app"))
        XCTAssertTrue(recovery.contains("Xcode"))
    }

    func testDownloadedUpdateCannotBeInstalled() {
        let response = DebugUpdateDriver.response(to: .install, stage: .downloaded)
        XCTAssertEqual(response.choice, .dismiss)
        XCTAssertNotNil(response.error)
    }

    func testStagedInstallationIsCancelledInsteadOfDeferredUntilQuit() {
        let response = DebugUpdateDriver.response(to: .install, stage: .installing)
        XCTAssertEqual(response.choice, .skip)
        XCTAssertNotNil(response.error)
    }

    func testRemindMeLaterAndSkipPassThroughWithoutAnAlert() {
        let later = DebugUpdateDriver.response(to: .dismiss, stage: .notDownloaded)
        XCTAssertEqual(later.choice, .dismiss)
        XCTAssertNil(later.error)

        let skip = DebugUpdateDriver.response(to: .skip, stage: .notDownloaded)
        XCTAssertEqual(skip.choice, .skip)
        XCTAssertNil(skip.error)
    }
}
#endif
