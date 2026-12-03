import Cocoa

extension Notification.Name {
    static let mosInputPermissionChanged = Notification.Name("mosInputPermissionChanged")
}

final class InputPermissionMonitor {
    static let shared = InputPermissionMonitor()

    // Probe results have a freshness limit independent of the check interval.
    private static let maximumProbeAge: TimeInterval = 2
    private static let normalProbeTimeout: TimeInterval = 0.9
    private static let schedulingMargin: TimeInterval = 0.35

    let gate: InputPermissionGate
    private let probeInterval: TimeInterval
    private let sample: (TimeInterval) -> InputPermissionProbe.Result
    private let notificationCenter: NotificationCenter
    private let schedulerQueue = DispatchQueue(label: "com.caldis.Mos.permission-scheduler", qos: .userInitiated)
    private let probeQueue = DispatchQueue(label: "com.caldis.Mos.permission-probe", qos: .utility)
    private var currentRun: Run?

    private final class Run {
        let timer: DispatchSourceTimer
        var nextProbeAt: TimeInterval?
        var lastResult: InputPermissionProbe.Result?
        var lastGrantDuration: TimeInterval = 0
        var isRetry = false

        init(timer: DispatchSourceTimer, now: TimeInterval) {
            self.timer = timer
            nextProbeAt = now
        }
    }

    init(probeInterval: TimeInterval = 3,
         sample: @escaping (TimeInterval) -> InputPermissionProbe.Result = InputPermissionProbe.sample,
         notificationCenter: NotificationCenter = .default) {
        self.probeInterval = probeInterval
        self.sample = sample
        self.notificationCenter = notificationCenter
        gate = InputPermissionGate(leaseDuration: probeInterval + Self.normalProbeTimeout + Self.schedulingMargin)
    }

    var isAuthorized: Bool { gate.isAuthorized }
    var access: InputPermissionProbe.Access? { gate.access }

    func start() {
        schedulerQueue.sync {
            guard currentRun == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: schedulerQueue)
            let run = Run(timer: timer, now: ProcessInfo.processInfo.systemUptime)
            currentRun = run
            timer.setEventHandler { [weak self, weak run] in
                guard let self = self, let run = run, self.currentRun === run else { return }
                self.timerFired(for: run)
            }
            timer.schedule(deadline: .now())
            timer.resume()
        }
    }

    func stop() {
        schedulerQueue.sync {
            currentRun?.timer.cancel()
            currentRun = nil
            gate.update(access: nil, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func timerFired(for run: Run) {
        let now = ProcessInfo.processInfo.systemUptime
        expireAuthorization(at: now)
        if let nextProbeAt = run.nextProbeAt, now >= nextProbeAt {
            run.nextProbeAt = nil
            // Fast healthy probes leave time for one retry. A cold start or a known
            // slow helper gets the full freshness window, under the same lease deadline.
            let useShortTimeout = gate.isAuthorized && !run.isRetry && run.lastGrantDuration < Self.normalProbeTimeout
            let timeout = useShortTimeout ? Self.normalProbeTimeout : Self.maximumProbeAge
            // A blocked system probe must not delay tap release at lease expiry.
            probeQueue.async { [weak self, weak run] in
                guard let self = self, let run = run else { return }
                let started = ProcessInfo.processInfo.systemUptime
                let result = self.sample(timeout)
                self.schedulerQueue.async {
                    self.completeProbe(result, started: started, for: run)
                }
            }
        }
        scheduleNextDeadline(for: run)
    }

    private func completeProbe(_ result: InputPermissionProbe.Result, started: TimeInterval, for run: Run) {
        guard currentRun === run else { return }
        let now = ProcessInfo.processInfo.systemUptime
        expireAuthorization(at: now)
        let duration = now - started
        let stale = result == .access(.granted) && duration >= min(Self.maximumProbeAge, gate.leaseDuration)
        let reading = stale ? .unavailable("stale grant") : result
        if run.lastResult != reading {
            NSLog("Input permission probe: %@ (%.0f ms)", reading.description, duration * 1000)
            run.lastResult = reading
        }
        run.nextProbeAt = started + probeInterval
        switch reading {
        case .access(.granted):
            if gate.update(access: .granted, at: started) { publishChange() }
            run.isRetry = false
            run.lastGrantDuration = duration
            // Start earlier when a successful helper needs more than its usual budget.
            run.nextProbeAt = started + probeInterval - max(0, duration - Self.normalProbeTimeout)
        case .access(.denied):
            if gate.update(access: .denied, at: now) { publishChange() }
            run.isRetry = false
        case .access(.notDetermined), .unavailable:
            if reading == .access(.notDetermined), !gate.isAuthorized,
               gate.update(access: .notDetermined, at: now) { publishChange() }
            // Retry once while the last grant is valid, without renewing its deadline.
            run.isRetry = gate.isAuthorized && !run.isRetry
            if run.isRetry { run.nextProbeAt = now }
        }
        scheduleNextDeadline(for: run)
    }

    private func scheduleNextDeadline(for run: Run) {
        let probeAt = run.nextProbeAt ?? .infinity
        let expiresAt = gate.expiresAt ?? .infinity
        let next = min(probeAt, expiresAt)
        if next.isFinite {
            let delay = max(0, next - ProcessInfo.processInfo.systemUptime)
            let leeway: DispatchTimeInterval = .milliseconds(expiresAt <= probeAt ? 25 : 100)
            run.timer.schedule(deadline: .now() + delay, leeway: leeway)
        } else {
            run.timer.schedule(deadline: .distantFuture)
        }
    }

    private func expireAuthorization(at now: TimeInterval) {
        if gate.expire(at: now) {
            NSLog("Input permission probe expired; event taps released")
            publishChange()
        }
    }

    private func publishChange() {
        DispatchQueue.main.async { [notificationCenter] in
            notificationCenter.post(name: .mosInputPermissionChanged, object: nil)
        }
    }
}
