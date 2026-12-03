import XCTest
import Cocoa
@testable import Mos_Debug

final class InputPermissionProbeTests: XCTestCase {
    func testFreshChildExitStatusControlsAuthorization() {
        func shell(_ script: String) -> InputPermissionProbe.Result {
            InputPermissionProbe.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                     arguments: ["-c", script], timeout: .seconds(1))
        }
        for access in [InputPermissionProbe.Access.granted, .denied, .notDetermined] {
            XCTAssertEqual(shell("exit \(access.rawValue)"), .access(access))
        }
        for outcome in [shell("exit 1"), shell("kill -TERM $$"),
                        InputPermissionProbe.run(executable: URL(fileURLWithPath: "/usr/bin/MosMissingProbe"),
                                                 arguments: [], timeout: .seconds(1))] {
            guard case .unavailable = outcome else { return XCTFail("Unexpected decision: \(outcome)") }
        }
    }

    func testSuccessfulChildIsRecognizedWhenItsExitNotificationIsLate() {
        let queue = DispatchQueue(label: "MosTests.delayed-exit-notification")
        queue.suspend()
        defer { queue.resume() }
        let result = InputPermissionProbe.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["0.05"],
                                              timeout: .milliseconds(350), exitNotificationQueue: queue)
        XCTAssertEqual(result, .access(.granted))
    }

    func testTimedOutChildIsReapedBeforeTheNextProbe() throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let started = ProcessInfo.processInfo.systemUptime
        let script = "printf '%s' \"$$\" > \"$1\"; exec /bin/sleep 30"
        let result = InputPermissionProbe.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                              arguments: ["-c", script, "probe-test", pidFile.path],
                                              timeout: .milliseconds(250))
        XCTAssertEqual(result, .unavailable("helper timed out"))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertEqual(InputPermissionProbe.run(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                                arguments: [], timeout: .seconds(1)), .access(.granted))
    }
}

final class InputPermissionGateTests: XCTestCase {
    func testRevocationReleasesEveryInputResourceBeforeReturning() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(access: .granted, at: 0)
        var active = 0
        for _ in 0..<4 {
            XCTAssertNotNil(gate.register(activate: { active += 1 }, release: { active -= 1 }))
        }
        XCTAssertTrue(gate.update(access: .denied, at: 1))
        XCTAssertEqual(active, 0)
        XCTAssertFalse(gate.update(access: .denied, at: 2))
        XCTAssertEqual(active, 0)
    }

    func testBlockedPermissionProbeExpiresLease() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(access: .granted, at: 10)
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
        gate.update(access: .granted, at: 0)
        _ = gate.register(activate: { activations += 1 }, release: {})
        gate.update(access: .denied, at: 1)
        gate.update(access: .granted, at: 2)
        XCTAssertEqual(activations, 1)
        XCTAssertNotNil(gate.register(activate: { activations += 1 }, release: {}))
        XCTAssertEqual(activations, 2)
    }

    func testRevocationAllowsPassthroughWhileResourceTeardownIsStillRunning() {
        let gate = InputPermissionGate(leaseDuration: 2)
        gate.update(access: .granted, at: 0)
        let releaseStarted = DispatchSemaphore(value: 0)
        let finishRelease = DispatchSemaphore(value: 0)
        _ = gate.register(activate: {}, release: {
            releaseStarted.signal()
            _ = finishRelease.wait(timeout: .now() + 2)
        })
        DispatchQueue.global().async { gate.update(access: .denied, at: 1) }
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
        gate.update(access: .granted, at: 0)
        var releases = 0
        let id = gate.register(activate: {}, release: { releases += 1 })!
        gate.remove(id)
        gate.update(access: .denied, at: 1)
        XCTAssertEqual(releases, 0)
    }
}

final class InputPermissionMonitorTests: XCTestCase {
    func testTimedOutProbeFollowedByGrantKeepsTheSameResource() throws {
        let notifications = NotificationCenter()
        let firstGrant = expectation(description: "Initial grant published")
        let checkedAgain = expectation(description: "Checked again after child timeout")
        let released = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.35, sample: { timeout in
            calls += 1
            if calls == 2 {
                return InputPermissionProbe.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                               arguments: ["3"], timeout: .milliseconds(Int(timeout * 1000)))
            }
            if calls == 3 { checkedAgain.fulfill() }
            return .access(.granted)
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            if monitor.isAuthorized { firstGrant.fulfill() }
        }
        defer { monitor.stop() }
        monitor.start()
        wait(for: [firstGrant], timeout: 2)
        notifications.removeObserver(observer)
        let firstExpiry = try XCTUnwrap(monitor.gate.expiresAt)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        wait(for: [checkedAgain], timeout: 3)
        let pastFirstExpiry = max(0, firstExpiry - ProcessInfo.processInfo.systemUptime) + 0.1
        XCTAssertEqual(released.wait(timeout: .now() + pastFirstExpiry), .timedOut)
        XCTAssertGreaterThan(try XCTUnwrap(monitor.gate.expiresAt), firstExpiry)
    }

    func testSlowSuccessfulChildrenCanRenewWithoutDroppingInput() throws {
        let notifications = NotificationCenter()
        let initial = expectation(description: "Cold helper grants access")
        let second = expectation(description: "Next slow helper also exits successfully")
        let released = DispatchSemaphore(value: 0)
        var calls = 0
        let monitor = InputPermissionMonitor(probeInterval: 2, sample: { timeout in
            calls += 1
            let reading = InputPermissionProbe.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                  arguments: ["1.1"], timeout: .milliseconds(Int(timeout * 1000)))
            if calls == 2 {
                XCTAssertEqual(reading, .access(.granted))
                second.fulfill()
            }
            return reading
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            if monitor.isAuthorized { initial.fulfill() }
        }
        defer { monitor.stop() }
        monitor.start()
        wait(for: [initial], timeout: 3)
        notifications.removeObserver(observer)
        let firstExpiry = try XCTUnwrap(monitor.gate.expiresAt)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        wait(for: [second], timeout: 4)
        let pastFirstExpiry = max(0, firstExpiry - ProcessInfo.processInfo.systemUptime) + 0.1
        XCTAssertEqual(released.wait(timeout: .now() + pastFirstExpiry), .timedOut)
        XCTAssertGreaterThan(try XCTUnwrap(monitor.gate.expiresAt), firstExpiry)
    }

    func testIndeterminateReadingsCannotExtendTheLeaseOrReportRevocation() {
        let notifications = NotificationCenter()
        let initial = expectation(description: "Granted")
        let expired = expectation(description: "Last grant expires")
        let recovered = expectation(description: "A fresh grant restores access")
        let allowRecovery = DispatchSemaphore(value: 0)
        var calls = 0
        var grants = 0
        let monitor = InputPermissionMonitor(probeInterval: 0.2, sample: { _ in
            calls += 1
            if calls == 1 || allowRecovery.wait(timeout: .now()) == .success { return .access(.granted) }
            return calls.isMultiple(of: 2) ? .access(.notDetermined) : .unavailable("helper timed out")
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            XCTAssertNotEqual(monitor.access, .denied)
            if monitor.isAuthorized {
                grants += 1
                (grants == 1 ? initial : recovered).fulfill()
            }
        }
        defer {
            notifications.removeObserver(observer)
            monitor.stop()
        }
        monitor.start()
        wait(for: [initial], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: {
            XCTAssertNil(monitor.access)
            expired.fulfill()
        }))
        wait(for: [expired], timeout: 3)
        XCTAssertFalse(monitor.isAuthorized)
        allowRecovery.signal()
        wait(for: [recovered], timeout: 2)
    }

    func testExplicitDenialReleasesInputBeforeLeaseExpiry() throws {
        let notifications = NotificationCenter()
        let initial = expectation(description: "Initial grant")
        let denied = expectation(description: "Explicit denial published")
        let released = DispatchSemaphore(value: 0)
        var first = true
        let monitor = InputPermissionMonitor(probeInterval: 0.25, sample: { _ in
            defer { first = false }
            return .access(first ? .granted : .denied)
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            if monitor.isAuthorized { initial.fulfill() }
            if monitor.access == .denied { denied.fulfill() }
        }
        defer {
            notifications.removeObserver(observer)
            monitor.stop()
        }
        monitor.start()
        wait(for: [initial], timeout: 2)
        let firstExpiry = try XCTUnwrap(monitor.gate.expiresAt)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.signal() }))
        wait(for: [denied], timeout: 2)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime, firstExpiry)
        XCTAssertEqual(released.wait(timeout: .now()), .success)
    }

    func testAuthorizedMonitorStartsProbesThreeSecondsApart() {
        let notifications = NotificationCenter()
        let authorized = expectation(description: "First probe authorizes input")
        let probesStarted = expectation(description: "Two probes start")
        probesStarted.expectedFulfillmentCount = 2
        let lock = NSLock()
        var startTimes: [TimeInterval] = []
        let monitor = InputPermissionMonitor(sample: { _ in
            lock.lock()
            startTimes.append(ProcessInfo.processInfo.systemUptime)
            lock.unlock()
            probesStarted.fulfill()
            return .access(.granted)
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            XCTAssertTrue(monitor.isAuthorized)
            authorized.fulfill()
        }
        defer { notifications.removeObserver(observer) }

        monitor.start()
        wait(for: [authorized, probesStarted], timeout: 6)
        XCTAssertTrue(monitor.isAuthorized)
        monitor.stop()

        lock.lock()
        let times = startTimes
        lock.unlock()
        XCTAssertEqual(times.count, 2)
        if times.count == 2 {
            XCTAssertGreaterThanOrEqual(times[1] - times[0], 2.99)
        }
        XCTAssertEqual(monitor.gate.leaseDuration, 4.25, accuracy: 0.001)
    }

    func testBlockedProbeReleasesTapAtLeaseExpiry() {
        let notifications = NotificationCenter()
        let authorized = expectation(description: "First probe authorizes input")
        let blocked = expectation(description: "Second probe blocks")
        let released = expectation(description: "Lease releases tap before the probe returns")
        let unblock = DispatchSemaphore(value: 0)
        var firstProbe = true
        let monitor = InputPermissionMonitor(probeInterval: 0.25, sample: { _ in
            if firstProbe {
                firstProbe = false
                return .access(.granted)
            }
            blocked.fulfill()
            _ = unblock.wait(timeout: .now() + 5)
            return .access(.denied)
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            if monitor.isAuthorized { authorized.fulfill() }
        }
        defer {
            monitor.stop()
            unblock.signal()
            notifications.removeObserver(observer)
        }

        monitor.start()
        wait(for: [authorized], timeout: 2)
        XCTAssertNotNil(monitor.gate.register(activate: {}, release: { released.fulfill() }))
        wait(for: [blocked, released], timeout: 3, enforceOrder: true)
        XCTAssertFalse(monitor.isAuthorized)
    }

    func testStoppedMonitorDiscardsAnInFlightGrant() {
        let notifications = NotificationCenter()
        let started = expectation(description: "Probe starts")
        let returning = expectation(description: "Probe returns a grant")
        let published = expectation(description: "Stopped monitor publishes a change")
        published.isInverted = true
        let unblock = DispatchSemaphore(value: 0)
        let monitor = InputPermissionMonitor(sample: { _ in
            started.fulfill()
            _ = unblock.wait(timeout: .now() + 5)
            returning.fulfill()
            return .access(.granted)
        }, notificationCenter: notifications)
        let observer = notifications.addObserver(forName: .mosInputPermissionChanged, object: nil, queue: nil) { _ in
            published.fulfill()
        }
        defer {
            monitor.stop()
            unblock.signal()
            notifications.removeObserver(observer)
        }

        monitor.start()
        wait(for: [started], timeout: 2)
        monitor.stop()
        unblock.signal()
        wait(for: [returning], timeout: 2)
        wait(for: [published], timeout: 0.25)
        XCTAssertFalse(monitor.isAuthorized)
    }
}

final class InputPermissionFeedbackTests: XCTestCase {
    func testInterruptedChecksNeverAnnounceRevocationAndInitialSetupStillOpens() {
        var feedback = InputPermissionFeedback()
        XCTAssertNil(feedback.update(access: nil))
        XCTAssertEqual(feedback.update(access: .notDetermined), .welcome)
        XCTAssertNil(feedback.update(access: .notDetermined))
        XCTAssertNil(feedback.update(access: .granted))
        XCTAssertNil(feedback.update(access: nil))
        XCTAssertNil(feedback.update(access: .notDetermined))
        XCTAssertEqual(feedback.update(access: .denied), .pausedToast)
    }

    func testFirstDeniedSampleShowsWelcomeOnce() {
        var feedback = InputPermissionFeedback()
        XCTAssertEqual(feedback.update(access: .denied), .welcome)
        XCTAssertNil(feedback.update(access: .denied))
        XCTAssertNil(feedback.update(access: .granted))
        XCTAssertEqual(feedback.update(access: .denied), .pausedToast)
    }

    func testRevocationShowsToastOnceUntilPermissionRecovers() {
        var feedback = InputPermissionFeedback()
        XCTAssertNil(feedback.update(access: .granted))
        XCTAssertEqual(feedback.update(access: .denied), .pausedToast)
        XCTAssertNil(feedback.update(access: .denied))
        XCTAssertNil(feedback.update(access: .granted))
        XCTAssertEqual(feedback.update(access: .denied), .pausedToast)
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
        artwork.triggerSuccessPulse()
        XCTAssertTrue(artwork.isVectorArtworkVisible)
        artwork.setReducedMotion(true)
        XCTAssertTrue(artwork.isVectorArtworkVisible)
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

    func testWelcomeSimulatedOSFallbacksAcrossLegacyVersions() {
        let parsedLegacy = WelcomeCapabilities.parse(arguments: [
            "Mos", "--mos-onboarding-preview", "--mos-simulate-macos=10.13", "--mos-preview-reduce-motion"
        ])
        XCTAssertEqual(parsedLegacy, WelcomeCapabilities.simulated(macOS: 10, 13, reduceMotion: true))
        XCTAssertFalse(parsedLegacy.supports(macOS: 10, 14))
        XCTAssertFalse(parsedLegacy.supports(macOS: 10, 15))
        XCTAssertFalse(parsedLegacy.supports(macOS: 11, 0))
        XCTAssertFalse(parsedLegacy.supports(macOS: 13, 0))
        XCTAssertFalse(parsedLegacy.isLiquidGlassOS)
        XCTAssertTrue(parsedLegacy.shouldReduceMotion)

        let parsedMonterey = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=12.0"])
        XCTAssertTrue(parsedMonterey.supports(macOS: 11, 0))
        XCTAssertFalse(parsedMonterey.supports(macOS: 13, 0))
        XCTAssertFalse(parsedMonterey.isLiquidGlassOS)

        let parsedSequoia = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=15"])
        XCTAssertTrue(parsedSequoia.supports(macOS: 13, 0))
        XCTAssertFalse(parsedSequoia.isLiquidGlassOS)

        let parsedTahoe = WelcomeCapabilities.parse(arguments: ["--mos-simulate-macos=26.0"])
        XCTAssertTrue(parsedTahoe.supports(macOS: 13, 0))
        XCTAssertTrue(parsedTahoe.isLiquidGlassOS)

        let presets: [(String, WelcomeCapabilities)] = [
            ("10.13", .simulated(macOS: 10, 13)),
            ("10.14", .simulated(macOS: 10, 14)),
            ("10.15", .simulated(macOS: 10, 15)),
            ("12.0", .simulated(macOS: 12, 0)),
            ("15.0", .simulated(macOS: 15, 0)),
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
}
