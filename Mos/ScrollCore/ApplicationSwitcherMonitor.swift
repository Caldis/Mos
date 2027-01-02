//
//  ApplicationSwitcherMonitor.swift
//  Mos
//
//  Tracks macOS Application Switcher (Cmd+Tab) visibility via a dedicated off-main
//  Dock AXObserver thread so ScrollCore reads an O(1) flag without blocking the
//  main-thread CGEventTap RunLoop.
//

import ApplicationServices
import Cocoa
import os

/// Classification of a subrole attribute read on a Dock accessibility element.
enum ApplicationSwitcherSubroleProbe: Equatable {
    case switcher
    case other
    case transientFailure
}

/// Classification of a live Dock children reconciliation probe.
enum ApplicationSwitcherReconcileProbe<Element: Hashable>: Equatable {
    case liveElements(Set<Element>)
    case empty
    case transientFailure
    case terminalFailure
}

/// Pure state tracker for active Application Switcher accessibility elements.
/// Supports multi-display switchers (`appswitcher-all-displays`), duplicate notifications,
/// transient AX timeouts without dropping a live session, and fail-safe clearing after
/// consecutive failures so the monitor can never latch active permanently.
struct ApplicationSwitcherStateTracker<Element: Hashable> {
    enum DestroyResult: Equatable {
        case removed(becameInactive: Bool)
        case untrackedWhileActive
        case ignored
    }

    static var defaultMaxConsecutiveFailures: Int { 2 }

    private(set) var activeElements: Set<Element> = []
    private(set) var consecutiveTransientFailures: Int = 0

    var isActive: Bool { !activeElements.isEmpty }

    /// Records an `AXCreated` notification. Returns `true` if overall state moved from inactive to active.
    @discardableResult
    mutating func handleCreated(_ element: Element, isSwitcherElement: Bool) -> Bool {
        guard isSwitcherElement else { return false }
        consecutiveTransientFailures = 0
        let wasActive = isActive
        activeElements.insert(element)
        return !wasActive && isActive
    }

    /// Records an `AXUIElementDestroyed` notification.
    @discardableResult
    mutating func handleDestroyed(_ element: Element) -> DestroyResult {
        if activeElements.remove(element) != nil {
            if activeElements.isEmpty {
                consecutiveTransientFailures = 0
            }
            return .removed(becameInactive: activeElements.isEmpty)
        }
        return activeElements.isEmpty ? .ignored : .untrackedWhileActive
    }

    /// Applies the outcome of a Dock children reconciliation probe.
    /// Returns the new active state if it changed, or `nil` if unchanged.
    @discardableResult
    mutating func applyReconcile(
        _ probe: ApplicationSwitcherReconcileProbe<Element>,
        maxConsecutiveFailures: Int = defaultMaxConsecutiveFailures
    ) -> Bool? {
        let wasActive = isActive
        switch probe {
        case .liveElements(let elements):
            consecutiveTransientFailures = 0
            activeElements = elements
        case .empty, .terminalFailure:
            consecutiveTransientFailures = 0
            activeElements.removeAll()
        case .transientFailure:
            guard wasActive else {
                consecutiveTransientFailures = 0
                return nil
            }
            consecutiveTransientFailures += 1
            if consecutiveTransientFailures >= max(1, maxConsecutiveFailures) {
                consecutiveTransientFailures = 0
                activeElements.removeAll()
            }
        }
        let nowActive = isActive
        return wasActive == nowActive ? nil : nowActive
    }

    /// Clears all tracked elements. Returns `true` if state moved from active to inactive.
    @discardableResult
    mutating func reset() -> Bool {
        let wasActive = isActive
        consecutiveTransientFailures = 0
        activeElements.removeAll()
        return wasActive
    }

    static func classifySubroleProbe(status: AXError, subrole: String?) -> ApplicationSwitcherSubroleProbe {
        switch status {
        case .success:
            return subrole == ApplicationSwitcherMonitor.switcherSubrole ? .switcher : .other
        case .attributeUnsupported, .noValue:
            return .other
        default:
            return .transientFailure
        }
    }

    /// Reduces per-child subrole probes from a successful `kAXChildrenAttribute` read.
    /// When a multi-display switcher has one confirmed live element and another tracked
    /// element temporarily times out, the timed-out tracked element is preserved so destroying
    /// the confirmed element does not prematurely deactivate the switcher. If no element is
    /// freshly confirmed and any probe timed out, returns `.transientFailure` so consecutive
    /// timeouts still trip the fail-safe threshold.
    static func reduceChildProbes(
        _ probes: [(element: Element, probe: ApplicationSwitcherSubroleProbe)],
        trackedElements: Set<Element>
    ) -> ApplicationSwitcherReconcileProbe<Element> {
        var confirmedSwitchers: Set<Element> = []
        var preservedTrackedFailures: Set<Element> = []
        var sawAnyTransientFailure = false

        for (element, probe) in probes {
            switch probe {
            case .switcher:
                confirmedSwitchers.insert(element)
            case .other:
                break
            case .transientFailure:
                sawAnyTransientFailure = true
                if trackedElements.contains(element) {
                    preservedTrackedFailures.insert(element)
                }
            }
        }

        if !confirmedSwitchers.isEmpty {
            return .liveElements(confirmedSwitchers.union(preservedTrackedFailures))
        }
        if sawAnyTransientFailure {
            return .transientFailure
        }
        return .empty
    }
}

/// Value wrapper over `AXUIElement` using explicit `CFEqual` / `CFHash` identity.
struct AXElementKey: Hashable {
    let element: AXUIElement

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

/// Heap-allocated unfair-lock-backed active state + session generation + monotonic transition
/// sequence shared between the AX worker thread and the main-thread scroll event tap.
///
/// Guarantees:
/// - Stale workers from prior start/stop cycles cannot overwrite a newer session's active state.
/// - Stale main-queue `onActiveChanged(true)` callbacks queued before a quick deactivation
///   are dropped and cannot stop a freshly started smooth scroll.
final class ApplicationSwitcherSharedState {
    private let publish: ((Bool) -> Void)?
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock_s>
    private var active: Bool = false
    private var generation: UInt64 = 0
    private var transitionSequence: UInt64 = 0

    init(publish: ((Bool) -> Void)? = nil) {
        self.publish = publish
        lockPtr = .allocate(capacity: 1)
        lockPtr.initialize(to: os_unfair_lock_s())
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    @inline(__always)
    var isActive: Bool {
        os_unfair_lock_lock(lockPtr)
        let current = active
        os_unfair_lock_unlock(lockPtr)
        return current
    }

    func beginSession() -> UInt64 {
        os_unfair_lock_lock(lockPtr)
        generation &+= 1
        transitionSequence &+= 1
        active = false
        publish?(false)
        let current = generation
        os_unfair_lock_unlock(lockPtr)
        return current
    }

    /// Invalidates the current session and resets `isActive` to `false`.
    /// Returns `true` if `isActive` transitioned from `true` to `false`.
    func endSession() -> Bool {
        os_unfair_lock_lock(lockPtr)
        generation &+= 1
        transitionSequence &+= 1
        let wasActive = active
        active = false
        publish?(false)
        os_unfair_lock_unlock(lockPtr)
        return wasActive
    }

    /// Updates `isActive` only if `sessionGeneration` still matches the active session.
    /// Returns the new transition sequence if `isActive` changed, or `nil` otherwise.
    func update(_ newValue: Bool, forGeneration sessionGeneration: UInt64) -> UInt64? {
        os_unfair_lock_lock(lockPtr)
        guard generation == sessionGeneration, active != newValue else {
            os_unfair_lock_unlock(lockPtr)
            return nil
        }
        active = newValue
        // Publish while generation validation still excludes a concurrent stop.
        publish?(newValue)
        transitionSequence &+= 1
        let seq = transitionSequence
        os_unfair_lock_unlock(lockPtr)
        return seq
    }

    /// Verifies that a queued main-thread callback still corresponds to the latest transition.
    func isCurrentTransition(_ seq: UInt64, forGeneration sessionGeneration: UInt64, expectedActive: Bool) -> Bool {
        os_unfair_lock_lock(lockPtr)
        let matches = (generation == sessionGeneration)
            && (transitionSequence == seq)
            && (active == expectedActive)
        os_unfair_lock_unlock(lockPtr)
        return matches
    }
}

/// Event-driven monitor for the native macOS Application Switcher (`com.apple.dock`).
///
/// `Dock` is an `LSUIElement` process whose `ASAppSwitcher` creates a private CGS connection
/// (`BezelIconList`) with event capture and posts `AXCreated` / `AXUIElementDestroyed` for each
/// display's `AXProcessSwitcherList` element.
///
/// Architecture:
/// - Main thread tracks Dock PID lifecycle via `NSWorkspace.runningApplications` KVO (works for
///   `LSUIElement` processes where `didLaunch/didTerminate` notifications do not fire) plus a
///   kernel `EVFILT_PROC` exit source on the attached Dock PID.
/// - All `AXObserver` callbacks and `AXUIElementCopyAttributeValue` calls run on a dedicated
///   background `CFRunLoop` thread so Dock stalls can never delay or time out main-thread event taps.
/// - While inactive, the worker sleeps in `CFRunLoopRun()` with zero timers and zero wakeups.
///   While active, an active-only watchdog timer reconciles Dock children off the main thread so
///   dropped destroy notifications (e.g. Esc cancel or re-selecting the frontmost app) self-heal.
final class ApplicationSwitcherMonitor {
    static let shared = ApplicationSwitcherMonitor(publish: MosScrollSceneSetGlobal)

    static let dockBundleIdentifier = "com.apple.dock"
    static let switcherSubrole = "AXProcessSwitcherList"

    private static let axMessagingTimeout: Float = 0.15
    private static let attachRetryDelays: [TimeInterval] = [0.5, 1.5, 3.0]
    private static let dockRelaunchPollDelays: [TimeInterval] = [0.2, 0.6, 1.5, 3.0]
    private static let activeWatchdogInterval: CFTimeInterval = 0.75
    private static let createdRetryDelay: CFTimeInterval = 0.05

    private let sharedState: ApplicationSwitcherSharedState

    /// Used by lifecycle reconciliation outside the event taps.
    var isActive: Bool { sharedState.isActive }

    /// Called on the main thread whenever `isActive` changes.
    var onActiveChanged: ((Bool) -> Void)?

    // Main-thread lifecycle state.
    private var isStarted = false
    private var currentGeneration: UInt64 = 0
    private var observedDockPID: pid_t = 0
    private var dockExitSource: DispatchSourceProcess?
    private var runningAppsObservation: NSKeyValueObservation?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var dockPollWorkItem: DispatchWorkItem?
    private var worker: WorkerContext?

    init(publish: ((Bool) -> Void)? = nil) {
        sharedState = ApplicationSwitcherSharedState(publish: publish)
    }

    deinit {
        if isStarted {
            stop()
        }
    }

    func start() {
        assertMainThread()
        guard !isStarted else { return }
        isStarted = true
        let generation = sharedState.beginSession()
        currentGeneration = generation

        let newWorker = WorkerContext(
            sharedState: sharedState,
            generation: generation,
            onActiveChangedOnMain: { [weak self] active, seq in
                guard let self,
                      self.isStarted,
                      self.sharedState.isCurrentTransition(seq, forGeneration: generation, expectedActive: active) else {
                    return
                }
                self.onActiveChanged?(active)
            },
            onDockInvalidatedOnMain: { [weak self] stalePID in
                guard let self, self.isStarted, self.currentGeneration == generation else { return }
                let livePID = NSRunningApplication.runningApplications(
                    withBundleIdentifier: Self.dockBundleIdentifier
                ).first?.processIdentifier ?? 0
                // Only re-trigger immediate workspace attach if Dock actually changed PID;
                // same-PID invalidations use the worker's bounded backoff budget.
                if livePID != stalePID {
                    if self.observedDockPID == stalePID {
                        self.observedDockPID = 0
                        self.cancelDockExitSource()
                    }
                    self.syncDockProcessFromWorkspace(pollAttempt: 0)
                }
            }
        )
        worker = newWorker
        newWorker.startThread()

        // NSWorkspace.didLaunch/didTerminate do not fire for LSUIElement apps like Dock;
        // KVO on runningApplications observes Dock launches and restarts reliably.
        runningAppsObservation = NSWorkspace.shared.observe(
            \.runningApplications,
            options: [.new]
        ) { [weak self] _, _ in
            if Thread.isMainThread {
                self?.syncDockProcessFromWorkspace(pollAttempt: 0, ensureAttachedIfSamePID: true)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.syncDockProcessFromWorkspace(pollAttempt: 0, ensureAttachedIfSamePID: true)
                }
            }
        }

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // Reconcile off main thread only when active; normal app switches do zero AX IPC.
                guard let self, self.isStarted, self.isActive else { return }
                self.worker?.scheduleReconcile()
            },
            center.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.worker?.scheduleClearActiveState()
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.worker?.scheduleClearActiveState()
            },
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncDockProcessFromWorkspace(pollAttempt: 0, ensureAttachedIfSamePID: true, forceReconcileIfAttached: true)
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncDockProcessFromWorkspace(pollAttempt: 0, ensureAttachedIfSamePID: true, forceReconcileIfAttached: true)
            },
        ]

        syncDockProcessFromWorkspace(pollAttempt: 0)
    }

    func stop() {
        assertMainThread()
        guard isStarted else { return }
        isStarted = false

        cancelDockPoll()
        cancelDockExitSource()
        runningAppsObservation?.invalidate()
        runningAppsObservation = nil

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        observedDockPID = 0
        let stoppingWorker = worker
        worker = nil
        stoppingWorker?.shutdown()

        currentGeneration &+= 1
        if sharedState.endSession() {
            onActiveChanged?(false)
        }
    }

    // MARK: - Main-Thread Dock Process Tracking

    private func syncDockProcessFromWorkspace(
        pollAttempt: Int,
        ensureAttachedIfSamePID: Bool = false,
        forceReconcileIfAttached: Bool = false
    ) {
        assertMainThread()
        guard isStarted else { return }

        let currentPID = NSRunningApplication.runningApplications(
            withBundleIdentifier: Self.dockBundleIdentifier
        ).first?.processIdentifier ?? 0

        guard currentPID > 0 else {
            if observedDockPID != 0 {
                observedDockPID = 0
                cancelDockExitSource()
                worker?.scheduleAttach(pid: 0)
            }
            scheduleDockPollIfNeeded(attempt: pollAttempt)
            return
        }

        cancelDockPoll()

        if currentPID == observedDockPID {
            if ensureAttachedIfSamePID {
                worker?.scheduleEnsureAttached(pid: currentPID, forceReconcile: forceReconcileIfAttached)
            }
            return
        }

        observedDockPID = currentPID
        installDockExitSource(for: currentPID)
        worker?.scheduleAttach(pid: currentPID)
    }

    private func installDockExitSource(for pid: pid_t) {
        cancelDockExitSource()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.isStarted, self.observedDockPID == pid else { return }
            self.observedDockPID = 0
            self.cancelDockExitSource()
            self.worker?.scheduleAttach(pid: 0)
            self.scheduleDockPollIfNeeded(attempt: 0)
        }
        dockExitSource = source
        source.resume()
    }

    private func cancelDockExitSource() {
        dockExitSource?.cancel()
        dockExitSource = nil
    }

    private func scheduleDockPollIfNeeded(attempt: Int) {
        cancelDockPoll()
        guard isStarted, attempt < Self.dockRelaunchPollDelays.count else { return }
        let delay = Self.dockRelaunchPollDelays[attempt]
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted else { return }
            self.dockPollWorkItem = nil
            self.syncDockProcessFromWorkspace(pollAttempt: attempt + 1)
        }
        dockPollWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelDockPoll() {
        dockPollWorkItem?.cancel()
        dockPollWorkItem = nil
    }

    // MARK: - Dedicated Off-Main AX Worker

    private final class WorkerContext {
        private let stateLockPtr: UnsafeMutablePointer<os_unfair_lock_s>
        private var runLoop: CFRunLoop?
        private var pendingBlocks: [() -> Void] = []
        private var isStopped = false

        private let sharedState: ApplicationSwitcherSharedState
        private let generation: UInt64
        private let onActiveChangedOnMain: (Bool, UInt64) -> Void
        private let onDockInvalidatedOnMain: (pid_t) -> Void

        // All fields below are accessed exclusively on the worker thread's CFRunLoop.
        private var keepAliveSource: CFRunLoopSource?
        private var dockPID: pid_t = 0
        private var dockAppElement: AXUIElement?
        private var axObserver: AXObserver?
        private var observerRunLoopSource: CFRunLoopSource?
        private var attachRetryTimer: CFRunLoopTimer?
        private var createdRetryTimer: CFRunLoopTimer?
        private var activeWatchdogTimer: CFRunLoopTimer?
        private var consecutiveInvalidationPID: pid_t = 0
        private var consecutiveInvalidationCount: Int = 0
        private var tracker = ApplicationSwitcherStateTracker<AXElementKey>()

        init(
            sharedState: ApplicationSwitcherSharedState,
            generation: UInt64,
            onActiveChangedOnMain: @escaping (Bool, UInt64) -> Void,
            onDockInvalidatedOnMain: @escaping (pid_t) -> Void
        ) {
            self.stateLockPtr = .allocate(capacity: 1)
            self.stateLockPtr.initialize(to: os_unfair_lock_s())
            self.sharedState = sharedState
            self.generation = generation
            self.onActiveChangedOnMain = onActiveChangedOnMain
            self.onDockInvalidatedOnMain = onDockInvalidatedOnMain
        }

        deinit {
            stateLockPtr.deinitialize(count: 1)
            stateLockPtr.deallocate()
        }

        func startThread() {
            let thread = Thread { [self] in
                self.runWorkerLoop()
            }
            thread.name = "me.caldis.mos.app-switcher-ax"
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func scheduleAttach(pid: pid_t) {
            perform { [weak self] in
                self?.attachToDockOnWorker(pid: pid, retryIndex: 0)
            }
        }

        func scheduleEnsureAttached(pid: pid_t, forceReconcile: Bool) {
            perform { [weak self] in
                guard let self else { return }
                if pid == self.dockPID, self.axObserver != nil {
                    if forceReconcile {
                        self.reconcileWithDockChildrenOnWorker()
                    }
                    return
                }
                // Prior attach failed or permission just became available; start a fresh attach.
                self.consecutiveInvalidationPID = 0
                self.consecutiveInvalidationCount = 0
                self.attachToDockOnWorker(pid: pid, retryIndex: 0)
            }
        }

        func scheduleReconcile() {
            perform { [weak self] in
                self?.reconcileWithDockChildrenOnWorker()
            }
        }

        func scheduleClearActiveState() {
            perform { [weak self] in
                self?.clearActiveStateOnWorker()
            }
        }

        func shutdown() {
            os_unfair_lock_lock(stateLockPtr)
            isStopped = true
            pendingBlocks.removeAll()
            let rl = runLoop
            os_unfair_lock_unlock(stateLockPtr)

            guard let rl else { return }
            // Weakly capture self so an unexecuted block on a finishing RunLoop cannot retain WorkerContext.
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                self?.teardownOnWorker()
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(rl)
        }

        private func perform(_ block: @escaping () -> Void) {
            os_unfair_lock_lock(stateLockPtr)
            if isStopped {
                os_unfair_lock_unlock(stateLockPtr)
                return
            }
            if let rl = runLoop {
                os_unfair_lock_unlock(stateLockPtr)
                CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                    guard let self, !self.checkStopped() else { return }
                    block()
                }
                CFRunLoopWakeUp(rl)
            } else {
                pendingBlocks.append(block)
                os_unfair_lock_unlock(stateLockPtr)
            }
        }

        private func checkStopped() -> Bool {
            os_unfair_lock_lock(stateLockPtr)
            let stopped = isStopped
            os_unfair_lock_unlock(stateLockPtr)
            return stopped
        }

        private func runWorkerLoop() {
            let rl = CFRunLoopGetCurrent()!
            var sourceContext = CFRunLoopSourceContext()
            let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext)
            if let source {
                CFRunLoopAddSource(rl, source, .commonModes)
            }
            keepAliveSource = source

            // Unified exit path guarantees runLoop is cleared and AX/timer resources are torn down
            // regardless of when shutdown() races with startup.
            defer {
                os_unfair_lock_lock(stateLockPtr)
                runLoop = nil
                pendingBlocks.removeAll()
                os_unfair_lock_unlock(stateLockPtr)
                teardownOnWorker()
            }

            // Drain any blocks queued before runLoop is published, then publish runLoop only
            // right before entering CFRunLoopRun() so shutdown() cannot enqueue onto an unrun loop.
            while true {
                os_unfair_lock_lock(stateLockPtr)
                if isStopped {
                    os_unfair_lock_unlock(stateLockPtr)
                    return
                }
                if pendingBlocks.isEmpty {
                    runLoop = rl
                    os_unfair_lock_unlock(stateLockPtr)
                    break
                }
                let batch = pendingBlocks
                pendingBlocks.removeAll()
                os_unfair_lock_unlock(stateLockPtr)

                for block in batch {
                    if checkStopped() { return }
                    block()
                }
            }

            CFRunLoopRun()
        }

        // MARK: - Worker RunLoop Methods

        private func teardownOnWorker() {
            detachFromDockOnWorker(resetState: true)
            cancelCreatedRetryTimerOnWorker()
            stopActiveWatchdogTimerOnWorker()
            if let source = keepAliveSource {
                if let rl = CFRunLoopGetCurrent() {
                    CFRunLoopRemoveSource(rl, source, .commonModes)
                }
                CFRunLoopSourceInvalidate(source)
                keepAliveSource = nil
            }
        }

        private func attachToDockOnWorker(pid: pid_t, retryIndex: Int) {
            cancelAttachRetryTimerOnWorker()
            guard pid > 0 else {
                consecutiveInvalidationPID = 0
                consecutiveInvalidationCount = 0
                detachFromDockOnWorker(resetState: true)
                return
            }
            if pid == dockPID, axObserver != nil {
                reconcileWithDockChildrenOnWorker()
                return
            }

            if pid != consecutiveInvalidationPID {
                consecutiveInvalidationPID = 0
                consecutiveInvalidationCount = 0
            }

            detachFromDockOnWorker(resetState: true)
            guard AXIsProcessTrusted() else { return }

            var createdObserver: AXObserver?
            let createStatus = AXObserverCreate(pid, Self.observerCallback, &createdObserver)
            guard createStatus == .success, let observer = createdObserver else {
                scheduleAttachRetryOnWorker(pid: pid, retryIndex: retryIndex)
                return
            }

            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, ApplicationSwitcherMonitor.axMessagingTimeout)
            let refcon = Unmanaged.passUnretained(self).toOpaque()

            // Require both creation and destruction notifications so the active flag
            // can never latch on without its matching teardown signal.
            let createdStatus = AXObserverAddNotification(
                observer, appElement, kAXCreatedNotification as CFString, refcon
            )
            let destroyedStatus = AXObserverAddNotification(
                observer, appElement, kAXUIElementDestroyedNotification as CFString, refcon
            )
            guard Self.isNotificationRegistrationOK(createdStatus),
                  Self.isNotificationRegistrationOK(destroyedStatus) else {
                AXObserverRemoveNotification(observer, appElement, kAXCreatedNotification as CFString)
                AXObserverRemoveNotification(observer, appElement, kAXUIElementDestroyedNotification as CFString)
                scheduleAttachRetryOnWorker(pid: pid, retryIndex: retryIndex)
                return
            }

            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)

            dockPID = pid
            dockAppElement = appElement
            axObserver = observer
            observerRunLoopSource = source

            reconcileWithDockChildrenOnWorker()
        }

        private func detachFromDockOnWorker(resetState: Bool) {
            cancelAttachRetryTimerOnWorker()
            cancelCreatedRetryTimerOnWorker()
            if let observer = axObserver {
                if let appElement = dockAppElement {
                    AXObserverRemoveNotification(observer, appElement, kAXCreatedNotification as CFString)
                    AXObserverRemoveNotification(observer, appElement, kAXUIElementDestroyedNotification as CFString)
                }
                if let source = observerRunLoopSource, let rl = CFRunLoopGetCurrent() {
                    CFRunLoopRemoveSource(rl, source, .commonModes)
                }
            }
            observerRunLoopSource = nil
            axObserver = nil
            dockAppElement = nil
            dockPID = 0
            if resetState {
                clearActiveStateOnWorker()
            }
        }

        private func scheduleAttachRetryOnWorker(pid: pid_t, retryIndex: Int) {
            cancelAttachRetryTimerOnWorker()
            guard !checkStopped(),
                  AXIsProcessTrusted(),
                  retryIndex < ApplicationSwitcherMonitor.attachRetryDelays.count,
                  let rl = CFRunLoopGetCurrent() else { return }

            let fireDate = CFAbsoluteTimeGetCurrent() + ApplicationSwitcherMonitor.attachRetryDelays[retryIndex]
            let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireDate, 0, 0, 0) { [weak self] _ in
                guard let self, !self.checkStopped() else { return }
                self.attachRetryTimer = nil
                self.attachToDockOnWorker(pid: pid, retryIndex: retryIndex + 1)
            }
            attachRetryTimer = timer
            CFRunLoopAddTimer(rl, timer, .commonModes)
        }

        private func cancelAttachRetryTimerOnWorker() {
            if let timer = attachRetryTimer {
                CFRunLoopTimerInvalidate(timer)
                attachRetryTimer = nil
            }
        }

        private func scheduleCreatedRetryReconcileOnWorker() {
            guard createdRetryTimer == nil,
                  !checkStopped(),
                  let rl = CFRunLoopGetCurrent() else { return }
            let fireDate = CFAbsoluteTimeGetCurrent() + ApplicationSwitcherMonitor.createdRetryDelay
            let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireDate, 0, 0, 0) { [weak self] _ in
                guard let self, !self.checkStopped() else { return }
                self.createdRetryTimer = nil
                self.reconcileWithDockChildrenOnWorker()
            }
            createdRetryTimer = timer
            CFRunLoopAddTimer(rl, timer, .commonModes)
        }

        private func cancelCreatedRetryTimerOnWorker() {
            if let timer = createdRetryTimer {
                CFRunLoopTimerInvalidate(timer)
                createdRetryTimer = nil
            }
        }

        private func startActiveWatchdogTimerOnWorker() {
            guard activeWatchdogTimer == nil,
                  !checkStopped(),
                  let rl = CFRunLoopGetCurrent() else { return }
            let interval = ApplicationSwitcherMonitor.activeWatchdogInterval
            let fireDate = CFAbsoluteTimeGetCurrent() + interval
            let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireDate, interval, 0, 0) { [weak self] _ in
                guard let self, !self.checkStopped() else { return }
                guard self.tracker.isActive else {
                    self.stopActiveWatchdogTimerOnWorker()
                    return
                }
                self.reconcileWithDockChildrenOnWorker()
            }
            activeWatchdogTimer = timer
            CFRunLoopAddTimer(rl, timer, .commonModes)
        }

        private func stopActiveWatchdogTimerOnWorker() {
            if let timer = activeWatchdogTimer {
                CFRunLoopTimerInvalidate(timer)
                activeWatchdogTimer = nil
            }
        }

        // MARK: - AX Notification Handling

        private static let observerCallback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let worker = Unmanaged<WorkerContext>.fromOpaque(refcon).takeUnretainedValue()
            worker.handleNotificationOnWorker(element: element, notification: notification)
        }

        private func handleNotificationOnWorker(element: AXUIElement, notification: CFString) {
            guard !checkStopped() else { return }
            let name = notification as String
            if name == kAXCreatedNotification {
                switch Self.probeSubrole(of: element) {
                case .switcher:
                    cancelCreatedRetryTimerOnWorker()
                    if tracker.handleCreated(AXElementKey(element: element), isSwitcherElement: true) {
                        publishActiveStateOnWorker(true)
                    }
                case .other:
                    break
                case .transientFailure:
                    scheduleCreatedRetryReconcileOnWorker()
                }
            } else if name == kAXUIElementDestroyedNotification {
                switch tracker.handleDestroyed(AXElementKey(element: element)) {
                case .removed(let becameInactive):
                    if becameInactive {
                        publishActiveStateOnWorker(false)
                    }
                case .untrackedWhileActive:
                    reconcileWithDockChildrenOnWorker()
                case .ignored:
                    break
                }
            }
        }

        private func reconcileWithDockChildrenOnWorker() {
            guard let appElement = dockAppElement else {
                clearActiveStateOnWorker()
                return
            }

            var childrenRef: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(appElement, kAXChildrenAttribute as CFString, &childrenRef)
            let probe: ApplicationSwitcherReconcileProbe<AXElementKey>
            var invalidatedPID: pid_t?

            switch status {
            case .success:
                consecutiveInvalidationPID = 0
                consecutiveInvalidationCount = 0
                let children = (childrenRef as? [AXUIElement]) ?? []
                let childProbes = children.map { child in
                    (element: AXElementKey(element: child), probe: Self.probeSubrole(of: child))
                }
                probe = ApplicationSwitcherStateTracker<AXElementKey>.reduceChildProbes(
                    childProbes,
                    trackedElements: tracker.activeElements
                )
            case .noValue, .attributeUnsupported:
                consecutiveInvalidationPID = 0
                consecutiveInvalidationCount = 0
                probe = .empty
            case .invalidUIElement:
                probe = .terminalFailure
                invalidatedPID = dockPID
            case .apiDisabled:
                probe = .terminalFailure
            default:
                probe = .transientFailure
            }

            if let newActive = tracker.applyReconcile(probe) {
                publishActiveStateOnWorker(newActive)
            }
            if let stalePID = invalidatedPID, stalePID > 0 {
                if consecutiveInvalidationPID == stalePID {
                    consecutiveInvalidationCount += 1
                } else {
                    consecutiveInvalidationPID = stalePID
                    consecutiveInvalidationCount = 1
                }
                let retryIndex = consecutiveInvalidationCount - 1
                detachFromDockOnWorker(resetState: true)
                scheduleAttachRetryOnWorker(pid: stalePID, retryIndex: retryIndex)
                DispatchQueue.main.async { [onDockInvalidatedOnMain] in
                    onDockInvalidatedOnMain(stalePID)
                }
            }
        }

        private func clearActiveStateOnWorker() {
            if tracker.reset() {
                publishActiveStateOnWorker(false)
            } else {
                stopActiveWatchdogTimerOnWorker()
            }
        }

        private func publishActiveStateOnWorker(_ newValue: Bool) {
            if newValue {
                startActiveWatchdogTimerOnWorker()
            } else {
                stopActiveWatchdogTimerOnWorker()
            }
            guard let seq = sharedState.update(newValue, forGeneration: generation) else { return }
            DispatchQueue.main.async { [onActiveChangedOnMain] in
                onActiveChangedOnMain(newValue, seq)
            }
        }

        private static func isNotificationRegistrationOK(_ status: AXError) -> Bool {
            status == .success || status == .notificationAlreadyRegistered
        }

        private static func probeSubrole(of element: AXUIElement) -> ApplicationSwitcherSubroleProbe {
            AXUIElementSetMessagingTimeout(element, ApplicationSwitcherMonitor.axMessagingTimeout)
            var subroleRef: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
            return ApplicationSwitcherStateTracker<AXElementKey>.classifySubroleProbe(
                status: status,
                subrole: subroleRef as? String
            )
        }
    }
}
