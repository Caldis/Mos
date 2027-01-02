import Cocoa

/// Compiled when settings change. Event taps only consume the published route.
struct ScrollSceneCatalog {
    typealias OutputFactory = (CGRect, pid_t) -> ScrollOutputSink?

    private(set) var monitorsSwitcher = false
    private(set) var regions: [String: [ScrollSceneRegistration]] = [:]
    private(set) var adapters: [String: ScrollAdapterRegistration] = [:]
    private var outputs: [ScrollSceneID: OutputFactory] = [:]

    var observesApplications: Bool { !regions.isEmpty || !adapters.isEmpty }

    init(settings: ScrollSceneSettings, version: OperatingSystemVersion) {
        for id in ScrollSceneID.allCases where settings[id] {
            switch id {
            case .cmdTab:
                monitorsSwitcher = true
            case .iShotManual:
                register(.iShotManual, on: version)
            case .dockGrid:
                register(.dockGrid(for: version), on: version, output: DockGridOutput.init(bounds:pid:))
            case .iPhoneMirroring:
                let registration = ScrollAdapterRegistration(descriptor: IPhoneMirroringAdapter.descriptor) {
                    IPhoneMirroringAdapter()
                }
                register(registration, on: version)
            }
        }
    }

    private mutating func register(_ adapter: ScrollAdapterRegistration, on version: OperatingSystemVersion) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["MOS_DISABLE_SCROLL_ADAPTERS"] == nil else { return }
        #endif
        guard adapter.isSupported(on: version) else { return }
        for bundle in adapter.descriptor.bundleIdentifiers { adapters[bundle] = adapter }
    }

    private mutating func register(_ rule: ScrollSceneRegistration, on version: OperatingSystemVersion,
                                   output: OutputFactory? = nil) {
        let minimum = rule.minimumSystemVersion
        guard (version.majorVersion, version.minorVersion, version.patchVersion) >=
                (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion) else { return }
        for bundle in rule.bundles { regions[bundle, default: []].append(rule) }
        outputs[rule.id] = output
    }

    func route(for region: ScrollSceneRegion) -> ScrollRoute? {
        guard let pid = region.targetPID, let target = NSRunningApplication(processIdentifier: pid) else { return nil }
        if let sink = outputs[region.id]?(region.bounds, pid) {
            return .adapter(ScrollAdapterRoute(application: target, sink: sink))
        }
        return .nativeSession(target)
    }
}
