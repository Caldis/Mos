import XCTest
@testable import Mos_Debug

final class StaleAccessibilityGrantTests: XCTestCase {
    func testUntrustedProcessResetsOnlyItsOwnRecords() {
        var calls: [[String]] = []
        let didReset = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos", isTrusted: { false }, run: { calls.append($0) })
        XCTAssertTrue(didReset)
        XCTAssertEqual(calls, [
            ["reset", "Accessibility", "com.caldis.Mos"],
            ["reset", "PostEvent", "com.caldis.Mos"],
            ["reset", "ListenEvent", "com.caldis.Mos"],
        ])
    }

    func testTrustedProcessKeepsItsGrant() {
        var calls: [[String]] = []
        let didReset = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos", isTrusted: { true }, run: { calls.append($0) })
        XCTAssertFalse(didReset)
        XCTAssertTrue(calls.isEmpty)
    }

    func testMissingBundleIdentifierNeverResetsAllApps() {
        var calls: [[String]] = []
        XCTAssertFalse(StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: nil, isTrusted: { false }, run: { calls.append($0) }))
        XCTAssertFalse(StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "", isTrusted: { false }, run: { calls.append($0) }))
        XCTAssertTrue(calls.isEmpty)
    }
}
