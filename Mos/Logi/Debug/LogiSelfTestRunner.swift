//
//  LogiSelfTestRunner.swift
//  Mos
//
//  DEBUG-only end-to-end interactive test runner for real Logitech devices.
//  Combines:
//    1. Automatic hardware divert write + GetControlReporting read-back (HID++ bit0=1, BLE native bit0=0)
//    2. Physical HID++ button verification (down -> up + LogiIntegrationBridge / InputProcessor clean release)
//    3. Physical BLE native-first button verification (Middle/Back/Forward via intercepted CGEvent tap)
//    4. Automatic hardware divert clear + GetControlReporting restore verification (bit0=0)
//  Publishes real-time machine-readable JSON progress for agents and test scripts.
//

#if DEBUG
import Cocoa

// MARK: - Machine-Readable Progress Models (Agent / Script Monitor Surface)

enum InteractiveStepKind: String, Codable, Equatable {
    case autoDivertVerify
    case hidppButton
    case nativeMouseButton
    case autoDivertRestore
}

enum InteractiveStepState: String, Codable, Equatable {
    case pending
    case runningAuto
    case waitingDown
    case pressedDown
    case passed
    case skipped
    case failed
}

enum InteractiveSessionStatus: String, Codable, Equatable {
    case idle
    case running
    case passed
    case partial
    case failed
    case cancelled
}

struct InteractiveObservedEvent: Codable, Equatable {
    let channel: String
    let cid: String
    let mosCode: UInt16
    let nativeButton: UInt16?
    let name: String
    let phase: String
    let bridgeResult: String?
    let timestamp: String
}

struct InteractiveStepSnapshot: Codable, Equatable {
    let index: Int
    let kind: InteractiveStepKind
    let title: String
    let channel: String
    let cid: String
    let mosCode: UInt16
    let nativeButton: UInt16?
    let state: InteractiveStepState
    let downObserved: Bool
    let upObserved: Bool
    let bridgeResult: String?
    let cleanRelease: Bool?
    let durationMs: Int?
    let note: String?
}

struct InteractiveSessionProgressSnapshot: Codable, Equatable {
    let sessionId: String
    let status: InteractiveSessionStatus
    let deviceName: String
    let connectionMode: String
    let currentStepIndex: Int
    let totalSteps: Int
    let passedCount: Int
    let failedCount: Int
    let skippedCount: Int
    let promptText: String
    let liveFeedback: String
    let remainingSeconds: Int
    let timeoutSeconds: Int
    let lastObservedEvent: InteractiveObservedEvent?
    let updatedAt: String
    let steps: [InteractiveStepSnapshot]
}

struct InteractiveButtonStep: Equatable {
    let kind: InteractiveStepKind
    let cid: UInt16
    let mosCode: UInt16
    let nativeButton: UInt16?
    let title: String
    let timeout: TimeInterval

    init(
        kind: InteractiveStepKind = .hidppButton,
        cid: UInt16,
        mosCode: UInt16,
        nativeButton: UInt16? = nil,
        title: String,
        timeout: TimeInterval
    ) {
        self.kind = kind
        self.cid = cid
        self.mosCode = mosCode
        self.nativeButton = nativeButton
        self.title = title
        self.timeout = timeout
    }

    var cidHex: String {
        cid == 0 ? "--" : String(format: "0x%04X", cid)
    }

    var channelBadge: String {
        switch kind {
        case .autoDivertVerify, .autoDivertRestore:
            return "AUTO"
        case .hidppButton:
            return "HID++"
        case .nativeMouseButton:
            if let btn = nativeButton {
                return "Native #\(btn)"
            }
            return "Native"
        }
    }
}

/// Read-only description of a ready HID++ session for the interactive test HUD.
enum DetectedConnection {
    case bolt(snapshot: LogiDeviceSessionSnapshot, slot: UInt8, name: String)
    case bleDirect(snapshot: LogiDeviceSessionSnapshot, name: String)

    var snapshot: LogiDeviceSessionSnapshot {
        switch self {
        case .bolt(let snapshot, _, _), .bleDirect(let snapshot, _):
            return snapshot
        }
    }

    var displayName: String {
        switch self {
        case .bolt(_, _, let name), .bleDirect(_, let name):
            return name
        }
    }

    var modeIdentifier: String {
        snapshot.diagnosticConnectionModeName
    }
}

// MARK: - Bilingual Developer HUD Copy (DEBUG-only, avoids polluting Release xcstrings)

enum LogiInteractiveCopy {
    static var prefersChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false
    }

    static var autoDivertVerifyTitle: String {
        prefersChinese ? "Divert 写入与回读" : "Divert Write & Read-Back"
    }

    static var autoDivertRestoreTitle: String {
        prefersChinese ? "Divert 解除与恢复" : "Divert Clear & Restore"
    }

    static func autoDivertVerifyFeedback() -> String {
        prefersChinese ? "正在写入 divert 并回读硬件寄存器..." : "Writing divert and reading back hardware registers..."
    }

    static func autoDivertRestoreFeedback() -> String {
        prefersChinese ? "正在解除 divert 并回读确认硬件归零..." : "Clearing divert and verifying hardware bit0=0..."
    }

    static func pressPrompt(button: String) -> String {
        prefersChinese ? "按下并松开 \(button)" : "Press & release \(button)"
    }

    static func waitingFeedback(kind: InteractiveStepKind) -> String {
        switch kind {
        case .nativeMouseButton:
            return prefersChinese ? "等待原生鼠标键输入 (已拦截防误触)..." : "Waiting for native mouse press (intercepted safely)..."
        default:
            return prefersChinese ? "等待物理按键输入..." : "Waiting for physical button press..."
        }
    }

    static func pressedDownPrompt(button: String) -> String {
        prefersChinese ? "已检测到 \(button) 按下，请松开" : "\(button) pressed — release to verify"
    }

    static func wrongButtonFeedback(observedName: String, observedTag: String, expectedName: String) -> String {
        prefersChinese
            ? "检测到 \(observedName) (\(observedTag))，请点按 \(expectedName)"
            : "Detected \(observedName) (\(observedTag)) — press \(expectedName)"
    }

    static func stepPassedFeedback(durationMs: Int, detail: String?) -> String {
        if let detail, !detail.isEmpty {
            return prefersChinese ? "已验证 (\(durationMs) ms · \(detail))" : "Verified (\(durationMs) ms · \(detail))"
        }
        return prefersChinese ? "已验证 (\(durationMs) ms)" : "Verified (\(durationMs) ms)"
    }

    static func stepTimedOutFeedback(seconds: Int) -> String {
        prefersChinese ? "等待超过 \(seconds)s 未收到按键" : "Timed out after \(seconds)s"
    }

    static func noDevicePrompt() -> String {
        prefersChinese ? "未检测到就绪的 Logitech HID++ 设备" : "No ready Logitech HID++ device"
    }

    static func noControlsPrompt() -> String {
        prefersChinese ? "当前设备没有可测试的物理按键" : "No testable physical buttons found"
    }

    static func completedPrompt(passed: Int, total: Int, skipped: Int, failed: Int) -> String {
        if prefersChinese {
            if failed == 0 && skipped == 0 {
                return "全部 \(total) 项验证通过"
            }
            var parts: [String] = ["\(passed) 通过"]
            if skipped > 0 { parts.append("\(skipped) 跳过") }
            if failed > 0 { parts.append("\(failed) 失败") }
            return parts.joined(separator: " · ")
        }
        if failed == 0 && skipped == 0 {
            return "All \(total) checks verified"
        }
        var parts: [String] = ["\(passed) passed"]
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.joined(separator: " · ")
    }

    static func cancelledPrompt() -> String {
        prefersChinese ? "测试已取消，硬件状态已恢复" : "Cancelled — hardware state restored"
    }

    static func statusBadge(for state: InteractiveStepState, durationMs: Int?) -> String {
        switch state {
        case .pending:
            return prefersChinese ? "待测" : "Pending"
        case .runningAuto:
            return prefersChinese ? "检测中" : "Checking"
        case .waitingDown:
            return prefersChinese ? "请点按" : "Press"
        case .pressedDown:
            return prefersChinese ? "请松开" : "Release"
        case .passed:
            if let ms = durationMs { return "\(ms) ms" }
            return prefersChinese ? "通过" : "Passed"
        case .skipped:
            return prefersChinese ? "已跳过" : "Skipped"
        case .failed:
            return prefersChinese ? "失败" : "Failed"
        }
    }

    static var skipTitle: String { prefersChinese ? "跳过" : "Skip" }
    static var cancelTitle: String { prefersChinese ? "取消" : "Cancel" }
    static var retryTitle: String { prefersChinese ? "重试" : "Retry" }
    static var runAgainTitle: String { prefersChinese ? "重测" : "Run Again" }
    static var doneTitle: String { prefersChinese ? "完成" : "Done" }
    static var footerHint: String { prefersChinese ? "按提示点按按键自动推进" : "Press mouse buttons to auto-advance" }
}

// MARK: - Runner State Machine & Live Status Publisher

final class LogiSelfTestRunner {

    static let progressDidChangeNotification = Notification.Name("LogiInteractiveTestProgressDidChange")
    static let statusFileEnvKey = "MOS_INTERACTIVE_TEST_STATUS_PATH"

    /// Virtual HID++ CIDs that do not correspond to a standalone physical microswitch
    /// (e.g. 0x00D7 Virtual Gesture on MX Anywhere 3S). Excluded from default physical press prompts.
    private static let nonPhysicalButtonCIDs: Set<UInt16> = [0x00D7]

    struct HardwareAutoCheckOutcome {
        let passed: Bool
        let detail: String
    }

    struct MutableStep {
        let spec: InteractiveButtonStep
        var state: InteractiveStepState = .pending
        var downObserved: Bool = false
        var upObserved: Bool = false
        var startedAt: Date?
        var downTimestamp: Date?
        var bridgeResult: String?
        var cleanRelease: Bool?
        var durationMs: Int?
        var note: String?
    }

    private let statusFileURLOverride: URL?
    private let autoAdvanceDelay: TimeInterval
    private let nowProvider: () -> Date
    private let hasPendingInputSessionsProvider: () -> Bool

    /// Optional hooks for deterministic unit tests of auto hardware divert check/restore steps.
    var autoDivertVerifyHandler: ((@escaping (HardwareAutoCheckOutcome) -> Void) -> Void)?
    var autoDivertRestoreHandler: ((@escaping (HardwareAutoCheckOutcome) -> Void) -> Void)?

    private(set) var currentSnapshot: InteractiveSessionProgressSnapshot
    private var sessionId: String = ""
    private var deviceName: String = ""
    private var connectionMode: String = "unknown"
    private var status: InteractiveSessionStatus = .idle
    private var steps: [MutableStep] = []
    private var currentIndex: Int = 0
    private var stepDeadline: Date?
    private var remainingSeconds: Int = 0
    private var promptText: String = ""
    private var liveFeedback: String = ""
    private var lastObservedEvent: InteractiveObservedEvent?

    private var rawEventObserver: NSObjectProtocol?
    private var dispatchCompletedObserver: NSObjectProtocol?
    private var reportingRefreshObserver: NSObjectProtocol?
    private var reportingRefreshTimeoutItem: DispatchWorkItem?
    private var nativeTapInterceptor: Interceptor?
    private var nativeLocalMonitor: Any?
    private var nativeGlobalMonitor: Any?
    private var tickTimer: Timer?
    private var advanceWorkItem: DispatchWorkItem?
    private var autoManageDivert = true
    private var observeNotificationsEnabled = true
    private var managedDivertActive = false
    private var savedRegistryRequirements: [UsageSource: Set<UsageRequirement>] = [:]
    private var initialExternallyDivertedCIDs: Set<UInt16> = []
    private var lastHIDPPDispatchResult: String?
    private var completionHandler: ((InteractiveSessionProgressSnapshot) -> Void)?

    var onProgressChange: ((InteractiveSessionProgressSnapshot) -> Void)?

    var statusFileURL: URL {
        if let override = statusFileURLOverride { return override }
        if let envPath = ProcessInfo.processInfo.environment[Self.statusFileEnvKey], !envPath.isEmpty {
            return URL(fileURLWithPath: envPath)
        }
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return library
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Mos", isDirectory: true)
            .appendingPathComponent("hidpp-interactive-test-status.json")
    }

    init(
        statusFileURL: URL? = nil,
        autoAdvanceDelay: TimeInterval = 0.45,
        nowProvider: @escaping () -> Date = Date.init,
        hasPendingInputSessionsProvider: @escaping () -> Bool = { InputProcessor.shared.hasPendingSessions }
    ) {
        self.statusFileURLOverride = statusFileURL
        self.autoAdvanceDelay = autoAdvanceDelay
        self.nowProvider = nowProvider
        self.hasPendingInputSessionsProvider = hasPendingInputSessionsProvider
        self.currentSnapshot = InteractiveSessionProgressSnapshot(
            sessionId: "",
            status: .idle,
            deviceName: "",
            connectionMode: "unknown",
            currentStepIndex: 0,
            totalSteps: 0,
            passedCount: 0,
            failedCount: 0,
            skippedCount: 0,
            promptText: "",
            liveFeedback: "",
            remainingSeconds: 0,
            timeoutSeconds: 0,
            lastObservedEvent: nil,
            updatedAt: Self.isoTimestamp(nowProvider()),
            steps: []
        )
    }

    deinit {
        stopAllRuntimeHooks()
    }

    // MARK: - Device & Step Discovery

    func detectConnection() -> DetectedConnection? {
        let snapshots = LogiCenter.shared.activeSessionsSnapshot()
        let ready = snapshots.first(where: {
            $0.isHIDPPCandidate && $0.isHandshakeComplete && $0.isReprogInitComplete && !$0.discoveredControls.isEmpty
        }) ?? snapshots.first(where: { $0.isHIDPPCandidate })

        guard let snapshot = ready else { return nil }
        switch snapshot.connectionMode {
        case .receiver:
            let connected = snapshot.pairedDevices.first(where: { $0.isConnected })
            let slot = connected?.slot ?? 1
            let name = connected?.name.isEmpty == false ? connected!.name : snapshot.deviceInfo.name
            return .bolt(snapshot: snapshot, slot: slot, name: name)
        case .bleDirect:
            return .bleDirect(snapshot: snapshot, name: snapshot.deviceInfo.name)
        case .unsupported:
            return nil
        }
    }

    /// Builds the full unified interactive suite for a connected Logitech mouse:
    ///   [Auto Divert Write & Read-Back] -> [HID++ Physical Buttons] -> [BLE Native Standard Buttons] -> [Auto Divert Clear & Restore]
    func buildInteractiveButtonSteps(
        from snapshot: LogiDeviceSessionSnapshot,
        timeout: TimeInterval = 30.0,
        includeAutoDivertChecks: Bool = true,
        includeBLENativeButtons: Bool = true,
        maxHIDPPSteps: Int = 4
    ) -> [InteractiveButtonStep] {
        let transport = LogiTransportIdentity(snapshot.connectionMode)
        let policy = LogiButtonDeliveryPolicy.default

        let divertableNonPrimary = snapshot.discoveredControls.filter { control in
            control.isDivertable
                && !LogiCIDDirectory.primaryMouseButtonCIDs.contains(control.cid)
                && !Self.nonPhysicalButtonCIDs.contains(control.cid)
        }

        // 1. HID++ delivered physical buttons
        let hidppCandidates = divertableNonPrimary.filter {
            policy.shouldUseHIDPPDelivery(transport: transport, cid: $0.cid, phase: .normal)
        }
        let hidppNonNative = hidppCandidates.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0.cid) == nil }
        let hidppStandard = hidppCandidates.filter { LogiCIDDirectory.nativeMouseButton(forCID: $0.cid) != nil }
        let hidppSteps = Array((hidppNonNative + hidppStandard).prefix(maxHIDPPSteps)).map { control in
            InteractiveButtonStep(
                kind: .hidppButton,
                cid: control.cid,
                mosCode: LogiCIDDirectory.toMosCode(control.cid),
                nativeButton: nil,
                title: LogiCIDDirectory.name(forCID: control.cid),
                timeout: timeout
            )
        }

        // 2. BLE native-first standard buttons (Middle #2, Back #3, Forward #4)
        var nativeSteps: [InteractiveButtonStep] = []
        if includeBLENativeButtons && snapshot.connectionMode == .bleDirect {
            let bleNativeCandidates = divertableNonPrimary.filter { control in
                !policy.shouldUseHIDPPDelivery(transport: transport, cid: control.cid, phase: .normal)
                    && LogiCIDDirectory.nativeMouseButton(forCID: control.cid) != nil
            }
            nativeSteps = bleNativeCandidates.compactMap { control in
                guard let btnNum = LogiCIDDirectory.nativeMouseButton(forCID: control.cid) else { return nil }
                return InteractiveButtonStep(
                    kind: .nativeMouseButton,
                    cid: control.cid,
                    mosCode: LogiCIDDirectory.toMosCode(control.cid),
                    nativeButton: btnNum,
                    title: LogiCIDDirectory.name(forCID: control.cid),
                    timeout: timeout
                )
            }
        }

        guard !hidppSteps.isEmpty || !nativeSteps.isEmpty else { return [] }

        var result: [InteractiveButtonStep] = []
        if includeAutoDivertChecks && !hidppSteps.isEmpty {
            result.append(InteractiveButtonStep(
                kind: .autoDivertVerify,
                cid: 0,
                mosCode: 0,
                title: LogiInteractiveCopy.autoDivertVerifyTitle,
                timeout: 10.0
            ))
        }
        result.append(contentsOf: hidppSteps)
        result.append(contentsOf: nativeSteps)
        if includeAutoDivertChecks && !hidppSteps.isEmpty {
            result.append(InteractiveButtonStep(
                kind: .autoDivertRestore,
                cid: 0,
                mosCode: 0,
                title: LogiInteractiveCopy.autoDivertRestoreTitle,
                timeout: 10.0
            ))
        }
        return result
    }

    // MARK: - Session Lifecycle

    func startAutoDetected(
        timeoutPerStep: TimeInterval = 30.0,
        autoManageDivert: Bool = true,
        completion: ((InteractiveSessionProgressSnapshot) -> Void)? = nil
    ) {
        guard let detected = detectConnection() else {
            finishImmediatelyWithError(
                deviceName: "--",
                connectionMode: "none",
                prompt: LogiInteractiveCopy.noDevicePrompt(),
                completion: completion
            )
            return
        }
        let discoveredSteps = buildInteractiveButtonSteps(from: detected.snapshot, timeout: timeoutPerStep)
        guard !discoveredSteps.isEmpty else {
            finishImmediatelyWithError(
                deviceName: detected.displayName,
                connectionMode: detected.modeIdentifier,
                prompt: LogiInteractiveCopy.noControlsPrompt(),
                completion: completion
            )
            return
        }
        start(
            steps: discoveredSteps,
            deviceName: detected.displayName,
            connectionMode: detected.modeIdentifier,
            autoManageDivert: autoManageDivert,
            completion: completion
        )
    }

    func start(
        steps stepSpecs: [InteractiveButtonStep],
        deviceName: String,
        connectionMode: String,
        autoManageDivert: Bool = true,
        observeNotifications: Bool = true,
        completion: ((InteractiveSessionProgressSnapshot) -> Void)? = nil
    ) {
        stopAllRuntimeHooks()
        restoreManagedDivertIfNeeded()

        self.sessionId = UUID().uuidString
        self.deviceName = deviceName
        self.connectionMode = connectionMode
        self.steps = stepSpecs.map { MutableStep(spec: $0) }
        self.currentIndex = 0
        self.lastObservedEvent = nil
        self.lastHIDPPDispatchResult = nil
        self.autoManageDivert = autoManageDivert
        self.observeNotificationsEnabled = observeNotifications
        self.completionHandler = completion

        guard !self.steps.isEmpty else {
            finishImmediatelyWithError(
                deviceName: deviceName,
                connectionMode: connectionMode,
                prompt: LogiInteractiveCopy.noControlsPrompt(),
                completion: completion
            )
            return
        }

        self.status = .running

        // Snapshot externally diverted controls before test mutates registry, and save user's registry.
        if autoManageDivert {
            captureInitialHardwareStateAndSaveRegistry()
            let hasExplicitAutoVerify = stepSpecs.contains(where: { $0.kind == .autoDivertVerify })
            if !hasExplicitAutoVerify {
                applyTemporaryDivertForHIDPPSteps()
            }
        }

        if observeNotifications {
            installHIDPPObservers()
        }

        activateStep(at: 0)
    }

    func skipCurrentStep() {
        guard status == .running, currentIndex < steps.count else { return }
        stopStepTimersAndNativeMonitors()
        steps[currentIndex].state = .skipped
        steps[currentIndex].note = "skipped"
        advanceToNextStepOrFinish()
    }

    func retryCurrentStep() {
        guard currentIndex < steps.count else { return }
        guard status == .running || status == .failed else { return }
        status = .running
        if rawEventObserver == nil && observeNotificationsEnabled {
            installHIDPPObservers()
        }
        steps[currentIndex].downObserved = false
        steps[currentIndex].upObserved = false
        steps[currentIndex].downTimestamp = nil
        steps[currentIndex].bridgeResult = nil
        steps[currentIndex].cleanRelease = nil
        steps[currentIndex].durationMs = nil
        steps[currentIndex].note = nil
        activateStep(at: currentIndex)
    }

    func cancel() {
        guard status == .running else { return }
        stopAllRuntimeHooks()
        restoreManagedDivertIfNeeded()
        status = .cancelled
        remainingSeconds = 0
        promptText = LogiInteractiveCopy.cancelledPrompt()
        liveFeedback = ""
        publishProgress(logEvent: "session_cancelled")
        let handler = completionHandler
        completionHandler = nil
        handler?(currentSnapshot)
    }

    // MARK: - Event Handling (Also Directly Callable in Unit Tests)

    func handleRawButtonEvent(mosCode: UInt16, cid: UInt16, phase: String) {
        guard status == .running, currentIndex < steps.count else { return }
        let target = steps[currentIndex].spec
        let now = nowProvider()
        let observedName = LogiCIDDirectory.name(forCID: cid)
        let observedCIDHex = String(format: "0x%04X", cid)

        lastObservedEvent = InteractiveObservedEvent(
            channel: "HID++",
            cid: observedCIDHex,
            mosCode: mosCode,
            nativeButton: nil,
            name: observedName,
            phase: phase,
            bridgeResult: lastHIDPPDispatchResult,
            timestamp: Self.isoTimestamp(now)
        )

        guard target.kind == .hidppButton else {
            if phase == "down" && target.kind == .nativeMouseButton {
                liveFeedback = LogiInteractiveCopy.wrongButtonFeedback(
                    observedName: observedName,
                    observedTag: "HID++ \(observedCIDHex)",
                    expectedName: target.title
                )
                publishProgress(logEvent: "wrong_channel_hidpp(\(observedName))")
            }
            return
        }

        let matchesTarget = (mosCode == target.mosCode || cid == target.cid)
        if !matchesTarget {
            if phase == "down" {
                liveFeedback = LogiInteractiveCopy.wrongButtonFeedback(
                    observedName: observedName,
                    observedTag: observedCIDHex,
                    expectedName: target.title
                )
                publishProgress(logEvent: "wrong_button(\(observedName))")
            }
            return
        }

        handleMatchedPhysicalPhase(phase: phase, now: now, isNative: false)
    }

    func handleBridgeDispatchCompleted(
        mosCode: UInt16,
        cid: UInt16,
        phase: String,
        result: String,
        activeCIDCount: Int
    ) {
        lastHIDPPDispatchResult = result
        guard !steps.isEmpty else { return }

        // Locate matching HID++ step: check currentIndex first, then fall back to the most recent
        // completed HID++ step waiting for its synchronous post-dispatch confirmation (covers autoAdvanceDelay == 0).
        let matchIdx: Int? = {
            if status == .running && currentIndex < steps.count {
                let cur = steps[currentIndex].spec
                if cur.kind == .hidppButton && (mosCode == cur.mosCode || cid == cur.cid) {
                    return currentIndex
                }
            }
            if phase == "up" {
                let upper = min(currentIndex, steps.count - 1)
                for idx in stride(from: upper, through: 0, by: -1) {
                    let s = steps[idx]
                    if s.spec.kind == .hidppButton
                        && (mosCode == s.spec.mosCode || cid == s.spec.cid)
                        && s.upObserved
                        && s.cleanRelease == nil {
                        return idx
                    }
                }
            }
            return nil
        }()

        guard let idx = matchIdx else { return }
        let target = steps[idx].spec
        steps[idx].bridgeResult = result

        if phase == "down" {
            publishProgress(logEvent: nil)
            return
        }

        guard phase == "up" && steps[idx].upObserved else { return }

        let clean = (activeCIDCount == 0) && !hasPendingInputSessionsProvider()
        steps[idx].cleanRelease = clean
        steps[idx].note = clean ? "bridge:\(result) · 无残留" : "bridge:\(result) · 有残留"

        if !clean {
            steps[idx].state = .failed
            if idx == currentIndex && status == .running {
                advanceWorkItem?.cancel()
                advanceWorkItem = nil
                liveFeedback = LogiInteractiveCopy.prefersChinese
                    ? "检测到松开后状态残留 (activeCID=\(activeCIDCount))"
                    : "Residual active button state after release (activeCID=\(activeCIDCount))"
            } else if status == .passed || status == .partial {
                status = .failed
                let passed = steps.filter { $0.state == .passed }.count
                let failed = steps.filter { $0.state == .failed }.count
                let skipped = steps.filter { $0.state == .skipped }.count
                promptText = LogiInteractiveCopy.completedPrompt(
                    passed: passed,
                    total: steps.count,
                    skipped: skipped,
                    failed: failed
                )
            }
        } else if idx == currentIndex, let ms = steps[idx].durationMs {
            liveFeedback = LogiInteractiveCopy.stepPassedFeedback(durationMs: ms, detail: "bridge:\(result) · 无残留")
        }

        publishProgress(logEvent: "bridge_verified(\(target.title):\(result),clean=\(clean))")
    }

    func handleNativeMouseButtonEvent(buttonNumber: UInt16, phase: String) {
        guard status == .running, currentIndex < steps.count else { return }
        let target = steps[currentIndex].spec
        let now = nowProvider()
        let mappedCID = LogiCIDDirectory.cid(forNativeMouseButton: buttonNumber)
        let observedName = mappedCID.map { LogiCIDDirectory.name(forCID: $0) } ?? "Button #\(buttonNumber)"
        let observedCIDHex = mappedCID.map { String(format: "0x%04X", $0) } ?? "--"

        lastObservedEvent = InteractiveObservedEvent(
            channel: "Native #\(buttonNumber)",
            cid: observedCIDHex,
            mosCode: mappedCID.map { LogiCIDDirectory.toMosCode($0) } ?? 0,
            nativeButton: buttonNumber,
            name: observedName,
            phase: phase,
            bridgeResult: "intercepted",
            timestamp: Self.isoTimestamp(now)
        )

        guard target.kind == .nativeMouseButton else {
            if phase == "down" && target.kind == .hidppButton {
                liveFeedback = LogiInteractiveCopy.wrongButtonFeedback(
                    observedName: observedName,
                    observedTag: "Native #\(buttonNumber)",
                    expectedName: target.title
                )
                publishProgress(logEvent: "wrong_channel_native(\(observedName))")
            }
            return
        }

        guard target.nativeButton == buttonNumber else {
            if phase == "down" {
                liveFeedback = LogiInteractiveCopy.wrongButtonFeedback(
                    observedName: observedName,
                    observedTag: "Native #\(buttonNumber)",
                    expectedName: target.title
                )
                publishProgress(logEvent: "wrong_native_button(\(observedName))")
            }
            return
        }

        handleMatchedPhysicalPhase(phase: phase, now: now, isNative: true)
    }

    private func handleMatchedPhysicalPhase(phase: String, now: Date, isNative: Bool) {
        let target = steps[currentIndex].spec
        switch phase {
        case "down":
            guard steps[currentIndex].state == .waitingDown else { return }
            steps[currentIndex].state = .pressedDown
            steps[currentIndex].downObserved = true
            steps[currentIndex].downTimestamp = now
            promptText = LogiInteractiveCopy.pressedDownPrompt(button: target.title)
            liveFeedback = LogiInteractiveCopy.pressedDownPrompt(button: target.title)
            publishProgress(logEvent: "button_down(\(target.title):\(target.channelBadge))")

        case "up":
            guard steps[currentIndex].state == .pressedDown || steps[currentIndex].downObserved else { return }
            steps[currentIndex].upObserved = true
            let elapsedMs: Int
            if let downAt = steps[currentIndex].downTimestamp {
                elapsedMs = max(1, Int((now.timeIntervalSince(downAt) * 1000.0).rounded()))
            } else {
                elapsedMs = 1
            }
            steps[currentIndex].durationMs = elapsedMs
            stopStepTimersAndNativeMonitors()

            if isNative {
                let clean = !hasPendingInputSessionsProvider()
                steps[currentIndex].bridgeResult = "native-cgevent"
                steps[currentIndex].cleanRelease = clean
                steps[currentIndex].note = clean ? "Native CGEvent · 无残留" : "Native CGEvent · 有残留"
                if !clean {
                    steps[currentIndex].state = .failed
                    liveFeedback = LogiInteractiveCopy.prefersChinese
                        ? "检测到松开后仍有挂起输入会话"
                        : "Pending input session detected after release"
                    publishProgress(logEvent: "step_failed_residual(\(target.title),\(elapsedMs)ms)")
                    return
                }
                steps[currentIndex].state = .passed
                liveFeedback = LogiInteractiveCopy.stepPassedFeedback(durationMs: elapsedMs, detail: "Native CGEvent")
                publishProgress(logEvent: "step_passed(\(target.title),\(elapsedMs)ms,clean=true)")
                scheduleAdvanceToNextStep()
            } else {
                // HID++ bridge dispatch confirmation arrives immediately after rawButtonEvent("up")
                // and updates `bridgeResult` + `cleanRelease` (failing the step if residual state remains).
                steps[currentIndex].state = .passed
                liveFeedback = LogiInteractiveCopy.stepPassedFeedback(durationMs: elapsedMs, detail: nil)
                publishProgress(logEvent: "step_passed(\(target.title),\(elapsedMs)ms)")
                scheduleAdvanceToNextStep()
            }

        default:
            break
        }
    }

    // MARK: - Step Activation & Automatic Hardware Steps

    private func activateStep(at index: Int) {
        stopStepTimersAndNativeMonitors()
        currentIndex = index
        let spec = steps[index].spec
        let now = nowProvider()
        steps[index].startedAt = now
        steps[index].downObserved = false
        steps[index].upObserved = false
        steps[index].downTimestamp = nil
        steps[index].bridgeResult = nil
        steps[index].cleanRelease = nil
        steps[index].durationMs = nil
        steps[index].note = nil

        stepDeadline = now.addingTimeInterval(spec.timeout)
        remainingSeconds = max(1, Int(ceil(spec.timeout)))

        switch spec.kind {
        case .autoDivertVerify:
            steps[index].state = .runningAuto
            promptText = spec.title
            liveFeedback = LogiInteractiveCopy.autoDivertVerifyFeedback()
            publishProgress(logEvent: "step_started(\(index + 1)/\(steps.count):\(spec.kind.rawValue))")
            runAutoDivertVerifyStep(stepIndex: index)

        case .autoDivertRestore:
            steps[index].state = .runningAuto
            promptText = spec.title
            liveFeedback = LogiInteractiveCopy.autoDivertRestoreFeedback()
            publishProgress(logEvent: "step_started(\(index + 1)/\(steps.count):\(spec.kind.rawValue))")
            runAutoDivertRestoreStep(stepIndex: index)

        case .hidppButton:
            steps[index].state = .waitingDown
            promptText = LogiInteractiveCopy.pressPrompt(button: spec.title)
            liveFeedback = LogiInteractiveCopy.waitingFeedback(kind: .hidppButton)
            startCountdownTimer()
            publishProgress(logEvent: "step_started(\(index + 1)/\(steps.count):\(spec.title):\(spec.channelBadge))")

        case .nativeMouseButton:
            steps[index].state = .waitingDown
            promptText = LogiInteractiveCopy.pressPrompt(button: spec.title)
            liveFeedback = LogiInteractiveCopy.waitingFeedback(kind: .nativeMouseButton)
            installNativeMouseMonitors()
            startCountdownTimer()
            publishProgress(logEvent: "step_started(\(index + 1)/\(steps.count):\(spec.title):\(spec.channelBadge))")
        }
    }

    private func runAutoDivertVerifyStep(stepIndex: Int) {
        if let custom = autoDivertVerifyHandler {
            custom { [weak self] outcome in
                self?.completeAutoStep(stepIndex: stepIndex, outcome: outcome)
            }
            return
        }

        applyTemporaryDivertForHIDPPSteps()
        let hidppTargetCIDs = Set(steps.filter { $0.spec.kind == .hidppButton }.map(\.spec.cid))
        let bleNativeCIDs = Set(steps.filter { $0.spec.kind == .nativeMouseButton }.map(\.spec.cid))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.status == .running, self.currentIndex == stepIndex else { return }
            self.requestHardwareReportingReadBack(timeout: 8.0) { [weak self] snapshot in
                guard let self, self.status == .running, self.currentIndex == stepIndex else { return }
                guard let snapshot else {
                    self.completeAutoStep(
                        stepIndex: stepIndex,
                        outcome: HardwareAutoCheckOutcome(passed: false, detail: "GetControlReporting 回读超时")
                    )
                    return
                }

                let missingDivert = hidppTargetCIDs.filter { cid in
                    guard let ctrl = snapshot.discoveredControls.first(where: { $0.cid == cid }) else { return true }
                    return (ctrl.reportingFlags & 0x01) == 0
                }
                let hijackedNative = bleNativeCIDs.filter { cid in
                    guard !self.initialExternallyDivertedCIDs.contains(cid),
                          let ctrl = snapshot.discoveredControls.first(where: { $0.cid == cid }) else { return false }
                    return (ctrl.reportingFlags & 0x01) != 0
                }

                if !missingDivert.isEmpty {
                    let list = missingDivert.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ",")
                    self.completeAutoStep(
                        stepIndex: stepIndex,
                        outcome: HardwareAutoCheckOutcome(passed: false, detail: "divert 未生效: \(list)")
                    )
                    return
                }
                if !hijackedNative.isEmpty {
                    let list = hijackedNative.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ",")
                    self.completeAutoStep(
                        stepIndex: stepIndex,
                        outcome: HardwareAutoCheckOutcome(passed: false, detail: "BLE 原生键被 divert: \(list)")
                    )
                    return
                }

                let detail = bleNativeCIDs.isEmpty
                    ? "HID++ bit0=1"
                    : "HID++ bit0=1 · BLE Native bit0=0"
                self.completeAutoStep(
                    stepIndex: stepIndex,
                    outcome: HardwareAutoCheckOutcome(passed: true, detail: detail)
                )
            }
        }
    }

    private func runAutoDivertRestoreStep(stepIndex: Int) {
        if let custom = autoDivertRestoreHandler {
            custom { [weak self] outcome in
                self?.completeAutoStep(stepIndex: stepIndex, outcome: outcome)
            }
            return
        }

        let hidppTargetCIDs = Set(steps.filter { $0.spec.kind == .hidppButton }.map(\.spec.cid))
            .subtracting(initialExternallyDivertedCIDs)

        // First clear all registry sources so hardware bit0=0 can be verified cleanly,
        // then restore the user's original bindings immediately after read-back.
        clearAllRegistryUsages()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.status == .running, self.currentIndex == stepIndex else { return }
            self.requestHardwareReportingReadBack(timeout: 8.0) { [weak self] snapshot in
                guard let self, self.status == .running, self.currentIndex == stepIndex else { return }

                guard let snapshot else {
                    self.completeAutoStep(
                        stepIndex: stepIndex,
                        outcome: HardwareAutoCheckOutcome(passed: false, detail: "恢复回读超时")
                    )
                    return
                }

                let stuckCIDs = hidppTargetCIDs.filter { cid in
                    guard let ctrl = snapshot.discoveredControls.first(where: { $0.cid == cid }) else { return false }
                    return (ctrl.reportingFlags & 0x01) != 0
                }
                if !stuckCIDs.isEmpty {
                    let list = stuckCIDs.sorted().map { String(format: "0x%04X", $0) }.joined(separator: ",")
                    self.completeAutoStep(
                        stepIndex: stepIndex,
                        outcome: HardwareAutoCheckOutcome(passed: false, detail: "divert 未归零: \(list)")
                    )
                    return
                }

                // Restore user's original bindings immediately after hardware bit0=0 is confirmed.
                self.restoreManagedDivertIfNeeded()
                self.completeAutoStep(
                    stepIndex: stepIndex,
                    outcome: HardwareAutoCheckOutcome(passed: true, detail: "硬件 bit0=0 已归位")
                )
            }
        }
    }

    private func completeAutoStep(stepIndex: Int, outcome: HardwareAutoCheckOutcome) {
        guard status == .running, currentIndex == stepIndex else { return }
        let elapsedMs: Int
        if let started = steps[stepIndex].startedAt {
            elapsedMs = max(1, Int((nowProvider().timeIntervalSince(started) * 1000.0).rounded()))
        } else {
            elapsedMs = 1
        }
        steps[stepIndex].durationMs = elapsedMs
        steps[stepIndex].note = outcome.detail

        if outcome.passed {
            steps[stepIndex].state = .passed
            liveFeedback = LogiInteractiveCopy.stepPassedFeedback(durationMs: elapsedMs, detail: outcome.detail)
            publishProgress(logEvent: "auto_step_passed(\(steps[stepIndex].spec.kind.rawValue),\(elapsedMs)ms:\(outcome.detail))")
            scheduleAdvanceToNextStep()
        } else {
            steps[stepIndex].state = .failed
            liveFeedback = outcome.detail
            publishProgress(logEvent: "auto_step_failed(\(steps[stepIndex].spec.kind.rawValue):\(outcome.detail))")
        }
    }

    private func requestHardwareReportingReadBack(
        timeout: TimeInterval,
        completion: @escaping (LogiDeviceSessionSnapshot?) -> Void
    ) {
        cancelPendingReportingRefresh()
        var completed = false
        let finish: (LogiDeviceSessionSnapshot?) -> Void = { [weak self] snap in
            guard !completed else { return }
            completed = true
            self?.cancelPendingReportingRefresh()
            completion(snap)
        }

        reportingRefreshObserver = NotificationCenter.default.addObserver(
            forName: LogiCenter.reportingDidComplete,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let snap = self.detectConnection()?.snapshot
            finish(snap)
        }

        let timeoutItem = DispatchWorkItem {
            finish(nil)
        }
        reportingRefreshTimeoutItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

        LogiCenter.shared.refreshReportingStatesNowForTests()
    }

    private func cancelPendingReportingRefresh() {
        reportingRefreshTimeoutItem?.cancel()
        reportingRefreshTimeoutItem = nil
        if let obs = reportingRefreshObserver {
            NotificationCenter.default.removeObserver(obs)
            reportingRefreshObserver = nil
        }
    }

    // MARK: - Countdown & Progression

    private func startCountdownTimer() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.handleCountdownTick()
        }
    }

    func handleCountdownTick() {
        guard status == .running, currentIndex < steps.count, let deadline = stepDeadline else { return }
        let kind = steps[currentIndex].spec.kind
        guard kind == .hidppButton || kind == .nativeMouseButton else { return }

        let remaining = deadline.timeIntervalSince(nowProvider())
        if remaining <= 0 {
            stopStepTimersAndNativeMonitors()
            remainingSeconds = 0
            let timeoutInt = Int(steps[currentIndex].spec.timeout)
            steps[currentIndex].state = .failed
            steps[currentIndex].note = "timeout"
            liveFeedback = LogiInteractiveCopy.stepTimedOutFeedback(seconds: timeoutInt)
            publishProgress(logEvent: "step_timeout(\(steps[currentIndex].spec.title))")
            return
        }
        let rounded = max(1, Int(ceil(remaining)))
        if rounded != remainingSeconds {
            remainingSeconds = rounded
            publishProgress(logEvent: nil)
        }
    }

    private func scheduleAdvanceToNextStep() {
        if autoAdvanceDelay <= 0 {
            advanceToNextStepOrFinish()
            return
        }
        advanceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.advanceToNextStepOrFinish()
        }
        advanceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + autoAdvanceDelay, execute: item)
    }

    private func advanceToNextStepOrFinish() {
        advanceWorkItem?.cancel()
        advanceWorkItem = nil
        let nextIndex = currentIndex + 1
        if nextIndex < steps.count {
            activateStep(at: nextIndex)
            return
        }
        finishSession()
    }

    private func finishSession() {
        stopAllRuntimeHooks()
        restoreManagedDivertIfNeeded()

        let passed = steps.filter { $0.state == .passed }.count
        let failed = steps.filter { $0.state == .failed }.count
        let skipped = steps.filter { $0.state == .skipped }.count

        if failed == 0 && passed == steps.count && passed > 0 {
            status = .passed
        } else if failed == 0 && passed > 0 && skipped > 0 {
            status = .partial
        } else {
            status = .failed
        }
        remainingSeconds = 0
        promptText = LogiInteractiveCopy.completedPrompt(
            passed: passed,
            total: steps.count,
            skipped: skipped,
            failed: failed
        )
        liveFeedback = ""
        publishProgress(logEvent: "session_finished(status=\(status.rawValue),passed=\(passed),skipped=\(skipped),failed=\(failed))")

        let handler = completionHandler
        completionHandler = nil
        handler?(currentSnapshot)
    }

    private func finishImmediatelyWithError(
        deviceName: String,
        connectionMode: String,
        prompt: String,
        completion: ((InteractiveSessionProgressSnapshot) -> Void)?
    ) {
        stopAllRuntimeHooks()
        restoreManagedDivertIfNeeded()
        self.sessionId = UUID().uuidString
        self.deviceName = deviceName
        self.connectionMode = connectionMode
        self.steps = []
        self.currentIndex = 0
        self.status = .failed
        self.remainingSeconds = 0
        self.promptText = prompt
        self.liveFeedback = ""
        publishProgress(logEvent: "session_unavailable(\(prompt))")
        completion?(currentSnapshot)
    }

    // MARK: - HID++ Observers & Native Mouse CGEvent Interception

    private func installHIDPPObservers() {
        removeHIDPPObservers()
        rawEventObserver = NotificationCenter.default.addObserver(
            forName: LogiCenter.rawButtonEvent,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let mosCode = notif.userInfo?["mosCode"] as? UInt16,
                  let cid = notif.userInfo?["cid"] as? UInt16,
                  let phase = notif.userInfo?["phase"] as? String else {
                return
            }
            self?.handleRawButtonEvent(mosCode: mosCode, cid: cid, phase: phase)
        }
        dispatchCompletedObserver = NotificationCenter.default.addObserver(
            forName: LogiCenter.debugButtonDispatchCompleted,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let mosCode = notif.userInfo?["mosCode"] as? UInt16,
                  let cid = notif.userInfo?["cid"] as? UInt16,
                  let phase = notif.userInfo?["phase"] as? String,
                  let result = notif.userInfo?["result"] as? String,
                  let activeCIDCount = notif.userInfo?["activeCIDCount"] as? Int else {
                return
            }
            self?.handleBridgeDispatchCompleted(
                mosCode: mosCode,
                cid: cid,
                phase: phase,
                result: result,
                activeCIDCount: activeCIDCount
            )
        }
    }

    private func removeHIDPPObservers() {
        if let token = rawEventObserver {
            NotificationCenter.default.removeObserver(token)
            rawEventObserver = nil
        }
        if let token = dispatchCompletedObserver {
            NotificationCenter.default.removeObserver(token)
            dispatchCompletedObserver = nil
        }
    }

    /// Installs a temporary `.defaultTap` Interceptor for `otherMouseDown` / `otherMouseUp`
    /// while a BLE native button step is active, consuming physical Middle/Back/Forward clicks
    /// so they verify real macOS CGEvent delivery without triggering browser Back/Forward.
    private func installNativeMouseMonitors() {
        stopNativeMouseMonitors()

        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)

        if let interceptor = try? Interceptor(
            event: mask,
            handleBy: { [weak self] _, type, event, _ in
                guard type == .otherMouseDown || type == .otherMouseUp else {
                    return Unmanaged.passUnretained(event)
                }
                if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
                    return Unmanaged.passUnretained(event)
                }
                let btn = UInt16(event.getIntegerValueField(.mouseEventButtonNumber))
                let phase = (type == .otherMouseDown) ? "down" : "up"
                DispatchQueue.main.async {
                    self?.handleNativeMouseButtonEvent(buttonNumber: btn, phase: phase)
                }
                return nil  // Consume during self-test so Back/Forward never navigates background apps.
            },
            listenOn: .cgSessionEventTap,
            placeAt: .headInsertEventTap,
            for: .defaultTap
        ) {
            nativeTapInterceptor = interceptor
            return
        }

        // Fallback when Accessibility permission is absent (monitors without consuming).
        let eventMask: NSEvent.EventTypeMask = [.otherMouseDown, .otherMouseUp]
        nativeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: eventMask) { [weak self] event in
            let btn = UInt16(event.buttonNumber)
            let phase = (event.type == .otherMouseDown) ? "down" : "up"
            self?.handleNativeMouseButtonEvent(buttonNumber: btn, phase: phase)
            return nil
        }
        nativeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: eventMask) { [weak self] event in
            let btn = UInt16(event.buttonNumber)
            let phase = (event.type == .otherMouseDown) ? "down" : "up"
            DispatchQueue.main.async {
                self?.handleNativeMouseButtonEvent(buttonNumber: btn, phase: phase)
            }
        }
    }

    private func stopNativeMouseMonitors() {
        if let interceptor = nativeTapInterceptor {
            interceptor.stop()
            nativeTapInterceptor = nil
        }
        if let local = nativeLocalMonitor {
            NSEvent.removeMonitor(local)
            nativeLocalMonitor = nil
        }
        if let global = nativeGlobalMonitor {
            NSEvent.removeMonitor(global)
            nativeGlobalMonitor = nil
        }
    }

    private func stopStepTimersAndNativeMonitors() {
        advanceWorkItem?.cancel()
        advanceWorkItem = nil
        tickTimer?.invalidate()
        tickTimer = nil
        cancelPendingReportingRefresh()
        stopNativeMouseMonitors()
    }

    private func stopAllRuntimeHooks() {
        stopStepTimersAndNativeMonitors()
        removeHIDPPObservers()
    }

    // MARK: - Divert Registry Isolation

    private func captureInitialHardwareStateAndSaveRegistry() {
        savedRegistryRequirements = LogiCenter.shared.registry.requirementsForTests
        managedDivertActive = true
        if let snap = detectConnection()?.snapshot {
            initialExternallyDivertedCIDs = Set(
                snap.discoveredControls
                    .filter { ($0.reportingFlags & 0x01) != 0 && !snap.divertedCIDs.contains($0.cid) }
                    .map(\.cid)
            )
        } else {
            initialExternallyDivertedCIDs = []
        }
    }

    private func applyTemporaryDivertForHIDPPSteps() {
        clearAllRegistryUsages()
        let codes = Set(steps.filter { $0.spec.kind == .hidppButton }.map(\.spec.mosCode))
        if !codes.isEmpty {
            LogiCenter.shared.setUsage(source: .buttonBinding, codes: codes)
        }
    }

    private func clearAllRegistryUsages() {
        let existingSources = Array(LogiCenter.shared.registry.requirementsForTests.keys)
        for source in existingSources {
            LogiCenter.shared.setUsage(source: source, requirements: [])
        }
    }

    private func restoreManagedDivertIfNeeded() {
        guard managedDivertActive else { return }
        managedDivertActive = false
        clearAllRegistryUsages()
        for (source, reqs) in savedRegistryRequirements {
            LogiCenter.shared.setUsage(source: source, requirements: reqs)
        }
        savedRegistryRequirements = [:]
    }

    // MARK: - Snapshot & Atomic File Publishing

    private func buildSnapshot() -> InteractiveSessionProgressSnapshot {
        let stepSnapshots = steps.enumerated().map { idx, item in
            InteractiveStepSnapshot(
                index: idx + 1,
                kind: item.spec.kind,
                title: item.spec.title,
                channel: item.spec.channelBadge,
                cid: item.spec.cidHex,
                mosCode: item.spec.mosCode,
                nativeButton: item.spec.nativeButton,
                state: item.state,
                downObserved: item.downObserved,
                upObserved: item.upObserved,
                bridgeResult: item.bridgeResult,
                cleanRelease: item.cleanRelease,
                durationMs: item.durationMs,
                note: item.note
            )
        }
        let passed = stepSnapshots.filter { $0.state == .passed }.count
        let failed = stepSnapshots.filter { $0.state == .failed }.count
        let skipped = stepSnapshots.filter { $0.state == .skipped }.count
        let activeIdx = (status == .running && currentIndex < steps.count) ? (currentIndex + 1) : 0
        let activeTimeout = (currentIndex < steps.count) ? Int(steps[currentIndex].spec.timeout) : 0

        return InteractiveSessionProgressSnapshot(
            sessionId: sessionId,
            status: status,
            deviceName: deviceName,
            connectionMode: connectionMode,
            currentStepIndex: activeIdx,
            totalSteps: steps.count,
            passedCount: passed,
            failedCount: failed,
            skippedCount: skipped,
            promptText: promptText,
            liveFeedback: liveFeedback,
            remainingSeconds: remainingSeconds,
            timeoutSeconds: activeTimeout,
            lastObservedEvent: lastObservedEvent,
            updatedAt: Self.isoTimestamp(nowProvider()),
            steps: stepSnapshots
        )
    }

    private func publishProgress(logEvent: String?) {
        let snapshot = buildSnapshot()
        currentSnapshot = snapshot
        writeStatusFile(snapshot)
        if let logEvent {
            print("[LogiInteractiveTest] event=\(logEvent) status=\(snapshot.status.rawValue) step=\(snapshot.currentStepIndex)/\(snapshot.totalSteps) prompt=\"\(snapshot.promptText)\" statusFile=\(statusFileURL.path)")
            LogiDebugPanel.log(
                device: deviceName.isEmpty ? "Interactive Test" : deviceName,
                type: .info,
                message: "[SelfTest] \(logEvent) -> \(snapshot.promptText)"
            )
        }
        onProgressChange?(snapshot)
        NotificationCenter.default.post(
            name: Self.progressDidChangeNotification,
            object: self,
            userInfo: ["snapshot": snapshot]
        )
    }

    private func writeStatusFile(_ snapshot: InteractiveSessionProgressSnapshot) {
        let url = statusFileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            // Best-effort diagnostics write; never crash UI if disk is read-only.
        }
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
        return f.string(from: date)
    }
}
#endif
