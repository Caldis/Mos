//
//  DiagnosticSanitizer.swift
//  Mos
//  Allowlist-only sanitizer and trace summarizer for user-approved issue diagnostics.
//  Never emits usernames, home paths, window titles, raw PIDs, keyboard keystrokes,
//  openTarget payloads, hardware serials, or arbitrary running applications.
//

import AppKit
import CoreGraphics
import Foundation

enum DiagnosticCaptureScope: String, CaseIterable {
    case scroll
    case button
    case all
}

enum DiagnosticSanitizer {

    /// Fixed allowlist of known third-party mouse/scroll/input utilities.
    /// Diagnostics never enumerate arbitrary running applications.
    static let knownConflictingTools: [(name: String, bundlePrefixes: [String])] = [
        ("Logi Options+", ["com.logi.optionsplus", "com.logi.cp-dev-mgr"]),
        ("Logitech Options", ["com.logitech.manager", "com.logitech.controlcenter"]),
        ("Logitech G HUB", ["com.logi.ghub"]),
        ("LinearMouse", ["com.lujjjh.LinearMouse"]),
        ("BetterMouse", ["com.naotanhaocan.BetterMouse"]),
        ("BetterTouchTool", ["com.hegenberg.BetterTouchTool"]),
        ("Mac Mouse Fix", ["com.nuebling.mac-mouse-fix"]),
        ("SteerMouse", ["jp.plentycom.SteerMouse"]),
        ("Smooze", ["co.smooze.macos", "co.smooze.pro"]),
        ("Karabiner-Elements", ["org.pqrs.Karabiner-Elements", "org.pqrs.Karabiner-EventViewer"]),
        ("Scroll Reverser", ["com.pilotmoon.scroll-reverser"]),
        ("UnnaturalScrollWheels", ["com.theron.UnnaturalScrollWheels"]),
        ("SensibleSideButtons", ["net.archagon.sensible-side-buttons"]),
        ("Smart Scroll", ["com.marcmoini.SmartScroll"]),
        ("Razer Synapse", ["com.razer.synapse"]),
        ("SteelSeries GG", ["com.steelseries.gg"]),
    ]

    // MARK: - Privacy Redaction Helpers

    /// Replaces any `/Users/<name>/` segment with `~/` as defense in depth.
    static func redactHomePath(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"/Users/[^/\s]+"#) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "~")
    }

    /// Produces a privacy-safe identifier for a per-app entry without leaking user paths.
    static func sanitizedAppIdentifier(path: String, bundleIdentifier: String?) -> String {
        if let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            return bundleID
        }
        let lastComponent = URL(fileURLWithPath: path).lastPathComponent
        if lastComponent.hasSuffix(".app"), !lastComponent.isEmpty {
            return lastComponent
        }
        return "<redacted-app>"
    }

    /// Detects only known third-party input/mouse tools from a fixed static allowlist.
    static func detectKnownConflictingTools(bundleIdentifiers: [String]) -> [[String: String]] {
        var matched: [[String: String]] = []
        var seenNames: Set<String> = []
        for bundleID in bundleIdentifiers {
            for tool in knownConflictingTools {
                if tool.bundlePrefixes.contains(where: { bundleID == $0 || bundleID.hasPrefix($0 + ".") }) {
                    if seenNames.insert(tool.name).inserted {
                        matched.append([
                            "name": tool.name,
                            "bundleIdentifier": bundleID,
                        ])
                    }
                    break
                }
            }
        }
        return matched.sorted { ($0["name"] ?? "") < ($1["name"] ?? "") }
    }

    /// Sanitizes a ButtonBinding by dropping openTarget paths, scripts, URLs, and arguments.
    static func sanitizeButtonBinding(_ binding: ButtonBinding) -> [String: Any] {
        let name = binding.systemShortcutName
        let actionKind: String
        if name == ButtonBinding.openTargetSentinel {
            let targetKind = binding.openTarget?.kind.rawValue ?? "unknown"
            actionKind = "openTarget:\(targetKind)"
        } else if name.hasPrefix("custom::") {
            if let descriptor = ButtonBinding.normalizedCustomBindingDescriptor(from: name) {
                actionKind = descriptor.type == .mouse ? "customMouse" : "customKeyboard"
            } else {
                actionKind = name.hasPrefix("custom::mouse:") ? "customMouse" : "customKeyboard"
            }
        } else {
            actionKind = name
        }

        return [
            "triggerType": binding.triggerEvent.type.rawValue,
            "triggerCode": Int(binding.triggerEvent.code),
            "triggerModifiersHex": hexFlags(UInt64(binding.triggerEvent.modifiers)),
            "hasDeviceFilter": binding.triggerEvent.deviceFilter != nil,
            "actionKind": actionKind,
            "isEnabled": binding.isEnabled,
        ]
    }

    static func sanitizeScrollSettings(_ scroll: OPTIONS_SCROLL_DEFAULT) -> [String: Any] {
        var result: [String: Any] = [
            "smooth": scroll.smooth,
            "reverse": scroll.reverse,
            "reverseVertical": scroll.reverseVertical,
            "reverseHorizontal": scroll.reverseHorizontal,
            "smoothVertical": scroll.smoothVertical,
            "smoothHorizontal": scroll.smoothHorizontal,
            "smoothSimTrackpad": scroll.smoothSimTrackpad,
            "step": round2(scroll.step),
            "speed": round2(scroll.speed),
            "duration": round2(scroll.duration),
            "deadZone": round2(scroll.deadZone),
            "hasDashHotkey": scroll.dash != nil,
            "hasToggleHotkey": scroll.toggle != nil,
            "hasBlockHotkey": scroll.block != nil,
        ]
        if let dash = scroll.dash {
            result["dashHotkey"] = ["type": dash.type.rawValue, "code": Int(dash.code)]
        }
        if let toggle = scroll.toggle {
            result["toggleHotkey"] = ["type": toggle.type.rawValue, "code": Int(toggle.code)]
        }
        if let block = scroll.block {
            result["blockHotkey"] = ["type": block.type.rawValue, "code": Int(block.code)]
        }
        return result
    }

    static func sanitizeApplications(_ applications: [Application], allowlistEnabled: Bool) -> [String: Any] {
        var scrollModeCounts: [String: Int] = ["inherit": 0, "custom": 0, "disabled": 0]
        var buttonModeCounts: [String: Int] = ["inherit": 0, "custom": 0, "disabled": 0]
        var entries: [[String: Any]] = []
        entries.reserveCapacity(applications.count)

        for app in applications {
            scrollModeCounts[app.scrollMode.rawValue, default: 0] += 1
            buttonModeCounts[app.buttonMode.rawValue, default: 0] += 1

            var entry: [String: Any] = [
                "appIdentifier": sanitizedAppIdentifier(path: app.path, bundleIdentifier: app.bundleIdentifier),
                "scrollMode": app.scrollMode.rawValue,
                "includedInScrollAllowlist": app.includedInScrollAllowlist,
                "buttonMode": app.buttonMode.rawValue,
            ]
            if app.scrollMode == .custom {
                entry["customScroll"] = sanitizeScrollSettings(app.scroll)
            }
            if app.buttonMode == .custom {
                entry["customButtonBindingCount"] = app.buttons.binding.count
                entry["enabledCustomButtonBindingCount"] = app.buttons.binding.filter(\.isEnabled).count
                entry["customBindings"] = app.buttons.binding.map(sanitizeButtonBinding)
            }
            entries.append(entry)
        }

        return [
            "allowlistEnabled": allowlistEnabled,
            "totalApps": applications.count,
            "scrollModeCounts": scrollModeCounts,
            "buttonModeCounts": buttonModeCounts,
            "entries": entries,
        ]
    }

    // MARK: - Doctor Snapshot (Main Thread)

    static func buildLiveDoctorReport(
        captureStatus: [String: Any]
    ) -> [String: Any] {
        let info = Bundle.main.infoDictionary
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        let osBuild = extractOSBuild(from: ProcessInfo.processInfo.operatingSystemVersionString)
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        let runningApps = NSWorkspace.shared.runningApplications
        let runningBundleIDs = runningApps.compactMap(\.bundleIdentifier)
        let mosReleaseCount = runningBundleIDs.filter { $0 == "com.caldis.Mos" }.count
        let mosDebugCount = runningBundleIDs.filter { $0 == "com.caldis.Mos.debug" }.count
        let currentDomain = Bundle.main.bundleIdentifier ?? CLIOfflineStore.compiledDomain
        let sameDomainCount = runningBundleIDs.filter { $0 == currentDomain }.count

        let displays: [[String: Any]] = NSScreen.screens.map { screen in
            let displayID = screen.frameClockDisplayID
            let refreshHz: Double
            if let id = displayID, let reported = CGDisplayCopyDisplayMode(id)?.refreshRate, reported.isFinite && reported > 0 {
                refreshHz = reported
            } else if #available(macOS 12.0, *), screen.maximumFramesPerSecond > 0 {
                refreshHz = Double(screen.maximumFramesPerSecond)
            } else {
                refreshHz = 60
            }
            return [
                "refreshRateHz": round2(refreshHz),
                "widthPt": Int(screen.frame.width.rounded()),
                "heightPt": Int(screen.frame.height.rounded()),
                "backingScale": round2(Double(screen.backingScaleFactor)),
                "isMain": displayID.map { CGDisplayIsMain($0) != 0 } ?? false,
                "isBuiltIn": displayID.map { CGDisplayIsBuiltin($0) != 0 } ?? false,
            ]
        }

        let permissionState: String
        switch InputPermissionMonitor.shared.gate.state {
        case .available: permissionState = "available"
        case .unavailable: permissionState = "unavailable"
        case .unchecked: permissionState = "unchecked"
        }

        let posterDiag = ScrollPoster.shared.runtimeDiagnostics
        let options = Options.shared
        let allApps = options.application.applications.allElements
        let globalBindings = options.buttons.binding

        let logiSessions: [[String: Any]] = LogiCenter.shared.activeSessionsSnapshot().map { snapshot in
            [
                "connectionMode": snapshot.diagnosticConnectionModeName,
                "vendorIdHex": String(format: "0x%04X", snapshot.deviceInfo.vendorId),
                "productIdHex": String(format: "0x%04X", snapshot.deviceInfo.productId),
                "productName": snapshot.deviceInfo.name,
                "pairedDeviceCount": snapshot.pairedDevices.count,
                "discoveredControlCount": snapshot.discoveredControls.count,
            ]
        }

        return [
            "schemaVersion": 1,
            "privacyNotice": "Sanitized diagnostics: no keystrokes, window titles, personal file paths, hardware serials, or unrelated running apps.",
            "app": [
                "version": info?["CFBundleShortVersionString"] as? String ?? "unknown",
                "build": info?["CFBundleVersion"] as? String ?? "unknown",
                "protocolVersion": CLIRemoteServer.protocolVersion,
                "runningInstances": [
                    "currentBundle": sameDomainCount,
                    "releaseMos": mosReleaseCount,
                    "debugMos": mosDebugCount,
                ],
            ],
            "system": [
                "macOSVersion": osVersionString,
                "macOSBuild": osBuild ?? "unknown",
                "architecture": arch,
                "hardwareModel": hardwareModelIdentifier() ?? "unknown",
                "displayCount": displays.count,
                "displays": displays,
            ],
            "permissions": [
                "accessibilityTrusted": AXIsProcessTrusted(),
                "inputPermissionGate": permissionState,
            ],
            "runtime": [
                "scrollCoreActive": ScrollCore.shared.isActive,
                "scrollTapRunning": ScrollCore.shared.scrollEventInterceptor?.isRunning() ?? false,
                "hotkeyTapRunning": ScrollCore.shared.hotkeyEventInterceptor?.isRunning() ?? false,
                "mouseTapRunning": ScrollCore.shared.mouseEventInterceptor?.isRunning() ?? false,
                "buttonCoreActive": ButtonCore.shared.isActive,
                "buttonTapInstalled": ButtonCore.shared.isTapRunning,
                "buttonTapRunning": ButtonCore.shared.dispatchInterceptor?.isRunning() ?? false,
                "scrollAdapterStarted": ScrollSceneCoordinator.shared.hasAdapterRegistrations,
                "scrollAdapterArmed": ScrollAdapterCenter.shared.isArmed,
                "scrollAdapterGateOpen": ScrollAdapterCenter.shared.isGateOpen,
                "frameClock": [
                    "kind": posterDiag.clockKind,
                    "requestedKind": posterDiag.requestedClockKind,
                    "available": posterDiag.clockAvailable,
                    "running": posterDiag.clockRunning,
                    "posterAvailable": posterDiag.posterAvailable,
                    "normalizeTiming": options.scrollNormalizeTiming,
                ],
                "diagnosticCapture": captureStatus,
            ],
            "config": [
                "scroll": sanitizeScrollSettings(options.scroll),
                "buttons": [
                    "totalCount": globalBindings.count,
                    "enabledCount": globalBindings.filter(\.isEnabled).count,
                    "bindings": globalBindings.map(sanitizeButtonBinding),
                ],
                "applications": sanitizeApplications(allApps, allowlistEnabled: options.application.allowlist),
            ],
            "logiDevices": [
                "sessionCount": logiSessions.count,
                "sessions": logiSessions,
            ],
            "knownConflictingTools": detectKnownConflictingTools(bundleIdentifiers: runningBundleIDs),
        ]
    }

    // MARK: - Capture Summarizer (Pure & Unit-Testable)

    static func buildCaptureReport(
        events: [MonitorEvent],
        decisions: [ScrollDiagnosticDecisionSample],
        scope: DiagnosticCaptureScope,
        requestedSeconds: Int,
        actualDurationSeconds: Double,
        origin: CFTimeInterval,
        missedEvents: Int,
        missedDecisions: Int,
        mouseButtonTapActive: Bool? = nil,
        pidToBundleID: (pid_t) -> String? = defaultBundleIDResolver
    ) -> [String: Any] {
        var pidCache: [pid_t: String] = [:]
        func resolveApp(_ pid: pid_t) -> String {
            guard pid > 0 else { return "<none>" }
            if let cached = pidCache[pid] { return cached }
            let resolved = pidToBundleID(pid) ?? "<unknown>"
            pidCache[pid] = resolved
            return resolved
        }

        let includeScroll = (scope == .scroll || scope == .all)
        let includeButton = (scope == .button || scope == .all)

        var report: [String: Any] = [
            "schemaVersion": 1,
            "scope": scope.rawValue,
            "requestedSeconds": requestedSeconds,
            "actualDurationSeconds": round2(max(0, actualDurationSeconds)),
            "missedEvents": missedEvents,
            "missedDecisions": missedDecisions,
            "privacyNotice": "Sanitized capture: relative timestamps, app bundle IDs only, no keystrokes, no window titles, no raw PIDs.",
        ]
        if let mouseButtonTapActive, includeButton {
            report["mouseButtonTapActive"] = mouseButtonTapActive
        }

        if includeScroll {
            report["scroll"] = summarizeScroll(
                events: events,
                decisions: decisions,
                origin: origin,
                resolveApp: resolveApp
            )
        }
        if includeButton {
            report["buttons"] = summarizeButtons(
                events: events,
                origin: origin
            )
        }
        return report
    }

    private static func summarizeScroll(
        events: [MonitorEvent],
        decisions: [ScrollDiagnosticDecisionSample],
        origin: CFTimeInterval,
        resolveApp: (pid_t) -> String
    ) -> [String: Any] {
        var capturedSamples: [(time: CFTimeInterval, sample: MonitorEvent.ScrollSample)] = []
        var frameSamples: [(time: CFTimeInterval, sample: MonitorEvent.ScrollSample)] = []
        var postedSamples: [(time: CFTimeInterval, sample: MonitorEvent.ScrollSample)] = []
        var timelineCandidates: [(time: CFTimeInterval, sample: MonitorEvent.ScrollSample)] = []

        for event in events {
            guard case let .scroll(sample) = event.payload else { continue }
            switch sample.stage {
            case .captured:
                capturedSamples.append((event.time, sample))
                timelineCandidates.append((event.time, sample))
            case .frame:
                frameSamples.append((event.time, sample))
            case .posted:
                postedSamples.append((event.time, sample))
                timelineCandidates.append((event.time, sample))
            }
        }

        // Decision breakdown
        var decisionCounts: [String: Int] = [:]
        for item in decisions {
            decisionCounts[item.decision.rawValue, default: 0] += 1
        }

        // Captured stats (use ScrollEvent's point -> fixed -> line fallback for effective sign/delta stats)
        var capContTrue = 0
        var capContFalse = 0
        var capNonZeroPhase = 0
        var capNonZeroMomentum = 0
        var capNonZeroScrollCount = 0
        var capInvertedTrue = 0
        var capPhaseCounts: [String: Int] = [:]
        var capMomentumCounts: [String: Int] = [:]
        var capTotalY = 0.0
        var capTotalX = 0.0
        var capMinY: Double?
        var capMaxY: Double?
        var capMinLineY: Int64?
        var capMaxLineY: Int64?
        var capApps: Set<String> = []
        var capEffectiveYs: [Double] = []
        var capEffectiveXs: [Double] = []
        capEffectiveYs.reserveCapacity(capturedSamples.count)
        capEffectiveXs.reserveCapacity(capturedSamples.count)

        for (_, sample) in capturedSamples {
            capTotalY += sample.delta.y
            capTotalX += sample.delta.x
            capMinY = capMinY.map { min($0, sample.delta.y) } ?? sample.delta.y
            capMaxY = capMaxY.map { max($0, sample.delta.y) } ?? sample.delta.y
            if let fields = sample.fields {
                capEffectiveYs.append(effectiveScrollDelta(point: sample.delta.y, fixed: fields.fixed.y, line: fields.lineY))
                capEffectiveXs.append(effectiveScrollDelta(point: sample.delta.x, fixed: fields.fixed.x, line: fields.lineX))
                if fields.continuous != 0 { capContTrue += 1 } else { capContFalse += 1 }
                if fields.phase != 0 { capNonZeroPhase += 1 }
                if fields.momentum != 0 { capNonZeroMomentum += 1 }
                if fields.count != 0 { capNonZeroScrollCount += 1 }
                if fields.inverted != 0 { capInvertedTrue += 1 }
                capPhaseCounts[scrollPhaseName(fields.phase), default: 0] += 1
                capMomentumCounts[momentumPhaseName(fields.momentum), default: 0] += 1
                capMinLineY = capMinLineY.map { min($0, fields.lineY) } ?? fields.lineY
                capMaxLineY = capMaxLineY.map { max($0, fields.lineY) } ?? fields.lineY
                let targetPID = sample.overrideTargetPID ?? pid_t(fields.quartz.targetPID)
                let appID = resolveApp(targetPID)
                if appID != "<none>" { capApps.insert(appID) }
            } else {
                capEffectiveYs.append(sample.delta.y)
                capEffectiveXs.append(sample.delta.x)
            }
        }

        let capturedGaps = interEventGapsMs(capturedSamples.map(\.time))
        let frameGaps = interEventGapsMs(frameSamples.map(\.time))

        var frameTotalY = 0.0
        var frameTotalX = 0.0
        for (_, sample) in frameSamples {
            frameTotalY += sample.delta.y
            frameTotalX += sample.delta.x
        }

        var postContTrue = 0
        var postContFalse = 0
        var postPhaseCounts: [String: Int] = [:]
        var postMomentumCounts: [String: Int] = [:]
        var postProcessTargets = 0
        var postTapTargets = 0
        var postTotalY = 0.0
        var postTotalX = 0.0
        for (_, sample) in postedSamples {
            postTotalY += sample.delta.y
            postTotalX += sample.delta.x
            if let target = sample.deliveryTarget {
                switch target {
                case .process: postProcessTargets += 1
                case .tap: postTapTargets += 1
                }
            }
            if let fields = sample.fields {
                if fields.continuous != 0 { postContTrue += 1 } else { postContFalse += 1 }
                postPhaseCounts[scrollPhaseName(fields.phase), default: 0] += 1
                postMomentumCounts[momentumPhaseName(fields.momentum), default: 0] += 1
            }
        }

        // Slice BEFORE constructing dictionaries to avoid O(N) main-thread allocation spikes.
        let maxTimelineItems = 120
        let timelineTotalCount = timelineCandidates.count
        let timelineTruncated = timelineTotalCount > maxTimelineItems
        let selectedTimeline: [(time: CFTimeInterval, sample: MonitorEvent.ScrollSample)]
        if timelineTruncated {
            selectedTimeline = Array(timelineCandidates.prefix(60)) + Array(timelineCandidates.suffix(60))
        } else {
            selectedTimeline = timelineCandidates
        }

        let boundedTimeline: [[String: Any]] = selectedTimeline.map { (time, sample) in
            let tMs = round2(max(0, (time - origin) * 1000.0))
            var item: [String: Any] = [
                "tMs": tMs,
                "stage": sample.stage == .captured ? "captured" : "posted",
                "dy": round2(sample.delta.y),
                "dx": round2(sample.delta.x),
            ]
            if let fields = sample.fields {
                item["lineY"] = fields.lineY
                item["lineX"] = fields.lineX
                item["fixedY"] = round2(fields.fixed.y)
                item["continuous"] = fields.continuous != 0
                item["phase"] = scrollPhaseName(fields.phase)
                item["momentum"] = momentumPhaseName(fields.momentum)
                item["scrollCount"] = fields.count
                item["inverted"] = fields.inverted != 0
                if sample.stage == .captured {
                    let targetPID = sample.overrideTargetPID ?? pid_t(fields.quartz.targetPID)
                    item["app"] = resolveApp(targetPID)
                }
            }
            if sample.stage == .posted, let target = sample.deliveryTarget {
                switch target {
                case .process: item["targetKind"] = "process"
                case .tap: item["targetKind"] = "tap"
                }
            }
            return item
        }

        let selectedDecisions: [ScrollDiagnosticDecisionSample] = decisions.count > maxTimelineItems
            ? Array(decisions.prefix(60)) + Array(decisions.suffix(60))
            : decisions
        let boundedDecisions: [[String: Any]] = selectedDecisions.map { item in
            [
                "tMs": round2(max(0, (item.time - origin) * 1000.0)),
                "decision": item.decision.rawValue,
                "route": item.isAdapterRoute ? "adapter" : "standard",
                "app": resolveApp(item.targetPID),
            ]
        }

        var capturedSummary: [String: Any] = [
            "count": capturedSamples.count,
            "continuousTrueCount": capContTrue,
            "continuousFalseCount": capContFalse,
            "nonZeroPhaseCount": capNonZeroPhase,
            "nonZeroMomentumCount": capNonZeroMomentum,
            "nonZeroScrollCount": capNonZeroScrollCount,
            "invertedTrueCount": capInvertedTrue,
            "phaseCounts": capPhaseCounts,
            "momentumCounts": capMomentumCounts,
            "signChangesY": countSignChanges(capEffectiveYs),
            "signChangesX": countSignChanges(capEffectiveXs),
            "totalDeltaY": round2(capTotalY),
            "totalDeltaX": round2(capTotalX),
            "targetAppBundleIDs": Array(capApps.sorted().prefix(16)),
        ]
        if let minY = capMinY, let maxY = capMaxY {
            capturedSummary["minDeltaY"] = round2(minY)
            capturedSummary["maxDeltaY"] = round2(maxY)
        }
        if let minLineY = capMinLineY, let maxLineY = capMaxLineY {
            capturedSummary["minLineY"] = minLineY
            capturedSummary["maxLineY"] = maxLineY
        }
        if let gapSummary = summarizeGaps(capturedGaps) {
            capturedSummary["interEventGapMs"] = gapSummary
        }

        var frameSummary: [String: Any] = [
            "count": frameSamples.count,
            "totalDeltaY": round2(frameTotalY),
            "totalDeltaX": round2(frameTotalX),
            "signChangesY": countSignChanges(frameSamples.map { $0.sample.delta.y }),
            "signChangesX": countSignChanges(frameSamples.map { $0.sample.delta.x }),
        ]
        if let gapSummary = summarizeGaps(frameGaps) {
            frameSummary["gapMs"] = gapSummary
            if let p50 = gapSummary["p50"] as? Double, p50 > 0 {
                frameSummary["estimatedHz"] = round2(1000.0 / p50)
            }
        }

        let postedSummary: [String: Any] = [
            "count": postedSamples.count,
            "continuousTrueCount": postContTrue,
            "continuousFalseCount": postContFalse,
            "phaseCounts": postPhaseCounts,
            "momentumCounts": postMomentumCounts,
            "deliveryTargets": [
                "process": postProcessTargets,
                "tap": postTapTargets,
            ],
            "signChangesY": countSignChanges(postedSamples.map { $0.sample.delta.y }),
            "signChangesX": countSignChanges(postedSamples.map { $0.sample.delta.x }),
            "totalDeltaY": round2(postTotalY),
            "totalDeltaX": round2(postTotalX),
        ]

        return [
            "captured": capturedSummary,
            "frames": frameSummary,
            "posted": postedSummary,
            "decisionCounts": decisionCounts,
            "decisions": boundedDecisions,
            "timelineTotalCount": timelineTotalCount,
            "timelineTruncated": timelineTruncated,
            "timeline": boundedTimeline,
        ]
    }

    private static func summarizeButtons(
        events: [MonitorEvent],
        origin: CFTimeInterval
    ) -> [String: Any] {
        var countsByButton: [String: Int] = [:]
        var sanitizedEvents: [[String: Any]] = []

        for event in events {
            guard case let .button(snapshot, _) = event.payload else { continue }
            // Hard privacy guarantee: NEVER emit keyboard keystrokes in CLI diagnostics.
            guard case let .mouse(number, _, _, _, _) = snapshot.input else { continue }
            countsByButton[String(number), default: 0] += 1
            if sanitizedEvents.count < 60 {
                sanitizedEvents.append([
                    "tMs": round2(max(0, (event.time - origin) * 1000.0)),
                    "buttonNumber": Int(number),
                    "isDown": snapshot.isDown,
                    "modifiersHex": hexFlags(snapshot.quartz.flags),
                ])
            }
        }

        return [
            "mouseButtonEventCount": countsByButton.values.reduce(0, +),
            "countsByButtonNumber": countsByButton,
            "events": sanitizedEvents,
        ]
    }

    // MARK: - Low-level Math / Formatting Helpers

    static func defaultBundleIDResolver(_ pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    static func extractOSBuild(from versionString: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\(Build ([^)]+)\)"#) else { return nil }
        let range = NSRange(versionString.startIndex..<versionString.endIndex, in: versionString)
        guard let match = regex.firstMatch(in: versionString, options: [], range: range),
              match.numberOfRanges >= 2,
              let buildRange = Range(match.range(at: 1), in: versionString) else {
            return nil
        }
        return String(versionString[buildRange])
    }

    private static func hardwareModelIdentifier() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func interEventGapsMs(_ times: [CFTimeInterval]) -> [Double] {
        guard times.count >= 2 else { return [] }
        var gaps: [Double] = []
        gaps.reserveCapacity(times.count - 1)
        for index in 1..<times.count {
            let deltaMs = (times[index] - times[index - 1]) * 1000.0
            if deltaMs.isFinite && deltaMs >= 0 {
                gaps.append(deltaMs)
            }
        }
        return gaps
    }

    private static func summarizeGaps(_ gaps: [Double]) -> [String: Any]? {
        guard !gaps.isEmpty else { return nil }
        let sorted = gaps.sorted()
        return [
            "p50": round2(percentile(sorted, 0.50)),
            "p95": round2(percentile(sorted, 0.95)),
            "max": round2(sorted.last ?? 0),
            "over25msCount": sorted.filter { $0 > 25.0 }.count,
            "over50msCount": sorted.filter { $0 > 50.0 }.count,
        ]
    }

    private static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let clamped = max(0, min(1, q))
        let index = Int((Double(sorted.count - 1) * clamped).rounded())
        return sorted[index]
    }

    static func effectiveScrollDelta(point: Double, fixed: Double, line: Int64) -> Double {
        if point != 0.0 { return point }
        if fixed != 0.0 { return fixed }
        if line != 0 { return Double(line) }
        return 0.0
    }

    static func countSignChanges(_ values: [Double]) -> Int {
        var changes = 0
        var lastSign = 0
        for value in values {
            let sign = value > 0 ? 1 : (value < 0 ? -1 : 0)
            guard sign != 0 else { continue }
            if lastSign != 0 && sign != lastSign {
                changes += 1
            }
            lastSign = sign
        }
        return changes
    }

    private static func scrollPhaseName(_ raw: Int64) -> String {
        switch raw {
        case 0: return "none"
        case 1: return "began"
        case 2: return "changed"
        case 4: return "ended"
        case 8: return "cancelled"
        case 128: return "mayBegin"
        default: return "raw-\(raw)"
        }
    }

    private static func momentumPhaseName(_ raw: Int64) -> String {
        switch raw {
        case 0: return "none"
        case 1: return "begin"
        case 2: return "continue"
        case 3: return "end"
        default: return "raw-\(raw)"
        }
    }

    private static func hexFlags(_ flags: UInt64) -> String {
        return "0x" + String(flags, radix: 16, uppercase: true)
    }

    private static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100.0).rounded() / 100.0
    }
}
