import Cocoa

/// Dock reads pixel wheels between Session and Annotated Session. This sink
/// owns one grid's fractional points on the serial output queue.
final class DockGridOutput: ScrollOutputSink {
    private let bounds: CGRect
    private let pid: pid_t
    private let source: CGEventSource
    private var points = ScrollPointAccumulator()

    init?(bounds: CGRect, pid: pid_t) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return nil }
        source.userData = ScrollUtils.SyntheticWheel.session.rawValue
        source.localEventsSuppressionInterval = 0
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        self.source = source
        self.pid = pid
        self.bounds = bounds
    }

    func frame(y: Double, x: Double, at location: CGPoint) {
        guard bounds.contains(location), let event = makeWheel(y: y, x: x),
              bounds.contains(event.location) else { return }
        event.post(tap: .cgSessionEventTap)
        if ScrollMonitorTrace.isRecording {
            ScrollMonitorTrace.shared.recordPosted(event, to: .tap(.cgSessionEventTap))
        }
    }

    func makeWheel(y: Double, x: Double) -> CGEvent? {
        let delta = points.quantize((y, x), for: pid)
        guard let dy = Int32(exactly: delta.y), let dx = Int32(exactly: delta.x), dy != 0 || dx != 0,
              let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: dy, wheel2: dx, wheel3: 0),
              ScrollUtils.shared.syntheticWheel(event) == .session else { return nil }
        return event
    }

    func end(at location: CGPoint) {
        points = ScrollPointAccumulator()
    }
}
