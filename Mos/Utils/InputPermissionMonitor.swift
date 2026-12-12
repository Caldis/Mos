import Cocoa

extension Notification.Name {
    static let mosInputPermissionChanged = Notification.Name("mosInputPermissionChanged")
}

final class InputPermissionMonitor {
    static let shared = InputPermissionMonitor()

    let gate: InputPermissionGate
    private let probeInterval: TimeInterval
    private let sample: () -> Bool
    private let notificationCenter: NotificationCenter
    private let scheduler = DispatchQueue(label: "com.caldis.Mos.permission-scheduler", qos: .userInitiated)
    // .userInitiated: a probe delayed past the lease under load tears down all input services.
    private let worker = DispatchQueue(label: "com.caldis.Mos.permission-probe", qos: .userInitiated)
    private var currentRun: Run?
    // Includes a Quartz call still returning from a previous session.
    private var checking = false

    private final class Run {
        let timer: DispatchSourceTimer
        var nextCheck: TimeInterval
        var firstCheckDeadline: TimeInterval?
        var lastStart: TimeInterval?
        var needsFreshCheck = false
        var usedRetry = false

        init(timer: DispatchSourceTimer, now: TimeInterval, leaseDuration: TimeInterval) {
            self.timer = timer
            nextCheck = now
            firstCheckDeadline = now + leaseDuration
        }
    }

    init(probeInterval: TimeInterval = 3, leaseDuration: TimeInterval = 4.25,
         sample: @escaping () -> Bool = InputPermissionProbe.sample,
         notificationCenter: NotificationCenter = .default) {
        self.probeInterval = probeInterval
        self.sample = sample
        self.notificationCenter = notificationCenter
        gate = InputPermissionGate(leaseDuration: leaseDuration)
    }

    var isAuthorized: Bool { gate.isAuthorized }

    func start() {
        scheduler.sync {
            guard currentRun == nil else { return }
            // .strict: a timer deferred by App Nap or coalescing past the 1.25 s lease margin
            // would expire the lease and tear down every input service.
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: scheduler)
            let run = Run(timer: timer, now: ProcessInfo.processInfo.systemUptime, leaseDuration: gate.leaseDuration)
            currentRun = run
            timer.setEventHandler { [weak self, weak run] in
                guard let self, let run, self.currentRun === run else { return }
                self.tick(run)
            }
            timer.schedule(deadline: .now())
            timer.resume()
        }
    }

    func stop() {
        scheduler.sync {
            currentRun?.timer.cancel()
            currentRun = nil
            gate.update(.unchecked, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    // System notifications only request a real check. Bursts share one follow-up.
    func requestCheck() {
        scheduler.async {
            guard let run = self.currentRun else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // Keep the last signal in a burst, including one received during a sample.
            let earliest = (run.lastStart ?? -.infinity) + min(0.2, self.probeInterval)
            run.needsFreshCheck = self.checking
            run.nextCheck = min(run.nextCheck, max(now, earliest))
            self.schedule(run)
        }
    }

    private func tick(_ run: Run) {
        let now = ProcessInfo.processInfo.systemUptime
        expireIfNeeded(run, at: now)
        if !checking && now >= run.nextCheck {
            checking = true
            run.lastStart = now
            run.needsFreshCheck = false
            run.nextCheck = .infinity
            let previousDeadline = gate.expiresAt
            worker.async {
                let available = self.sample()
                self.scheduler.async {
                    self.complete(available, started: now, previousDeadline: previousDeadline, run: run)
                }
            }
        }
        schedule(run)
    }

    private func complete(_ available: Bool, started: TimeInterval, previousDeadline: TimeInterval?, run: Run) {
        checking = false
        guard let current = currentRun else { return }
        guard current === run else { schedule(current); return }
        defer { schedule(run) }
        let now = ProcessInfo.processInfo.systemUptime
        expireIfNeeded(run, at: now)
        // A returning Quartz call cannot revive an expired lease or predate a change hint.
        let deadline = min(started + gate.leaseDuration, previousDeadline ?? .infinity)
        if run.needsFreshCheck && available {
            // The hint already scheduled a sample after this one.
            return
        }
        if now >= deadline {
            run.nextCheck = now
        } else if available {
            run.firstCheckDeadline = nil
            run.usedRetry = false
            update(.available, at: started)
            run.nextCheck = started + probeInterval
        } else if !run.usedRetry && gate.state != .unavailable {
            run.usedRetry = true
            run.nextCheck = now + min(0.2, probeInterval / 4)
        } else if !gate.isAuthorized {
            run.firstCheckDeadline = nil
            update(.unavailable, at: now)
            run.nextCheck = min(run.nextCheck, now + probeInterval)
        }
        // After a failed renewal and retry only a new hint or lease expiry can start another check.
    }

    private func expireIfNeeded(_ run: Run, at now: TimeInterval) {
        if gate.expire(at: now) {
            run.usedRetry = false
            publishChange(.unavailable)
            run.nextCheck = now
        } else if let deadline = run.firstCheckDeadline, now >= deadline {
            run.firstCheckDeadline = nil
            update(.unavailable, at: now)
        }
    }

    private func schedule(_ run: Run) {
        let expiry = gate.expiresAt ?? run.firstCheckDeadline ?? .infinity
        let next = min(checking ? .infinity : run.nextCheck, expiry)
        if next.isFinite {
            let delay = max(0, next - ProcessInfo.processInfo.systemUptime)
            run.timer.schedule(deadline: .now() + delay, leeway: .milliseconds(next == expiry ? 10 : 25))
        } else {
            run.timer.schedule(deadline: .distantFuture)
        }
    }

    private func update(_ state: InputPermissionGate.State, at time: TimeInterval) {
        if gate.update(state, at: time) { publishChange(state) }
    }

    private func publishChange(_ state: InputPermissionGate.State) {
        NSLog("Input permission probe: %@", state == .available ? "granted" : "unavailable")
        DispatchQueue.main.async { [gate, notificationCenter] in
            guard gate.state == state else { return }
            notificationCenter.post(name: .mosInputPermissionChanged, object: nil)
        }
    }
}
