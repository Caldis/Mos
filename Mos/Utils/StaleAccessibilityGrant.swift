import Cocoa
import CoreServices

/// macOS can keep an old TCC record for Mos whose code requirement pins the cdhash of an
/// earlier Mos build. Adding Mos again in System Settings keeps that record, so the grant
/// looks enabled but never matches the running binary, and the event tap stays denied
/// (seen on macOS 27.3+, issue #1107).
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
        bundleURL: URL? = Bundle.main.bundleURL,
        isTrusted: () -> Bool = { InputPermissionMonitor.shared.isAuthorized },
        registerBundle: (URL) -> Void = { registerWithLaunchServices($0) },
        run: ([String]) -> Bool = { runTCCUtil($0) }
    ) -> Bool {
        guard let identifier = bundleIdentifier, !identifier.isEmpty, !isTrusted() else { return false }
        if let bundleURL {
            registerBundle(bundleURL)
        }
        var anySucceeded = false
        for service in services {
            if run(["reset", service, identifier]) {
                anySucceeded = true
            }
        }
        return anySucceeded
    }

    static func resetIfUntrustedAsync(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        bundleURL: URL? = Bundle.main.bundleURL,
        isTrusted: @escaping () -> Bool = { InputPermissionMonitor.shared.isAuthorized },
        queue: DispatchQueue = workerQueue,
        completionQueue: DispatchQueue = .main,
        registerBundle: @escaping (URL) -> Void = { registerWithLaunchServices($0) },
        run: @escaping ([String]) -> Bool = { runTCCUtil($0) },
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
            if let bundleURL {
                registerBundle(bundleURL)
            }
            var anySucceeded = false
            for service in services {
                if run(["reset", service, identifier]) {
                    anySucceeded = true
                }
            }
            completionQueue.async { completion(anySucceeded) }
        }
    }

    private static func registerWithLaunchServices(_ bundleURL: URL) {
        // tccutil validates the target bundle via LaunchServices and exits 64 (-10814)
        // when the running bundle has not been indexed yet.
        guard !AppRuntime.isRunningXCTest else { return }
        _ = LSRegisterURL(bundleURL as CFURL, true)
    }

    private static func runTCCUtil(_ arguments: [String], timeout: TimeInterval = defaultCommandTimeout) -> Bool {
        // Never mutate host TCC records during XCTest runs.
        guard !AppRuntime.isRunningXCTest else { return false }
        guard FileManager.default.isExecutableFile(atPath: tccutilPath) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tccutilPath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        defer {
            stderrPipe.fileHandleForReading.closeFile()
        }

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            stderrPipe.fileHandleForWriting.closeFile()
            NSLog("Mos: tccutil launch failed for %@: %@", arguments.joined(separator: " "), error.localizedDescription)
            return false
        }
        stderrPipe.fileHandleForWriting.closeFile()

        if done.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning {
                process.terminate()
            }
            NSLog("Mos: tccutil timed out for %@", arguments.joined(separator: " "))
            return false
        }

        let succeeded = process.terminationReason == .exit && process.terminationStatus == 0
        if !succeeded {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let stderr = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            NSLog(
                "Mos: tccutil exited %d for %@%@",
                process.terminationStatus,
                arguments.joined(separator: " "),
                stderr.isEmpty ? "" : " (\(stderr))"
            )
        }
        return succeeded
    }
}
