import XCTest
@testable import Mos_Debug

final class StaleAccessibilityGrantTests: XCTestCase {
    func testUntrustedProcessRegistersBundleBeforeResettingOnlyItsOwnRecords() {
        var events: [String] = []
        let bundleURL = URL(fileURLWithPath: "/Applications/Mos.app")
        let didReset = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: bundleURL,
            isTrusted: { false },
            registerBundle: { url in events.append("register:\(url.path)") },
            run: { args in
                events.append("tccutil:\(args.joined(separator: " "))")
                return true
            }
        )
        XCTAssertTrue(didReset)
        XCTAssertEqual(events, [
            "register:/Applications/Mos.app",
            "tccutil:reset Accessibility com.caldis.Mos",
            "tccutil:reset PostEvent com.caldis.Mos",
            "tccutil:reset ListenEvent com.caldis.Mos",
        ])
    }

    func testTrustedProcessKeepsItsGrantAndSkipsRegistration() {
        var registered = false
        var calls: [[String]] = []
        let didReset = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { true },
            registerBundle: { _ in registered = true },
            run: { calls.append($0); return true }
        )
        XCTAssertFalse(didReset)
        XCTAssertFalse(registered)
        XCTAssertTrue(calls.isEmpty)
    }

    func testMissingBundleIdentifierNeverResetsAllApps() {
        var registered = false
        var calls: [[String]] = []
        XCTAssertFalse(StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: nil,
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { false },
            registerBundle: { _ in registered = true },
            run: { calls.append($0); return true }
        ))
        XCTAssertFalse(StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "",
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { false },
            registerBundle: { _ in registered = true },
            run: { calls.append($0); return true }
        ))
        XCTAssertFalse(registered)
        XCTAssertTrue(calls.isEmpty)
    }

    func testReturnsFalseWhenAllTCCUtilInvocationsFailAndTrueOnPartialSuccess() {
        var calls: [[String]] = []
        let allFailed = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: nil,
            isTrusted: { false },
            registerBundle: { _ in },
            run: { args in
                calls.append(args)
                return false
            }
        )
        XCTAssertFalse(allFailed, "Total tccutil failure (e.g. -10814) must not report success")
        XCTAssertEqual(calls.count, StaleAccessibilityGrant.services.count)

        // Legacy macOS releases may lack ListenEvent/PostEvent while Accessibility still resets cleanly.
        let partialSuccess = StaleAccessibilityGrant.resetIfUntrusted(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: nil,
            isTrusted: { false },
            registerBundle: { _ in },
            run: { args in args.contains("Accessibility") }
        )
        XCTAssertTrue(partialSuccess)
    }

    func testAsyncResetRunsOffMainThreadAndCompletesOnMain() {
        let workQueue = DispatchQueue(label: "com.caldis.Mos.test.tcc-reset")
        let exp = expectation(description: "async-reset-completes")
        var ranOffMain = true
        var events: [String] = []
        var completedOnMain = false
        var result = false

        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { false },
            queue: workQueue,
            completionQueue: .main,
            registerBundle: { url in
                if Thread.isMainThread { ranOffMain = false }
                events.append("register:\(url.path)")
            },
            run: { args in
                if Thread.isMainThread { ranOffMain = false }
                events.append("tccutil:\(args.joined(separator: " "))")
                return true
            },
            completion: { didReset in
                completedOnMain = Thread.isMainThread
                result = didReset
                exp.fulfill()
            }
        )

        wait(for: [exp], timeout: 2.0)
        XCTAssertTrue(ranOffMain, "LaunchServices registration and tccutil must run off the main thread")
        XCTAssertTrue(completedOnMain, "completion must dispatch back to main queue")
        XCTAssertTrue(result)
        XCTAssertEqual(events, [
            "register:/Applications/Mos.app",
            "tccutil:reset Accessibility com.caldis.Mos",
            "tccutil:reset PostEvent com.caldis.Mos",
            "tccutil:reset ListenEvent com.caldis.Mos",
        ])
    }

    func testAsyncResetNoOpsWhenTrustedOrMissingIdentifier() {
        let exp1 = expectation(description: "trusted-noop")
        var calls: [[String]] = []
        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "com.caldis.Mos",
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { true },
            registerBundle: { _ in XCTFail("Should not register when already trusted") },
            run: { calls.append($0); return true },
            completion: { didReset in
                XCTAssertFalse(didReset)
                exp1.fulfill()
            }
        )
        let exp2 = expectation(description: "empty-id-noop")
        StaleAccessibilityGrant.resetIfUntrustedAsync(
            bundleIdentifier: "",
            bundleURL: URL(fileURLWithPath: "/Applications/Mos.app"),
            isTrusted: { false },
            registerBundle: { _ in XCTFail("Should not register when identifier is empty") },
            run: { calls.append($0); return true },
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
