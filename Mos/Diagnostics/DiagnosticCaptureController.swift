//
//  DiagnosticCaptureController.swift
//  Mos
//  Runtime-only opt-in gate and non-blocking capture coordinator for CLI issue diagnostics.
//
//  Security & performance invariants:
//  - Default OFF on launch, never persisted to UserDefaults.
//  - Only GUI user interaction can enable it; CLI can inspect status and turn it OFF, never ON.
//  - Auto-disables after inactivity (15 min) and on app termination / session resign.
//  - When OFF (or ON but idle), MosMonitorIsRecording() stays false for zero hot-path overhead.
//  - Never installs a keyboard event tap or records keystrokes.
//

import Cocoa
import QuartzCore

final class DiagnosticCaptureController {

    static let shared = DiagnosticCaptureController()

    static let defaultAutoDisableInterval: TimeInterval = 15 * 60
    static let minCaptureSeconds = 1
    static let maxCaptureSeconds = 30
    static let defaultCaptureSeconds = 5

    static let disabledGuidanceMessage =
        "Diagnostic capture is off. Ask the user to enable Allow Diagnostic Capture in Mos Preferences -> General -> Agent Integration (click \"Show Me How…\"), then retry."

    private static let mouseOnlyButtonMask: CGEventMask =
        (CGEventMask(1) << CGEventType.otherMouseDown.rawValue) |
        (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)

    private final class ActiveCaptureSession {
        let id: String
        let scope: DiagnosticCaptureScope
        let requestedSeconds: Int
        let origin: CFTimeInterval
        var endedAt: CFTimeInterval?
        var isFinalized = false
        var mouseButtonTapActive = false
        var events: [MonitorEvent] = []
        var decisions: [ScrollDiagnosticDecisionSample] = []
        var missedEvents = 0
        var missedDecisions = 0
        var buttonTap: Interceptor?
        var drainTimer: Timer?
        var captureEndTimer: Timer?
        var cleanupTimer: Timer?

        init(id: String, scope: DiagnosticCaptureScope, requestedSeconds: Int, origin: CFTimeInterval) {
            self.id = id
            self.scope = scope
            self.requestedSeconds = requestedSeconds
            self.origin = origin
        }
    }

    private let trace: ScrollMonitorTrace
    private let autoDisableInterval: TimeInterval
    private let nowProvider: () -> Date
    private let notificationCenter: NotificationCenter
    private let maxBufferedEvents: Int
    private let maxBufferedDecisions: Int

    private(set) var isEnabled = false
    private(set) var expiresAt: Date?
    private var autoDisableTimer: Timer?
    private var activeSession: ActiveCaptureSession?
    private var scratchEvents: [MonitorEvent] = []
    private var scratchDecisions: [ScrollDiagnosticDecisionSample] = []

    var isCapturing: Bool {
        guard let session = activeSession else { return false }
        return !session.isFinalized
    }

    init(
        trace: ScrollMonitorTrace = .shared,
        autoDisableInterval: TimeInterval = DiagnosticCaptureController.defaultAutoDisableInterval,
        nowProvider: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        maxBufferedEvents: Int = 8192,
        maxBufferedDecisions: Int = 2048
    ) {
        self.trace = trace
        self.autoDisableInterval = autoDisableInterval
        self.nowProvider = nowProvider
        self.notificationCenter = notificationCenter
        self.maxBufferedEvents = maxBufferedEvents
        self.maxBufferedDecisions = maxBufferedDecisions
    }

    deinit {
        autoDisableTimer?.invalidate()
        teardownActiveSession()
    }

    // MARK: - Opt-In Gate (GUI Enable, One-Way CLI Disable)

    /// Called exclusively from Mos Preferences UI when the user explicitly toggles Diagnostic Capture.
    func setEnabledFromUI(_ enabled: Bool) {
        if enabled {
            isEnabled = true
            scheduleAutoDisable()
            postStateChanged()
        } else {
            disable()
        }
    }

    /// Safe one-way disable callable by UI, CLI (`mos debug off`), auto-expiry timer, or app teardown.
    func disable() {
        let wasActive = isEnabled || activeSession != nil
        autoDisableTimer?.invalidate()
        autoDisableTimer = nil
        expiresAt = nil
        teardownActiveSession()
        isEnabled = false
        if wasActive {
            postStateChanged()
        }
    }

    /// Re-checks expiry before handling requests (handles timer coalescing / tests with virtual clock).
    func expireIfNeeded() {
        guard isEnabled, let expiresAt else { return }
        if nowProvider() >= expiresAt {
            disable()
        }
    }

    func statusPayload() -> [String: Any] {
        expireIfNeeded()
        var payload: [String: Any] = [
            "enabled": isEnabled,
            "capturing": isCapturing,
            "autoDisableMinutes": Int((autoDisableInterval / 60.0).rounded()),
        ]
        if let expiresAt, isEnabled {
            payload["expiresInSeconds"] = max(0, Int(expiresAt.timeIntervalSince(nowProvider()).rounded()))
        } else {
            payload["expiresInSeconds"] = NSNull()
        }
        return payload
    }

    // MARK: - Doctor Snapshot

    func buildDoctorSnapshot() -> Result<[String: Any], CLIError> {
        expireIfNeeded()
        guard isEnabled else {
            return .failure("\(Self.disabledGuidanceMessage)")
        }
        scheduleAutoDisable()
        return .success(DiagnosticSanitizer.buildLiveDoctorReport(captureStatus: statusPayload()))
    }

    // MARK: - Non-Blocking Capture Lifecycle

    func startCapture(
        seconds: Int = DiagnosticCaptureController.defaultCaptureSeconds,
        scope: DiagnosticCaptureScope = .scroll,
        installMouseTap: Bool = true
    ) -> Result<[String: Any], CLIError> {
        expireIfNeeded()
        guard isEnabled else {
            return .failure("\(Self.disabledGuidanceMessage)")
        }
        guard (Self.minCaptureSeconds...Self.maxCaptureSeconds).contains(seconds) else {
            return .failure("debug capture: --seconds must be between \(Self.minCaptureSeconds) and \(Self.maxCaptureSeconds)")
        }
        guard activeSession == nil else {
            return .failure("debug capture: another diagnostic capture session is already in progress")
        }

        let sessionID = UUID().uuidString
        _ = trace.clearDiagnostic()
        let origin = CACurrentMediaTime()
        let session = ActiveCaptureSession(
            id: sessionID,
            scope: scope,
            requestedSeconds: seconds,
            origin: origin
        )

        var mouseTapActive = false
        if installMouseTap && (scope == .button || scope == .all) {
            // Privacy invariant: observe ONLY non-primary mouse buttons (otherMouseDown/Up),
            // NEVER keyDown/keyUp/flagsChanged, and ignore Mos's own synthetic mouse events.
            let mask = Self.mouseOnlyButtonMask
            let traceRef = trace
            do {
                let tap = try Interceptor(
                    event: mask,
                    handleBy: { _, type, event, _ in
                        if (type == .otherMouseDown || type == .otherMouseUp),
                           event.getIntegerValueField(.eventSourceUserData) != MosEventMarker.syntheticCustom,
                           ScrollMonitorTrace.isRecording {
                            traceRef.recordButton(event, tap: .cgSessionEventTap, target: .diagnosticCapture)
                        }
                        return Unmanaged.passUnretained(event)
                    },
                    listenOn: .cgSessionEventTap,
                    placeAt: .headInsertEventTap,
                    for: .listenOnly
                )
                session.buttonTap = tap
                mouseTapActive = true
            } catch {
                if scope == .button {
                    return .failure("debug capture: failed to start mouse button listener (verify Accessibility permission and retry)")
                }
            }
        }
        session.mouseButtonTapActive = mouseTapActive

        if trace === ScrollMonitorTrace.shared {
            ScrollMonitorTrace.setSharedRecording(true, for: .diagnosticCapture, diagnosticScope: scope)
        } else {
            trace.setRecording(true, for: .diagnosticCapture, diagnosticScope: scope)
        }

        let drainTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.drainActiveSession()
        }
        drainTimer.tolerance = 0.01
        RunLoop.main.add(drainTimer, forMode: .common)
        session.drainTimer = drainTimer

        // Stop producers strictly at the requested capture window, then retain the finalized
        // buffer for 5 seconds so finishCapture collects the exact window without over-recording.
        let endTimer = Timer(timeInterval: TimeInterval(seconds), repeats: false) { [weak self] _ in
            guard let self, let current = self.activeSession, current.id == sessionID else { return }
            self.finalizeSessionProducers(current)
            self.postStateChanged()
        }
        RunLoop.main.add(endTimer, forMode: .common)
        session.captureEndTimer = endTimer

        let cleanupDelay = TimeInterval(seconds) + 5.0
        let cleanupTimer = Timer(timeInterval: cleanupDelay, repeats: false) { [weak self] _ in
            guard let self, self.activeSession?.id == sessionID else { return }
            self.teardownActiveSession()
            self.postStateChanged()
        }
        RunLoop.main.add(cleanupTimer, forMode: .common)
        session.cleanupTimer = cleanupTimer

        activeSession = session
        scheduleAutoDisable()
        postStateChanged()

        return .success([
            "sessionId": sessionID,
            "durationSeconds": seconds,
            "scope": scope.rawValue,
            "mouseButtonTapActive": mouseTapActive,
            "accessibilityTrusted": AXIsProcessTrusted(),
        ])
    }

    func finishCapture(
        sessionID: String,
        pidToBundleID: (pid_t) -> String? = DiagnosticSanitizer.defaultBundleIDResolver
    ) -> Result<[String: Any], CLIError> {
        guard let session = activeSession else {
            return .failure("debug capture: no active capture session (it may have timed out or been cancelled)")
        }
        guard session.id == sessionID else {
            return .failure("debug capture: session ID mismatch")
        }

        finalizeSessionProducers(session)
        session.cleanupTimer?.invalidate()
        session.cleanupTimer = nil
        let endTime = session.endedAt ?? CACurrentMediaTime()
        activeSession = nil
        if isEnabled {
            scheduleAutoDisable()
        }
        postStateChanged()

        let report = DiagnosticSanitizer.buildCaptureReport(
            events: session.events,
            decisions: session.decisions,
            scope: session.scope,
            requestedSeconds: session.requestedSeconds,
            actualDurationSeconds: max(0, endTime - session.origin),
            origin: session.origin,
            missedEvents: session.missedEvents,
            missedDecisions: session.missedDecisions,
            mouseButtonTapActive: (session.scope == .button || session.scope == .all) ? session.mouseButtonTapActive : nil,
            pidToBundleID: pidToBundleID
        )
        return .success(report)
    }

    @discardableResult
    func cancelCapture(sessionID: String? = nil) -> Bool {
        guard let session = activeSession else { return false }
        if let sessionID, session.id != sessionID {
            return false
        }
        teardownActiveSession()
        postStateChanged()
        return true
    }

    // MARK: - Internal Helpers

    private func scheduleAutoDisable() {
        autoDisableTimer?.invalidate()
        expiresAt = nowProvider().addingTimeInterval(autoDisableInterval)
        let timer = Timer(timeInterval: autoDisableInterval, repeats: false) { [weak self] _ in
            self?.disable()
        }
        timer.tolerance = min(5.0, autoDisableInterval * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        autoDisableTimer = timer
    }

    private func drainActiveSession() {
        guard let session = activeSession else { return }
        drainInto(session)
    }

    private func drainInto(_ session: ActiveCaptureSession) {
        let missed = trace.drainDiagnostic(into: &scratchEvents, decisions: &scratchDecisions)
        session.missedEvents += missed.missedEvents
        session.missedDecisions += missed.missedDecisions

        for event in scratchEvents {
            if session.events.count < maxBufferedEvents {
                session.events.append(event)
            } else {
                session.missedEvents += 1
            }
        }
        for decision in scratchDecisions {
            if session.decisions.count < maxBufferedDecisions {
                session.decisions.append(decision)
            } else {
                session.missedDecisions += 1
            }
        }
        scratchEvents.removeAll(keepingCapacity: true)
        scratchDecisions.removeAll(keepingCapacity: true)
    }

    private func finalizeSessionProducers(_ session: ActiveCaptureSession) {
        guard !session.isFinalized else { return }
        session.isFinalized = true
        session.endedAt = CACurrentMediaTime()
        stopSessionProducers(session)
        drainInto(session)
    }

    private func stopSessionProducers(_ session: ActiveCaptureSession) {
        session.drainTimer?.invalidate()
        session.drainTimer = nil
        session.captureEndTimer?.invalidate()
        session.captureEndTimer = nil
        session.buttonTap?.stop()
        session.buttonTap = nil
        if trace === ScrollMonitorTrace.shared {
            ScrollMonitorTrace.setSharedRecording(false, for: .diagnosticCapture)
        } else {
            trace.setRecording(false, for: .diagnosticCapture)
        }
    }

    private func teardownActiveSession() {
        guard let session = activeSession else { return }
        session.cleanupTimer?.invalidate()
        session.cleanupTimer = nil
        stopSessionProducers(session)
        _ = trace.clearDiagnostic()
        activeSession = nil
    }

    private func postStateChanged() {
        notificationCenter.post(name: .mosDiagnosticCaptureStateChanged, object: nil)
    }
}
