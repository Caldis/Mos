import Cocoa
import QuartzCore
import XCTest
@testable import Mos_Debug

final class ScrollSceneTests: XCTestCase {
    private let bounds = CGRect(x: -1250, y: 40, width: 880, height: 620)

    private func region(_ id: pid_t, priority: Int = 1, expires: Double = .greatestFiniteMagnitude) -> ScrollSceneRegion {
        ScrollSceneRegion(id: .iShotManual, action: .underlyingNative, bounds: bounds, owner: id, priority: priority, expires: expires)
    }

    func testResolutionIsIndependentOfRegistrationOrderAndRejectsAmbiguity() {
        let all = (1...30).map { region(pid_t($0)) }
        XCTAssertNil(ScrollSceneRegion.resolve(all, at: 0))
        let preferred = region(31, priority: 2)
        XCTAssertEqual(ScrollSceneRegion.resolve(all + [preferred], at: 0), preferred)
        XCTAssertEqual(ScrollSceneRegion.resolve([preferred] + all, at: 0), preferred)
        XCTAssertNil(ScrollSceneRegion.resolve([region(1, expires: 2)], at: 2))
    }

    func testSwitcherPreemptsThenRestoresRegionAndOldWorkerCannotRepublish() throws {
        let event = try XCTUnwrap(CGEvent(source: nil))
        let state = ApplicationSwitcherSharedState(publish: MosScrollSceneSetGlobal)
        let generation = state.beginSession()
        defer { _ = state.endSession(); ScrollSceneRouter.publish(nil) }
        event.location = CGPoint(x: -800, y: 80)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        ScrollSceneRouter.publish(region(55))
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .underlyingNative)
        _ = state.update(true, forGeneration: generation)
        ScrollSceneRouter.publish(region(56))
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .globalNative)
        _ = state.endSession()
        XCTAssertNil(state.update(true, forGeneration: generation))
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .underlyingNative)
        event.location = CGPoint(x: -370, y: 80)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
        event.location = CGPoint(x: -800, y: 80)
        ScrollSceneRouter.publish(region(56, expires: CACurrentMediaTime() - 1))
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
        ScrollSceneRouter.publish(region(56))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 56)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
        ScrollSceneRouter.publish(nil)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
    }

    func testRetriesAreBoundedAndDiscardTheSecondConsecutiveFailure() {
        var state = ScrollSceneState()
        let live = region(1)
        XCTAssertNil(state.apply(live, failed: false))
        XCTAssertEqual(state.apply(nil, failed: true), 0.15)
        XCTAssertEqual(state.region, live)
        XCTAssertEqual(state.apply(nil, failed: true), 0.5)
        XCTAssertNil(state.region)
        XCTAssertNil(state.apply(live, failed: true))
        XCTAssertNil(state.region)
        XCTAssertNil(state.apply(live, failed: false))
        XCTAssertEqual(state.region, live)
        XCTAssertEqual(state.apply(nil, failed: true), 0.15)
        XCTAssertNil(state.apply(nil, failed: false))
        XCTAssertNil(state.region)
    }

    private let paged = DockGridPolicy(version: .init(majorVersion: 15, minorVersion: 5, patchVersion: 0))
    private let modern = DockGridPolicy(version: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0))

    private func gridArea(_ policy: DockGridPolicy, focus: Int? = 0,
                          roles: [String] = ["AXGrid", "AXScrollArea", "AXGroup", "AXDockItem", "AXList"],
                          itemSubrole: String? = "AXFolderDockItem", roots: () -> [Int]? = { [4] }) -> Int? {
        policy.scrollArea(
            focus: focus, parent: { $0 + 1 < roles.count ? $0 + 1 : nil },
            role: { roles[$0] }, subrole: { $0 == 3 ? itemSubrole : nil }, dockChildren: roots
        )
    }

    func testPagedLaunchpadSystemsRequireDockFocusAndSurfaceNotifications() throws {
        for (major, minor) in [(10, 13), (10, 14), (10, 15), (11, 0), (12, 0), (13, 0), (14, 0), (15, 7)] {
            let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 9)
            let catalog = ScrollSceneCatalog(settings: .init(), version: version).regions
            let dock = try XCTUnwrap(catalog["com.apple.dock"]?.first)
            XCTAssertEqual(dock.action, .ownerAdapter)
            XCTAssertEqual(Set(dock.notifications), [kAXFocusedUIElementChangedNotification,
                                                       kAXCreatedNotification, kAXUIElementDestroyedNotification])
            for name in dock.notifications {
                XCTAssertTrue(dock.acceptsSubscription(.success, for: name))
                XCTAssertFalse(dock.acceptsSubscription(.notificationUnsupported, for: name))
                XCTAssertFalse(dock.acceptsSubscription(.cannotComplete, for: name))
            }
            let policy = DockGridPolicy(version: version)
            XCTAssertEqual(gridArea(policy), 1)
            XCTAssertNil(gridArea(policy, roots: { [4, 5] }))
            XCTAssertEqual(catalog["cn.better365.ishot"]?.first?.id, .iShotManual)
        }
    }

    func testLaunchpadAndAmbiguousDockTreesUseTheStandardPath() {
        for policy in [paged, modern] {
            XCTAssertNil(gridArea(policy, focus: nil))
            XCTAssertNil(gridArea(policy, roles: ["AXGrid", "AXScrollArea", "AXGroup", "AXApplication"]))
            XCTAssertNil(gridArea(policy, roles: ["AXGrid", "AXScrollArea", "AXGroup", "AXGroup", "AXList"]))
            XCTAssertNil(gridArea(policy, roles: ["AXGrid", "AXGroup", "AXGroup", "AXDockItem", "AXList"]))
            XCTAssertNil(gridArea(policy, itemSubrole: nil))
            XCTAssertNil(gridArea(policy, itemSubrole: "AXApplicationDockItem", roots: {
                XCTFail("An application item must short-circuit before querying Dock children")
                return nil
            }))
        }
        XCTAssertNil(gridArea(paged, roles: ["AXGrid", "AXScrollArea", "AXGroup", "AXDockItem"]))
        XCTAssertNil(gridArea(paged, roles: ["AXGrid", "AXScrollArea", "AXGroup", "AXDockItem", "AXGroup"]))
        for roots: [Int]? in [nil, [], [5], [4, 5], [5, 4]] {
            XCTAssertNil(gridArea(paged, roots: { roots }))
        }
        XCTAssertEqual(gridArea(modern, roots: {
            XCTFail("Modern Dock only needs the folder item")
            return nil
        }), 1)
    }

    func testGridExpiresOnFocusLossOrTheFirstFailedRecheck() {
        var state = ScrollSceneState()
        let grid = ScrollSceneRegion(id: .dockGrid, action: .ownerAdapter, bounds: bounds, owner: 9,
                                     priority: 10, expires: .greatestFiniteMagnitude, targetPID: 9)
        XCTAssertNil(state.apply(grid, failed: false))
        XCTAssertTrue(state.invalidateDockGrid())
        XCTAssertNil(state.region)
        XCTAssertNil(state.apply(grid, failed: false))
        XCTAssertEqual(state.apply(nil, failed: true), 0.15)
        XCTAssertNil(state.region)
        XCTAssertNil(state.apply(region(1), failed: false))
        XCTAssertFalse(state.invalidateDockGrid())
        XCTAssertEqual(state.region, region(1))
    }

    func testGridPixelFramesCarryFractionalPointsAndStopBeforeTheUnderlyingWindow() throws {
        let sink = try XCTUnwrap(DockGridOutput(bounds: bounds, pid: getpid()))
        XCTAssertNil(sink.makeWheel(y: -0.6, x: 0.4))
        let event = try XCTUnwrap(sink.makeWheel(y: -0.55, x: 0.7))
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -1)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 1)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
        XCTAssertEqual(ScrollUtils.shared.syntheticWheel(event), .session)
        sink.end(at: .zero)
        XCTAssertNil(sink.makeWheel(y: -0.95, x: 0.95))
        XCTAssertNil(ScrollCore.shared.scrollEventCallBack(CGEventTapProxy(bitPattern: 1)!, .scrollWheel, event, nil))
    }

    func testCatalogIndexAndDockOwnerRoute() throws {
        let catalog = ScrollSceneCatalog(settings: .init(), version: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)).regions
        let dock = try XCTUnwrap(catalog["com.apple.dock"]?.first)
        XCTAssertEqual(dock.action, .ownerAdapter)
        XCTAssertEqual(dock.notifications, [kAXFocusedUIElementChangedNotification])
        XCTAssertEqual(catalog["cn.better365.iShot.modules.iShotCapture"]?.first?.action, .underlyingNative)
        XCTAssertNil(catalog["com.apple.finder"])
        let event = try XCTUnwrap(CGEvent(source: nil))
        let grid = ScrollSceneRegion(id: dock.id, action: dock.action, bounds: bounds, owner: 9,
                                     priority: dock.priority, expires: .greatestFiniteMagnitude, targetPID: 9)
        ScrollSceneRouter.publish(grid)
        defer { ScrollSceneRouter.publish(nil) }
        event.location = CGPoint(x: bounds.midX, y: bounds.midY)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .ownerAdapter)
        event.location = CGPoint(x: bounds.maxX, y: bounds.midY)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
    }

    func testStaleRegionalRevisionAndInactiveCandidatesUseStandardPath() throws {
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.location = CGPoint(x: bounds.midX, y: bounds.midY)
        defer { ScrollSceneRouter.publish(nil) }
        ScrollSceneRouter.publish(region(17))
        let revision = MosScrollSceneRead() >> 1
        ScrollSceneRouter.publish(region(18))
        MosScrollSceneSetRegion(revision)
        XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
        for count in [0, 1, 2, 5, 10, 30] {
            let expired = (0..<count).map { region(pid_t($0), expires: 5) }
            ScrollSceneRouter.publish(ScrollSceneRegion.resolve(expired, at: 6))
            XCTAssertEqual(MosScrollSceneRead(), 0)
            XCTAssertEqual(ScrollSceneRouter.action(for: event), .standard)
        }
    }

    func testManualCaptureRequiresProgressAndGeometryFromOneSession() {
        var capture = ScrollCaptureEvidence()
        capture.width = 880
        capture.height = 620
        capture.window = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let selection = CGRect(x: 420, y: 230, width: 880, height: 620)
        XCTAssertNil(capture.selection(previous: selection))
        capture.progress = "1760 × 1240 px   ↕ +0 px"
        XCTAssertNil(capture.selection(previous: nil))
        capture.startButton = CGRect(x: 818, y: 527, width: 83, height: 24)
        let first = capture.selection(previous: nil)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.size, selection.size)
        XCTAssertTrue(first?.contains(CGPoint(x: 600, y: 500)) == true)
        capture.startButton = nil
        capture.progress = "1760 × 1540 px   ↕ +300 px"
        XCTAssertEqual(capture.selection(previous: first), first)
        capture.progress = "1760 × 1240 px"
        XCTAssertNil(capture.selection(previous: first))
        capture.progress = "1760 × 1240 px   ↔ +0 px"
        XCTAssertNil(capture.selection(previous: first))
        capture.progress = "1760 × 1240 px   ↕ +0 px"
        capture.width = 200
        XCTAssertNil(capture.selection(previous: first))
        capture.startButton = CGRect(x: -50, y: 100, width: 10, height: 20)
        XCTAssertNil(capture.selection(previous: first))
        capture.width = .infinity
        XCTAssertNil(capture.selection(previous: nil))
    }
}

extension ScrollSceneTests {
    func testIndependentSceneSwitchesAcrossEveryConfigurationAndVersionGate() {
        let ids: [ScrollSceneID] = [.cmdTab, .iShotManual, .dockGrid, .iPhoneMirroring]
        for major in [10, 14, 15, 26] {
            let version = OperatingSystemVersion(majorVersion: major, minorVersion: major == 10 ? 13 : 0, patchVersion: 0)
            for mask in 0..<(1 << ids.count) {
                var settings = ScrollSceneSettings()
                for id in ScrollSceneID.allCases where !ids.contains(id) { settings[id] = false }
                for (index, id) in ids.enumerated() {
                    XCTAssertTrue(settings[id])
                    settings[id] = mask & (1 << index) != 0
                }
                let catalog = ScrollSceneCatalog(settings: settings, version: version)
                XCTAssertEqual(catalog.monitorsSwitcher, settings[.cmdTab])
                XCTAssertEqual(catalog.regions["com.apple.dock"]?.count ?? 0, settings[.dockGrid] ? 1 : 0)
                for bundle in ScrollSceneRegistration.iShotManual.bundles {
                    XCTAssertEqual(catalog.regions[bundle]?.first?.id, settings[.iShotManual] ? .iShotManual : nil)
                }
                let mirror = settings[.iPhoneMirroring] && major >= 15
                XCTAssertEqual(catalog.adapters["com.apple.ScreenContinuity"] != nil, mirror)
                XCTAssertEqual(catalog.observesApplications, settings[.dockGrid] || settings[.iShotManual] || mirror)
            }
        }
    }

    func testAdapterReconfigurationPreservesLiveInstanceAndDrainsOnlyRetiredGeneration() throws {
        let first = SpySceneAdapter(), second = SpySceneAdapter()
        var adapters = [first, second]
        let target = ScrollAdapterSessions.Target(
            registration: ScrollAdapterRegistration(descriptor: first.descriptor) {
                adapters.isEmpty ? nil : adapters.removeFirst()
            }, application: .current
        )
        let sessions = ScrollAdapterSessions()
        XCTAssertTrue(try XCTUnwrap(sessions.reconcile([target])?.first) === first)
        XCTAssertNil(sessions.reconcile([target, target]))
        XCTAssertTrue(sessions.contains(.current))
        XCTAssertEqual(first.starts, 1)
        XCTAssertTrue(try XCTUnwrap(sessions.reconcile([])).isEmpty)
        XCTAssertFalse(sessions.contains(.current))
        XCTAssertNil(sessions.reconcile([]))
        XCTAssertEqual(first.stops, 0)
        XCTAssertTrue(try XCTUnwrap(sessions.reconcile([target])?.first) === second)
        let drained = expectation(description: "Old adapter retired on main queue")
        ScrollDispatchContext.shared.afterPendingAdapterOutput {
            XCTAssertEqual(first.stops, 1)
            XCTAssertEqual(second.stops, 0)
            XCTAssertEqual(second.starts, 1)
            XCTAssertTrue(sessions.contains(.current))
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2)
        _ = sessions.reconcile([])
    }
}

private final class SpySceneAdapter: ScrollAdapter {
    let descriptor = IPhoneMirroringAdapter.descriptor
    var starts = 0
    var stops = 0
    func activate(_ application: NSRunningApplication) { starts += 1 }
    func deactivate() { stops += 1 }
    func refresh() {}
    func route(at location: CGPoint) -> ScrollAdapterRoute? { nil }
}
