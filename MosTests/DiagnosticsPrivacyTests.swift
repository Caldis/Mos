import CoreGraphics
import XCTest
@testable import Mos_Debug

final class DiagnosticsPrivacyTests: XCTestCase {

    override func tearDown() {
        DiagnosticCaptureController.shared.disable()
        ScrollMonitorTrace.setSharedRecording(false, for: .monitorWindow)
        ScrollMonitorTrace.setSharedRecording(false, for: .diagnosticCapture)
        super.tearDown()
    }

    // MARK: - Opt-In Gate & Auto-Expiry

    func testDisabledByDefaultAndRefusesDoctorAndCapture() {
        let trace = ScrollMonitorTrace()
        let controller = DiagnosticCaptureController(trace: trace, autoDisableInterval: 60)

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)

        if case .success = controller.buildDoctorSnapshot() {
            XCTFail("doctor must fail while diagnostic capture is off")
        }
        if case let .failure(error) = controller.startCapture(seconds: 5, scope: .scroll, installMouseTap: false) {
            XCTAssertTrue(error.message.contains("Mos Preferences -> General -> Agent Integration"))
        } else {
            XCTFail("capture must fail while diagnostic capture is off")
        }
    }

    func testAutoExpiryDisablesCaptureAndStopsFlag() {
        let trace = ScrollMonitorTrace()
        var currentTime = Date(timeIntervalSince1970: 1_000)
        let controller = DiagnosticCaptureController(
            trace: trace,
            autoDisableInterval: 300,
            nowProvider: { currentTime }
        )

        controller.setEnabledFromUI(true)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(controller.statusPayload()["expiresInSeconds"] as? Int, 300)

        currentTime = currentTime.addingTimeInterval(299)
        controller.expireIfNeeded()
        XCTAssertTrue(controller.isEnabled)

        currentTime = currentTime.addingTimeInterval(2)
        controller.expireIfNeeded()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(controller.statusPayload()["expiresInSeconds"] is NSNull)
    }

    func testSharedFastFlagStaysFalseWhenEnabledIdleAndResetsAfterCapture() throws {
        ScrollMonitorTrace.setSharedRecording(false, for: .monitorWindow)
        ScrollMonitorTrace.setSharedRecording(false, for: .diagnosticCapture)

        let controller = DiagnosticCaptureController.shared
        controller.disable()
        XCTAssertFalse(ScrollMonitorTrace.isRecording)

        // Turning the switch ON must NOT flip MosMonitorIsRecording() on while idle.
        controller.setEnabledFromUI(true)
        XCTAssertFalse(ScrollMonitorTrace.isRecording, "Idle opt-in must keep MosMonitorIsRecording() false")

        let startResult = controller.startCapture(seconds: 5, scope: .scroll, installMouseTap: false)
        guard case let .success(startPayload) = startResult,
              let sessionID = startPayload["sessionId"] as? String else {
            return XCTFail("Expected capture start to succeed")
        }
        XCTAssertTrue(ScrollMonitorTrace.isRecording, "Active capture must enable shared fast flag")

        let finishResult = controller.finishCapture(sessionID: sessionID)
        guard case .success = finishResult else {
            return XCTFail("Expected capture finish to succeed")
        }
        XCTAssertFalse(ScrollMonitorTrace.isRecording, "Fast flag must immediately return to false after capture finishes")
    }

    func testDualConsumerIsolationBetweenMonitorWindowAndDiagnosticCapture() throws {
        let trace = ScrollMonitorTrace()
        let scrollEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -12,
            wheel2: 0,
            wheel3: 0
        ))

        // 1. Only Monitor window active -> diagnostic buffer stays empty.
        trace.setRecording(true, for: .monitorWindow)
        trace.recordCapture(scrollEvent, route: .standard)
        var diagEvents: [MonitorEvent] = []
        var diagDecisions: [ScrollDiagnosticDecisionSample] = []
        _ = trace.drainDiagnostic(into: &diagEvents, decisions: &diagDecisions)
        XCTAssertTrue(diagEvents.isEmpty)

        var monitorEvents: [MonitorEvent] = []
        _ = trace.drain(into: &monitorEvents)
        XCTAssertEqual(monitorEvents.count, 1)

        // 2. Both active -> both receive independently without stealing each other's events.
        trace.setRecording(true, for: .diagnosticCapture)
        trace.recordCapture(scrollEvent, route: .standard)
        trace.recordScrollDecision(.smoothed, targetPID: 1234, isAdapterRoute: false)

        _ = trace.drain(into: &monitorEvents)
        _ = trace.drainDiagnostic(into: &diagEvents, decisions: &diagDecisions)
        XCTAssertEqual(monitorEvents.count, 1)
        XCTAssertEqual(diagEvents.count, 1)
        XCTAssertEqual(diagDecisions.count, 1)

        // 3. Turning diagnostic off leaves Monitor window recording undisturbed.
        trace.setRecording(false, for: .diagnosticCapture)
        trace.recordCapture(scrollEvent, route: .standard)
        _ = trace.drain(into: &monitorEvents)
        _ = trace.drainDiagnostic(into: &diagEvents, decisions: &diagDecisions)
        XCTAssertEqual(monitorEvents.count, 1)
        XCTAssertTrue(diagEvents.isEmpty)

        trace.setRecording(false, for: .monitorWindow)
    }

    // MARK: - Strict Zero-PII Privacy Guarantees

    func testPrivacySanitizerStripsUserPathsOpenTargetsAndUnrelatedApps() throws {
        let secretUser = "alice.secret.user"
        let secretToken = "TOP_SECRET_API_TOKEN_999"

        XCTAssertEqual(
            DiagnosticSanitizer.redactHomePath("/Users/\(secretUser)/Desktop/private.txt"),
            "~/Desktop/private.txt"
        )
        XCTAssertEqual(
            DiagnosticSanitizer.sanitizedAppIdentifier(
                path: "/Users/\(secretUser)/PrivateDir/custom-binary",
                bundleIdentifier: nil
            ),
            "<redacted-app>"
        )
        XCTAssertEqual(
            DiagnosticSanitizer.sanitizedAppIdentifier(
                path: "/Users/\(secretUser)/Apps/MyTool.app",
                bundleIdentifier: nil
            ),
            "MyTool.app"
        )
        XCTAssertEqual(
            DiagnosticSanitizer.sanitizedAppIdentifier(
                path: "/Users/\(secretUser)/Apps/Work.app",
                bundleIdentifier: "com.acme.Work"
            ),
            "com.acme.Work"
        )

        let secretBinding = ButtonBinding(
            triggerEvent: RecordedEvent(type: .mouse, code: 3, modifiers: 0, deviceFilter: nil),
            openTarget: OpenTargetPayload(
                path: "/Users/\(secretUser)/Scripts/deploy-secret.sh",
                bundleID: nil,
                arguments: "--token=\(secretToken)",
                kind: .script
            ),
            isEnabled: true
        )
        let sanitizedBinding = DiagnosticSanitizer.sanitizeButtonBinding(secretBinding)
        XCTAssertEqual(sanitizedBinding["actionKind"] as? String, "openTarget:script")

        let secretApp = Application(
            path: "/Users/\(secretUser)/PrivateApps/internal-tool",
            scrollMode: .custom,
            buttons: OPTIONS_BUTTONS_DEFAULT(binding: [secretBinding]),
            buttonMode: .custom
        )
        secretApp.displayName = "Secret Finance Tool"

        let appsReport = DiagnosticSanitizer.sanitizeApplications([secretApp], allowlistEnabled: false)
        let conflictTools = DiagnosticSanitizer.detectKnownConflictingTools(bundleIdentifiers: [
            "com.private.BankingApp",
            "com.secret.HRPortal",
            "com.logi.optionsplus",
            "com.lujjjh.LinearMouse",
        ])

        XCTAssertEqual(conflictTools.map { $0["name"] }, ["LinearMouse", "Logi Options+"])

        let combined: [String: Any] = [
            "binding": sanitizedBinding,
            "applications": appsReport,
            "conflicts": conflictTools,
        ]
        let serialized = String(
            data: try JSONSerialization.data(withJSONObject: combined, options: [.sortedKeys]),
            encoding: .utf8
        )!
        XCTAssertFalse(serialized.contains(secretUser))
        XCTAssertFalse(serialized.contains(secretToken))
        XCTAssertFalse(serialized.contains("deploy-secret.sh"))
        XCTAssertFalse(serialized.contains("PrivateApps"))
        XCTAssertFalse(serialized.contains("Secret Finance Tool"))
        XCTAssertFalse(serialized.contains("BankingApp"))
        XCTAssertFalse(serialized.contains("HRPortal"))
    }

    func testKeyboardKeystrokesNeverEnterDiagnosticBufferOrCaptureReport() throws {
        let trace = ScrollMonitorTrace()
        trace.setRecording(true, for: .diagnosticCapture)

        let keyDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0x00, keyDown: true))
        let mouseDown = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: .center
        ))
        mouseDown.setIntegerValueField(.mouseEventButtonNumber, value: 3)

        trace.recordButton(keyDown, tap: .cgSessionEventTap)
        trace.recordButton(mouseDown, tap: .cgSessionEventTap)

        var events: [MonitorEvent] = []
        var decisions: [ScrollDiagnosticDecisionSample] = []
        _ = trace.drainDiagnostic(into: &events, decisions: &decisions)

        XCTAssertEqual(events.count, 1, "Keyboard event must be dropped before entering diagnostic buffer")

        // Even if a keyboard MonitorEvent is passed directly into the sanitizer, it must be stripped.
        let syntheticKeySnapshot = try XCTUnwrap(MonitorEvent.ButtonSnapshot(keyDown))
        let injectedKeyEvent = MonitorEvent(
            id: 99,
            time: 10.0,
            recordedAt: Date(),
            payload: .button(syntheticKeySnapshot, tap: .cgSessionEventTap)
        )
        let report = DiagnosticSanitizer.buildCaptureReport(
            events: events + [injectedKeyEvent],
            decisions: [],
            scope: .all,
            requestedSeconds: 5,
            actualDurationSeconds: 5.0,
            origin: 0,
            missedEvents: 0,
            missedDecisions: 0
        )
        let buttons = try XCTUnwrap(report["buttons"] as? [String: Any])
        XCTAssertEqual(buttons["mouseButtonEventCount"] as? Int, 1)
        let renderedEvents = try XCTUnwrap(buttons["events"] as? [[String: Any]])
        XCTAssertEqual(renderedEvents.count, 1)
        XCTAssertEqual(renderedEvents[0]["buttonNumber"] as? Int, 3)
    }

    // MARK: - Scroll Bounce & Bypass Analytics

    func testScrollCaptureAnalyticsComputesDecisionsSignChangesGapsAndCapsTimeline() throws {
        let origin: CFTimeInterval = 100.0
        var events: [MonitorEvent] = []
        var decisions: [ScrollDiagnosticDecisionSample] = []
        let targetPID: pid_t = 42424

        // Generate 80 captured + 80 posted events (160 > 120 cap) with continuous=1 and sign flips.
        for index in 0..<80 {
            let dy: Int32 = (index % 10 == 9) ? 15 : -15
            let raw = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: dy,
                wheel2: 0,
                wheel3: 0
            ))
            raw.setIntegerValueField(.scrollWheelEventIsContinuous, value: index % 2 == 0 ? 1 : 0)
            raw.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(targetPID))

            let timestamp = origin + Double(index) * 0.02
            let capturedSample = MonitorEvent.ScrollSample(
                stage: .captured,
                delta: MonitorDelta(x: 0, y: Double(dy)),
                fields: .init(raw),
                captureTap: .cgAnnotatedSessionEventTap
            )
            events.append(MonitorEvent(id: UInt64(index * 3 + 1), time: timestamp, recordedAt: Date(), payload: .scroll(capturedSample)))

            let frameTime = origin + Double(index) * 0.035 // 35ms gaps -> >25ms stall
            let frameSample = MonitorEvent.ScrollSample(stage: .frame, delta: MonitorDelta(x: 0, y: Double(dy) * 0.5))
            events.append(MonitorEvent(id: UInt64(index * 3 + 2), time: frameTime, recordedAt: Date(), payload: .scroll(frameSample)))

            let postedSample = MonitorEvent.ScrollSample(
                stage: .posted,
                delta: MonitorDelta(x: 0, y: Double(dy) * 0.5),
                fields: .init(raw),
                deliveryTarget: .process(Int64(targetPID))
            )
            events.append(MonitorEvent(id: UInt64(index * 3 + 3), time: frameTime + 0.001, recordedAt: Date(), payload: .scroll(postedSample)))

            decisions.append(ScrollDiagnosticDecisionSample(
                time: timestamp,
                decision: index % 2 == 0 ? .passthroughTrackpad : .smoothed,
                targetPID: targetPID,
                isAdapterRoute: false
            ))
        }

        let report = DiagnosticSanitizer.buildCaptureReport(
            events: events,
            decisions: decisions,
            scope: .scroll,
            requestedSeconds: 5,
            actualDurationSeconds: 5.0,
            origin: origin,
            missedEvents: 0,
            missedDecisions: 0,
            pidToBundleID: { pid in pid == targetPID ? "com.apple.Safari" : nil }
        )

        let scroll = try XCTUnwrap(report["scroll"] as? [String: Any])
        let captured = try XCTUnwrap(scroll["captured"] as? [String: Any])
        let frames = try XCTUnwrap(scroll["frames"] as? [String: Any])
        let decisionCounts = try XCTUnwrap(scroll["decisionCounts"] as? [String: Int])
        let timeline = try XCTUnwrap(scroll["timeline"] as? [[String: Any]])

        XCTAssertEqual(captured["count"] as? Int, 80)
        XCTAssertEqual(captured["continuousTrueCount"] as? Int, 40)
        XCTAssertEqual(captured["continuousFalseCount"] as? Int, 40)
        XCTAssertGreaterThan(captured["signChangesY"] as? Int ?? 0, 0)
        XCTAssertEqual(captured["targetAppBundleIDs"] as? [String], ["com.apple.Safari"])
        XCTAssertEqual(decisionCounts["passthrough-trackpad"], 40)
        XCTAssertEqual(decisionCounts["smoothed"], 40)
        XCTAssertEqual(frames["count"] as? Int, 80)
        let frameGaps = try XCTUnwrap(frames["gapMs"] as? [String: Any])
        XCTAssertEqual(frameGaps["over25msCount"] as? Int, 79)
        XCTAssertEqual(scroll["timelineTruncated"] as? Bool, true)
        XCTAssertEqual(timeline.count, 120)

        // Raw PID must never leak into serialized capture JSON.
        let jsonText = String(data: try JSONSerialization.data(withJSONObject: report), encoding: .utf8)!
        XCTAssertFalse(jsonText.contains("42424"))
    }

    // MARK: - CLI Argument Parsing & IPC Enforcement

    func testDebugCaptureOptionParsing() {
        switch CLIDebugCommands.parseCaptureOptions(["--seconds", "10", "--scope", "all", "--file", "~/trace.json"]) {
        case let .success(opts):
            XCTAssertEqual(opts.seconds, 10)
            XCTAssertEqual(opts.scope, .all)
            XCTAssertEqual(opts.filePath, "~/trace.json")
        case let .failure(error):
            XCTFail("Unexpected error: \(error.message)")
        }

        if case .success = CLIDebugCommands.parseCaptureOptions(["--seconds", "0"]) {
            XCTFail("seconds=0 must fail")
        }
        if case .success = CLIDebugCommands.parseCaptureOptions(["--seconds", "31"]) {
            XCTFail("seconds=31 must fail")
        }
        if case .success = CLIDebugCommands.parseCaptureOptions(["--scope", "keyboard"]) {
            XCTFail("scope=keyboard must be rejected")
        }
    }

    func testIPCEnforcesGUIOnlyOptInAndAllowsOneWayOff() {
        let server = CLIRemoteServer()
        DiagnosticCaptureController.shared.disable()

        func call(_ op: String, payload: [String: Any] = [:]) -> [String: Any] {
            let req: [String: Any] = ["v": 1, "id": "diag-test", "op": op, "payload": payload]
            let data = try! JSONSerialization.data(withJSONObject: req)
            let reply = server.handle(requestData: data)
            return try! JSONSerialization.jsonObject(with: reply) as! [String: Any]
        }

        // No IPC op exists to turn diagnostic capture ON.
        XCTAssertEqual(call("debugOn")["ok"] as? Bool, false)
        XCTAssertEqual(call("debugEnable")["ok"] as? Bool, false)

        // Status is readable while off; doctor and capture are rejected.
        let statusOff = call("debugStatus")
        XCTAssertEqual(statusOff["ok"] as? Bool, true)
        XCTAssertEqual((statusOff["data"] as? [String: Any])?["enabled"] as? Bool, false)
        XCTAssertEqual(call("debugDoctor")["ok"] as? Bool, false)
        XCTAssertEqual(call("debugCaptureStart", payload: ["seconds": 5, "scope": "scroll"])["ok"] as? Bool, false)

        // Enable from GUI -> doctor succeeds, boolean seconds rejected, debugOff disables cleanly.
        DiagnosticCaptureController.shared.setEnabledFromUI(true)
        let doctorOn = call("debugDoctor")
        XCTAssertEqual(doctorOn["ok"] as? Bool, true)
        let report = (doctorOn["data"] as? [String: Any])?["report"] as? [String: Any]
        XCTAssertEqual(report?["schemaVersion"] as? Int, 1)

        // CFBoolean guard on seconds
        XCTAssertEqual(call("debugCaptureStart", payload: ["seconds": true, "scope": "scroll"])["ok"] as? Bool, false)

        let offReply = call("debugOff")
        XCTAssertEqual(offReply["ok"] as? Bool, true)
        XCTAssertFalse(DiagnosticCaptureController.shared.isEnabled)
        XCTAssertEqual(call("debugDoctor")["ok"] as? Bool, false)
    }
}
