import Cocoa
import QuartzCore

// Standalone slice of ApplicationSwitcherMonitor without the app's Utils.
func assertMainThread() { precondition(Thread.isMainThread) }

struct Trace: Codable {
    let version: Int
    var frames: [Frame]
}

struct Frame: Codable {
    let ms: Int
    let generation: Int
    var width: Double?
    var height: Double?
    var button: [Double]?
    var progress: Bool?
    var global: Bool?
    var inside: Bool?
    var ownerInput: Bool?
    var expect: String?
}

func fail(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

let owner: pid_t = 42
func wheel() -> CGEvent {
    guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                              wheel1: 3, wheel2: 0, wheel3: 0) else { fail("CGEvent unavailable") }
    event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
    return event
}

func replay(_ trace: Trace) {
    guard trace.version == 1, !trace.frames.isEmpty else { fail("Expected a v1 trace with frames") }
    let event = wheel()
    var generation = 0, last = -1, checks = 0
    var region: ScrollSceneRegion?
    for frame in trace.frames {
        guard frame.ms >= last, frame.generation > 0 else { fail("Invalid time or generation") }
        last = frame.ms
        let now = Double(last) / 1000
        if frame.generation > generation {
            generation = frame.generation
            region = nil
        }
        if let active = region, active.expires <= now { region = nil }
        if frame.generation == generation, frame.width != nil || frame.progress != nil {
            var evidence = ScrollCaptureEvidence(window: CGRect(x: 0, y: 0, width: 32768, height: 32768),
                                                 width: frame.width, height: frame.height)
            if frame.progress == true { evidence.progress = "1 × 1 px ↕ +0 px" }
            if let b = frame.button {
                guard b.count == 4 else { fail("Invalid button") }
                evidence.startButton = CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
            }
            region = evidence.selection(previous: region?.bounds).map {
                ScrollSceneRegion(id: .iShotManual, action: .underlyingNative, bounds: $0, owner: owner, priority: 20, expires: now + ScrollSceneRegion.lifetime)
            }
        }
        if let active = region {
            // Expiration uses the trace clock. The tap reads the process clock.
            ScrollSceneRouter.publish(ScrollSceneRegion(id: .iShotManual, action: active.action, bounds: active.bounds,
                                      owner: owner, priority: active.priority, expires: .greatestFiniteMagnitude))
            event.location = frame.inside == false ? CGPoint(x: active.bounds.maxX, y: active.bounds.midY)
                                                   : CGPoint(x: active.bounds.midX, y: active.bounds.midY)
        } else {
            ScrollSceneRouter.publish(nil)
        }
        if let global = frame.global { MosScrollSceneSetGlobal(global) }
        event.setIntegerValueField(.eventSourceUnixProcessID, value: frame.ownerInput == true ? Int64(owner) : 0)
        let actual = String(describing: ScrollSceneRouter.action(for: event))
        if let expected = frame.expect {
            guard expected == actual else { fail("At \(last)ms expected \(expected), got \(actual)") }
            checks += 1
        } else {
            print("\(last)ms \(actual)")
        }
    }
    print("Replayed \(trace.frames.count) frames, \(checks) assertions")
}

// Only the annotation geometry relative to its own window and a progress flag leave the probe.
func capture() throws {
    guard AXIsProcessTrusted() else { fail("Accessibility unavailable") }
    let start = CACurrentMediaTime()
    var trace = Trace(version: 1, frames: [])
    var previousPID: pid_t?
    var generation = 1
    while CACurrentMediaTime() - start < 8 {
        let apps = ScrollSceneCatalog.regions.filter { $0.id == .iShotManual }.flatMap(\.bundles)
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        let samples = apps.compactMap { app -> (pid_t, ScrollCaptureEvidence)? in
            let pid = app.processIdentifier
            guard let evidence = ScrollSceneProbe(pid: pid).capture() else { return nil }
            return (pid, evidence)
        }
        let sample = samples.count == 1 ? samples.first : nil
        if previousPID != sample?.0 { generation += 1 }
        previousPID = sample?.0
        var frame = Frame(ms: Int((CACurrentMediaTime() - start) * 1000), generation: generation)
        if let evidence = sample?.1, let window = evidence.window {
            frame.width = evidence.width
            frame.height = evidence.height
            frame.progress = evidence.progress != nil
            if let b = evidence.startButton {
                frame.button = [b.minX - window.minX, b.minY - window.minY, b.width, b.height]
            }
        }
        trace.frames.append(frame)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    FileHandle.standardOutput.write(try JSONEncoder().encode(trace))
}

let batch = 256

@inline(never)
func sample(_ read: () -> Bool) -> [Double] {
    var hits = 0
    var times = [Double]()
    times.reserveCapacity(10000)
    for _ in 0..<10000 {
        let start = CACurrentMediaTime()
        for _ in 0..<batch {
            if read() { hits += 1 }
        }
        times.append((CACurrentMediaTime() - start) * (1e9 / Double(batch)))
    }
    precondition(hits == 0 || hits == times.count * batch)
    return times
}

func bench() {
    let event = wheel()
    let previous = ApplicationSwitcherSharedState()
    let box = CGRect(x: 10, y: 10, width: 100, height: 100)
    print("Decision only, ns per read, 5 rounds x 10000 batches of \(batch). Candidate resolution outside timing.")
    print("candidates path p50 p95 p99 previousLockP95")
    for count in [0, 1, 2, 5, 10, 30] {
        let candidates = (0..<count).map { i in
            ScrollSceneRegion(id: .iShotManual, action: .underlyingNative, bounds: box, owner: owner, priority: i, expires: .greatestFiniteMagnitude)
        }
        let best = ScrollSceneRegion.resolve(candidates, at: 0)
        for path in count == 0 ? ["idle"] : ["idle", "outside", "inside", "global"] {
            ScrollSceneRouter.publish(path == "idle" ? nil : best)
            MosScrollSceneSetGlobal(path == "global")
            event.location = path == "inside" ? CGPoint(x: 20, y: 20) : .zero
            var old = [Double](), new = [Double]()
            let baseline = { previous.isActive }
            let decision = { ScrollSceneRouter.action(for: event) != .standard }
            precondition(decision() == (path == "inside" || path == "global"))
            for round in 0..<5 {
                if round % 2 == 0 { old += sample(baseline) }
                new += sample(decision)
                if round % 2 == 1 { old += sample(baseline) }
            }
            old.sort()
            new.sort()
            print(count, path, String(format: "%.2f %.2f %.2f %.2f", new[25000], new[47500], new[49500], old[47500]))
        }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args == ["bench"] {
    bench()
} else if args.count == 2 && args.first == "replay" {
    try replay(JSONDecoder().decode(Trace.self, from: Data(contentsOf: URL(fileURLWithPath: args[1]))))
} else if args == ["capture", "ishot-manual", "--live"] {
    try capture()
} else {
    fail("Expected replay <fixture>, bench or capture ishot-manual --live")
}
