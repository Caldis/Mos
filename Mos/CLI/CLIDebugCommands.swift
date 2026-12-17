//
//  CLIDebugCommands.swift
//  Mos
//  Sanitized diagnostic CLI subcommands (`mos debug status|doctor|capture|off`).
//  English-only agent/CLI surface. Diagnostic capture can only be enabled from the GUI;
//  the CLI can inspect status, run doctor/capture when enabled, and turn capture off.
//

import Foundation
import QuartzCore

enum CLIDebugCommands {

    private static let subcommands = ["status", "doctor", "capture", "off"]

    static func run(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard let subcommand = arguments.first else {
            return env.output.fail(
                .argumentError,
                error: "debug: expects a subcommand (status|doctor|capture|off); run 'mos help debug'"
            )
        }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "status": return status(arguments: rest, env: env)
        case "doctor": return doctor(arguments: rest, env: env)
        case "capture": return capture(arguments: rest, env: env)
        case "off": return disable(arguments: rest, env: env)
        default:
            let suggestion = CLIHelp.didYouMean(subcommand, in: subcommands)
            return env.output.fail(
                .argumentError,
                error: "debug: unknown subcommand '\(subcommand)'\(suggestion); run 'mos help debug'"
            )
        }
    }

    // MARK: - status

    private static func status(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard arguments.isEmpty else {
            return env.output.fail(.argumentError, error: "debug status: unexpected argument '\(arguments[0])'; run 'mos help debug'")
        }
        if let client = CLIRemoteClient.connect() {
            switch client.request(op: "debugStatus") {
            case let .success(data):
                var payload = data
                payload["appRunning"] = true
                let enabled = data["enabled"] as? Bool ?? false
                let capturing = data["capturing"] as? Bool ?? false
                let expires = data["expiresInSeconds"] ?? NSNull()
                let human = [
                    "appRunning:       true",
                    "enabled:          \(enabled)",
                    "capturing:        \(capturing)",
                    "expiresInSeconds: \(CLIHelp.renderValue(expires))",
                ].joined(separator: "\n")
                return env.output.succeed(data: payload, human: human)
            case let .failure(error):
                return CLICommands.fail(env: env, requestError: error)
            }
        }
        if CLICommands.isAppRunning() {
            return env.output.fail(
                .ipcFailed,
                error: "Mos is running but its CLI port is unreachable (older Mos version, or the app is busy). Update or restart Mos."
            )
        }
        let payload: [String: Any] = [
            "appRunning": false,
            "enabled": false,
            "capturing": false,
            "expiresInSeconds": NSNull(),
        ]
        let human = [
            "appRunning:       false",
            "enabled:          false",
            "capturing:        false",
            "expiresInSeconds: null",
        ].joined(separator: "\n")
        return env.output.succeed(data: payload, human: human)
    }

    // MARK: - doctor

    private static func doctor(arguments: [String], env: CLIEnvironment) -> Int32 {
        var filePath: String?
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--file":
                guard let path = iterator.next() else {
                    return env.output.fail(.argumentError, error: "debug doctor: --file expects a path; run 'mos help debug'")
                }
                filePath = path
            default:
                return env.output.fail(.argumentError, error: "debug doctor: unknown argument '\(argument)'; run 'mos help debug'")
            }
        }

        let client: CLIRemoteClient
        switch requireLiveClient() {
        case let .success(connected): client = connected
        case let .failure(failure): return env.output.fail(failure.code, error: failure.message)
        }

        switch client.request(op: "debugDoctor") {
        case let .success(data):
            guard let report = data["report"] as? [String: Any] else {
                return env.output.fail(.ipcFailed, error: "malformed debugDoctor reply")
            }
            return emitReport(report, filePath: filePath, env: env)
        case let .failure(error):
            return CLICommands.fail(env: env, requestError: error)
        }
    }

    // MARK: - capture

    struct CaptureOptions: Equatable {
        let seconds: Int
        let scope: DiagnosticCaptureScope
        let filePath: String?
    }

    static func parseCaptureOptions(_ arguments: [String]) -> Result<CaptureOptions, CLIError> {
        var seconds = DiagnosticCaptureController.defaultCaptureSeconds
        var scope: DiagnosticCaptureScope = .scroll
        var filePath: String?

        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--seconds":
                guard let raw = iterator.next(), let parsed = Int(raw) else {
                    return .failure("debug capture: --seconds expects an integer (\(DiagnosticCaptureController.minCaptureSeconds)..\(DiagnosticCaptureController.maxCaptureSeconds)); run 'mos help debug'")
                }
                guard (DiagnosticCaptureController.minCaptureSeconds...DiagnosticCaptureController.maxCaptureSeconds).contains(parsed) else {
                    return .failure("debug capture: --seconds \(parsed) is out of range \(DiagnosticCaptureController.minCaptureSeconds)..\(DiagnosticCaptureController.maxCaptureSeconds)")
                }
                seconds = parsed
            case "--scope":
                guard let raw = iterator.next() else {
                    return .failure("debug capture: --scope expects scroll, button, or all; run 'mos help debug'")
                }
                guard let parsed = DiagnosticCaptureScope(rawValue: raw) else {
                    let suggestion = CLIHelp.didYouMean(raw, in: DiagnosticCaptureScope.allCases.map(\.rawValue))
                    return .failure("debug capture: unknown scope '\(raw)'\(suggestion) (expected: scroll, button, all)")
                }
                scope = parsed
            case "--file":
                guard let path = iterator.next() else {
                    return .failure("debug capture: --file expects a path; run 'mos help debug'")
                }
                filePath = path
            default:
                return .failure("debug capture: unknown argument '\(argument)'; run 'mos help debug'")
            }
        }
        return .success(CaptureOptions(seconds: seconds, scope: scope, filePath: filePath))
    }

    private static func capture(arguments: [String], env: CLIEnvironment) -> Int32 {
        let options: CaptureOptions
        switch parseCaptureOptions(arguments) {
        case let .success(parsed): options = parsed
        case let .failure(error): return env.output.fail(.argumentError, error: error.message)
        }

        let client: CLIRemoteClient
        switch requireLiveClient() {
        case let .success(connected): client = connected
        case let .failure(failure): return env.output.fail(failure.code, error: failure.message)
        }

        let sessionID: String
        switch client.request(
            op: "debugCaptureStart",
            payload: ["seconds": options.seconds, "scope": options.scope.rawValue]
        ) {
        case let .success(data):
            guard let id = data["sessionId"] as? String, !id.isEmpty else {
                return env.output.fail(.ipcFailed, error: "malformed debugCaptureStart reply")
            }
            if data["accessibilityTrusted"] as? Bool == false {
                env.output.note("warning: Accessibility permission is not granted; live input events may not be captured.")
            }
            sessionID = id
        case let .failure(error):
            return CLICommands.fail(env: env, requestError: error)
        }

        env.output.note("Capturing \(options.scope.rawValue) diagnostics for \(options.seconds)s — reproduce the issue now.")

        let interrupted = waitForCaptureWindow(seconds: options.seconds)
        if interrupted {
            _ = client.request(op: "debugCaptureCancel", payload: ["sessionId": sessionID])
            return env.output.fail(.operationFailed, error: "diagnostic capture cancelled")
        }

        switch client.request(op: "debugCaptureFinish", payload: ["sessionId": sessionID], timeout: 5.0) {
        case let .success(data):
            guard let report = data["report"] as? [String: Any] else {
                return env.output.fail(.ipcFailed, error: "malformed debugCaptureFinish reply")
            }
            return emitReport(report, filePath: options.filePath, env: env)
        case let .failure(error):
            return CLICommands.fail(env: env, requestError: error)
        }
    }

    // MARK: - off

    private static func disable(arguments: [String], env: CLIEnvironment) -> Int32 {
        guard arguments.isEmpty else {
            return env.output.fail(.argumentError, error: "debug off: unexpected argument '\(arguments[0])'; run 'mos help debug'")
        }
        if let client = CLIRemoteClient.connect() {
            switch client.request(op: "debugOff") {
            case let .success(data):
                return env.output.succeed(data: data, human: "diagnostic capture disabled")
            case let .failure(error):
                return CLICommands.fail(env: env, requestError: error)
            }
        }
        if CLICommands.isAppRunning() {
            return env.output.fail(
                .ipcFailed,
                error: "Mos is running but its CLI port is unreachable (older Mos version, or the app is busy). Update or restart Mos."
            )
        }
        return env.output.succeed(
            data: ["appRunning": false, "enabled": false, "capturing": false],
            human: "Mos is not running; diagnostic capture is already off"
        )
    }

    // MARK: - Shared Helpers

    private static func requireLiveClient() -> Result<CLIRemoteClient, CLIFailure> {
        if let client = CLIRemoteClient.connect() {
            return .success(client)
        }
        if CLICommands.isAppRunning() {
            return .failure(CLIFailure(
                code: .ipcFailed,
                message: "Mos is running but its CLI port is unreachable (older Mos version, or the app is busy). Update or restart Mos."
            ))
        }
        return .failure(CLIFailure(
            code: .notRunning,
            message: "Mos is not running (debug diagnostics require the running Mos app)"
        ))
    }

    private static func emitReport(_ report: [String: Any], filePath: String?, env: CLIEnvironment) -> Int32 {
        guard JSONSerialization.isValidJSONObject(report),
              let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else {
            return env.output.fail(.writeFailed, error: "failed to serialize diagnostic report")
        }
        if let filePath = filePath {
            let expandedPath = (filePath as NSString).expandingTildeInPath
            do {
                try data.write(to: URL(fileURLWithPath: expandedPath))
            } catch {
                return env.output.fail(.writeFailed, error: "cannot write \(expandedPath): \(error.localizedDescription)")
            }
            return env.output.succeed(data: ["file": expandedPath], human: "diagnostic report written to \(expandedPath)")
        }
        if env.json {
            return env.output.succeed(data: ["report": report])
        }
        print(String(data: data, encoding: .utf8) ?? "{}")
        return CLIExitCode.success.rawValue
    }

    /// Waits in the CLI process (never blocking Mos.app) while listening for SIGINT/SIGTERM.
    /// Returns true if interrupted by a termination signal.
    private static func waitForCaptureWindow(seconds: Int) -> Bool {
        var interrupted = false
        let signalQueue = DispatchQueue(label: "com.caldis.Mos.cli.capture-signal")
        let previousInt = signal(SIGINT, SIG_IGN)
        let previousTerm = signal(SIGTERM, SIG_IGN)
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        let lock = NSLock()
        let markInterrupted = {
            lock.lock()
            interrupted = true
            lock.unlock()
        }
        intSource.setEventHandler(handler: markInterrupted)
        termSource.setEventHandler(handler: markInterrupted)
        intSource.resume()
        termSource.resume()
        defer {
            intSource.cancel()
            termSource.cancel()
            signal(SIGINT, previousInt)
            signal(SIGTERM, previousTerm)
        }

        let deadline = CACurrentMediaTime() + TimeInterval(seconds)
        while CACurrentMediaTime() < deadline {
            lock.lock()
            let stopped = interrupted
            lock.unlock()
            if stopped { return true }
            let remaining = max(0, deadline - CACurrentMediaTime())
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: min(0.05, remaining)))
        }
        lock.lock()
        let stopped = interrupted
        lock.unlock()
        return stopped
    }
}
