import Foundation

/// Owns the authorization lease and the resources that must end with it.
final class InputPermissionGate {
    enum State {
        case unchecked, available, unavailable
    }

    private let lock = NSLock()
    private var currentState: State = .unchecked
    private var checkedAt: TimeInterval = 0
    private var releases: [UUID: () -> Void] = [:]
    let leaseDuration: TimeInterval

    init(leaseDuration: TimeInterval) {
        self.leaseDuration = leaseDuration
    }

    var expiresAt: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return currentState == .available ? checkedAt + leaseDuration : nil
    }

    var state: State {
        lock.lock(); defer { lock.unlock() }
        return currentState
    }

    var isAuthorized: Bool { state == .available }

    @discardableResult
    func update(_ value: State, at time: TimeInterval) -> Bool {
        lock.lock()
        let changed = currentState != value
        currentState = value
        checkedAt = time
        let callbacks = value == .available ? [] : takeReleases()
        lock.unlock()
        // WindowServer teardown must not block event callbacks reading the revoked state.
        callbacks.forEach { $0() }
        return changed
    }

    func expire(at time: TimeInterval) -> Bool {
        lock.lock()
        guard currentState == .available, time >= checkedAt + leaseDuration else {
            lock.unlock()
            return false
        }
        currentState = .unavailable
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
        guard currentState == .available else {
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
