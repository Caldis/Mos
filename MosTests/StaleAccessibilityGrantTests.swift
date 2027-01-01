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

    func testAsyncResetRunsOffMainThreadAndCompletesOnMain() {
        let workQueue = DispatchQueue(label: "com.caldis.Mos.test.tcc-reset")
        let exp = expectation(description: "async-reset-completes")
        var ranOffMain = true
        var calls: [[String]] = []
        var completedOnMain = false
        var result = false

        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "com.caldis.Mos",
            isTrusted: { false },
            queue: workQueue,
            completionQueue: .main,
            run: { args in
                if Thread.isMainThread { ranOffMain = false }
                calls.append(args)
            },
            completion: { didReset in
                completedOnMain = Thread.isMainThread
                result = didReset
                exp.fulfill()
            }
        )

        wait(for: [exp], timeout: 2.0)
        XCTAssertTrue(ranOffMain, "tccutil invocations must run off the main thread")
        XCTAssertTrue(completedOnMain, "completion must dispatch back to main queue")
        XCTAssertTrue(result)
        XCTAssertEqual(calls, [
            ["reset", "Accessibility", "com.caldis.Mos"],
            ["reset", "PostEvent", "com.caldis.Mos"],
            ["reset", "ListenEvent", "com.caldis.Mos"],
        ])
    }

    func testAsyncResetNoOpsWhenTrustedOrMissingIdentifier() {
        let exp1 = expectation(description: "trusted-noop")
        var calls: [[String]] = []
        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "com.caldis.Mos",
            isTrusted: { true },
            run: { calls.append($0) },
            completion: { didReset in
                XCTAssertFalse(didReset)
                exp1.fulfill()
            }
        )
        let exp2 = expectation(description: "empty-id-noop")
        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "",
            isTrusted: { false },
            run: { calls.append($0) },
            completion: { didReset in
                XCTAssertFalse(didReset)
                exp2.fulfill()
            }
        )
        wait(for: [exp1, exp2], timeout: 2.0)
        XCTAssertTrue(calls.isEmpty)
    }

    func testWelcomePrimaryActionDoesNotAutoResetAndWaitingButtonTriggersRecovery() {
        WelcomeCapabilities.withCurrent(.simulated(macOS: 27, 3, reduceMotion: true)) {
            let vc = WelcomeViewController(initialAuthorized: false)
            _ = vc.view
            defer { vc.finish() }

            var guideOpens = 0
            var resetCalls = 0
            var pendingCompletion: ((Bool) -> Void)?
            vc.authorizationGuideLauncherForTests = { guideOpens += 1 }
            vc.staleGrantResetHandlerForTests = { completion in
                resetCalls += 1
                pendingCompletion = completion
            }

            // Initial required state hides the recovery button.
            XCTAssertTrue(vc.resetPermissionButtonForTests.isHidden)

            // Clicking Grant Access opens the guide directly without auto-resetting TCC.
            vc.triggerPrimaryActionForTests()
            XCTAssertEqual(guideOpens, 1)
            XCTAssertEqual(resetCalls, 0, "Grant Access must not silently reset TCC records")
            XCTAssertFalse(vc.resetPermissionButtonForTests.isHidden, "Waiting state should reveal recovery button")
            XCTAssertTrue(vc.resetPermissionButtonForTests.isEnabled)

            // Explicitly clicking the recovery button triggers async reset and blocks re-entry until done.
            vc.resetPermissionButtonForTests.performClick(nil)
            XCTAssertEqual(resetCalls, 1)
            XCTAssertTrue(vc.resetPermissionButtonForTests.isHidden, "Recovery button hides while resetting")

            // Completion restores waiting state and reopens the authorization guide after TCC reset finishes.
            pendingCompletion?(true)
            XCTAssertEqual(guideOpens, 2, "Guide should reopen after stale TCC reset finishes")
            XCTAssertFalse(vc.resetPermissionButtonForTests.isHidden)

            // Authorizing hides the recovery button cleanly.
            vc.updateAuthorization(true)
            XCTAssertTrue(vc.resetPermissionButtonForTests.isHidden)
        }
    }
}
