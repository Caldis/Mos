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
    case passthroughApplicationSwitcher = "passthrough-application-switcher"
    case passthroughScene = "passthrough-native-region"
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

    static func setSharedRecording(
        _ enabled: Bool,
        for consumer: RecordingConsumer,
        diagnosticScope: DiagnosticCaptureScope? = nil
    ) {
        shared.setRecording(enabled, for: consumer, diagnosticScope: diagnosticScope)
    }

    private var lock = os_unfair_lock_s()
    private var activeConsumers: RecordingConsumer = []
    private var diagnosticScope: DiagnosticCaptureScope = .scroll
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

    func setRecording(
        _ enabled: Bool,
        for consumer: RecordingConsumer,
        diagnosticScope: DiagnosticCaptureScope? = nil
    ) {
        os_unfair_lock_lock(&lock)
        if enabled {
            activeConsumers.insert(consumer)
            if consumer.contains(.diagnosticCapture), let diagnosticScope {
                self.diagnosticScope = diagnosticScope
            }
        } else {
            activeConsumers.remove(consumer)
            if consumer.contains(.diagnosticCapture) {
                self.diagnosticScope = .scroll
            }
        }
        let anyActive = !activeConsumers.isEmpty
        recording = anyActive
        if self === ScrollMonitorTrace.shared {
            MosMonitorSetRecording(anyActive)
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Records a captured scroll event and returns whether diagnostic decision
    /// tracking is active (computed under the same lock so GUI-only Event Monitor
    /// sessions avoid an extra lock on scroll exit).
    @discardableResult
    func recordCapture(_ event: CGEvent, route: ScrollRoute) -> Bool {
        let tap: CGEventTapLocation
        let overrideTargetPID: pid_t?
        switch route {
        case .standard:
            tap = .cgAnnotatedSessionEventTap
            overrideTargetPID = nil
        case .nativeSession(let target):
            tap = .cgSessionEventTap
            overrideTargetPID = target.processIdentifier
        case .adapter(let adapterRoute):
            tap = .cgSessionEventTap
            overrideTargetPID = adapterRoute.application.processIdentifier
        }
        return recordScroll(
            event,
            stage: .captured,
            captureTap: tap,
            overrideTargetPID: overrideTargetPID
        )
    }

    func recordPosted(_ event: CGEvent, to target: MonitorDeliveryTarget) {
        _ = recordScroll(event, stage: .posted, deliveryTarget: target)
    }

    func recordScrollDecision(
        _ decision: ScrollDiagnosticDecision,
        targetPID: pid_t,
        isAdapterRoute: Bool
    ) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard activeConsumers.contains(.diagnosticCapture), diagnosticScope != .button else { return }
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

    @discardableResult
    private func recordScroll(
        _ event: CGEvent, stage: ScrollMonitorStage,
        captureTap: CGEventTapLocation? = nil,
        deliveryTarget: MonitorDeliveryTarget? = nil,
        overrideTargetPID: pid_t? = nil
    ) -> Bool {
        return append(isScroll: true, target: nil) {
            let delta = MonitorDelta(
                x: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                y: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            )
            return .scroll(MonitorEvent.ScrollSample(
                stage: stage,
                delta: delta,
                fields: .init(event),
                captureTap: captureTap,
                deliveryTarget: deliveryTarget,
                overrideTargetPID: overrideTargetPID
            ))
        }
    }

    func recordFrame(y: Double, x: Double) {
        _ = append(isScroll: true, target: nil) {
            .scroll(MonitorEvent.ScrollSample(stage: .frame, delta: MonitorDelta(x: x, y: y)))
        }
    }

    func recordButton(_ event: CGEvent, tap: CGEventTapLocation, target: RecordingConsumer? = nil) {
        _ = append(isScroll: false, target: target) {
            MonitorEvent.ButtonSnapshot(event).map { .button($0, tap: tap) }
        }
    }

    @discardableResult
    private func append(
        isScroll: Bool,
        target: RecordingConsumer?,
        _ payload: () -> MonitorEvent.Payload?
    ) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let diagnosticWantsScroll = activeConsumers.contains(.diagnosticCapture) && diagnosticScope != .button
        guard recording else { return false }

        let targetMask = target ?? [.monitorWindow, .diagnosticCapture]
        let wantsMonitor = activeConsumers.contains(.monitorWindow) && targetMask.contains(.monitorWindow)
        let diagnosticAcceptsEvent = isScroll
            ? (diagnosticScope != .button)
            : (diagnosticScope != .scroll)
        let wantsDiagnostic = activeConsumers.contains(.diagnosticCapture)
            && targetMask.contains(.diagnosticCapture)
            && diagnosticAcceptsEvent

        let monitorHasRoom = wantsMonitor && pending.count < pendingLimit
        let diagnosticHasRoom = wantsDiagnostic && diagnosticPending.count < pendingLimit

        if wantsMonitor && !monitorHasRoom {
            missed += 1
        }
        if wantsDiagnostic && !diagnosticHasRoom {
            diagnosticMissed += 1
        }
        guard monitorHasRoom || diagnosticHasRoom else { return diagnosticWantsScroll }

        let time = CACurrentMediaTime()
        let recordedAt = Date()
        guard let value = payload() else { return diagnosticWantsScroll }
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
        return diagnosticWantsScroll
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
