//
//  LogiSessionManager.swift
//  Mos
//  Logitech HID 设备管理器 - 通过 IOKit 枚举和监控 Logitech 设备
//  Created by Mos on 2026/3/16.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation
import IOKit
import IOKit.hid

/// Cycle direction for DPI / SmartShift toggle helpers.
public enum Direction { case up, down }

/// Internal manager that orchestrates Logi HID device sessions. The only
/// supported public surface is `LogiCenter` (Step 5's lint script enforces
/// this against the rest of the app). Tests in `MosTests/Logi*Tests.swift`
/// reference internal Logi symbols by design.
internal class LogiSessionManager {
    internal static let shared = LogiSessionManager()
    init() { NSLog("Module initialized: LogiSessionManager") }

    // MARK: - Constants
    static let logitechVendorId: Int = 0x046D
    static let buttonEventNotification = NSNotification.Name("LogiButtonEvent")

    // MARK: - State
    private var hidManager: IOHIDManager?
    private var sessions: [IOHIDDevice: LogiDeviceSession] = [:]
    private(set) var isActive = false
    private let deliveryModes = LogiButtonDeliveryModeStore()
    private var lastInteractedSessionID: UUID?

    #if DEBUG
    internal struct TestingHIDManagerOps {
        var schedule: (IOHIDManager) -> Void
        var open: (IOHIDManager) -> IOReturn
        var teardown: (IOHIDManager) -> Void
    }
    internal var testingHIDManagerOps: TestingHIDManagerOps?
    internal var hasHIDManagerForTests: Bool { hidManager != nil }
    private var testingSessionsForTests: [LogiDeviceSession] = []

    internal func attachSessionForTests(_ session: LogiDeviceSession) {
        testingSessionsForTests.append(session)
    }

    internal func disconnectSessionForTests(_ session: LogiDeviceSession) {
        guard let idx = testingSessionsForTests.firstIndex(where: { $0 === session }) else { return }
        testingSessionsForTests.remove(at: idx)
        handleSessionRemoved(session)
    }
    #endif

    private var allSessions: [LogiDeviceSession] {
        #if DEBUG
        if !testingSessionsForTests.isEmpty {
            return Array(sessions.values) + testingSessionsForTests
        }
        #endif
        return Array(sessions.values)
    }

    func noteSessionInteraction(_ sessionID: UUID) {
        lastInteractedSessionID = sessionID
    }

    // MARK: - Lifecycle

    /// Classify `IOHIDManagerOpen` status for the broad vendor-matched manager (`0x046D`).
    ///
    /// On macOS, `IOHIDManagerOpen` attempts to open every matched HID interface and returns
    /// the last non-zero error even when unrestricted interfaces (such as Vendor HID++
    /// `0xFF43`/`0xFF00`) opened cleanly and remain scheduled on the RunLoop:
    /// - `kIOReturnNotPermitted`: Mouse/Keyboard interfaces blocked by missing Input Monitoring TCC.
    /// - `kIOReturnExclusiveAccess`: another process seized one matched interface exclusively.
    /// Keep the manager active for these partial-open outcomes so `stop()` tears down live
    /// sessions and closes `IOHIDManager`; tear down immediately on all other open failures.
    static func shouldKeepManagerActive(afterOpenResult result: IOReturn) -> Bool {
        return result == kIOReturnSuccess
            || result == kIOReturnNotPermitted
            || result == kIOReturnExclusiveAccess
    }

    func start() {
        guard !isActive else { return }
        if hidManager != nil || !sessions.isEmpty {
            teardownManagerAndSessions()
        }
        LogiDebugPanel.log("[LogitechHID] Starting")

        hidManager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        guard let manager = hidManager else {
            LogiDebugPanel.log("[LogitechHID] Failed to create IOHIDManager")
            return
        }

        // 只匹配 Logitech 设备
        let matchDict: [String: Any] = [
            kIOHIDVendorIDKey as String: LogiSessionManager.logitechVendorId
        ]
        IOHIDManagerSetDeviceMatching(manager, matchDict as CFDictionary)

        // 注册回调 (使用 C 函数指针 + context)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, Self.deviceMatchedCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, Self.deviceRemovedCallback, context)

        // Schedule 到 main RunLoop (HID++ 事件低频, 避免线程同步)
        #if DEBUG
        if let ops = testingHIDManagerOps {
            ops.schedule(manager)
        } else {
            IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        let result = testingHIDManagerOps?.open(manager) ?? IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        #else
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        #endif

        guard Self.shouldKeepManagerActive(afterOpenResult: result) else {
            LogiDebugPanel.log("[LogitechHID] Failed to open IOHIDManager: \(String(format: "0x%08x", result)); cleaning up")
            teardownManagerAndSessions()
            return
        }

        isActive = true
        if result == kIOReturnSuccess {
            LogiDebugPanel.log("[LogitechHID] Started")
        } else {
            LogiDebugPanel.log("[LogitechHID] Started with partial IOHIDManagerOpen status \(String(format: "0x%08x", result)) (restricted interfaces unavailable; unrestricted HID++ interfaces remain active)")
        }
    }

    func stop() {
        guard isActive || hidManager != nil || !sessions.isEmpty else { return }
        LogiDebugPanel.log("[LogitechHID] Stopping")
        teardownManagerAndSessions()
        LogiDebugPanel.log("[LogitechHID] Stopped")
    }

    private func teardownManagerAndSessions() {
        // 清理所有设备会话
        for session in allSessions {
            session.teardown()
        }
        sessions.removeAll()
        #if DEBUG
        testingSessionsForTests.removeAll()
        #endif
        lastReportingRefreshBySession.removeAll()
        lastInteractedSessionID = nil

        if let manager = hidManager {
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            #if DEBUG
            if let ops = testingHIDManagerOps {
                ops.teardown(manager)
            } else {
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
                IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            }
            #else
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            #endif
        }
        hidManager = nil
        isActive = false
        // sessions 被清空后重算一次, 把 lastKnownBusy 归位并让 UI 同步关闭 spinner.
        recomputeAndNotifyActivityState()
    }

    // MARK: - Device Callbacks (C function pointers)

    private static let deviceMatchedCallback: IOHIDDeviceCallback = { context, result, sender, device in
        guard let context = context else { return }
        let manager = Unmanaged<LogiSessionManager>.fromOpaque(context).takeUnretainedValue()
        manager.deviceConnected(device)
    }

    private static let deviceRemovedCallback: IOHIDDeviceCallback = { context, result, sender, device in
        guard let context = context else { return }
        let manager = Unmanaged<LogiSessionManager>.fromOpaque(context).takeUnretainedValue()
        manager.deviceDisconnected(device)
    }

    // MARK: - Device Management

    private func deviceConnected(_ device: IOHIDDevice) {
        // 读取设备信息
        let vendorId = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? 0
        let productId = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        let productName = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Unknown"
        let usagePage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
        let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0

        LogiDebugPanel.log("[LogitechHID] Device connected: \(productName) (VID: \(String(format: "0x%04X", vendorId)), PID: \(String(format: "0x%04X", productId)))")

        // 避免重复会话
        guard sessions[device] == nil else { return }

        // 键盘接口跳过: Mos 对键盘没有 HID++ 用途, 一旦创建会话会在接口上注册
        // input-report 回调, 使键盘无法进入休眠, 导致背光常亮 (issue #948)。
        // 不创建 LogiDeviceSession 即可完全不触碰该 HID 接口。
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        guard Self.shouldAttachSession(
            usagePage: usagePage,
            usage: usage,
            isBLE: transport.lowercased().contains("bluetooth"),
            productId: productId,
            hasMouseCollection: Self.hasMouseCollection(
                IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString)
            )
        ) else {
            LogiDebugPanel.log("[LogitechHID] Skipping keyboard interface (keeps device awake): \(productName)")
            return
        }

        // 创建会话
        let session = LogiDeviceSession(hidDevice: device)
        sessions[device] = session
        session.setup()
        NotificationCenter.default.post(name: Self.sessionChangedNotification, object: nil)
    }

    /// 决定 Mos 是否应为某条 Logitech HID 接口创建会话。
    ///
    /// 键盘接口 (Generic Desktop `0x0001` / Keyboard `0x0006`) 永远不是 HID++ 候选
    /// (`isHIDPPCandidate` 已为 false), 但 `setup()` 仍会在非候选接口上注册
    /// input-report 回调。该回调对键盘毫无用处 (`handleInputReport` 只处理
    /// HID++ 报文 `0x10/0x11`, 键盘不发), 却会让键盘 HID 端点保持活跃, 使其
    /// 无法休眠、背光常亮。因此对键盘接口整条跳过, 不创建会话。见 issue #948。
    ///
    /// 例外: 部分 BLE 鼠标 (如 M720 Triathlon) 的 PrimaryUsage 是 Keyboard, 但同一
    /// 接口的 `DeviceUsagePairs` 还含 Mouse collection 与 HID++ 通道, 它们是真正的
    /// HID++ 目标, 必须挂会话。纯键盘 (无 Mouse collection) 仍然跳过。
    /// Logitech 蓝牙键盘 PID 段即使带 Mouse collection 也跳过, 以保留 #948 的休眠保护。
    static func shouldAttachSession(
        usagePage: Int,
        usage: Int,
        isBLE: Bool = false,
        productId: Int = 0,
        hasMouseCollection: Bool = false
    ) -> Bool {
        // Generic Desktop (0x0001) Keyboard (0x0006)
        if usagePage == 0x0001 && usage == 0x0006 {
            return isBLE && hasMouseCollection && !isLogitechBLEKeyboardProductId(productId)
        }
        return true
    }

    /// Logitech 蓝牙键盘 PID 段 (`0xB300...0xB3FF`).
    static func isLogitechBLEKeyboardProductId(_ productId: Int) -> Bool {
        return (0xB300...0xB3FF).contains(productId)
    }

    /// `DeviceUsagePairs` 是否含 Generic Desktop (0x0001) Mouse (0x0002) collection.
    static func hasMouseCollection(_ deviceUsagePairs: Any?) -> Bool {
        guard let pairs = deviceUsagePairs as? [[String: Any]] else { return false }
        return pairs.contains { pair in
            (pair[kIOHIDDeviceUsagePageKey as String] as? Int) == 0x0001
                && (pair[kIOHIDDeviceUsageKey as String] as? Int) == 0x0002
        }
    }

    private func deviceDisconnected(_ device: IOHIDDevice) {
        guard let session = sessions.removeValue(forKey: device) else { return }
        handleSessionRemoved(session)
    }

    private func handleSessionRemoved(_ session: LogiDeviceSession) {
        LogiDebugPanel.log("[LogitechHID] Device disconnected: \(session.deviceInfo.name)")
        deliveryModes.removeModes(
            forSessionID: session.sessionID,
            fallbackName: session.deviceInfo.name,
            fallbackProductId: session.deviceInfo.productId
        )
        lastReportingRefreshBySession.removeValue(forKey: session.sessionID)
        if lastInteractedSessionID == session.sessionID {
            lastInteractedSessionID = nil
        }
        session.teardown()
        NotificationCenter.default.post(name: Self.sessionChangedNotification, object: nil)
        // 断开的 session 可能曾处于 busy 状态, 重新聚合一次防止 spinner 卡住.
        recomputeAndNotifyActivityState()
    }

    // MARK: - Query

    /// 获取当前已连接的 Logitech 设备列表
    var connectedDevices: [InputDevice] {
        return allSessions.map { $0.deviceInfo }
    }

    /// Debug: 暴露活跃的设备会话
    var activeSessions: [LogiDeviceSession] {
        return allSessions
    }

    static let sessionChangedNotification = NSNotification.Name("LogiSessionChanged")

    /// 某个 session 的 discovery 握手流程开始或结束时触发; UI 据此切换 spinner.
    static let discoveryStateDidChangeNotification = NSNotification.Name("LogiDiscoveryStateDidChange")

    /// 某个 session 完成 reporting 查询后触发, UI 可据此刷新冲突指示.
    static let reportingQueryDidCompleteNotification = NSNotification.Name("LogiReportingQueryDidComplete")

    /// 任一 HID++ session 的活动状态 (discovery / reporting query) 发生变化时触发;
    /// 聚合后只在 "全局是否忙碌" 翻转的瞬间 post, UI 订阅后用来驱动 activity spinner.
    static let activityStateDidChangeNotification = NSNotification.Name("LogiActivityStateDidChange")

    /// 冲突状态变化通知; Step 4/5 会在 reporting query 完成等位置 post 此通知.
    /// Step 2 仅声明命名,不在任何位置 post.
    static let conflictChangedNotification = NSNotification.Name("LogiConflictChanged")

    // MARK: - Activity State Aggregation

    /// 最近一次已广播的聚合忙碌状态. 仅用于去抖 (transition-only post).
    private var lastKnownBusy: Bool = false

    /// 当前是否有任一 Logi session 正在执行 HID++ 交互 (discovery 或 reporting query).
    /// UI 在 main thread 同步读此值, 零阻塞.
    var isBusy: Bool { lastKnownBusy }

    /// 由 session 在活动状态变化的关键位置调用 (setDiscoveryInFlight / startReportingQuery /
    /// advanceReportingQuery 完成分支 / session 增删). Manager 聚合所有 session, 仅在全局
    /// 忙碌状态翻转时广播 `activityStateDidChangeNotification`.
    /// 调用链完全在 main thread (IOHIDManager 调度到 main RunLoop), 无需额外同步.
    func recomputeAndNotifyActivityState() {
        let newBusy = allSessions.contains(where: { $0.isActivityInProgress })
        guard newBusy != lastKnownBusy else { return }
        lastKnownBusy = newBusy
        NotificationCenter.default.post(name: Self.activityStateDidChangeNotification, object: nil)
    }

    /// UI hover popover 的数据源: 所有当前活跃 session 的状态快照.
    /// popover 在可见时以低频 (~250ms) 拉取此快照而非订阅细粒度通知, 避免
    /// reporting query 每次 advance 都产生 post 导致通知风暴.
    var currentActivitySummary: [SessionActivityStatus] {
        return allSessions.compactMap { $0.activityStatus }
    }

    // MARK: - Reporting Refresh Throttle

    /// 最小刷新间隔:避免 UI 事件频繁触发导致 HID++ 协议压力.
    /// 按 session 独立节流, 避免先刷新的设备阻塞后接入设备的首次刷新.
    private static let reportingRefreshMinInterval: TimeInterval = 10

    private var lastReportingRefreshBySession: [UUID: Date] = [:]

    /// Coalesced 入口: 刷新所有达到节流间隔的 HID++ session 的 reporting 状态 (重跑 GetControlReporting).
    /// 同步返回, 不阻塞 UI — 实际 HID++ 请求在各自 session 的 input-report 回调里
    /// 异步处理, 完成后通过 `reportingQueryDidCompleteNotification` 刷新 indicator.
    func refreshReportingStates(now: Date = Date()) {
        let candidates = allSessions.filter { $0.isHIDPPCandidate }
        var refreshedCount = 0
        for session in candidates {
            if let last = lastReportingRefreshBySession[session.sessionID],
               now.timeIntervalSince(last) < Self.reportingRefreshMinInterval {
                continue
            }
            if session.refreshReportingState() {
                lastReportingRefreshBySession[session.sessionID] = now
                refreshedCount += 1
            }
        }
        #if DEBUG
        if refreshedCount == 0 && !candidates.isEmpty {
            LogiTrace.log("[Manager] refreshReportingStates throttled")
        } else {
            LogiTrace.log("[Manager] refreshReportingStates sessions=\(candidates.count) refreshed=\(refreshedCount)")
        }
        #endif
    }

    #if DEBUG
    /// Unthrottled reporting refresh for real-device integration tests.
    func refreshReportingStatesNowForTests() {
        lastReportingRefreshBySession.removeAll()
        let candidates = allSessions.filter { $0.isHIDPPCandidate }
        LogiTrace.log("[Manager] refreshReportingStatesNowForTests sessions=\(candidates.count)")
        for session in candidates {
            _ = session.refreshReportingState()
        }
    }
    #endif

    /// 查询某 Logi MosCode 当前是否被第三方 (如 Logitech Options+) 接管.
    /// 未连接设备 / 未完成 reporting 查询 / 非 Logi code -> unknown.
    func conflictStatus(forMosCode mosCode: UInt16) -> ConflictStatus {
        return buttonCaptureDiagnosis(forMosCode: mosCode).ownership
    }

    func buttonCaptureDiagnosis(
        forMosCode mosCode: UInt16,
        runtimeDeviceID: RuntimeDeviceID? = nil,
        deviceFilter: DeviceFilter? = nil
    ) -> LogiButtonCaptureDiagnosis {
        guard let cid = LogiCIDDirectory.toCID(mosCode) else {
            return .unknown(nativeMouseButton: nil)
        }
        let nativeMouseButton = LogiCIDDirectory.nativeMouseButton(forCID: cid)

        struct RankedDiagnosis {
            let diagnosis: LogiButtonCaptureDiagnosis
            let severityRank: Int
            let transportRank: Int
            let productId: UInt16
            let name: String
            let sessionID: String
            let slot: UInt8
        }

        func makeRanked(
            session: LogiDeviceSession,
            entry: LogiDeviceSession.ControlDiagnosisEntry
        ) -> RankedDiagnosis {
            let ownership = LogiConflictDetector.status(
                reportingFlags: entry.control.reportingFlags,
                targetCID: entry.control.targetCID,
                cid: cid,
                reportingQueried: entry.control.reportingQueried,
                mosOwnsDivert: entry.mosOwnsDivert
            )
            let key = session.ownershipKey(forCID: cid, slot: entry.slot)
            let delivery = deliveryModes.mode(for: key)
            let usesNativeEvents = !LogiButtonDeliveryPolicy.default.shouldUseHIDPPDelivery(
                transport: key.transport,
                cid: cid,
                phase: .normal
            )
            let diagnosis = LogiButtonCaptureDiagnosis(
                ownership: ownership,
                delivery: delivery,
                ownershipKey: key,
                nativeMouseButton: nativeMouseButton,
                usesNativeEvents: usesNativeEvents
            )
            let severityRank: Int
            if ownership.isConflict {
                severityRank = 0
            } else if delivery == .contended {
                severityRank = 1
            } else {
                severityRank = 2
            }
            return RankedDiagnosis(
                diagnosis: diagnosis,
                severityRank: severityRank,
                transportRank: Self.diagnosisSessionRank(session),
                productId: session.deviceInfo.productId,
                name: session.deviceInfo.name,
                sessionID: session.sessionID.uuidString,
                slot: entry.slot
            )
        }

        // Targeted lookup when caller knows the exact physical session/slot (e.g. live key recording).
        if case let .hidPP(targetSessionID, targetSlot) = runtimeDeviceID,
           let session = allSessions.first(where: { $0.sessionID == targetSessionID && $0.isHIDPPCandidate }),
           let entry = session.controlEntries(forCID: cid, slot: targetSlot).first {
            return makeRanked(session: session, entry: entry).diagnosis
        }

        var ranked: [RankedDiagnosis] = []
        for session in allSessions where session.isHIDPPCandidate {
            for entry in session.controlEntries(forCID: cid) {
                if let filter = deviceFilter, !session.matches(deviceFilter: filter, slot: entry.slot) {
                    continue
                }
                ranked.append(makeRanked(session: session, entry: entry))
            }
        }

        let winner = ranked.min { lhs, rhs in
            if lhs.severityRank != rhs.severityRank { return lhs.severityRank < rhs.severityRank }
            if lhs.transportRank != rhs.transportRank { return lhs.transportRank < rhs.transportRank }
            if lhs.productId != rhs.productId { return lhs.productId < rhs.productId }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            if lhs.sessionID != rhs.sessionID { return lhs.sessionID < rhs.sessionID }
            return lhs.slot < rhs.slot
        }
        return winner?.diagnosis ?? .unknown(nativeMouseButton: nativeMouseButton)
    }

    private static func prefersDiagnosisSession(_ lhs: LogiDeviceSession, _ rhs: LogiDeviceSession) -> Bool {
        return diagnosisSessionRank(lhs) < diagnosisSessionRank(rhs)
    }

    private static func diagnosisSessionRank(_ session: LogiDeviceSession) -> Int {
        return diagnosisSessionRank(
            transport: LogiTransportIdentity(session.connectionMode),
            receiverTargetConnected: session.debugCurrentReceiverTargetIsConnected
        )
    }

    private static func diagnosisSessionRank(
        transport: LogiTransportIdentity,
        receiverTargetConnected: Bool
    ) -> Int {
        switch transport {
        case .receiver:
            return receiverTargetConnected ? 0 : 3
        case .bleDirect:
            return 1
        case .unsupported:
            return 4
        }
    }

    #if DEBUG
    internal static func diagnosisSessionRankForTests(
        transport: LogiTransportIdentity,
        receiverTargetConnected: Bool
    ) -> Int {
        return diagnosisSessionRank(
            transport: transport,
            receiverTargetConnected: receiverTargetConnected
        )
    }
    #endif

    func deliveryMode(forMosCode mosCode: UInt16) -> LogiButtonDeliveryMode? {
        return deliveryModes.deliveryMode(forMosCode: mosCode, matching: activeOwnershipKeys)
    }

    func notifyConflictChanged() {
        NotificationCenter.default.post(name: Self.conflictChangedNotification, object: nil)
    }

    private var activeOwnershipKeys: [LogiOwnershipKey] {
        return allSessions.flatMap { $0.ownershipKeysForKnownControls() }
    }

    func deliveryMode(for key: LogiOwnershipKey) -> LogiButtonDeliveryMode {
        return deliveryModes.mode(for: key)
    }

    @discardableResult
    func recordExternalClear(for key: LogiOwnershipKey, at now: Date = Date()) -> LogiButtonDeliveryMode {
        let previousMode = deliveryModes.mode(for: key)
        let mode = deliveryModes.recordExternalClear(for: key, at: now)
        #if DEBUG
        LogiTrace.log("[Manager] recordExternalClear key=\(key.name) cid=\(String(format: "0x%04X", key.cid)) transport=\(key.transport) previous=\(previousMode.debugLabel) current=\(mode.debugLabel)")
        #endif
        if mode != previousMode {
            LogiDebugPanel.log(
                device: key.name,
                type: .buttonEvent,
                message: "[DeliveryMode] changed cid=\(String(format: "0x%04X", key.cid)) mosCode=\(LogiCIDDirectory.toMosCode(key.cid)) transport=\(key.transport) previous=\(previousMode.debugLabel) current=\(mode.debugLabel)"
            )
            if mode == .contended {
                showDeliveryContentionToast(for: key)
            }
        }
        if mode != .hidpp {
            notifyConflictChanged()
        }
        return mode
    }

    private func showDeliveryContentionToast(for key: LogiOwnershipKey) {
        let messageKey: String
        if key.transport == .bleDirect,
           LogiCIDDirectory.nativeMouseButton(forCID: key.cid) != nil {
            messageKey = "logi_ble_contention_standard_mouse_alias_toast"
        } else {
            messageKey = "logi_hidpp_contention_toast"
        }
        let controlName = LogiCIDDirectory.name(forCID: key.cid)
        let message = String(format: NSLocalizedString(messageKey, comment: ""), controlName)
        LogiCenter.shared.externalBridge.showLogiToast(message, severity: .warning)
    }

    // MARK: - Divert Control

    /// 录制模式标志: 录制期间跳过动作执行, 只转发事件给 KeyRecorder
    private(set) var recordingIncludesPrimaryButtons: Bool?
    var isRecording: Bool { recordingIncludesPrimaryButtons != nil }

    /// 录制模式: 先释放所有在途活跃按键会话, 再临时 divert 所有按键
    func temporarilyDivertAll(includingPrimaryButtons: Bool) {
        recordingIncludesPrimaryButtons = includingPrimaryButtons
        LogiCenter.shared.externalBridge.cancelAllActiveButtonSessions(reason: .cancelRecordingTakeover)
        let candidates = allSessions.filter { $0.isHIDPPCandidate }
        #if DEBUG
        LogiTrace.log("[Manager] beginRecording sessions=\(allSessions.count) candidates=\(candidates.count)")
        #endif
        for session in candidates {
            session.temporarilyDivertAll(includingPrimaryButtons: includingPrimaryButtons)
        }
    }

    /// 录制结束: 恢复到只 divert 有绑定的按键
    func restoreDivertToBindings() {
        recordingIncludesPrimaryButtons = nil
        let candidates = allSessions.filter { $0.isHIDPPCandidate }
        #if DEBUG
        LogiTrace.log("[Manager] endRecording sessions=\(allSessions.count) candidates=\(candidates.count)")
        #endif
        for session in candidates {
            session.restoreDivertToBindings()
        }
    }

    // MARK: - Logi Action Execution

    /// Deterministic primary session selection:
    /// 1. Ready and actively connected target (avoids idle disconnected receivers beating a live BLE mouse).
    /// 2. Most recently interacted mouse (`lastInteractedSessionID`).
    /// 3. Transport rank (connected receiver > BLE direct > disconnected receiver).
    /// 4. Stable `(productId, name, sessionID)` tie-break (never depends on Dictionary hash order).
    private static func prefersPrimarySession(
        _ lhs: LogiDeviceSession,
        _ rhs: LogiDeviceSession,
        lastInteractedSessionID: UUID?
    ) -> Bool {
        let lhsReadyConnected = lhs.debugReprogInitComplete && (lhs.debugIsBLE || lhs.debugCurrentReceiverTargetIsConnected)
        let rhsReadyConnected = rhs.debugReprogInitComplete && (rhs.debugIsBLE || rhs.debugCurrentReceiverTargetIsConnected)
        if lhsReadyConnected != rhsReadyConnected { return lhsReadyConnected }

        if let preferredID = lastInteractedSessionID {
            let lhsInteracted = lhs.sessionID == preferredID
            let rhsInteracted = rhs.sessionID == preferredID
            if lhsInteracted != rhsInteracted { return lhsInteracted }
        }

        if lhs.debugReprogInitComplete != rhs.debugReprogInitComplete {
            return lhs.debugReprogInitComplete
        }

        let lhsRank = diagnosisSessionRank(lhs)
        let rhsRank = diagnosisSessionRank(rhs)
        if lhsRank != rhsRank { return lhsRank < rhsRank }

        if lhs.deviceInfo.productId != rhs.deviceInfo.productId {
            return lhs.deviceInfo.productId < rhs.deviceInfo.productId
        }
        if lhs.deviceInfo.name != rhs.deviceInfo.name {
            return lhs.deviceInfo.name < rhs.deviceInfo.name
        }
        return lhs.sessionID.uuidString < rhs.sessionID.uuidString
    }

    internal func primarySession(matchingProductID productIDFilter: UInt16? = nil) -> LogiDeviceSession? {
        let candidates = allSessions.filter { session in
            guard session.isHIDPPCandidate else { return false }
            if let pid = productIDFilter {
                return session.deviceInfo.productId == pid
            }
            return true
        }
        return candidates.min { lhs, rhs in
            Self.prefersPrimarySession(lhs, rhs, lastInteractedSessionID: lastInteractedSessionID)
        }
    }

    /// 获取最佳活跃 session (优先活跃且就绪, 其次最近交互, 最后确定性排序)
    private var primarySession: LogiDeviceSession? {
        return primarySession(matchingProductID: nil)
    }

    /// SmartShift 切换: 读取当前模式, 取反
    func executeSmartShiftToggle() {
        guard let session = primarySession else { return }
        session.executeSmartShiftToggle()
    }

    /// DPI 循环
    func executeDPICycle(direction: Direction) {
        guard let session = primarySession else { return }
        session.executeDPICycle(direction: direction)
    }

    #if DEBUG
    func primarySessionIDForTests(productIDFilter: UInt16? = nil) -> UUID? {
        return primarySession(matchingProductID: productIDFilter)?.sessionID
    }

    func executeSmartShiftToggleForTests(productIDFilter: UInt16? = nil) {
        guard let session = primarySession(matchingProductID: productIDFilter) else { return }
        session.executeSmartShiftToggle()
    }

    func executeDPICycleForTests(direction: Direction, productIDFilter: UInt16? = nil) {
        guard let session = primarySession(matchingProductID: productIDFilter) else { return }
        session.executeDPICycle(direction: direction)
    }

    func probePrimaryDPIStateForTests(
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (LogiDeviceSession.DebugDPIProbeResult) -> Void
    ) {
        guard let session = primarySession(matchingProductID: productIDFilter) else {
            completion(LogiDeviceSession.DebugDPIProbeResult(supported: false, currentDPI: 0, steps: [], stepSize: 0))
            return
        }
        session.probeDPIStateForTests(timeout: timeout, completion: completion)
    }

    func setPrimaryDPIForTests(
        _ dpi: UInt16,
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        guard let session = primarySession(matchingProductID: productIDFilter) else {
            completion(false)
            return
        }
        session.setDPIForTests(dpi, timeout: timeout, completion: completion)
    }

    func probePrimarySmartShiftModeForTests(
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (LogiDeviceSession.DebugSmartShiftProbeResult) -> Void
    ) {
        guard let session = primarySession(matchingProductID: productIDFilter) else {
            completion(LogiDeviceSession.DebugSmartShiftProbeResult(supported: false, enhanced: false, mode: 0))
            return
        }
        session.probeSmartShiftModeForTests(timeout: timeout, completion: completion)
    }

    func setPrimarySmartShiftModeForTests(
        _ mode: UInt8,
        productIDFilter: UInt16? = nil,
        timeout: TimeInterval = 5.0,
        completion: @escaping (Bool) -> Void
    ) {
        guard let session = primarySession(matchingProductID: productIDFilter) else {
            completion(false)
            return
        }
        session.setSmartShiftModeForTests(mode, timeout: timeout, completion: completion)
    }
    #endif
}
