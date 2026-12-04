import CoreGraphics

enum InputPermissionProbe {
    // A set bit for kCGEventNull. A zero mask requests no event types at all.
    static let eventMask = CGEventMask(1) << CGEventType.null.rawValue

    static func sample() -> Bool {
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil
        ) else { return false }
        // Creating the active tap is the capability check. No run-loop source is needed.
        CFMachPortInvalidate(tap)
        return true
    }
}
