import CoreGraphics
import Foundation
import QuartzCore
import os

/// Routing outcome recorded for captured scroll events only while diagnostic
/// capture is active.
enum ScrollDiagnosticDecision: String {
    case smoothed = "smoothed"
    case smoothedPartialPassthrough = "smoothed-partial-passthrough"
    case passthroughTrackpad = "passthrough-trackpad"
    case passthroughRemoteSmoothed = "passthrough-remote-smoothed"
    case passthroughLaunchpad = "passthrough-launchpad"
    case passthroughReverseOnly = "passthrough-reverse-only"
    case passthroughDisabled = "passthrough-disabled"
    case passthroughPosterUnavailable = "passthrough-poster-unavailable"
}

struct ScrollDiagnosticDecisionSample {
    let time: CFTimeInterval
    let decision: ScrollDiagnosticDecision
    let targetPID: pid_t
    let isAdapterRoute: Bool
}

/// Producers enqueue samples only during recording. The window owns the
/// histories and drains the pending buffer without drawing under this lock.
final class ScrollMonitorTrace {
    struct RecordingConsumer: OptionSet {
        let rawValue: UInt8

        static let monitorWindow = RecordingConsumer(rawValue: 1 << 0)
        static let diagnosticCapture = RecordingConsumer(rawValue: 1 << 1)
    }

    static let shared = ScrollMonitorTrace()

    static var isRecording: Bool { MosMonitorIsRecording() }

    // Fast atomic flag reflects whether ANY recording consumer is active.
    // Preserves the single-consumer MonitorCapture API while keeping CLI
    // diagnostic capture isolated from the GUI Event Monitor window.
    static func setSharedRecording(_ enabled: Bool) {
        setSharedRecording(enabled, for: .monitorWindow)
    }

    static func setSharedRecording(_ enabled: Bool, for consumer: RecordingConsumer) {
        shared.setRecording(enabled, for: consumer)
    }

    private var lock = os_unfair_lock_s()
    private var activeConsumers: RecordingConsumer = []
    private var recording = false
    private var nextID: UInt64 = 0
    private var pending: [MonitorEvent] = []
    private var missed = 0
    private var diagnosticPending: [MonitorEvent] = []
    private var diagnosticMissed = 0
    private var diagnosticDecisions: [ScrollDiagnosticDecisionSample] = []
    private var diagnosticDecisionsMissed = 0
    private let pendingLimit: Int
    private let diagnosticDecisionLimit: Int

    init(pendingLimit: Int = 4096, diagnosticDecisionLimit: Int = 1024) {
        self.pendingLimit = pendingLimit
        self.diagnosticDecisionLimit = diagnosticDecisionLimit
    }

    func setRecording(_ enabled: Bool) {
        setRecording(enabled, for: .monitorWindow)
    }

    func setRecording(_ enabled: Bool, for consumer: RecordingConsumer) {
        os_unfair_lock_lock(&lock)
        if enabled {
            activeConsumers.insert(consumer)
        } else {
            activeConsumers.remove(consumer)
        }
        let anyActive = !activeConsumers.isEmpty
        recording = anyActive
        if self === ScrollMonitorTrace.shared {
            MosMonitorSetRecording(anyActive)
        }
        os_unfair_lock_unlock(&lock)
    }

    func recordCapture(_ event: CGEvent, route: ScrollRoute) {
        let tap: CGEventTapLocation
        switch route {
        case .standard: tap = .cgAnnotatedSessionEventTap
        case .adapter: tap = .cgSessionEventTap
        }
        recordScroll(event, stage: .captured, captureTap: tap)
    }

    func recordPosted(_ event: CGEvent, to target: MonitorDeliveryTarget) {
        recordScroll(event, stage: .posted, deliveryTarget: target)
    }

    func recordScrollDecision(
        _ decision: ScrollDiagnosticDecision,
        targetPID: pid_t,
        isAdapterRoute: Bool
    ) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard activeConsumers.contains(.diagnosticCapture) else { return }
        guard diagnosticDecisions.count < diagnosticDecisionLimit else {
            diagnosticDecisionsMissed += 1
            return
        }
        diagnosticDecisions.append(ScrollDiagnosticDecisionSample(
            time: CACurrentMediaTime(),
            decision: decision,
            targetPID: targetPID,
            isAdapterRoute: isAdapterRoute
        ))
    }

    private func recordScroll(
        _ event: CGEvent, stage: ScrollMonitorStage,
        captureTap: CGEventTapLocation? = nil, deliveryTarget: MonitorDeliveryTarget? = nil
    ) {
        append {
            let delta = MonitorDelta(
                x: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                y: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            )
            return .scroll(MonitorEvent.ScrollSample(
                stage: stage, delta: delta, fields: .init(event),
                captureTap: captureTap, deliveryTarget: deliveryTarget
            ))
        }
    }

    func recordFrame(y: Double, x: Double) {
        append { .scroll(MonitorEvent.ScrollSample(stage: .frame, delta: MonitorDelta(x: x, y: y))) }
    }

    func recordButton(_ event: CGEvent, tap: CGEventTapLocation) {
        append { MonitorEvent.ButtonSnapshot(event).map { .button($0, tap: tap) } }
    }

    private func append(_ payload: () -> MonitorEvent.Payload?) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard recording else { return }

        let wantsMonitor = activeConsumers.contains(.monitorWindow)
        let wantsDiagnostic = activeConsumers.contains(.diagnosticCapture)
        let monitorHasRoom = wantsMonitor && pending.count < pendingLimit
        let diagnosticHasRoom = wantsDiagnostic && diagnosticPending.count < pendingLimit

        if wantsMonitor && !monitorHasRoom {
            missed += 1
        }
        if wantsDiagnostic && !diagnosticHasRoom {
            diagnosticMissed += 1
        }
        guard monitorHasRoom || diagnosticHasRoom else { return }

        let time = CACurrentMediaTime()
        let recordedAt = Date()
        guard let value = payload() else { return }
        nextID &+= 1
        let sample = MonitorEvent(id: nextID, time: time, recordedAt: recordedAt, payload: value)
        if monitorHasRoom {
            pending.append(sample)
        }
        if diagnosticHasRoom {
            // Defense in depth: never enqueue keyboard keystrokes into diagnostic buffers,
            // even if the GUI Event Monitor window is simultaneously open.
            switch value {
            case .scroll:
                diagnosticPending.append(sample)
            case .button(let snapshot, _):
                if case .mouse = snapshot.input {
                    diagnosticPending.append(sample)
                }
            }
        }
    }

    @discardableResult
    func drain(into batch: inout [MonitorEvent]) -> Int {
        batch.removeAll(keepingCapacity: true)
        os_unfair_lock_lock(&lock)
        swap(&pending, &batch)
        if !activeConsumers.contains(.monitorWindow) { pending.removeAll() }
        let count = missed
        missed = 0
        os_unfair_lock_unlock(&lock)
        return count
    }

    @discardableResult
    func drainDiagnostic(
        into events: inout [MonitorEvent],
        decisions: inout [ScrollDiagnosticDecisionSample]
    ) -> (missedEvents: Int, missedDecisions: Int) {
        events.removeAll(keepingCapacity: true)
        decisions.removeAll(keepingCapacity: true)
        os_unfair_lock_lock(&lock)
        swap(&diagnosticPending, &events)
        swap(&diagnosticDecisions, &decisions)
        let keep = activeConsumers.contains(.diagnosticCapture)
        if !keep {
            diagnosticPending.removeAll()
            diagnosticDecisions.removeAll()
        }
        let missedEvents = diagnosticMissed
        let missedDecisions = diagnosticDecisionsMissed
        diagnosticMissed = 0
        diagnosticDecisionsMissed = 0
        os_unfair_lock_unlock(&lock)
        return (missedEvents, missedDecisions)
    }

    /// The cutoff and sample timestamps share this lock and the same clock.
    @discardableResult
    func clear() -> CFTimeInterval {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        pending.removeAll(keepingCapacity: activeConsumers.contains(.monitorWindow))
        missed = 0
        return CACurrentMediaTime()
    }

    @discardableResult
    func clearDiagnostic() -> CFTimeInterval {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let keep = activeConsumers.contains(.diagnosticCapture)
        diagnosticPending.removeAll(keepingCapacity: keep)
        diagnosticDecisions.removeAll(keepingCapacity: keep)
        diagnosticMissed = 0
        diagnosticDecisionsMissed = 0
        return CACurrentMediaTime()
    }
}
