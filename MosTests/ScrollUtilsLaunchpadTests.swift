import XCTest
import Cocoa
@testable import Mos_Debug

final class ScrollUtilsLaunchpadTests: XCTestCase {

    private let dockPath = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
    private let safariPath = "/Applications/Safari.app/Contents/MacOS/Safari"

    func testMacOS1015To25DoesNotFallThroughToWindowListAndClearsDockCacheImmediately() {
        let utils = ScrollUtils()
        var legacyWindowListCalls = 0
        let probe: () -> Bool = {
            legacyWindowListCalls += 1
            return true
        }

        // First call targeting Dock returns true without touching CGWindowList
        XCTAssertTrue(
            utils.resolveLaunchpadActivity(
                osTier: .macOS1015To25,
                executablePath: dockPath,
                now: 100.0,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertTrue(utils.launchpadActiveCache)

        // Immediately switching to a normal app must return false and clear cache (no 1s stale lock, no windowList IPC)
        XCTAssertFalse(
            utils.resolveLaunchpadActivity(
                osTier: .macOS1015To25,
                executablePath: safariPath,
                now: 100.05,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertFalse(utils.launchpadActiveCache)

        // Repeated calls well past 1s must never invoke legacy windowList detection on 10.15..25
        XCTAssertFalse(
            utils.resolveLaunchpadActivity(
                osTier: .macOS1015To25,
                executablePath: nil,
                now: 105.0,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 0, "macOS 10.15..25 must never fall through to legacy CGWindowList detection")
    }

    func testMacOS26OrLaterAlwaysReturnsFalseWithoutLegacyProbe() {
        let utils = ScrollUtils()
        utils.launchpadActiveCache = true
        var legacyWindowListCalls = 0

        XCTAssertFalse(
            utils.resolveLaunchpadActivity(
                osTier: .macOS26OrLater,
                executablePath: dockPath,
                now: 100.0,
                legacyHasLaunchpadWindow: {
                    legacyWindowListCalls += 1
                    return true
                }
            )
        )
        XCTAssertFalse(utils.launchpadActiveCache)
        XCTAssertEqual(legacyWindowListCalls, 0)
    }

    func testLegacyPre1015CachesBothPositiveAndNegativeResultsForOneSecond() {
        let utils = ScrollUtils()
        var legacyWindowListCalls = 0
        var launchpadOpen = true
        let probe: () -> Bool = {
            legacyWindowListCalls += 1
            return launchpadOpen
        }

        // Initial positive hit must update launchpadLastDetectTime so subsequent calls within 1s stay cached
        XCTAssertTrue(
            utils.resolveLaunchpadActivity(
                osTier: .legacyPre1015,
                executablePath: nil,
                now: 200.0,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 1)
        XCTAssertEqual(utils.launchpadLastDetectTime, 200.0, accuracy: 1e-9)

        // Within 1s (and at exact 1.0s boundary): cached true without re-probing
        launchpadOpen = false
        XCTAssertTrue(
            utils.resolveLaunchpadActivity(
                osTier: .legacyPre1015,
                executablePath: nil,
                now: 201.0,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 1, "Positive Launchpad hit must be throttled up to 1.0s on pre-10.15")

        // Past 1s: re-probes and updates cache to false
        XCTAssertFalse(
            utils.resolveLaunchpadActivity(
                osTier: .legacyPre1015,
                executablePath: nil,
                now: 201.1,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 2)
        XCTAssertEqual(utils.launchpadLastDetectTime, 201.1, accuracy: 1e-9)

        // Negative cache reuse within 1s (even if Launchpad re-opens, throttle avoids IPC storm)
        launchpadOpen = true
        XCTAssertFalse(
            utils.resolveLaunchpadActivity(
                osTier: .legacyPre1015,
                executablePath: nil,
                now: 202.1,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 2, "Negative Launchpad result must stay cached at exact 1.0s boundary")

        // Past 1s after negative cache: detects reopened Launchpad
        XCTAssertTrue(
            utils.resolveLaunchpadActivity(
                osTier: .legacyPre1015,
                executablePath: nil,
                now: 202.2,
                legacyHasLaunchpadWindow: probe
            )
        )
        XCTAssertEqual(legacyWindowListCalls, 3)
    }

    func testLegacyWindowListParsingHandlesNilMissingAndNonStringEntriesSafely() {
        let nameKey = kCGWindowName as String
        XCTAssertFalse(ScrollUtils.containsLegacyLaunchpadWindow(in: nil))
        XCTAssertFalse(ScrollUtils.containsLegacyLaunchpadWindow(in: []))
        XCTAssertFalse(ScrollUtils.containsLegacyLaunchpadWindow(in: [
            [:],
            [nameKey: NSNull()],
            [nameKey: 42],
            [nameKey: "Dock"]
        ]))
        XCTAssertTrue(ScrollUtils.containsLegacyLaunchpadWindow(in: [
            [:],
            [nameKey: 123],
            [nameKey: "LPSpringboard"]
        ]))
    }

    func testNilAndCurrentRunningApplicationEntryPoints() {
        let utils = ScrollUtils()
        XCTAssertFalse(utils.getLaunchpadActivity(withRunningApplication: nil))
        // Test host process is never Dock/Launchpad; verifies real availability-gated entry point does not misclassify or crash
        XCTAssertFalse(utils.getLaunchpadActivity(withRunningApplication: NSRunningApplication.current))
    }
}
