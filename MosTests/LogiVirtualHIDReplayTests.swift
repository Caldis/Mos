import XCTest
import os
#if canImport(CoreHID)
import CoreHID
#endif
@testable import Mos_Debug

#if canImport(CoreHID)
/// Virtual Logitech HID++ 2.0 device backed by macOS CoreHID `HIDVirtualDevice`.
/// Publishes a real kernel IOHIDUserDevice (VID 0x046D) so Mos's real IOHIDManager,
/// IOHIDDeviceOpen, IOHIDDeviceSetReport, IOHIDDeviceRegisterInputReportCallback,
/// LogiDeviceSession, LogiIntegrationBridge, and ButtonCore all execute end-to-end
/// with zero physical mouse interaction.
@available(macOS 15.0, *)
private final class VirtualLogiHIDPPDevice: @unchecked Sendable {

    enum Profile {
        /// Pure vendor-page (0xFF43) USB receiver descriptor (zero mouse/WindowServer collection).
        /// Uses synthetic PID 0xBEE2 so tests never touch real hardware caches.
        case usbReceiverVendorOnly
    }

    struct ControlSpec {
        let cid: UInt16
        let taskId: UInt16
        let flags: UInt16
    }

    /// Pure vendor-page (0xFF43) USB receiver descriptor (both 0x10 short & 0x11 long HID++ reports,
    /// zero mouse/WindowServer collection so tests never move cursor or click macOS windows).
    /// Note: macOS CoreHID forces kIOHIDTransportKey = "Virtual" for HIDVirtualDevice, so vendor-page
    /// USB receiver sessions pass `isHIDPPCandidate == true` without modifying production code, whereas
    /// Bluetooth Low Energy transport (`transport.contains("bluetooth")`) cannot be spoofed by VHID.
    static let usbVendorOnlyDescriptor: [UInt8] = [
        0x06, 0x43, 0xFF, 0x0A, 0x01, 0x02, 0xA1, 0x01,
        0x85, 0x10, 0x75, 0x08, 0x95, 0x06, 0x15, 0x00, 0x26, 0xFF, 0x00,
        0x09, 0x01, 0x81, 0x00, 0x09, 0x01, 0x91, 0x00,
        0x85, 0x11, 0x75, 0x08, 0x95, 0x13, 0x15, 0x00, 0x26, 0xFF, 0x00,
        0x09, 0x02, 0x81, 0x00, 0x09, 0x02, 0x91, 0x00,
        0xC0,
    ]

    static let usbProductID: UInt32 = 0xBEE2
    static let reprogFeatureIndex: UInt8 = 0x0A

    final class State: @unchecked Sendable {
        private var lock = os_unfair_lock_s()
        let isBLE: Bool
        let controls: [ControlSpec]
        private var reportingFlags: [UInt16: UInt8] = [:]
        private var receivedReports: [[UInt8]] = []

        init(isBLE: Bool, controls: [ControlSpec]) {
            self.isBLE = isBLE
            self.controls = controls
        }

        func recordReceived(_ report: [UInt8]) {
            os_unfair_lock_lock(&lock)
            receivedReports.append(report)
            os_unfair_lock_unlock(&lock)
        }

        func snapshotReceivedCount() -> Int {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return receivedReports.count
        }

        func flags(for cid: UInt16) -> UInt8 {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return reportingFlags[cid] ?? 0
        }

        func setFlags(_ flagsByte: UInt8, for cid: UInt16) {
            os_unfair_lock_lock(&lock)
            // HID++ SetControlReporting: bit1=dvalid, bit0=divert
            if (flagsByte & 0x02) != 0 {
                var current = reportingFlags[cid] ?? 0
                if (flagsByte & 0x01) != 0 {
                    current |= 0x01
                } else {
                    current &= ~0x01
                }
                reportingFlags[cid] = current
            }
            os_unfair_lock_unlock(&lock)
        }
    }

    final class Delegate: HIDVirtualDeviceDelegate {
        let state: State

        init(state: State) {
            self.state = state
        }

        func hidVirtualDevice(
            _ device: HIDVirtualDevice,
            receivedSetReportRequestOfType type: HIDReportType,
            id: HIDReportID?,
            data: Data
        ) async throws {
            var bytes = [UInt8](data)
            if let reportID = id?.rawValue, bytes.first != reportID {
                bytes.insert(reportID, at: 0)
            }
            state.recordReceived(bytes)
            guard bytes.count >= 7, bytes[0] == 0x10 || bytes[0] == 0x11 else { return }

            guard let reply = buildReply(for: bytes) else { return }
            // Dispatch input report asynchronously so receivedSetReportRequestOfType returns immediately
            // to unblock the caller's synchronous IOHIDDeviceSetReport.
            Task {
                try? await device.dispatchInputReport(data: Data(reply), timestamp: .now)
            }
        }

        func hidVirtualDevice(
            _ device: HIDVirtualDevice,
            receivedGetReportRequestOfType type: HIDReportType,
            id: HIDReportID?,
            maxSize: Int
        ) async throws -> Data {
            return Data()
        }

        private func buildReply(for req: [UInt8]) -> [UInt8]? {
            let devIdx = req[1]
            let featIdx = req[2]
            let funcByte = req[3]
            let funcId = funcByte >> 4
            let swId = funcByte & 0x0F

            // Receiver HID++ 1.0 enumeration (slot 1 connected mouse, slots 2..6 offline)
            if !state.isBLE && devIdx == 0xFF && (featIdx == 0x81 || featIdx == 0x83) {
                var r = [UInt8](repeating: 0, count: 20)
                r[0] = 0x11
                r[1] = 0xFF
                r[2] = featIdx
                r[3] = req[3]
                if req[3] == 0xB5 && req.count >= 5 {
                    let infoType = req[4]
                    if infoType == 0x20 { // slot 1 device info
                        r[4] = 0x20
                        r[5] = 0x00
                        r[6] = 0xB0  // wirelessPID hi
                        r[7] = 0x37  // wirelessPID lo
                        r[8] = 0x00
                        r[9] = 0x00
                        r[10] = 0x02 // Mouse
                        return r
                    }
                    if infoType == 0x40 { // slot 1 device name
                        r[4] = 0x40
                        let nameBytes = Array("Virtual MX 3S".utf8)
                        r[5] = UInt8(nameBytes.count)
                        for (i, b) in nameBytes.prefix(14).enumerated() { r[6 + i] = b }
                        return r
                    }
                }
                // Other slots/registers -> HID++ 1.0 InvalidValue error
                var err = [UInt8](repeating: 0, count: 7)
                err[0] = 0x10; err[1] = 0xFF; err[2] = 0x8F; err[3] = req[3]; err[4] = req[4]; err[5] = 0x03
                return err
            }

            if !state.isBLE && devIdx != 0x01 {
                // Offline slots 2..6 reply HID++ 1.0 UnknownDevice (0x08)
                var err = [UInt8](repeating: 0, count: 7)
                err[0] = 0x10; err[1] = devIdx; err[2] = 0x8F; err[3] = featIdx; err[4] = funcByte; err[5] = 0x08
                return err
            }

            var reply = [UInt8](repeating: 0, count: 20)
            reply[0] = 0x11
            reply[1] = devIdx
            reply[2] = featIdx
            reply[3] = (funcId << 4) | swId

            // IRoot (0x00)
            if featIdx == 0x00 {
                if funcId == 1 { // Ping -> protocol 4.5
                    reply[4] = 4
                    reply[5] = 5
                    reply[6] = req.count > 6 ? req[6] : 0
                    return reply
                }
                if funcId == 0 && req.count >= 6 { // GetFeature
                    let featureId = (UInt16(req[4]) << 8) | UInt16(req[5])
                    switch featureId {
                    case 0x1B04: reply[4] = VirtualLogiHIDPPDevice.reprogFeatureIndex
                    case 0x0005: reply[4] = 0x03
                    default: reply[4] = 0x00
                    }
                    return reply
                }
            }

            // DeviceNameType (0x0005 at index 0x03)
            if featIdx == 0x03 && funcId == 2 {
                reply[4] = 0x03 // Mouse
                return reply
            }

            // REPROG_CONTROLS_V4 (index 0x0A)
            if featIdx == VirtualLogiHIDPPDevice.reprogFeatureIndex {
                switch funcId {
                case 0: // GetControlCount
                    reply[4] = UInt8(state.controls.count)
                    return reply
                case 1: // GetControlInfo
                    let idx = Int(req[4])
                    guard idx < state.controls.count else { return nil }
                    let ctrl = state.controls[idx]
                    reply[4] = UInt8(ctrl.cid >> 8)
                    reply[5] = UInt8(ctrl.cid & 0xFF)
                    reply[6] = UInt8(ctrl.taskId >> 8)
                    reply[7] = UInt8(ctrl.taskId & 0xFF)
                    reply[8] = UInt8(ctrl.flags & 0xFF)
                    reply[12] = UInt8(ctrl.flags >> 8)
                    return reply
                case 2: // GetControlReporting
                    let cid = (UInt16(req[4]) << 8) | UInt16(req[5])
                    reply[4] = req[4]
                    reply[5] = req[5]
                    reply[6] = state.flags(for: cid)
                    reply[7] = 0x00
                    reply[8] = 0x00
                    return reply
                case 3: // SetControlReporting
                    let cid = (UInt16(req[4]) << 8) | UInt16(req[5])
                    let flagsByte = req[6]
                    state.setFlags(flagsByte, for: cid)
                    reply[4] = req[4]
                    reply[5] = req[5]
                    reply[6] = flagsByte
                    reply[7] = req[7]
                    reply[8] = req[8]
                    return reply
                default:
                    return nil
                }
            }

            return nil
        }
    }

    let profile: Profile
    let productID: UInt32
    let device: HIDVirtualDevice
    let delegate: Delegate
    let state: State

    init?(profile: Profile) {
        self.profile = profile
        self.productID = Self.usbProductID
        let controls: [ControlSpec] = [
            ControlSpec(cid: 0x0050, taskId: 0x0038, flags: 0x0001), // Left (not divertable)
            ControlSpec(cid: 0x0051, taskId: 0x0039, flags: 0x0001), // Right (not divertable)
            ControlSpec(cid: 0x0053, taskId: 0x003C, flags: 0x0030), // Back (divertable)
            ControlSpec(cid: 0x00C4, taskId: 0x009D, flags: 0x0030), // Smart Shift (divertable)
            ControlSpec(cid: 0x00D7, taskId: 0x00B4, flags: 0x0030), // Virtual Gesture (divertable)
        ]
        self.state = State(isBLE: false, controls: controls)
        self.delegate = Delegate(state: self.state)

        let props = HIDVirtualDevice.Properties(
            descriptor: Data(Self.usbVendorOnlyDescriptor),
            vendorID: 0x046D,
            productID: self.productID,
            transport: .usb,
            product: "Mos Virtual Bolt Receiver",
            manufacturer: "Logitech (Virtual QA)",
            versionNumber: 0x0100,
            serialNumber: "Mos-VHID-USB-01"
        )
        guard let created = HIDVirtualDevice(properties: props) else {
            return nil
        }
        self.device = created
    }

    func activate() async {
        await device.activate(delegate: delegate)
    }

    /// Replays a captured HID++ 2.0 diverted button report (REPROG_V4 fn=0 swId=0).
    /// Pass `cids = [0x00C4]` for press, `cids = []` for release.
    func replayDivertedButtons(_ cids: [UInt16]) async throws {
        var report = [UInt8](repeating: 0, count: 20)
        report[0] = 0x11
        report[1] = 0x01
        report[2] = Self.reprogFeatureIndex
        report[3] = 0x00 // fn=0, swId=0 -> diverted button event
        for (i, cid) in cids.prefix(4).enumerated() {
            report[4 + i * 2] = UInt8(cid >> 8)
            report[5 + i * 2] = UInt8(cid & 0xFF)
        }
        try await device.dispatchInputReport(data: Data(report), timestamp: .now)
    }

    /// Replays a HID++ 1.0 DeviceConnection (sub-ID 0x41) disconnect or reconnect notification for Slot 1.
    func replaySlot1ConnectionNotification(connected: Bool) async throws {
        var report = [UInt8](repeating: 0, count: 7)
        report[0] = 0x10
        report[1] = 0x01
        report[2] = 0x41
        report[3] = 0x04 // protocol
        report[4] = connected ? 0x02 : 0x42 // bit 6 (0x40) = link lost / disconnected
        report[5] = 0x37 // wirelessPID lo
        report[6] = 0xB0 // wirelessPID hi
        try await device.dispatchInputReport(data: Data(report), timestamp: .now)
    }
}
#endif

/// Opt-in virtual HID kernel replay suite (`LOGI_VHID_REPLAY=1` or `scripts/qa/test-logi-device.sh --vhid`).
/// Skipped in default `xcodebuild test`, CI, and community builds with zero side effects;
/// intended only as an optional verification step after modifying HID++ or input pipeline code.
final class LogiVirtualHIDReplayTests: XCTestCase {

    private static var vhidReplayEnabled: Bool {
        ProcessInfo.processInfo.environment["LOGI_VHID_REPLAY"] == "1"
    }

    private var savedRegistryRequirements: [UsageSource: Set<UsageRequirement>] = [:]
    private var didConfigureSession = false

    override func setUp() {
        super.setUp()
        guard Self.vhidReplayEnabled else { return }
        didConfigureSession = true
        if !(LogiCenter.shared.externalBridge is LogiIntegrationBridge) {
            LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        }
        savedRegistryRequirements = LogiCenter.shared.registry.requirementsForTests
        clearAllUsages()
        drainMainQueue()
    }

    override func tearDown() {
        if didConfigureSession {
            didConfigureSession = false
            clearAllUsages()
            drainMainQueue()
            pumpMainRunLoop(for: 0.15)
            LogiCenter.shared.stop()
            pumpMainRunLoop(for: 0.2)
            for (source, reqs) in savedRegistryRequirements {
                LogiCenter.shared.setUsage(source: source, requirements: reqs)
            }
            drainMainQueue()
        }
        super.tearDown()
    }

    private func clearAllUsages() {
        for source in Array(LogiCenter.shared.registry.requirementsForTests.keys) {
            LogiCenter.shared.setUsage(source: source, requirements: [])
        }
    }

    private func pumpMainRunLoop(for seconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.02)))
        }
    }

    private func drainMainQueue() {
        let exp = expectation(description: "vhid-main-drain")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2.0)
    }

    func testVirtualHID_usbReceiverVendorOnly_fullKernelHandshakeDivertAndButtonReplay() throws {
        try XCTSkipUnless(
            Self.vhidReplayEnabled,
            "Opt-in VHID kernel replay test: set LOGI_VHID_REPLAY=1 (or run scripts/qa/test-logi-device.sh --vhid) after modifying HID++ / pipeline code"
        )
        #if canImport(CoreHID)
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("CoreHID HIDVirtualDevice requires macOS 15+")
        }
        guard let virtualDevice = VirtualLogiHIDPPDevice(profile: .usbReceiverVendorOnly) else {
            throw XCTSkip("HIDVirtualDevice unavailable (missing com.apple.developer.hid.virtual.device entitlement)")
        }

        let activateExp = expectation(description: "vhid-activate-usb")
        Task.detached {
            await virtualDevice.activate()
            activateExp.fulfill()
        }
        wait(for: [activateExp], timeout: 5.0)

        LogiCenter.shared.stop()
        pumpMainRunLoop(for: 0.15)
        LogiCenter.shared.start()

        let expectedPID = Int(VirtualLogiHIDPPDevice.usbProductID)
        var readySnapshot: LogiDeviceSessionSnapshot?
        let deadline = Date(timeIntervalSinceNow: 12.0)
        while Date() < deadline {
            if let snap = LogiCenter.shared.activeSessionsSnapshot().first(where: {
                $0.deviceInfo.productId == expectedPID
                    && $0.isHIDPPCandidate
                    && $0.isHandshakeComplete
                    && $0.isReprogInitComplete
                    && $0.discoveredControls.count == 5
                    && $0.discoveredControls.allSatisfy(\.reportingQueried)
            }) {
                readySnapshot = snap
                break
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        guard let snap = readySnapshot else {
            let active = LogiSessionManager.shared.activeSessions.map {
                "\($0.deviceInfo.name)(pid=0x\(String(format: "%04X", $0.deviceInfo.productId)),transport='\($0.transport)',up=0x\(String(format: "%04X", $0.usagePage)),u=0x\(String(format: "%04X", $0.usage)),cand=\($0.isHIDPPCandidate),hs=\($0.debugHandshakeComplete),reprog=\($0.debugReprogInitComplete),ctrls=\($0.debugDiscoveredControls.count))"
            }
            for entry in LogiDebugPanel.logBuffer.suffix(30) {
                print("[VHIDTest]   LOG[\(entry.type.rawValue)] \(entry.deviceName): \(entry.message) \(entry.decoded ?? "")")
            }
            XCTFail("Virtual USB Receiver HID++ device did not complete handshake via real IOHIDManager. receivedSetReports=\(virtualDevice.state.snapshotReceivedCount()) active=\(active)")
            return
        }
        print("[VHIDTest] USB Virtual Bolt Receiver ready via real kernel IOHIDManager! controls=\(snap.discoveredControls.count) receivedSetReports=\(virtualDevice.state.snapshotReceivedCount())")

        // On USB Receiver mode, Back (0x0053 -> 1006), Smart Shift (0x00C4 -> 1001), Virtual Gesture (0x00D7 -> 1002)
        // are all delivered via HID++ without touching WindowServer cursor or app windows!
        LogiCenter.shared.setUsage(source: .buttonBinding, codes: [1006, 1001, 1002])
        drainMainQueue()
        pumpMainRunLoop(for: 0.3)
        XCTAssertEqual(virtualDevice.state.flags(for: 0x0053) & 0x01, 1, "Virtual USB receiver must receive real IOHIDDeviceSetReport divert=ON for Back (0x0053)")
        XCTAssertEqual(virtualDevice.state.flags(for: 0x00C4) & 0x01, 1, "Virtual USB receiver must receive real IOHIDDeviceSetReport divert=ON for Smart Shift (0x00C4)")
        XCTAssertEqual(virtualDevice.state.flags(for: 0x00D7) & 0x01, 1, "Virtual USB receiver must receive real IOHIDDeviceSetReport divert=ON for Virtual Gesture (0x00D7)")

        var observedEvents: [(mosCode: UInt16, cid: UInt16, phase: String)] = []
        let token = NotificationCenter.default.addObserver(forName: LogiCenter.rawButtonEvent, object: nil, queue: .main) { notif in
            if let code = notif.userInfo?["mosCode"] as? UInt16,
               let cid = notif.userInfo?["cid"] as? UInt16,
               let phase = notif.userInfo?["phase"] as? String {
                observedEvents.append((code, cid, phase))
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // Replay: (1) Back press+release, (2) Smart Shift + Virtual Gesture overlapping chord press & staggered release
        let replayExp = expectation(description: "vhid-replay-usb")
        Task.detached {
            try? await virtualDevice.replayDivertedButtons([0x0053])
            try? await Task.sleep(nanoseconds: 50_000_000)
            try? await virtualDevice.replayDivertedButtons([])
            try? await Task.sleep(nanoseconds: 50_000_000)
            try? await virtualDevice.replayDivertedButtons([0x00C4])
            try? await Task.sleep(nanoseconds: 50_000_000)
            try? await virtualDevice.replayDivertedButtons([0x00C4, 0x00D7])
            try? await Task.sleep(nanoseconds: 50_000_000)
            try? await virtualDevice.replayDivertedButtons([0x00D7])
            try? await Task.sleep(nanoseconds: 50_000_000)
            try? await virtualDevice.replayDivertedButtons([])
            replayExp.fulfill()
        }
        wait(for: [replayExp], timeout: 5.0)
        pumpMainRunLoop(for: 0.3)

        XCTAssertEqual(observedEvents.count, 6, "Expected 6 kernel-replayed rawButtonEvents (got \(observedEvents))")
        if observedEvents.count == 6 {
            XCTAssertEqual(observedEvents[0].mosCode, 1006); XCTAssertEqual(observedEvents[0].phase, "down")
            XCTAssertEqual(observedEvents[1].mosCode, 1006); XCTAssertEqual(observedEvents[1].phase, "up")
            XCTAssertEqual(observedEvents[2].mosCode, 1001); XCTAssertEqual(observedEvents[2].phase, "down")
            XCTAssertEqual(observedEvents[3].mosCode, 1002); XCTAssertEqual(observedEvents[3].phase, "down")
            XCTAssertEqual(observedEvents[4].mosCode, 1001); XCTAssertEqual(observedEvents[4].phase, "up")
            XCTAssertEqual(observedEvents[5].mosCode, 1002); XCTAssertEqual(observedEvents[5].phase, "up")
        }
        print("[VHIDTest] USB Receiver VHID kernel replay PASSED: \(observedEvents)")
        #else
        throw XCTSkip("CoreHID framework unavailable")
        #endif
    }
}
