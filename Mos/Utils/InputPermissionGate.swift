import Foundation

/// Owns the authorization lease and the resources that must end with it.
final class InputPermissionGate {
    private let lock = NSLock()
    private var currentAccess: InputPermissionProbe.Access?
    private var checkedAt: TimeInterval = 0
    private var releases: [UUID: () -> Void] = [:]
    let leaseDuration: TimeInterval

    init(leaseDuration: TimeInterval) {
        self.leaseDuration = leaseDuration
    }

    var expiresAt: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return currentAccess == .granted ? checkedAt + leaseDuration : nil
    }

    var access: InputPermissionProbe.Access? {
        lock.lock(); defer { lock.unlock() }
        return currentAccess
    }

    var isAuthorized: Bool { access == .granted }

    @discardableResult
    func update(access value: InputPermissionProbe.Access?, at time: TimeInterval) -> Bool {
        lock.lock()
        let changed = currentAccess != value
        currentAccess = value
        checkedAt = time
        let callbacks = value == .granted ? [] : takeReleases()
        lock.unlock()
        // WindowServer teardown must not block event callbacks reading the revoked state.
        callbacks.forEach { $0() }
        return changed
    }

    func expire(at time: TimeInterval) -> Bool {
        lock.lock()
        guard currentAccess == .granted, time >= checkedAt + leaseDuration else {
            lock.unlock()
            return false
        }
        currentAccess = nil
        let callbacks = takeReleases()
        lock.unlock()
        callbacks.forEach { $0() }
        return true
    }

    private func takeReleases() -> [() -> Void] {
        let callbacks = Array(releases.values)
        releases.removeAll()
        return callbacks
    }

    func register(activate: () -> Void, release: @escaping () -> Void) -> UUID? {
        lock.lock()
        guard currentAccess == .granted else {
            lock.unlock()
            release()
            return nil
        }
        let id = UUID()
        releases[id] = release
        activate()
        lock.unlock()
        return id
    }

    func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        releases.removeValue(forKey: id)
    }
}
