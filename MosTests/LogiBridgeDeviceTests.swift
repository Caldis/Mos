import XCTest
@testable import Mos_Debug

/// Tier 3c — interactive physical button press verification.
/// Opens the floating `LogiSelfTestWizard` HUD on screen so the user only needs
/// to press the prompted mouse buttons, while streaming live progress to stdout
/// and `~/Library/Logs/Mos/hidpp-interactive-test-status.json` for agent monitoring.
/// Skipped by default unless `LOGI_INTERACTIVE_PRESS=1` (or `scripts/qa/test-logi-device.sh --interactive`).
final class LogiBridgeDeviceTests: LogiDeviceIntegrationBase {

    func testRealButtonPressTriggersRawEvent() throws {
        try XCTSkipUnless(
            Self.interactivePressEnabled,
            "Set LOGI_INTERACTIVE_PRESS=1 (or pass --interactive) to open the interactive physical button test HUD"
        )

        let snapshot = try waitForReadyHIDPPSession(forceRestart: true)
        let steps = LogiSelfTestWizard.shared.runner.buildInteractiveButtonSteps(from: snapshot, timeout: 30.0)
        guard !steps.isEmpty else {
            printSessionDiagnostics(snapshot, label: "interactive-no-control")
            throw XCTSkip("No clean HID++-delivered divertable control available for interactive test")
        }

        let statusPath = LogiSelfTestWizard.shared.statusFileURL.path
        let stepSummary = steps.map { "[\($0.channelBadge)] \($0.title) (\($0.cidHex))" }.joined(separator: ", ")
        print("[LogiDeviceTest] INTERACTIVE HUD OPENED: device=\"\(snapshot.deviceInfo.name)\" steps=[\(stepSummary)] statusFile=\(statusPath)")

        var finishedSnapshot: InteractiveSessionProgressSnapshot?
        LogiSelfTestWizard.shared.startInteractiveSession(
            steps: steps,
            deviceName: snapshot.deviceInfo.name,
            connectionMode: snapshot.diagnosticConnectionModeName,
            autoManageDivert: true
        ) { finalSnapshot in
            finishedSnapshot = finalSnapshot
        }
        defer {
            LogiSelfTestWizard.shared.dismiss()
        }

        let totalBudget = Double(steps.count) * 35.0 + 10.0
        let deadline = Date(timeIntervalSinceNow: totalBudget)
        while finishedSnapshot == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        guard let result = finishedSnapshot else {
            XCTFail("Interactive button test session did not complete within \(Int(totalBudget))s (statusFile=\(statusPath))")
            return
        }

        XCTAssertTrue(
            result.status == .passed || result.status == .partial,
            "Interactive physical button test ended with status=\(result.status.rawValue) passed=\(result.passedCount)/\(result.totalSteps) skipped=\(result.skippedCount) failed=\(result.failedCount)"
        )
        XCTAssertGreaterThan(result.passedCount, 0, "At least one physical button press+release must pass")
    }
}
