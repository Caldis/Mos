import XCTest
import Cocoa
@testable import Mos_Debug

final class InputPermissionProbeTests: XCTestCase {
    func testTemporaryTapMatchesOnlyTheNullEvent() {
        XCTAssertEqual(InputPermissionProbe.eventMask, CGEventMask(1) << CGEventType.null.rawValue)
        XCTAssertEqual(InputPermissionProbe.eventMask, 1)
    }

    func testAuthorizedHostCanCheckRepeatedlyWithoutLeavingEventTaps() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOS_TEST_NULL_PERMISSION"] == "1",
                          "Requires a signed test host with existing Accessibility access")
        func ownTaps() -> Set<UInt32> {
            var count: UInt32 = 0
            XCTAssertEqual(CGGetEventTapList(0, nil, &count), .success)
            var taps = Array(repeating: CGEventTapInformation(), count: Int(count) + 16)
            XCTAssertEqual(CGGetEventTapList(UInt32(taps.count), &taps, &count), .success)
            return Set(taps.prefix(Int(count)).filter { $0.tappingProcess == getpid() }.map(\.eventTapID))
        }
        let before = ownTaps()
        for _ in 0..<100 { XCTAssertTrue(InputPermissionProbe.sample()) }
        XCTAssertEqual(ownTaps(), before)
    }

    func testRealNullTapSurvivesOneMissAndIsInvalidatedWhileRenewalIsBlocked() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOS_TEST_NULL_PERMISSION"] == "1",
                          "Requires a signed test host with existing Accessibility access")
        let center = NotificationCenter()
        let renewed = expectation(description: "Real check recovers on retry")
        let blocked = expectation(description: "Next renewal blocks")
        let released = expectation(description: "Actual registered tap is invalidated")
        let unblock = DispatchSemaphore(value: 0)
        var samples = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.25, leaseDuration: 1.0, sample: {
            samples += 1
            switch samples {
            case 2: return false
            case 3:
                let available = InputPermissionProbe.sample()
                XCTAssertTrue(available)
                renewed.fulfill()
                return available
            case 4:
                blocked.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            default: break
            }
            return InputPermissionProbe.sample()
        }, notificationCenter: center)
        let grant = XCTNSNotificationExpectation(name: .mosInputPermissionChanged, object: nil, notificationCenter: center)
        grant.handler = { _ in monitor.isAuthorized }
        defer { monitor.stop(); unblock.signal() }
        monitor.start()
        wait(for: [grant], timeout: 3)
        let tap = try XCTUnwrap(CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: InputPermissionProbe.eventMask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil
        ))
        defer { CFMachPortInvalidate(tap) }
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: {
            CFMachPortInvalidate(tap)
            released.fulfill()
        }))
        wait(for: [renewed, blocked], timeout: 3, enforceOrder: true)
        XCTAssertTrue(CFMachPortIsValid(tap))
        wait(for: [released], timeout: 3)
        XCTAssertFalse(CFMachPortIsValid(tap))
        XCTAssertFalse(monitor.isAuthorized)
    }

}

final class InputPermissionGateTests: XCTestCase {
    func testRevocationReleasesEveryInputResourceBeforeReturning() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(.available, at: 0)
        var active = 0
        for _ in 0..<4 {
            XCTAssertNotNil(gate.register(activate: { active += 1 }, release: { active -= 1 }))
        }
        XCTAssertTrue(gate.update(.unavailable, at: 1))
        XCTAssertEqual(active, 0)
        XCTAssertFalse(gate.update(.unavailable, at: 2))
        XCTAssertEqual(active, 0)
    }

    func testBlockedPermissionProbeExpiresLease() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(.available, at: 10)
        XCTAssertEqual(gate.expiresAt, 12)
        var released = false
        _ = gate.register(activate: {}, release: { released = true })
        XCTAssertFalse(gate.expire(at: 11))
        XCTAssertTrue(gate.expire(at: 12))
        XCTAssertTrue(released)
        XCTAssertFalse(gate.isAuthorized)
        XCTAssertNil(gate.expiresAt)
    }

    func testRecoveryRequiresNewResources() {
        let gate = InputPermissionGate(leaseDuration: 2)
        var activations = 0
        XCTAssertNil(gate.register(activate: { activations += 1 }, release: {}))
        gate.update(.available, at: 0)
        _ = gate.register(activate: { activations += 1 }, release: {})
        gate.update(.unavailable, at: 1)
        gate.update(.available, at: 2)
        XCTAssertEqual(activations, 1)
        XCTAssertNotNil(gate.register(activate: { activations += 1 }, release: {}))
        XCTAssertEqual(activations, 2)
    }

    func testRevocationAllowsPassthroughWhileResourceTeardownIsStillRunning() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(.available, at: 0)
        let releaseStarted = DispatchSemaphore(value: 0)
        let finishRelease = DispatchSemaphore(value: 0)
        _ = gate.register(activate: {}, release: {
            releaseStarted.signal()
            _ = finishRelease.wait(timeout: .now() + 2)
        })
        DispatchQueue.global().async { gate.update(.unavailable, at: 1) }
        XCTAssertEqual(releaseStarted.wait(timeout: .now() + 1), .success)
        let checked = expectation(description: "Input callback can read revoked authorization")
        DispatchQueue.global().async {
            XCTAssertFalse(gate.isAuthorized)
            checked.fulfill()
        }
        wait(for: [checked], timeout: 0.3)
        finishRelease.signal()
    }

    func testRemovedResourceIsNotReleasedAgain() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(.available, at: 0)
        var releases = 0
        let id = gate.register(activate: {}, release: { releases += 1 })!
        gate.remove(id)
        gate.update(.unavailable, at: 1)
        XCTAssertEqual(releases, 0)
    }
}

final class InputPermissionMonitorTests: XCTestCase {
    private let center = NotificationCenter()

    private func expectState(_ state: InputPermissionGate.State, in monitor: InputPermissionMonitor) -> XCTestExpectation {
        let changed = XCTNSNotificationExpectation(name: .mosInputPermissionChanged, object: nil, notificationCenter: center)
        changed.handler = { _ in monitor.gate.state == state }
        return changed
    }

    func testDefaultCadenceAndLeaseAreIndependent() throws {
        let second = expectation(description: "Fallback runs after five seconds without a hint")
        var calls = 0
        var secondSample: TimeInterval?
        let monitor = InputPermissionMonitor(sample: {
            calls += 1
            if calls == 2 {
                secondSample = ProcessInfo.processInfo.systemUptime
                second.fulfill()
            }
            return true
        }, notificationCenter: center)
        XCTAssertEqual(monitor.gate.leaseDuration, 15)
        defer { monitor.stop() }
        let grant = expectState(.available, in: monitor)
        monitor.start()
        wait(for: [grant], timeout: 2)
        // The scheduler sets the cadence before the first worker callback starts.
        let firstStart = try XCTUnwrap(monitor.gate.expiresAt) - monitor.gate.leaseDuration
        wait(for: [second], timeout: 8)
        let elapsed = try XCTUnwrap(secondSample) - firstStart
        XCTAssertGreaterThanOrEqual(elapsed, 5)
        XCTAssertLessThan(elapsed, 7)
        XCTAssertTrue(monitor.isAuthorized)
    }

    func testDefaultLeaseSurvivesOldDeadlineAndReleasesAtFifteenSeconds() {
        let gate = InputPermissionMonitor(sample: { true }, notificationCenter: center).gate
        gate.update(.available, at: 0)
        var releases = 0
        XCTAssertNotNil(gate.register(activate: {}, release: { releases += 1 }))
        XCTAssertFalse(gate.expire(at: 4.25))
        XCTAssertFalse(gate.expire(at: 14.999))
        XCTAssertEqual(releases, 0)
        XCTAssertTrue(gate.expire(at: 15))
        XCTAssertFalse(gate.isAuthorized)
        XCTAssertEqual(releases, 1)
    }

    func testRepeatedTransientFailuresKeepTheOriginalResource() {
        let retries = expectation(description: "Ten transient failures recover on retry")
        let released = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.05, leaseDuration: 0.6, sample: {
            calls += 1
            if calls == 21 { retries.fulfill() }
            return !calls.isMultiple(of: 2)
        }, notificationCenter: center)
        let grant = expectState(.available, in: monitor)
        defer { monitor.stop() }
        monitor.start()
        wait(for: [grant], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        wait(for: [retries], timeout: 3)
        XCTAssertTrue(monitor.isAuthorized)
        XCTAssertEqual(released.wait(timeout: .now()), .timedOut)
    }

    func testFailedRetryCannotExtendLeaseAndNextSuccessRecovers() throws {
        let retry = expectation(description: "Failure gets one retry")
        let release = expectation(description: "Resource released at the original deadline")
        let restored = DispatchGroup()
        restored.enter()
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.18, leaseDuration: 0.75, sample: {
            calls += 1
            if calls == 3 { retry.fulfill() }
            return calls == 1 || restored.wait(timeout: .now()) == .success
        }, notificationCenter: center)
        let grant = expectState(.available, in: monitor)
        defer { monitor.stop() }
        monitor.start()
        wait(for: [grant], timeout: 2)
        let deadline = try XCTUnwrap(monitor.gate.expiresAt)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: {
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime, deadline)
            release.fulfill()
        }))
        wait(for: [retry], timeout: 2)
        XCTAssertEqual(monitor.gate.expiresAt, deadline)
        wait(for: [release], timeout: 2)
        XCTAssertEqual(monitor.gate.state, .unavailable)
        let recovered = expectState(.available, in: monitor)
        restored.leave()
        monitor.requestCheck()
        wait(for: [recovered], timeout: 2)
    }

    func testDefaultRetryAndRecoveryCadenceKeepTheOriginalResource() {
        let recovered = expectation(description: "Recovery probe follows the quick retry")
        let released = DispatchSemaphore(value: 0)
        var times: [TimeInterval] = []
        let monitor = InputPermissionMonitor(sample: {
            times.append(ProcessInfo.processInfo.systemUptime)
            if times.count == 4 { recovered.fulfill() }
            return times.count == 1 || times.count >= 4
        }, notificationCenter: center)
        defer { monitor.stop() }
        let grant = expectState(.available, in: monitor)
        monitor.start()
        wait(for: [grant], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        monitor.requestCheck()
        wait(for: [recovered], timeout: 6)
        guard times.count == 4 else { return XCTFail("Expected four samples") }
        XCTAssertEqual(times[2] - times[1], 0.2, accuracy: 0.15)
        XCTAssertEqual(times[3] - times[2], 2, accuracy: 0.5)
        XCTAssertEqual(released.wait(timeout: .now()), .timedOut)
        XCTAssertTrue(monitor.isAuthorized)
    }

    func testPermissionChangeAfterFailedRetryCanRecoverBeforeExpiry() {
        let retry = expectation(description: "Periodic check and its retry both fail")
        let freshCheck = expectation(description: "Permission change starts a fresh check")
        let released = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.15, leaseDuration: 2, sample: {
            calls += 1
            if calls == 3 { retry.fulfill() }
            if calls == 4 { freshCheck.fulfill() }
            return calls == 1 || calls >= 4
        }, notificationCenter: center)
        defer { monitor.stop() }
        let grant = expectState(.available, in: monitor)
        monitor.start()
        wait(for: [grant], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        wait(for: [retry], timeout: 2)
        monitor.requestCheck()
        wait(for: [freshCheck], timeout: 1)
        XCTAssertTrue(monitor.isAuthorized)
        XCTAssertEqual(released.wait(timeout: .now()), .timedOut)
    }

    func testBlockedRenewalExpiresAndLateSuccessRequiresAnotherSample() {
        let blocked = expectation(description: "Quartz blocks on the second check")
        let release = expectation(description: "Gate expires while Quartz is still blocked")
        let fresh = expectation(description: "New check after the stale grant")
        let unblock = DispatchSemaphore(value: 0)
        let finishFresh = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.12, leaseDuration: 0.6, sample: {
            calls += 1
            switch calls {
            case 2:
                blocked.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            case 3:
                fresh.fulfill()
                _ = finishFresh.wait(timeout: .now() + 5)
            default: break
            }
            return true
        }, notificationCenter: center)
        defer { monitor.stop(); unblock.signal(); finishFresh.signal() }
        let grant = expectState(.available, in: monitor)
        monitor.start()
        wait(for: [grant], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { release.fulfill() }))
        wait(for: [blocked, release], timeout: 2, enforceOrder: true)
        let recovered = expectState(.available, in: monitor)
        unblock.signal()
        wait(for: [fresh], timeout: 2)
        XCTAssertEqual(monitor.gate.state, .unavailable)
        finishFresh.signal()
        wait(for: [recovered], timeout: 2)
    }

    func testHintsDuringAProbeCoalesceAndSupersedeItsGrant() {
        let started = expectation(description: "First check started")
        let followUp = expectation(description: "One follow-up for the whole burst")
        let unblock = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(sample: {
            calls += 1
            if calls == 1 {
                started.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            } else {
                XCTAssertEqual(calls, 2)
                followUp.fulfill()
                _ = finish.wait(timeout: .now() + 5)
            }
            return true
        }, notificationCenter: center)
        defer { monitor.stop(); unblock.signal(); finish.signal() }
        let grant = expectState(.available, in: monitor)
        monitor.start()
        wait(for: [started], timeout: 2)
        for _ in 0..<100 { monitor.requestCheck() }
        unblock.signal()
        wait(for: [followUp], timeout: 2)
        XCTAssertEqual(monitor.gate.state, .unchecked)
        finish.signal()
        wait(for: [grant], timeout: 2)
    }

    func testStopAndRepeatedRestartCannotQueueOldChecksOrReuseOldGrant() {
        let started = expectation(description: "Old session is checking")
        let next = expectation(description: "Only the current session gets another check")
        let unblock = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(sample: {
            calls += 1
            if calls == 1 {
                started.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            } else {
                XCTAssertEqual(calls, 2)
                next.fulfill()
                _ = finish.wait(timeout: .now() + 5)
            }
            return true
        }, notificationCenter: center)
        defer { monitor.stop(); unblock.signal(); finish.signal() }
        monitor.start()
        wait(for: [started], timeout: 2)
        for _ in 0..<10 { monitor.stop(); monitor.start() }
        let grant = expectState(.available, in: monitor)
        unblock.signal()
        wait(for: [next], timeout: 2)
        XCTAssertEqual(monitor.gate.state, .unchecked)
        finish.signal()
        wait(for: [grant], timeout: 2)
    }

    func testColdFailureRetriesThenRecoversWithoutANotification() {
        var samples: [TimeInterval] = []
        let monitor = InputPermissionMonitor(sample: {
            samples.append(ProcessInfo.processInfo.systemUptime)
            return samples.count >= 3
        }, notificationCenter: center)
        let missing = expectState(.unavailable, in: monitor)
        let grant = expectState(.available, in: monitor)
        defer { monitor.stop() }
        monitor.start()
        wait(for: [missing, grant], timeout: 5, enforceOrder: true)
        guard samples.count == 3 else { return XCTFail("Expected three samples") }
        XCTAssertEqual(samples[2] - samples[1], 2, accuracy: 0.5)
    }

    func testColdBlockedCheckCannotLeaveOnboardingWaitingIndefinitely() {
        let unblock = DispatchSemaphore(value: 0)
        let monitor = InputPermissionMonitor(probeInterval: 0.2, leaseDuration: 0.5, sample: {
            _ = unblock.wait(timeout: .now() + 5)
            return true
        }, notificationCenter: center)
        let missing = expectState(.unavailable, in: monitor)
        defer { monitor.stop(); unblock.signal() }
        monitor.start()
        wait(for: [missing], timeout: 2)
        XCTAssertFalse(monitor.isAuthorized)
    }
}

final class InputPermissionFeedbackTests: XCTestCase {
    func testInitialUnavailableShowsOnboardingOnce() {
        var feedback = InputPermissionFeedback()
        XCTAssertNil(feedback.update(.unchecked))
        XCTAssertEqual(feedback.update(.unavailable), .welcome)
        XCTAssertNil(feedback.update(.unavailable))
        XCTAssertNil(feedback.update(.available))
    }

    func testOnlyAnExpiredGrantShowsThePauseMessage() {
        var feedback = InputPermissionFeedback()
        XCTAssertNil(feedback.update(.available))
        XCTAssertNil(feedback.update(.unchecked))
        XCTAssertNil(feedback.update(.available))
        XCTAssertEqual(feedback.update(.unavailable), .pausedToast)
        XCTAssertNil(feedback.update(.unavailable))
        XCTAssertNil(feedback.update(.available))
        XCTAssertEqual(feedback.update(.unavailable), .pausedToast)
    }
}

final class WelcomeAuthorizationStateTests: XCTestCase {
    func testCelebrationOnlyOnFirstGrantDuringFlow() {
        var state = WelcomeAuthorizationState(authorized: false)
        XCTAssertFalse(state.update(authorized: false))
        XCTAssertTrue(state.update(authorized: true))
        XCTAssertFalse(state.update(authorized: true))
        XCTAssertFalse(state.update(authorized: false))
        XCTAssertFalse(state.authorized)
        XCTAssertFalse(state.update(authorized: true))
        XCTAssertTrue(state.authorized)
    }

    func testOpeningAlreadyAuthorizedDoesNotCelebrate() {
        var state = WelcomeAuthorizationState(authorized: true)
        XCTAssertFalse(state.update(authorized: true))
    }

    func testWelcomeFooterStatusAdaptsForMacOS273ProtectionOverride() {
        let footer = WelcomeFooterStatusView()

        WelcomeCapabilities.withCurrent(.simulated(macOS: 27, 2)) {
            footer.applyState(.required)
            XCTAssertEqual(
                footer.statusTextForTests,
                NSLocalizedString("Accessibility permission required", comment: "")
            )
            XCTAssertNil(footer.hintTextForTests)

            footer.applyState(.waiting)
            XCTAssertEqual(
                footer.statusTextForTests,
                NSLocalizedString("Waiting for Accessibility permission…", comment: "")
            )
            XCTAssertNil(footer.hintTextForTests)

            footer.applyState(.authorized)
            XCTAssertEqual(footer.statusTextForTests, NSLocalizedString("Authorized", comment: ""))
            XCTAssertNil(footer.hintTextForTests)
        }

        WelcomeCapabilities.withCurrent(.simulated(macOS: 27, 3)) {
            footer.applyState(.required)
            XCTAssertEqual(
                footer.statusTextForTests,
                NSLocalizedString("System & App Protection Override permission required", comment: "")
            )
            XCTAssertEqual(
                footer.hintTextForTests,
                NSLocalizedString("Choose “Override System Protections” when prompted so Mos works across all apps.", comment: "")
            )

            footer.applyState(.waiting)
            XCTAssertEqual(
                footer.statusTextForTests,
                NSLocalizedString("Waiting for System & App Protection Override permission…", comment: "")
            )
            XCTAssertEqual(
                footer.hintTextForTests,
                NSLocalizedString("Choose “Override System Protections” when prompted so Mos works across all apps.", comment: "")
            )

            footer.applyState(.authorized)
            XCTAssertEqual(footer.statusTextForTests, NSLocalizedString("Authorized", comment: ""))
            XCTAssertNil(footer.hintTextForTests)
        }
    }

    func testWelcomeWindowSkipsSystemOrderingAnimation() throws {
        let controller = WelcomeWindowController()
        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.animationBehavior, .none)
    }

    func testWelcomeLayoutHasNoAmbiguityAcrossStatesAndAppearances() {
        let controller = WelcomeViewController(initialAuthorized: false)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WelcomeWindowController.windowSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.finish()
            window.close()
        }

        var appearances: [NSAppearance.Name] = [.aqua]
        if #available(macOS 10.14, *) {
            appearances.append(.darkAqua)
        }

        let renderDir = ProcessInfo.processInfo.environment["MOS_UI_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let renderDir {
            try? FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true)
        }

        for authorized in [false, true, false] {
            controller.updateAuthorization(authorized)
            for name in appearances {
                window.appearance = NSAppearance(named: name)
                controller.view.layoutSubtreeIfNeeded()
                assertNoLayoutIssues(in: controller.view)
                if let renderDir, authorized || name == appearances.first || name == appearances.last {
                    let isDark = name != .aqua
                    let stateTag = authorized ? "auth" : "unauth"
                    let modeTag = isDark ? "dark" : "light"
                    writeWelcomeSnapshot(controller.view, dark: isDark, to: renderDir.appendingPathComponent("welcome-\(stateTag)-\(modeTag).png"))
                }
            }
        }
    }

    private func writeWelcomeSnapshot(_ view: NSView, dark: Bool, to url: URL) {
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        let bg = dark ? NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1) : NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1)
        guard let backed = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: backed) else { return }
        let pxRect = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        bg.setFill()
        pxRect.fill()
        rep.draw(in: pxRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        if let png = backed.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    func testWelcomeVectorArtworkLifecycleIsSafe() {
        let artwork = WelcomeArtworkView(reduceMotion: false)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WelcomeArtworkView.stageSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = artwork
        artwork.layoutSubtreeIfNeeded()
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        artwork.updatePlayback()
        artwork.playHeroEntrance(
            fromCenterOffsetY: -200,
            heroScale: 2.05,
            flightDelay: 1.46,
            stageBounds: NSRect(origin: .zero, size: WelcomeWindowController.windowSize)
        )
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        let baselineSpeed = WelcomeMotion.speedMultiplier
        WelcomeMotion.withSlowFactor(WelcomeMotion.slowMotionFactor) {
            XCTAssertEqual(WelcomeMotion.speedMultiplier, Float(WelcomeMotion.slowMotionFactor), accuracy: 0.001)
            artwork.playHeroEntrance(
                fromCenterOffsetY: -200,
                heroScale: 2.05,
                flightDelay: 1.46,
                stageBounds: NSRect(origin: .zero, size: WelcomeWindowController.windowSize),
                force: true
            )
        }
        XCTAssertEqual(WelcomeMotion.speedMultiplier, baselineSpeed, accuracy: 0.001)
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        XCTAssertTrue(artwork.hasSettledAcrylicMaterial)
        artwork.triggerSuccessPulse()
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        XCTAssertTrue(artwork.hasSettledAcrylicMaterial)
        artwork.setReducedMotion(true)
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        XCTAssertTrue(artwork.hasSettledAcrylicMaterial)
        artwork.stop()
        window.close()

        // Verify stage-to-vector rect mapping round-trips exactly back to full window bounds under Act 1 hero transform.
        let stageRect = CGRect(origin: .zero, size: WelcomeWindowController.windowSize)
        let artworkFrame = CGRect(x: 108, y: 456, width: 176, height: 106)
        let vectorOrigin = CGPoint(x: 40, y: 5)
        let heroScale: CGFloat = 2.65
        let dy: CGFloat = -203
        let mapped = WelcomeArtworkView.vectorRect(
            forStageRect: stageRect,
            artworkFrame: artworkFrame,
            vectorHostOrigin: vectorOrigin,
            centerOffsetY: dy,
            heroScale: heroScale
        )
        let pivotStageX = artworkFrame.midX
        let pivotStageY = artworkFrame.midY + dy
        let pivotVecX = artworkFrame.width * 0.5 - vectorOrigin.x
        let pivotVecY = artworkFrame.height * 0.5 - vectorOrigin.y
        let reconstructed = CGRect(
            x: pivotStageX + (mapped.minX - pivotVecX) * heroScale,
            y: pivotStageY + (mapped.minY - pivotVecY) * heroScale,
            width: mapped.width * heroScale,
            height: mapped.height * heroScale
        )
        XCTAssertEqual(reconstructed.minX, stageRect.minX, accuracy: 0.001)
        XCTAssertEqual(reconstructed.minY, stageRect.minY, accuracy: 0.001)
        XCTAssertEqual(reconstructed.width, stageRect.width, accuracy: 0.001)
        XCTAssertEqual(reconstructed.height, stageRect.height, accuracy: 0.001)

        // Verify anchor-aware scaling introduces zero drift on standalone CALayers (anchorPoint = 0.5, 0.5).
        let standalone = CALayer()
        standalone.bounds = CGRect(x: 0, y: 0, width: 96, height: 96)
        let tStandalone = WelcomeMotion.centeredTransform(scale: 0.5, dy: 0, for: standalone)
        XCTAssertEqual(tStandalone.m41, 0, accuracy: 0.001)
        XCTAssertEqual(tStandalone.m42, 0, accuracy: 0.001)

        // Verify AppKit view-backed layers (anchorPoint = 0, 0) pivot around bounds center.
        let viewBacked = CALayer()
        viewBacked.bounds = CGRect(x: 0, y: 0, width: 96, height: 96)
        viewBacked.anchorPoint = .zero
        let tViewBacked = WelcomeMotion.centeredTransform(scale: 0.5, dy: 0, for: viewBacked)
        XCTAssertEqual(tViewBacked.m41, 24, accuracy: 0.001)
        XCTAssertEqual(tViewBacked.m42, 24, accuracy: 0.001)
    }

    func testWelcomeIntroAnimationZeroJumpContinuity() {
        let stageSize = WelcomeWindowController.windowSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: stageSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let stage = NSView(frame: NSRect(origin: .zero, size: stageSize))
        stage.wantsLayer = true
        let artwork = WelcomeArtworkView(reduceMotion: false)
        artwork.frame = NSRect(
            x: round((stageSize.width - WelcomeArtworkView.stageSize.width) * 0.5),
            y: stageSize.height - 20 - WelcomeArtworkView.stageSize.height,
            width: WelcomeArtworkView.stageSize.width,
            height: WelcomeArtworkView.stageSize.height
        )
        stage.addSubview(artwork)
        window.contentView = stage
        stage.layoutSubtreeIfNeeded()
        defer {
            artwork.stop()
            window.close()
        }

        XCTAssertTrue(artwork.hasSettledAcrylicMaterial)

        let introDelay: CFTimeInterval = 0.25
        let flightDelay: CFTimeInterval = 3.60
        let flightDuration: CFTimeInterval = 1.06
        let centerOffsetY = (stage.bounds.midY + 14) - artwork.frame.midY
        let startRef = CACurrentMediaTime()

        artwork.playHeroEntrance(
            fromCenterOffsetY: centerOffsetY,
            heroScale: 1.95,
            introDelay: introDelay,
            flightDelay: flightDelay,
            flightDuration: flightDuration,
            stageBounds: stage.bounds,
            force: true
        )

        guard let rootLayer = artwork.layer else {
            XCTFail("Expected layer-backed artwork view")
            return
        }

        // Check the artwork's animation endpoints and mask hierarchy, including animations on masks.
        var totalAnimationCount = 0
        var act1MaxEndOffset: CFTimeInterval = 0

        func auditAnimations(on layer: CALayer, insideMask: Bool = false) {
            if layer.mask != nil {
                XCTAssertFalse(insideMask, "Artwork layers must keep a flat mask hierarchy")
            }
            if let keys = layer.animationKeys() {
                for key in keys {
                    guard let anim = layer.animation(forKey: key) else { continue }
                    totalAnimationCount += 1
                    let effectiveDuration = anim.duration / Double(max(anim.speed, 0.001))
                    let endOffset = (anim.beginTime - startRef) + effectiveDuration
                    let isAct2OrPostLanding = key == "welcome.heroFlight"
                        || key == "welcome.iconSheenMove"
                        || key == "welcome.iconSheenOpacity"
                    if !isAct2OrPostLanding {
                        act1MaxEndOffset = max(act1MaxEndOffset, endOffset)
                    }
                    if let shape = layer as? CAShapeLayer, key.hasPrefix("welcome.wire") {
                        XCTAssertEqual(shape.shadowOpacity, 0, "Animated wireframe CAShapeLayer must not use dynamic alpha shadows")
                    }
                    if let shape = layer as? CAShapeLayer,
                       (key.contains("FaceRevealSweep") || key.contains("ReliefRevealSweep")) {
                        XCTAssertEqual(shape.lineCap, .round, "Ring reveal mask \(key) must use round end caps")
                        // Exact ring-width mask (~81.5-83.5px in 1024px space -> ~11.5-11.8pt at 144pt iconSize)
                        // preserves a true semicircular cap rather than a flat wide-mask cut.
                        XCTAssertLessThan(shape.lineWidth, 13.0, "Ring reveal mask \(key) lineWidth too wide for true round cap")
                    }

                    if let basic = anim as? CABasicAnimation {
                        switch basic.keyPath {
                        case "opacity":
                            if let toOpacity = (basic.toValue as? NSNumber)?.floatValue {
                                XCTAssertEqual(toOpacity, layer.opacity, accuracy: 0.001, "Opacity end mismatch on \(key)")
                            }
                        case "strokeEnd":
                            if let shape = layer as? CAShapeLayer,
                               let toStroke = (basic.toValue as? NSNumber)?.doubleValue {
                                XCTAssertEqual(CGFloat(toStroke), shape.strokeEnd, accuracy: 0.001, "strokeEnd mismatch on \(key)")
                            }
                        case "position.y":
                            if let toY = (basic.toValue as? NSNumber)?.doubleValue {
                                XCTAssertEqual(CGFloat(toY), layer.position.y, accuracy: 0.01, "position.y mismatch on \(key)")
                            }
                        case "transform":
                            if let toTransform = (basic.toValue as? NSValue)?.caTransform3DValue {
                                XCTAssertTrue(CATransform3DEqualToTransform(toTransform, layer.transform), "transform mismatch on \(key)")
                            }
                        default:
                            break
                        }
                    } else if let keyframe = anim as? CAKeyframeAnimation, keyframe.keyPath == "opacity" {
                        if let last = (keyframe.values?.last as? NSNumber)?.floatValue {
                            XCTAssertEqual(last, layer.opacity, accuracy: 0.001, "Keyframe final opacity mismatch on \(key)")
                        }
                    } else if let group = anim as? CAAnimationGroup {
                        for child in group.animations ?? [] {
                            guard let basic = child as? CABasicAnimation else { continue }
                            if basic.keyPath == "cornerRadius",
                               let toR = (basic.toValue as? NSNumber)?.doubleValue {
                                XCTAssertEqual(CGFloat(toR), layer.cornerRadius, accuracy: 0.01, "cornerRadius mismatch on \(key)")
                            }
                            if basic.keyPath == "bounds",
                               let toRect = (basic.toValue as? NSValue)?.rectValue {
                                XCTAssertEqual(toRect.width, layer.bounds.width, accuracy: 0.01, "bounds.width mismatch on \(key)")
                                XCTAssertEqual(toRect.height, layer.bounds.height, accuracy: 0.01, "bounds.height mismatch on \(key)")
                            }
                            if basic.keyPath == "position",
                               let toPt = (basic.toValue as? NSValue)?.pointValue {
                                XCTAssertEqual(toPt.x, layer.position.x, accuracy: 0.01, "position.x mismatch on \(key)")
                                XCTAssertEqual(toPt.y, layer.position.y, accuracy: 0.01, "position.y mismatch on \(key)")
                            }
                        }
                    }
                }
            }
            let childInsideMask = insideMask || (layer.mask != nil)
            if let mask = layer.mask {
                auditAnimations(on: mask, insideMask: childInsideMask)
            }
            layer.sublayers?.forEach { auditAnimations(on: $0, insideMask: childInsideMask) }
        }

        auditAnimations(on: rootLayer, insideMask: false)

        XCTAssertGreaterThan(totalAnimationCount, 20, "Expected layered intro choreography animations")
        // All Act 1 forming animations (including the damped Mint capstone spring) must finish
        // cleanly before Act 2 Hero Flight begins, avoiding both dead pauses and mid-flight pops.
        XCTAssertLessThan(act1MaxEndOffset, flightDelay, "Act 1 animations must settle before Act 2 flight begins")

        // Pixel-level final-frame continuity check: compare the presentation right after Act 2 landing
        // (`flightDelay + flightDuration + 0.02s`) against the resting settled model (`snapToSettledIcon`),
        // proving zero contour, position, or brightness jump on the final frames.
        window.orderBack(nil)
        rootLayer.speed = 0
        let postLandingBytes = captureStageBytes(stage: stage, artworkLayer: rootLayer, timeOffset: startRef + flightDelay + flightDuration + 0.02)
        let preSheenBytes = captureStageBytes(stage: stage, artworkLayer: rootLayer, timeOffset: startRef + flightDelay + flightDuration + 0.08)
        rootLayer.speed = 1
        rootLayer.timeOffset = 0

        if let renderDir = ProcessInfo.processInfo.environment["MOS_UI_RENDER_DIR"].map({ URL(fileURLWithPath: $0, isDirectory: true) }) {
            try? FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true)
            renderIntroFrameStrip(
                stage: stage,
                artworkLayer: rootLayer,
                startRef: startRef,
                to: renderDir.appendingPathComponent("welcome-intro-frames.png")
            )
            renderMaterialCloseups(
                stage: stage,
                artworkLayer: rootLayer,
                startRef: startRef,
                to: renderDir.appendingPathComponent("welcome-material-closeups.png")
            )
        }

        artwork.setReducedMotion(true) // snaps cleanly to settled resting model
        let settledBytes = captureStageBytes(stage: stage, artworkLayer: rootLayer, timeOffset: nil)
        XCTAssertEqual(postLandingBytes.count, settledBytes.count)
        let landingVsSettledDiff = meanRGBDiff(postLandingBytes, settledBytes)
        let preSheenVsSettledDiff = meanRGBDiff(preSheenBytes, settledBytes)
        XCTAssertLessThan(landingVsSettledDiff, 0.35, "Final landing frame must match settled icon with zero jump (diff=\(landingVsSettledDiff))")
        XCTAssertLessThan(preSheenVsSettledDiff, 0.35, "Pre-sheen frame must match settled icon with zero jump (diff=\(preSheenVsSettledDiff))")
    }

    private func captureStageBytes(stage: NSView, artworkLayer: CALayer, timeOffset: CFTimeInterval?) -> [UInt8] {
        if let timeOffset {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artworkLayer.timeOffset = timeOffset
            CATransaction.commit()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } else {
            CATransaction.flush()
        }
        let w = Int(stage.bounds.width)
        let h = Int(stage.bounds.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return bytes }
        ctx.setFillColor(NSColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if let root = stage.layer {
            (timeOffset != nil ? (root.presentation() ?? root) : root).render(in: ctx)
        }
        return bytes
    }

    private func meanRGBDiff(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        let count = min(lhs.count, rhs.count)
        guard count >= 4 else { return 0 }
        var sum = 0.0
        var pixels = 0
        var i = 0
        while i + 3 < count {
            sum += Double(abs(Int(lhs[i]) - Int(rhs[i])) + abs(Int(lhs[i + 1]) - Int(rhs[i + 1])) + abs(Int(lhs[i + 2]) - Int(rhs[i + 2]))) / 3.0
            pixels += 1
            i += 4
        }
        return sum / Double(max(pixels, 1))
    }

    private func renderMaterialCloseups(
        stage: NSView,
        artworkLayer: CALayer,
        startRef: CFTimeInterval,
        to url: URL
    ) {
        // Zoom tightly around the center-stage hero icon (Act 1) across round-cap ring sweeps and Mint spring drop.
        let timestamps: [CFTimeInterval] = [
            1.44, 1.50, 1.58, 1.68, 1.84,
            2.04, 2.28, 2.54, 2.90, 3.56
        ]
        let cols = 5
        let rows = 2
        let cell: CGFloat = 280
        let sheetW = Int(CGFloat(cols) * cell)
        let sheetH = Int(CGFloat(rows) * cell)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: sheetW,
            height: sheetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.12, blue: 0.16, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        // Crop window around center-stage icon (428×636, icon centered at (214, 332), ~220pt wide)
        let cropSize: CGFloat = 260
        let cropOrigin = CGPoint(x: stage.bounds.midX - cropSize * 0.5, y: stage.bounds.midY + 14 - cropSize * 0.5)
        let zoom = cell / cropSize

        artworkLayer.speed = 0
        for (index, elapsed) in timestamps.enumerated() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artworkLayer.timeOffset = startRef + elapsed
            CATransaction.commit()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))

            let col = index % cols
            let row = index / cols
            let x = CGFloat(col) * cell
            let y = CGFloat(rows - 1 - row) * cell

            ctx.saveGState()
            ctx.clip(to: CGRect(x: x, y: y, width: cell, height: cell))
            ctx.setFillColor(NSColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1.0).cgColor)
            ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
            ctx.translateBy(x: x - cropOrigin.x * zoom, y: y - cropOrigin.y * zoom)
            ctx.scaleBy(x: zoom, y: zoom)
            if let root = stage.layer {
                (root.presentation() ?? root).render(in: ctx)
            }
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: x + 0.5, y: y + 0.5, width: cell - 1, height: cell - 1))
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let label = String(format: "t = %.2fs", elapsed)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92)
            ]
            (label as NSString).draw(at: NSPoint(x: x + 10, y: y + 10), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        }
        artworkLayer.speed = 1
        artworkLayer.timeOffset = 0

        if let cgImage = ctx.makeImage() {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
        }
    }

    private func renderIntroFrameStrip(
        stage: NSView,
        artworkLayer: CALayer,
        startRef: CFTimeInterval,
        to url: URL
    ) {
        let timestamps: [CFTimeInterval] = [
            0.05, 0.55, 0.85, 1.15, 1.48,
            1.75, 2.02, 2.24, 2.45, 2.70,
            3.00, 3.35, 3.54, 3.92, 4.30,
            4.58, 4.63, 4.66, 4.72, 5.20
        ]
        let cols = 5
        let rows = (timestamps.count + cols - 1) / cols
        let cellW: CGFloat = 214
        let cellH: CGFloat = 318
        let sheetW = Int(CGFloat(cols) * cellW)
        let sheetH = Int(CGFloat(rows) * cellH)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: sheetW,
            height: sheetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.12, blue: 0.16, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        stage.window?.orderBack(nil)
        artworkLayer.speed = 0

        let scaleX = cellW / stage.bounds.width
        let scaleY = cellH / stage.bounds.height

        for (index, elapsed) in timestamps.enumerated() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artworkLayer.timeOffset = startRef + elapsed
            CATransaction.commit()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))

            let col = index % cols
            let row = index / cols
            let x = CGFloat(col) * cellW
            let y = CGFloat(rows - 1 - row) * cellH

            ctx.saveGState()
            ctx.clip(to: CGRect(x: x, y: y, width: cellW, height: cellH))
            ctx.setFillColor(NSColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1.0).cgColor)
            ctx.fill(CGRect(x: x, y: y, width: cellW, height: cellH))
            ctx.translateBy(x: x, y: y)
            ctx.scaleBy(x: scaleX, y: scaleY)
            if let root = stage.layer {
                (root.presentation() ?? root).render(in: ctx)
            }
            ctx.restoreGState()

            // Subtle cell border + timestamp label
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: x + 0.5, y: y + 0.5, width: cellW - 1, height: cellH - 1))
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let label = String(format: "t = %.2fs", elapsed)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.88)
            ]
            (label as NSString).draw(at: NSPoint(x: x + 8, y: y + 8), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        }

        artworkLayer.speed = 1
        artworkLayer.timeOffset = 0
        if let cgImage = ctx.makeImage() {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
        }
    }

    func testWelcomeSimulatedOSFallbacksAcrossLegacyVersions() {
        let parsedLegacy = WelcomeCapabilities.parse(arguments: [
            "Mos", "--mos-onboarding-preview", "--mos-simulate-macos=10.13", "--mos-preview-reduce-motion"
        ])
        XCTAssertEqual(parsedLegacy, WelcomeCapabilities.simulated(macOS: 10, 13, reduceMotion: true))
        XCTAssertFalse(parsedLegacy.supports(macOS: 10, 14))
        XCTAssertFalse(parsedLegacy.supports(macOS: 10, 15))
        XCTAssertFalse(parsedLegacy.supports(macOS: 11, 0))
        XCTAssertFalse(parsedLegacy.supports(macOS: 13, 0))
        XCTAssertTrue(parsedLegacy.shouldReduceMotion)

        let parsedMonterey = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=12.0"])
        XCTAssertTrue(parsedMonterey.supports(macOS: 11, 0))
        XCTAssertFalse(parsedMonterey.supports(macOS: 13, 0))

        let parsedSequoia = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=15"])
        XCTAssertTrue(parsedSequoia.supports(macOS: 13, 0))
        XCTAssertFalse(parsedSequoia.supports(macOS: 26, 0))

        let parsedTahoe = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=26.0"])
        XCTAssertTrue(parsedTahoe.supports(macOS: 13, 0))
        XCTAssertTrue(parsedTahoe.supports(macOS: 26, 0))
        XCTAssertFalse(parsedTahoe.usesSystemProtectionOverride)

        let parsed272 = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=27.2"])
        XCTAssertFalse(parsed272.usesSystemProtectionOverride)

        let parsed273 = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=27.3"])
        XCTAssertTrue(parsed273.usesSystemProtectionOverride)

        let parsed274 = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=27.4"])
        XCTAssertTrue(parsed274.usesSystemProtectionOverride)

        let presets: [(String, WelcomeCapabilities)] = [
            ("10.13", .simulated(macOS: 10, 13)),
            ("10.14", .simulated(macOS: 10, 14)),
            ("10.15", .simulated(macOS: 10, 15)),
            ("12.0", parsedMonterey),
            ("15.0", parsedSequoia),
            ("26.0", parsedTahoe),
            ("27.2", parsed272),
            ("27.3", parsed273),
            ("27.4", parsed274),
            ("10.13-reduced-motion", .simulated(macOS: 10, 13, reduceMotion: true))
        ]

        let renderDir = ProcessInfo.processInfo.environment["MOS_UI_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let renderDir {
            try? FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true)
        }

        for (tag, caps) in presets {
            WelcomeCapabilities.withCurrent(caps) {
                let controller = WelcomeViewController(initialAuthorized: false)
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: WelcomeWindowController.windowSize),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                if !caps.supports(macOS: 10, 14) {
                    window.appearance = NSAppearance(named: .aqua)
                }
                window.contentViewController = controller
                defer {
                    controller.finish()
                    window.close()
                }

                controller.view.layoutSubtreeIfNeeded()
                assertNoLayoutIssues(in: controller.view, path: "sim-\(tag)-unauth")
                guard let button = collectViews(of: WelcomeActionButton.self, in: controller.view).first else {
                    return XCTFail("Missing primary action on macOS \(tag)")
                }
                XCTAssertGreaterThanOrEqual(button.bounds.width, 268)
                XCTAssertEqual(button.bounds.height, 40)
                let fill = button.layer?.sublayers?.first { $0 is CAGradientLayer }
                XCTAssertEqual(fill?.cornerRadius, 9.5, "Unexpected button shape on macOS \(tag)")

                let featureRows = collectViews(of: WelcomeFeatureRowView.self, in: controller.view)
                XCTAssertEqual(featureRows.count, 3)
                let expectsSymbols = caps.supports(macOS: 11, 0)
                for row in featureRows {
                    XCTAssertEqual(row.isShowingIcon, expectsSymbols, "Unexpected feature icon state for \(tag)")
                }
                if let renderDir {
                    let isDark = WelcomeAppearance.isDark(in: controller.view)
                    writeWelcomeSnapshot(
                        controller.view,
                        dark: isDark,
                        to: renderDir.appendingPathComponent("welcome-sim-\(tag).png")
                    )
                }

                controller.updateAuthorization(true)
                controller.view.layoutSubtreeIfNeeded()
                assertNoLayoutIssues(in: controller.view, path: "sim-\(tag)-auth")
            }
        }
    }

    private func assertNoLayoutIssues(in view: NSView, path: String = "root",
                                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(view.hasAmbiguousLayout, "Ambiguous layout at \(path)", file: file, line: line)
        if let field = view as? NSTextField, !field.isHidden, !field.stringValue.isEmpty {
            XCTAssertFalse(field.isEditable, "Welcome text must not be editable at \(path)", file: file, line: line)
            XCTAssertFalse(field.isSelectable, "Welcome text must not be selectable at \(path)", file: file, line: line)
            XCTAssertGreaterThan(field.frame.width, 8, "Collapsed width at \(path): \(field.stringValue)", file: file, line: line)
            XCTAssertGreaterThan(field.frame.height, 8, "Collapsed height at \(path): \(field.stringValue)", file: file, line: line)
        }
        for (index, subview) in view.subviews.enumerated() {
            assertNoLayoutIssues(in: subview, path: "\(path)/\(index):\(type(of: subview))", file: file, line: line)
        }
    }

    private func collectViews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        if let match = root as? T {
            result.append(match)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectViews(of: type, in: subview))
        }
        return result
    }
}

final class KeyRecorderPermissionTests: XCTestCase {
    private var host: NSWindow!
    override func setUp() {
        super.setUp()
        host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                        styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
    }
    override func tearDown() {
        host.close()
        host = nil
        super.tearDown()
    }

    private final class Capture: RecordingEventCapture {
        var stops = 0
        var enabled = true
        func isRunning() -> Bool { enabled && stops == 0 }
        func stop() { stops += 1 }
    }

    private var captureHandler: Interceptor.Handler?

    private func makeRecorder() -> KeyRecorder {
        KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { true },
            createCapture: { [weak self] _, callback in self?.captureHandler = callback; return Capture() },
            beginHardwareRecording: { _ in }, endHardwareRecording: {}
        ))
    }

    // Feed only the test recorder. No events enter the system input stream.
    private func sendKey(_ code: UInt16, flags: CGEventFlags = [], repeatKey: Bool = false,
                         type: CGEventType = .keyDown) throws {
        let handler = try XCTUnwrap(captureHandler)
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.type = type
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
        let proxy = OpaquePointer(Unmanaged.passUnretained(self).toOpaque())
        _ = handler(proxy, type, event, nil)
        let delivered = expectation(description: "Recorder processed its queued event")
        DispatchQueue.main.async { delivered.fulfill() }
        wait(for: [delivered], timeout: 1)
    }

    private func click(_ type: NSEvent.EventType, in window: NSWindow, flags: NSEvent.ModifierFlags = [],
                       generatedByMos: Bool = false) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 20, y: 20), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        if generatedByMos {
            let raw = try XCTUnwrap(event.cgEvent)
            raw.setIntegerValueField(.eventSourceUserData, value: MosEventMarker.syntheticCustom)
            let marked = try XCTUnwrap(NSEvent(cgEvent: raw))
            XCTAssertTrue(marked.window === window)
            NSApp.sendEvent(marked)
        } else {
            NSApp.sendEvent(event)
        }
    }

    private func expectedHint(at count: Int, reason: KeyPopover.RecordingHint) -> String? {
        switch count {
        case 1...4: return nil
        case 5...9: return reason.localizedText
        default: return KeyPopover.RecordingHint.escape.localizedText
        }
    }

    func testPlainKeysGiveTheModifierHintOnFiveAndEscapeOnTen() throws {
        host.ignoresMouseEvents = true
        host.orderBack(nil)
        let recorder = makeRecorder()
        recorder.startRecording(from: host.contentView!)
        defer { recorder.stopRecording() }
        let popover = try XCTUnwrap(recorder.testingPopover)
        XCTAssertNil(popover.testingHintText)
        for n in 1...11 {
            try sendKey(0)
            for _ in 0..<2 { try sendKey(0, repeatKey: true) }
            XCTAssertEqual(popover.testingHintText, expectedHint(at: n, reason: .modifierFirst), "press \(n)")
            XCTAssertNotNil(popover.keyPreview.arrangedSubviews.last?.layer?.animation(forKey: "shakeWarning"))
            XCTAssertTrue(recorder.isRecording)
        }
        try sendKey(KeyCode.escape)
        XCTAssertFalse(recorder.isRecording)
    }

    func testPrimaryClicksKeepThePopoverOpenAndReachTheOriginatingWindow() throws {
        final class ClickView: NSView {
            var received: [NSEvent.EventType] = []
            var startOnMouseDown: ((NSView) -> Void)?
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func mouseDown(with event: NSEvent) {
                received.append(event.type)
                startOnMouseDown?(self)
                startOnMouseDown = nil
            }
            override func rightMouseDown(with event: NSEvent) { received.append(event.type) }
        }
        let target = ClickView(frame: try XCTUnwrap(host.contentView).bounds)
        host.contentView = target
        host.ignoresMouseEvents = true
        host.orderBack(nil)
        let recorder = makeRecorder()
        target.startOnMouseDown = { recorder.startRecording(from: $0) }
        try click(.leftMouseDown, in: host)
        defer { recorder.stopRecording() }
        let popover = try XCTUnwrap(recorder.testingPopover)
        XCTAssertTrue(popover.testingIsShown)
        XCTAssertNil(popover.testingHintText)
        XCTAssertEqual(target.received, [.leftMouseDown])
        var generatedEventsSeen = 0
        let monitor = try XCTUnwrap(NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
                generatedEventsSeen += 1
            }
            return event
        })
        defer { NSEvent.removeMonitor(monitor) }
        for _ in 0..<5 { try click(.rightMouseDown, in: host, generatedByMos: true) }
        XCTAssertEqual(generatedEventsSeen, 5)
        XCTAssertNil(popover.testingHintText)
        var inputs = target.received
        for n in 1...11 {
            if n == 4 { try sendKey(KeyCode.shiftL, flags: .maskShift, type: .flagsChanged) }
            if n == 6 { try sendKey(KeyCode.shiftL, type: .flagsChanged) }
            let type: NSEvent.EventType = n.isMultiple(of: 2) ? .rightMouseDown : .leftMouseDown
            let modifiers: NSEvent.ModifierFlags = n.isMultiple(of: 3) ? [.shift, .command] : []
            try click(type, in: host, flags: modifiers)
            inputs.append(type)
            XCTAssertEqual(popover.testingHintText, expectedHint(at: n, reason: .primaryButtons), "click \(n)")
            XCTAssertNotNil(popover.keyPreview.arrangedSubviews.last?.layer?.animation(forKey: "shakeWarning"))
            XCTAssertTrue(popover.testingIsShown)
            XCTAssertTrue(recorder.isRecording)
        }
        XCTAssertEqual(target.received, inputs)
        recorder.stopRecording()
        XCTAssertFalse(popover.testingIsShown)
        try click(.leftMouseDown, in: host)
        XCTAssertEqual(target.received.count, inputs.count + 1)
    }

    func testPrimaryClicksInsideTheBubbleCanBeFollowedByAFunctionKey() throws {
        final class Delegate: KeyRecorderDelegate {
            var codes: [UInt16] = []
            func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
                codes.append(event.code)
            }
        }
        host.ignoresMouseEvents = true
        host.orderBack(nil)
        let recorder = makeRecorder()
        let delegate = Delegate()
        recorder.delegate = delegate
        recorder.startRecording(from: host.contentView!)
        defer { recorder.stopRecording() }
        let popover = try XCTUnwrap(recorder.testingPopover)
        let bubbleWindow = try XCTUnwrap(popover.keyPreview.window)
        for _ in 0..<10 { try click(.rightMouseDown, in: bubbleWindow, flags: .option) }
        XCTAssertTrue(popover.testingIsShown)
        XCTAssertEqual(popover.testingHintText, KeyPopover.RecordingHint.escape.localizedText)
        XCTAssertTrue(delegate.codes.isEmpty)
        try sendKey(KeyCode.F1)
        XCTAssertEqual(delegate.codes, [KeyCode.F1])
        XCTAssertNil(popover.testingHintText)
    }

    func testChangingInputOrPressingAModifierStartsANewKeyboardStreak() throws {
        let recorder = makeRecorder()
        host.ignoresMouseEvents = true
        host.orderBack(nil)
        recorder.startRecording(from: host.contentView!)
        defer { recorder.stopRecording() }
        let popover = try XCTUnwrap(recorder.testingPopover)
        for _ in 0..<5 { try sendKey(0) }
        XCTAssertEqual(popover.testingHintText, KeyPopover.RecordingHint.modifierFirst.localizedText)
        try click(.rightMouseDown, in: host)
        XCTAssertNil(popover.testingHintText)
        for n in 1...5 {
            try sendKey(0)
            XCTAssertEqual(popover.testingHintText, expectedHint(at: n, reason: .modifierFirst))
        }
        try sendKey(KeyCode.shiftL, flags: .maskShift, type: .flagsChanged)
        XCTAssertNil(popover.testingHintText)
        try sendKey(KeyCode.shiftL, type: .flagsChanged)
        for _ in 0..<4 { try sendKey(0) }
        XCTAssertNil(popover.testingHintText)
        try sendKey(0, flags: .maskShift)
        XCTAssertNil(popover.keyPreview.arrangedSubviews.last?.layer?.animation(forKey: "shakeWarning"))
        XCTAssertNil(popover.testingHintText)
    }

    func testEndingTheBindingContextReleasesCaptureAndResetsHints() throws {
        let recorder = makeRecorder()
        for (name, object): (Notification.Name, AnyObject) in [
            (NSApplication.didResignActiveNotification, NSApp), (NSWindow.willMiniaturizeNotification, host),
            (NSWindow.willCloseNotification, host)
        ] {
            recorder.startRecording(from: host.contentView!)
            let popover = try XCTUnwrap(recorder.testingPopover)
            XCTAssertNil(popover.testingHintText)
            for _ in 0..<5 { try sendKey(0) }
            XCTAssertEqual(popover.testingHintText, KeyPopover.RecordingHint.modifierFirst.localizedText)
            NotificationCenter.default.post(name: name, object: object)
            XCTAssertFalse(recorder.isRecording)
        }
    }

    func testDelayedDisableNoticeKeepsEnabledCaptureUntilItActuallyStops() throws {
        let capture = Capture()
        var handler: Interceptor.Handler?
        let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { true }, createCapture: { _, callback in handler = callback; return capture },
            beginHardwareRecording: { _ in }, endHardwareRecording: {}
        ))
        recorder.startRecording(from: host.contentView!)
        let callback = try XCTUnwrap(handler)
        let proxy = OpaquePointer(Unmanaged.passUnretained(capture).toOpaque())
        let event = try XCTUnwrap(CGEvent(source: nil))

        _ = callback(proxy, .tapDisabledByUserInput, event, nil)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(capture.stops, 0)

        capture.enabled = false
        _ = callback(proxy, .tapDisabledByTimeout, event, nil)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(capture.stops, 1)
    }

    func testBindingRecorderIgnoresPrimaryClicksAndCanStillRecordMiddleClick() throws {
        final class Delegate: KeyRecorderDelegate {
            var events: [InputEvent] = []
            func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
                events.append(event)
            }
        }
        var mask: CGEventMask = 0
        let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { true }, createCapture: { requested, _ in mask = requested; return Capture() },
            beginHardwareRecording: { _ in }, endHardwareRecording: {}
        ))
        let delegate = Delegate()
        recorder.delegate = delegate
        recorder.startRecording(from: host.contentView!)
        defer { recorder.stopRecording() }

        let primaryMask = UInt64(1) << CGEventType.leftMouseDown.rawValue | UInt64(1) << CGEventType.rightMouseDown.rawValue
        XCTAssertEqual(mask & primaryMask, 0)
        XCTAssertNotEqual(mask & (UInt64(1) << CGEventType.otherMouseDown.rawValue), 0)
        for flags: CGEventFlags in [[], .maskShift, .maskCommand, .maskAlternate, .maskControl, [.maskCommand, .maskShift]] {
            for (code, type) in [(0, CGEventType.leftMouseDown), (1, .rightMouseDown)] {
                let click = try XCTUnwrap(CGEvent(source: nil))
                click.type = type
                click.flags = flags
                click.setIntegerValueField(.mouseEventButtonNumber, value: Int64(code))
                XCTAssertFalse(click.isRecordable)
                NotificationCenter.default.post(name: KeyRecorder.FINISH_NOTI_NAME, object: click)
            }
            for code: UInt16 in [1003, 1004] {
                let click = InputEvent(type: .mouse, code: code, modifiers: flags, phase: .down, source: .hidPP, device: nil)
                NotificationCenter.default.post(name: LogiCenter.buttonEventRelay, object: nil, userInfo: ["event": click])
            }
        }
        XCTAssertTrue(delegate.events.isEmpty)
        XCTAssertTrue(recorder.isRecording)
        let middle = try XCTUnwrap(CGEvent(source: nil))
        middle.type = .otherMouseDown
        middle.flags = .maskCommand
        middle.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        NotificationCenter.default.post(name: KeyRecorder.FINISH_NOTI_NAME, object: middle)
        XCTAssertEqual(delegate.events.map(\.code), [2])
        XCTAssertTrue(delegate.events.first?.modifiers.contains(.maskCommand) == true)
    }

    func testScrollHotkeyAndCustomActionKeepTheirOriginalFifthPressEscapeHint() throws {
        for mode: KeyRecordingMode in [.singleKey, .adaptive] {
            let recorder = makeRecorder()
            recorder.startRecording(from: host.contentView!, mode: mode)
            defer { recorder.stopRecording() }
            let popover = try XCTUnwrap(recorder.testingPopover)
            let click = try XCTUnwrap(CGEvent(source: nil))
            click.type = .leftMouseDown
            click.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            for n in 1...5 {
                NotificationCenter.default.post(name: KeyRecorder.FINISH_NOTI_NAME, object: click)
                XCTAssertEqual(popover.testingHintText, n < 5 ? nil : KeyPopover.RecordingHint.escape.localizedText)
            }
            let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
            NotificationCenter.default.post(name: KeyRecorder.FINISH_NOTI_NAME, object: key)
            XCTAssertEqual(popover.testingHintText, KeyPopover.RecordingHint.escape.localizedText)
        }
    }

    func testHardwareRecordingScopeAndCustomRightClickOutput() throws {
        final class Delegate: KeyRecorderDelegate {
            var codes: [UInt16] = []
            func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
                codes.append(event.code)
            }
        }
        for mode: KeyRecordingMode in [.combination, .adaptive] {
            let started = expectation(description: "Hardware recorder started")
            var mask: CGEventMask = 0
            let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
                isAuthorized: { true }, createCapture: { requested, _ in mask = requested; return Capture() },
                beginHardwareRecording: { includesPrimary in
                    XCTAssertEqual(includesPrimary, mode == .adaptive)
                    started.fulfill()
                }, endHardwareRecording: {}
            ))
            let delegate = Delegate()
            recorder.delegate = delegate
            recorder.startRecording(from: host.contentView!, mode: mode)
            defer { recorder.stopRecording() }
            wait(for: [started], timeout: 1)
            let rightMask = UInt64(1) << CGEventType.rightMouseDown.rawValue
            XCTAssertEqual(mask & rightMask != 0, mode == .adaptive)
            let event = try XCTUnwrap(CGEvent(source: nil))
            event.type = .rightMouseDown
            event.flags = .maskShift
            event.setIntegerValueField(.mouseEventButtonNumber, value: 1)
            NotificationCenter.default.post(name: KeyRecorder.FINISH_NOTI_NAME, object: event)
            XCTAssertEqual(delegate.codes, mode == .adaptive ? [1] : [])
        }
    }

    func testRevocationCancelsCaptureAndQueuedHardwareStart() {
        let capture = Capture()
        var starts = 0
        var ends = 0
        let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { true }, createCapture: { _, _ in capture },
            beginHardwareRecording: { _ in starts += 1 }, endHardwareRecording: { ends += 1 }
        ))
        recorder.startRecording(from: host.contentView!)
        XCTAssertTrue(recorder.isRecording)
        NotificationCenter.default.post(name: .mosInputPermissionChanged, object: nil)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(capture.stops, 1)
        XCTAssertEqual(ends, 1)
        recorder.stopRecording()
        XCTAssertEqual(ends, 1)
        let drained = expectation(description: "Queued hardware start drained")
        DispatchQueue.main.async {
            XCTAssertEqual(starts, 0)
            drained.fulfill()
        }
        wait(for: [drained], timeout: 1)
    }

    func testCaptureCreationFailureCleansRecordingState() {
        var ends = 0
        let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { true }, createCapture: { _, _ in throw Interceptor.InterceptorError.eventTapCreationFailed },
            beginHardwareRecording: { _ in }, endHardwareRecording: { ends += 1 }
        ))
        recorder.startRecording(from: host.contentView!)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(ends, 1)
    }

    func testDeniedPermissionDoesNotCreateCapture() {
        var creations = 0
        let recorder = KeyRecorder(environment: KeyRecorderEnvironment(
            isAuthorized: { false }, createCapture: { _, _ in creations += 1; return Capture() },
            beginHardwareRecording: { _ in }, endHardwareRecording: {}
        ))
        recorder.startRecording(from: host.contentView!)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(creations, 0)
    }
}

final class OnboardingExtrasTests: XCTestCase {
    func testOptionalBundleLoadsAndCelebrationReleasesWindows() throws {
        guard #available(macOS 13, *) else { throw XCTSkip("Optional onboarding bundle requires macOS 13") }
        let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL?.appendingPathComponent("MosOnboardingExtras.bundle"))
        let bundle = try XCTUnwrap(Bundle(url: url))
        XCTAssertTrue(bundle.load())
        let type = try XCTUnwrap(NSClassFromString("MosOnboardingExtras") as? NSObject.Type)
        let extras = type.init()
        XCTAssertTrue(extras.responds(to: NSSelectorFromString("authorize:")))
        let keyWindow = NSApp.keyWindow
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        _ = extras.perform(NSSelectorFromString("celebrate"))
        let created = NSApp.windows.filter { !existing.contains(ObjectIdentifier($0)) && $0.isVisible }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(created.isEmpty)
        } else {
            XCTAssertEqual(created.count, NSScreen.screens.count)
            for window in created {
                XCTAssertTrue(window.ignoresMouseEvents)
                XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllApplications))
                XCTAssertFalse(window.canBecomeKey)
                XCTAssertFalse(window.canBecomeMain)
            }
        }
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        _ = extras.perform(NSSelectorFromString("finish"))
        XCTAssertTrue(created.allSatisfy { !$0.isVisible && $0.contentView == nil })
    }

    func testGuideGuardPolicyHandlesSheetOcclusionStageManagerAndUpgradeNoOp() throws {
        guard #available(macOS 13, *) else { throw XCTSkip("Optional onboarding bundle requires macOS 13") }
        let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL?.appendingPathComponent("MosOnboardingExtras.bundle"))
        let bundle = try XCTUnwrap(Bundle(url: url))
        XCTAssertTrue(bundle.load())
        let type = try XCTUnwrap(NSClassFromString("MosOnboardingExtras") as? NSObject.Type)
        let extras = type.init()
        let selector = NSSelectorFromString("evaluateGuardPolicyForTests:")
        XCTAssertTrue(extras.responds(to: selector))

        func evaluate(_ payload: [String: Any]) throws -> Bool {
            let result = try XCTUnwrap(extras.perform(selector, with: payload as NSDictionary)?.takeUnretainedValue() as? NSNumber)
            return result.boolValue
        }

        let settingsWindow: [String: Any] = [
            "windowID": 100,
            "ownerPID": 48373,
            "ownerBundleIdentifier": "com.apple.systempreferences",
            "layer": 0,
            "alpha": 1.0,
            "bounds": NSValue(rect: CGRect(x: 510, y: 109, width: 740, height: 816)),
        ]
        let hostedPaneWindow: [String: Any] = [
            "windowID": 101,
            "ownerPID": 48377,
            "ownerBundleIdentifier": "com.apple.settings.PrivacySecurity.extension",
            "layer": 0,
            "alpha": 1.0,
            "bounds": NSValue(rect: CGRect(x: 510, y: 109, width: 740, height: 816)),
        ]
        let panelBelowSettings = CGRect(x: 740, y: 928, width: 510, height: 100)

        // 1. Launching System Settings while Mos is still frontmost must keep guide open.
        XCTAssertFalse(try evaluate([
            "hasObservedSettingsActive": false,
            "frontmostBundleIdentifier": "com.caldis.Mos",
            "frontmostPID": 100,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [settingsWindow, hostedPaneWindow],
        ]))

        // 2. Normal System Settings + hosted pane with no sheet keeps guide open.
        XCTAssertFalse(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.systempreferences",
            "frontmostPID": 48373,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [settingsWindow, hostedPaneWindow],
        ]))

        // 3. System Settings dragged near screen bottom (panel clamped upward over hosted pane) must NOT false-close.
        let panelClampedOverHostedPane = CGRect(x: 740, y: 840, width: 510, height: 100)
        XCTAssertFalse(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.systempreferences",
            "frontmostPID": 48373,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelClampedOverHostedPane),
            "windows": [settingsWindow, hostedPaneWindow],
        ]))

        // 4. NSOpenPanel ("Choose App...") must keep guide open so Copy App Path remains usable.
        let openPanelWindow: [String: Any] = [
            "windowID": 102,
            "ownerPID": 48999,
            "ownerBundleIdentifier": "com.apple.appkit.xpc.openAndSavePanelService",
            "layer": 0,
            "alpha": 1.0,
            "bounds": NSValue(rect: CGRect(x: 520, y: 200, width: 720, height: 850)),
        ]
        XCTAssertFalse(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.systempreferences",
            "frontmostPID": 48373,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [settingsWindow, hostedPaneWindow, openPanelWindow],
        ]))

        // 5. macOS 27.4 tall System & App Protection Override confirmation sheet occluding panel closes guide.
        let overrideSheetWindow: [String: Any] = [
            "windowID": 201,
            "ownerPID": 48377,
            "ownerBundleIdentifier": "com.apple.settings.PrivacySecurity.extension",
            "layer": 0,
            "alpha": 1.0,
            "bounds": NSValue(rect: CGRect(x: 610, y: 150, width: 540, height: 915)),
        ]
        XCTAssertTrue(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.systempreferences",
            "frontmostPID": 48373,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [settingsWindow, hostedPaneWindow, overrideSheetWindow],
        ]))

        // 6. Future PermissionFlow release placing panel above/beside Settings (no sheet overlap) stays untouched.
        let panelAboveSettings = CGRect(x: 740, y: 40, width: 510, height: 60)
        XCTAssertFalse(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.systempreferences",
            "frontmostPID": 48373,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelAboveSettings),
            "windows": [settingsWindow, hostedPaneWindow, overrideSheetWindow],
        ]))

        // 7. Switching back to Mos after System Settings was active closes guide immediately.
        XCTAssertTrue(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.caldis.Mos",
            "frontmostPID": 100,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [settingsWindow, hostedPaneWindow],
        ]))

        // 8. Switching to a third app in Stage Manager shrinks System Settings to a thumbnail -> closes guide.
        let stageManagerThumbnail: [String: Any] = [
            "windowID": 100,
            "ownerPID": 48373,
            "ownerBundleIdentifier": "com.apple.systempreferences",
            "layer": 0,
            "alpha": 1.0,
            "bounds": NSValue(rect: CGRect(x: 15, y: 546, width: 73, height: 116)),
        ]
        XCTAssertTrue(try evaluate([
            "hasObservedSettingsActive": true,
            "frontmostBundleIdentifier": "com.apple.finder",
            "frontmostPID": 500,
            "ownPID": 100,
            "guidePanelBounds": NSValue(rect: panelBelowSettings),
            "windows": [stageManagerThumbnail],
        ]))
    }
}
