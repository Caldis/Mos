import Cocoa

/// macOS can keep an old TCC record for Mos whose code requirement pins the cdhash of an
/// earlier Mos build. Adding Mos again in System Settings keeps that record, so the grant
/// looks enabled but never matches the running binary, and the event tap stays denied
/// (seen on macOS 27.3, issue #1107).
///
/// Mos resets only its own records, only when explicitly requested by the user while the
/// live input-permission probe reports untrusted, and always off the main thread.
enum StaleAccessibilityGrant {
    static let services = ["Accessibility", "PostEvent", "ListenEvent"]
    static let tccutilPath = "/usr/bin/tccutil"
    private static let workerQueue = DispatchQueue(label: "com.caldis.Mos.tcc-reset", qos: .userInitiated)
    private static let defaultCommandTimeout: TimeInterval = 4.0

    @discardableResult
    static func resetIfUntrusted(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        isTrusted: () -> Bool = { InputPermissionMonitor.shared.isAuthorized },
        run: ([String]) -> Void = { runTCCUtil($0) }
    ) -> Bool {
        guard let identifier = bundleIdentifier, !identifier.isEmpty, !isTrusted() else { return false }
        for service in services {
            run(["reset", service, identifier])
        }
        return true
    }

    static func resetIfUntrustedAsync(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        isTrusted: @escaping () -> Bool = { InputPermissionMonitor.shared.isAuthorized },
        queue: DispatchQueue = workerQueue,
        completionQueue: DispatchQueue = .main,
        run: @escaping ([String]) -> Void = { runTCCUtil($0) },
        completion: @escaping (Bool) -> Void
    ) {
        guard let identifier = bundleIdentifier, !identifier.isEmpty, !isTrusted() else {
            completionQueue.async { completion(false) }
            return
        }
        queue.async {
            guard !isTrusted() else {
                completionQueue.async { completion(false) }
                return
            }
            for service in services {
                run(["reset", service, identifier])
            }
            completionQueue.async { completion(true) }
        }
    }

    private static func runTCCUtil(_ arguments: [String], timeout: TimeInterval = defaultCommandTimeout) {
        // Never mutate host TCC records during XCTest runs.
        guard !AppRuntime.isRunningXCTest else { return }
        guard FileManager.default.isExecutableFile(atPath: tccutilPath) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tccutilPath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return
        }
        if done.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
            process.terminate()
        }
    }
}
