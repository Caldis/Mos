import Cocoa

enum ScrollSceneID: String {
    case iShotManual = "ishot-manual"
    case dockGrid = "dock-grid"
}

struct ScrollSceneRegistration {
    let id: ScrollSceneID
    var minimumSystemVersion = OperatingSystemVersion(majorVersion: 10, minorVersion: 13, patchVersion: 0)
    let bundles: [String]
    let notifications: [String]
    var requiresAllNotifications = false
    let action: ScrollSceneAction
    let priority: Int
    let detect: (ScrollSceneProbe, CGRect?) -> CGRect?

    func acceptsSubscription(_ result: AXError, for notification: String) -> Bool {
        if result == .success { return true }
        return result == .notificationUnsupported && !(requiresAllNotifications && notifications.contains(notification))
    }
}

enum ScrollSceneCatalog {
    // Cmd+Tab keeps its independent Dock worker and publishes the global action.
    static let iShotManual = ScrollSceneRegistration(
        id: .iShotManual, bundles: ["cn.better365.ishot", "cn.better365.iShot.modules.iShotCapture"],
        notifications: [kAXWindowCreatedNotification, kAXUIElementDestroyedNotification, kAXValueChangedNotification],
        action: .underlyingNative, priority: 20,
        detect: { probe, previous in probe.capture()?.selection(previous: previous) }
    )

    static let byBundle = index(for: ProcessInfo.processInfo.operatingSystemVersion)

    static func index(for version: OperatingSystemVersion) -> [String: [ScrollSceneRegistration]] {
        let grid = DockGridPolicy(version: version)
        let dockGrid = ScrollSceneRegistration(
            id: .dockGrid, bundles: ["com.apple.dock"],
            notifications: grid.notifications, requiresAllNotifications: grid.pagedLaunchpad,
            action: .ownerAdapter, priority: 10,
            detect: { probe, _ in probe.dockGrid(grid) }
        )
        return [iShotManual, dockGrid].reduce(into: [:]) { index, item in
            let minimum = item.minimumSystemVersion
            guard (version.majorVersion, version.minorVersion, version.patchVersion) >=
                    (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion) else { return }
            for bundle in item.bundles { index[bundle, default: []].append(item) }
        }
    }
}

struct ScrollSceneState {
    var region: ScrollSceneRegion?
    private var failures = 0

    mutating func invalidateDockGrid() -> Bool {
        guard region?.id == .dockGrid else { return false }
        region = nil
        return true
    }

    mutating func apply(_ result: ScrollSceneRegion?, failed: Bool) -> TimeInterval? {
        if !failed {
            failures = 0
            region = result
            return nil
        }
        failures += 1
        if failures >= 2 || region?.id == .dockGrid { region = nil }
        switch failures {
        case 1: return 0.15
        case 2: return 0.5
        default: return nil
        }
    }
}

struct ScrollCaptureEvidence {
    var window: CGRect?
    var width: Double?
    var height: Double?
    var startButton: CGRect?
    var progress: String?

    func selection(previous: CGRect?) -> CGRect? {
        guard let window, let width, let height, width.isFinite, height.isFinite,
              width > 0, height > 0, let progress,
              progress.contains("×"), progress.contains("px"), progress.contains("↕") else { return nil }
        let size = CGSize(width: width, height: height)
        // The scroll button is centered in the selection and disappears on the first wheel.
        // The annotation window itself covers the whole display.
        if let button = startButton, !button.isEmpty {
            let rect = CGRect(x: button.midX - width / 2, y: button.midY - height / 2,
                              width: width, height: height)
            return window.insetBy(dx: -1, dy: -1).contains(rect) ? rect.intersection(window) : nil
        }
        guard let previous, previous.size == size, window.contains(previous) else { return nil }
        return previous
    }
}
