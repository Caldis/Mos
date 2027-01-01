import Cocoa

/// macOS can keep an old TCC record for Mos whose code requirement pins the cdhash of an
/// earlier Mos build. Adding Mos again in System Settings keeps that record, so the grant
/// looks enabled but never matches the running binary, and the event tap stays denied
/// (seen on macOS 27.3, issue #1107).
///
/// Mos resets only its own records, and only when the user asks for access while macOS
/// does not trust this process. A grant that works is never touched.
enum StaleAccessibilityGrant {
    static let services = ["Accessibility", "PostEvent", "ListenEvent"]
    static let tccutilPath = "/usr/bin/tccutil"

    @discardableResult
    static func resetIfUntrusted(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        isTrusted: () -> Bool = { AXIsProcessTrusted() },
        run: ([String]) -> Void = runTCCUtil
    ) -> Bool {
        guard let identifier = bundleIdentifier, !identifier.isEmpty, !isTrusted() else { return false }
        for service in services {
            run(["reset", service, identifier])
        }
        return true
    }

    private static func runTCCUtil(_ arguments: [String]) {
        guard FileManager.default.isExecutableFile(atPath: tccutilPath) else { return }
        let process = Process()
        process.launchPath = tccutilPath
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.launch()
        process.waitUntilExit()
    }
}
