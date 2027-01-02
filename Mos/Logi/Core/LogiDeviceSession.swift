//
//  LogiDeviceSession.swift
//  Mos
//  单个 Logitech 设备的 HID++ 2.0 通信会话
//  实现 Feature Discovery, Button Divert, 事件解析
//  Created by Mos on 2026/3/16.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa
import IOKit
import IOKit.hid

struct LogiButtonStateDelta: Equatable {
    let pressed: Set<UInt16>
    let released: Set<UInt16>
}

struct LogiButtonStateTracker {
    private(set) var activeCIDs: Set<UInt16> = []

    mutating func update(activeCIDs newActiveCIDs: Set<UInt16>) -> LogiButtonStateDelta {
        let delta = LogiButtonStateDelta(
            pressed: newActiveCIDs.subtracting(activeCIDs),
            released: activeCIDs.subtracting(newActiveCIDs)
        )
        activeCIDs = newActiveCIDs
        return delta
    }

    mutating func releaseActiveCIDs(in cids: Set<UInt16>) -> Set<UInt16> {
        let released = activeCIDs.intersection(cids)
        activeCIDs.subtract(released)
        return released
    }

    mutating func releaseAll() -> Set<UInt16> {
        let released = activeCIDs
        activeCIDs.removeAll()
        return released
    }
}

class LogiDeviceSession {

    // MARK: - Public
    let sessionID = UUID()
    let hidDevice: IOHIDDevice?
    let deviceInfo: InputDevice
    let usagePage: Int
    let usage: Int
    let hasMouseCollection: Bool
    let transport: String

    // MARK: - Connection Mode
    /// 连接模式: 决定传输格式、device index 策略、divert flags
    enum ConnectionMode {
        /// BLE 直连: long report + ID in payload, devIdx=0xFF, divert flags=0x03
        case bleDirect
        /// USB Receiver (Unifying/Bolt): vendor-specific interface, devIdx=slot(0x01~0x06)
        /// TODO: 需要实现槽位发现 (HID++ 1.0 枚举配对设备)
        case receiver
        /// 未知/不支持
        case unsupported
    }

    private(set) var connectionMode: ConnectionMode = .unsupported

    /// 多设备热插拔: 收到某 slot 的 0x41 该做什么.
    enum ReceiverSlotConnectionAction: Equatable {
        case ignore
        case takeover(UInt8)  // 起该 slot 一次 discovery+divert
        case release(UInt8)   // 释放该 slot 按键状态 + 标记未 init
    }

    /// 接收器模式下, 一个 peripheral(设备)报文应路由到哪个 slot 的状态.
    /// - processCurrent: report[1] 就是当前路由 slot(deviceIndex), 按现状处理
    /// - processScoped(slot): report[1] 是另一个已接管 slot, 临时把路由游标切到它再处理
    /// - drop: 未知 / 未接管 slot, 丢弃(旧 stale-peripheral 过滤语义)
    enum ReceiverReportRoute: Equatable {
        case processCurrent
        case processScoped(UInt8)
        case drop
    }

    // MARK: - HID++ State
    /// 当前路由游标: 出站 report[1] 与 per-slot 计算属性都用它.
    /// 稳态时 = 巡检游标(用户在看哪个 slot); discovery sweep 中 = 正在发现的 slot;
    /// 处理入站 peripheral 报文时临时 = report[1](见 handleInputReport 的 scoped 路由).
    private var deviceIndex: UInt8 = 0x01
    private var isBLE: Bool = false
    private var deviceOpened: Bool = false

    // MARK: - Receiver Multi-Device Takeover State
    /// 已完成 discovery+divert、常驻接管其按键的 slot 集. 入站 peripheral 报文按 report[1]
    /// 命中此集合时被 scoped 路由到对应 slot 处理, 而非旧的"非当前 target 一律 drop".
    private var receiverManagedSlots: Set<UInt8> = []
    /// 已通过 discovery 明确判定为非鼠标 (无 Left/Right) 而排除接管的 slot 集;
    /// 防止多槽位 applyUsage 反复重新调度 discovery 形成乒乓循环. slot 断开重连或 teardown 时清除.
    private var receiverExcludedSlots: Set<UInt8> = []
    /// 启动接管 sweep 的待发现队列(§3.1 串行: 一次只发现一个 slot).
    private var pendingDivertSlots: [UInt8] = []
    /// sweep 结束后路由游标停靠的巡检 slot(prefer-mouse 选定, 最后发现, 负责可选功能探测).
    private var receiverInspectionSlot: UInt8? = nil
    /// 接管 sweep 是否进行中. 区分"sweep 驱动的逐 slot 发现"与手动 rediscover: 前者完成后
    /// 推进队列, 后者按原逻辑(仅巡检 slot 探测可选功能). 也用于抑制 sweep 中的 0x41 抢占 retarget.
    private var receiverSweepActive: Bool = false
    /// 热插拔 takeover 去抖: 用户疯狂快切时, 0x41 连接不立即接管, 等该 slot 稳定在线
    /// receiverTakeoverDebounceDelay 后才 discovery+divert; 窗口内又断开就取消. 一次性(每事件重置),
    /// 非周期轮询, 不违红线(§2). 按 slot 各自去抖.
    private var receiverTakeoverDebounce: [UInt8: DispatchWorkItem] = [:]
    private static let receiverTakeoverDebounceDelay: TimeInterval = 0.4
    /// 已探测过可选功能的 slot: 面板巡检切换时每 slot 只探一次, 避免每次切都重探(拖慢/撞在飞探测).
    /// slot 重新发现(sweep / setTargetSlot)时清除, 以便重探.
    private var receiverOptionalProbedSlots: Set<UInt8> = []

    // MARK: - Receiver Enumeration State
    private(set) var receiverPairedDevices: [ReceiverPairedDevice] = []
    private var pendingSlotPings: Set<UInt8> = []
    private var receiverEnumPhase: Int = 0  // 0=idle, 1=pinging, 2=querying info
    /// 启动枚举后, 巡检游标默认选择推迟到 device-info 到齐/超时再做一次 (prefer-mouse, 不锁最低号).
    private var pendingInitialTargetSelection: Bool = false
    private var pendingDeviceInfoSlots: Set<UInt8> = []
    private static let initialTargetSelectionTimeout: TimeInterval = 1.5

    // MARK: - Report Buffer
    private var reportBufferPtr: UnsafeMutablePointer<UInt8>?
    private static let reportBufferSize = 64

    // MARK: - Async Discovery (strictly serialized FIFO; IRoot.getFeature responses do not echo featureId)
    private struct PendingDiscoveryRequest {
        let featureId: UInt16
        var callbacks: [(UInt8?) -> Void]
    }
    private var activeDiscovery: PendingDiscoveryRequest?
    private var queuedDiscoveries: [PendingDiscoveryRequest] = []
    private var isCompletingDiscovery: Bool = false
    private var hasPendingDiscovery: Bool {
        activeDiscovery != nil || !queuedDiscoveries.isEmpty
    }
    private var discoveryTimer: Timer?
    private static let discoveryTimeout: TimeInterval = 5.0
    private var pendingCacheValidation: UInt8? = nil  // 等待 ping 响应验证缓存

    #if DEBUG
    struct DebugDPIProbeResult {
        let supported: Bool
        let currentDPI: UInt16
        let steps: [UInt16]
        let stepSize: UInt16
    }
    struct DebugSmartShiftProbeResult {
        let supported: Bool
        let enhanced: Bool
        let mode: UInt8   // 1 = freewheel, 2 = ratchet, 0 = unknown
    }
    private var pendingDebugDPIListProbe: (featureIndex: UInt8, completion: (DebugDPIProbeResult) -> Void)?
    private var pendingDebugDPIReadProbe: (featureIndex: UInt8, completion: (DebugDPIProbeResult) -> Void)?
    private var pendingDebugDPISetProbe: (featureIndex: UInt8, targetDPI: UInt16, completion: (Bool) -> Void)?
    private var debugDPIProbeTimer: Timer?
    private var pendingDebugSmartShiftReadProbe: (featureIndex: UInt8, enhanced: Bool, completion: (DebugSmartShiftProbeResult) -> Void)?
    private var pendingDebugSmartShiftSetProbe: (featureIndex: UInt8, enhanced: Bool, targetMode: UInt8, completion: (Bool) -> Void)?
    private var debugSmartShiftProbeTimer: Timer?
    #endif

    // MARK: - Query Timeouts (防止 Bolt receiver 上 HID++ 响应丢包 / 错误导致 query 链路卡死)
    private var controlInfoQueryTimer: Timer?
    private var reportingQueryTimer: Timer?
    private static let reprogQueryTimeout: TimeInterval = 1.0
    private static let bleControlInfoRetryLimit = 1

    // MARK: - Per-Slot State (按 slot 拆分, 支持接收器多设备并行接管)
    // 接收器一个 HID++ 接口转发 6 个 slot 的设备 (report[1]=deviceIndex 区分). 每个 slot
    // 是一台独立设备, feature/divert/reprog 发现进度各自独立. deviceIndex 作为"当前巡检游标",
    // 下列计算属性透明路由到该游标 slot 的状态; BLE 直连用 0xFF slot, 单目标语义与拆分前一致.
    struct PerSlotState {
        var featureIndex: [UInt16: UInt8] = [:]
        var divertedCIDs: Set<UInt16> = []
        var discoveredControls: [ControlInfo] = []
        var reprogInitComplete: Bool = false  // init 完成后, function 0 = button event 而非 GetControlCount
        var reprogControlCount: Int = 0
        var reprogQueryIndex: Int = 0
        var reportingQueryIndex: Int = 0      // GetControlReporting 逐按键查询进度
        var controlInfoRetryCounts: [Int: Int] = [:]
        var lastApplied: Set<UInt16> = []     // divert 对账缓存: 上次下发的 divert 目标集
        // 按键按下/抬起状态跟踪: 必须按 slot 独立, 否则同型号两只鼠标 (CID 相同) 的
        // 交错报文会互相污染 press/release delta.
        var buttonStateTracker = LogiButtonStateTracker()
        enum PendingSmartShiftToggle {
            case legacy(featureIndex: UInt8)    // 0x2110: fn0 get -> fn1 set [mode]
            case enhanced(featureIndex: UInt8)  // 0x2111: fn1 get -> fn2 set [mode, 0, 0]
        }
        // Logi 硬件动作异步状态与 DPI 档位缓存: 按 slot 隔离, 避免接收器两只鼠标互相覆写
        var pendingSmartShiftToggle: PendingSmartShiftToggle? = nil
        var pendingDPICycle: (featureIndex: UInt8, direction: Direction)? = nil
        var pendingDPIListQuery: (featureIndex: UInt8, direction: Direction)? = nil
        var currentDPI: UInt16 = 0
        var dpiSteps: [UInt16] = []
        var dpiStepSize: UInt16 = 0
        var pendingHiResScrollToggle = false
        var pendingScrollInvertToggle = false
        var pendingThumbWheelToggle = false
        var pendingPointerSpeedCycle = false
    }

    private var slotStates: [UInt8: PerSlotState] = [:]

    private var buttonStateTracker: LogiButtonStateTracker {
        get { slotStates[deviceIndex]?.buttonStateTracker ?? LogiButtonStateTracker() }
        set { slotStates[deviceIndex, default: PerSlotState()].buttonStateTracker = newValue }
    }

    private var featureIndex: [UInt16: UInt8] {
        get { slotStates[deviceIndex]?.featureIndex ?? [:] }
        set { slotStates[deviceIndex, default: PerSlotState()].featureIndex = newValue }
    }
    private var divertedCIDs: Set<UInt16> {
        get { slotStates[deviceIndex]?.divertedCIDs ?? [] }
        set { slotStates[deviceIndex, default: PerSlotState()].divertedCIDs = newValue }
    }
    private var discoveredControls: [ControlInfo] {
        get { slotStates[deviceIndex]?.discoveredControls ?? [] }
        set { slotStates[deviceIndex, default: PerSlotState()].discoveredControls = newValue }
    }
    private var reprogInitComplete: Bool {
        get { slotStates[deviceIndex]?.reprogInitComplete ?? false }
        set { slotStates[deviceIndex, default: PerSlotState()].reprogInitComplete = newValue }
    }
    private var reprogControlCount: Int {
        get { slotStates[deviceIndex]?.reprogControlCount ?? 0 }
        set { slotStates[deviceIndex, default: PerSlotState()].reprogControlCount = newValue }
    }
    private var reprogQueryIndex: Int {
        get { slotStates[deviceIndex]?.reprogQueryIndex ?? 0 }
        set { slotStates[deviceIndex, default: PerSlotState()].reprogQueryIndex = newValue }
    }
    private var reportingQueryIndex: Int {
        get { slotStates[deviceIndex]?.reportingQueryIndex ?? 0 }
        set { slotStates[deviceIndex, default: PerSlotState()].reportingQueryIndex = newValue }
    }
    private var controlInfoRetryCounts: [Int: Int] {
        get { slotStates[deviceIndex]?.controlInfoRetryCounts ?? [:] }
        set { slotStates[deviceIndex, default: PerSlotState()].controlInfoRetryCounts = newValue }
    }

    /// 握手终态: receiver 枚举完成 / direct 设备 discovery 走到终点(成功或失败).
    /// sidebar 圆点据此判定 Ready vs Initializing; 与 reprogInitComplete 不同 —— 后者不覆盖
    /// "REPROG 不可用"/"GetControlCount=0" 等 discovery 失败分支.
    private var handshakeComplete: Bool = false

    /// 当前是否正在进行 discovery 握手 (setTargetSlot/rediscoverFeatures 触发, 完成/失败后清零).
    /// UI 据此显示 spinner; 和 handshakeComplete 不同 —— 前者表达"飞行中", 后者表达"终态达成".
    private var discoveryInFlight: Bool = false

    struct ControlInfo {
        let cid: UInt16
        let taskId: UInt16
        let flags: UInt16
        let isDivertable: Bool
        // GetControlReporting 查询结果
        var reportingFlags: UInt8 = 0   // bit0=tmpDivert, bit1=persistDivert, bit2=tmpRemap, bit3=persistRemap
        var targetCID: UInt16 = 0       // remap 目标 CID (0 = 自映射)
        var reportingQueried: Bool = false
    }

    struct QueriedControlState {
        let cid: UInt16
        let reportingFlags: UInt8
        let reportingQueried: Bool
    }

    enum ReprogInitFunction0Route: Equatable {
        case divertedButtonEvent
        case getControlCountResponse
        case ignored
    }

    // MARK: - Receiver Paired Device Info
    struct ReceiverPairedDevice {
        let slot: UInt8              // 1-6
        var isConnected: Bool = false
        var protocolMajor: UInt8 = 0
        var protocolMinor: UInt8 = 0
        var wirelessPID: UInt16 = 0
        var deviceType: UInt8 = 0              // register 0xB5 枚举 (部分接收器不返回)
        var hidppDeviceType: UInt8? = nil      // feature 0x0005 getDeviceType 枚举 (权威, 与上面不同)
        var name: String = ""
        var lastError: String? = nil

        var protocolVersion: String {
            guard isConnected else { return "--" }
            return "\(protocolMajor).\(protocolMinor)"
        }

        var deviceTypeName: String {
            switch deviceType {
            case 0x01: return "Keyboard"
            case 0x02: return "Mouse"
            case 0x03: return "Numpad"
            case 0x04: return "Presenter"
            case 0x08: return "Trackball"
            case 0x09: return "Touchpad"
            default: return deviceType == 0 ? "--" : "0x\(String(format: "%02X", deviceType))"
            }
        }

        /// feature 0x0005 getDeviceType 的类型名 (权威). 原始字节一并显示便于核对枚举映射.
        var hidppDeviceTypeName: String? {
            guard let t = hidppDeviceType else { return nil }
            let name: String
            switch t {
            case 0x00: name = "Keyboard"
            case 0x01: name = "Remote Control"
            case 0x02: name = "Numpad"
            case 0x03: name = "Mouse"
            case 0x04: name = "Touchpad"
            case 0x05: name = "Trackball"
            case 0x06: name = "Presenter"
            case 0x07: name = "Receiver"
            case 0x08: name = "Headset"
            case 0x09: name = "Webcam"
            case 0x0A: name = "Steering Wheel"
            case 0x0B: name = "Joystick"
            case 0x0C: name = "Gamepad"
            case 0x0D: name = "Dock"
            case 0x0E: name = "Speaker"
            case 0x0F: name = "Microphone"
            case 0x10: name = "Illumination Light"
            case 0x11: name = "Programmable Controller"
            case 0x12: name = "Car Sim Pedals"
            case 0x13: name = "Adapter"
            default: name = "Unknown"
            }
            return String(format: "%@ (0x%02X)", name, t)
        }
    }

    // MARK: - Feature Index Cache (按 PID 缓存, 减少重连 discovery 延迟)
    private static let featureCacheKey = "logitechFeatureCache"

    #if DEBUG
    internal static var featureCacheKeyForTests: String { return featureCacheKey }
    #endif

    /// Validates HID++ 2.0 feature index bijection: index 0 is reserved for IRoot, and every
    /// non-zero feature index maps to at most one feature ID. Returns nil on corrupted maps
    /// (e.g. duplicate indices caused by legacy concurrent discovery races) so callers purge and rediscover.
    private static func sanitizeFeatureIndexMap(_ map: [UInt16: UInt8]) -> [UInt16: UInt8]? {
        var seenIndices: Set<UInt8> = []
        for (_, idx) in map {
            guard idx != 0 else { return nil }
            guard seenIndices.insert(idx).inserted else { return nil }
        }
        return map
    }

    #if DEBUG
    internal static func sanitizeFeatureIndexMapForTests(_ map: [UInt16: UInt8]) -> [UInt16: UInt8]? {
        return sanitizeFeatureIndexMap(map)
    }
    #endif

    private static func loadCachedFeatureIndex(for productId: UInt16) -> [UInt16: UInt8]? {
        guard let data = UserDefaults.standard.data(forKey: featureCacheKey),
              var cache = try? JSONDecoder().decode([UInt16: [UInt16: UInt8]].self, from: data),
              let raw = cache[productId] else { return nil }
        if let clean = sanitizeFeatureIndexMap(raw) {
            return clean
        }
        // Auto-heal corrupted cache entry so future sessions rediscover cleanly.
        cache.removeValue(forKey: productId)
        if let updated = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(updated, forKey: featureCacheKey)
        }
        LogiDebugPanel.log("[LogitechHID] Discarded corrupted feature cache for PID 0x\(String(format: "%04X", productId)) (duplicate or zero feature index)")
        return nil
    }

    private static func saveCachedFeatureIndex(for productId: UInt16, featureMap: [UInt16: UInt8]) {
        guard let cleanMap = sanitizeFeatureIndexMap(featureMap) else { return }
        var cache: [UInt16: [UInt16: UInt8]] = [:]
        if let data = UserDefaults.standard.data(forKey: featureCacheKey),
           let existing = try? JSONDecoder().decode([UInt16: [UInt16: UInt8]].self, from: data) {
            cache = existing
        }
        cache[productId] = cleanMap
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: featureCacheKey)
        }
    }

    /// Records a live IRoot.getFeature discovery result while preserving 1-to-1 bijection
    /// (evicting any stale feature ID that previously held the same index).
    private func recordDiscoveredFeature(_ featureId: UInt16, at index: UInt8, persistCache: Bool) {
        guard index != 0 else { return }
        var updated = featureIndex
        for (existingId, existingIdx) in updated where existingIdx == index && existingId != featureId {
            updated.removeValue(forKey: existingId)
        }
        updated[featureId] = index
        featureIndex = updated
        // Receiver USB PIDs (e.g. 0xC548) host multiple heterogeneous paired devices across slots 1..6
        // and never read from PID cache; persist only for direct-connected devices.
        if persistCache && connectionMode != .receiver {
            Self.saveCachedFeatureIndex(for: deviceInfo.productId, featureMap: updated)
        }
    }

    // MARK: - HID++ Constants
    private static let featureIRoot: UInt16 = 0x0000
    private static let featureReprogV4: UInt16 = 0x1B04
    private static let featureSmartShift: UInt16 = 0x2110
    private static let featureAdjustableDPI: UInt16 = 0x2201
    private static let featureHiResWheel: UInt16 = 0x2121
    private static let featureThumbWheel: UInt16 = 0x2150
    private static let featurePointerSpeed: UInt16 = 0x2205
    /// Haptic feedback (MX Master 4 等). internal: Debug 面板需要引用同一常量.
    static let featureHaptic: UInt16 = 0x19B0
    /// SmartShift v2 / enhanced: 提供可调 ratchet torque (即 Logi Options+ 的 Scroll force 齿感力度).
    /// internal: Debug 面板需要引用同一常量.
    static let featureSmartShiftEnhanced: UInt16 = 0x2111
    /// Force Sensing Button (MX Master 4 压感按钮): 调节按压激活阈值. internal: Debug 面板需引用.
    static let featureForceSensing: UInt16 = 0x19C0
    /// DeviceNameType (0x0005): fn2 getDeviceType 返回权威设备类型枚举. 用于接收器 slot 显示类型
    /// (register 0xB5 在部分接收器失败时的替代). 注: 0x0005 的类型枚举与 register 0xB5 不同.
    static let featureDeviceNameType: UInt16 = 0x0005
    private static let hidppShortReportId: UInt8 = 0x10
    private static let hidppLongReportId: UInt8 = 0x11
    private static let hidppErrorFeatureIdx: UInt8 = 0xFF

    // HID++ 1.0 sub-IDs (receiver register access)
    private static let hidpp10GetRegister: UInt8 = 0x81
    private static let hidpp10GetLongRegister: UInt8 = 0x83
    private static let hidpp10ErrorMsg: UInt8 = 0x8F
    private static let hidpp10DeviceConnection: UInt8 = 0x41

    // Receiver registers
    private static let receiverPairingInfo: UInt8 = 0xB5
    private static let pairingInfoDeviceInfo: UInt8 = 0x20
    private static let pairingInfoDeviceName: UInt8 = 0x40

    // Receiver device types (register 0xB5 report[10])
    static let receiverDeviceTypeMouse: UInt8 = 0x02

    private struct ReportingResponse {
        let cid: UInt16
        let reportingFlags: UInt8
        let targetCID: UInt16
    }

    private struct SetControlReportingAck {
        let cid: UInt16
        let flagsByte: UInt8
        let targetCID: UInt16

        var updatesTemporaryDivert: Bool { (flagsByte & 0x02) != 0 }
        var temporaryDivertEnabled: Bool { (flagsByte & 0x01) != 0 }
    }

    private struct SlotControlKey: Hashable {
        let slot: UInt8
        let cid: UInt16
    }

    private struct PendingSetControlReportingAck {
        let flagsByte: UInt8
        let targetCID: UInt16
        let expiresAt: Date
    }

    private struct PendingControlReportingQuery {
        let sentAt: Date
        let expiresAt: Date
    }

    private static let pendingSetControlReportingAckTTL: TimeInterval = 2.0
    private static let controlReportingQueryTTL: TimeInterval = 2.0
    private static let divertReassertionDelay: TimeInterval = 0.05

    // MARK: - Init

    init(hidDevice: IOHIDDevice) {
        self.hidDevice = hidDevice
        self.usagePage = IOHIDDeviceGetProperty(hidDevice, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        self.usage = IOHIDDeviceGetProperty(hidDevice, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        self.hasMouseCollection = LogiSessionManager.hasMouseCollection(
            IOHIDDeviceGetProperty(hidDevice, kIOHIDDeviceUsagePairsKey as CFString)
        )
        self.transport = IOHIDDeviceGetProperty(hidDevice, kIOHIDTransportKey as CFString) as? String ?? ""
        self.deviceInfo = InputDevice(
            vendorId: UInt16(IOHIDDeviceGetProperty(hidDevice, kIOHIDVendorIDKey as CFString) as? Int ?? 0),
            productId: UInt16(IOHIDDeviceGetProperty(hidDevice, kIOHIDProductIDKey as CFString) as? Int ?? 0),
            name: IOHIDDeviceGetProperty(hidDevice, kIOHIDProductKey as CFString) as? String ?? "Unknown"
        )
    }

    deinit {
        releaseHIDResources()
    }

    private func releaseHIDResources() {
        if let hidDevice {
            if let ptr = reportBufferPtr {
                IOHIDDeviceRegisterInputReportCallback(hidDevice, ptr, 0, nil, nil)
            }
            if deviceOpened {
                IOHIDDeviceClose(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone))
                deviceOpened = false
            }
        }
        if let ptr = reportBufferPtr {
            ptr.deallocate()
            reportBufferPtr = nil
        }
    }

    #if DEBUG
    internal var testingReportSink: (([UInt8]) -> Void)?
    internal var testingSendRequestShouldSucceed: Bool = true
    internal var testingHasReportBuffer: Bool { reportBufferPtr != nil }

    internal func testingAllocateReportBufferForTeardown() {
        guard reportBufferPtr == nil else { return }
        let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.reportBufferSize)
        ptr.initialize(repeating: 0, count: Self.reportBufferSize)
        reportBufferPtr = ptr
    }

    internal init(
        testingDeviceInfo: InputDevice,
        connectionMode: ConnectionMode,
        usagePage: Int = 0xFF00,
        usage: Int = 0x0000,
        hasMouseCollection: Bool = false,
        transport: String = "USB",
        initialSlot: UInt8 = 0x01
    ) {
        self.hidDevice = nil
        self.deviceInfo = testingDeviceInfo
        self.usagePage = usagePage
        self.usage = usage
        self.hasMouseCollection = hasMouseCollection
        self.transport = transport
        self.connectionMode = connectionMode
        self.isBLE = (connectionMode == .bleDirect)
        self.deviceIndex = initialSlot
    }
    #endif

    /// 是否为 HID++ 候选接口
    var isHIDPPCandidate: Bool {
        return Self.isHIDPPCandidate(
            isBLE: isBLE, usagePage: usagePage, usage: usage, hasMouseCollection: hasMouseCollection
        )
    }

    static func isHIDPPCandidate(isBLE: Bool, usagePage: Int, usage: Int, hasMouseCollection: Bool) -> Bool {
        // USB: 只有 vendor-specific usage page 支持 HID++
        if !isBLE {
            return usagePage == 0xFF00 || usagePage == 0xFF43 || usagePage == 0xFFC0
        }
        // BLE: HID++ 复用标准 mouse interface. M720 等设备 PrimaryUsage 是 Keyboard,
        // 但同一接口的 DeviceUsagePairs 含 Mouse collection.
        if usagePage == 0x0001 && usage == 0x0002 { return true }
        return usagePage == 0x0001 && usage == 0x0006 && hasMouseCollection
    }

    /// CID set last passed to setControlReporting. Diffed against next applyUsage's
    /// projection so we only emit setControlReporting for state changes.
    /// 按 slot 拆分 (存 PerSlotState), 计算属性路由到当前巡检游标 slot.
    internal var lastApplied: Set<UInt16> {
        get { slotStates[deviceIndex]?.lastApplied ?? [] }
        set { slotStates[deviceIndex, default: PerSlotState()].lastApplied = newValue }
    }
    private static let maxPendingAcksPerSlotControl = 8
    private var pendingSetControlReportingAcks: [SlotControlKey: [PendingSetControlReportingAck]] = [:]
    private var divertReassertionWorkItems: [UInt8: DispatchWorkItem] = [:]
    private var primaryUndivertRetryWorkItems: [SlotControlKey: DispatchWorkItem] = [:]
    private let bleStandardButtonUndivertPlanner = LogiBLEStandardButtonUndivertPlanner()
    private var bleStandardUndivertGuardWorkItem: DispatchWorkItem?
    private var bleStandardUndivertGuardGeneration = 0
    private var bleStandardUndivertGuardTargets: Set<UInt16> = []
    private var pendingBLEUndivertGuardQueries: [UInt16: PendingControlReportingQuery] = [:]

    struct RecordingDivertPlan: Equatable {
        let desired: Set<UInt16>
        let toDivert: Set<UInt16>
        let toUndivert: Set<UInt16>
    }

    private func primeFromRegistry() {
        LogiCenter.shared.registry.primeSession(self)
    }

    private func withScopedSlot<T>(_ slot: UInt8, _ body: () -> T) -> T {
        let saved = deviceIndex
        deviceIndex = slot
        defer { deviceIndex = saved }
        return body()
    }

    private var managedSlotsForUsageProjection: [UInt8] {
        guard connectionMode == .receiver else {
            return [deviceIndex]
        }
        var candidates = receiverManagedSlots
        candidates.insert(deviceIndex)
        return candidates
            .filter { slotStates[$0]?.reprogInitComplete == true }
            .sorted()
    }

    private func pairedInputDevice(forSlot slot: UInt8) -> InputDevice? {
        guard connectionMode == .receiver,
              let paired = receiverPairedDevices.first(where: { $0.slot == slot }),
              paired.wirelessPID != 0 else {
            return nil
        }
        let name = paired.name.isEmpty ? deviceInfo.name : paired.name
        return InputDevice(vendorId: deviceInfo.vendorId, productId: paired.wirelessPID, name: name)
    }

    private func effectiveInputDevice(forSlot slot: UInt8) -> InputDevice {
        return pairedInputDevice(forSlot: slot) ?? deviceInfo
    }

    internal func applyUsage(_ aggregateMosCodes: Set<UInt16>) {
        applyUsage { _, _ in aggregateMosCodes }
    }

    internal func applyUsage(
        resolveForDevice: (InputDevice?, InputDevice?) -> Set<UInt16>
    ) {
        #if DEBUG
        precondition(Thread.isMainThread, "applyUsage main-thread-only")
        #endif
        guard !LogiCenter.shared.isRecording else {
            #if DEBUG
            LogiTrace.log("[Session] applyUsage deferred: recording in progress", device: deviceInfo.name)
            #endif
            return
        }
        // P1-2: 空配置启动后新增绑定时, 为已在线但尚未完成 discovery 的接收器候选槽位补发接管
        if connectionMode == .receiver {
            for paired in receiverPairedDevices where paired.isConnected {
                guard !Self.receiverNonDivertDeviceTypes.contains(paired.deviceType),
                      !receiverManagedSlots.contains(paired.slot),
                      !receiverExcludedSlots.contains(paired.slot),
                      slotStates[paired.slot]?.reprogInitComplete != true else {
                    continue
                }
                let needed = resolveForDevice(effectiveInputDevice(forSlot: paired.slot), deviceInfo)
                if !needed.isEmpty {
                    handleReceiverSlotTakeover(slot: paired.slot)
                }
            }
        }
        let targetSlots = managedSlotsForUsageProjection
        guard !targetSlots.isEmpty else {
            #if DEBUG
            LogiTrace.log("[Session] applyUsage skipped: no ready slots (reprogInitComplete=false)", device: deviceInfo.name)
            #endif
            return
        }
        for slot in targetSlots {
            let codes = resolveForDevice(effectiveInputDevice(forSlot: slot), deviceInfo)
            withScopedSlot(slot) {
                applyUsageToCurrentSlot(codes)
            }
        }
    }

    private func applyUsageToCurrentSlot(_ aggregateMosCodes: Set<UInt16>) {
        #if DEBUG
        LogiTrace.log(
            "[Session] applyUsage slot=\(deviceIndex) device=\(deviceInfo.name) mode=\(connectionMode) connected=\(currentReceiverTargetIsConnected) reprogInit=\(reprogInitComplete) aggregate=\(LogiTrace.codes(aggregateMosCodes)) lastApplied=\(LogiTrace.cids(lastApplied)) diverted=\(LogiTrace.cids(divertedCIDs))",
            device: deviceInfo.name
        )
        #endif
        // Mid-discovery guard: isHIDPPCandidate is a static vendor/product check and is true
        // throughout discovery. If a setUsage fires before divertBoundControls runs, applyUsage
        // would diff against partial discoveredControls. The post-discovery prime catches up.
        guard reprogInitComplete else {
            #if DEBUG
            LogiTrace.log("[Session] applyUsage skipped: reprogInitComplete=false", device: deviceInfo.name)
            #endif
            return
        }
        guard let reprogIdx = featureIndex[Self.featureReprogV4] else {
            #if DEBUG
            LogiTrace.log("[Session] applyUsage skipped: REPROG feature missing", device: deviceInfo.name)
            #endif
            return
        }
        guard currentReceiverTargetIsConnected else {
            #if DEBUG
            LogiTrace.log("[Session] applyUsage skipped: receiver target disconnected", device: deviceInfo.name)
            #endif
            return
        }
        // Project MosCodes -> CIDs, drop unmapped, intersect with divertable CIDs.
        let divertable = Set(discoveredControls.filter { $0.isDivertable }.map { $0.cid })
        let policy = LogiButtonDeliveryPolicy.default
        let transport = LogiTransportIdentity(connectionMode)
        #if DEBUG
        let projection = aggregateMosCodes.sorted().map { code -> String in
            let cid = LogiCIDDirectory.toCID(code) ?? LogiCIDDirectory.cid(forNativeMouseButton: code)
            let cidLabel = cid.map { String(format: "0x%04X", $0) } ?? "nil"
            let mode = cid.map { LogiSessionManager.shared.deliveryMode(for: self.ownershipKey(forCID: $0)).debugLabel } ?? "none"
            let route = cid.map { policy.shouldUseHIDPPDelivery(transport: transport, cid: $0, phase: .normal) ? "hidpp" : "native" } ?? "none"
            let isDivertable = cid.map { divertable.contains($0) } ?? false
            return "\(code)->\(cidLabel) divertable=\(isDivertable) deliveryMode=\(mode) route=\(route)"
        }.joined(separator: " | ")
        LogiTrace.log("[Session] applyUsage projection \(projection)", device: deviceInfo.name)
        #endif
        let targetCIDs = Self.targetCIDsForUsage(
            aggregateMosCodes: aggregateMosCodes,
            divertableCIDs: divertable,
            transport: transport,
            phase: .normal,
            policy: policy
        ) { cid in
            LogiSessionManager.shared.deliveryMode(for: self.ownershipKey(forCID: cid))
        }
        let nativeFirstCIDs = Self.nativeFirstCIDsForUsage(
            aggregateMosCodes: aggregateMosCodes,
            divertableCIDs: divertable,
            transport: transport,
            phase: .normal,
            policy: policy
        )
        let toDivert = targetCIDs.subtracting(self.lastApplied)
        let toUndivert = self.lastApplied.subtracting(targetCIDs).union(nativeFirstCIDs)
        #if DEBUG
        LogiTrace.log(
            "[Session] applyUsage slot=\(deviceIndex) target=\(LogiTrace.cids(targetCIDs)) nativeFirst=\(LogiTrace.cids(nativeFirstCIDs)) toDivert=\(LogiTrace.cids(toDivert)) toUndivert=\(LogiTrace.cids(toUndivert))",
            device: deviceInfo.name
        )
        #endif
        releaseActiveButtonState(for: toUndivert, reason: "usage removed", cancelReason: .cancelConfigChange)
        var effectiveApplied = targetCIDs
        for cid in toDivert.sorted() {
            if !setControlReporting(featureIndex: reprogIdx, cid: cid, divert: true) {
                effectiveApplied.remove(cid)
            }
        }
        for cid in toUndivert.sorted() {
            if !setControlReporting(featureIndex: reprogIdx, cid: cid, divert: false) {
                // P0-6: OFF 发送失败时保留在 effectiveApplied, 避免后续对账/teardown 误以为已恢复原生行为
                effectiveApplied.insert(cid)
            }
        }
        self.lastApplied = effectiveApplied
        scheduleBLEStandardUndivertGuard(for: nativeFirstCIDs)
    }

    private static func targetCIDsForUsage(
        aggregateMosCodes: Set<UInt16>,
        divertableCIDs: Set<UInt16>,
        transport: LogiTransportIdentity,
        phase: LogiButtonDeliveryPhase,
        policy: LogiButtonDeliveryPolicy,
        deliveryModeForCID: (UInt16) -> LogiButtonDeliveryMode
    ) -> Set<UInt16> {
        return aggregateMosCodes.reduce(into: Set<UInt16>()) { acc, code in
            guard let cid = LogiCIDDirectory.toCID(code),
                  divertableCIDs.contains(cid),
                  !(phase == .normal && LogiCIDDirectory.primaryMouseButtonCIDs.contains(cid)),
                  shouldUseHIDPPDelivery(mode: deliveryModeForCID(cid)),
                  policy.shouldUseHIDPPDelivery(transport: transport, cid: cid, phase: phase) else {
                return
            }
            acc.insert(cid)
        }
    }

    private static func nativeFirstCIDsForUsage(
        aggregateMosCodes: Set<UInt16>,
        divertableCIDs: Set<UInt16>,
        transport: LogiTransportIdentity,
        phase: LogiButtonDeliveryPhase,
        policy: LogiButtonDeliveryPolicy
    ) -> Set<UInt16> {
        return aggregateMosCodes.reduce(into: Set<UInt16>()) { acc, code in
            guard let cid = LogiCIDDirectory.toCID(code) ?? LogiCIDDirectory.cid(forNativeMouseButton: code),
                  divertableCIDs.contains(cid),
                  !policy.shouldUseHIDPPDelivery(transport: transport, cid: cid, phase: phase) else {
                return
            }
            acc.insert(cid)
        }
    }

    private static func shouldUseHIDPPDelivery(mode: LogiButtonDeliveryMode) -> Bool {
        switch mode {
        case .hidpp:
            return true
        case .contended:
            return false
        }
    }

    private static func recordingDivertPlan(
        divertableCIDs: Set<UInt16>,
        includingPrimaryButtons: Bool,
        lastApplied: Set<UInt16>,
        transport: LogiTransportIdentity,
        policy: LogiButtonDeliveryPolicy
    ) -> RecordingDivertPlan {
        let candidates = includingPrimaryButtons ? divertableCIDs : divertableCIDs.subtracting(LogiCIDDirectory.primaryMouseButtonCIDs)
        let desired = candidates.filter { cid in
            policy.shouldUseHIDPPDelivery(
                transport: transport,
                cid: cid,
                phase: .recording
            )
        }
        let nativeFirst = candidates.filter { cid in
            !policy.shouldUseHIDPPDelivery(
                transport: transport,
                cid: cid,
                phase: .recording
            )
        }
        return RecordingDivertPlan(
            desired: desired,
            toDivert: desired.subtracting(lastApplied),
            toUndivert: lastApplied.subtracting(desired).union(nativeFirst)
        )
    }

    private func scheduleBLEStandardUndivertGuard(for nativeFirstCIDs: Set<UInt16>) {
        let policy = LogiButtonDeliveryPolicy.default
        guard policy.standardButtonUndivertGuardEnabled else {
            #if DEBUG
            LogiTrace.log("[StandardButtonGuard] skipped: disabled by policy", device: deviceInfo.name)
            #endif
            cancelBLEStandardUndivertGuard()
            return
        }
        guard connectionMode == .bleDirect,
              currentReceiverTargetIsConnected else {
            #if DEBUG
            LogiTrace.log("[StandardButtonGuard] skipped mode=\(connectionMode) connected=\(currentReceiverTargetIsConnected)", device: deviceInfo.name)
            #endif
            cancelBLEStandardUndivertGuard()
            return
        }

        let activeTargets = nativeFirstCIDs.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0) != nil }
        #if DEBUG
        LogiTrace.log("[StandardButtonGuard] planning target=\(LogiTrace.cids(nativeFirstCIDs)) active=\(LogiTrace.cids(activeTargets)) existing=\(LogiTrace.cids(bleStandardUndivertGuardTargets)) interval=\(String(format: "%.2fs", policy.standardButtonUndivertGuardInterval))", device: deviceInfo.name)
        #endif
        guard activeTargets != bleStandardUndivertGuardTargets else { return }

        cancelBLEStandardUndivertGuard()
        guard !activeTargets.isEmpty else { return }

        bleStandardUndivertGuardTargets = activeTargets
        #if DEBUG
        let targets = activeTargets
            .sorted()
            .map { String(format: "0x%04X", $0) }
            .joined(separator: ", ")
        LogiDebugPanel.log("[\(deviceInfo.name)] BLE standard-button undivert guard active every \(String(format: "%.1f", policy.standardButtonUndivertGuardInterval))s for CIDs: \(targets)")
        #endif
        scheduleBLEUndivertGuardTick(
            expectedTargets: activeTargets,
            generation: bleStandardUndivertGuardGeneration,
            interval: policy.standardButtonUndivertGuardInterval
        )
    }

    private func scheduleBLEUndivertGuardTick(
        expectedTargets: Set<UInt16>,
        generation: Int,
        interval: TimeInterval
    ) {
        bleStandardUndivertGuardWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.runBLEStandardUndivertGuard(
                expectedTargets: expectedTargets,
                generation: generation,
                interval: interval
            )
        }
        bleStandardUndivertGuardWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func runBLEStandardUndivertGuard(
        expectedTargets: Set<UInt16>,
        generation: Int,
        interval: TimeInterval
    ) {
        guard generation == bleStandardUndivertGuardGeneration,
              connectionMode == .bleDirect,
              currentReceiverTargetIsConnected else {
            #if DEBUG
            LogiTrace.log(
                "[StandardButtonGuard] tick skipped generation=\(generation) currentGeneration=\(bleStandardUndivertGuardGeneration) mode=\(connectionMode) connected=\(currentReceiverTargetIsConnected)",
                device: deviceInfo.name
            )
            #endif
            return
        }

        let policy = LogiButtonDeliveryPolicy.default
        guard policy.standardButtonUndivertGuardEnabled else {
            cancelBLEStandardUndivertGuard()
            return
        }

        let activeTargets = expectedTargets.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0) != nil }
        guard !activeTargets.isEmpty else {
            cancelBLEStandardUndivertGuard()
            return
        }

        bleStandardUndivertGuardTargets = activeTargets
        sendBLEUndivertGuardReportingQueries(for: activeTargets)
        scheduleBLEUndivertGuardTick(
            expectedTargets: activeTargets,
            generation: generation,
            interval: interval
        )
    }

    private func sendBLEUndivertGuardReportingQueries(for activeTargets: Set<UInt16>) {
        guard reportingQueryTimer == nil else {
            #if DEBUG
            LogiTrace.log("[StandardButtonGuard] reporting query deferred: full reporting refresh in flight", device: deviceInfo.name)
            #endif
            return
        }

        expireStaleBLEUndivertGuardQueries()
        let probes = bleStandardButtonUndivertPlanner.reportingQueryProbes(
            activeTargets: activeTargets,
            reprogFeatureIndex: featureIndex[Self.featureReprogV4]
        )
        guard !probes.isEmpty else {
            #if DEBUG
            LogiTrace.log("[StandardButtonGuard] reporting query skipped: REPROG feature unavailable", device: deviceInfo.name)
            #endif
            return
        }

        let now = Date()
        let probesToSend = probes.filter { probe in
            guard let pending = pendingBLEUndivertGuardQueries[probe.targetCID] else {
                return true
            }
            return pending.expiresAt <= now
        }
        guard !probesToSend.isEmpty else { return }

        #if DEBUG
        let targets = probesToSend
            .map { String(format: "0x%04X", $0.targetCID) }
            .joined(separator: ", ")
        LogiTrace.log("[StandardButtonGuard] query reporting targets=\(targets)", device: deviceInfo.name)
        #endif

        for probe in probesToSend {
            pendingBLEUndivertGuardQueries[probe.targetCID] = PendingControlReportingQuery(
                sentAt: now,
                expiresAt: now.addingTimeInterval(Self.controlReportingQueryTTL)
            )
            sendRequest(
                featureIndex: probe.featureIndex,
                functionId: probe.functionId,
                params: probe.params
            )
        }
    }

    private func expireStaleBLEUndivertGuardQueries(now: Date = Date()) {
        pendingBLEUndivertGuardQueries = pendingBLEUndivertGuardQueries.filter { _, pending in
            pending.expiresAt > now
        }
    }

    #if DEBUG
    internal static func targetCIDsForUsageForTests(
        aggregateMosCodes: Set<UInt16>,
        divertableCIDs: Set<UInt16>,
        deliveryModeForCID: (UInt16) -> LogiButtonDeliveryMode
    ) -> Set<UInt16> {
        return targetCIDsForUsage(
            aggregateMosCodes: aggregateMosCodes,
            divertableCIDs: divertableCIDs,
            transport: .receiver,
            phase: .normal,
            policy: LogiButtonDeliveryPolicy(
                standardMouseButtonsUseNativeEvents: false
            ),
            deliveryModeForCID: deliveryModeForCID
        )
    }

    internal static func targetCIDsForUsageForTests(
        aggregateMosCodes: Set<UInt16>,
        divertableCIDs: Set<UInt16>,
        transport: LogiTransportIdentity,
        phase: LogiButtonDeliveryPhase,
        policy: LogiButtonDeliveryPolicy,
        deliveryModeForCID: (UInt16) -> LogiButtonDeliveryMode
    ) -> Set<UInt16> {
        return targetCIDsForUsage(
            aggregateMosCodes: aggregateMosCodes,
            divertableCIDs: divertableCIDs,
            transport: transport,
            phase: phase,
            policy: policy,
            deliveryModeForCID: deliveryModeForCID
        )
    }

    internal static func nativeFirstCIDsForUsageForTests(
        aggregateMosCodes: Set<UInt16>,
        divertableCIDs: Set<UInt16>,
        transport: LogiTransportIdentity,
        phase: LogiButtonDeliveryPhase,
        policy: LogiButtonDeliveryPolicy
    ) -> Set<UInt16> {
        return nativeFirstCIDsForUsage(
            aggregateMosCodes: aggregateMosCodes,
            divertableCIDs: divertableCIDs,
            transport: transport,
            phase: phase,
            policy: policy
        )
    }

    internal static func recordingDivertPlanForTests(
        divertableCIDs: Set<UInt16>,
        includingPrimaryButtons: Bool = true,
        lastApplied: Set<UInt16>,
        transport: LogiTransportIdentity,
        policy: LogiButtonDeliveryPolicy
    ) -> RecordingDivertPlan {
        return recordingDivertPlan(
            divertableCIDs: divertableCIDs,
            includingPrimaryButtons: includingPrimaryButtons,
            lastApplied: lastApplied,
            transport: transport,
            policy: policy
        )
    }
    #endif

    // MARK: - Debug Accessors (for HID++ debug panel)
    var debugFeatureIndex: [UInt16: UInt8] { featureIndex }
    var debugDiscoveredControls: [ControlInfo] { discoveredControls }
    var debugDivertedCIDs: Set<UInt16> { divertedCIDs }

    func ownershipKey(forCID cid: UInt16, slot: UInt8? = nil) -> LogiOwnershipKey {
        return LogiOwnershipKey(
            vendorId: deviceInfo.vendorId,
            productId: deviceInfo.productId,
            name: deviceInfo.name,
            transport: LogiTransportIdentity(connectionMode),
            slot: slot ?? deviceIndex,
            cid: cid,
            sessionID: sessionID
        )
    }

    func ownershipKeysForKnownControls() -> [LogiOwnershipKey] {
        if slotStates.isEmpty {
            return discoveredControls.map { ownershipKey(forCID: $0.cid) }
        }
        var keys: [LogiOwnershipKey] = []
        for (slot, state) in slotStates.sorted(by: { $0.key < $1.key }) {
            for control in state.discoveredControls {
                keys.append(ownershipKey(forCID: control.cid, slot: slot))
            }
        }
        return keys
    }

    /// 查询指定 CID 的 ControlInfo (供冲突判定等外部查询使用).
    func control(forCID cid: UInt16) -> ControlInfo? {
        return discoveredControls.first(where: { $0.cid == cid })
    }

    struct ControlDiagnosisEntry {
        let slot: UInt8
        let control: ControlInfo
        let mosOwnsDivert: Bool
    }

    /// Returns matching control entries across all known slots (current inspection slot first, then ascending).
    /// When `slot` is specified, inspects only that slot.
    func controlEntries(forCID cid: UInt16, slot: UInt8? = nil) -> [ControlDiagnosisEntry] {
        if let targetSlot = slot {
            if let state = slotStates[targetSlot],
               let ctrl = state.discoveredControls.first(where: { $0.cid == cid }) {
                return [ControlDiagnosisEntry(slot: targetSlot, control: ctrl, mosOwnsDivert: state.divertedCIDs.contains(cid))]
            }
            if targetSlot == deviceIndex, let ctrl = discoveredControls.first(where: { $0.cid == cid }) {
                return [ControlDiagnosisEntry(slot: targetSlot, control: ctrl, mosOwnsDivert: divertedCIDs.contains(cid))]
            }
            return []
        }

        if slotStates.isEmpty {
            guard let ctrl = discoveredControls.first(where: { $0.cid == cid }) else { return [] }
            return [ControlDiagnosisEntry(slot: deviceIndex, control: ctrl, mosOwnsDivert: divertedCIDs.contains(cid))]
        }

        var orderedSlots: [UInt8] = []
        if slotStates[deviceIndex] != nil {
            orderedSlots.append(deviceIndex)
        }
        for candidateSlot in slotStates.keys.sorted() where candidateSlot != deviceIndex {
            orderedSlots.append(candidateSlot)
        }

        var entries: [ControlDiagnosisEntry] = []
        for candidateSlot in orderedSlots {
            guard let state = slotStates[candidateSlot],
                  let ctrl = state.discoveredControls.first(where: { $0.cid == cid }) else { continue }
            entries.append(ControlDiagnosisEntry(
                slot: candidateSlot,
                control: ctrl,
                mosOwnsDivert: state.divertedCIDs.contains(cid)
            ))
        }
        return entries
    }

    func matches(deviceFilter: DeviceFilter, slot: UInt8) -> Bool {
        if deviceFilter.matches(effectiveInputDevice(forSlot: slot)) {
            return true
        }
        return deviceFilter.matches(deviceInfo)
    }
    var debugReprogInitComplete: Bool { reprogInitComplete }
    var debugHandshakeComplete: Bool { handshakeComplete }
    var debugDiscoveryInFlight: Bool { discoveryInFlight }
    var debugActiveButtonCount: Int { buttonStateTracker.activeCIDs.count }
    var debugCurrentDPI: UInt16 { currentDPI }
    var debugDPISteps: [UInt16] { dpiSteps }
    var debugDPIStepSize: UInt16 { dpiStepSize }
    var debugIsReceiver: Bool { connectionMode == .receiver }
    var debugCurrentReceiverTargetIsConnected: Bool { currentReceiverTargetIsConnected }
    var debugDeviceIndex: UInt8 { deviceIndex }
    var debugIsBLE: Bool { isBLE }
    var debugDeviceOpened: Bool { deviceOpened }
    var debugReceiverPairedDevices: [ReceiverPairedDevice] { receiverPairedDevices }
    var debugConnectionMode: String {
        switch connectionMode {
        case .bleDirect: return "BLE Direct"
        case .receiver: return "Receiver (Unifying/Bolt)"
        case .unsupported: return "Unsupported"
        }
    }

    private var currentReceiverTargetIsConnected: Bool {
        return Self.receiverTargetIsConnected(
            connectionMode: connectionMode,
            deviceIndex: deviceIndex,
            pairedDevices: receiverPairedDevices
        )
    }

    private static func receiverTargetIsConnected(
        connectionMode: ConnectionMode,
        deviceIndex: UInt8,
        pairedDevices: [ReceiverPairedDevice]
    ) -> Bool {
        guard connectionMode == .receiver else { return true }
        guard deviceIndex >= 1 && deviceIndex <= 6 else { return false }
        return pairedDevices.first(where: { $0.slot == deviceIndex })?.isConnected ?? true
    }

    /// 巡检游标默认选择: 优先在线的鼠标 slot, 无鼠标回退首个在线 slot, 全空返回 nil.
    /// 取代 finishPingPhase 旧的"锁编号最低在线 slot"逻辑, 避免锁到键盘/另一只鼠标.
    static func chooseReceiverTargetSlot(devices: [ReceiverPairedDevice]) -> UInt8? {
        let connected = devices.filter { $0.isConnected }
        if let mouse = connected.first(where: { $0.deviceType == receiverDeviceTypeMouse }) {
            return mouse.slot
        }
        return connected.first?.slot
    }

    /// 明确不接管的设备类型: 键盘 / 数字键盘 / 演示器. 其余(鼠标 / 轨迹球 / 触控板 / 未知)
    /// 都纳入接管候选. 关键: 有些接收器(如 Bolt / 较新 USB Receiver)不支持 HID++ 1.0 寄存器
    /// 0xB5 读设备信息(返回 InvalidSubID), deviceType 恒为 0(未知). 此时若按"必须 == Mouse"
    /// 过滤, 鼠标(类型未知)会被错误排除、永不 divert. 故改为"排除已知非鼠标类型", 未知放行.
    private static let receiverNonDivertDeviceTypes: Set<UInt8> = [
        0x01, // Keyboard
        0x03, // Numpad
        0x04, // Presenter
    ]

    /// 接管集合: 需要各自 discovery+divert 常驻接管的 slot.
    /// 过滤 isConnected && hasBinding(wirelessPID) && 非已知非鼠标类型; 按 slot 升序.
    /// 绑定过滤是性能考虑(§4.6): 不给用户没绑定的设备做 divert, 避免无谓 HID++ 负载与 Options+ 争用.
    /// 注: 当前绑定注册表是全局的(UsageRegistry 单一 aggregate), hasBinding 对所有设备同真同假;
    /// 保留 wirelessPID 参数以便未来按设备细分. 类型未知的 slot 也会纳入(见 receiverNonDivertDeviceTypes),
    /// 其 divert 仍被 applyUsage 按各设备实际 divertable CID 过滤, 不会误伤键盘按键.
    static func receiverDivertSlots(
        devices: [ReceiverPairedDevice],
        hasBinding: (UInt16) -> Bool
    ) -> [UInt8] {
        return devices
            .filter { $0.isConnected && hasBinding($0.wirelessPID) && !receiverNonDivertDeviceTypes.contains($0.deviceType) }
            .map { $0.slot }
            .sorted()
    }

    /// 决定接收器 peripheral 报文按 report[1] 路由到哪个 slot.
    /// 单设备时 managedSlots = {currentSlot}, 任何非 current 的 slot 都 drop, 与旧 stale 过滤等价.
    static func receiverReportRoute(
        incomingSlot: UInt8,
        currentSlot: UInt8,
        managedSlots: Set<UInt8>
    ) -> ReceiverReportRoute {
        guard incomingSlot >= 1 && incomingSlot <= 6 else { return .drop }
        if incomingSlot == currentSlot { return .processCurrent }
        if managedSlots.contains(incomingSlot) { return .processScoped(incomingSlot) }
        return .drop
    }

    /// 多设备热插拔(§Phase 4): 某 slot 的 0x41 连接/断开通知该做什么(纯决策).
    /// - 断开: 若该 slot 正被接管 -> release(释放其按键状态 + 标记未 init); 否则 ignore
    /// - 连接: 若已接管 -> ignore(防振荡, "已 init 且在线则忽略"); 否则若是 divert 候选 -> takeover
    /// 关键: 鼠标关机 / 按背面键切 Bolt 主机再切回, 重连会丢失 divert 状态, 必须重新
    /// discovery+divert(takeover), 否则其 HID++ 按键不再生效. 全为离散事件驱动, 不违红线(§2).
    static func receiverSlotConnectionAction(
        slot: UInt8,
        connected: Bool,
        isDivertCandidate: Bool,
        alreadyManaged: Bool
    ) -> ReceiverSlotConnectionAction {
        guard slot >= 1 && slot <= 6 else { return .ignore }
        if !connected {
            return alreadyManaged ? .release(slot) : .ignore
        }
        if alreadyManaged { return .ignore }
        guard isDivertCandidate else { return .ignore }
        return .takeover(slot)
    }

    /// 部分接收器不会在休眠设备恢复时发送 0x41; 离线 slot 的真实报文可作为连接证据.
    static func receiverPeripheralActivityAction(
        slot: UInt8,
        wasConnected: Bool,
        isDivertCandidate: Bool,
        alreadyManaged: Bool
    ) -> ReceiverSlotConnectionAction {
        guard !wasConnected else { return .ignore }
        return receiverSlotConnectionAction(
            slot: slot,
            connected: true,
            isDivertCandidate: isDivertCandidate,
            alreadyManaged: alreadyManaged
        )
    }

    #if DEBUG
    internal static func receiverTargetIsConnectedForTests(
        connectionMode: ConnectionMode,
        deviceIndex: UInt8,
        pairedDevices: [ReceiverPairedDevice]
    ) -> Bool {
        return receiverTargetIsConnected(
            connectionMode: connectionMode,
            deviceIndex: deviceIndex,
            pairedDevices: pairedDevices
        )
    }
    #endif

    // MARK: - Setup / Teardown

    func setup() {
        isBLE = transport.lowercased().contains("bluetooth")

        // 确定连接模式
        if isBLE {
            connectionMode = .bleDirect
            deviceIndex = 0xFF
        } else if usagePage == 0xFF00 || usagePage == 0xFF43 || usagePage == 0xFFC0 {
            connectionMode = .receiver
            deviceIndex = 0x01  // 临时值, 枚举后会自动更新到实际在线 slot
        } else {
            connectionMode = .unsupported
        }

        let tag = "[\(deviceInfo.name):\(String(format: "0x%04X", usagePage))/\(String(format: "0x%04X", usage))]"
        LogiDebugPanel.log("\(tag) Setup: transport=\(transport), mode=\(connectionMode), devIdx=\(String(format: "0x%02X", deviceIndex)), isCandidate=\(isHIDPPCandidate)")

        // 只对 HID++ 候选接口进行协议通信
        guard isHIDPPCandidate else {
            LogiDebugPanel.log("\(tag) Skipping: not a HID++ candidate interface")
            // 仍然注册 input report 回调以捕获广播通知 (如 SmartShift)
            setupInputReportCallback()
            return
        }

        guard let hidDevice else { return }
        // 显式打开设备 (IOHIDManagerOpen 可能不够)
        let openResult = IOHIDDeviceOpen(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult == kIOReturnSuccess {
            deviceOpened = true
            LogiDebugPanel.log("\(tag) IOHIDDeviceOpen: OK")
        } else {
            LogiDebugPanel.log("\(tag) IOHIDDeviceOpen: failed \(String(format: "0x%08x", openResult)), proceeding anyway")
        }

        setupInputReportCallback()

        // 标记初次 discovery 开始 (覆盖 receiver enumeration + BLE direct discovery + 缓存验证),
        // UI 打开 debug panel 时能看到 Initializing spinner.
        setDiscoveryInFlight(true)

        // Receiver 模式: 先枚举 slot, 找到在线设备后自动 target + feature discovery
        if connectionMode == .receiver {
            LogiDebugPanel.log("\(tag) Receiver mode: enumerating paired devices...")
            enumerateReceiverDevices()
            return
        }

        // BLE / 直连模式: 直接 Feature Discovery (尝试缓存, 失败则完整 discovery)
        if let cached = Self.loadCachedFeatureIndex(for: deviceInfo.productId),
           let reprogIdx = cached[Self.featureReprogV4] {
            LogiDebugPanel.log("\(tag) Using cached feature index: REPROG at 0x\(String(format: "%02X", reprogIdx))")
            self.featureIndex = cached.reduce(into: [UInt16: UInt8]()) { $0[$1.key] = $1.value }
            // 用 ping 验证缓存是否有效 (IRoot.GetProtocolVersion)
            sendRequest(featureIndex: 0x00, functionId: 1)
            pendingCacheValidation = reprogIdx
        } else {
            LogiDebugPanel.log("\(tag) Starting feature discovery for REPROG_CONTROLS_V4 (0x1B04)")
            startFreshDiscovery(tag: tag)
        }
    }

    private func setupInputReportCallback() {
        guard let hidDevice else { return }
        reportBufferPtr = .allocate(capacity: Self.reportBufferSize)
        reportBufferPtr!.initialize(repeating: 0, count: Self.reportBufferSize)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            hidDevice, reportBufferPtr!, Self.reportBufferSize, Self.inputReportCallback, context
        )
    }

    func teardown() {
        LogiDebugPanel.log("[\(deviceInfo.name)] Teardown")
        let slotsToTeardown = Array(Set(slotStates.keys).union(receiverManagedSlots).union([deviceIndex])).sorted()
        pendingInitialTargetSelection = false
        pendingDeviceInfoSlots.removeAll()
        receiverManagedSlots.removeAll()
        receiverExcludedSlots.removeAll()
        pendingDivertSlots.removeAll()
        receiverInspectionSlot = nil
        receiverOptionalProbedSlots.removeAll()
        receiverTakeoverDebounce.values.forEach { $0.cancel() }
        receiverTakeoverDebounce.removeAll()
        clearPendingDiscoveries()
        #if DEBUG
        cancelDebugDPIProbes()
        cancelDebugSmartShiftProbes()
        #endif
        controlInfoQueryTimer?.invalidate()
        controlInfoQueryTimer = nil
        reportingQueryTimer?.invalidate()
        reportingQueryTimer = nil
        cancelDivertReassertion()
        cancelPrimaryUndivertRetries()
        cancelBLEStandardUndivertGuard()
        for slot in slotsToTeardown {
            withScopedSlot(slot) {
                controlInfoRetryCounts.removeAll()
                releaseAllActiveButtonState(reason: "teardown", cancelReason: .cancelDeviceDisconnect)
                if let reprogIdx = featureIndex[Self.featureReprogV4] {
                    for cid in divertedCIDs.sorted() {
                        setControlReporting(featureIndex: reprogIdx, cid: cid, divert: false, scheduleRetryOnFailure: false)
                    }
                }
                lastApplied.removeAll()
                divertedCIDs.removeAll()
                discoveredControls.removeAll()
            }
        }
        cancelDivertReassertion()
        pendingSetControlReportingAcks.removeAll()
        slotStates.removeAll()
        // timer 已清零, 此时 isActivityInProgress 只剩 discoveryInFlight 一个分量;
        // 走 setter 让 Manager 重算聚合 busy, 防止 session 销毁后 UI spinner 卡住.
        setDiscoveryInFlight(false)
        releaseHIDResources()
    }

    // MARK: - Input Report Callback

    static let inputReportCallback: IOHIDReportCallback = { context, result, sender, type, reportID, report, reportLength in
        guard let context = context else { return }
        let session = Unmanaged<LogiDeviceSession>.fromOpaque(context).takeUnretainedValue()
        let buffer = UnsafeBufferPointer(start: report, count: reportLength)
        session.handleInputReport(buffer)
    }

    // MARK: - HID++ Send

    /// 发送 HID++ 请求
    /// BLE 直连: long report (20 bytes) + report ID in payload (hidapi 兼容)
    /// Receiver: TODO - 可能需要不同格式, 待 Bolt/Unifying 测试后实现
    @discardableResult
    private func sendRequest(featureIndex: UInt8, functionId: UInt8, params: [UInt8] = []) -> Bool {
        #if DEBUG
        assert(functionId <= 0x0F, "HID++ 2.0 functionId must be a 4-bit value 0...15 (got 0x\(String(format: "%02X", functionId)))")
        #endif
        var report: [UInt8]
        let result: IOReturn

        switch connectionMode {
        case .bleDirect:
            // BLE: long report, hidapi 兼容 (report ID in payload)
            report = [UInt8](repeating: 0, count: 20)
            report[0] = Self.hidppLongReportId
            report[1] = deviceIndex
            report[2] = featureIndex
            report[3] = (functionId << 4) | 0x01
            for (i, p) in params.prefix(16).enumerated() { report[4 + i] = p }
            #if DEBUG
            if let sink = testingReportSink {
                sink(report)
                result = testingSendRequestShouldSucceed ? kIOReturnSuccess : kIOReturnError
            } else if let hidDevice {
                result = IOHIDDeviceSetReport(
                    hidDevice, kIOHIDReportTypeOutput,
                    CFIndex(report[0]), report, report.count
                )
            } else {
                result = kIOReturnNotOpen
            }
            #else
            if let hidDevice {
                result = IOHIDDeviceSetReport(
                    hidDevice, kIOHIDReportTypeOutput,
                    CFIndex(report[0]), report, report.count
                )
            } else {
                result = kIOReturnNotOpen
            }
            #endif

        case .receiver:
            // TODO: Unifying/Bolt receiver 传输
            // 可能需要: short report (7 bytes), 不同的 payload 格式
            // 需要先实现 HID++ 1.0 槽位枚举
            report = [UInt8](repeating: 0, count: 20)
            report[0] = Self.hidppLongReportId
            report[1] = deviceIndex
            report[2] = featureIndex
            report[3] = (functionId << 4) | 0x01
            for (i, p) in params.prefix(16).enumerated() { report[4 + i] = p }
            #if DEBUG
            if let sink = testingReportSink {
                sink(report)
                result = testingSendRequestShouldSucceed ? kIOReturnSuccess : kIOReturnError
            } else if let hidDevice {
                result = IOHIDDeviceSetReport(
                    hidDevice, kIOHIDReportTypeOutput,
                    CFIndex(report[0]), report, report.count
                )
            } else {
                result = kIOReturnNotOpen
            }
            #else
            if let hidDevice {
                result = IOHIDDeviceSetReport(
                    hidDevice, kIOHIDReportTypeOutput,
                    CFIndex(report[0]), report, report.count
                )
            } else {
                result = kIOReturnNotOpen
            }
            #endif

        case .unsupported:
            LogiDebugPanel.log(device: deviceInfo.name, type: .warning, message: "Cannot send: unsupported connection mode")
            return false
        }

        let hex = report.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
        let resultStr = result == kIOReturnSuccess ? "OK" : String(format: "0x%08x", result)
        let decoded = decodeRequest(featureIndex: featureIndex, functionId: functionId, params: params)
        LogiDebugPanel.log(device: deviceInfo.name, type: .tx, message: "TX: \(hex)... -> \(resultStr)", decoded: decoded)
        return result == kIOReturnSuccess
    }

    // MARK: - Feature Discovery

    private func startFreshDiscovery(tag: String) {
        discoverFeature(featureId: Self.featureReprogV4) { [weak self] index in
            guard let self = self else { return }
            guard let index = index else {
                LogiDebugPanel.log("\(tag) REPROG_CONTROLS_V4 not available")
                // Discovery 走到终点但未命中 REPROG, 仍算握手完成 (Mos 能做的已经做完).
                self.markHandshakeComplete()
                NotificationCenter.default.post(name: LogiSessionManager.reportingQueryDidCompleteNotification, object: nil)
                LogiSessionManager.shared.recomputeAndNotifyActivityState()
                // 该 slot 无 REPROG(不可 divert), 但仍需推进接管 sweep 到下一个 slot.
                self.receiverSlotDiscoveryDidFinish(didDivert: false)
                return
            }
            self.recordDiscoveredFeature(Self.featureReprogV4, at: index, persistCache: true)
            LogiDebugPanel.log("\(tag) REPROG_CONTROLS_V4 at index \(String(format: "0x%02X", index))")
            self.sendGetControlCount(featureIndex: index)
        }
    }

    /// 置 handshake 终态并通知 sidebar 刷新.
    /// 同一 session 多次调用安全 (仅在首次 false→true 过渡时 post).
    private func markHandshakeComplete() {
        setDiscoveryInFlight(false)
        guard !handshakeComplete else { return }
        handshakeComplete = true
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
        probeOptionalFeatures()
    }

    /// discoveryInFlight 切换 + 通知. idempotent: 只在状态变化时 post.
    private func setDiscoveryInFlight(_ flag: Bool) {
        guard discoveryInFlight != flag else { return }
        discoveryInFlight = flag
        NotificationCenter.default.post(name: LogiSessionManager.discoveryStateDidChangeNotification, object: nil)
        LogiSessionManager.shared.recomputeAndNotifyActivityState()
    }

    /// 任一阶段 (discovery / reporting query) 正在进行; UI 据此驱动 activity spinner.
    var isActivityInProgress: Bool {
        return discoveryInFlight || reportingQueryTimer != nil
    }

    /// 供 UI hover popover 读取的 session 级活动快照. 无活动时返回 nil.
    /// 只读投影, 不改变任何内部状态; 读线程与 HID++ 回调一致 (main).
    var activityStatus: SessionActivityStatus? {
        // reporting query 比 discovery 后发生, 信息更细 (可给出进度), 优先展示.
        if reportingQueryTimer != nil {
            let total = discoveredControls.count
            // reportingQueryIndex 是下一个待发的索引; 展示用 index+1 更贴近"正在查第几个"
            let current = min(reportingQueryIndex + 1, max(total, 1))
            return SessionActivityStatus(
                phase: .reportingQuery,
                deviceName: deviceInfo.name,
                progress: total > 0 ? (current, total) : nil
            )
        }
        if discoveryInFlight {
            return SessionActivityStatus(
                phase: .discovery,
                deviceName: deviceInfo.name,
                progress: nil
            )
        }
        return nil
    }

    private func discoverFeature(featureId: UInt16, completion: @escaping (UInt8?) -> Void) {
        if var active = activeDiscovery, active.featureId == featureId {
            active.callbacks.append(completion)
            activeDiscovery = active
            return
        }
        if let idx = queuedDiscoveries.firstIndex(where: { $0.featureId == featureId }) {
            queuedDiscoveries[idx].callbacks.append(completion)
            return
        }
        queuedDiscoveries.append(PendingDiscoveryRequest(featureId: featureId, callbacks: [completion]))
        if !isCompletingDiscovery {
            startNextDiscoveryIfNeeded()
        }
    }

    private func startNextDiscoveryIfNeeded() {
        guard activeDiscovery == nil, !queuedDiscoveries.isEmpty else { return }
        let next = queuedDiscoveries.removeFirst()
        activeDiscovery = next
        let featureId = next.featureId
        let params: [UInt8] = [UInt8(featureId >> 8), UInt8(featureId & 0xFF)]
        sendRequest(featureIndex: 0x00, functionId: 0, params: params)

        discoveryTimer?.invalidate()
        discoveryTimer = Timer.scheduledTimer(withTimeInterval: Self.discoveryTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.discoveryTimer = nil  // 一次性 timer 已触发, 置 nil 以免 anyDiscoveryInFlight 误判为在飞
            guard self.activeDiscovery?.featureId == featureId else { return }
            LogiDebugPanel.log("[\(self.deviceInfo.name)] Feature discovery timed out for \(String(format: "0x%04X", featureId))")
            self.finishActiveDiscovery(with: nil)
        }
    }

    private func finishActiveDiscovery(with index: UInt8?) {
        discoveryTimer?.invalidate()
        discoveryTimer = nil
        guard let completed = activeDiscovery else { return }
        activeDiscovery = nil

        let wasCompleting = isCompletingDiscovery
        isCompletingDiscovery = true
        for callback in completed.callbacks {
            callback(index)
        }
        isCompletingDiscovery = wasCompleting

        if !isCompletingDiscovery {
            startNextDiscoveryIfNeeded()
            if !hasPendingDiscovery {
                pumpPendingDivertQueue()
            }
        }
    }

    private func clearPendingDiscoveries() {
        discoveryTimer?.invalidate()
        discoveryTimer = nil
        activeDiscovery = nil
        queuedDiscoveries.removeAll()
    }

    // MARK: - REPROG_CONTROLS_V4 Flow

    private func sendGetControlCount(featureIndex: UInt8) {
        LogiDebugPanel.log("[\(deviceInfo.name)] Sending GetControlCount")
        sendRequest(featureIndex: featureIndex, functionId: 0)
    }

    private func sendGetControlInfo(featureIndex: UInt8, index: Int) {
        LogiDebugPanel.log("[\(deviceInfo.name)] Sending GetControlInfo(\(index))")
        sendRequest(featureIndex: featureIndex, functionId: 1, params: [UInt8(index)])
        scheduleControlInfoTimeout(index: index)
    }

    private func scheduleControlInfoTimeout(index: Int) {
        controlInfoQueryTimer?.invalidate()
        controlInfoQueryTimer = Timer.scheduledTimer(withTimeInterval: Self.reprogQueryTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            let retryCount = self.controlInfoRetryCounts[index] ?? 0
            if Self.shouldRetryControlInfoTimeout(
                connectionMode: self.connectionMode,
                retryCount: retryCount
            ), let idx = self.featureIndex[Self.featureReprogV4] {
                self.controlInfoRetryCounts[index] = retryCount + 1
                LogiDebugPanel.log(
                    "[\(self.deviceInfo.name)] GetControlInfo[\(index)] timed out, retrying (\(retryCount + 1)/\(Self.bleControlInfoRetryLimit))"
                )
                self.sendGetControlInfo(featureIndex: idx, index: index)
                return
            }

            self.controlInfoRetryCounts.removeValue(forKey: index)
            LogiDebugPanel.log("[\(self.deviceInfo.name)] GetControlInfo[\(index)] timed out, skipping")
            self.advanceControlInfoQuery()
        }
    }

    /// 推进 controlInfo 查询 (正常响应 / 错误 / 超时 都调此方法)
    private func advanceControlInfoQuery() {
        controlInfoQueryTimer?.invalidate()
        controlInfoQueryTimer = nil
        controlInfoRetryCounts.removeValue(forKey: reprogQueryIndex)
        reprogQueryIndex += 1
        if reprogQueryIndex < reprogControlCount, let idx = featureIndex[Self.featureReprogV4] {
            sendGetControlInfo(featureIndex: idx, index: reprogQueryIndex)
        } else {
            // ControlInfo 全部获取完毕, 开始逐个查询 reporting 状态
            startReportingQuery()
        }
    }

    @discardableResult
    private func setControlReporting(
        featureIndex: UInt8,
        cid: UInt16,
        divert: Bool,
        scheduleRetryOnFailure: Bool = true
    ) -> Bool {
        return sendControlReporting(
            featureIndex: featureIndex,
            cid: cid,
            divert: divert,
            updateLocalState: true,
            debugSource: "setControlReporting",
            scheduleRetryOnFailure: scheduleRetryOnFailure
        )
    }

    @discardableResult
    private func sendControlReporting(
        featureIndex: UInt8,
        cid: UInt16,
        divert: Bool,
        updateLocalState: Bool,
        debugSource: String,
        scheduleRetryOnFailure: Bool = true
    ) -> Bool {
        let params = Self.controlReportingParams(
            connectionMode: connectionMode,
            cid: cid,
            divert: divert
        )
        guard !params.isEmpty else { return false }
        let slotKey = SlotControlKey(slot: deviceIndex, cid: cid)
        if !divert {
            primaryUndivertRetryWorkItems[slotKey]?.cancel()
            primaryUndivertRetryWorkItems.removeValue(forKey: slotKey)
        }
        recordPendingSetControlReportingAck(cid: cid, params: params)
        let sent = sendRequest(featureIndex: featureIndex, functionId: 3, params: params)
        if !sent {
            popLastPendingSetControlReportingAck(for: slotKey)
            if scheduleRetryOnFailure && !divert && LogiCIDDirectory.primaryMouseButtonCIDs.contains(cid) {
                schedulePrimaryButtonUndivertRetry(
                    slot: deviceIndex,
                    featureIndex: featureIndex,
                    cid: cid,
                    remainingAttempts: 2
                )
            }
            LogiDebugPanel.log("[\(deviceInfo.name)] CID \(String(format: "0x%04X", cid)) divert=\(divert ? "ON" : "OFF") FAILED to send")
            return false
        }
        if updateLocalState {
            if divert { divertedCIDs.insert(cid) } else { divertedCIDs.remove(cid) }
        }
        LogiDebugPanel.log("[\(deviceInfo.name)] CID \(String(format: "0x%04X", cid)) divert=\(divert ? "ON" : "OFF")")
        #if DEBUG
        LogiTrace.log(
            "[Session] \(debugSource) cid=\(String(format: "0x%04X", cid)) divert=\(divert) params=\(params.map { String(format: "%02X", $0) }.joined(separator: " ")) localState=\(updateLocalState ? "updated" : "preserved") diverted=\(LogiTrace.cids(divertedCIDs))",
            device: deviceInfo.name
        )
        #endif
        return true
    }

    private func schedulePrimaryButtonUndivertRetry(
        slot: UInt8,
        featureIndex: UInt8,
        cid: UInt16,
        remainingAttempts: Int
    ) {
        guard remainingAttempts > 0 else { return }
        let key = SlotControlKey(slot: slot, cid: cid)
        primaryUndivertRetryWorkItems[key]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.primaryUndivertRetryWorkItems.removeValue(forKey: key)
            guard !LogiCenter.shared.isRecording else { return }
            self.withScopedSlot(slot) {
                guard self.divertedCIDs.contains(cid) || self.lastApplied.contains(cid) else { return }
                let ok = self.setControlReporting(
                    featureIndex: featureIndex,
                    cid: cid,
                    divert: false,
                    scheduleRetryOnFailure: false
                )
                if ok {
                    self.lastApplied.remove(cid)
                } else if remainingAttempts > 1 {
                    self.schedulePrimaryButtonUndivertRetry(
                        slot: slot,
                        featureIndex: featureIndex,
                        cid: cid,
                        remainingAttempts: remainingAttempts - 1
                    )
                }
            }
        }
        primaryUndivertRetryWorkItems[key] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }

    private func cancelPrimaryUndivertRetries(forSlot slot: UInt8? = nil) {
        if let slot {
            let matching = primaryUndivertRetryWorkItems.keys.filter { $0.slot == slot }
            for key in matching {
                primaryUndivertRetryWorkItems[key]?.cancel()
                primaryUndivertRetryWorkItems.removeValue(forKey: key)
            }
        } else {
            primaryUndivertRetryWorkItems.values.forEach { $0.cancel() }
            primaryUndivertRetryWorkItems.removeAll()
        }
    }

    private func recordPendingSetControlReportingAck(cid: UInt16, params: [UInt8]) {
        guard params.count >= 5 else { return }
        let targetCID = (UInt16(params[3]) << 8) | UInt16(params[4])
        let key = SlotControlKey(slot: deviceIndex, cid: cid)
        let now = Date()
        var queue = (pendingSetControlReportingAcks[key] ?? []).filter { now <= $0.expiresAt }
        queue.append(PendingSetControlReportingAck(
            flagsByte: params[2],
            targetCID: targetCID,
            expiresAt: now.addingTimeInterval(Self.pendingSetControlReportingAckTTL)
        ))
        if queue.count > Self.maxPendingAcksPerSlotControl {
            queue.removeFirst(queue.count - Self.maxPendingAcksPerSlotControl)
        }
        pendingSetControlReportingAcks[key] = queue
        #if DEBUG
        LogiTrace.log(
            "[Session] pending SetReporting ACK slot=\(deviceIndex) cid=\(String(format: "0x%04X", cid)) flags=\(String(format: "0x%02X", params[2])) target=\(String(format: "0x%04X", targetCID)) queueLen=\(queue.count)",
            device: deviceInfo.name
        )
        #endif
    }

    private func popLastPendingSetControlReportingAck(for key: SlotControlKey) {
        guard var queue = pendingSetControlReportingAcks[key], !queue.isEmpty else { return }
        queue.removeLast()
        if queue.isEmpty {
            pendingSetControlReportingAcks.removeValue(forKey: key)
        } else {
            pendingSetControlReportingAcks[key] = queue
        }
    }

    private func clearPendingSetControlReportingAcks(forSlot slot: UInt8) {
        let keys = pendingSetControlReportingAcks.keys.filter { $0.slot == slot }
        for key in keys {
            pendingSetControlReportingAcks.removeValue(forKey: key)
        }
    }

    private func consumePendingSetControlReportingAck(_ ack: SetControlReportingAck) -> Bool {
        let key = SlotControlKey(slot: deviceIndex, cid: ack.cid)
        let now = Date()
        guard var queue = pendingSetControlReportingAcks[key] else {
            #if DEBUG
            LogiTrace.log(
                "[Session] SetReporting ACK no pending slot=\(deviceIndex) cid=\(String(format: "0x%04X", ack.cid)) flags=\(String(format: "0x%02X", ack.flagsByte)) target=\(String(format: "0x%04X", ack.targetCID))",
                device: deviceInfo.name
            )
            #endif
            return false
        }
        queue = queue.filter { now <= $0.expiresAt }
        guard !queue.isEmpty else {
            pendingSetControlReportingAcks.removeValue(forKey: key)
            #if DEBUG
            LogiTrace.log(
                "[Session] SetReporting ACK pending expired slot=\(deviceIndex) cid=\(String(format: "0x%04X", ack.cid))",
                device: deviceInfo.name
            )
            #endif
            return false
        }
        guard let matchIdx = queue.firstIndex(where: {
            $0.flagsByte == ack.flagsByte && $0.targetCID == ack.targetCID
        }) else {
            pendingSetControlReportingAcks[key] = queue
            #if DEBUG
            LogiTrace.log(
                "[Session] SetReporting ACK pending mismatch slot=\(deviceIndex) cid=\(String(format: "0x%04X", ack.cid)) ackFlags=\(String(format: "0x%02X", ack.flagsByte)) ackTarget=\(String(format: "0x%04X", ack.targetCID)) queueLen=\(queue.count)",
                device: deviceInfo.name
            )
            #endif
            return false
        }
        queue.removeFirst(matchIdx + 1)
        if queue.isEmpty {
            pendingSetControlReportingAcks.removeValue(forKey: key)
        } else {
            pendingSetControlReportingAcks[key] = queue
        }
        #if DEBUG
        LogiTrace.log(
            "[Session] SetReporting ACK consumed slot=\(deviceIndex) cid=\(String(format: "0x%04X", ack.cid)) flags=\(String(format: "0x%02X", ack.flagsByte)) target=\(String(format: "0x%04X", ack.targetCID)) remaining=\(queue.count)",
            device: deviceInfo.name
        )
        #endif
        return true
    }

    private static func controlReportingParams(
        connectionMode: ConnectionMode,
        cid: UInt16,
        divert: Bool
    ) -> [UInt8] {
        let cidH = UInt8(cid >> 8)
        let cidL = UInt8(cid & 0xFF)
        // HID++ Xvalid: bit0=divert value, bit1=divert valid.
        let flagsByte: UInt8 = divert ? 0x03 : 0x02

        switch connectionMode {
        case .bleDirect, .receiver:
            // targetCID=0x0000: 不改变现有 remap 目标; BLE/Bolt 默认保持同一策略.
            return [cidH, cidL, flagsByte, 0x00, 0x00]
        case .unsupported:
            return []
        }
    }

    #if DEBUG
    internal static func controlReportingParamsForTests(
        connectionMode: ConnectionMode,
        cid: UInt16,
        divert: Bool
    ) -> [UInt8] {
        return controlReportingParams(connectionMode: connectionMode, cid: cid, divert: divert)
    }
    #endif

    // MARK: - Debug Operations (interactive divert control)

    func rediscoverFeatures() {
        cancelInflightDiscovery()
        featureIndex.removeAll()
        resetOptionalProbeState()
        resetHapticDiscoveryState()
        resetScrollForceDiscoveryState()
        resetForceSensingState()
        discoveredControls.removeAll()
        reprogInitComplete = false
        handshakeComplete = false  // 允许 markHandshakeComplete 再次 post sessionChanged 以刷右侧面板
        reprogControlCount = 0
        reprogQueryIndex = 0
        reportingQueryIndex = 0
        controlInfoRetryCounts.removeAll()
        releaseAllActiveButtonState(reason: "rediscover", cancelReason: .cancelTapRecovery)
        lastApplied.removeAll()
        divertedCIDs.removeAll()
        LogiDebugPanel.log("[\(deviceInfo.name)] Re-discovering features...")
        setDiscoveryInFlight(true)
        // 复用 startFreshDiscovery 的完整握手流程: 成功走 sendGetControlCount,
        // REPROG 不可用分支会 markHandshakeComplete(), 避免卡在 initializing.
        startFreshDiscovery(tag: "[\(deviceInfo.name)]")
    }

    /// 取消所有正在进行的 discovery/query timer 与 pending callback.
    /// 用途: 用户连续切 slot 或手动 rediscover 时, 防止上一轮响应/超时推进
    /// advance...() 流程, 避免错误把新 target 标为 ready.
    /// 只清 dict 不主动触发 callback(nil): 旧响应到达时找不到 callback 自然被忽略,
    /// 避免触发 markHandshakeComplete 造成 ready→init 的 UI 闪烁.
    private func cancelInflightDiscovery() {
        clearPendingDiscoveries()
        #if DEBUG
        cancelDebugDPIProbes()
        cancelDebugSmartShiftProbes()
        #endif
        controlInfoQueryTimer?.invalidate(); controlInfoQueryTimer = nil
        reportingQueryTimer?.invalidate(); reportingQueryTimer = nil
        pendingCacheValidation = nil
        controlInfoRetryCounts.removeAll()
        // P1-11: 单槽位 rediscovery / setTargetSlot 仅清理当前槽位的 reassert 与 pending ACK, 不误伤其他槽位
        cancelDivertReassertion(forSlot: deviceIndex)
        cancelPrimaryUndivertRetries(forSlot: deviceIndex)
        cancelBLEStandardUndivertGuard()
        clearPendingSetControlReportingAcks(forSlot: deviceIndex)
    }

    private func cancelDivertReassertion(forSlot slot: UInt8? = nil) {
        if let slot {
            divertReassertionWorkItems[slot]?.cancel()
            divertReassertionWorkItems.removeValue(forKey: slot)
        } else {
            divertReassertionWorkItems.values.forEach { $0.cancel() }
            divertReassertionWorkItems.removeAll()
        }
    }

    private func cancelBLEStandardUndivertGuard() {
        #if DEBUG
        if bleStandardUndivertGuardWorkItem != nil || !bleStandardUndivertGuardTargets.isEmpty {
            LogiTrace.log("[StandardButtonGuard] cancel generation=\(bleStandardUndivertGuardGeneration) targets=\(LogiTrace.cids(bleStandardUndivertGuardTargets))", device: deviceInfo.name)
        }
        #endif
        bleStandardUndivertGuardGeneration += 1
        bleStandardUndivertGuardWorkItem?.cancel()
        bleStandardUndivertGuardWorkItem = nil
        bleStandardUndivertGuardTargets.removeAll()
        pendingBLEUndivertGuardQueries.removeAll()
    }

    func redivertAllControls() {
        releaseAllActiveButtonState(reason: "redivert", cancelReason: .cancelConfigChange)
        cancelBLEStandardUndivertGuard()
        reprogInitComplete = true
        divertedCIDs.removeAll()
        lastApplied.removeAll()
        primeFromRegistry()
        LogiDebugPanel.log("[\(deviceInfo.name)] Re-synced divert with bindings")
    }

    func undivertAllControls() {
        releaseAllActiveButtonState(reason: "undivert all", cancelReason: .cancelConfigChange)
        cancelBLEStandardUndivertGuard()
        guard currentReceiverTargetIsConnected else {
            lastApplied.removeAll()
            divertedCIDs.removeAll()
            reprogInitComplete = false
            LogiDebugPanel.log("[\(deviceInfo.name)] Cleared local divert state; receiver target disconnected")
            return
        }
        guard let idx = featureIndex[Self.featureReprogV4] else {
            lastApplied.removeAll()
            reprogInitComplete = false
            LogiDebugPanel.log("[\(deviceInfo.name)] Cleared local divert state; REPROG feature unavailable")
            return
        }
        for cid in divertedCIDs {
            setControlReporting(featureIndex: idx, cid: cid, divert: false)
        }
        lastApplied.removeAll()
        reprogInitComplete = false
        LogiDebugPanel.log("[\(deviceInfo.name)] Undiverted all controls")
    }

    func toggleDivert(cid: UInt16) {
        guard let idx = featureIndex[Self.featureReprogV4] else { return }
        guard currentReceiverTargetIsConnected else { return }
        let currentlyDiverted = divertedCIDs.contains(cid)
        setControlReporting(featureIndex: idx, cid: cid, divert: !currentlyDiverted)
    }

    // MARK: - Receiver Slot Targeting

    /// 切换目标 slot (debug 面板交互/自动选择)
    func setTargetSlot(slot: UInt8) {
        guard connectionMode == .receiver, slot >= 1, slot <= 6 else { return }
        // 手动/主动 target 覆盖启动时的默认巡检游标选择, 取消 pending 的自动选择,
        // 防止 device-info 到齐/超时后的回调覆盖此次显式选择.
        pendingInitialTargetSelection = false
        cancelInflightDiscovery()
        deviceIndex = slot
        receiverOptionalProbedSlots.remove(slot)  // 完整重发现 -> 可选功能允许重探
        // 重置 feature 状态, 等待新一轮 discovery
        featureIndex.removeAll()
        resetOptionalProbeState()  // 新 slot 是另一台设备, 探测守卫与所有缓存状态必须清零
        resetHapticDiscoveryState()
        resetScrollForceDiscoveryState()
        resetForceSensingState()
        discoveredControls.removeAll()
        reprogInitComplete = false
        handshakeComplete = false  // 允许 markHandshakeComplete 再次 post, 使 sidebar/panels 刷新回 loading/ready 切换
        reprogControlCount = 0
        reprogQueryIndex = 0
        reportingQueryIndex = 0
        releaseAllActiveButtonState(reason: "target slot changed", cancelReason: .cancelConfigChange)
        lastApplied.removeAll()
        divertedCIDs.removeAll()
        setDiscoveryInFlight(true)
        LogiDebugPanel.log("[\(deviceInfo.name)] Target slot changed to \(slot)")
    }

    /// 面板巡检切换: slot 已发现过且当前空闲时, 只切游标 + 刷新可选功能上下文, 不重跑 REPROG 发现
    /// (控件已缓存在 slotState). 否则回退完整 setTargetSlot + rediscoverFeatures.
    /// 接管已由 sweep 常驻, 点击只为"看哪个 slot 的 features", 无需重发现.
    func inspectSlot(_ slot: UInt8) {
        guard connectionMode == .receiver, slot >= 1, slot <= 6 else { return }
        // 判"是否已发现过"用 discoveredControls 而非 reprogInitComplete: 非鼠标 slot(键盘)
        // 被排除出接管集时 reprogInitComplete 置了 false, 但其控件已发现过、可直接读缓存.
        // 关键: idle 不参与"轻/重"决策 —— 已发现的 slot 永远走轻量, 即使此刻正好有别的 slot
        // 的可选功能探测在飞(否则会每次撞上探测链而误判成"需重发现"). idle 只用来门控本次探测.
        let discovered = !(slotStates[slot]?.discoveredControls.isEmpty ?? true)
        guard discovered else {
            setTargetSlot(slot: slot)
            rediscoverFeatures()
            return
        }
        // 轻量切换: 控件已缓存, 只切游标读缓存, 永不重跑 REPROG.
        pendingInitialTargetSelection = false
        deviceIndex = slot
        setDiscoveryInFlight(false)
        // 可选功能每个 slot 只探一次, 且仅在空闲时(避免每次切都重探; 本接收器 getFeature 可能
        // 超时, 重探会拖慢并让后续点击撞上在飞探测). 未探过 + 空闲才 reset+探.
        let idle = !receiverSweepActive && !hasPendingDiscovery
            && discoveryTimer == nil && controlInfoQueryTimer == nil && reportingQueryTimer == nil
        if idle && !receiverOptionalProbedSlots.contains(slot) {
            receiverOptionalProbedSlots.insert(slot)
            resetOptionalProbeState()
            resetHapticDiscoveryState()
            resetScrollForceDiscoveryState()
            resetForceSensingState()
            probeOptionalFeatures()
        }
        LogiDebugPanel.log("[\(deviceInfo.name)] Inspecting slot \(slot) (cached, no REPROG rediscover)")
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
    }

    // MARK: - Receiver Device Enumeration

    /// 枚举 receiver 上的配对设备 (ping 所有 slot + 查询设备信息)
    func enumerateReceiverDevices() {
        guard connectionMode == .receiver else { return }
        receiverPairedDevices = (1...6).map { ReceiverPairedDevice(slot: UInt8($0)) }
        pendingSlotPings = Set((1 as UInt8)...(6 as UInt8))
        receiverEnumPhase = 1
        LogiDebugPanel.log("[\(deviceInfo.name)] Enumerating receiver slots 1-6...")

        for slot: UInt8 in 1...6 {
            pingReceiverSlot(slot)
        }

        // 超时: 5秒后自动完成 ping 阶段
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self = self, self.receiverEnumPhase == 1 else { return }
            // 未响应的 slot 标记为未连接
            for slot in self.pendingSlotPings {
                if let idx = self.receiverPairedDevices.firstIndex(where: { $0.slot == slot }) {
                    self.receiverPairedDevices[idx].lastError = "Timeout"
                }
            }
            self.pendingSlotPings.removeAll()
            self.finishPingPhase()
        }
    }

    /// Ping 特定 receiver slot (发送 IRoot.Ping)
    func pingReceiverSlot(_ slot: UInt8) {
        guard connectionMode == .receiver else { return }

        // HID++ 2.0 IRoot.Ping via short report
        // [0x10, devIdx, 0x00(IRoot), 0x1A(func=1,swId=0x0A), 0x00, 0x00, slot(pingData)]
        var report = [UInt8](repeating: 0, count: 7)
        report[0] = Self.hidppShortReportId
        report[1] = slot
        report[2] = 0x00  // IRoot feature index
        report[3] = 0x1A  // function=1(ping), swId=0x0A
        report[4] = 0x00
        report[5] = 0x00
        report[6] = slot  // ping data for matching

        pendingSlotPings.insert(slot)

        guard let hidDevice else { return }
        let result = IOHIDDeviceSetReport(
            hidDevice, kIOHIDReportTypeOutput,
            CFIndex(report[0]), report, report.count
        )

        let hex = report.map { String(format: "%02X", $0) }.joined(separator: " ")
        let resultStr = result == kIOReturnSuccess ? "OK" : String(format: "0x%08x", result)
        LogiDebugPanel.log(device: deviceInfo.name, type: .tx, message: "TX: \(hex) -> \(resultStr)",
                                  decoded: "IRoot.Ping(slot=\(slot))")
    }

    /// 查询 receiver slot 的设备信息 (register 0xB5)
    func queryReceiverDeviceInfo(slot: UInt8) {
        guard connectionMode == .receiver else { return }
        let entityIdx = slot - 1  // register 0xB5 使用 0-based index

        // 查询设备类型和 wireless PID
        sendReceiverRegisterGet(register: Self.receiverPairingInfo, isLong: true,
                                params: [entityIdx, Self.pairingInfoDeviceInfo])

        // 延迟 100ms 查询设备名称 (避免请求堆积)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.sendReceiverRegisterGet(register: Self.receiverPairingInfo, isLong: true,
                                          params: [entityIdx, Self.pairingInfoDeviceName])
        }
    }

    /// 发送 HID++ 1.0 register GET 请求 (target: receiver 0xFF)
    private func sendReceiverRegisterGet(register: UInt8, isLong: Bool, params: [UInt8] = []) {
        var report: [UInt8]
        let subId: UInt8

        if isLong {
            report = [UInt8](repeating: 0, count: 20)
            report[0] = Self.hidppLongReportId
            subId = Self.hidpp10GetLongRegister
        } else {
            report = [UInt8](repeating: 0, count: 7)
            report[0] = Self.hidppShortReportId
            subId = Self.hidpp10GetRegister
        }

        report[1] = 0xFF  // receiver device index
        report[2] = subId
        report[3] = register
        for (i, p) in params.enumerated() {
            if 4 + i < report.count { report[4 + i] = p }
        }

        guard let hidDevice else { return }
        let result = IOHIDDeviceSetReport(
            hidDevice, kIOHIDReportTypeOutput,
            CFIndex(report[0]), report, report.count
        )

        let hex = report.prefix(min(report.count, 20)).map { String(format: "%02X", $0) }.joined(separator: " ")
        let resultStr = result == kIOReturnSuccess ? "OK" : String(format: "0x%08x", result)
        let regName = register == Self.receiverPairingInfo ? "PairingInfo" : "0x\(String(format: "%02X", register))"
        let paramsHex = params.map { String(format: "%02X", $0) }.joined(separator: " ")
        LogiDebugPanel.log(device: deviceInfo.name, type: .tx, message: "TX: \(hex) -> \(resultStr)",
                                  decoded: "\(isLong ? "GET_LONG" : "GET")_REGISTER(\(regName), [\(paramsHex)])")
    }

    // MARK: - Receiver Response Handlers

    /// 处理 HID++ 1.0 错误响应 (sub-ID 0x8F)
    private func handleHIDPP10Error(_ report: UnsafeBufferPointer<UInt8>) {
        let devIdx = report[1]
        let errorCode = report.count > 5 ? report[5] : 0

        let hidpp10ErrorNames: [UInt8: String] = [
            0x00: "Success", 0x01: "InvalidSubID", 0x02: "InvalidAddress",
            0x03: "InvalidValue", 0x04: "ConnectFailed", 0x05: "TooManyDevices",
            0x06: "AlreadyExists", 0x07: "Busy", 0x08: "UnknownDevice",
            0x09: "ResourceError", 0x0A: "RequestUnavailable", 0x0B: "InvalidParamValue",
        ]
        let errorName = hidpp10ErrorNames[errorCode] ?? "0x\(String(format: "%02X", errorCode))"

        // 更新 receiver slot 状态 (如果是 ping 错误)
        if devIdx >= 1 && devIdx <= 6 && pendingSlotPings.contains(devIdx) {
            pendingSlotPings.remove(devIdx)
            if let idx = receiverPairedDevices.firstIndex(where: { $0.slot == devIdx }) {
                receiverPairedDevices[idx].isConnected = false
                receiverPairedDevices[idx].lastError = errorName
            }
            checkPingPhaseComplete()
        }

        // 只处理来自当前目标设备的 feature discovery 错误
        // (receiver 自身的 register 错误 devIdx=0xFF 不应影响设备的 feature discovery)
        if devIdx == deviceIndex, activeDiscovery != nil {
            finishActiveDiscovery(with: nil)
        }
    }

    /// 处理 ping 响应 (device slot 回复 IRoot.Ping)
    private func handleSlotPingResponse(devIdx: UInt8, report: UnsafeBufferPointer<UInt8>) {
        pendingSlotPings.remove(devIdx)
        let protMajor = report[4]
        let protMinor = report[5]

        if let idx = receiverPairedDevices.firstIndex(where: { $0.slot == devIdx }) {
            receiverPairedDevices[idx].isConnected = true
            receiverPairedDevices[idx].protocolMajor = protMajor
            receiverPairedDevices[idx].protocolMinor = protMinor
            receiverPairedDevices[idx].lastError = nil
        }

        LogiDebugPanel.log(device: deviceInfo.name, type: .info,
            message: "Slot \(devIdx): device connected (HID++ \(protMajor).\(protMinor))")
        checkPingPhaseComplete()
    }

    /// 检查 ping 阶段是否完成
    private func checkPingPhaseComplete() {
        guard pendingSlotPings.isEmpty && receiverEnumPhase == 1 else { return }
        finishPingPhase()
    }

    /// 完成 ping 阶段, 进入 info 查询阶段
    private func finishPingPhase() {
        receiverEnumPhase = 2
        let connectedSlots = receiverPairedDevices.filter { $0.isConnected }
        LogiDebugPanel.log("[\(deviceInfo.name)] Ping complete: \(connectedSlots.count)/6 slots connected")

        guard !connectedSlots.isEmpty else {
            receiverEnumPhase = 0
            LogiDebugPanel.log("[\(deviceInfo.name)] No devices found on receiver")
            // 无设备 -> 不会进 peripheral discovery, 此处必须清 inflight 防止 spinner 一直转.
            setDiscoveryInFlight(false)
            // Receiver dongle 本身的握手 = slot ping 完成.
            handshakeComplete = true
            NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
            return
        }

        // 查询已连接设备的详细信息 (register 0xB5, 可能在 Bolt receiver 上失败).
        // 巡检游标默认选择需要 deviceType 才能 prefer-mouse, 因此推迟到 device-info 到齐
        // (或超时) 后再选一次, 避免像旧逻辑那样锁到编号最低的 slot (可能是键盘/另一只鼠标).
        pendingInitialTargetSelection = true
        pendingDeviceInfoSlots = Set(connectedSlots.map { $0.slot })
        for dev in connectedSlots {
            queryReceiverDeviceInfo(slot: dev.slot)
        }

        // 超时兜底: device-info 始终不回 (如 Bolt register 失败) 时,
        // chooseReceiverTargetSlot 在无类型信息下回退首个在线 slot, 不退化.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialTargetSelectionTimeout) { [weak self] in
            guard let self = self, self.pendingInitialTargetSelection else { return }
            LogiDebugPanel.log("[\(self.deviceInfo.name)] Device-info wait timed out; selecting target with known types")
            self.selectInitialReceiverTargetAndDiscover()
        }

        // Receiver dongle 本身的握手 = slot ping 完成. discovery 保持 inflight 直到选定 target.
        handshakeComplete = true
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
    }

    /// device-info 到齐或超时后, 选定巡检游标并启动 feature discovery (只执行一次).
    private func selectInitialReceiverTargetAndDiscover() {
        guard pendingInitialTargetSelection else { return }
        pendingInitialTargetSelection = false
        pendingDeviceInfoSlots.removeAll()

        guard let inspectionSlot = Self.chooseReceiverTargetSlot(devices: receiverPairedDevices) else {
            // 选择窗口内全部断开 -> 无目标, 清 inflight 防止 spinner 卡住.
            receiverEnumPhase = 0
            LogiDebugPanel.log("[\(deviceInfo.name)] No connected devices at target selection")
            setDiscoveryInFlight(false)
            NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
            return
        }

        // 接管集合: 已连接 + 鼠标 + 有绑定的 slot 各自 discovery+divert 常驻接管.
        // 绑定当前是全局的(UsageRegistry 单一 aggregate), 有任一绑定则所有鼠标进入接管集.
        let bindingsExist = !LogiCenter.shared.registry.aggregatedCacheIsEmpty
        let divertSlots = Self.receiverDivertSlots(devices: receiverPairedDevices) { _ in bindingsExist }

        // 巡检 slot 始终发现(面板要显示其 features)且排最后, 让路由游标最终停靠它;
        // 其余接管 slot 在前, 只做 discovery+divert, 不做可选功能探测(§4.3).
        receiverInspectionSlot = inspectionSlot
        var queue = divertSlots.filter { $0 != inspectionSlot }
        queue.append(inspectionSlot)

        let selected = receiverPairedDevices.first(where: { $0.slot == inspectionSlot })
        LogiDebugPanel.log("[\(deviceInfo.name)] Takeover sweep: divert=\(divertSlots) inspection=\(inspectionSlot)(\(selected?.deviceTypeName ?? "--")) queue=\(queue)")
        startReceiverDivertSweep(queue: queue)
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
    }

    // MARK: - Receiver Divert Sweep (§3.1 串行逐 slot 发现)

    /// 启动接管 sweep: 逐 slot 串行 discovery+divert. 一次只发现一个 slot,
    /// 满足 IRoot 发现响应不带 featureId 的串行约束(§3.1).
    private func startReceiverDivertSweep(queue: [UInt8]) {
        receiverSweepActive = true
        pendingDivertSlots = queue
        discoverNextSweepSlot()
    }

    /// 取队首 slot 开始其 discovery; 队空则收尾.
    private func discoverNextSweepSlot() {
        guard !pendingDivertSlots.isEmpty else {
            finishReceiverSweep()
            return
        }
        let slot = pendingDivertSlots.removeFirst()
        deviceIndex = slot
        receiverOptionalProbedSlots.remove(slot)  // 全新发现 -> 可选功能允许重探
        // 全新发现: 清该 slot 的 per-slot 发现状态(startup 本为默认, 显式清以支持 Phase 4 重扫).
        featureIndex.removeAll()
        discoveredControls.removeAll()
        reprogInitComplete = false
        reprogControlCount = 0
        reprogQueryIndex = 0
        reportingQueryIndex = 0
        controlInfoRetryCounts.removeAll()
        setDiscoveryInFlight(true)
        let selected = receiverPairedDevices.first(where: { $0.slot == slot })
        let tag = "[\(deviceInfo.name):slot\(slot)]"
        LogiDebugPanel.log("\(tag) Sweep discovery (\(selected?.deviceTypeName ?? "--")); \(pendingDivertSlots.count) slot(s) queued after")
        startFreshDiscovery(tag: tag)
    }

    /// 单 slot discovery 走到终点(divert 成功 / 无 REPROG / 0 控件)时调用.
    /// 巡检 slot 完成时探测其可选功能(§4.3, 与队列顺序无关); 队列还有 slot 则发现下一个,
    /// 否则收尾. 手动 rediscover(sweep 未激活)不进此路径. 全部离散事件驱动, 无周期活动.
    private func receiverSlotDiscoveryDidFinish(didDivert: Bool) {
        // 非 sweep 发现终点(无 REPROG / 0 控件的手动 rediscover)也要排空热插拔队列.
        guard receiverSweepActive else { pumpPendingDivertQueue(); return }
        let slot = deviceIndex
        // 防快速切换(flap)竞态: 若该 slot 在发现过程中已断开, 不标记 managed, 否则重连时会被
        // "已 managed -> ignore" 挡住而不再重新 divert. 断开后重连会由 0x41 重新触发 takeover.
        let stillConnected = receiverPairedDevices.first(where: { $0.slot == slot })?.isConnected ?? false
        if didDivert && stillConnected {
            // 只接管像鼠标的 slot (有标准 Left/Right 点击); 键盘/数字键盘/演示器不进接管集 (计划 §8).
            // 类型不可知的接收器上据实际发现的控件判定. 非鼠标撤销 applyUsage 可能下发的 divert,
            // 恢复其原生功能 (通常 divertedCIDs 为空, 即无操作).
            if slotLooksLikeMouse(slot) {
                receiverExcludedSlots.remove(slot)
                receiverManagedSlots.insert(slot)
            } else {
                receiverExcludedSlots.insert(slot)
                undivertCurrentSlotControls(reason: "not a mouse")
            }
        }
        if !pendingDivertSlots.isEmpty {
            discoverNextSweepSlot()
        } else {
            finishReceiverSweep()
        }
    }

    /// 撤销当前游标 slot 上已下发的 divert, 恢复其原生功能. 用于把非鼠标 slot 排除出接管集.
    private func undivertCurrentSlotControls(reason: String) {
        let toUndivert = divertedCIDs
        if let idx = featureIndex[Self.featureReprogV4] {
            for cid in toUndivert {
                setControlReporting(featureIndex: idx, cid: cid, divert: false)
            }
        }
        lastApplied.removeAll()
        divertedCIDs.removeAll()
        reprogInitComplete = false
        if !toUndivert.isEmpty {
            LogiDebugPanel.log("[\(deviceInfo.name)] Slot \(deviceIndex) excluded from takeover (\(reason)); undiverted \(toUndivert.count) control(s)")
        }
    }

    /// 该 slot 已发现的控件是否像鼠标: 有标准 Left(0x50)+Right(0x51)点击, 键盘没有.
    private func slotLooksLikeMouse(_ slot: UInt8) -> Bool {
        guard let controls = slotStates[slot]?.discoveredControls else { return false }
        return Self.controlsLookLikeMouse(cids: Set(controls.map { $0.cid }))
    }

    /// 纯判定: 一组已发现的 CID 是否像鼠标. 用于类型不可知的接收器(寄存器 0xB5 返 InvalidSubID,
    /// deviceType 恒为 0): sweep 后据实际控件把巡检游标落到真正的鼠标, 无需额外 HID++ 流量.
    static func controlsLookLikeMouse(cids: Set<UInt16>) -> Bool {
        return cids.contains(0x0050) && cids.contains(0x0051)  // Left + Right click
    }

    private func finishReceiverSweep() {
        receiverSweepActive = false
        // 巡检游标: 优先落到真正的鼠标(据发现的控件判定, 键盘无 Left/Right); 无鼠标回退预选 slot.
        // 修类型不可知接收器上"游标回退到键盘, 面板默认显示键盘"的问题.
        let mouseSlot = receiverManagedSlots.sorted().first(where: { slotLooksLikeMouse($0) })
        deviceIndex = mouseSlot ?? receiverInspectionSlot ?? deviceIndex
        // 在最终巡检的那台(鼠标)探测可选功能(haptic/scrollForce 等). 移到此处(而非逐 slot)
        // 才能只探测巡检的鼠标而非 sweep 最后一个 slot. probeOptionalFeatures 自带 once 守卫.
        receiverOptionalProbedSlots.insert(deviceIndex)  // 巡检游标那台已探, inspectSlot 不重探
        probeOptionalFeatures()
        LogiDebugPanel.log("[\(deviceInfo.name)] Takeover sweep complete: managed=\(receiverManagedSlots.sorted()) cursor=\(deviceIndex)\(mouseSlot != nil ? " (mouse)" : "")")
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
        // sweep 结束后再排空一次: 消费其间因 0x41 新入队的 slot.
        pumpPendingDivertQueue()
    }

    /// 处理 receiver register 响应
    private func handleReceiverRegisterResponse(_ report: UnsafeBufferPointer<UInt8>) {
        let register = report[3]

        if register == Self.receiverPairingInfo {
            let entityIdx = report[4]  // 0-based
            let infoType = report[5]
            let slot = entityIdx + 1

            guard let idx = receiverPairedDevices.firstIndex(where: { $0.slot == slot }) else { return }

            if infoType == Self.pairingInfoDeviceInfo && report.count > 10 {
                // [entityIdx, 0x20, destId, reportInterval, wirelessPID_hi, wirelessPID_lo, deviceType, ...]
                receiverPairedDevices[idx].wirelessPID = (UInt16(report[8]) << 8) | UInt16(report[9])
                receiverPairedDevices[idx].deviceType = report[10]
                LogiDebugPanel.log(device: deviceInfo.name, type: .info,
                    message: "Slot \(slot) info: type=\(receiverPairedDevices[idx].deviceTypeName) wirelessPID=\(String(format: "0x%04X", receiverPairedDevices[idx].wirelessPID))")
                // 巡检游标默认选择等待 device-info: 该 slot 类型已知, 若全部到齐则立即选定.
                if pendingInitialTargetSelection {
                    pendingDeviceInfoSlots.remove(slot)
                    if pendingDeviceInfoSlots.isEmpty {
                        selectInitialReceiverTargetAndDiscover()
                    }
                } else if slotStates[slot]?.reprogInitComplete == true && !LogiCenter.shared.isRecording {
                    // P1-3: 延迟到达的 wirelessPID 身份信息就绪后, 为该已初始化槽位重新对账设备过滤投影
                    let codes = LogiCenter.shared.registry.codesForDevice(
                        effectiveInputDevice(forSlot: slot),
                        alternateDevice: deviceInfo
                    )
                    withScopedSlot(slot) {
                        applyUsageToCurrentSlot(codes)
                    }
                }
            } else if infoType == Self.pairingInfoDeviceName && report.count > 7 {
                // [entityIdx, 0x40, nameLen, char0, char1, ...]
                let nameLen = min(Int(report[6]), report.count - 7)
                if nameLen > 0 {
                    let nameBytes = Array(report[7..<(7 + nameLen)])
                    receiverPairedDevices[idx].name = String(bytes: nameBytes, encoding: .utf8) ?? ""
                    LogiDebugPanel.log(device: deviceInfo.name, type: .info,
                        message: "Slot \(slot) name: \"\(receiverPairedDevices[idx].name)\"")
                }
            }

            NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
        }
    }

    /// 处理设备连接/断开通知 (sub-ID 0x41)
    private func handleDeviceConnectionNotification(_ report: UnsafeBufferPointer<UInt8>) {
        let devIdx = report[1]
        let protocolType = report.count > 3 ? report[3] : 0
        let devInfo = report.count > 4 ? report[4] : 0
        let connected = (devInfo & 0x40) == 0  // bit 6 = 0: link established

        LogiDebugPanel.log(device: deviceInfo.name, type: .info,
            message: "Device \(connected ? "connected" : "disconnected") on slot \(devIdx) (protocol=\(String(format: "0x%02X", protocolType)))")

        if devIdx >= 1 && devIdx <= 6 {
            if let idx = receiverPairedDevices.firstIndex(where: { $0.slot == devIdx }) {
                receiverPairedDevices[idx].isConnected = connected
            } else {
                // 自动追加 (如果枚举尚未运行)
                var dev = ReceiverPairedDevice(slot: devIdx)
                dev.isConnected = connected
                receiverPairedDevices.append(dev)
                receiverPairedDevices.sort { $0.slot < $1.slot }
            }

            // 多设备热插拔(Phase 4): 每个 slot 的 0x41 各自决策, 不再单目标抢占式 retarget.
            let dev = receiverPairedDevices.first(where: { $0.slot == devIdx })
            let bindingsExist = !LogiCenter.shared.registry.aggregatedCacheIsEmpty
            let isDivertCandidate = connected
                && !Self.receiverNonDivertDeviceTypes.contains(dev?.deviceType ?? 0)
                && bindingsExist
            let action = Self.receiverSlotConnectionAction(
                slot: devIdx,
                connected: connected,
                isDivertCandidate: isDivertCandidate,
                alreadyManaged: receiverManagedSlots.contains(devIdx)
            )
            LogiDebugPanel.log(
                "[\(deviceInfo.name)] SlotConnection slot=\(devIdx) connected=\(connected) candidate=\(isDivertCandidate) managed=\(receiverManagedSlots.contains(devIdx)) -> \(action)"
            )

            switch action {
            case .ignore:
                break
            case .takeover(let slot):
                scheduleReceiverSlotTakeover(slot: slot)
            case .release(let slot):
                cancelReceiverSlotTakeoverDebounce(slot: slot)
                handleReceiverSlotRelease(slot: slot)
            }
            NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
        }
    }

    /// 初始枚举时设备可能仍在休眠且之后不补发 0x41. 第一条真实 peripheral 报文将 slot
    /// 标记为在线并直接复用现有 takeover 队列; 已在线 slot 的后续报文不会重复触发.
    private func handleReceiverPeripheralActivity(slot: UInt8) -> Bool {
        guard slot >= 1 && slot <= 6, handshakeComplete, receiverEnumPhase != 1 else { return false }

        guard let idx = receiverPairedDevices.firstIndex(where: { $0.slot == slot }) else { return false }
        let wasConnected = receiverPairedDevices[idx].isConnected
        guard !wasConnected else { return false }

        receiverPairedDevices[idx].isConnected = true
        receiverPairedDevices[idx].lastError = nil

        let device = receiverPairedDevices.first(where: { $0.slot == slot })
        let bindingsExist = !LogiCenter.shared.registry.aggregatedCacheIsEmpty
        let isDivertCandidate = !Self.receiverNonDivertDeviceTypes.contains(device?.deviceType ?? 0)
            && bindingsExist
        let action = Self.receiverPeripheralActivityAction(
            slot: slot,
            wasConnected: wasConnected,
            isDivertCandidate: isDivertCandidate,
            alreadyManaged: receiverManagedSlots.contains(slot)
        )
        LogiDebugPanel.log(
            "[\(deviceInfo.name)] Inferred slot \(slot) connection from peripheral activity; candidate=\(isDivertCandidate) -> \(action)"
        )
        NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)

        if case .takeover(let takeoverSlot) = action {
            scheduleReceiverSlotTakeover(slot: takeoverSlot)
            return true
        }
        return false
    }

    /// 去抖调度 takeover: 每次 0x41 连接重置定时器, 该 slot 稳定在线 debounce 窗口后才真正接管.
    /// 疯狂快切期间连接/断开成对到达, 定时器被反复取消, 一次发现都不触发.
    private func scheduleReceiverSlotTakeover(slot: UInt8) {
        receiverTakeoverDebounce[slot]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.receiverTakeoverDebounce[slot] = nil
            // 去抖窗口结束时仍在线且仍未接管才真正 takeover.
            let connected = self.receiverPairedDevices.first(where: { $0.slot == slot })?.isConnected ?? false
            guard connected, !self.receiverManagedSlots.contains(slot) else { return }
            self.handleReceiverSlotTakeover(slot: slot)
        }
        receiverTakeoverDebounce[slot] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.receiverTakeoverDebounceDelay, execute: item)
    }

    private func cancelReceiverSlotTakeoverDebounce(slot: UInt8) {
        receiverTakeoverDebounce[slot]?.cancel()
        receiverTakeoverDebounce[slot] = nil
    }

    /// 某接管 slot 断开: 只释放该 slot 的按键状态、pending ACK 与 reassert, 不动别的 slot.
    private func handleReceiverSlotRelease(slot: UInt8) {
        receiverManagedSlots.remove(slot)
        receiverExcludedSlots.remove(slot)
        pendingDivertSlots.removeAll { $0 == slot }
        cancelDivertReassertion(forSlot: slot)
        cancelPrimaryUndivertRetries(forSlot: slot)
        clearPendingSetControlReportingAcks(forSlot: slot)
        // scoped 到该 slot 释放其 per-slot 状态 (buttonStateTracker/divertedCIDs/lastApplied 均按 slot).
        let saved = deviceIndex
        deviceIndex = slot
        releaseAllActiveButtonState(reason: "slot \(slot) disconnected", cancelReason: .cancelDeviceDisconnect)
        reprogInitComplete = false
        lastApplied.removeAll()
        divertedCIDs.removeAll()
        deviceIndex = saved
        LogiDebugPanel.log("[\(deviceInfo.name)] Slot \(slot) disconnected; released takeover state (managed=\(receiverManagedSlots.sorted()))")
    }

    /// 某 divert 候选 slot(重新)连接: 若缺失 wirelessPID 同步补查设备信息, 入接管队列并尝试排空.
    private func handleReceiverSlotTakeover(slot: UInt8) {
        if let paired = receiverPairedDevices.first(where: { $0.slot == slot }), paired.wirelessPID == 0 {
            queryReceiverDeviceInfo(slot: slot)
        }
        // 已排队 / 正在发现该 slot -> 不重复.
        if pendingDivertSlots.contains(slot) { return }
        if receiverSweepActive && deviceIndex == slot { return }
        pendingDivertSlots.append(slot)
        LogiDebugPanel.log("[\(deviceInfo.name)] Slot \(slot) (re)connected; queued for takeover")
        pumpPendingDivertQueue()
    }

    /// 排空接管队列: 若有待接管 slot 且当前无发现在飞, 起 sweep 逐个消费(§3.1 串行).
    /// 必须在每个发现/上报查询终点调用, 保证热插拔期间入队的 slot 最终一定被处理 ——
    /// 不能只靠 receiverSweepActive, 否则"入队时正好有非 sweep 发现在飞"的 slot 会被永久搁置
    /// (真机复现: mx4 重连时被 queued 后从未 discovery, 拇指键退回原生鼠标键).
    private func pumpPendingDivertQueue() {
        guard !receiverSweepActive, !pendingDivertSlots.isEmpty else { return }
        // getFeature 在飞用 pendingDiscovery(权威集)判定, 不用 discoveryTimer != nil ——
        // 后者曾因完成后漏置 nil 变成"已失效但非 nil"永远误判在飞, 把 pump 毒死(见 29f3bd1).
        let anyDiscoveryInFlight = hasPendingDiscovery
            || controlInfoQueryTimer != nil || reportingQueryTimer != nil
        guard !anyDiscoveryInFlight else { return }
        LogiDebugPanel.log("[\(deviceInfo.name)] Draining takeover queue \(pendingDivertSlots)")
        receiverSweepActive = true
        discoverNextSweepSlot()
    }

    // MARK: - Report Decoding (for debug panel)

    private func decodeRequest(featureIndex: UInt8, functionId: UInt8, params: [UInt8]) -> String {
        if featureIndex == 0x00 && functionId == 0 && params.count >= 2 {
            let featId = (UInt16(params[0]) << 8) | UInt16(params[1])
            let name = HIDPPInfo.featureNames[featId]?.0 ?? "0x\(String(format: "%04X", featId))"
            return "IRoot.GetFeature(\(name))"
        }
        if featureIndex == 0x00 && functionId == 1 {
            return "IRoot.Ping (GetProtocolVersion)"
        }
        if let reprogIdx = self.featureIndex[Self.featureReprogV4], featureIndex == reprogIdx {
            switch functionId {
            case 0: return "REPROG.GetControlCount()"
            case 1:
                let idx = params.first.map { "\($0)" } ?? "?"
                return "REPROG.GetControlInfo(index=\(idx))"
            case 2:
                if params.count >= 2 {
                    let cid = (UInt16(params[0]) << 8) | UInt16(params[1])
                    return "REPROG.GetControlReporting(CID=\(String(format: "0x%04X", cid)) \(LogiCIDDirectory.name(forCID: cid)))"
                }
                return "REPROG.GetControlReporting"
            case 3:
                if params.count >= 3 {
                    let cid = (UInt16(params[0]) << 8) | UInt16(params[1])
                    let cidName = LogiCIDDirectory.name(forCID: cid)
                    let divert = params[2] & 0x01 != 0
                    return "REPROG.SetControlReporting(CID=\(String(format: "0x%04X", cid)) \(cidName), divert=\(divert ? "ON" : "OFF"))"
                }
                return "REPROG.SetControlReporting"
            default: return "REPROG.func\(functionId)"
            }
        }
        if let hapticIdx = self.featureIndex[Self.featureHaptic], featureIndex == hapticIdx {
            switch functionId {
            case 0: return "HAPTIC.GetCapabilities()"
            case 1: return "HAPTIC.GetState()"
            case 2:
                if params.count >= 2 {
                    return "HAPTIC.SetState(\(params[0] & 0x01 != 0 ? "on" : "off"), level=\(params[1]))"
                }
                return "HAPTIC.SetState"
            case 4:
                let name = params.first.flatMap { id in
                    HIDPPInfo.hapticWaveforms.first(where: { $0.id == id })?.name
                } ?? "?"
                return "HAPTIC.PlayWaveform(\(name))"
            default: return "HAPTIC.func\(functionId)"
            }
        }
        if let dpiIdx = self.featureIndex[Self.featureAdjustableDPI], featureIndex == dpiIdx {
            switch functionId {
            case 0: return "DPI.GetSensorCount()"
            case 1: return "DPI.GetSensorDpiList()"
            case 2: return "DPI.GetSensorDpi()"
            case 3:
                if params.count >= 3 {
                    let target = (UInt16(params[1]) << 8) | UInt16(params[2])
                    return "DPI.SetSensorDpi(\(target))"
                }
                return "DPI.SetSensorDpi"
            default: return "DPI.func\(functionId)"
            }
        }
        return "Feature[0x\(String(format: "%02X", featureIndex))].func\(functionId)"
    }

    private func decodeReport(_ report: UnsafeBufferPointer<UInt8>) -> String {
        guard report.count >= 7 else { return "short report" }
        let devIdx = report[1]
        let featIdx = report[2]
        let funcId = report[3] >> 4
        let softwareId = report[3] & 0x0F

        // HID++ 1.0 error (sub-ID 0x8F)
        if connectionMode == .receiver && featIdx == Self.hidpp10ErrorMsg {
            let errorSubId = report[3]
            let errorCode = report.count > 5 ? report[5] : 0
            let hidpp10ErrNames: [UInt8: String] = [
                0x01: "InvalidSubID", 0x02: "InvalidAddress", 0x03: "InvalidValue",
                0x04: "ConnectFailed", 0x05: "TooManyDevices", 0x06: "AlreadyExists",
                0x07: "Busy", 0x08: "UnknownDevice", 0x09: "ResourceError",
            ]
            let errName = hidpp10ErrNames[errorCode] ?? "0x\(String(format: "%02X", errorCode))"
            return "HID++ 1.0 ERROR: dev=\(String(format: "0x%02X", devIdx)) subId=\(String(format: "0x%02X", errorSubId)) err=\(errName)"
        }

        // HID++ 1.0 register response from receiver
        if connectionMode == .receiver && devIdx == 0xFF &&
           (featIdx == Self.hidpp10GetRegister || featIdx == Self.hidpp10GetLongRegister) {
            let regAddr = report[3]
            let regName: String
            switch regAddr {
            case Self.receiverPairingInfo: regName = "PairingInfo"
            case 0x00: regName = "Notifications"
            case 0x02: regName = "ConnectionState"
            default: regName = "0x\(String(format: "%02X", regAddr))"
            }
            return "Register \(featIdx == Self.hidpp10GetLongRegister ? "GET_LONG" : "GET"): \(regName)"
        }

        // Device connection notification (sub-ID 0x41)
        if connectionMode == .receiver && featIdx == Self.hidpp10DeviceConnection {
            let devInfo = report.count > 4 ? report[4] : 0
            let connected = (devInfo & 0x40) == 0
            return "DeviceConnection: slot=\(devIdx) \(connected ? "CONNECTED" : "DISCONNECTED")"
        }

        if featIdx == Self.hidppErrorFeatureIdx {
            let errCode = report.count > 6 ? report[6] : 0
            let errName = HIDPPInfo.errorNames[errCode] ?? "0x\(String(format: "%02X", errCode))"
            return "HID++ ERROR: \(errName)"
        }
        if featIdx == 0x00 {
            if funcId == 0 {
                let idx = report[4]
                return idx == 0 ? "IRoot: feature not found" : "IRoot: feature at index 0x\(String(format: "%02X", idx))"
            }
            if funcId == 1 {
                return "IRoot: protocol \(report[4]).\(report[5])"
            }
        }
        if let reprogIdx = featureIndex[Self.featureReprogV4], featIdx == reprogIdx {
            if funcId == 0 && softwareId == 0x00 {
                var cids: [String] = []
                var offset = 4
                while offset + 1 < report.count {
                    let cid = (UInt16(report[offset]) << 8) | UInt16(report[offset + 1])
                    if cid == 0 { break }
                    let name = LogiCIDDirectory.name(forCID: cid)
                    cids.append("\(String(format: "0x%04X", cid))(\(name))")
                    offset += 2
                }
                return cids.isEmpty ? "BUTTON EVENT: all released" : "BUTTON EVENT: \(cids.joined(separator: " + "))"
            }
            if funcId == 0 && softwareId == 0x01 {
                return reprogInitComplete
                    ? "REPROG.ControlCount response = \(report[4])"
                    : "REPROG.ControlCount = \(report[4])"
            }
            if !reprogInitComplete && funcId == 0 {
                return "REPROG.func0 swid=\(softwareId) ignored during init"
            }
            if funcId == 1 {
                let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
                let name = LogiCIDDirectory.name(forCID: cid)
                return "REPROG.ControlInfo: CID=\(String(format: "0x%04X", cid)) (\(name))"
            }
            if funcId == 2 && report.count >= 9 {
                let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
                let rFlags = report[6]
                let tCID = (UInt16(report[7]) << 8) | UInt16(report[8])
                let cidName = LogiCIDDirectory.name(forCID: cid)
                var parts: [String] = []
                if rFlags & 0x01 != 0 { parts.append("tmpDvrt") }
                if rFlags & 0x02 != 0 { parts.append("pstDvrt") }
                if rFlags & 0x04 != 0 { parts.append("tmpRemap") }
                if rFlags & 0x08 != 0 { parts.append("pstRemap") }
                let fStr = parts.isEmpty ? "none" : parts.joined(separator: ",")
                let tStr = tCID != cid && tCID != 0 ? " -> \(LogiCIDDirectory.name(forCID: tCID))" : ""
                return "REPROG.GetReporting(\(cidName)): \(fStr)\(tStr)"
            }
            if funcId == 3 {
                if let ack = Self.parseSetControlReportingAck(report) {
                    let cidName = LogiCIDDirectory.name(forCID: ack.cid)
                    let divert = ack.temporaryDivertEnabled ? "ON" : "OFF"
                    return "REPROG.SetControlReporting ACK: CID=\(String(format: "0x%04X", ack.cid)) (\(cidName)) divert=\(divert)"
                }
                return "REPROG.SetControlReporting ACK"
            }
        }
        // Haptic responses
        if let hapticIdx = featureIndex[Self.featureHaptic], featIdx == hapticIdx {
            switch funcId {
            case 0:
                if let mask = Self.parseHapticCapabilitiesMask(report) {
                    let count = HIDPPInfo.hapticWaveforms.filter { (mask >> UInt32($0.id)) & 1 != 0 }.count
                    return "HAPTIC.Capabilities: \(count) waveforms, mask=0x\(String(format: "%08X", mask))"
                }
                return "HAPTIC.Capabilities"
            case 1:
                if let s = Self.parseHapticState(report) {
                    return "HAPTIC.State: \(s.enabled ? "on" : "off"), level=\(s.level)\(s.fourLevelsOnly ? " (4-level)" : "")"
                }
                return "HAPTIC.State"
            case 2: return "HAPTIC.SetState ACK"
            case 4: return "HAPTIC.PlayWaveform ACK"
            default: return "HAPTIC.func\(funcId) response"
            }
        }
        // Scroll Force (0x2111) responses
        if let sfIdx = featureIndex[Self.featureSmartShiftEnhanced], featIdx == sfIdx {
            switch funcId {
            case 0:
                if let tunable = Self.parseScrollForceTunableTorque(report) {
                    return "ScrollForce.Capabilities: tunable torque \(tunable ? "yes" : "no")"
                }
                return "ScrollForce.Capabilities"
            case 1:
                if let status = Self.parseScrollForceStatus(report) {
                    return "ScrollForce.Status: mode=\(status.mode), torque=\(status.torque)"
                }
                return "ScrollForce.Status"
            case 2: return "ScrollForce.SetState ACK"
            default: return "ScrollForce.func\(funcId) response"
            }
        }
        // Force Sensing (0x19C0) responses
        if let fsIdx = featureIndex[Self.featureForceSensing], featIdx == fsIdx {
            switch funcId {
            case 0: return "ForceSensing.ButtonCount"
            case 1:
                if let info = Self.parseForceSensingInfo(report) {
                    return "ForceSensing.Info: changeable=\(info.changeable), range=\(info.minValue)-\(info.maxValue), default=\(info.defaultValue)"
                }
                return "ForceSensing.Info"
            case 2:
                if let current = Self.parseForceSensingCurrent(report) {
                    return "ForceSensing.Current: \(current)"
                }
                return "ForceSensing.Current"
            case 3: return "ForceSensing.SetConfig ACK"
            default: return "ForceSensing.func\(funcId) response"
            }
        }

        // SmartShift or other feature notifications
        if let name = findFeatureName(forIndex: featIdx) {
            return "\(name) notification (func=\(funcId))"
        }
        return "Feature[0x\(String(format: "%02X", featIdx))].func\(funcId)"
    }

    private func findFeatureName(forIndex idx: UInt8) -> String? {
        for (featId, featIdx) in featureIndex {
            if featIdx == idx {
                return HIDPPInfo.featureNames[featId]?.0
            }
        }
        return nil
    }

    // MARK: - Logi Action Execution (按 slot 隔离存放在 PerSlotState 中)

    private var pendingSmartShiftToggle: PerSlotState.PendingSmartShiftToggle? {
        get { slotStates[deviceIndex]?.pendingSmartShiftToggle }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingSmartShiftToggle = newValue }
    }
    private var pendingDPICycle: (featureIndex: UInt8, direction: Direction)? {
        get { slotStates[deviceIndex]?.pendingDPICycle }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingDPICycle = newValue }
    }
    private var pendingDPIListQuery: (featureIndex: UInt8, direction: Direction)? {
        get { slotStates[deviceIndex]?.pendingDPIListQuery }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingDPIListQuery = newValue }
    }
    private var currentDPI: UInt16 {
        get { slotStates[deviceIndex]?.currentDPI ?? 0 }
        set { slotStates[deviceIndex, default: PerSlotState()].currentDPI = newValue }
    }
    private var dpiSteps: [UInt16] {
        get { slotStates[deviceIndex]?.dpiSteps ?? [] }
        set { slotStates[deviceIndex, default: PerSlotState()].dpiSteps = newValue }
    }
    private var dpiStepSize: UInt16 {
        get { slotStates[deviceIndex]?.dpiStepSize ?? 0 }
        set { slotStates[deviceIndex, default: PerSlotState()].dpiStepSize = newValue }
    }
    private var pendingHiResScrollToggle: Bool {
        get { slotStates[deviceIndex]?.pendingHiResScrollToggle ?? false }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingHiResScrollToggle = newValue }
    }
    private var pendingScrollInvertToggle: Bool {
        get { slotStates[deviceIndex]?.pendingScrollInvertToggle ?? false }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingScrollInvertToggle = newValue }
    }
    private var pendingThumbWheelToggle: Bool {
        get { slotStates[deviceIndex]?.pendingThumbWheelToggle ?? false }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingThumbWheelToggle = newValue }
    }
    private var pendingPointerSpeedCycle: Bool {
        get { slotStates[deviceIndex]?.pendingPointerSpeedCycle ?? false }
        set { slotStates[deviceIndex, default: PerSlotState()].pendingPointerSpeedCycle = newValue }
    }

    /// SmartShift 切换: 优先使用 0x2111 (SmartShift Enhanced, MX Anywhere 3/3S, MX Master 3S/4),
    /// 不支持时回退 0x2110 (传统 SmartShift).
    func executeSmartShiftToggle() {
        if let idx = featureIndex[Self.featureSmartShiftEnhanced] {
            toggleSmartShiftEnhanced(featureIndex: idx)
            return
        }
        if let idx = featureIndex[Self.featureSmartShift] {
            toggleSmartShiftLegacy(featureIndex: idx)
            return
        }
        discoverFeature(featureId: Self.featureSmartShiftEnhanced) { [weak self] enhancedIdx in
            guard let self else { return }
            if let enhancedIdx {
                self.recordDiscoveredFeature(Self.featureSmartShiftEnhanced, at: enhancedIdx, persistCache: true)
                self.toggleSmartShiftEnhanced(featureIndex: enhancedIdx)
                return
            }
            self.discoverFeature(featureId: Self.featureSmartShift) { [weak self] legacyIdx in
                guard let self, let legacyIdx else {
                    LogiDebugPanel.log("[\(self?.deviceInfo.name ?? "?")] SmartShift feature not supported")
                    return
                }
                self.recordDiscoveredFeature(Self.featureSmartShift, at: legacyIdx, persistCache: true)
                self.toggleSmartShiftLegacy(featureIndex: legacyIdx)
            }
        }
    }

    private func toggleSmartShiftLegacy(featureIndex: UInt8) {
        // 0x2110 getRatchetControlMode: function 0 -> byte[4] = wheelMode (1=freewheel, 2=ratchet)
        pendingSmartShiftToggle = .legacy(featureIndex: featureIndex)
        sendRequest(featureIndex: featureIndex, functionId: 0)
    }

    private func toggleSmartShiftEnhanced(featureIndex: UInt8) {
        // 0x2111 getRatchetControlMode: function 1 -> byte[4] = wheelMode (1=freewheel, 2=ratchet)
        pendingSmartShiftToggle = .enhanced(featureIndex: featureIndex)
        sendRequest(featureIndex: featureIndex, functionId: 1)
    }

    /// DPI 循环
    func executeDPICycle(direction: Direction) {
        // AdjustableDPI feature ID = 0x2201
        let dpiFeatureId = Self.featureAdjustableDPI
        if let idx = featureIndex[dpiFeatureId] {
            cycleDPI(featureIndex: idx, direction: direction)
        } else {
            discoverFeature(featureId: dpiFeatureId) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    LogiDebugPanel.log("[\(self?.deviceInfo.name ?? "?")] AdjustableDPI feature not supported")
                    return
                }
                self.recordDiscoveredFeature(dpiFeatureId, at: idx, persistCache: true)
                self.cycleDPI(featureIndex: idx, direction: direction)
            }
        }
    }

    private static func parseSensorDPIList(_ report: UnsafeBufferPointer<UInt8>) -> (steps: [UInt16], stepSize: UInt16) {
        // 从 byte[5] 开始读取 UInt16 值序列 (byte[4]=sensorIdx)
        // Solaar 规则: 值 > 0xE000 是步进标记 (step = value - 0xE000)
        // 格式: [minDPI, 0xE000+step, maxDPI, 0x0000(end)]
        // 或: [dpi1, dpi2, dpi3, ..., 0x0000] (离散列表)
        var values: [UInt16] = []
        var step: UInt16 = 0
        var offset = 5
        while offset + 1 < report.count {
            let val = (UInt16(report[offset]) << 8) | UInt16(report[offset + 1])
            if val == 0 { break }
            if val > 0xE000 {
                step = val - 0xE000
            } else {
                values.append(val)
            }
            offset += 2
        }

        if step > 0 && values.count >= 2 {
            let dpiMin = values[0]
            let dpiMax = values[1]
            var expanded: [UInt16] = []
            if dpiMin <= dpiMax {
                expanded.reserveCapacity(Int((dpiMax - dpiMin) / step) + 1)
                var dpi = dpiMin
                while dpi <= dpiMax {
                    expanded.append(dpi)
                    if dpi > dpiMax - step { break }
                    dpi += step
                }
            }
            return (expanded, step)
        }
        return (values, 0)
    }

    private static func parseSensorDPI(_ report: UnsafeBufferPointer<UInt8>) -> UInt16? {
        guard report.count >= 7 else { return nil }
        return (UInt16(report[5]) << 8) | UInt16(report[6])
    }

    #if DEBUG
    internal static func parseSensorDPIListForTests(_ bytes: [UInt8]) -> (steps: [UInt16], stepSize: UInt16) {
        return bytes.withUnsafeBufferPointer { parseSensorDPIList($0) }
    }

    internal func discoverFeatureForTests(featureId: UInt16, completion: @escaping (UInt8?) -> Void) {
        discoverFeature(featureId: featureId, completion: completion)
    }

    /// Non-mutating hardware DPI probe for real-device integration tests.
    /// Reads sensor DPI list (if not cached) and fresh current DPI from hardware (0x2201 fn1/fn2).
    internal func probeDPIStateForTests(
        timeout: TimeInterval = 5.0,
        completion: @escaping (DebugDPIProbeResult) -> Void
    ) {
        cancelDebugDPIProbes()
        let dpiFeatureId = Self.featureAdjustableDPI
        let beginProbe: (UInt8) -> Void = { [weak self] idx in
            guard let self else {
                completion(DebugDPIProbeResult(supported: false, currentDPI: 0, steps: [], stepSize: 0))
                return
            }
            self.scheduleDebugDPIProbeTimeout(timeout) { [weak self] in
                guard let self else { return }
                let listCompletion = self.pendingDebugDPIListProbe?.completion
                let readCompletion = self.pendingDebugDPIReadProbe?.completion
                self.pendingDebugDPIListProbe = nil
                self.pendingDebugDPIReadProbe = nil
                let fallback = DebugDPIProbeResult(
                    supported: true,
                    currentDPI: self.currentDPI,
                    steps: self.dpiSteps,
                    stepSize: self.dpiStepSize
                )
                listCompletion?(fallback)
                readCompletion?(fallback)
            }
            if self.dpiSteps.isEmpty {
                self.pendingDebugDPIListProbe = (idx, completion)
                self.sendRequest(featureIndex: idx, functionId: 1, params: [0x00])
            } else {
                self.pendingDebugDPIReadProbe = (idx, completion)
                self.sendRequest(featureIndex: idx, functionId: 2, params: [0x00])
            }
        }

        if let idx = featureIndex[dpiFeatureId] {
            beginProbe(idx)
        } else {
            discoverFeature(featureId: dpiFeatureId) { [weak self] idx in
                guard let self, let idx else {
                    completion(DebugDPIProbeResult(supported: false, currentDPI: 0, steps: [], stepSize: 0))
                    return
                }
                self.recordDiscoveredFeature(dpiFeatureId, at: idx, persistCache: true)
                beginProbe(idx)
            }
        }
    }

    /// Directly writes sensor DPI (0x2201 fn3) and waits for hardware ACK (used as safety restore in real-device tests).
    internal func setDPIForTests(
        _ dpi: UInt16,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        cancelDebugDPIProbes()
        let dpiFeatureId = Self.featureAdjustableDPI
        let sendSet: (UInt8) -> Void = { [weak self] idx in
            guard let self else {
                completion(false)
                return
            }
            self.pendingDebugDPISetProbe = (idx, dpi, completion)
            self.scheduleDebugDPIProbeTimeout(timeout) { [weak self] in
                guard let self else { return }
                let pending = self.pendingDebugDPISetProbe
                self.pendingDebugDPISetProbe = nil
                pending?.completion(false)
            }
            let ok = self.sendRequest(
                featureIndex: idx,
                functionId: 3,
                params: [0x00, UInt8(dpi >> 8), UInt8(dpi & 0xFF)]
            )
            if ok {
                self.currentDPI = dpi
            } else {
                self.debugDPIProbeTimer?.invalidate()
                self.debugDPIProbeTimer = nil
                let pending = self.pendingDebugDPISetProbe
                self.pendingDebugDPISetProbe = nil
                pending?.completion(false)
            }
        }

        if let idx = featureIndex[dpiFeatureId] {
            sendSet(idx)
        } else {
            discoverFeature(featureId: dpiFeatureId) { [weak self] idx in
                guard let self, let idx else {
                    completion(false)
                    return
                }
                self.recordDiscoveredFeature(dpiFeatureId, at: idx, persistCache: true)
                sendSet(idx)
            }
        }
    }

    private func scheduleDebugDPIProbeTimeout(_ timeout: TimeInterval, onTimeout: @escaping () -> Void) {
        debugDPIProbeTimer?.invalidate()
        debugDPIProbeTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.debugDPIProbeTimer = nil
            onTimeout()
        }
    }

    private func cancelDebugDPIProbes() {
        debugDPIProbeTimer?.invalidate()
        debugDPIProbeTimer = nil
        pendingDebugDPIListProbe = nil
        pendingDebugDPIReadProbe = nil
        pendingDebugDPISetProbe = nil
    }

    /// Non-mutating SmartShift mode probe (supports both 0x2111 Enhanced and 0x2110 legacy).
    internal func probeSmartShiftModeForTests(
        timeout: TimeInterval = 5.0,
        completion: @escaping (DebugSmartShiftProbeResult) -> Void
    ) {
        cancelDebugSmartShiftProbes()
        let beginProbe: (UInt8, Bool) -> Void = { [weak self] idx, enhanced in
            guard let self else {
                completion(DebugSmartShiftProbeResult(supported: false, enhanced: false, mode: 0))
                return
            }
            self.pendingDebugSmartShiftReadProbe = (idx, enhanced, completion)
            self.scheduleDebugSmartShiftProbeTimeout(timeout) { [weak self] in
                guard let self else { return }
                let pending = self.pendingDebugSmartShiftReadProbe
                self.pendingDebugSmartShiftReadProbe = nil
                pending?.completion(DebugSmartShiftProbeResult(supported: true, enhanced: enhanced, mode: 0))
            }
            self.sendRequest(featureIndex: idx, functionId: enhanced ? 1 : 0)
        }

        if let idx = featureIndex[Self.featureSmartShiftEnhanced] {
            beginProbe(idx, true)
        } else if let idx = featureIndex[Self.featureSmartShift] {
            beginProbe(idx, false)
        } else {
            discoverFeature(featureId: Self.featureSmartShiftEnhanced) { [weak self] enhancedIdx in
                guard let self else {
                    completion(DebugSmartShiftProbeResult(supported: false, enhanced: false, mode: 0))
                    return
                }
                if let enhancedIdx {
                    self.recordDiscoveredFeature(Self.featureSmartShiftEnhanced, at: enhancedIdx, persistCache: true)
                    beginProbe(enhancedIdx, true)
                    return
                }
                self.discoverFeature(featureId: Self.featureSmartShift) { [weak self] legacyIdx in
                    guard let self, let legacyIdx else {
                        completion(DebugSmartShiftProbeResult(supported: false, enhanced: false, mode: 0))
                        return
                    }
                    self.recordDiscoveredFeature(Self.featureSmartShift, at: legacyIdx, persistCache: true)
                    beginProbe(legacyIdx, false)
                }
            }
        }
    }

    internal func setSmartShiftModeForTests(
        _ mode: UInt8,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        cancelDebugSmartShiftProbes()
        let sendSet: (UInt8, Bool) -> Void = { [weak self] idx, enhanced in
            guard let self else {
                completion(false)
                return
            }
            self.pendingDebugSmartShiftSetProbe = (idx, enhanced, mode, completion)
            self.scheduleDebugSmartShiftProbeTimeout(timeout) { [weak self] in
                guard let self else { return }
                let pending = self.pendingDebugSmartShiftSetProbe
                self.pendingDebugSmartShiftSetProbe = nil
                pending?.completion(false)
            }
            let ok: Bool
            if enhanced {
                ok = self.sendRequest(featureIndex: idx, functionId: 2, params: [mode, 0x00, 0x00])
            } else {
                ok = self.sendRequest(featureIndex: idx, functionId: 1, params: [mode])
            }
            if !ok {
                self.debugSmartShiftProbeTimer?.invalidate()
                self.debugSmartShiftProbeTimer = nil
                let pending = self.pendingDebugSmartShiftSetProbe
                self.pendingDebugSmartShiftSetProbe = nil
                pending?.completion(false)
            }
        }

        if let idx = featureIndex[Self.featureSmartShiftEnhanced] {
            sendSet(idx, true)
        } else if let idx = featureIndex[Self.featureSmartShift] {
            sendSet(idx, false)
        } else {
            completion(false)
        }
    }

    private func scheduleDebugSmartShiftProbeTimeout(_ timeout: TimeInterval, onTimeout: @escaping () -> Void) {
        debugSmartShiftProbeTimer?.invalidate()
        debugSmartShiftProbeTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.debugSmartShiftProbeTimer = nil
            onTimeout()
        }
    }

    private func cancelDebugSmartShiftProbes() {
        debugSmartShiftProbeTimer?.invalidate()
        debugSmartShiftProbeTimer = nil
        pendingDebugSmartShiftReadProbe = nil
        pendingDebugSmartShiftSetProbe = nil
    }
    #endif

    private func cycleDPI(featureIndex: UInt8, direction: Direction) {
        if dpiSteps.isEmpty {
            // 先查询设备支持的 DPI 列表
            // getSensorDpiList: function 1, param sensorIdx=0
            // 响应: byte[4]=sensorIdx, byte[5-6]=dpiStep, byte[7-8]=dpi1, byte[9-10]=dpi2, ...
            // 如果 dpiStep > 0: 范围模式 (min~max, 步进 dpiStep)
            // 如果 dpiStep == 0: 列表中的每个值都是一个档位
            sendRequest(featureIndex: featureIndex, functionId: 1, params: [0x00])
            pendingDPIListQuery = (featureIndex, direction)
        } else {
            // 已有 DPI 列表, 直接查询当前值并切换
            // getSensorDpi: function 2, param sensorIdx=0
            sendRequest(featureIndex: featureIndex, functionId: 2, params: [0x00])
            pendingDPICycle = (featureIndex, direction)
        }
    }

    // MARK: - ChangeHost

    private var pendingHostCycle: UInt8? = nil  // feature index, 等待 getHostInfo 响应后循环

    /// 切换到指定主机 (0-based index)
    func executeChangeHost(hostIndex: UInt8) {
        let changeHostFeatureId: UInt16 = 0x1814
        if let idx = featureIndex[changeHostFeatureId] {
            switchToHost(featureIndex: idx, hostIndex: hostIndex)
        } else {
            discoverFeature(featureId: changeHostFeatureId) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    LogiDebugPanel.log("[\(self?.deviceInfo.name ?? "?")] ChangeHost feature not supported")
                    return
                }
                self.recordDiscoveredFeature(changeHostFeatureId, at: idx, persistCache: true)
                self.switchToHost(featureIndex: idx, hostIndex: hostIndex)
            }
        }
    }

    /// 循环切换主机
    func executeHostCycle() {
        let changeHostFeatureId: UInt16 = 0x1814
        if let idx = featureIndex[changeHostFeatureId] {
            // 先查询当前主机信息, 然后切换到下一个
            sendRequest(featureIndex: idx, functionId: 0)
            pendingHostCycle = idx
        } else {
            discoverFeature(featureId: changeHostFeatureId) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    LogiDebugPanel.log("[\(self?.deviceInfo.name ?? "?")] ChangeHost feature not supported")
                    return
                }
                self.recordDiscoveredFeature(changeHostFeatureId, at: idx, persistCache: true)
                self.sendRequest(featureIndex: idx, functionId: 0)
                self.pendingHostCycle = idx
            }
        }
    }

    private func switchToHost(featureIndex: UInt8, hostIndex: UInt8) {
        LogiDebugPanel.log("[\(deviceInfo.name)] Switching to host \(hostIndex + 1)")
        // setHost: function 1, param = target host index (0-based)
        sendRequest(featureIndex: featureIndex, functionId: 1, params: [hostIndex])
        // 注意: 切换后设备会断开连接, session 会被清理
    }

    // MARK: - HiResWheel / ScrollInvert / ThumbWheel / PointerSpeed Actions

    /// Hi-Res 滚轮模式切换
    private func executeHiResScrollToggle() {
        if let idx = featureIndex[Self.featureHiResWheel] {
            pendingHiResScrollToggle = true
            // getWheelMode: function 1
            sendRequest(featureIndex: idx, functionId: 1, params: [])
        } else {
            discoverFeature(featureId: Self.featureHiResWheel) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Hi-Res Scroll")
                    return
                }
                self.recordDiscoveredFeature(Self.featureHiResWheel, at: idx, persistCache: true)
                self.pendingHiResScrollToggle = true
                self.sendRequest(featureIndex: idx, functionId: 1, params: [])
            }
        }
    }

    /// 滚轮方向反转切换
    private func executeScrollInvertToggle() {
        if let idx = featureIndex[Self.featureHiResWheel] {
            pendingScrollInvertToggle = true
            sendRequest(featureIndex: idx, functionId: 1, params: [])
        } else {
            discoverFeature(featureId: Self.featureHiResWheel) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Scroll Invert")
                    return
                }
                self.recordDiscoveredFeature(Self.featureHiResWheel, at: idx, persistCache: true)
                self.pendingScrollInvertToggle = true
                self.sendRequest(featureIndex: idx, functionId: 1, params: [])
            }
        }
    }

    /// 拇指轮模式切换
    private func executeThumbWheelToggle() {
        if let idx = featureIndex[Self.featureThumbWheel] {
            pendingThumbWheelToggle = true
            sendRequest(featureIndex: idx, functionId: 1, params: [])
        } else {
            discoverFeature(featureId: Self.featureThumbWheel) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Thumb Wheel")
                    return
                }
                self.recordDiscoveredFeature(Self.featureThumbWheel, at: idx, persistCache: true)
                self.pendingThumbWheelToggle = true
                self.sendRequest(featureIndex: idx, functionId: 1, params: [])
            }
        }
    }

    /// 指针速度循环 (0.5x → 1x → 1.5x → 2x → 0.5x)
    private func executePointerSpeedCycle() {
        if let idx = featureIndex[Self.featurePointerSpeed] {
            pendingPointerSpeedCycle = true
            sendRequest(featureIndex: idx, functionId: 0, params: [])
        } else {
            discoverFeature(featureId: Self.featurePointerSpeed) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Pointer Speed")
                    return
                }
                self.recordDiscoveredFeature(Self.featurePointerSpeed, at: idx, persistCache: true)
                self.pendingPointerSpeedCycle = true
                self.sendRequest(featureIndex: idx, functionId: 0, params: [])
            }
        }
    }

    // MARK: - Haptic (0x19B0)

    /// Haptic state / capabilities 响应抵达或本地缓存更新时发出. object = 本 session.
    static let hapticStateDidChangeNotification = Notification.Name("LogiHapticStateDidChange")

    struct HapticState: Equatable {
        let enabled: Bool
        let level: UInt8          // 0-100
        let fourLevelsOnly: Bool  // 设备仅支持 Off/25/50/75/100 五档
    }

    /// 最近一次 GetState (fn1) 解析结果; 未查询过为 nil
    private(set) var hapticState: HapticState? = nil
    /// GetCapabilities (fn0) 返回的波形支持位掩码 (bit n = waveform ID n); 未查询过为 nil
    private(set) var hapticWaveformMask: UInt32? = nil

    var debugHapticState: HapticState? { hapticState }
    var debugHapticWaveformMask: UInt32? { hapticWaveformMask }

    // MARK: - Optional Feature Probing (串行)

    /// 面板可选功能探测清单. 前三个有专属 context (haptic / scroll force / force sensing),
    /// 其余仅需在 FEATURES 表列出 + 命名/通用 action. 顺序无关紧要, 但必须逐个串行探测.
    private static let optionalProbeFeatures: [UInt16] = [
        featureDeviceNameType,     // 0x0005 (查权威设备类型, 见 probeNextOptionalFeature)
        featureHaptic,             // 0x19B0
        featureSmartShiftEnhanced, // 0x2111
        featureForceSensing,       // 0x19C0
        0x8060, 0x8061,            // Report Rate / Extended Report Rate
        0x2202,                    // Extended Adjustable DPI
        0x2001,                    // Left/Right Swap
        0x2006,                    // Pointer Axis Orientation
        0x2130,                    // LowRes Wheel
        0x2230,                    // Angle Snapping
        0x2240,                    // Surface Tuning
        0x2250, 0x2251,            // XY Stats / Wheel Stats
        0x1010,                    // Charging Control
        0x1802,                    // Device Reset
        0x1C00,                    // Persistent Remappable Action
        0x8100,                    // Onboard Profiles
    ]
    private var optionalProbeSent = false
    private var optionalProbeIndex = 0

    /// 握手完成后探测一批可选 feature, 让 Debug 面板 FEATURES 表能列出它们.
    /// 必须串行 (一次一个): IRoot getFeature 响应不带 featureId, handleDiscoveryResponse
    /// 只能按 pendingDiscovery 唯一项匹配; 并发探测会把 index 张冠李戴.
    private func probeOptionalFeatures() {
        guard !optionalProbeSent else { return }
        optionalProbeSent = true
        optionalProbeIndex = 0
        probeNextOptionalFeature()
    }

    private func probeNextOptionalFeature() {
        while optionalProbeIndex < Self.optionalProbeFeatures.count {
            let fid = Self.optionalProbeFeatures[optionalProbeIndex]
            optionalProbeIndex += 1
            if featureIndex[fid] != nil {
                // 缓存已含: 无需探测, 直接发对应通知让 UI 补行/建 context, 继续下一个
                postOptionalFeatureNotification(fid)
                if fid == Self.featureDeviceNameType { requestDeviceTypeIfNeeded() }
                continue
            }
            discoverFeature(featureId: fid) { [weak self] idx in
                guard let self = self else { return }
                if let idx = idx {
                    self.recordDiscoveredFeature(fid, at: idx, persistCache: true)
                    LogiDebugPanel.log("[\(self.deviceInfo.name)] feature \(String(format: "0x%04X", fid)) at index \(String(format: "0x%02X", idx))")
                    self.postOptionalFeatureNotification(fid)
                    if fid == Self.featureDeviceNameType { self.requestDeviceTypeIfNeeded() }
                }
                self.probeNextOptionalFeature()  // 串行: 本次 discovery 完成后再发下一个
            }
            return
        }
        // 可选功能探测链走完(pendingDiscovery 此刻已空): 排空热插拔期间入队的 slot.
        // 探测链较长(~18 个 feature, 含超时), 期间设备重连很常见, 必须在此排空避免搁置.
        pumpPendingDivertQueue()
    }

    /// 当前巡检 slot 的权威类型(0x0005)未知时, 发 getDeviceType(fn2). 响应在 handleInputReport 解析.
    /// fire-and-forget: getDeviceType 是 fn2 响应, 不占用 getFeature 的 pendingDiscovery, 不阻塞探测链.
    /// 纯显示用, 不影响接管/divert(那条路径用 slotLooksLikeMouse 的控件判定).
    private func requestDeviceTypeIfNeeded() {
        guard connectionMode == .receiver,
              let idx = featureIndex[Self.featureDeviceNameType] else { return }
        let slot = deviceIndex
        guard let devIdx = receiverPairedDevices.firstIndex(where: { $0.slot == slot }),
              receiverPairedDevices[devIdx].hidppDeviceType == nil else { return }
        sendRequest(featureIndex: idx, functionId: 2)  // getDeviceType
    }

    /// 每个 feature 发现后发对应通知: 有专属 context 的走各自通知 (面板据此补行 + 建 context),
    /// 其余统一走 auxiliary 通知 (面板仅刷新 FEATURES 表).
    private func postOptionalFeatureNotification(_ fid: UInt16) {
        switch fid {
        case Self.featureHaptic:
            NotificationCenter.default.post(name: Self.hapticStateDidChangeNotification, object: self)
        case Self.featureSmartShiftEnhanced:
            NotificationCenter.default.post(name: Self.scrollForceStateDidChangeNotification, object: self)
        case Self.featureForceSensing:
            NotificationCenter.default.post(name: Self.forceSensingStateDidChangeNotification, object: self)
        default:
            NotificationCenter.default.post(name: Self.auxiliaryFeaturesDidChangeNotification, object: self)
        }
    }

    private func resetOptionalProbeState() {
        optionalProbeSent = false
        optionalProbeIndex = 0
    }

    /// 查询 capabilities (fn0) + 当前状态 (fn1); 响应在 handleInputReport 解析后发通知
    func hapticRefreshInfo() {
        withHapticFeature { [weak self] idx in
            self?.sendRequest(featureIndex: idx, functionId: 0)
            self?.sendRequest(featureIndex: idx, functionId: 1)
        }
    }

    /// 播放固件预置波形 (fn4). 波形内容 (时长/频率) 由固件内置, 协议无参数可调.
    func hapticPlay(waveformId: UInt8) {
        withHapticFeature { [weak self] idx in
            self?.sendRequest(featureIndex: idx, functionId: 4, params: [waveformId])
        }
    }

    /// 设置全局强度 (fn2, 设备级状态, 非单次播放参数).
    /// level=0 按 Solaar 约定写 [disable, 50]; 写后回读 GetState 校准 UI.
    func hapticSetLevel(_ level: UInt8) {
        let params = Self.hapticSetLevelParams(level)
        withHapticFeature { [weak self] idx in
            guard let self = self else { return }
            self.sendRequest(featureIndex: idx, functionId: 2, params: params)
            self.sendRequest(featureIndex: idx, functionId: 1)
        }
    }

    /// fn0 GetCapabilities 响应: payload[4..7] = 波形支持位掩码 (BE), 即 report bytes [8..11]
    private static func parseHapticCapabilitiesMask(_ report: UnsafeBufferPointer<UInt8>) -> UInt32? {
        guard report.count >= 12 else { return nil }
        return (UInt32(report[8]) << 24) | (UInt32(report[9]) << 16)
             | (UInt32(report[10]) << 8) | UInt32(report[11])
    }

    /// fn1 GetState 响应: byte[4] bit0 = 开关, byte[5] = 强度 0-100, byte[6] bit0 = 四档设备
    private static func parseHapticState(_ report: UnsafeBufferPointer<UInt8>) -> HapticState? {
        guard report.count >= 7 else { return nil }
        return HapticState(
            enabled: report[4] & 0x01 != 0,
            level: report[5],
            fourLevelsOnly: report[6] & 0x01 != 0
        )
    }

    /// fn2 SetState 参数编码: level=0 → [disable, 50%] (Solaar 约定), 其余 clamp 到 100
    private static func hapticSetLevelParams(_ level: UInt8) -> [UInt8] {
        let clamped = min(level, 100)
        return clamped == 0 ? [0x00, 0x32] : [0x01, clamped]
    }

    /// rediscover / 切 slot 会清空 featureIndex, haptic 的探测守卫与缓存状态必须一并复位,
    /// 否则 Haptic 行永久消失 (probe 不再发) 或跨设备读到脏 state.
    private func resetHapticDiscoveryState() {
        hapticState = nil
        hapticWaveformMask = nil
    }

    private func withHapticFeature(_ body: @escaping (UInt8) -> Void) {
        if let idx = featureIndex[Self.featureHaptic] {
            body(idx)
        } else {
            discoverFeature(featureId: Self.featureHaptic) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Haptic")
                    return
                }
                self.recordDiscoveredFeature(Self.featureHaptic, at: idx, persistCache: true)
                body(idx)
            }
        }
    }

    /// 显示设备不支持某功能的 Toast 提示
    private func showFeatureNotAvailable(_ featureName: String) {
        let message = String(format: NSLocalizedString("featureNotAvailable", comment: ""),
                            deviceInfo.name, featureName)
        LogiDebugPanel.log("[\(deviceInfo.name)] \(featureName): feature not available")
        LogiCenter.shared.externalBridge.showLogiToast(message, severity: .warning)
    }

    // MARK: - Scroll Force / Ratchet Torque (0x2111 SmartShift Enhanced)

    /// SmartShift v2 capabilities / status 响应抵达或本地缓存更新时发出. object = 本 session.
    static let scrollForceStateDidChangeNotification = Notification.Name("LogiScrollForceStateDidChange")

    struct ScrollForceStatus: Equatable {
        let mode: UInt8    // 1=freewheel, 2=ratchet, 0=未知
        let torque: UInt8  // 齿感力度 0-100
    }

    /// GetCapabilities (fn0) 返回: 设备是否支持可调 torque; 未查询过为 nil
    private(set) var scrollForceTunableTorque: Bool? = nil
    /// 最近一次 GetStatus (fn1) 解析结果; 未查询过为 nil
    private(set) var scrollForceStatus: ScrollForceStatus? = nil

    var debugScrollForceTunableTorque: Bool? { scrollForceTunableTorque }
    var debugScrollForceStatus: ScrollForceStatus? { scrollForceStatus }

    /// 查询 capabilities (fn0) + 当前状态 (fn1); 响应在 handleInputReport 解析后发通知
    func scrollForceRefreshInfo() {
        withScrollForceFeature { [weak self] idx in
            self?.sendRequest(featureIndex: idx, functionId: 0)
            self?.sendRequest(featureIndex: idx, functionId: 1)
        }
    }

    /// 设置齿感力度 (fn2 SetState). 只改 torque, mode/autoDisengage 用 0=不变;
    /// MX Master 4 需带回当前 mode 才生效, 故取最近读到的 mode. 写后回读 fn1 校准 UI.
    func scrollForceSetTorque(_ torque: UInt8) {
        let mode = scrollForceStatus?.mode ?? 0
        let params = Self.scrollForceSetTorqueParams(torque: torque, mode: mode)
        withScrollForceFeature { [weak self] idx in
            guard let self = self else { return }
            self.sendRequest(featureIndex: idx, functionId: 2, params: params)
            self.sendRequest(featureIndex: idx, functionId: 1)
        }
    }

    /// fn0 GetCapabilities 响应: report[4] bit0 = 支持可调 torque
    private static func parseScrollForceTunableTorque(_ report: UnsafeBufferPointer<UInt8>) -> Bool? {
        guard report.count >= 5 else { return nil }
        return report[4] & 0x01 != 0
    }

    /// fn1 GetStatus 响应: report[4] = wheelMode, report[6] = torque (byte[5] 为 autoDisengage 阈值, 跳过)
    private static func parseScrollForceStatus(_ report: UnsafeBufferPointer<UInt8>) -> ScrollForceStatus? {
        guard report.count >= 7 else { return nil }
        return ScrollForceStatus(mode: report[4], torque: report[6])
    }

    /// fn2 SetState 参数编码: [mode, autoDisengage, torque]. mode/autoDisengage=0 表示不改变
    /// (Solaar 约定 write_prefix_bytes=[0x00,0x00]); torque clamp 到 1-100.
    private static func scrollForceSetTorqueParams(torque: UInt8, mode: UInt8) -> [UInt8] {
        return [mode, 0x00, min(max(torque, 1), 100)]
    }

    /// rediscover / 切 slot 会清空 featureIndex, scroll force 的探测守卫与缓存状态必须一并复位,
    /// 否则该行永久消失 (probe 不再发) 或跨设备读到脏 state.
    private func resetScrollForceDiscoveryState() {
        scrollForceTunableTorque = nil
        scrollForceStatus = nil
    }

    private func withScrollForceFeature(_ body: @escaping (UInt8) -> Void) {
        if let idx = featureIndex[Self.featureSmartShiftEnhanced] {
            body(idx)
        } else {
            discoverFeature(featureId: Self.featureSmartShiftEnhanced) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Scroll Force")
                    return
                }
                self.recordDiscoveredFeature(Self.featureSmartShiftEnhanced, at: idx, persistCache: true)
                body(idx)
            }
        }
    }

    // MARK: - Force Sensing Button (0x19C0)

    /// Force sensing info / current 响应抵达或缓存更新时发出. object = 本 session.
    static let forceSensingStateDidChangeNotification = Notification.Name("LogiForceSensingStateDidChange")
    /// 无专属 context 的可选 feature 被发现时发出, 面板据此刷新 FEATURES 表. object = 本 session.
    static let auxiliaryFeaturesDidChangeNotification = Notification.Name("LogiAuxiliaryFeaturesDidChange")

    /// 只操作第 0 号压感按钮 (MX Master 4 仅一颗).
    private static let forceSensingButtonNumber: UInt8 = 0

    struct ForceSensingInfo: Equatable {
        let changeable: Bool      // 固件是否允许改这颗按钮的力度
        let minValue: UInt16
        let maxValue: UInt16
        let defaultValue: UInt16
    }

    /// fn1 GetButtonInfo 解析结果; 未查询过为 nil
    private(set) var forceSensingInfo: ForceSensingInfo? = nil
    /// fn2 GetButtonCurrent 当前力度; 未查询过为 nil
    private(set) var forceSensingCurrent: UInt16? = nil

    var debugForceSensingInfo: ForceSensingInfo? { forceSensingInfo }
    var debugForceSensingCurrent: UInt16? { forceSensingCurrent }

    /// 查询按钮能力 (fn1: changeable/min/max/default) + 当前力度 (fn2); 响应解析后发通知
    func forceSensingRefreshInfo() {
        withForceSensingFeature { [weak self] idx in
            self?.sendRequest(featureIndex: idx, functionId: 1, params: [Self.forceSensingButtonNumber])
            self?.sendRequest(featureIndex: idx, functionId: 2, params: [Self.forceSensingButtonNumber])
        }
    }

    /// 设置按压激活阈值 (fn3 SetButtonConfig). clamp 到设备上报的 min/max, 写后回读 fn2 校准 UI.
    func forceSensingSetCurrent(_ value: UInt16) {
        let clamped = Self.forceSensingClamp(value, info: forceSensingInfo)
        let params = Self.forceSensingSetCurrentParams(number: Self.forceSensingButtonNumber, current: clamped)
        withForceSensingFeature { [weak self] idx in
            guard let self = self else { return }
            self.sendRequest(featureIndex: idx, functionId: 3, params: params)
            self.sendRequest(featureIndex: idx, functionId: 2, params: [Self.forceSensingButtonNumber])
        }
    }

    /// fn1 GetButtonInfo 响应: payload 为 4 个 BE UInt16 [changeable, default, max, min]
    /// (对齐 Solaar struct "!HHHH"). changeable 取首个 UInt16 的 bit0.
    private static func parseForceSensingInfo(_ report: UnsafeBufferPointer<UInt8>) -> ForceSensingInfo? {
        guard report.count >= 12 else { return nil }
        let changeable = (((UInt16(report[4]) << 8) | UInt16(report[5])) & 0x01) != 0
        let defaultValue = (UInt16(report[6]) << 8) | UInt16(report[7])
        let maxValue = (UInt16(report[8]) << 8) | UInt16(report[9])
        let minValue = (UInt16(report[10]) << 8) | UInt16(report[11])
        return ForceSensingInfo(changeable: changeable, minValue: minValue, maxValue: maxValue, defaultValue: defaultValue)
    }

    /// fn2 GetButtonCurrent 响应: payload[0:2] = 当前力度 (BE UInt16)
    private static func parseForceSensingCurrent(_ report: UnsafeBufferPointer<UInt8>) -> UInt16? {
        guard report.count >= 6 else { return nil }
        return (UInt16(report[4]) << 8) | UInt16(report[5])
    }

    /// fn3 SetButtonConfig 参数: [buttonNumber, currentHi, currentLo] (对齐 Solaar struct "!BH")
    private static func forceSensingSetCurrentParams(number: UInt8, current: UInt16) -> [UInt8] {
        return [number, UInt8(current >> 8), UInt8(current & 0xFF)]
    }

    /// 将目标力度约束到设备上报的 [min, max]; info 未知时原样返回
    private static func forceSensingClamp(_ value: UInt16, info: ForceSensingInfo?) -> UInt16 {
        guard let info = info, info.maxValue >= info.minValue else { return value }
        return min(max(value, info.minValue), info.maxValue)
    }

    private func resetForceSensingState() {
        forceSensingInfo = nil
        forceSensingCurrent = nil
    }

    private func withForceSensingFeature(_ body: @escaping (UInt8) -> Void) {
        if let idx = featureIndex[Self.featureForceSensing] {
            body(idx)
        } else {
            discoverFeature(featureId: Self.featureForceSensing) { [weak self] idx in
                guard let self = self, let idx = idx else {
                    self?.showFeatureNotAvailable("Force Sensing")
                    return
                }
                self.recordDiscoveredFeature(Self.featureForceSensing, at: idx, persistCache: true)
                body(idx)
            }
        }
    }

    // MARK: - Report Parsing

    private static func isGetControlReportingQueryResponse(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        guard report.count >= 9 else { return false }
        let functionId = report[3] >> 4
        let softwareId = report[3] & 0x0F
        return functionId == 2 && softwareId == 0x01
    }

    private static func parseReportingResponse(_ report: UnsafeBufferPointer<UInt8>) -> ReportingResponse? {
        guard isGetControlReportingQueryResponse(report) else { return nil }
        let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
        let targetCID = (UInt16(report[7]) << 8) | UInt16(report[8])
        return ReportingResponse(cid: cid, reportingFlags: report[6], targetCID: targetCID)
    }

    private static func isReportingStateNotification(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        guard report.count >= 9 else { return false }
        let functionId = report[3] >> 4
        let softwareId = report[3] & 0x0F
        return functionId == 2 && softwareId == 0x00
    }

    private static func parseReportingStateNotification(_ report: UnsafeBufferPointer<UInt8>) -> ReportingResponse? {
        guard isReportingStateNotification(report) else { return nil }
        let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
        let targetCID = (UInt16(report[7]) << 8) | UInt16(report[8])
        return ReportingResponse(cid: cid, reportingFlags: report[6], targetCID: targetCID)
    }

    private static func isSetControlReportingAck(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        guard report.count >= 9 else { return false }
        let functionId = report[3] >> 4
        let softwareId = report[3] & 0x0F
        return functionId == 3 && softwareId == 0x01
    }

    private static func parseSetControlReportingAck(_ report: UnsafeBufferPointer<UInt8>) -> SetControlReportingAck? {
        guard isSetControlReportingAck(report) else { return nil }
        let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
        let targetCID = (UInt16(report[7]) << 8) | UInt16(report[8])
        return SetControlReportingAck(cid: cid, flagsByte: report[6], targetCID: targetCID)
    }

    private static func isDivertedButtonEvent(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        guard report.count >= 4 else { return false }
        let functionId = report[3] >> 4
        let softwareId = report[3] & 0x0F
        return functionId == 0 && softwareId == 0x00
    }

    private static func reprogInitFunction0Route(_ report: UnsafeBufferPointer<UInt8>) -> ReprogInitFunction0Route {
        guard report.count >= 4 else { return .ignored }
        let functionId = report[3] >> 4
        guard functionId == 0 else { return .ignored }

        switch report[3] & 0x0F {
        case 0x00:
            return .divertedButtonEvent
        case 0x01:
            return .getControlCountResponse
        default:
            return .ignored
        }
    }

    private static func shouldRetryControlInfoTimeout(
        connectionMode: ConnectionMode,
        retryCount: Int
    ) -> Bool {
        return connectionMode == .bleDirect && retryCount < bleControlInfoRetryLimit
    }

    private static func isIRootPingResponse(_ report: UnsafeBufferPointer<UInt8>) -> Bool {
        guard report.count >= 4 else { return false }
        let featureIdx = report[2]
        let functionId = report[3] >> 4
        let softwareId = report[3] & 0x0F
        return featureIdx == 0x00 && functionId == 1 && softwareId == 0x01
    }

    private static func reassertionCIDForSetControlReportingAck(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        ack: SetControlReportingAck,
        isOwnAck: Bool
    ) -> UInt16? {
        guard !isOwnAck,
              lastApplied.contains(ack.cid) || divertedCIDs.contains(ack.cid),
              ack.updatesTemporaryDivert,
              !ack.temporaryDivertEnabled else {
            return nil
        }
        return ack.cid
    }

    private static func reassertionCIDForReportingState(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        state: ReportingResponse
    ) -> UInt16? {
        guard lastApplied.contains(state.cid) || divertedCIDs.contains(state.cid),
              (state.reportingFlags & 0x01) == 0 else {
            return nil
        }
        return state.cid
    }

    #if DEBUG
    internal static func isGetControlReportingQueryResponseForTests(_ bytes: [UInt8]) -> Bool {
        return bytes.withUnsafeBufferPointer { report in
            isGetControlReportingQueryResponse(report)
        }
    }

    internal static func isDivertedButtonEventForTests(_ bytes: [UInt8]) -> Bool {
        return bytes.withUnsafeBufferPointer { report in
            isDivertedButtonEvent(report)
        }
    }

    internal static func reprogInitFunction0RouteForTests(_ bytes: [UInt8]) -> ReprogInitFunction0Route {
        return bytes.withUnsafeBufferPointer { report in
            reprogInitFunction0Route(report)
        }
    }

    internal static func shouldRetryControlInfoTimeoutForTests(
        connectionMode: ConnectionMode,
        retryCount: Int
    ) -> Bool {
        return shouldRetryControlInfoTimeout(
            connectionMode: connectionMode,
            retryCount: retryCount
        )
    }

    internal static func isIRootPingResponseForTests(_ bytes: [UInt8]) -> Bool {
        return bytes.withUnsafeBufferPointer { report in
            isIRootPingResponse(report)
        }
    }

    internal static func reportingResponseForTests(_ bytes: [UInt8], matchesExpectedCID expectedCID: UInt16) -> Bool {
        return bytes.withUnsafeBufferPointer { report in
            parseReportingResponse(report)?.cid == expectedCID
        }
    }

    internal static func setControlReportingAckForTests(
        _ bytes: [UInt8]
    ) -> (cid: UInt16, flagsByte: UInt8, targetCID: UInt16)? {
        return bytes.withUnsafeBufferPointer { report in
            guard let ack = parseSetControlReportingAck(report) else { return nil }
            return (ack.cid, ack.flagsByte, ack.targetCID)
        }
    }

    internal static func reportingStateNotificationForTests(
        _ bytes: [UInt8]
    ) -> (cid: UInt16, reportingFlags: UInt8, targetCID: UInt16)? {
        return bytes.withUnsafeBufferPointer { report in
            guard let state = parseReportingStateNotification(report) else { return nil }
            return (state.cid, state.reportingFlags, state.targetCID)
        }
    }

    internal static func reassertionCIDForSetControlReportingAckForTests(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        ackBytes: [UInt8],
        isOwnAck: Bool
    ) -> UInt16? {
        return ackBytes.withUnsafeBufferPointer { report in
            guard let ack = parseSetControlReportingAck(report) else { return nil }
            return reassertionCIDForSetControlReportingAck(
                lastApplied: lastApplied,
                divertedCIDs: divertedCIDs,
                ack: ack,
                isOwnAck: isOwnAck
            )
        }
    }

    internal static func reassertionCIDForReportingStateForTests(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        bytes: [UInt8]
    ) -> UInt16? {
        return bytes.withUnsafeBufferPointer { report in
            guard let state = parseReportingStateNotification(report) else { return nil }
            return reassertionCIDForReportingState(
                lastApplied: lastApplied,
                divertedCIDs: divertedCIDs,
                state: state
            )
        }
    }

    internal static func parseHapticCapabilitiesMaskForTests(_ bytes: [UInt8]) -> UInt32? {
        return bytes.withUnsafeBufferPointer { report in
            parseHapticCapabilitiesMask(report)
        }
    }

    internal static func parseHapticStateForTests(_ bytes: [UInt8]) -> HapticState? {
        return bytes.withUnsafeBufferPointer { report in
            parseHapticState(report)
        }
    }

    internal static func hapticSetLevelParamsForTests(_ level: UInt8) -> [UInt8] {
        return hapticSetLevelParams(level)
    }

    internal static func parseScrollForceTunableTorqueForTests(_ bytes: [UInt8]) -> Bool? {
        return bytes.withUnsafeBufferPointer { report in
            parseScrollForceTunableTorque(report)
        }
    }

    internal static func parseScrollForceStatusForTests(_ bytes: [UInt8]) -> ScrollForceStatus? {
        return bytes.withUnsafeBufferPointer { report in
            parseScrollForceStatus(report)
        }
    }

    internal static func scrollForceSetTorqueParamsForTests(torque: UInt8, mode: UInt8) -> [UInt8] {
        return scrollForceSetTorqueParams(torque: torque, mode: mode)
    }

    internal static func parseForceSensingInfoForTests(_ bytes: [UInt8]) -> ForceSensingInfo? {
        return bytes.withUnsafeBufferPointer { report in
            parseForceSensingInfo(report)
        }
    }

    internal static func parseForceSensingCurrentForTests(_ bytes: [UInt8]) -> UInt16? {
        return bytes.withUnsafeBufferPointer { report in
            parseForceSensingCurrent(report)
        }
    }

    internal static func forceSensingSetCurrentParamsForTests(number: UInt8, current: UInt16) -> [UInt8] {
        return forceSensingSetCurrentParams(number: number, current: current)
    }

    internal static func forceSensingClampForTests(_ value: UInt16, info: ForceSensingInfo?) -> UInt16 {
        return forceSensingClamp(value, info: info)
    }

    #endif

    private func handleBLEUndivertGuardReportingResponseIfNeeded(
        _ report: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard let response = Self.parseReportingResponse(report),
              let pending = pendingBLEUndivertGuardQueries.removeValue(forKey: response.cid) else {
            return false
        }

        let elapsed = Date().timeIntervalSince(pending.sentAt)
        updateDiscoveredControlReportingState(response, markQueried: true)
        #if DEBUG
        LogiTrace.log(
            "[StandardButtonGuard] RX GetControlReporting cid=\(String(format: "0x%04X", response.cid)) flags=\(String(format: "0x%02X", response.reportingFlags)) target=\(String(format: "0x%04X", response.targetCID)) after=\(String(format: "%.3fs", elapsed)) active=\(LogiTrace.cids(bleStandardUndivertGuardTargets))",
            device: deviceInfo.name
        )
        #endif

        _ = handleStandardButtonGuardState(response, reason: "standard-button guard GetControlReporting")
        return true
    }

    private func handleStandardButtonGuardState(_ state: ReportingResponse, reason: String) -> Bool {
        let targets = bleStandardButtonUndivertPlanner.undivertTargets(
            activeNativeFirstCIDs: bleStandardUndivertGuardTargets,
            reportingFlagsByCID: [state.cid: state.reportingFlags]
        )
        guard targets.contains(state.cid) else {
            #if DEBUG
            LogiTrace.log("[StandardButtonGuard] state did not require OFF cid=\(String(format: "0x%04X", state.cid)) flags=\(String(format: "0x%02X", state.reportingFlags))", device: deviceInfo.name)
            #endif
            return false
        }

        enforceStandardButtonGuard(cid: state.cid, reason: reason)
        return true
    }

    private func enforceStandardButtonGuard(cid: UInt16, reason: String) {
        guard connectionMode == .bleDirect,
              currentReceiverTargetIsConnected,
              bleStandardUndivertGuardTargets.contains(cid),
              let reprogIdx = featureIndex[Self.featureReprogV4] else {
            return
        }

        #if DEBUG
        LogiTrace.log("[StandardButtonGuard] \(reason) -> SetControlReporting OFF cid=\(String(format: "0x%04X", cid))", device: deviceInfo.name)
        LogiDebugPanel.log("[\(deviceInfo.name)] Standard-button guard cleared divert for \(String(format: "0x%04X", cid))")
        #endif
        setControlReporting(featureIndex: reprogIdx, cid: cid, divert: false)
    }

    private func updateDiscoveredControlReportingState(
        _ response: ReportingResponse,
        markQueried: Bool
    ) {
        guard let idx = discoveredControls.firstIndex(where: { $0.cid == response.cid }) else {
            return
        }
        discoveredControls[idx].reportingFlags = response.reportingFlags
        discoveredControls[idx].targetCID = response.targetCID
        if markQueried {
            discoveredControls[idx].reportingQueried = true
        }
    }

    func handleInputReport(_ report: UnsafeBufferPointer<UInt8>) {
        guard report.count >= 7 else { return }
        guard report[0] == Self.hidppShortReportId || report[0] == Self.hidppLongReportId else { return }

        let hex = report.prefix(min(report.count, 20)).map { String(format: "%02X", $0) }.joined(separator: " ")
        let featureIdx = report[2]
        let functionId = report[3] >> 4
        let rxDecoded = decodeReport(report)
        let isError = featureIdx == Self.hidppErrorFeatureIdx ||
            (connectionMode == .receiver && featureIdx == Self.hidpp10ErrorMsg)
        let rxType: LogEntryType = isError ? .error : .rx
        LogiDebugPanel.log(device: deviceInfo.name, type: rxType, message: "RX: \(hex)", decoded: rxDecoded)

        // 入站 peripheral 报文可能来自另一个已接管 slot(非当前路由游标). 若是, 临时把 deviceIndex
        // scoped 到 report[1] 处理该 slot 的状态, 函数退出时 defer 还原. 报文处理是同步的, 中途无
        // 定时器插入, 故 save/restore 安全. 详见 receiverReportRoute.
        var scopedSlotRestore: UInt8? = nil
        defer { if let saved = scopedSlotRestore { deviceIndex = saved } }

        // Receiver mode: route HID++ 1.0 responses first
        if connectionMode == .receiver {
            let devIdx = report[1]

            // HID++ 1.0 error (sub-ID 0x8F)
            if featureIdx == Self.hidpp10ErrorMsg {
                handleHIDPP10Error(report)
                return
            }

            // HID++ 1.0 register response from receiver (device index 0xFF)
            if devIdx == 0xFF && (featureIdx == Self.hidpp10GetRegister || featureIdx == Self.hidpp10GetLongRegister) {
                handleReceiverRegisterResponse(report)
                return
            }

            // Device connection notification (sub-ID 0x41)
            if featureIdx == Self.hidpp10DeviceConnection {
                handleDeviceConnectionNotification(report)
                return
            }

            // Ping response from device behind receiver (IRoot function 1)
            if devIdx >= 1 && devIdx <= 6 && featureIdx == 0x00 && functionId == 1 && pendingSlotPings.contains(devIdx) {
                handleSlotPingResponse(devIdx: devIdx, report: report)
                return
            }

            // 部分接收器不会为初始扫描时休眠的设备补发 0x41. 第一条真实报文足以证明 slot 在线;
            // takeover 启动后丢弃该条尚无可靠 feature 映射的报文, 后续报文走正常路由.
            if handleReceiverPeripheralActivity(slot: devIdx) {
                return
            }

            // Peripheral(设备)报文按 report[1] 路由. 0xFF(register)/pending ping 已在上面处理.
            // 当前游标 slot 直接处理; 其它已接管 slot scoped 处理; 未知/未接管 slot drop.
            if devIdx >= 1 && devIdx <= 6 {
                switch Self.receiverReportRoute(
                    incomingSlot: devIdx,
                    currentSlot: deviceIndex,
                    managedSlots: receiverManagedSlots
                ) {
                case .processCurrent:
                    break
                case .processScoped(let slot):
                    scopedSlotRestore = deviceIndex
                    deviceIndex = slot
                case .drop:
                    LogiDebugPanel.log("[\(deviceInfo.name)] Report from slot \(devIdx) (current target=\(deviceIndex)) dropped (unmanaged)")
                    return
                }
            }
        }

        // HID++ 2.0 Error report
        if featureIdx == Self.hidppErrorFeatureIdx {
            let originalFeatureIdx = report.count > 3 ? report[3] : 0
            let originalFuncId: UInt8 = report.count > 4 ? (report[4] >> 4) : 0
            let errorCode = report.count > 6 ? report[6] : 0
            LogiDebugPanel.log("[\(deviceInfo.name)] HID++ Error: feat=\(String(format: "0x%02X", originalFeatureIdx)) func=\(originalFuncId) err=\(String(format: "0x%02X", errorCode))")

            // Feature discovery pending callback (only when IRoot.getFeature errored)
            if originalFeatureIdx == 0x00 && originalFuncId == 0 && activeDiscovery != nil {
                finishActiveDiscovery(with: nil)
            }

            // AdjustableDPI (0x2201) error cleanup
            if let dpiIdx = featureIndex[Self.featureAdjustableDPI],
               originalFeatureIdx == dpiIdx {
                if originalFuncId == 1 { pendingDPIListQuery = nil }
                if originalFuncId == 2 { pendingDPICycle = nil }
                #if DEBUG
                if let pending = pendingDebugDPIListProbe {
                    debugDPIProbeTimer?.invalidate(); debugDPIProbeTimer = nil
                    pendingDebugDPIListProbe = nil
                    pending.completion(DebugDPIProbeResult(supported: false, currentDPI: 0, steps: [], stepSize: 0))
                }
                if let pending = pendingDebugDPIReadProbe {
                    debugDPIProbeTimer?.invalidate(); debugDPIProbeTimer = nil
                    pendingDebugDPIReadProbe = nil
                    pending.completion(DebugDPIProbeResult(supported: false, currentDPI: 0, steps: [], stepSize: 0))
                }
                if let pending = pendingDebugDPISetProbe {
                    debugDPIProbeTimer?.invalidate(); debugDPIProbeTimer = nil
                    pendingDebugDPISetProbe = nil
                    pending.completion(false)
                }
                #endif
            }

            // REPROG_V4 query 错误: 跳过该 CID 继续下一个, 防止 Bolt receiver 上 query 链路卡死
            if let reprogIdx = featureIndex[Self.featureReprogV4],
               originalFeatureIdx == reprogIdx {
                switch originalFuncId {
                case 1 where !reprogInitComplete:  // GetControlInfo
                    LogiDebugPanel.log("[\(deviceInfo.name)] GetControlInfo[\(reprogQueryIndex)] returned error, skipping")
                    advanceControlInfoQuery()
                case 2 where reportingQueryTimer != nil:  // GetControlReporting
                    LogiDebugPanel.log("[\(deviceInfo.name)] GetControlReporting[\(reportingQueryIndex)] returned error, skipping")
                    advanceReportingQuery()
                default:
                    break
                }
            }
            return
        }

        // IRoot response
        if featureIdx == 0x00 {
            // 缓存验证: ping 响应 (function 1) 确认设备在线, 直接用缓存的 feature index
            if let reprogIdx = pendingCacheValidation, functionId == 1 {
                pendingCacheValidation = nil
                LogiDebugPanel.log("[\(deviceInfo.name)] Cache validated (protocol \(report[4]).\(report[5])), using cached index 0x\(String(format: "%02X", reprogIdx))")
                sendGetControlCount(featureIndex: reprogIdx)
                return
            }
            if functionId == 0, activeDiscovery != nil {
                handleDiscoveryResponse(report)
            }
            return
        }

        // REPROG_CONTROLS_V4
        if let reprogIdx = featureIndex[Self.featureReprogV4], featureIdx == reprogIdx {
            if Self.isGetControlReportingQueryResponse(report),
               handleBLEUndivertGuardReportingResponseIfNeeded(report) {
                return
            }

            if reportingQueryTimer != nil,
               Self.isGetControlReportingQueryResponse(report) {
                handleGetControlReportingResponse(report)
                return
            }

            if Self.isSetControlReportingAck(report) {
                handleSetControlReportingAck(report)
                return
            }

            if reprogInitComplete {
                // init 完成后: function 0 是按键事件; function 2/3 可能是状态通知或 ACK.
                if Self.isDivertedButtonEvent(report) {
                    handleDivertedButtonEvent(report)
                } else if Self.isReportingStateNotification(report) {
                    handleReportingStateNotification(report)
                }
                // function 1/其他 function 2 等忽略
            } else {
                // init 阶段: 按 function ID 路由
                switch functionId {
                case 0:
                    switch Self.reprogInitFunction0Route(report) {
                    case .divertedButtonEvent:
                        #if DEBUG
                        LogiTrace.log("[Session] init-phase REPROG func0 routed as button event", device: deviceInfo.name)
                        #endif
                        handleDivertedButtonEvent(report)
                    case .getControlCountResponse:
                        handleGetControlCountResponse(report)
                    case .ignored:
                        #if DEBUG
                        let softwareId = report[3] & 0x0F
                        LogiTrace.log(
                            "[Session] init-phase REPROG func0 ignored swid=\(String(format: "0x%02X", softwareId))",
                            device: deviceInfo.name
                        )
                        #endif
                    }
                case 1: handleGetControlInfoResponse(report)
                // Redundant fallback: normal reporting queries have a timer and route above.
                case 2 where Self.isGetControlReportingQueryResponse(report):
                    handleGetControlReportingResponse(report)
                default: break  // ACK 等直接忽略, 不当作 button event
                }
            }
            return
        }

        // DeviceNameType (0x0005) fn2 getDeviceType 响应: report[4] = 权威设备类型枚举.
        // 纯显示用: 存到当前 slot 的 hidppDeviceType, 刷新 sidebar. (deviceIndex 此刻已 scoped 到该 slot.)
        if let dntIdx = featureIndex[Self.featureDeviceNameType], featureIdx == dntIdx, functionId == 2 {
            if report.count > 4,
               let devIdx = receiverPairedDevices.firstIndex(where: { $0.slot == deviceIndex }) {
                receiverPairedDevices[devIdx].hidppDeviceType = report[4]
                LogiDebugPanel.log(device: deviceInfo.name, type: .info,
                    message: "Slot \(deviceIndex) device type: \(receiverPairedDevices[devIdx].hidppDeviceTypeName ?? "--")")
                NotificationCenter.default.post(name: LogiSessionManager.sessionChangedNotification, object: nil)
            }
            return
        }

        // Haptic (0x19B0) responses: fn0=GetCapabilities, fn1=GetState; fn2/fn4 仅为 ACK
        if let hapticIdx = featureIndex[Self.featureHaptic], featureIdx == hapticIdx {
            switch functionId {
            case 0:
                guard let mask = Self.parseHapticCapabilitiesMask(report) else { break }
                hapticWaveformMask = mask
                let names = HIDPPInfo.hapticWaveforms
                    .filter { (mask >> UInt32($0.id)) & 1 != 0 }
                    .map { $0.name }
                LogiDebugPanel.log("[\(deviceInfo.name)] HAPTIC capabilities: \(names.count) waveforms [\(names.joined(separator: ", "))]")
                NotificationCenter.default.post(name: Self.hapticStateDidChangeNotification, object: self)
            case 1:
                guard let state = Self.parseHapticState(report) else { break }
                hapticState = state
                LogiDebugPanel.log("[\(deviceInfo.name)] HAPTIC state: \(state.enabled ? "on" : "off"), level=\(state.level)\(state.fourLevelsOnly ? " (4-level device)" : "")")
                NotificationCenter.default.post(name: Self.hapticStateDidChangeNotification, object: self)
            default:
                break  // SetState / PlayWaveform 的 ACK
            }
            return
        }

        // Scroll Force / SmartShift Enhanced (0x2111) responses: fn0=Capabilities, fn1=Status; fn2=SetState ACK
        if let scrollForceIdx = featureIndex[Self.featureSmartShiftEnhanced], featureIdx == scrollForceIdx {
            switch functionId {
            case 0:
                guard let tunable = Self.parseScrollForceTunableTorque(report) else { break }
                scrollForceTunableTorque = tunable
                LogiDebugPanel.log("[\(deviceInfo.name)] ScrollForce capabilities: tunable torque \(tunable ? "supported" : "unsupported")")
                NotificationCenter.default.post(name: Self.scrollForceStateDidChangeNotification, object: self)
            case 1:
                guard let status = Self.parseScrollForceStatus(report) else { break }
                scrollForceStatus = status
                LogiDebugPanel.log("[\(deviceInfo.name)] ScrollForce status: mode=\(status.mode), torque=\(status.torque)")
                NotificationCenter.default.post(name: Self.scrollForceStateDidChangeNotification, object: self)
                if case .enhanced(let ssIdx) = pendingSmartShiftToggle, ssIdx == scrollForceIdx {
                    pendingSmartShiftToggle = nil
                    let newMode: UInt8 = (status.mode == 2) ? 1 : 2
                    LogiDebugPanel.log("[\(deviceInfo.name)] SmartShift Enhanced: \(status.mode == 2 ? "ratchet" : "freewheel") -> \(newMode == 2 ? "ratchet" : "freewheel")")
                    if sendRequest(featureIndex: scrollForceIdx, functionId: 2, params: [newMode, 0x00, 0x00]) {
                        scrollForceStatus = ScrollForceStatus(mode: newMode, torque: status.torque)
                        NotificationCenter.default.post(name: Self.scrollForceStateDidChangeNotification, object: self)
                    }
                }
                #if DEBUG
                if let probe = pendingDebugSmartShiftReadProbe, probe.enhanced && probe.featureIndex == scrollForceIdx {
                    pendingDebugSmartShiftReadProbe = nil
                    debugSmartShiftProbeTimer?.invalidate()
                    debugSmartShiftProbeTimer = nil
                    probe.completion(DebugSmartShiftProbeResult(supported: true, enhanced: true, mode: status.mode))
                }
                #endif
            case 2:
                #if DEBUG
                if let probe = pendingDebugSmartShiftSetProbe, probe.enhanced && probe.featureIndex == scrollForceIdx {
                    pendingDebugSmartShiftSetProbe = nil
                    debugSmartShiftProbeTimer?.invalidate()
                    debugSmartShiftProbeTimer = nil
                    probe.completion(true)
                }
                #endif
            default:
                break
            }
            return
        }

        // Force Sensing (0x19C0) responses: fn1=ButtonInfo, fn2=Current; fn3 仅为 ACK
        if let forceSensingIdx = featureIndex[Self.featureForceSensing], featureIdx == forceSensingIdx {
            switch functionId {
            case 1:
                guard let info = Self.parseForceSensingInfo(report) else { break }
                forceSensingInfo = info
                LogiDebugPanel.log("[\(deviceInfo.name)] ForceSensing info: changeable=\(info.changeable), range=\(info.minValue)-\(info.maxValue), default=\(info.defaultValue)")
                NotificationCenter.default.post(name: Self.forceSensingStateDidChangeNotification, object: self)
            case 2:
                guard let current = Self.parseForceSensingCurrent(report) else { break }
                forceSensingCurrent = current
                LogiDebugPanel.log("[\(deviceInfo.name)] ForceSensing current: \(current)")
                NotificationCenter.default.post(name: Self.forceSensingStateDidChangeNotification, object: self)
            default:
                break  // ButtonCount / SetConfig 的 ACK
            }
            return
        }

        // Legacy SmartShift (0x2110) response (pending toggle or debug probe)
        if case .legacy(let smartShiftIdx) = pendingSmartShiftToggle, featureIdx == smartShiftIdx && functionId == 0 {
            pendingSmartShiftToggle = nil
            let currentMode = report[4]  // 1=freewheel, 2=ratchet
            let newMode: UInt8 = (currentMode == 2) ? 1 : 2
            LogiDebugPanel.log("[\(deviceInfo.name)] SmartShift: \(currentMode == 2 ? "ratchet" : "freewheel") -> \(newMode == 2 ? "ratchet" : "freewheel")")
            // setRatchetControlMode: function 1, params: wheelMode
            sendRequest(featureIndex: smartShiftIdx, functionId: 1, params: [newMode])
            return
        }
        #if DEBUG
        if let probe = pendingDebugSmartShiftReadProbe, !probe.enhanced && featureIdx == probe.featureIndex && functionId == 0 {
            pendingDebugSmartShiftReadProbe = nil
            debugSmartShiftProbeTimer?.invalidate()
            debugSmartShiftProbeTimer = nil
            probe.completion(DebugSmartShiftProbeResult(supported: true, enhanced: false, mode: report[4]))
            return
        }
        if let probe = pendingDebugSmartShiftSetProbe, !probe.enhanced && featureIdx == probe.featureIndex && functionId == 1 {
            pendingDebugSmartShiftSetProbe = nil
            debugSmartShiftProbeTimer?.invalidate()
            debugSmartShiftProbeTimer = nil
            probe.completion(true)
            return
        }
        #endif

        // DPI list response (getSensorDpiList, function 1)
        if let listQuery = pendingDPIListQuery, featureIdx == listQuery.featureIndex && functionId == 1 {
            pendingDPIListQuery = nil
            let parsed = Self.parseSensorDPIList(report)
            dpiSteps = parsed.steps
            dpiStepSize = parsed.stepSize
            if parsed.stepSize > 0, let first = parsed.steps.first, let last = parsed.steps.last {
                LogiDebugPanel.log("[\(deviceInfo.name)] DPI range: \(first)-\(last) step \(parsed.stepSize) (\(parsed.steps.count) levels)")
            } else {
                LogiDebugPanel.log("[\(deviceInfo.name)] DPI list: \(dpiSteps)")
            }

            // 继续: 查询当前 DPI 并执行切换
            sendRequest(featureIndex: listQuery.featureIndex, functionId: 2, params: [0x00])
            pendingDPICycle = (listQuery.featureIndex, listQuery.direction)
            return
        }

        // DPI response (pending cycle)
        if let dpiInfo = pendingDPICycle, featureIdx == dpiInfo.featureIndex && functionId == 2 {
            pendingDPICycle = nil
            guard let curDPI = Self.parseSensorDPI(report) else { return }
            currentDPI = curDPI

            // Find next/prev DPI step
            let sortedSteps = dpiSteps.sorted()
            let newDPI: UInt16
            if dpiInfo.direction == .up {
                newDPI = sortedSteps.first(where: { $0 > curDPI }) ?? sortedSteps.last ?? curDPI
            } else {
                newDPI = sortedSteps.last(where: { $0 < curDPI }) ?? sortedSteps.first ?? curDPI
            }

            if newDPI != curDPI {
                LogiDebugPanel.log("[\(deviceInfo.name)] DPI: \(curDPI) -> \(newDPI)")
                // setSensorDpi: function 3, params: sensorIdx(1) + dpi(2)
                if sendRequest(featureIndex: dpiInfo.featureIndex, functionId: 3, params: [0x00, UInt8(newDPI >> 8), UInt8(newDPI & 0xFF)]) {
                    currentDPI = newDPI
                }
            } else {
                LogiDebugPanel.log("[\(deviceInfo.name)] DPI: \(curDPI) (already at limit)")
            }
            return
        }

        #if DEBUG
        if let probe = pendingDebugDPIListProbe, featureIdx == probe.featureIndex && functionId == 1 {
            pendingDebugDPIListProbe = nil
            let parsed = Self.parseSensorDPIList(report)
            dpiSteps = parsed.steps
            dpiStepSize = parsed.stepSize
            pendingDebugDPIReadProbe = (probe.featureIndex, probe.completion)
            sendRequest(featureIndex: probe.featureIndex, functionId: 2, params: [0x00])
            return
        }

        if let probe = pendingDebugDPIReadProbe, featureIdx == probe.featureIndex && functionId == 2 {
            pendingDebugDPIReadProbe = nil
            debugDPIProbeTimer?.invalidate()
            debugDPIProbeTimer = nil
            let curDPI = Self.parseSensorDPI(report) ?? 0
            currentDPI = curDPI
            probe.completion(DebugDPIProbeResult(
                supported: true,
                currentDPI: curDPI,
                steps: dpiSteps,
                stepSize: dpiStepSize
            ))
            return
        }

        if let probe = pendingDebugDPISetProbe, featureIdx == probe.featureIndex && functionId == 3 {
            pendingDebugDPISetProbe = nil
            debugDPIProbeTimer?.invalidate()
            debugDPIProbeTimer = nil
            if let applied = Self.parseSensorDPI(report), applied > 0 {
                currentDPI = applied
            } else {
                currentDPI = probe.targetDPI
            }
            probe.completion(true)
            return
        }
        #endif

        // AdjustableDPI (0x2201) setSensorDpi ACK (function 3): keep cached currentDPI in sync with hardware echo
        if let dpiIdx = featureIndex[Self.featureAdjustableDPI], featureIdx == dpiIdx && functionId == 3 {
            if let applied = Self.parseSensorDPI(report), applied > 0 {
                currentDPI = applied
            }
            return
        }

        // ChangeHost response (getHostInfo, function 0) - 用于 cycle
        if let hostIdx = pendingHostCycle, featureIdx == hostIdx && functionId == 0 {
            pendingHostCycle = nil
            let hostCount = report[4]
            guard hostCount > 0 else { return }
            let currentHost = report[5]
            let nextHost = (currentHost + 1) % hostCount
            LogiDebugPanel.log("[\(deviceInfo.name)] Host: \(currentHost + 1)/\(hostCount) -> \(nextHost + 1)")
            switchToHost(featureIndex: hostIdx, hostIndex: nextHost)
            return
        }

        // HiResWheel response (pending HiRes toggle or ScrollInvert toggle)
        if let hiresIdx = featureIndex[Self.featureHiResWheel], featureIdx == hiresIdx {
            if pendingHiResScrollToggle && functionId == 1 {  // getWheelMode response (function 1)
                let currentMode = report[4]
                let newMode = currentMode ^ 0x02  // Toggle bit 1 (resolution)
                sendRequest(featureIndex: hiresIdx, functionId: 2, params: [newMode])
                pendingHiResScrollToggle = false
                LogiDebugPanel.log("[\(deviceInfo.name)] HiResScroll: \((newMode & 0x02) != 0 ? "ON" : "OFF")")
                return
            }
            if pendingScrollInvertToggle && functionId == 1 {  // getWheelMode response (function 1)
                let currentMode = report[4]
                let newMode = currentMode ^ 0x04  // Toggle bit 2 (invert)
                sendRequest(featureIndex: hiresIdx, functionId: 2, params: [newMode])
                pendingScrollInvertToggle = false
                LogiDebugPanel.log("[\(deviceInfo.name)] ScrollInvert: \((newMode & 0x04) != 0 ? "ON" : "OFF")")
                return
            }
        }

        // ThumbWheel response
        if let thumbIdx = featureIndex[Self.featureThumbWheel], featureIdx == thumbIdx {
            if pendingThumbWheelToggle && functionId == 1 {  // getThumbWheelStatus response (function 1)
                let byte1 = report[4]
                let byte2 = report[5]
                let newByte1 = byte1 ^ 0x01  // Toggle bit 0 (divert mode)
                sendRequest(featureIndex: thumbIdx, functionId: 2, params: [newByte1, byte2])
                pendingThumbWheelToggle = false
                LogiDebugPanel.log("[\(deviceInfo.name)] ThumbWheel: \((newByte1 & 0x01) != 0 ? "DIVERT" : "NORMAL")")
                return
            }
        }

        // PointerSpeed response
        if let speedIdx = featureIndex[Self.featurePointerSpeed], featureIdx == speedIdx {
            if pendingPointerSpeedCycle && functionId == 0 {  // getPointerSpeed response (function 0)
                let currentHi = report[4]
                let currentLo = report[5]
                let currentSpeed = (UInt16(currentHi) << 8) | UInt16(currentLo)

                // Cycle through presets: 0.5x(128) → 1x(256) → 1.5x(384) → 2x(512→clamped to 511) → 0.5x
                let presets: [UInt16] = [0x0080, 0x0100, 0x0180, 0x01FF]
                let nextSpeed: UInt16
                if let idx = presets.firstIndex(where: { $0 > currentSpeed }) {
                    nextSpeed = presets[idx]
                } else {
                    nextSpeed = presets[0]  // Wrap around to 0.5x
                }

                sendRequest(featureIndex: speedIdx, functionId: 1,
                            params: [UInt8(nextSpeed >> 8), UInt8(nextSpeed & 0xFF)])
                pendingPointerSpeedCycle = false
                let speedStr = String(format: "%.1fx", Double(nextSpeed) / 256.0)
                LogiDebugPanel.log("[\(deviceInfo.name)] PointerSpeed: \(speedStr)")
                return
            }
        }
    }

    private func handleDiscoveryResponse(_ report: UnsafeBufferPointer<UInt8>) {
        let discoveredIndex = report[4]
        LogiDebugPanel.log("[\(deviceInfo.name)] IRoot response: discoveredIndex=\(String(format: "0x%02X", discoveredIndex))")
        finishActiveDiscovery(with: discoveredIndex == 0 ? nil : discoveredIndex)
    }

    private func handleGetControlCountResponse(_ report: UnsafeBufferPointer<UInt8>) {
        reprogControlCount = Int(report[4])
        reprogQueryIndex = 0
        controlInfoRetryCounts.removeAll()
        discoveredControls.removeAll()
        LogiDebugPanel.log("[\(deviceInfo.name)] GetControlCount = \(reprogControlCount)")
        if reprogControlCount > 0, let idx = featureIndex[Self.featureReprogV4] {
            sendGetControlInfo(featureIndex: idx, index: 0)
        } else {
            // 设备声明 0 个可编程控件: discovery 走到终点, 记为握手完成.
            markHandshakeComplete()
            NotificationCenter.default.post(name: LogiSessionManager.reportingQueryDidCompleteNotification, object: nil)
            LogiSessionManager.shared.recomputeAndNotifyActivityState()
            // 无可 divert 控件, 但仍需推进接管 sweep 到下一个 slot.
            receiverSlotDiscoveryDidFinish(didDivert: false)
        }
    }

    private func handleGetControlInfoResponse(_ report: UnsafeBufferPointer<UInt8>) {
        guard report.count >= 11 else { return }
        let cid = (UInt16(report[4]) << 8) | UInt16(report[5])
        let taskId = (UInt16(report[6]) << 8) | UInt16(report[7])
        let flags1 = report[8]
        let flags2: UInt8 = report.count > 12 ? report[12] : 0
        let flags = UInt16(flags1) | (UInt16(flags2) << 8)
        // Solaar: bit 4 = reprogrammable (0x10), bit 5 = divertable (0x20)
        let isDivertable = (flags & 0x20) != 0

        discoveredControls.append(ControlInfo(cid: cid, taskId: taskId, flags: flags, isDivertable: isDivertable))
        LogiDebugPanel.log("[\(deviceInfo.name)] Control[\(reprogQueryIndex)]: CID=\(String(format: "0x%04X", cid)) flags=\(String(format: "0x%04X", flags)) divertable=\(isDivertable)")

        advanceControlInfoQuery()
    }

    // MARK: - GetControlReporting Query (function 2)

    /// 重跑 GetControlReporting 循环,刷新所有 control 的 reportingFlags / targetCID.
    /// 用于 UI 轮询冲突状态时调用(通过 LogiSessionManager.refreshReportingStates 节流).
    /// 不重新发现 feature / control,开销小(只是 N 个 HID++ 请求).
    /// 前提:初始 discovery 必须已完成;否则无 featureIndex / discoveredControls,直接跳过.
    /// 进行中(timer 未 nil)也跳过,避免 reportingQueryIndex 被重置导致错位.
    @discardableResult
    func refreshReportingState() -> Bool {
        guard connectionMode != .unsupported,
              currentReceiverTargetIsConnected,
              !discoveredControls.isEmpty,
              featureIndex[Self.featureReprogV4] != nil else { return false }
        if reportingQueryTimer != nil { return false }
        LogiDebugPanel.log("[\(deviceInfo.name)] Refreshing reporting state (throttled)")
        startReportingQuery()
        return true
    }

    /// 开始逐个查询按键的 reporting 状态
    private func startReportingQuery() {
        pendingBLEUndivertGuardQueries.removeAll()
        reportingQueryIndex = 0
        for index in discoveredControls.indices {
            discoveredControls[index].reportingQueried = false
        }
        guard !discoveredControls.isEmpty, let idx = featureIndex[Self.featureReprogV4] else {
            divertBoundControls()
            // 镜像 advanceReportingQuery 正常终态: 即使 controls 为空也必须 post,
            // 否则 Self-Test Wizard 的 "wait reportingDidComplete" 会无限挂起.
            NotificationCenter.default.post(name: LogiSessionManager.reportingQueryDidCompleteNotification, object: nil)
            LogiSessionManager.shared.recomputeAndNotifyActivityState()
            return
        }
        LogiDebugPanel.log("[\(deviceInfo.name)] Querying reporting state for \(discoveredControls.count) controls...")
        sendGetControlReporting(featureIndex: idx, controlIndex: 0)
        // timer 刚被创建, 通知 Manager 汇总 activity 状态 (幂等, 无变化时不 post)
        LogiSessionManager.shared.recomputeAndNotifyActivityState()
    }

    private func sendGetControlReporting(featureIndex: UInt8, controlIndex: Int) {
        guard controlIndex < discoveredControls.count else { return }
        let cid = discoveredControls[controlIndex].cid
        // GetControlReporting: function 2, params: CID(2)
        sendRequest(featureIndex: featureIndex, functionId: 2,
                    params: [UInt8(cid >> 8), UInt8(cid & 0xFF)])
        scheduleReportingTimeout(index: controlIndex)
    }

    private func scheduleReportingTimeout(index: Int) {
        reportingQueryTimer?.invalidate()
        reportingQueryTimer = Timer.scheduledTimer(withTimeInterval: Self.reprogQueryTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            LogiDebugPanel.log("[\(self.deviceInfo.name)] GetControlReporting[\(index)] timed out, skipping")
            self.advanceReportingQuery()
        }
    }

    /// 推进 reporting 查询 (正常响应 / 错误 / 超时 都调此方法)
    private func advanceReportingQuery() {
        reportingQueryTimer?.invalidate()
        reportingQueryTimer = nil
        reportingQueryIndex += 1
        if reportingQueryIndex < discoveredControls.count, let reprogIdx = featureIndex[Self.featureReprogV4] {
            sendGetControlReporting(featureIndex: reprogIdx, controlIndex: reportingQueryIndex)
        } else {
            LogiDebugPanel.log("[\(deviceInfo.name)] Reporting query complete")
            divertBoundControls()
            // 先让 divertBoundControls 置 reprogInitComplete=true / handshakeComplete=true, 再通知
            // 观察者, 避免 main-queue observer 在状态翻转前就读到 stale 值.
            NotificationCenter.default.post(name: LogiSessionManager.reportingQueryDidCompleteNotification, object: nil)
            // reportingQueryTimer 此时已 nil, 若 discoveryInFlight 也为 false 则 activity 真正结束.
            LogiSessionManager.shared.recomputeAndNotifyActivityState()
        }
    }

    private func handleGetControlReportingResponse(_ report: UnsafeBufferPointer<UInt8>) {
        guard let response = Self.parseReportingResponse(report) else { return }
        let expectedCID = reportingQueryIndex < discoveredControls.count
            ? discoveredControls[reportingQueryIndex].cid
            : nil
        let matchesExpectedCID = expectedCID == response.cid

        updateDiscoveredControlReportingState(response, markQueried: matchesExpectedCID)

        let cidName = LogiCIDDirectory.name(forCID: response.cid)
        let flagParts: [String] = [
            (response.reportingFlags & 0x01) != 0 ? "tmpDivert" : nil,
            (response.reportingFlags & 0x02) != 0 ? "persistDivert" : nil,
            (response.reportingFlags & 0x04) != 0 ? "tmpRemap" : nil,
            (response.reportingFlags & 0x08) != 0 ? "persistRemap" : nil,
        ].compactMap { $0 }
        let flagStr = flagParts.isEmpty ? "none" : flagParts.joined(separator: ",")
        let targetStr = response.targetCID != response.cid && response.targetCID != 0
            ? " -> \(String(format: "0x%04X", response.targetCID))(\(LogiCIDDirectory.name(forCID: response.targetCID)))"
            : ""
        LogiDebugPanel.log("[\(deviceInfo.name)] Reporting[\(cidName)]: flags=\(flagStr)\(targetStr)")

        guard matchesExpectedCID else {
            let expected = expectedCID.map { String(format: "0x%04X", $0) } ?? "none"
            LogiDebugPanel.log("[\(deviceInfo.name)] Stale GetControlReporting response for 0x\(String(format: "%04X", response.cid)) dropped (expected \(expected))")
            return
        }

        // 继续查询下一个 (或完成)
        advanceReportingQuery()
    }

    private func handleSetControlReportingAck(_ report: UnsafeBufferPointer<UInt8>) {
        guard let ack = Self.parseSetControlReportingAck(report) else { return }
        let isOwnAck = consumePendingSetControlReportingAck(ack)
        #if DEBUG
        LogiTrace.log(
            "[Session] handle SetReporting ACK cid=\(String(format: "0x%04X", ack.cid)) flags=\(String(format: "0x%02X", ack.flagsByte)) target=\(String(format: "0x%04X", ack.targetCID)) own=\(isOwnAck) lastApplied=\(LogiTrace.cids(lastApplied)) diverted=\(LogiTrace.cids(divertedCIDs))",
            device: deviceInfo.name
        )
        #endif
        guard let cid = Self.reassertionCIDForSetControlReportingAck(
            lastApplied: lastApplied,
            divertedCIDs: divertedCIDs,
            ack: ack,
            isOwnAck: isOwnAck
        ) else {
            #if DEBUG
            LogiTrace.log("[Session] SetReporting ACK did not imply external clear", device: deviceInfo.name)
            #endif
            return
        }

        handleExternallyClearedDivert(cid: cid, reason: "SetControlReporting ACK")
    }

    private func handleReportingStateNotification(_ report: UnsafeBufferPointer<UInt8>) {
        guard let state = Self.parseReportingStateNotification(report) else { return }
        updateDiscoveredControlReportingState(state, markQueried: true)
        #if DEBUG
        LogiTrace.log(
            "[Session] reporting notification cid=\(String(format: "0x%04X", state.cid)) flags=\(String(format: "0x%02X", state.reportingFlags)) target=\(String(format: "0x%04X", state.targetCID)) lastApplied=\(LogiTrace.cids(lastApplied)) diverted=\(LogiTrace.cids(divertedCIDs))",
            device: deviceInfo.name
        )
        #endif
        if handleStandardButtonGuardState(state, reason: "native-first reporting notification") {
            return
        }
        guard let cid = Self.reassertionCIDForReportingState(
                lastApplied: lastApplied,
                divertedCIDs: divertedCIDs,
                state: state
              ) else {
            #if DEBUG
            LogiTrace.log("[Session] reporting notification did not imply external clear", device: deviceInfo.name)
            #endif
            return
        }

        handleExternallyClearedDivert(cid: cid, reason: "reporting notification")
    }

    private func handleExternallyClearedDivert(cid: UInt16, reason: String) {
        #if DEBUG
        LogiTrace.log(
            "[Session] external clear detected reason=\(reason) cid=\(String(format: "0x%04X", cid)) before lastApplied=\(LogiTrace.cids(lastApplied)) diverted=\(LogiTrace.cids(divertedCIDs))",
            device: deviceInfo.name
        )
        #endif
        lastApplied.remove(cid)
        divertedCIDs.remove(cid)
        releaseActiveButtonState(for: [cid], reason: "divert cleared externally", cancelReason: .cancelExternalDivertLoss)
        let mode = LogiSessionManager.shared.recordExternalClear(for: ownershipKey(forCID: cid))
        guard Self.shouldReassertAfterExternalClear(mode: mode) else {
            LogiDebugPanel.log("[\(deviceInfo.name)] External \(reason) cleared divert for \(String(format: "0x%04X", cid)); reassert suspended (\(mode.debugLabel))")
            return
        }
        LogiDebugPanel.log("[\(deviceInfo.name)] External \(reason) cleared divert for \(String(format: "0x%04X", cid)); scheduling reassert")
        scheduleDivertReassertion()
    }

    private static func shouldReassertAfterExternalClear(mode: LogiButtonDeliveryMode) -> Bool {
        return shouldUseHIDPPDelivery(mode: mode)
    }

    #if DEBUG
    internal static func shouldReassertAfterExternalClearForTests(mode: LogiButtonDeliveryMode) -> Bool {
        return shouldReassertAfterExternalClear(mode: mode)
    }
    #endif

    private func scheduleDivertReassertion(forSlot slot: UInt8? = nil) {
        let targetSlot = slot ?? deviceIndex
        guard divertReassertionWorkItems[targetSlot] == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.divertReassertionWorkItems.removeValue(forKey: targetSlot)
            self.reassertDesiredDiverts(forSlot: targetSlot)
        }
        divertReassertionWorkItems[targetSlot] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.divertReassertionDelay, execute: item)
    }

    private func reassertDesiredDiverts(forSlot slot: UInt8? = nil) {
        let targetSlot = slot ?? deviceIndex
        withScopedSlot(targetSlot) {
            guard reprogInitComplete,
                  currentReceiverTargetIsConnected,
                  featureIndex[Self.featureReprogV4] != nil else {
                #if DEBUG
                LogiTrace.log(
                    "[Session] reassertDesiredDiverts skipped slot=\(targetSlot) reprogInit=\(reprogInitComplete) connected=\(currentReceiverTargetIsConnected) hasReprog=\(featureIndex[Self.featureReprogV4] != nil)",
                    device: deviceInfo.name
                )
                #endif
                return
            }

            #if DEBUG
            LogiTrace.log("[Session] reassertDesiredDiverts slot=\(targetSlot) recording=\(LogiCenter.shared.isRecording)", device: deviceInfo.name)
            #endif
            if let includingPrimaryButtons = LogiCenter.shared.recordingIncludesPrimaryButtons {
                temporarilyDivertCurrentSlot(includingPrimaryButtons: includingPrimaryButtons)
            } else {
                let codes = LogiCenter.shared.registry.codesForDevice(
                    deviceInfo,
                    alternateDevice: pairedInputDevice(forSlot: targetSlot)
                )
                applyUsageToCurrentSlot(codes)
            }
        }
    }

    /// 初始化完成后: 按 binding 状态 divert 对应按键.
    /// 不再扫全部 divertable 控件 - 避免覆盖 Logitech Options+ 等第三方进程的 divert 设置.
    /// 跨启动残留: 本进程 Set 为空, 仅能处理当前 bound CID; 曾绑定但已解绑的残留依赖设备断电/重连自然清除 (tmpDivert 固件态).
    private func divertBoundControls() {
        reconcileAppliedDivertsWithQueriedState()
        reprogInitComplete = true
        handshakeComplete = true
        setDiscoveryInFlight(false)
        #if DEBUG
        LogiTrace.log("[Session] divertBoundControls prime registry discovered=\(discoveredControls.count) recording=\(LogiCenter.shared.isRecording)", device: deviceInfo.name)
        #endif
        if let includingPrimaryButtons = LogiCenter.shared.recordingIncludesPrimaryButtons {
            temporarilyDivertAll(includingPrimaryButtons: includingPrimaryButtons)
        } else {
            primeFromRegistry()
        }
        LogiDebugPanel.log("[\(deviceInfo.name)] Init complete, listening for button events")
        // 正常 init 终点直接赋值 handshakeComplete, 不经过 markHandshakeComplete.
        // sweep 中: 由 receiverSlotDiscoveryDidFinish 决定推进下一个 slot 还是(巡检 slot)探测可选功能;
        // 非 sweep(BLE / 手动 rediscover): 直接探测可选功能(probeOptionalFeatures 自带 once 守卫).
        if receiverSweepActive {
            receiverSlotDiscoveryDidFinish(didDivert: true)
        } else {
            probeOptionalFeatures()
            // 非 sweep 发现(refresh / 手动 rediscover)完成: 排空热插拔期间入队的 slot.
            pumpPendingDivertQueue()
        }
    }

    private var queriedControlStates: [QueriedControlState] {
        return discoveredControls.map {
            QueriedControlState(
                cid: $0.cid,
                reportingFlags: $0.reportingFlags,
                reportingQueried: $0.reportingQueried
            )
        }
    }

    private func reconcileAppliedDivertsWithQueriedState() {
        let result = Self.reconciledDivertState(
            lastApplied: lastApplied,
            divertedCIDs: divertedCIDs,
            queriedControls: queriedControlStates
        )
        guard !result.lostCIDs.isEmpty else { return }

        releaseActiveButtonState(for: result.lostCIDs, reason: "divert lost", cancelReason: .cancelExternalDivertLoss)
        lastApplied = result.lastApplied
        divertedCIDs = result.divertedCIDs
        for cid in result.lostCIDs.sorted() {
            let mode = LogiSessionManager.shared.recordExternalClear(for: ownershipKey(forCID: cid))
            LogiDebugPanel.log(
                "[\(deviceInfo.name)] Reconciled lost divert state for CID \(String(format: "0x%04X", cid)); delivery=\(mode.debugLabel)"
            )
        }
    }

    private static func reconciledDivertState(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        queriedControls: [QueriedControlState]
    ) -> (lastApplied: Set<UInt16>, divertedCIDs: Set<UInt16>, lostCIDs: Set<UInt16>) {
        let lostCIDs = Set(queriedControls.compactMap { control -> UInt16? in
            guard lastApplied.contains(control.cid),
                  control.reportingQueried,
                  (control.reportingFlags & 0x01) == 0 else {
                return nil
            }
            return control.cid
        })

        return (
            lastApplied: lastApplied.subtracting(lostCIDs),
            divertedCIDs: divertedCIDs.subtracting(lostCIDs),
            lostCIDs: lostCIDs
        )
    }

    #if DEBUG
    internal static func reconciledDivertStateForTests(
        lastApplied: Set<UInt16>,
        divertedCIDs: Set<UInt16>,
        queriedControls: [QueriedControlState]
    ) -> (lastApplied: Set<UInt16>, divertedCIDs: Set<UInt16>) {
        let result = reconciledDivertState(
            lastApplied: lastApplied,
            divertedCIDs: divertedCIDs,
            queriedControls: queriedControls
        )
        return (lastApplied: result.lastApplied, divertedCIDs: result.divertedCIDs)
    }
    #endif

    /// 录制模式: 对所有已接管 slot 临时 divert 所有 divertable 按键
    func temporarilyDivertAll(includingPrimaryButtons: Bool) {
        let targetSlots = managedSlotsForUsageProjection
        for slot in targetSlots {
            withScopedSlot(slot) {
                temporarilyDivertCurrentSlot(includingPrimaryButtons: includingPrimaryButtons)
            }
        }
    }

    private func temporarilyDivertCurrentSlot(includingPrimaryButtons: Bool) {
        guard let idx = featureIndex[Self.featureReprogV4] else { return }
        guard currentReceiverTargetIsConnected else { return }
        let divertable = Set(discoveredControls.filter { $0.isDivertable }.map { $0.cid })
        let plan = Self.recordingDivertPlan(
            divertableCIDs: divertable,
            includingPrimaryButtons: includingPrimaryButtons,
            lastApplied: lastApplied,
            transport: LogiTransportIdentity(connectionMode),
            policy: LogiButtonDeliveryPolicy.default
        )
        #if DEBUG
        LogiTrace.log(
            "[Session] temporarilyDivertAll slot=\(deviceIndex) divertable=\(LogiTrace.cids(divertable)) desired=\(LogiTrace.cids(plan.desired)) toDivert=\(LogiTrace.cids(plan.toDivert)) toUndivert=\(LogiTrace.cids(plan.toUndivert)) beforeLastApplied=\(LogiTrace.cids(lastApplied))",
            device: deviceInfo.name
        )
        #endif
        releaseActiveButtonState(for: plan.toUndivert, reason: "recording uses native mouse events", cancelReason: .cancelRecordingTakeover)
        var applied = lastApplied
        for cid in plan.toDivert.sorted() {
            if setControlReporting(featureIndex: idx, cid: cid, divert: true) {
                applied.insert(cid)
            }
        }
        for cid in plan.toUndivert.sorted() {
            if setControlReporting(featureIndex: idx, cid: cid, divert: false) {
                applied.remove(cid)
            }
        }
        // Only record CIDs whose hardware write succeeded so restoreDivertToBindings
        // retries any failed ON and keeps tracking any failed OFF.
        self.lastApplied = applied
        LogiDebugPanel.log("[\(deviceInfo.name)] Temporarily diverted \(applied.count)/\(divertable.count) controls (recording mode, slot \(deviceIndex))")
    }

    /// 录制结束: 恢复到只 divert 有绑定的状态
    func restoreDivertToBindings() {
        #if DEBUG
        LogiTrace.log("[Session] restoreDivertToBindings via registry", device: deviceInfo.name)
        #endif
        primeFromRegistry()
    }

    private func handleDivertedButtonEvent(_ report: UnsafeBufferPointer<UInt8>) {
        var activeCIDs: Set<UInt16> = []
        var offset = 4
        while offset + 1 < report.count {
            let cid = (UInt16(report[offset]) << 8) | UInt16(report[offset + 1])
            if cid == 0 { break }
            activeCIDs.insert(cid)
            offset += 2
        }
        #if DEBUG
        let previousCIDs = buttonStateTracker.activeCIDs
        LogiDebugPanel.log(
            device: deviceInfo.name,
            type: .buttonEvent,
            message: "Button RAW: active=\(debugCIDList(activeCIDs)) previous=\(debugCIDList(previousCIDs)) report=\(debugReportBytes(report))"
        )
        #endif
        let delta = buttonStateTracker.update(activeCIDs: activeCIDs)
        #if DEBUG
        LogiDebugPanel.log(
            device: deviceInfo.name,
            type: .buttonEvent,
            message: "Button DELTA: pressed=\(debugCIDList(delta.pressed)) released=\(debugCIDList(delta.released)) now=\(debugCIDList(buttonStateTracker.activeCIDs))"
        )
        #endif
        for cid in delta.pressed {
            let cidName = LogiCIDDirectory.name(forCID: cid)
            LogiDebugPanel.log(device: deviceInfo.name, type: .buttonEvent, message: "Button DOWN: CID \(String(format: "0x%04X", cid)) (\(cidName))")
            dispatchButtonEvent(cid: cid, isDown: true)
        }
        for cid in delta.released {
            let cidName = LogiCIDDirectory.name(forCID: cid)
            LogiDebugPanel.log(device: deviceInfo.name, type: .buttonEvent, message: "Button UP: CID \(String(format: "0x%04X", cid)) (\(cidName))")
            dispatchButtonEvent(cid: cid, isDown: false)
        }
    }

    #if DEBUG
    private func debugCIDList(_ cids: Set<UInt16>) -> String {
        guard !cids.isEmpty else { return "[]" }
        let values = cids.sorted().map { cid in
            "\(String(format: "0x%04X", cid))(\(LogiCIDDirectory.name(forCID: cid)))"
        }
        return "[\(values.joined(separator: ","))]"
    }

    private func debugReportBytes(_ report: UnsafeBufferPointer<UInt8>) -> String {
        report.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func debugDispatchResultLabel(_ result: LogiDispatchResult) -> String {
        switch result {
        case .consumed:
            return "consumed"
        case .unhandled:
            return "unhandled"
        case .logiAction(let name):
            return "logiAction(\(name))"
        }
    }
    #endif

    // MARK: - Event Dispatch

    /// Emit explicit cancellation releases when Mos changes divert/session ownership and a
    /// physical release may never arrive. Unwinds scroll hotkeys, stateful bindings, virtual
    /// modifiers, and replayed native buttons without triggering tap-click replays.
    private func releaseAllActiveButtonState(reason: String, cancelReason: InputReleaseReason) {
        emitSyntheticButtonReleases(
            for: buttonStateTracker.releaseAll(),
            reason: reason,
            cancelReason: cancelReason
        )
    }

    private func releaseActiveButtonState(
        for cids: Set<UInt16>,
        reason: String,
        cancelReason: InputReleaseReason
    ) {
        emitSyntheticButtonReleases(
            for: buttonStateTracker.releaseActiveCIDs(in: cids),
            reason: reason,
            cancelReason: cancelReason
        )
    }

    private func emitSyntheticButtonReleases(
        for cids: Set<UInt16>,
        reason: String,
        cancelReason: InputReleaseReason
    ) {
        let bridge = LogiCenter.shared.externalBridge
        for cid in cids.sorted() {
            let cidName = LogiCIDDirectory.name(forCID: cid)
            LogiDebugPanel.log(
                device: deviceInfo.name,
                type: .buttonEvent,
                message: "Synthetic Button CANCEL: CID \(String(format: "0x%04X", cid)) (\(cidName)) [\(reason)]"
            )
            let event = makeButtonEvent(cid: cid, isDown: false)
            _ = bridge.handleLogiScrollHotkey(code: event.code, phase: .up, device: event.runtimeDeviceID)
            bridge.cancelLogiButtonEvent(event, reason: cancelReason)
        }
    }

    private func makeButtonEvent(cid: UInt16, isDown: Bool) -> InputEvent {
        let currentFlags = CGEventSource.flagsState(.combinedSessionState)
        let paired = pairedInputDevice(forSlot: deviceIndex)
        return InputEvent(
            type: .mouse,
            code: LogiCIDDirectory.toMosCode(cid),
            modifiers: currentFlags,
            phase: isDown ? .down : .up,
            source: .hidPP,
            device: paired ?? deviceInfo,
            alternateDevice: paired != nil ? deviceInfo : nil,
            runtimeDeviceID: .hidPP(sessionID: sessionID, slot: deviceIndex)
        )
    }

    private func dispatchButtonEvent(cid: UInt16, isDown: Bool) {
        if isDown {
            LogiSessionManager.shared.noteSessionInteraction(sessionID)
        }
        let event = makeButtonEvent(cid: cid, isDown: isDown)

        // Always-fired raw event (deterministic for wizard + debug observers)
        NotificationCenter.default.post(
            name: LogiCenter.rawButtonEvent,
            object: nil,
            userInfo: [
                "event": event,
                "mosCode": event.code,
                "cid": cid,
                "phase": isDown ? "down" : "up",
            ])

        let bridge = LogiCenter.shared.externalBridge
        let allowNativeStandardReplay = (connectionMode == .receiver)
            && (divertedCIDs.contains(cid) || lastApplied.contains(cid))

        // Unified single-pass routing inside bridge: recording -> release unwind ->
        // exact HID++ binding -> native-alias binding -> ScrollCore hotkey -> native standard replay.
        let result = bridge.dispatchLogiButtonEvent(
            event,
            allowNativeStandardReplay: allowNativeStandardReplay
        )
        #if DEBUG
        let dispatchLabel = debugDispatchResultLabel(result)
        LogiDebugPanel.log(
            device: deviceInfo.name,
            type: .buttonEvent,
            message: "Button DISPATCH: CID \(String(format: "0x%04X", cid)) code=\(event.code) phase=\(isDown ? "down" : "up") result=\(dispatchLabel)"
        )
        NotificationCenter.default.post(
            name: LogiCenter.debugButtonDispatchCompleted,
            object: nil,
            userInfo: [
                "mosCode": event.code,
                "cid": cid,
                "phase": isDown ? "down" : "up",
                "result": dispatchLabel,
                "activeCIDCount": buttonStateTracker.activeCIDs.count,
            ]
        )
        #endif
        switch result {
        case .logiAction(let name) where event.phase == .down:
            executeLogiAction(name)
        case .consumed, .unhandled, .logiAction:
            break
        }
    }

    /// 在当前 session 上执行 Logi 动作
    private func executeLogiAction(_ name: String) {
        switch name {
        case "logiSmartShiftToggle":
            executeSmartShiftToggle()
        case "logiDPICycleUp":
            executeDPICycle(direction: .up)
        case "logiDPICycleDown":
            executeDPICycle(direction: .down)
        case "logiHost1":
            executeChangeHost(hostIndex: 0)
        case "logiHost2":
            executeChangeHost(hostIndex: 1)
        case "logiHost3":
            executeChangeHost(hostIndex: 2)
        case "logiHiResScrollToggle":
            executeHiResScrollToggle()
        case "logiScrollInvertToggle":
            executeScrollInvertToggle()
        case "logiThumbWheelToggle":
            executeThumbWheelToggle()
        case "logiPointerSpeedCycle":
            executePointerSpeedCycle()
        default:
            LogiDebugPanel.log("[\(deviceInfo.name)] Unknown Logi action: \(name)")
        }
    }

    #if DEBUG
    internal func executeLogiActionForTests(_ name: String) {
        executeLogiAction(name)
    }

    internal func configureSlotForTests(
        slot: UInt8,
        reprogFeatureIndex: UInt8 = 0x09,
        divertableCIDs: [UInt16],
        activePressedCIDs: Set<UInt16> = [],
        divertedCIDs: Set<UInt16> = [],
        wirelessPID: UInt16 = 0,
        connected: Bool = true,
        reportingFlagsByCID: [UInt16: UInt8] = [:],
        targetCIDByCID: [UInt16: UInt16] = [:],
        reportingQueried: Bool = false,
        reprogInitComplete: Bool = true
    ) {
        var state = slotStates[slot] ?? PerSlotState()
        state.featureIndex[Self.featureReprogV4] = reprogFeatureIndex
        state.discoveredControls = divertableCIDs.map { cid in
            var info = ControlInfo(cid: cid, taskId: 0, flags: 0, isDivertable: true)
            if let rf = reportingFlagsByCID[cid] {
                info.reportingFlags = rf
                info.reportingQueried = true
            } else {
                info.reportingQueried = reportingQueried
            }
            if let target = targetCIDByCID[cid] {
                info.targetCID = target
            }
            return info
        }
        state.reprogInitComplete = reprogInitComplete
        state.divertedCIDs = divertedCIDs
        state.lastApplied = divertedCIDs
        if !activePressedCIDs.isEmpty {
            _ = state.buttonStateTracker.update(activeCIDs: activePressedCIDs)
        }
        slotStates[slot] = state
        if connectionMode == .receiver {
            receiverManagedSlots.insert(slot)
            if let idx = receiverPairedDevices.firstIndex(where: { $0.slot == slot }) {
                receiverPairedDevices[idx].isConnected = connected
                receiverPairedDevices[idx].wirelessPID = wirelessPID
            } else {
                var paired = ReceiverPairedDevice(slot: slot)
                paired.isConnected = connected
                paired.wirelessPID = wirelessPID
                receiverPairedDevices.append(paired)
            }
        }
    }

    internal func consumeAckForTests(slot: UInt8, cid: UInt16, flagsByte: UInt8, targetCID: UInt16 = 0) -> Bool {
        return withScopedSlot(slot) {
            consumePendingSetControlReportingAck(
                SetControlReportingAck(cid: cid, flagsByte: flagsByte, targetCID: targetCID)
            )
        }
    }

    internal var remainingSlotCountForTests: Int {
        return slotStates.count
    }

    internal func divertedCIDsForSlotForTests(_ slot: UInt8) -> Set<UInt16> {
        return slotStates[slot]?.divertedCIDs ?? []
    }

    internal func lastAppliedCIDsForSlotForTests(_ slot: UInt8) -> Set<UInt16> {
        return slotStates[slot]?.lastApplied ?? []
    }

    internal func injectDivertedButtonEventForTests(slot: UInt8, cid: UInt16, isDown: Bool) {
        withScopedSlot(slot) {
            dispatchButtonEvent(cid: cid, isDown: isDown)
        }
    }
    #endif
}
