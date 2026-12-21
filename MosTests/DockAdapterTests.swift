import XCTest
import Cocoa
@testable import Mos_Debug

final class DockAdapterTests: XCTestCase {

    private let dockPID: pid_t = 879
    private let dockLevel = Int(CGWindowLevelForKey(.dockWindow))

    // MARK: - 注册

    func testDescriptorTargetsDockOnMacOS26AndLater() {
        let registration = ScrollAdapterCatalog.registrations.first { $0.descriptor.identifier == "dock" }
        XCTAssertNotNil(registration)
        XCTAssertEqual(DockAdapter.descriptor.bundleIdentifiers, ["com.apple.dock"])
        XCTAssertFalse(registration!.isSupported(on: OperatingSystemVersion(majorVersion: 15, minorVersion: 7, patchVersion: 0)))
        XCTAssertTrue(registration!.isSupported(on: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)))
    }

    func testRouteIsNilBeforeActivation() {
        XCTAssertNil(DockAdapter().route(at: CGPoint(x: 10, y: 10)))
    }

    // MARK: - 窗口选择

    private func window(id: CGWindowID, pid: pid_t, layer: Int, size: CGSize, onscreen: Bool) -> [String: Any] {
        var info: [String: Any] = [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: CGRect(origin: .zero, size: size).dictionaryRepresentation,
        ]
        // CGWindowList 只在窗口位于屏上时给出该键
        if onscreen { info[kCGWindowIsOnscreen as String] = true }
        return info
    }

    func testSelectsLargestDockLevelWindowOfDockProcess() {
        let windows = [
            window(id: 10, pid: dockPID, layer: -2147483623, size: CGSize(width: 1920, height: 1080), onscreen: true), // 桌面层
            window(id: 11, pid: 42, layer: dockLevel, size: CGSize(width: 1920, height: 1080), onscreen: true),        // 其他进程
            window(id: 12, pid: dockPID, layer: dockLevel, size: CGSize(width: 200, height: 80), onscreen: true),
            window(id: 34, pid: dockPID, layer: dockLevel, size: CGSize(width: 1920, height: 1080), onscreen: false),
        ]
        let selected = DockAdapter.selectDockWindow(from: windows, pid: dockPID, dockLevel: dockLevel)
        XCTAssertEqual(selected?.id, 34)
        XCTAssertEqual(selected?.isOnscreen, false)
    }

    func testSelectReportsOnscreenAndNilWithoutDockWindow() {
        let onscreen = [window(id: 34, pid: dockPID, layer: dockLevel, size: CGSize(width: 1920, height: 1080), onscreen: true)]
        XCTAssertEqual(DockAdapter.selectDockWindow(from: onscreen, pid: dockPID, dockLevel: dockLevel)?.isOnscreen, true)
        let none = [window(id: 5, pid: dockPID, layer: 0, size: CGSize(width: 100, height: 100), onscreen: true)]
        XCTAssertNil(DockAdapter.selectDockWindow(from: none, pid: dockPID, dockLevel: dockLevel))
    }

    // MARK: - session 输出

    func testSessionFrameCarriesExactContinuousDeltasAndMarker() throws {
        let event = try XCTUnwrap(SessionScrollSink.makeFrame(y: 12.75, x: -3.5))
        // 像素位移字段为整数 (与标准路径一致, ScrollPoster 已在上游量化); 定点位移保留小数
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 12)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -3)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), 12.75, accuracy: 0.01)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2), -3.5, accuracy: 0.01)
        XCTAssertEqual(event.getDoubleValueField(.scrollWheelEventIsContinuous), 1.0)
        XCTAssertTrue(ScrollUtils.shared.isSyntheticSmoothEvent(event))
    }

    func testSessionSinkPostsOneEventPerFrameAndEndIsNoop() {
        var posted: [CGEvent] = []
        let sink = SessionScrollSink { posted.append($0) }
        sink.frame(y: 4, x: 0, at: .zero)
        sink.frame(y: 2, x: 0, at: .zero)
        sink.end(at: .zero)
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].getDoubleValueField(.scrollWheelEventPointDeltaAxis1), 2, accuracy: 0.001)
    }

    func testFramesRetargetedAwayFromExpectedProcessAreDropped() throws {
        let utils = ScrollUtils()
        let frame = try XCTUnwrap(SessionScrollSink.makeFrame(y: 5, x: 0))
        // 未设置预期进程时不过滤
        XCTAssertFalse(utils.shouldDropSyntheticSessionEvent(frame))

        utils.sessionOutputTargetPID = dockPID
        frame.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(dockPID))
        XCTAssertFalse(utils.shouldDropSyntheticSessionEvent(frame))
        frame.setIntegerValueField(.eventTargetUnixProcessID, value: 4242)
        XCTAssertTrue(utils.shouldDropSyntheticSessionEvent(frame))

        // 标准路径的合成帧 (直投 PID) 不受影响
        let standard = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        utils.markSyntheticSmoothEvent(standard)
        standard.setIntegerValueField(.eventTargetUnixProcessID, value: 4242)
        XCTAssertFalse(utils.shouldDropSyntheticSessionEvent(standard))
        XCTAssertTrue(utils.isSyntheticSmoothEvent(standard))
    }
}
