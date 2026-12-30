import AppKit
import Darwin
import QuartzCore
import os

enum ScrollPipelineBenchmark {
    struct Display: Encodable {
        let id: CGDirectDisplayID
        let name: String
        let hz: Double
    }

    struct Sample: Encodable {
        let stream: String
        let timestamp: Double
        var y: Double = 0
        var x: Double = 0
        var interval: Double = 0
        var eventTimestamp: String?
        var scrollPhase: Double?
        var momentumPhase: Double?
        var isCompanion: Bool?
        var companionSubtype: Int64?
        var companionPhase: Int64?
    }

    struct Selection: Encodable {
        let planUs: Double
        let bindingUs: Double
    }

    struct Start: Encodable {
        let phase: String
        let clock: String
        let clockDisplayID: CGDirectDisplayID?
        let targetHz: Double?
        let selection: Selection
        let submitUs: Double
        let firstTickMs: Double
        let firstMovementMs: Double
    }

    struct Run: Encodable {
        let mode: String
        let display: Display
        let clock: String
        let clockDisplay: Display?
        let normalized: Bool
        let targetHz: Double?
        let inputs: Int
        let firstInput: Double
        let measurementStart: Double?
        let measurementEnd: Double?
        let cpuSeconds: Double?
        let firstSelection: Selection?
        let samples: [Sample]
        let drops: UInt64
        let naturalStop: Bool?
        let allocCount: UInt64?
        let peakRssKb: Int64?
        let queueDelayP50Us: Double?
        let queueDelayP95Us: Double?
        let stopOnCallbackThread: Bool?
        let idleTicks: Int?
        let idleOutputs: Int?
        let clockStillRunningAfterIdle: Bool?
    }

    struct PostQueueLatencyResult: Encodable {
        let frames: Int
        let deliveredFrames: Int
        let sampleCount: Int
        let drops: UInt64
        let p50Us: Double?
        let p95Us: Double?
    }

    struct UpstreamMicrobenchResult: Encodable {
        let scrollEventNsPerInputP50: Double
        let scrollEventAllocsPerInput: Double?
        let targetAppHitNsPerLookupP50: Double?
        let targetAppHitAllocsPerLookup: Double?
        let targetAppMissNsPerLookupP50: Double
        let launchpadSteadyNsPerCheckP50: Double?
        let launchpadColdCheckUs: Double?
        let launchpadColdWallUs: Double?
        let checksum: Double
    }

    struct HeadlessOutput: Encodable {
        let mode: String
        let supportsNormalization: Bool
        let supportsSimTrackpadCompanions: Bool
        let supportsPostQueueLatency: Bool
        let microbench: MicrobenchResult
        let upstreamMicrobench: UpstreamMicrobenchResult?
        let isolationAudit: IsolationAudit
        let postQueueLatency: PostQueueLatencyResult
    }

    struct MicrobenchResult: Encodable {
        let iterations: Int
        let rounds: Int
        let nsPerTickRounds: [Double]
        let coreAllocs: UInt64?
        let normalized: Bool
        let checksum: Double
    }

    struct IsolationAudit: Encodable {
        let staleFramesLeaked: Int
        let droppedByGen: UInt64
    }

    struct SuiteScenario: Encodable {
        let id: String
        let normalized: Bool
        let simTrackpad: Bool
        let display: Display
        let clock: String
        let clockDisplay: Display?
        let inputs: Int
        let firstInput: Double
        let naturalStop: Bool
        let drops: UInt64
        let stopOnCallbackThread: Bool
        let idleTicks: Int
        let idleOutputs: Int
        let clockStillRunningAfterIdle: Bool
        let samples: [Sample]
    }

    struct SuiteOutput: Encodable {
        let mode: String
        let display: Display
        let supportsNormalization: Bool
        let supportsSimTrackpadCompanions: Bool
        let microbench: MicrobenchResult
        let isolationAudit: IsolationAudit
        let postQueueLatency: PostQueueLatencyResult?
        let starts: [Start]
        let scenarios: [SuiteScenario]
    }

    private static var lock = os_unfair_lock_s()
    private static var samples = [Sample]()
    private static var selections = [Selection]()
    private static var queueDelaysUs = [Double]()
    private static var recordedStopOnCallbackThread = false
    static var targetHz: Double?
    static var pinnedDisplay: CGDirectDisplayID?
    static var testTargetHz: Double?
    static var inputDisplay: Display?
    private static let ticksPerSecond: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return 1e9 * Double(timebase.denom) / Double(timebase.numer)
    }()

    // MARK: - 线程与进程级 malloc 计数 (原始指针状态避免新线程触发 swift_beginAccess -> SwiftTLSContext 递归)

    private typealias MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    private struct AllocState {
        var count: Int64 = 0
        var allThreads: Int32 = 0
        var active: Int32 = 0
        var targetThread: pthread_t? = nil
        var prev: MallocLoggerFn? = nil
    }
    private static let allocStatePtr: UnsafeMutablePointer<AllocState> = {
        let p = UnsafeMutablePointer<AllocState>.allocate(capacity: 1)
        p.initialize(to: AllocState())
        return p
    }()
    private static var allocLock = os_unfair_lock_s()

    private static let countingMallocLogger: MallocLoggerFn = { flags, a1, a2, a3, res, hot in
        let st = ScrollPipelineBenchmark.allocStatePtr
        if let prev = st.pointee.prev { prev(flags, a1, a2, a3, res, hot) }
        if st.pointee.active != 0 && (flags & 2) != 0 {
            if st.pointee.allThreads != 0 {
                OSAtomicIncrement64Barrier(&st.pointee.count)
            } else if let target = st.pointee.targetThread, pthread_equal(pthread_self(), target) != 0 {
                st.pointee.count &+= 1
            }
        }
    }

    private static func startMallocCounting(allThreads: Bool) -> Bool {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return false }
        let ptr = sym.assumingMemoryBound(to: MallocLoggerFn?.self)
        let st = allocStatePtr
        os_unfair_lock_lock(&allocLock)
        st.pointee.count = 0
        st.pointee.allThreads = allThreads ? 1 : 0
        st.pointee.targetThread = allThreads ? nil : pthread_self()
        st.pointee.prev = ptr.pointee
        OSMemoryBarrier()
        st.pointee.active = 1
        OSMemoryBarrier()
        ptr.pointee = countingMallocLogger
        os_unfair_lock_unlock(&allocLock)
        return true
    }

    private static func stopMallocCounting() -> UInt64 {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return 0 }
        let ptr = sym.assumingMemoryBound(to: MallocLoggerFn?.self)
        let st = allocStatePtr
        os_unfair_lock_lock(&allocLock)
        st.pointee.active = 0
        OSMemoryBarrier()
        ptr.pointee = st.pointee.prev
        OSMemoryBarrier()
        let total = UInt64(max(0, st.pointee.count))
        st.pointee.prev = nil
        st.pointee.targetThread = nil
        st.pointee.allThreads = 0
        os_unfair_lock_unlock(&allocLock)
        return total
    }

    // MARK: - 钩子回调

    static func recordOutput(_ event: CGEvent, targetPID: pid_t, isCompanion: Bool = false) {
        if isCompanion {
            let subtype = event.getIntegerValueField(CGEventField(rawValue: 110)!)
            let gPhase = event.getIntegerValueField(CGEventField(rawValue: 132)!)
            append(Sample(
                stream: "companion",
                timestamp: CACurrentMediaTime(),
                y: 0,
                x: 0,
                eventTimestamp: String(event.timestamp),
                isCompanion: true,
                companionSubtype: subtype,
                companionPhase: gPhase
            ))
            return
        }
        append(Sample(
            stream: "output",
            timestamp: CACurrentMediaTime(),
            y: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
            x: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
            eventTimestamp: String(event.timestamp),
            scrollPhase: event.getDoubleValueField(.scrollWheelEventScrollPhase),
            momentumPhase: event.getDoubleValueField(.scrollWheelEventMomentumPhase),
            isCompanion: false
        ))
    }

    static func recordTick(timestamp: Double, interval: Double) {
        append(Sample(stream: "clock", timestamp: timestamp, interval: interval))
    }

    static func recordPacedTick(timestamp: Double, interval: Double) {
        append(Sample(stream: "paced", timestamp: timestamp, interval: interval))
    }

    static func recordSmoothed(y: Double, x: Double) {
        append(Sample(stream: "smoothed", timestamp: CACurrentMediaTime(), y: y, x: x))
    }

    static func recordSelection(plan: Double, binding: Double) {
        os_unfair_lock_lock(&lock)
        selections.append(Selection(planUs: plan * 1e6, bindingUs: binding * 1e6))
        os_unfair_lock_unlock(&lock)
    }

    static func recordQueueDelay(_ seconds: Double) {
        let us = max(0.0, seconds * 1e6)
        os_unfair_lock_lock(&lock)
        queueDelaysUs.append(us)
        os_unfair_lock_unlock(&lock)
    }

    private static func resetQueueDelays() {
        os_unfair_lock_lock(&lock)
        queueDelaysUs.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&lock)
    }

    private static func snapshotQueueDelays() -> (count: Int, p50: Double?, p95: Double?) {
        os_unfair_lock_lock(&lock)
        let sorted = queueDelaysUs.sorted()
        os_unfair_lock_unlock(&lock)
        guard !sorted.isEmpty else { return (0, nil, nil) }
        let p50 = sorted[sorted.count / 2]
        let p95Idx = min(sorted.count - 1, max(0, Int(ceil(0.95 * Double(sorted.count))) - 1))
        return (sorted.count, p50, sorted[p95Idx])
    }

    static func recordStopThread(isMain: Bool) {
        if !isMain {
            os_unfair_lock_lock(&lock)
            recordedStopOnCallbackThread = true
            os_unfair_lock_unlock(&lock)
        }
    }

    static func outputCount() -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return samples.reduce(0) { $0 + ($1.stream == "output" ? 1 : 0) }
    }

    private static func append(_ sample: Sample) {
        os_unfair_lock_lock(&lock)
        samples.append(sample)
        os_unfair_lock_unlock(&lock)
    }

    private static func resetBuffers() {
        os_unfair_lock_lock(&lock)
        samples.removeAll(keepingCapacity: true)
        selections.removeAll(keepingCapacity: true)
        queueDelaysUs.removeAll(keepingCapacity: true)
        recordedStopOnCallbackThread = false
        os_unfair_lock_unlock(&lock)
    }

    private static func snapshotSamples() -> ([Sample], [Selection], Bool) {
        os_unfair_lock_lock(&lock)
        let s = samples
        let sel = selections
        let stopCb = recordedStopOnCallbackThread
        os_unfair_lock_unlock(&lock)
        return (s, sel, stopCb)
    }

    private static func outputJSON<T: Encodable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        FileHandle.standardOutput.write(data)
        print()
    }

    private static func usageStats() -> (cpuSeconds: Double, maxRssKb: Int64) {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        // macOS ru_maxrss 单位为字节
        return (cpu, Int64(usage.ru_maxrss / 1024))
    }

    private static func waitUntil(_ target: UInt64) {
        while mach_absolute_time() < target {
            _ = mach_wait_until(target)
        }
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    private static func hasMovement() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return samples.contains { $0.stream == "output" && ($0.x != 0 || $0.y != 0) }
    }

    private static func drainOutputs(_ poster: ScrollPoster) {
        poster.benchmarkDrainOutputs()
    }

    private static func captureStarts(poster: ScrollPoster, event: CGEvent, options: OPTIONS_SCROLL_DEFAULT,
                                      alternate: CGPoint?, includeInvalidated: Bool) -> [Start] {
        var result = [Start]()
        let original = event.location
        let lastIndex: Int
        if !includeInvalidated {
            lastIndex = 3
        } else {
            lastIndex = alternate == nil ? 6 : 8
        }
        for index in 0...lastIndex {
            let phase: String
            if index == 6 {
                guard poster.invalidateBenchmarkFrameRate() else { break }
                phase = "invalidated"
            } else if index == 7, let alternate = alternate {
                event.location = alternate
                phase = "cross"
            } else if index == 8 {
                event.location = original
                phase = "return"
            } else {
                phase = index == 0 ? "cold" : "warm"
            }
            resetBuffers()
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            let start = CACurrentMediaTime()
            poster.benchmarkUpdateAndStart(event: event, duration: options.durationTransition,
                                           y: options.step, x: 0, speed: options.speed, targetPID: getpid())
            let submitted = CACurrentMediaTime()
            while !hasMovement() && CACurrentMediaTime() < start + 0.75 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            }

            let clock = poster.benchmarkClockName
            let display = poster.benchmarkDisplayID
            poster.stop()
            drainOutputs(poster)
            let (snapSamples, snapSelections, _) = snapshotSamples()
            let selection = snapSelections.first ?? Selection(planUs: 0, bindingUs: 0)
            let tick = snapSamples.first(where: { $0.stream == "paced" }) ?? snapSamples.first(where: { $0.stream == "clock" })
            guard let motion = snapSamples.first(where: { $0.stream == "output" && ($0.x != 0 || $0.y != 0) }) else {
                continue
            }
            let firstTickMs = tick.map { ($0.timestamp - start) * 1e3 } ?? (motion.timestamp - start) * 1e3
            result.append(Start(phase: phase, clock: clock, clockDisplayID: display, targetHz: targetHz,
                                selection: selection, submitUs: (submitted - start) * 1e6,
                                firstTickMs: firstTickMs,
                                firstMovementMs: (motion.timestamp - start) * 1e3))
        }
        return result
    }

    private static func runMicrobench(poster: ScrollPoster, iterations: Int = 50_000, rounds: Int = 5) -> MicrobenchResult {
        // 预热
        _ = poster.benchmarkRunCoreMicrobench(iterations: 2_000)
        var nsPerTick: [Double] = []
        var lastSum = 0.0
        var isNorm = false
        for _ in 0..<rounds {
            let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let res = poster.benchmarkRunCoreMicrobench(iterations: iterations)
            let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            nsPerTick.append(Double(t1 - t0) / Double(iterations))
            lastSum = res.sum
            isNorm = res.normalized
        }
        var coreAllocs: UInt64?
        if startMallocCounting(allThreads: false) {
            _ = poster.benchmarkRunCoreMicrobench(iterations: 5_000)
            coreAllocs = stopMallocCounting()
        }
        return MicrobenchResult(iterations: iterations, rounds: rounds, nsPerTickRounds: nsPerTick,
                                coreAllocs: coreAllocs, normalized: isNorm, checksum: lastSum)
    }

    private static func runUpstreamMicrobench(event: CGEvent) -> UpstreamMicrobenchResult? {
#if MOS_SLICE_HAS_UPSTREAM
        let rounds = 5
        let eventIters = 2_000
        let appIters = 10_000
        let lpIters = 5_000
        var checksum = 0.0

        // 1. ScrollEvent parse + reverse + normalize (-O)
        //    Each iteration consumes a pristine CGEvent (allocated outside the timed region) so in-place
        //    mutations by reverseY / normalizeY cannot alter subsequent iterations.
        func makePristineEventPool(_ count: Int) -> [CGEvent] {
            return (0..<count).map { _ in
                CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                        wheel1: 2, wheel2: 0, wheel3: 0)!
            }
        }
        for ev in makePristineEventPool(200) {
            let se = ScrollEvent(with: ev)
            ScrollEvent.reverseY(se)
            ScrollEvent.normalizeY(se, 33.6)
            checksum += se.Y.usableValue
        }
        var seRounds = [Double]()
        for _ in 0..<rounds {
            let pool = makePristineEventPool(eventIters)
            let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var i = 0
            while i < eventIters {
                let se = ScrollEvent(with: pool[i])
                ScrollEvent.reverseY(se)
                ScrollEvent.normalizeY(se, 33.6)
                checksum += se.Y.usableValue
                i += 1
            }
            let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            seRounds.append(Double(t1 - t0) / Double(eventIters))
        }
        var seAllocsPerInput: Double?
        let allocPool = makePristineEventPool(eventIters)
        if startMallocCounting(allThreads: false) {
            var i = 0
            while i < eventIters {
                let se = ScrollEvent(with: allocPool[i])
                ScrollEvent.reverseY(se)
                ScrollEvent.normalizeY(se, 33.6)
                checksum += se.Y.usableValue
                i += 1
            }
            let total = stopMallocCounting()
            seAllocsPerInput = Double(total) / Double(eventIters)
        }

        // 2. ScrollUtils.getTargetApplication (hit & miss against equal-sized 12-app EnhanceArray)
        let currentApp = NSRunningApplication.current
        let probeApp: NSRunningApplication
        if currentApp.bundleURL?.path != nil || currentApp.executableURL?.path != nil {
            probeApp = currentApp
        } else if let guiApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleURL?.path != nil || $0.executableURL?.path != nil
        }) {
            probeApp = guiApp
        } else {
            probeApp = currentApp
        }
        let realAppPath = probeApp.bundleURL?.path ?? probeApp.executableURL?.path
        let missFixtures = (0..<12).map { Application(path: "/Applications/FixtureMiss\($0).app", inherit: false) }
        var hitP50: Double? = nil
        var hitAllocsPerLookup: Double? = nil
        if let hitPath = realAppPath {
            var hitFixtures = (0..<11).map { Application(path: "/Applications/FixtureApp\($0).app", inherit: false) }
            hitFixtures.append(Application(path: hitPath, inherit: false))
            Options.shared.application.applications = EnhanceArray<Application>(withArray: hitFixtures, matchKey: "path")
            if ScrollUtils.shared.getTargetApplication(from: probeApp) != nil {
                for _ in 0..<200 {
                    if ScrollUtils.shared.getTargetApplication(from: probeApp) != nil { checksum += 1.0 }
                }
                var hitRounds = [Double]()
                for _ in 0..<rounds {
                    let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    var i = 0
                    while i < appIters {
                        if ScrollUtils.shared.getTargetApplication(from: probeApp) != nil { checksum += 1.0 }
                        i += 1
                    }
                    let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    hitRounds.append(Double(t1 - t0) / Double(appIters))
                }
                hitRounds.sort()
                hitP50 = hitRounds[hitRounds.count / 2]
                if startMallocCounting(allThreads: false) {
                    var i = 0
                    while i < 2_000 {
                        if ScrollUtils.shared.getTargetApplication(from: probeApp) != nil { checksum += 1.0 }
                        i += 1
                    }
                    let total = stopMallocCounting()
                    hitAllocsPerLookup = Double(total) / 2_000.0
                }
            }
        }

        // Miss case (same 12-app table size with no matching path)
        Options.shared.application.applications = EnhanceArray<Application>(withArray: missFixtures, matchKey: "path")
        precondition(ScrollUtils.shared.getTargetApplication(from: probeApp) == nil, "targetApp miss fixture unexpectedly matched")
        var missRounds = [Double]()
        for _ in 0..<rounds {
            let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var i = 0
            while i < appIters {
                if ScrollUtils.shared.getTargetApplication(from: probeApp) == nil { checksum += 1.0 }
                i += 1
            }
            let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            missRounds.append(Double(t1 - t0) / Double(appIters))
        }

        // 3. ScrollUtils.getLaunchpadActivity (skip if headless without GUI session to avoid crashing legacy pre-fix baselines on windowInfoList!)
        let hasGUISession = CGSessionCopyCurrentDictionary() != nil
        var coldCheckUs: Double? = nil
        var coldWallUs: Double? = nil
        var lpSteadyP50: Double? = nil
        if hasGUISession {
            ScrollUtils.shared.launchpadLastDetectTime = 0.0
            let wallT0 = CACurrentMediaTime()
            let coldT0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = ScrollUtils.shared.getLaunchpadActivity(withRunningApplication: currentApp)
            let coldT1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let wallT1 = CACurrentMediaTime()
            coldCheckUs = Double(coldT1 - coldT0) / 1_000.0
            coldWallUs = (wallT1 - wallT0) * 1_000_000.0

            var lpRounds = [Double]()
            for _ in 0..<rounds {
                let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                var i = 0
                while i < lpIters {
                    if !ScrollUtils.shared.getLaunchpadActivity(withRunningApplication: currentApp) { checksum += 1.0 }
                    i += 1
                }
                let t1 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                lpRounds.append(Double(t1 - t0) / Double(lpIters))
            }
            lpRounds.sort()
            lpSteadyP50 = lpRounds[lpRounds.count / 2]
        }

        seRounds.sort()
        missRounds.sort()
        _ = event
        return UpstreamMicrobenchResult(
            scrollEventNsPerInputP50: seRounds[seRounds.count / 2],
            scrollEventAllocsPerInput: seAllocsPerInput,
            targetAppHitNsPerLookupP50: hitP50,
            targetAppHitAllocsPerLookup: hitAllocsPerLookup,
            targetAppMissNsPerLookupP50: missRounds[missRounds.count / 2],
            launchpadSteadyNsPerCheckP50: lpSteadyP50,
            launchpadColdCheckUs: coldCheckUs,
            launchpadColdWallUs: coldWallUs,
            checksum: checksum
        )
#else
        _ = event
        return nil
#endif
    }

    private static func captureScenario(id: String, normalized: Bool, simTrackpad: Bool,
                                        eventsSpec: [(gapSec: Double, yUnit: Double, xUnit: Double)],
                                        display: Display, displays: [Display], poster: ScrollPoster,
                                        event: CGEvent, idleWaitSec: Double) -> SuiteScenario {
        Options.shared.configureBenchmark(normalized: normalized, simTrackpad: simTrackpad)
        let options = Options.shared.scroll
        resetBuffers()
        poster.benchmarkResetDiagnostics()

        let start = mach_absolute_time()
        var firstInput = 0.0
        var elapsed = 0.0
        for (idx, step) in eventsSpec.enumerated() {
            elapsed += step.gapSec
            if elapsed > 0 {
                waitUntil(start + UInt64(elapsed * ticksPerSecond))
            }
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            let now = CACurrentMediaTime()
            if idx == 0 { firstInput = now }
            append(Sample(stream: "input", timestamp: now, y: step.yUnit * options.step, x: step.xUnit * options.step,
                          interval: elapsed, eventTimestamp: String(event.timestamp)))
            poster.benchmarkUpdateAndStart(event: event, duration: options.durationTransition,
                                           y: step.yUnit * options.step, x: step.xUnit * options.step,
                                           speed: options.speed, targetPID: getpid())
        }

        while poster.benchmarkRunning && CACurrentMediaTime() < firstInput + 3.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        let actualClock = poster.benchmarkClockName
        let boundDisplay = displays.first(where: { $0.id == poster.benchmarkDisplayID })
        let stopped = !poster.benchmarkRunning
        if !stopped { poster.stop() }
        drainOutputs(poster)

        let (beforeIdleSamples, _, _) = snapshotSamples()
        let beforeTicks = beforeIdleSamples.reduce(0) { $0 + ($1.stream == "clock" ? 1 : 0) }
        let beforeOutputs = beforeIdleSamples.reduce(0) { $0 + ($1.stream == "output" ? 1 : 0) }

        // 静默期唤醒审计
        if idleWaitSec > 0 {
            let idleEnd = CACurrentMediaTime() + idleWaitSec
            while CACurrentMediaTime() < idleEnd {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            drainOutputs(poster)
        }
        let stillRunning = poster.benchmarkRunning
        if stillRunning { poster.stop(); drainOutputs(poster) }

        let (finalSamples, _, stopOnCb) = snapshotSamples()
        let afterTicks = finalSamples.reduce(0) { $0 + ($1.stream == "clock" ? 1 : 0) }
        let afterOutputs = finalSamples.reduce(0) { $0 + ($1.stream == "output" ? 1 : 0) }
        let drops = poster.benchmarkDrops()

        return SuiteScenario(
            id: id,
            normalized: normalized,
            simTrackpad: simTrackpad,
            display: display,
            clock: actualClock,
            clockDisplay: boundDisplay,
            inputs: eventsSpec.count,
            firstInput: firstInput,
            naturalStop: stopped,
            drops: drops,
            stopOnCallbackThread: stopOnCb,
            idleTicks: max(0, afterTicks - beforeTicks),
            idleOutputs: max(0, afterOutputs - beforeOutputs),
            clockStillRunningAfterIdle: stillRunning,
            samples: finalSamples.sorted { $0.timestamp < $1.timestamp }
        )
    }

    static func run(_ args: [String]) throws {
        precondition(args.first == "--mos-scroll-benchmark")
        if args.count > 1 && args[1] == "headless" {
            // 无屏 CI 模式在初始化 NSApplication / 枚举 NSScreen 之前直接执行, 兼容无 WindowServer 或无显示器环境
            Options.shared.configureBenchmark(normalized: true, simTrackpad: false)
            let poster = ScrollPoster.shared
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                      wheel1: 1, wheel2: 0, wheel3: 0) else {
                fatalError("Could not construct the fixture event")
            }
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
            samples.reserveCapacity(1_024)
            queueDelaysUs.reserveCapacity(1_024)

            let microbench = runMicrobench(poster: poster)
            let upstreamMicrobench = runUpstreamMicrobench(event: event)
            resetBuffers()
            let iso = poster.benchmarkProbeStaleFrameIsolation(event: event, targetPID: getpid())
            let isolationAudit = IsolationAudit(staleFramesLeaked: iso.leaked, droppedByGen: iso.droppedByGen)

            resetBuffers()
            let qFrames = 240
            let qRes = poster.benchmarkProbePostQueueLatency(event: event, targetPID: getpid(), frames: qFrames)
            let qStats = snapshotQueueDelays()
            let postQueueLatency = PostQueueLatencyResult(
                frames: qFrames,
                deliveredFrames: qRes.delivered,
                sampleCount: qStats.count,
                drops: qRes.drops,
                p50Us: qStats.p50,
                p95Us: qStats.p95
            )
#if MOS_BENCH_HAS_POST_QUEUE_PROBE
            let supportsPostQueueLatency = true
#else
            let supportsPostQueueLatency = false
#endif
            try outputJSON(HeadlessOutput(
                mode: "headless",
                supportsNormalization: poster.benchmarkSupportsNormalization,
                supportsSimTrackpadCompanions: poster.benchmarkSupportsSimTrackpadCompanions,
                supportsPostQueueLatency: supportsPostQueueLatency,
                microbench: microbench,
                upstreamMicrobench: upstreamMicrobench,
                isolationAudit: isolationAudit,
                postQueueLatency: postQueueLatency
            ))
            return
        }

        NSApplication.shared.setActivationPolicy(.prohibited)
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        let displays = NSScreen.screens.compactMap { screen -> Display? in
            guard let id = (screen.deviceDescription[screenNumber] as? NSNumber)?.uint32Value else { return nil }
            let nominal = CGDisplayCopyDisplayMode(id)?.refreshRate ?? 0
            let hz: Double
            if nominal > 0 {
                hz = nominal
            } else if #available(macOS 12.0, *) {
                hz = Double(screen.maximumFramesPerSecond)
            } else {
                hz = 60.0
            }
            let name: String
            if #available(macOS 10.15, *) {
                name = screen.localizedName
            } else {
                name = "Display-\(id)"
            }
            return Display(id: id, name: name, hz: hz)
        }
        if args[1] == "displays" {
            try outputJSON(displays)
            return
        }

        let mode = args[1]
        let isCPU = mode == "cpu"
        precondition(isCPU || mode == "curves" || mode == "selection" || mode == "starts" || mode == "suite")
        // Opt out of macOS App Nap / timer coalescing on .prohibited benchmark processes
        // so postQueue wakeups reflect foreground latency characteristics rather than background throttling.
        let benchActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Mos Scroll Pipeline Benchmark"
        )
        defer { ProcessInfo.processInfo.endActivity(benchActivity) }
        let normalized = args.count > 3 ? (args[3] == "on") : false
        let simTrackpad = value(after: "--sim-trackpad", in: args) == "on"
        let id = CGDirectDisplayID(args[2])
        guard let display = displays.first(where: { $0.id == id }) else {
            fatalError("The requested display is unavailable")
        }
        inputDisplay = display
        pinnedDisplay = value(after: "--pin-display", in: args).flatMap { CGDirectDisplayID($0) }
        testTargetHz = value(after: "--test-target-hz", in: args).flatMap { Double($0) }
        let bounds = CGDisplayBounds(display.id)
        let point = CGPoint(x: bounds.midX, y: bounds.midY)

        Options.shared.configureBenchmark(normalized: normalized, simTrackpad: simTrackpad)
        let options = Options.shared.scroll
        let poster = ScrollPoster.shared
        poster.create()
        if mode == "selection" {
            for _ in 0..<31 { poster.measureBenchmarkSelection() }
            poster.benchmarkStopKeeper()
            let (_, sels, _) = snapshotSamples()
            try outputJSON(sels)
            return
        }
        poster.benchmarkStartKeeper()

        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                  wheel1: 1, wheel2: 0, wheel3: 0) else {
            fatalError("Could not construct the fixture event")
        }
        event.location = point
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
        samples.reserveCapacity(2_048)
        queueDelaysUs.reserveCapacity(1_024)
        poster.benchmarkResetDiagnostics()

        if mode == "suite" {
            let microbench = runMicrobench(poster: poster)
            resetBuffers()
            let iso = poster.benchmarkProbeStaleFrameIsolation(event: event, targetPID: getpid())
            let isolationAudit = IsolationAudit(staleFramesLeaked: iso.leaked, droppedByGen: iso.droppedByGen)

            let postQueueLatency: PostQueueLatencyResult?
            #if MOS_BENCH_HAS_POST_QUEUE_PROBE
            resetBuffers()
            let qFrames = 240
            let qRes = poster.benchmarkProbePostQueueLatency(event: event, targetPID: getpid(), frames: qFrames)
            let qStatsSuite = snapshotQueueDelays()
            postQueueLatency = PostQueueLatencyResult(
                frames: qFrames,
                deliveredFrames: qRes.delivered,
                sampleCount: qStatsSuite.count,
                drops: qRes.drops,
                p50Us: qStatsSuite.p50,
                p95Us: qStatsSuite.p95
            )
            #else
            postQueueLatency = nil
            #endif

            Options.shared.configureBenchmark(normalized: normalized && poster.benchmarkSupportsNormalization, simTrackpad: false)
            let starts = captureStarts(poster: poster, event: event, options: Options.shared.scroll,
                                       alternate: nil, includeInvalidated: false)

            let burst6Spec: [(Double, Double, Double)] = [
                (0.0, 1, 0), (0.028, 1, 0), (0.028, 1, 0), (0.028, 1, 0), (0.028, 1, 0), (0.028, 1, 0),
            ]
            let reverseSpec: [(Double, Double, Double)] = [
                (0.0, 1, 0), (0.028, 1, 0), (0.028, 1, 0), (0.028, 1, 0), (0.076, -1, 0), (0.028, -1, 0),
            ]

            var scenarios: [SuiteScenario] = []
            scenarios.append(captureScenario(id: "single_notch", normalized: false, simTrackpad: false,
                                             eventsSpec: [(0.0, 1, 0)], display: display, displays: displays,
                                             poster: poster, event: event, idleWaitSec: 0.0))
            scenarios.append(captureScenario(id: "burst_6_legacy", normalized: false, simTrackpad: false,
                                             eventsSpec: burst6Spec, display: display, displays: displays,
                                             poster: poster, event: event, idleWaitSec: 0.45))
            if poster.benchmarkSupportsNormalization {
                scenarios.append(captureScenario(id: "burst_6_normalized", normalized: true, simTrackpad: false,
                                                 eventsSpec: burst6Spec, display: display, displays: displays,
                                                 poster: poster, event: event, idleWaitSec: 0.0))
            }
            scenarios.append(captureScenario(id: "reverse_flick", normalized: false, simTrackpad: false,
                                             eventsSpec: reverseSpec, display: display, displays: displays,
                                             poster: poster, event: event, idleWaitSec: 0.0))
            scenarios.append(captureScenario(id: "sim_trackpad_burst", normalized: false, simTrackpad: true,
                                             eventsSpec: burst6Spec, display: display, displays: displays,
                                             poster: poster, event: event, idleWaitSec: 0.0))

            poster.benchmarkStopKeeper()
            try outputJSON(SuiteOutput(
                mode: "suite",
                display: display,
                supportsNormalization: poster.benchmarkSupportsNormalization,
                supportsSimTrackpadCompanions: poster.benchmarkSupportsSimTrackpadCompanions,
                microbench: microbench,
                isolationAudit: isolationAudit,
                postQueueLatency: postQueueLatency,
                starts: starts,
                scenarios: scenarios
            ))
            return
        }

        if mode == "starts" {
            let alternate = value(after: "--alternate-display", in: args).flatMap { CGDirectDisplayID($0) }.map { id in
                let bounds = CGDisplayBounds(id)
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
            let starts = captureStarts(poster: poster, event: event, options: options,
                                       alternate: alternate, includeInvalidated: true)
            poster.benchmarkStopKeeper()
            try outputJSON(starts)
            return
        }

        let start = mach_absolute_time()
        let warmupInputs = 40
        let measuredInputs = 240
        let count = isCPU ? warmupInputs + measuredInputs : 6
        let gap = isCPU ? 1.0 / 80 : 0.028
        var firstInput = 0.0
        var measurementStart: Double?
        var measurementEnd: Double?
        var startCPU: Double?
        var measuredCPU: Double?
        var allocCountingActive = false
        var measuredAllocs: UInt64?

        for index in 0..<count {
            waitUntil(start + UInt64(Double(index) * gap * ticksPerSecond))
            if isCPU && index == warmupInputs {
                resetQueueDelays()
                startCPU = usageStats().cpuSeconds
                measurementStart = CACurrentMediaTime()
                allocCountingActive = startMallocCounting(allThreads: true)
            }
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            let now = CACurrentMediaTime()
            if index == 0 { firstInput = now }
            if !isCPU {
                append(Sample(stream: "input", timestamp: now, y: options.step, interval: Double(index) * gap,
                              eventTimestamp: String(event.timestamp)))
            }
            poster.benchmarkUpdateAndStart(event: event, duration: options.durationTransition,
                                           y: options.step, x: 0, speed: options.speed, targetPID: getpid())
        }

        var steadyQueueStats: (count: Int, p50: Double?, p95: Double?)?
        if isCPU {
            waitUntil(start + UInt64(Double(count) * gap * ticksPerSecond))
            if allocCountingActive {
                measuredAllocs = stopMallocCounting()
            }
            measurementEnd = CACurrentMediaTime()
            measuredCPU = usageStats().cpuSeconds - startCPU!
            // Freeze steady-state queue latency before stop()/drainOutputs() adds shutdown frames.
            steadyQueueStats = snapshotQueueDelays()
        } else {
            while poster.benchmarkRunning && CACurrentMediaTime() < firstInput + 3 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }

        let actualClock = poster.benchmarkClockName
        let boundDisplay = displays.first(where: { $0.id == poster.benchmarkDisplayID })
        let stopped = !poster.benchmarkRunning
        poster.stop()
        poster.benchmarkStopKeeper()
        drainOutputs(poster)
        let drops = poster.benchmarkDrops()
        let (finalSamples, finalSels, stopOnCb) = snapshotSamples()
        let qStats = steadyQueueStats ?? snapshotQueueDelays()
        let rssKb = usageStats().maxRssKb
        try outputJSON(Run(mode: mode, display: display, clock: actualClock, clockDisplay: boundDisplay,
                           normalized: normalized, targetHz: targetHz, inputs: isCPU ? measuredInputs : count,
                           firstInput: firstInput, measurementStart: measurementStart, measurementEnd: measurementEnd,
                           cpuSeconds: measuredCPU, firstSelection: finalSels.first,
                           samples: finalSamples.sorted { $0.timestamp < $1.timestamp }, drops: drops,
                           naturalStop: isCPU ? nil : stopped, allocCount: measuredAllocs, peakRssKb: rssKb,
                           queueDelayP50Us: qStats.p50, queueDelayP95Us: qStats.p95,
                           stopOnCallbackThread: stopOnCb, idleTicks: nil, idleOutputs: nil,
                           clockStillRunningAfterIdle: nil))
    }
}

try ScrollPipelineBenchmark.run(Array(CommandLine.arguments.dropFirst()))
