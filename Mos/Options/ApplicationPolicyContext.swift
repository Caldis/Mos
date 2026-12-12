//
//  ApplicationPolicyContext.swift
//  Mos
//  共享应用身份匹配、前台应用上下文追踪与面向未来多设备的 PolicyContext 抽象
//

import Cocoa

/// Stable hardware-profile key used to scope future per-device policies and hardware projections.
struct DeviceProfileKey: Hashable, Codable {
    let vendorId: UInt16
    let productId: UInt16
    let transport: String?
    let serialOrWirelessId: String?

    init(
        vendorId: UInt16,
        productId: UInt16,
        transport: String? = nil,
        serialOrWirelessId: String? = nil
    ) {
        self.vendorId = vendorId
        self.productId = productId
        self.transport = transport
        self.serialOrWirelessId = serialOrWirelessId
    }

    init(device: InputDevice, transport: String? = nil, serialOrWirelessId: String? = nil) {
        self.vendorId = device.vendorId
        self.productId = device.productId
        self.transport = transport
        self.serialOrWirelessId = serialOrWirelessId
    }
}

/// Immutable policy-resolution context shared across ButtonCore, ScrollCore, and LogiIntegrationBridge.
/// Carries both target application identity and optional hardware device identity for future 2D (App x Device) rules.
struct PolicyContext: Equatable {
    let targetBundlePath: String?
    let targetExecutablePath: String?
    let targetBundleIdentifier: String?
    let device: DeviceProfileKey?
    let sourceAppPath: String?

    static let global = PolicyContext(
        targetBundlePath: nil,
        targetExecutablePath: nil,
        targetBundleIdentifier: nil,
        device: nil,
        sourceAppPath: nil
    )

    init(
        targetBundlePath: String? = nil,
        targetExecutablePath: String? = nil,
        targetBundleIdentifier: String? = nil,
        device: DeviceProfileKey? = nil,
        sourceAppPath: String? = nil
    ) {
        self.targetBundlePath = targetBundlePath
        self.targetExecutablePath = targetExecutablePath
        self.targetBundleIdentifier = targetBundleIdentifier
        self.device = device
        self.sourceAppPath = sourceAppPath
    }

    init(
        runningApplication: NSRunningApplication?,
        device: DeviceProfileKey? = nil,
        sourceAppPath: String? = nil
    ) {
        self.targetBundlePath = runningApplication?.bundleURL?.path
        self.targetExecutablePath = runningApplication?.executableURL?.path
        self.targetBundleIdentifier = runningApplication?.bundleIdentifier
        self.device = device
        self.sourceAppPath = sourceAppPath
    }

    func withDevice(_ device: DeviceProfileKey?) -> PolicyContext {
        return PolicyContext(
            targetBundlePath: targetBundlePath,
            targetExecutablePath: targetExecutablePath,
            targetBundleIdentifier: targetBundleIdentifier,
            device: device,
            sourceAppPath: sourceAppPath
        )
    }
}

/// Shared O(1) application identity index backed by `Options.shared.application.applications`.
/// Rebuilt lazily whenever `.application` changes, eliminating linear scans on scroll/input hot paths.
final class ApplicationIndex {
    static let shared = ApplicationIndex()

    private var byPath: [String: Application] = [:]
    private var byUniqueBundleIdentifier: [String: Application] = [:]
    private var isDirty = true

    init() {
        Options.shared.observe([.application]) { [weak self] _ in
            self?.invalidate()
        }
    }

    func invalidate() {
        isDirty = true
    }

    func match(
        bundlePath: String?,
        executablePath: String?,
        bundleIdentifier: String?
    ) -> Application? {
        rebuildIfNeeded()
        if let bundlePath, let app = byPath[bundlePath] {
            return app
        }
        if let executablePath, let app = byPath[executablePath] {
            return app
        }
        if let bundleIdentifier, !bundleIdentifier.isEmpty, let app = byUniqueBundleIdentifier[bundleIdentifier] {
            return app
        }
        return nil
    }

    private func rebuildIfNeeded() {
        guard isDirty else { return }
        let apps = Options.shared.application.applications.allElements
        var pathMap: [String: Application] = [:]
        pathMap.reserveCapacity(apps.count)
        var bundleCounts: [String: Int] = [:]
        for app in apps {
            pathMap[app.path] = app
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                bundleCounts[bid, default: 0] += 1
            }
        }
        var uniqueBundleMap: [String: Application] = [:]
        for app in apps {
            if let bid = app.bundleIdentifier, !bid.isEmpty, bundleCounts[bid] == 1 {
                uniqueBundleMap[bid] = app
            }
        }
        byPath = pathMap
        byUniqueBundleIdentifier = uniqueBundleMap
        isDirty = false
    }
}

/// Shared application-matching utility decoupled from ScrollCore.
/// Precedence: exact bundlePath -> exact executablePath -> unique unambiguous bundleIdentifier.
enum ApplicationMatcher {

    static func match(
        runningApplication: NSRunningApplication?,
        in applications: EnhanceArray<Application>
    ) -> Application? {
        guard let runningApplication else { return nil }
        return match(
            bundlePath: runningApplication.bundleURL?.path,
            executablePath: runningApplication.executableURL?.path,
            bundleIdentifier: runningApplication.bundleIdentifier,
            in: applications
        )
    }

    static func match(
        context: PolicyContext,
        in applications: EnhanceArray<Application>
    ) -> Application? {
        return match(
            bundlePath: context.targetBundlePath,
            executablePath: context.targetExecutablePath,
            bundleIdentifier: context.targetBundleIdentifier,
            in: applications
        )
    }

    static func match(
        bundlePath: String?,
        executablePath: String?,
        bundleIdentifier: String?,
        in applications: EnhanceArray<Application>
    ) -> Application? {
        if applications === Options.shared.application.applications {
            return ApplicationIndex.shared.match(
                bundlePath: bundlePath,
                executablePath: executablePath,
                bundleIdentifier: bundleIdentifier
            )
        }
        if let bundlePath, let app = applications.get(by: bundlePath) {
            return app
        }
        if let executablePath, let app = applications.get(by: executablePath) {
            return app
        }
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return nil
        }
        // Only fall back to bundleIdentifier when exactly one configured entry owns it,
        // preventing ambiguous matches when multiple copies or dev builds share a bundle ID.
        var matched: Application?
        for app in applications.allElements {
            guard app.bundleIdentifier == bundleIdentifier else { continue }
            if matched != nil {
                return nil
            }
            matched = app
        }
        return matched
    }
}

/// Monotonically versioned snapshot of the active frontmost application.
struct FrontmostApplicationSnapshot: Equatable {
    let processIdentifier: pid_t?
    let bundlePath: String?
    let executablePath: String?
    let bundleIdentifier: String?
    let generation: UInt64

    static let empty = FrontmostApplicationSnapshot(
        processIdentifier: nil,
        bundlePath: nil,
        executablePath: nil,
        bundleIdentifier: nil,
        generation: 0
    )

    init(
        processIdentifier: pid_t? = nil,
        bundlePath: String? = nil,
        executablePath: String? = nil,
        bundleIdentifier: String? = nil,
        generation: UInt64 = 0
    ) {
        self.processIdentifier = processIdentifier
        self.bundlePath = bundlePath
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
        self.generation = generation
    }

    init(runningApplication: NSRunningApplication?, generation: UInt64) {
        self.processIdentifier = runningApplication?.processIdentifier
        self.bundlePath = runningApplication?.bundleURL?.path
        self.executablePath = runningApplication?.executableURL?.path
        self.bundleIdentifier = runningApplication?.bundleIdentifier
        self.generation = generation
    }

    var isEmpty: Bool {
        return bundlePath == nil && executablePath == nil && bundleIdentifier == nil
    }

    var policyContext: PolicyContext {
        return PolicyContext(
            targetBundlePath: bundlePath,
            targetExecutablePath: executablePath,
            targetBundleIdentifier: bundleIdentifier,
            device: nil,
            sourceAppPath: nil
        )
    }

    func sameApplicationIdentity(as other: FrontmostApplicationSnapshot) -> Bool {
        return processIdentifier == other.processIdentifier &&
               bundlePath == other.bundlePath &&
               executablePath == other.executablePath &&
               bundleIdentifier == other.bundleIdentifier
    }
}

/// Event-driven main-thread tracker for the frontmost application.
/// Updates O(1) snapshot off the input hot path via NSWorkspace notifications.
final class FrontmostApplicationTracker {
    static let shared = FrontmostApplicationTracker()

    private(set) var currentSnapshot: FrontmostApplicationSnapshot = .empty
    private var generation: UInt64 = 0
    private var isStarted = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var observers: [(FrontmostApplicationSnapshot) -> Void] = []

    init() {}

    func observe(_ handler: @escaping (FrontmostApplicationSnapshot) -> Void) {
        assertMainThread()
        observers.append(handler)
    }

    func start() {
        assertMainThread()
        guard !isStarted else { return }
        isStarted = true

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.update(runningApplication: app ?? NSWorkspace.shared.frontmostApplication)
            },
            center.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self else { return }
                let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if terminated?.processIdentifier == self.currentSnapshot.processIdentifier {
                    self.refreshFromWorkspace()
                }
            },
            center.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshFromWorkspace()
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshFromWorkspace()
            },
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshFromWorkspace()
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.clearSnapshot()
            },
            center.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.clearSnapshot()
            },
        ]

        refreshFromWorkspace()
    }

    func stop() {
        assertMainThread()
        guard isStarted else { return }
        isStarted = false
        let center = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            center.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    func refreshFromWorkspace() {
        assertMainThread()
        update(runningApplication: NSWorkspace.shared.frontmostApplication)
    }

    func update(runningApplication: NSRunningApplication?) {
        assertMainThread()
        let next = FrontmostApplicationSnapshot(runningApplication: runningApplication, generation: generation + 1)
        applySnapshotIfChanged(next)
    }

    func clearSnapshot() {
        assertMainThread()
        let cleared = FrontmostApplicationSnapshot(generation: generation + 1)
        applySnapshotIfChanged(cleared)
    }

    private func applySnapshotIfChanged(_ candidate: FrontmostApplicationSnapshot) {
        guard !currentSnapshot.sameApplicationIdentity(as: candidate) else { return }
        generation = candidate.generation
        currentSnapshot = candidate
        for observer in observers {
            observer(candidate)
        }
    }

    #if DEBUG
    func setSnapshotForTests(
        processIdentifier: pid_t? = nil,
        bundlePath: String? = nil,
        executablePath: String? = nil,
        bundleIdentifier: String? = nil
    ) {
        assertMainThread()
        generation += 1
        currentSnapshot = FrontmostApplicationSnapshot(
            processIdentifier: processIdentifier,
            bundlePath: bundlePath,
            executablePath: executablePath,
            bundleIdentifier: bundleIdentifier,
            generation: generation
        )
        for observer in observers {
            observer(currentSnapshot)
        }
    }

    func resetForTests() {
        assertMainThread()
        generation += 1
        currentSnapshot = FrontmostApplicationSnapshot(generation: generation)
        for observer in observers {
            observer(currentSnapshot)
        }
    }
    #endif
}
