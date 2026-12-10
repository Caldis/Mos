import Cocoa

/// Converts mouse wheel deltas into a magnification gesture anchored at the first wheel event.
struct PinchGesture {
    struct OutputEvent {
        let event: CGEvent
        let pid: pid_t
    }

    private struct Target {
        let pid: pid_t
        let location: CGPoint
    }

    private enum Phase: Int64 {
        case began = 1
        case changed = 2
        case ended = 4
    }

    private static let magnificationField = CGEventField(rawValue: 113)!
    private static let zoomSubtype: Int64 = 8
    private static let shortcutModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
    private var target: Target?

    static func matchesModifiers(_ flags: CGEventFlags) -> Bool {
        flags.intersection(shortcutModifiers) == .maskCommand
    }

    mutating func advance(by wheelDelta: Double, at location: CGPoint, to pid: pid_t)
        -> (events: [OutputEvent], startsGesture: Bool)? {
        guard wheelDelta.isFinite, wheelDelta != 0 else { return nil }
        // Equal travel in opposite directions produces reciprocal scale factors.
        let magnification = expm1(min(0.2, max(-0.2, wheelDelta * 0.01)))
        if let destination = target, destination.pid == pid {
            guard let changed = makeEvent(.changed, magnification: magnification, target: destination) else { return nil }
            return ([changed], false)
        }

        let destination = Target(pid: pid, location: location)
        guard let began = makeEvent(.began, target: destination),
              let changed = makeEvent(.changed, magnification: magnification, target: destination) else { return nil }

        var events: [OutputEvent] = []
        if let ended = end() { events.append(ended) }
        events.append(began)
        events.append(changed)
        target = destination
        return (events, true)
    }

    mutating func end() -> OutputEvent? {
        guard let destination = target else { return nil }
        target = nil
        return makeEvent(.ended, target: destination)
    }

    // AppKit decodes magnify phases from the same private Quartz gesture fields as phased trackpad scrolling.
    private func makeEvent(_ phase: Phase, magnification: Double = 0, target: Target) -> OutputEvent? {
        guard let event = CGEvent(source: nil), let type = CGEventType.appKitGesture else { return nil }
        event.type = type
        event.location = target.location
        event.flags = []
        event.setIntegerValueField(TrackpadEventField.gestureSubtype, value: Self.zoomSubtype)
        event.setIntegerValueField(TrackpadEventField.gesturePhase, value: phase.rawValue)
        event.setDoubleValueField(Self.magnificationField, value: magnification)
        return OutputEvent(event: event, pid: target.pid)
    }
}
