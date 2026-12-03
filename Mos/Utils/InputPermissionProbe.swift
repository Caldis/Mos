import ApplicationServices
import Darwin
import Foundation
import IOKit.hidsystem

enum InputPermissionProbe {
    static let argument = "--mos-check-input-permission"

    // The helper uses EX_NOPERM for an explicit denial. A generic process failure
    // (including EXIT_FAILURE) does not carry a TCC decision.
    enum Access: Int32 {
        case granted = 0
        case denied = 77
        case notDetermined = 2
    }

    enum Result: Equatable, CustomStringConvertible {
        case access(Access)
        case unavailable(String)

        var description: String {
            switch self {
            case .access(let access): return String(describing: access)
            case .unavailable(let reason): return "unavailable (\(reason))"
            }
        }
    }

    static func checkCurrentProcess() -> Access {
        if #available(macOS 10.15, *) {
            switch IOHIDCheckAccess(kIOHIDRequestTypePostEvent) {
            case kIOHIDAccessTypeGranted: return .granted
            case kIOHIDAccessTypeDenied: return .denied
            default: return .notDetermined
            }
        }
        return AXIsProcessTrusted() ? .granted : .denied
    }

    static func sample(timeout: TimeInterval) -> Result {
        guard let executable = Bundle.main.executableURL else { return .unavailable("missing executable") }
        // A running process can retain an old TCC decision after both revoke and grant.
        return run(executable: executable, arguments: [argument], timeout: .milliseconds(Int(timeout * 1000)))
    }

    static func run(executable: URL, arguments: [String], timeout: DispatchTimeInterval,
                    exitNotificationQueue: DispatchQueue = .global(qos: .utility)) -> Result {
        let deadline = DispatchTime.now() + timeout
        let path = executable.path
        var argv = ([path] + arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { return .unavailable("could not allocate arguments") }
        argv.append(nil)

        var pid: pid_t = 0
        let spawnError = posix_spawn(&pid, path, nil, nil, &argv, environ)
        guard spawnError == 0 else { return .unavailable("posix_spawn errno \(spawnError)") }

        let exited = DispatchSemaphore(value: 0)
        let observer = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: exitNotificationQueue)
        observer.setEventHandler { exited.signal() }
        observer.resume()
        defer { observer.cancel() }

        var status: CInt = 0
        func waitForChild(_ options: CInt) -> pid_t {
            var result: pid_t
            repeat { result = waitpid(pid, &status, options) } while result == -1 && errno == EINTR
            return result
        }
        var waited = waitForChild(WNOHANG)
        var killedAtDeadline = false
        if waited == 0 {
            if exited.wait(timeout: deadline) == .timedOut {
                // The exit notification can arrive late even when the child has already exited.
                waited = waitForChild(WNOHANG)
                if waited == 0 {
                    killedAtDeadline = true
                    kill(pid, SIGKILL)
                }
            }
            if waited == 0 { waited = waitForChild(0) }
        }
        guard waited == pid else { return .unavailable("waitpid errno \(errno)") }
        if killedAtDeadline && status == SIGKILL { return .unavailable("helper timed out") }
        let signal = status & 0x7f
        guard signal == 0 else { return .unavailable("helper terminated by signal \(signal)") }
        let exitCode = (status >> 8) & 0xff
        guard let access = Access(rawValue: exitCode) else {
            return .unavailable("unexpected helper exit code \(exitCode)")
        }
        return .access(access)
    }
}
