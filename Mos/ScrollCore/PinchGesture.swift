import Cocoa

/// Converts mouse wheel deltas into a magnification gesture.
struct PinchGesture {
    struct OutputEvent {
        let event: CGEvent
        let pid: pid_t
        let usesHIDTap: Bool
        let phase: Phase
    }

    private struct Target {
        let pid: pid_t
        let location: CGPoint
        let usesHIDTap: Bool
    }

    enum Phase: Int64 {
        case began = 1
        case changed = 2
        case ended = 4
    }

    private static let magnificationField = CGEventField(rawValue: 113)!
    private static let zoomSubtype: Int64 = 8
    private static let shortcutModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
    private let createEvent: () -> CGEvent?
    private var target: Target?

    init(createEvent: @escaping () -> CGEvent? = { CGEvent(source: nil) }) {
        self.createEvent = createEvent
    }

    static func matchesModifiers(_ flags: CGEventFlags) -> Bool {
        flags.intersection(shortcutModifiers) == .maskCommand
    }

    static func shouldEnd(on type: CGEventType, event: CGEvent) -> Bool {
        if type == .flagsChanged { return !matchesModifiers(event.flags) }
        return type == .keyUp
            && KeyCode.getKeyMask(event.keyCode) == .maskCommand
            && !event.flags.contains(.maskCommand)
    }

    private static func isChrome(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundleIdentifier == "com.google.Chrome" || bundleIdentifier.hasPrefix("com.google.Chrome.")
    }

    mutating func advance(by wheelDelta: Double, at location: CGPoint, to pid: pid_t, bundleIdentifier: String? = nil)
        -> (events: [OutputEvent], startsGesture: Bool)? {
        guard wheelDelta.isFinite, wheelDelta != 0 else { return nil }
        // Equal travel in opposite directions produces reciprocal scale factors.
        let logScale = min(0.2, max(-0.2, wheelDelta * 0.01))
        let magnification = expm1(logScale)
        if let destination = target, destination.pid == pid {
            guard let changed = makeEvent(.changed, magnification: magnification, target: destination) else { return nil }
            return ([changed], false)
        }

        let isChrome = Self.isChrome(bundleIdentifier)
        // Let the WindowServer route these gestures to Chrome and WeChat's image viewer.
        let usesHIDTap = isChrome || bundleIdentifier == "com.tencent.xinWeChat"
        let destination = Target(pid: pid, location: location, usesHIDTap: usesHIDTap)
        guard let began = makeEvent(.began, target: destination) else { return nil }

        var opening = [began]
        // Chrome accumulates scale until it passes 1.5 or 0.667. Keep the
        // first update below the threshold so the actual wheel delta crosses it.
        if isChrome, abs(logScale) >= 0.00001 {
            let threshold = log(logScale > 0 ? 1.5 : 0.667)
            let primingMagnification = expm1(threshold - logScale / 2)
            guard let priming = makeEvent(.changed, magnification: primingMagnification, target: destination) else { return nil }
            opening.append(priming)
        }
        guard let changed = makeEvent(.changed, magnification: magnification, target: destination) else { return nil }
        opening.append(changed)

        if let ended = end() { opening.insert(ended, at: 0) }
        target = destination
        return (opening, true)
    }

    mutating func end() -> OutputEvent? {
        guard let destination = target else { return nil }
        target = nil
        return makeEvent(.ended, target: destination)
    }

    // AppKit decodes magnify phases from the same private Quartz gesture fields as phased trackpad scrolling.
    private func makeEvent(_ phase: Phase, magnification: Double = 0, target: Target) -> OutputEvent? {
        guard let event = createEvent(), let type = CGEventType.appKitGesture else { return nil }
        event.type = type
        // HID posting moves the cursor. The posting queue supplies the live
        // position after checking which application owns the destination.
        if !target.usesHIDTap {
            event.location = target.location
        }
        event.flags = []
        event.setIntegerValueField(TrackpadEventField.gestureSubtype, value: Self.zoomSubtype)
        event.setIntegerValueField(TrackpadEventField.gesturePhase, value: phase.rawValue)
        event.setDoubleValueField(Self.magnificationField, value: magnification)
        return OutputEvent(event: event, pid: target.pid, usesHIDTap: target.usesHIDTap, phase: phase)
    }
}

/// Tracks only gestures whose began event was delivered to the intended process.
struct PinchDelivery {
    private var activePID: pid_t?

    mutating func canDeliver(_ output: PinchGesture.OutputEvent, to windowPID: pid_t?) -> Bool {
        guard windowPID == output.pid else {
            if activePID == output.pid { activePID = nil }
            return false
        }
        switch output.phase {
        case .began:
            activePID = output.pid
        case .changed:
            guard activePID == output.pid else { return false }
        case .ended:
            guard activePID == output.pid else { return false }
            activePID = nil
        }
        return true
    }
}
