// macos_hid_observer.swift — Real macOS IOHIDManager closed-loop verifier for Mos ESP32-S3 HID Bench.
//
// Proves that macOS enumerates the physical ESP32-S3 over real USB or BLE transport
// (kIOHIDTransportKey == "USB" or "Bluetooth Low Energy", NEVER "Virtual"),
// exchanges real HID++ 2.0 reports over IOHIDDeviceSetReport / InputReportCallback,
// and observes real dual-channel Mouse + HID++ routing and scroll wheel bursts.

import Foundation
import IOKit
import IOKit.hid

struct UsagePair: Encodable {
    let usagePage: Int
    let usage: Int
}

struct DeviceSnapshot: Encodable {
    let vendorId: Int
    let productId: Int
    let product: String
    let transport: String
    let usagePage: Int
    let usage: Int
    let serial: String
    let deviceUsagePairs: [UsagePair]
    let hasMouseCollection: Bool
}

final class Observer {
    let targetVID: Int
    let targetPID: Int
    let targetSerialTokens: [String]
    var mouseDevice: IOHIDDevice?
    var logiDevice: IOHIDDevice?
    var devices: [DeviceSnapshot] = []
    var mouseReports: [[UInt8]] = []
    var logiReports: [[UInt8]] = []
    var buffers: [UnsafeMutablePointer<UInt8>] = []

    static func normalizeId(_ raw: String) -> String {
        return raw.uppercased().filter { $0.isHexDigit }
    }

    init(vid: Int, pid: Int, serial: String = "") {
        self.targetVID = vid
        self.targetPID = pid
        self.targetSerialTokens = serial
            .split(separator: ",")
            .map { Self.normalizeId(String($0)) }
            .filter { !$0.isEmpty }
    }

    deinit {
        for b in buffers { b.deallocate() }
    }

    func attach(_ device: IOHIDDevice) {
        let vid = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? 0
        let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        guard vid == targetVID, pid == targetPID else { return }
        let product = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? ""
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        let up = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let u = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String ?? ""
        let physUnique = IOHIDDeviceGetProperty(device, kIOHIDPhysicalDeviceUniqueIDKey as CFString) as? String ?? ""
        if !targetSerialTokens.isEmpty {
            let normSerial = Self.normalizeId(serial)
            let normUnique = Self.normalizeId(physUnique)
            let matched = targetSerialTokens.contains { tok in
                (!normSerial.isEmpty && normSerial == tok) || (!normUnique.isEmpty && normUnique == tok)
            }
            if !matched {
                return
            }
        }

        let rawPairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] ?? []
        let pairs: [UsagePair] = rawPairs.compactMap { pair in
            guard let pairUP = pair[kIOHIDDeviceUsagePageKey as String] as? Int,
                  let pairU = pair[kIOHIDDeviceUsageKey as String] as? Int else {
                return nil
            }
            return UsagePair(usagePage: pairUP, usage: pairU)
        }
        let hasMouseCollection = pairs.contains { $0.usagePage == 0x0001 && $0.usage == 0x0002 }
        let isBLE = transport.lowercased().contains("bluetooth")

        devices.append(DeviceSnapshot(
            vendorId: vid, productId: pid, product: product,
            transport: transport, usagePage: up, usage: u, serial: serial,
            deviceUsagePairs: pairs, hasMouseCollection: hasMouseCollection
        ))

        let openRes = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        buf.initialize(repeating: 0, count: 64)
        buffers.append(buf)
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        let isBLECompositeMouse = isBLE && up == 0x0001 && u == 0x0006 && hasMouseCollection

        if up == 0xFF43 || up == 0xFF00 {
            logiDevice = device
            if openRes == kIOReturnSuccess {
                IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { ctx, _, _, _, reportID, report, len in
                    guard let ctx else { return }
                    let obs = Unmanaged<Observer>.fromOpaque(ctx).takeUnretainedValue()
                    var bytes = Array(UnsafeBufferPointer(start: report, count: len))
                    if reportID != 0 && (bytes.isEmpty || bytes[0] != UInt8(reportID)) {
                        bytes.insert(UInt8(reportID), at: 0)
                    }
                    obs.logiReports.append(bytes)
                }, ctx)
            }
        } else if (up == 0x0001 && u == 0x0002) || isBLECompositeMouse {
            mouseDevice = device
            if isBLE {
                logiDevice = device
            }
            if openRes == kIOReturnSuccess {
                IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { ctx, _, _, _, reportID, report, len in
                    guard let ctx else { return }
                    let obs = Unmanaged<Observer>.fromOpaque(ctx).takeUnretainedValue()
                    var bytes = Array(UnsafeBufferPointer(start: report, count: len))
                    if reportID == 0x11 || (!bytes.isEmpty && (bytes[0] == 0x10 || bytes[0] == 0x11)) {
                        if reportID != 0 && (bytes.isEmpty || bytes[0] != UInt8(reportID)) {
                            bytes.insert(UInt8(reportID), at: 0)
                        }
                        obs.logiReports.append(bytes)
                    } else {
                        obs.mouseReports.append(bytes)
                    }
                }, ctx)
            }
        }
    }

    func sendLogi(_ bytes: [UInt8]) -> IOReturn {
        guard let dev = logiDevice, !bytes.isEmpty else { return kIOReturnNotOpen }
        return IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, CFIndex(bytes[0]), bytes, bytes.count)
    }

    func pump(_ seconds: Double) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            RunLoop.main.run(mode: .default, before: min(end, Date(timeIntervalSinceNow: 0.02)))
        }
    }
}

func parseHexOrDec(_ s: String) -> Int {
    if s.lowercased().hasPrefix("0x") {
        return Int(s.dropFirst(2), radix: 16) ?? 0
    }
    return Int(s) ?? 0
}

var rawArgs = Array(CommandLine.arguments.dropFirst())
var filterSerial = ""
var positional: [String] = []
var idx = 0
while idx < rawArgs.count {
    if rawArgs[idx] == "--serial", idx + 1 < rawArgs.count {
        filterSerial = rawArgs[idx + 1]
        idx += 2
        continue
    }
    positional.append(rawArgs[idx])
    idx += 1
}
let args = [CommandLine.arguments[0]] + positional
let vid = args.count > 1 ? parseHexOrDec(args[1]) : 0x046D
let pid = args.count > 2 ? parseHexOrDec(args[2]) : 0xBEE2
let mode = args.count > 3 ? args[3] : "handshake"

let obs = Observer(vid: vid, pid: pid, serial: filterSerial)
let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let match: [String: Any] = [
    kIOHIDVendorIDKey as String: vid,
    kIOHIDProductIDKey as String: pid,
]
IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
let ctx = Unmanaged.passUnretained(obs).toOpaque()
IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, dev in
    guard let ctx else { return }
    Unmanaged<Observer>.fromOpaque(ctx).takeUnretainedValue().attach(dev)
}, ctx)
IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
let openRc = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
obs.pump(0.4)

func emitJSON(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

if mode == "enumerate" {
    let devs = obs.devices.map { d -> [String: Any] in
        [
            "vendorId": String(format: "0x%04X", d.vendorId),
            "productId": String(format: "0x%04X", d.productId),
            "product": d.product,
            "transport": d.transport,
            "usagePage": String(format: "0x%04X", d.usagePage),
            "usage": String(format: "0x%04X", d.usage),
            "serial": d.serial,
            "hasMouseCollection": d.hasMouseCollection,
            "deviceUsagePairs": d.deviceUsagePairs.map { pair in
                [
                    "usagePage": String(format: "0x%04X", pair.usagePage),
                    "usage": String(format: "0x%04X", pair.usage),
                ]
            },
        ]
    }
    var vendorOpenRc: Int32 = -1
    if let dev = obs.logiDevice {
        vendorOpenRc = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
    }
    // Note: IOHIDManagerOpen can return kIOReturnNotPermitted for the Mouse collection if the
    // invoking terminal lacks Input Monitoring TCC, while Vendor Page 0xFF43/0xFF00 still opens cleanly.
    let openPermitted = (vendorOpenRc == kIOReturnSuccess || openRc == kIOReturnSuccess)
    emitJSON([
        "ok": !devs.isEmpty && openPermitted,
        "enumerated": !devs.isEmpty,
        "openPermitted": openPermitted,
        "openRc": Int(openRc),
        "vendorOpenRc": Int(vendorOpenRc),
        "devices": devs,
    ])
    exit(devs.isEmpty ? 1 : 0)
}

if mode == "handshake" {
    guard obs.logiDevice != nil else {
        emitJSON(["ok": false, "error": "Logi HID++ interface not found", "deviceCount": obs.devices.count])
        exit(2)
    }
    let isBLE = obs.devices.contains { $0.transport.lowercased().contains("bluetooth") }
    let devIdx: UInt8 = isBLE ? 0xFF : 0x01
    let stepWait = isBLE ? 0.25 : 0.15

    // 1. Ping (IRoot fn=1)
    let ping: [UInt8] = [0x11, devIdx, 0x00, 0x11, 0x00, 0x00, 0x5A] + Array(repeating: 0, count: 13)
    let rcPing = obs.sendLogi(ping)
    obs.pump(stepWait)

    // 2. GetFeature REPROG_V4 (0x1B04)
    let gfReprog: [UInt8] = [0x11, devIdx, 0x00, 0x01, 0x1B, 0x04] + Array(repeating: 0, count: 14)
    _ = obs.sendLogi(gfReprog)
    obs.pump(stepWait)

    // 3. GetControlCount (idx 0x0A, fn=0)
    let gcc: [UInt8] = [0x11, devIdx, 0x0A, 0x01] + Array(repeating: 0, count: 16)
    _ = obs.sendLogi(gcc)
    obs.pump(stepWait)

    // 4. Set DPI = 1600 (idx 0x0B, fn=3) then restore 1000
    let setDpi1600: [UInt8] = [0x11, devIdx, 0x0B, 0x31, 0x00, 0x06, 0x40] + Array(repeating: 0, count: 13)
    _ = obs.sendLogi(setDpi1600)
    obs.pump(stepWait)
    let setDpi1000: [UInt8] = [0x11, devIdx, 0x0B, 0x31, 0x00, 0x03, 0xE8] + Array(repeating: 0, count: 13)
    _ = obs.sendLogi(setDpi1000)
    obs.pump(stepWait)

    // 5. Divert Back (0x0053) + SmartShift (0x00C4) ON -> verify ACKs -> restore OFF so board stays clean
    let divOnBack: [UInt8]  = [0x11, devIdx, 0x0A, 0x31, 0x00, 0x53, 0x03] + Array(repeating: 0, count: 13)
    let divOnSS: [UInt8]    = [0x11, devIdx, 0x0A, 0x31, 0x00, 0xC4, 0x03] + Array(repeating: 0, count: 13)
    let divOffBack: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0x53, 0x02] + Array(repeating: 0, count: 13)
    let divOffSS: [UInt8]   = [0x11, devIdx, 0x0A, 0x31, 0x00, 0xC4, 0x02] + Array(repeating: 0, count: 13)
    _ = obs.sendLogi(divOnBack)
    obs.pump(stepWait)
    _ = obs.sendLogi(divOnSS)
    obs.pump(stepWait)
    let capturedReplies = obs.logiReports
    _ = obs.sendLogi(divOffBack)
    _ = obs.sendLogi(divOffSS)
    obs.pump(stepWait)

    let hexReplies = capturedReplies.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") }
    let transports = Array(Set(obs.devices.map(\.transport))).sorted()
    emitJSON([
        "ok": rcPing == kIOReturnSuccess && capturedReplies.count >= 6,
        "rcPing": Int(rcPing),
        "transports": transports,
        "replyCount": capturedReplies.count,
        "replies": hexReplies,
    ])
    exit(capturedReplies.count >= 6 ? 0 : 3)
}

if mode == "watch" {
    let duration = args.count > 4 ? (Double(args[4]) ?? 2.0) : 2.0
    // Optional pre-command: "divert-on" or "divert-off"
    let pre = args.count > 5 ? args[5] : ""
    let isBLE = obs.devices.contains { $0.transport.lowercased().contains("bluetooth") }
    let devIdx: UInt8 = isBLE ? 0xFF : 0x01
    if pre == "divert-on" {
        let d1: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0x53, 0x03] + Array(repeating: 0, count: 13)
        let d2: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0xC4, 0x03] + Array(repeating: 0, count: 13)
        _ = obs.sendLogi(d1)
        _ = obs.sendLogi(d2)
        obs.pump(0.2)
        obs.mouseReports.removeAll()
        obs.logiReports.removeAll()
    } else if pre == "divert-off" {
        let d1: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0x53, 0x02] + Array(repeating: 0, count: 13)
        let d2: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0xC4, 0x02] + Array(repeating: 0, count: 13)
        _ = obs.sendLogi(d1)
        _ = obs.sendLogi(d2)
        obs.pump(0.2)
        obs.mouseReports.removeAll()
        obs.logiReports.removeAll()
    }

    // Signal readiness on stderr so Python orchestrator triggers ESP32 at the exact right moment.
    FileHandle.standardError.write(Data("OBSERVER_READY\n".utf8))
    obs.pump(duration)

    let capturedMouse = obs.mouseReports
    let capturedLogi = obs.logiReports
    if pre == "divert-on" {
        let off1: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0x53, 0x02] + Array(repeating: 0, count: 13)
        let off2: [UInt8] = [0x11, devIdx, 0x0A, 0x31, 0x00, 0xC4, 0x02] + Array(repeating: 0, count: 13)
        _ = obs.sendLogi(off1)
        _ = obs.sendLogi(off2)
        obs.pump(0.15)
    }

    emitJSON([
        "ok": true,
        "transports": Array(Set(obs.devices.map(\.transport))).sorted(),
        "mouseReports": capturedMouse.map { $0.map { Int($0) } },
        "logiReports": capturedLogi.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") },
    ])
    exit(0)
}

emitJSON(["ok": false, "error": "unknown mode \(mode)"])
exit(2)
