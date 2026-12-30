import Cocoa
import CoreGraphics
import Foundation

struct ScrollHotkey: Codable, Equatable {
    var code: UInt16 = 0
}

struct SPECIAL_EVENT_SOURCE_APPLICATION {
    static let logitechOptions = "com.logitech.manager.daemon"
}

struct REMOTE_CONTROL_APPLICATION {
    static let executableKeywords = [
        "screensharingd",
        "ScreensharingAgent",
        "ARDAgent",
    ]
    static let bundleIdentifiers = [
        "com.teamviewer.TeamViewer",
        "com.teamviewer.TeamViewerHost",
        "com.anydesk.anydesk",
        "com.parsec.www",
        "com.rustdesk.RustDesk",
        "com.microsoft.rdc.macos",
        "com.realvnc.vncviewer",
    ]
}

enum Utils {
    static func getRunningApplicationProcessIdentifier(withBundleIdentifier bundleIdentifier: String) -> NSRunningApplication? {
        nil
    }
}

final class OPTIONS_SCROLL_DEFAULT: Codable {
    var step: Double = __STEP__
    var speed: Double = __SPEED__
    var duration: Double = __DURATION__
    var deadZone: Double = __DEADZONE__
    var smoothSimTrackpad: Bool = false
    var dash: ScrollHotkey? = nil
    var toggle: ScrollHotkey? = nil
    var block: ScrollHotkey? = nil

    var durationTransition: Double {
        Self.generateDurationTransition(with: duration)
    }

    static func generateDurationTransition(with duration: Double) -> Double {
        let upperLimit = 5.0 + 0.2
        let val = 1.0 - (duration / upperLimit).squareRoot()
        return Double(round(1000.0 * val) / 1000.0)
    }
}

enum ScrollAppPolicyMode: String, Codable, CaseIterable, Equatable {
    case inherit
    case custom
    case disabled
}

final class Application: Codable {
    var path: String = ""
    var inherit: Bool = true
    var scrollMode: ScrollAppPolicyMode = .inherit
    var scroll = OPTIONS_SCROLL_DEFAULT()

    init(path: String = "", inherit: Bool = true) {
        self.path = path
        self.inherit = inherit
        self.scrollMode = inherit ? .inherit : .custom
    }
}

#if MOS_SLICE_HAS_UPSTREAM
final class OPTIONS_APPLICATION_DEFAULT {
    var allowlist: Bool = false
    var applications = EnhanceArray<Application>(withArray: [], matchKey: "path")
}

enum ApplicationMatcher {
    static func match(
        runningApplication: NSRunningApplication?,
        in applications: EnhanceArray<Application>
    ) -> Application? {
        guard let runningApplication else { return nil }
        if let bundlePath = runningApplication.bundleURL?.path,
           let app = applications.get(by: bundlePath) {
            return app
        }
        if let executablePath = runningApplication.executableURL?.path,
           let app = applications.get(by: executablePath) {
            return app
        }
        return nil
    }
}
#endif

final class Options {
    static let shared = Options()
    var scroll = OPTIONS_SCROLL_DEFAULT()
    var scrollNormalizeTiming: Bool = false
#if MOS_SLICE_HAS_UPSTREAM
    var application = OPTIONS_APPLICATION_DEFAULT()
#endif

    func configureBenchmark(normalized: Bool, simTrackpad: Bool = false) {
        let d = OPTIONS_SCROLL_DEFAULT()
        d.smoothSimTrackpad = simTrackpad
        scroll = d
        scrollNormalizeTiming = normalized
    }
}

final class ScrollCore {
    static let shared = ScrollCore()
    var application: Application? = nil
}

#if !MOS_SLICE_HAS_UPSTREAM
final class ScrollUtils {
    static let shared = ScrollUtils()
    private let syntheticSmoothEventMarker: Int64 = 0x4D4F53534D4F4F54

    func isEventTargetingChrome(_ event: CGEvent) -> Bool { false }

    func markSyntheticSmoothEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticSmoothEventMarker)
    }
}
#endif

protocol ScrollOutputSink: AnyObject {
    func frame(y: Double, x: Double, at location: CGPoint)
    func end(at location: CGPoint)
}

final class VirtualTrackpadIdentity {
    static let shared = VirtualTrackpadIdentity()
    var sender: Int64? = 0x4D4F53545044
}

final class ScrollMonitorTrace {
    enum Destination {
        case process(Int64)
        case tap(CGEventTapLocation)
    }
    static let shared = ScrollMonitorTrace()
    static let isRecording = false
    func recordFrame(y: Double, x: Double) {}
    func recordPosted(_ event: CGEvent, to destination: Destination) {}
}
