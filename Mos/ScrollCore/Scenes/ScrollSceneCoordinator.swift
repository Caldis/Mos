import Cocoa
import QuartzCore

/// Owns regional state on the same run loop as both taps. AX callbacks only
/// invalidate state, and blocking reads run on a bounded queue outside the taps.
final class ScrollSceneCoordinator {
    static let shared = ScrollSceneCoordinator()

    private final class Session {
        let application: NSRunningApplication
        let rules: [ScrollSceneRegistration]
        let pid: pid_t
        var observer: AXObserver?
        var state = ScrollSceneState()
        var pending: DispatchWorkItem?
        var running = false
        var dirty = false
        var lastQuery: CFTimeInterval = 0

        init(_ application: NSRunningApplication, _ rules: [ScrollSceneRegistration]) {
            self.application = application
            self.rules = rules
            self.pid = application.processIdentifier
        }
    }

    private let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "me.caldis.mos.scroll.scenes"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var sessions = [pid_t: Session]()
    private var observation: NSKeyValueObservation?
    private var observers = [(NotificationCenter, NSObjectProtocol)]()
    private var watchdog: Timer?
    private var current: ScrollSceneRegion?
    private var suspended = false
    private var catalog: ScrollSceneCatalog?
    private var activationObserver: NSObjectProtocol?

    var hasAdapterRegistrations: Bool { catalog?.adapters.isEmpty == false }

    private init() {}

    func start(onSwitcherActivation: @escaping () -> Void) {
        guard catalog == nil else { return }
        ApplicationSwitcherMonitor.shared.onActiveChanged = { active in
            if active { onSwitcherActivation() }
        }
        configure(Options.shared.scenes)
    }

    func update(_ settings: ScrollSceneSettings) {
        guard catalog != nil else { return }
        configure(settings)
    }

    private func configure(_ settings: ScrollSceneSettings) {
        dispatchPrecondition(condition: .onQueue(.main))
        let previous = catalog
        let plan = ScrollSceneCatalog(settings: settings, version: ProcessInfo.processInfo.operatingSystemVersion)
        catalog = plan
        if plan.monitorsSwitcher != (previous?.monitorsSwitcher ?? false) {
            if plan.monitorsSwitcher { ApplicationSwitcherMonitor.shared.start() }
            else { ApplicationSwitcherMonitor.shared.stop() }
        }
        if plan.adapters.isEmpty {
            stopObservingActivation()
        } else if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                ScrollAdapterCenter.shared.applicationActivated(app)
            }
        }
        guard plan.observesApplications else {
            stopObservingApplications()
            return
        }
        if observation == nil { observeApplications() }
        synchronize()
    }

    private func observeApplications() {
        suspended = false
        observation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async { self?.synchronize() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observe(workspace, name) { coordinator in
                coordinator.suspended = true
                coordinator.resetRegions()
                ScrollAdapterCenter.shared.synchronize([])
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observe(workspace, name) { coordinator in
                coordinator.suspended = false
                coordinator.synchronize()
            }
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { coordinator in
            coordinator.resetRegions()
            coordinator.synchronize()
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ body: @escaping (ScrollSceneCoordinator) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.observation != nil else { return }
            body(self)
        }
        observers.append((center, token))
    }

    func stop() {
        guard catalog != nil else { return }
        ApplicationSwitcherMonitor.shared.onActiveChanged = nil
        ApplicationSwitcherMonitor.shared.stop()
        stopObservingActivation()
        stopObservingApplications()
        ScrollAdapterCenter.shared.stop()
        catalog = nil
    }

    private func stopObservingActivation() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    private func stopObservingApplications() {
        observation?.invalidate()
        observation = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        resetRegions()
        ScrollAdapterCenter.shared.synchronize([])
    }

    private func resetRegions() {
        for session in sessions.values { detach(session) }
        sessions.removeAll()
        resolve()
    }

    private func synchronize() {
        guard observation != nil, !suspended, let catalog else { return }
        var targets: [ScrollAdapterSessions.Target] = []
        var live = Set<pid_t>()
        let applications = NSWorkspace.shared.runningApplications
        for app in applications {
            guard let bundle = app.bundleIdentifier else { continue }
            if let adapter = catalog.adapters[bundle], !app.isTerminated {
                targets.append(.init(registration: adapter, application: app))
            }
            guard let rules = catalog.regions[bundle], !app.isTerminated else { continue }
            let pid = app.processIdentifier
            live.insert(pid)
            if let old = sessions[pid] {
                if old.application.isEqual(app), !old.application.isTerminated,
                   old.rules.elementsEqual(rules, by: { $0.id == $1.id }) { continue }
                detach(old)
            }
            let session = Session(app, rules)
            sessions[pid] = session
            schedule(session)
        }
        for (pid, session) in sessions where !live.contains(pid) {
            detach(session)
            sessions.removeValue(forKey: pid)
        }
        for session in sessions.values {
            if let target = session.state.region?.targetPID, target != session.pid,
               !applications.contains(where: { $0.processIdentifier == target && !$0.isTerminated }) {
                session.state.region?.targetPID = nil
            }
        }
        resolve()
        ScrollAdapterCenter.shared.synchronize(targets)
    }

    private func detach(_ session: Session) {
        session.pending?.cancel()
        if let observer = session.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            session.observer = nil
        }
    }

    private static let callback: AXObserverCallback = { observer, _, notification, context in
        let center = ScrollSceneCoordinator.shared
        guard let context, let session = center.sessions[pid_t(Int(bitPattern: context))],
              session.observer === observer else { return }
        // The progress indicator changes with every captured frame. While active,
        // the watchdog and window notifications own renewal and teardown.
        if session.state.region != nil && notification as String == kAXValueChangedNotification { return }
        // A Dock overlay can be created before focus changes. Retire the
        // previous grid synchronously, including its interpolation tail.
        if session.state.invalidateDockGrid() {
            center.resolve()
        } else if notification as String != kAXFocusedUIElementChangedNotification,
                  !session.running, session.rules.allSatisfy({ $0.id == .dockGrid }) {
            return
        }
        center.schedule(session)
    }

    private static func subscribe(_ pid: pid_t, rules: [ScrollSceneRegistration]) -> AXObserver? {
        var ref: AXObserver?
        guard AXObserverCreate(pid, callback, &ref) == .success, let observer = ref else { return nil }
        let root = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(root, 0.1) == .success else { return nil }
        let context = UnsafeMutableRawPointer(bitPattern: Int(pid))
        for notification in Set(rules.flatMap(\.notifications)) {
            let result = AXObserverAddNotification(observer, root, notification as CFString, context)
            guard rules.allSatisfy({ $0.acceptsSubscription(result, for: notification) }) else { return nil }
        }
        return observer
    }

    private func schedule(_ session: Session, after delay: TimeInterval = 0) {
        if session.running {
            session.dirty = true
            return
        }
        if session.pending != nil { return }
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.sessions[session.pid] === session else { return }
            session.pending = nil
            self.query(session)
        }
        session.pending = work
        let wait = max(delay, session.lastQuery + 0.05 - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait), execute: work)
    }

    private func query(_ session: Session) {
        guard workers.operationCount < workers.maxConcurrentOperationCount + 32 else {
            schedule(session, after: 0.15)
            return
        }
        session.running = true
        session.lastQuery = CACurrentMediaTime()
        let pid = session.pid
        let rules = session.rules
        let needsObserver = session.observer == nil
        let previous = session.state.region
        workers.addOperation { [weak self, weak session] in
            guard session != nil else { return }
            let observer = needsObserver ? Self.subscribe(pid, rules: rules) : nil
            let probe = ScrollSceneProbe(pid: pid)
            let now = CACurrentMediaTime()
            let matches = rules.compactMap { rule -> ScrollSceneRegion? in
                let old = previous.flatMap { $0.id == rule.id && $0.expires > now ? $0.bounds : nil }
                guard let bounds = rule.detect(probe, old) else { return nil }
                var region = ScrollSceneRegion(id: rule.id, action: rule.action, bounds: bounds, owner: pid,
                                               priority: rule.priority, expires: now + ScrollSceneRegion.lifetime)
                if rule.action == .underlyingNative {
                    region.targetPID = old == bounds ? previous?.targetPID : probe.underlyingPID(in: bounds, excluding: pid)
                } else {
                    region.targetPID = pid
                }
                return region
            }
            let result = ScrollSceneRegion.resolve(matches, at: now)
            let failed = probe.failed || (needsObserver && observer == nil)
            DispatchQueue.main.async {
                guard let self, let session, self.sessions[pid] === session else { return }
                session.running = false
                if let observer {
                    session.observer = observer
                    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                }
                if session.dirty {
                    session.dirty = false
                    self.schedule(session)
                    return
                }
                if let retry = session.state.apply(result, failed: failed) {
                    self.schedule(session, after: retry)
                }
                self.resolve()
            }
        }
    }

    private func resolve() {
        let now = CACurrentMediaTime()
        let active = sessions.values.compactMap { session -> ScrollSceneRegion? in
            guard let region = session.state.region else { return nil }
            if region.expires <= now {
                session.state.region = nil
                return nil
            }
            return region
        }
        if active.isEmpty {
            watchdog?.invalidate()
            watchdog = nil
        } else if watchdog == nil {
            let timer = Timer(fire: Date(timeIntervalSinceNow: 1), interval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.resolve()
                for session in self.sessions.values where session.state.region != nil { self.schedule(session) }
            }
            watchdog = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        let next = ScrollSceneRegion.resolve(active, at: now)
        guard next != current else { return }
        let changed = next?.coversSameTarget(as: current) != true
        current = next
        ScrollSceneRouter.publish(next)
        guard changed else { return }
        ScrollAdapterCenter.shared.setSessionRoute(next.flatMap { catalog?.route(for: $0) })
        // Resolve and stop synchronously on the tap owner. No delayed stop can
        // outlive the input template that supplied this position.
        if let next, let context = ScrollDispatchContext.shared.currentContext(),
           next.bounds.contains(context.template.location) {
            ScrollPoster.shared.stop(.TrackingEnd)
        }
    }
}
