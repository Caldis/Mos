import AppKit
import CoreGraphics
import SwiftUI
import PermissionFlow
import Vortex

@objc(MosOnboardingExtras)
@MainActor
final class OnboardingExtras: NSObject {
    private var flow: PermissionFlowController?
    private var guideMonitorTimer: Timer?
    private var guideActivationObserver: NSObjectProtocol?
    private var guideGuardState = PermissionGuideGuardState()
    private var pidBundleCache: [pid_t: String] = [:]
    private var windows: [NSWindow] = []
    private var finishWork: DispatchWorkItem?
    private var motionObserver: NSObjectProtocol?

    @objc func authorize(_ source: NSValue) {
        stopGuideMonitor()
        if flow == nil {
            flow = PermissionFlow.makeController(configuration: .init(
                requiredAppURLs: [Bundle.main.bundleURL], promptForAccessibilityTrust: false
            ))
        }
        guideGuardState = PermissionGuideGuardState()
        flow?.authorize(pane: .accessibility, sourceFrameInScreen: source.rectValue)
        startGuideMonitor()
    }

    @objc func closeGuide() {
        stopGuideMonitor()
        flow?.closePanel(returnToPreviousApp: false)
        flow = nil
    }

    private func startGuideMonitor() {
        stopGuideMonitor()
        guideActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateGuideVisibility()
            }
        }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateGuideVisibility()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        guideMonitorTimer = timer
        evaluateGuideVisibility()
    }

    private func stopGuideMonitor() {
        guideMonitorTimer?.invalidate()
        guideMonitorTimer = nil
        if let observer = guideActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        guideActivationObserver = nil
        pidBundleCache.removeAll()
    }

    private func evaluateGuideVisibility() {
        guard flow != nil else {
            stopGuideMonitor()
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let guidePanelIDs = currentFloatingGuideWindowIDs()
        let snapshot = captureOnScreenWindows(guidePanelIDs: guidePanelIDs)
        let action = guideGuardState.evaluate(
            frontmostBundleIdentifier: frontmost?.bundleIdentifier,
            frontmostPID: frontmost?.processIdentifier,
            ownPID: ownPID,
            guidePanelBounds: snapshot.guidePanelBounds,
            windows: snapshot.windows
        )
        if action == .closeGuide {
            closeGuide()
        }
    }

    /// Identifies any visible floating non-activating NSPanel owned by Mos other than
    /// our own CelebrationWindow, without depending on PermissionFlow internal class names.
    private func currentFloatingGuideWindowIDs() -> Set<CGWindowID> {
        Set(
            NSApp.windows
                .filter { window in
                    window.isVisible
                        && !(window is CelebrationWindow)
                        && window is NSPanel
                        && window.styleMask.contains(.nonactivatingPanel)
                        && window.level == .floating
                        && window.alphaValue > 0.01
                }
                .map { CGWindowID($0.windowNumber) }
        )
    }

    private func captureOnScreenWindows(guidePanelIDs: Set<CGWindowID>) -> (guidePanelBounds: CGRect?, windows: [GuideWindowSnapshot]) {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return (nil, [])
        }

        var guidePanelBounds: CGRect?
        var snapshots: [GuideWindowSnapshot] = []
        snapshots.reserveCapacity(16)

        for entry in rawList {
            guard let windowNumber = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            let windowID = CGWindowID(windowNumber)
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }

            if guidePanelIDs.contains(windowID) {
                guidePanelBounds = guidePanelBounds.map { $0.union(bounds) } ?? bounds
                continue
            }

            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard layer == 0, alpha > 0 else { continue }
            guard let rawOwnerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            let ownerPID = pid_t(rawOwnerPID)
            guard let bundleID = bundleIdentifier(for: ownerPID) else { continue }
            guard bundleID == PermissionGuideGuardState.systemSettingsBundleIdentifier
                || bundleID == PermissionGuideGuardState.privacyExtensionBundleIdentifier else { continue }

            snapshots.append(GuideWindowSnapshot(
                windowID: windowID,
                ownerPID: ownerPID,
                ownerBundleIdentifier: bundleID,
                layer: layer,
                alpha: alpha,
                bounds: bounds
            ))
        }
        return (guidePanelBounds, snapshots)
    }

    private func bundleIdentifier(for pid: pid_t) -> String? {
        if let cached = pidBundleCache[pid] {
            return cached.isEmpty ? nil : cached
        }
        let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        pidBundleCache[pid] = resolved ?? ""
        return resolved
    }

    #if DEBUG
    @objc func evaluateGuardPolicyForTests(_ payload: NSDictionary) -> NSNumber {
        var state = PermissionGuideGuardState(
            hasObservedSettingsActive: (payload["hasObservedSettingsActive"] as? Bool) ?? false
        )
        let frontmostBundle = payload["frontmostBundleIdentifier"] as? String
        let frontmostPID = (payload["frontmostPID"] as? NSNumber).map { pid_t($0.int32Value) }
        let ownPID = pid_t((payload["ownPID"] as? NSNumber)?.int32Value ?? 100)
        let guidePanelBounds = (payload["guidePanelBounds"] as? NSValue)?.rectValue
        let rawWindows = (payload["windows"] as? [NSDictionary]) ?? []
        let windows: [GuideWindowSnapshot] = rawWindows.compactMap { dict in
            guard let bounds = (dict["bounds"] as? NSValue)?.rectValue else { return nil }
            return GuideWindowSnapshot(
                windowID: CGWindowID((dict["windowID"] as? NSNumber)?.uint32Value ?? 0),
                ownerPID: pid_t((dict["ownerPID"] as? NSNumber)?.int32Value ?? 0),
                ownerBundleIdentifier: dict["ownerBundleIdentifier"] as? String,
                layer: (dict["layer"] as? NSNumber)?.intValue ?? 0,
                alpha: (dict["alpha"] as? NSNumber)?.doubleValue ?? 1,
                bounds: bounds
            )
        }
        let action = state.evaluate(
            frontmostBundleIdentifier: frontmostBundle,
            frontmostPID: frontmostPID,
            ownPID: ownPID,
            guidePanelBounds: guidePanelBounds,
            windows: windows
        )
        return NSNumber(value: action == .closeGuide)
    }
    #endif

    @objc func celebrate() {
        stopCelebration()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for screen in NSScreen.screens {
            let window = CelebrationWindow(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = .statusBar
            window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: CornerConfettiCannons())
            window.orderFrontRegardless()
            windows.append(window)
        }
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { self?.stopCelebration() }
            }
        }
        let work = DispatchWorkItem { [weak self] in self?.stopCelebration() }
        finishWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.50, execute: work)
    }

    @objc func stopCelebration() {
        finishWork?.cancel()
        finishWork = nil
        if let observer = motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        motionObserver = nil
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        windows.removeAll()
    }

    @objc func finish() {
        closeGuide()
        stopCelebration()
    }
}

private final class CelebrationWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct GuideWindowSnapshot: Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerBundleIdentifier: String?
    let layer: Int
    let alpha: Double
    let bounds: CGRect
}

enum PermissionGuideGuardAction: Equatable {
    case keepOpen
    case closeGuide
}

/// Decides when Mos should close PermissionFlow's floating guide via its public API:
/// 1. Returning to Mos (or Stage Manager shrinking System Settings to a thumbnail while
///    unfocused) closes the guide before PermissionFlow freezes in a narrow mid-shrink rect.
/// 2. An oversized macOS 27.4+ System & App Protection Override confirmation sheet owned by
///    SecurityPrivacyExtension/System Settings that protrudes beyond the main Settings window
///    and intersects the floating guide closes the guide so the bottom action buttons remain
///    clickable. If a future PermissionFlow release repositions or hides its panel to avoid
///    overlap, this geometric check becomes a no-op.
struct PermissionGuideGuardState {
    static let systemSettingsBundleIdentifier = "com.apple.systempreferences"
    static let privacyExtensionBundleIdentifier = "com.apple.settings.PrivacySecurity.extension"
    static let minimumSettingsWindowSize = CGSize(width: 320, height: 240)
    static let minimumSheetSize = CGSize(width: 260, height: 260)
    static let sheetProtrusionThreshold: CGFloat = 20
    static let minimumOverlapSize = CGSize(width: 40, height: 12)

    var hasObservedSettingsActive = false

    mutating func evaluate(
        frontmostBundleIdentifier: String?,
        frontmostPID: pid_t?,
        ownPID: pid_t,
        guidePanelBounds: CGRect?,
        windows: [GuideWindowSnapshot]
    ) -> PermissionGuideGuardAction {
        let settingsIsFrontmost = (frontmostBundleIdentifier == Self.systemSettingsBundleIdentifier)
        if settingsIsFrontmost {
            hasObservedSettingsActive = true
        }

        if hasObservedSettingsActive, frontmostPID == ownPID {
            return .closeGuide
        }

        let mainSettingsWindow = windows
            .filter {
                $0.ownerBundleIdentifier == Self.systemSettingsBundleIdentifier
                    && $0.layer == 0
                    && $0.alpha > 0
                    && $0.bounds.width > Self.minimumSettingsWindowSize.width
                    && $0.bounds.height > Self.minimumSettingsWindowSize.height
            }
            .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })

        if hasObservedSettingsActive, !settingsIsFrontmost, mainSettingsWindow == nil {
            return .closeGuide
        }

        if let mainSettingsWindow, let panelBounds = guidePanelBounds, !panelBounds.isEmpty {
            let hasOccludingSheet = windows.contains { candidate in
                guard candidate.layer == 0, candidate.alpha > 0 else { return false }
                guard candidate.windowID != mainSettingsWindow.windowID else { return false }
                guard candidate.ownerBundleIdentifier == Self.privacyExtensionBundleIdentifier
                    || candidate.ownerBundleIdentifier == Self.systemSettingsBundleIdentifier else {
                    return false
                }
                guard candidate.bounds.width >= Self.minimumSheetSize.width,
                      candidate.bounds.height >= Self.minimumSheetSize.height else {
                    return false
                }

                // Ignore the extension's normal hosted pane view, which fits inside the main
                // System Settings window even when System Settings is near the screen bottom.
                let extendsBelowMainWindow =
                    candidate.bounds.maxY > mainSettingsWindow.bounds.maxY + Self.sheetProtrusionThreshold
                let exceedsMainWindowHeight =
                    candidate.bounds.height > mainSettingsWindow.bounds.height + Self.sheetProtrusionThreshold
                guard extendsBelowMainWindow || exceedsMainWindowHeight else { return false }

                let overlap = candidate.bounds.intersection(panelBounds)
                return !overlap.isNull
                    && overlap.width >= Self.minimumOverlapSize.width
                    && overlap.height >= Self.minimumOverlapSize.height
            }
            if hasOccludingSheet {
                return .closeGuide
            }
        }

        return .keepOpen
    }
}

private struct ConfettiTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct CornerConfettiCannons: View {
    private static let palette: [VortexSystem.Color] = [
        VortexSystem.Color(red: 1.00, green: 0.31, blue: 0.38), // coral red
        VortexSystem.Color(red: 1.00, green: 0.78, blue: 0.16), // warm gold
        VortexSystem.Color(red: 0.16, green: 0.87, blue: 0.56), // Mos mint
        VortexSystem.Color(red: 0.18, green: 0.62, blue: 1.00), // Mos sky blue
        VortexSystem.Color(red: 0.74, green: 0.36, blue: 1.00), // Mos orchid
        VortexSystem.Color(red: 1.00, green: 0.40, blue: 0.74), // festive pink
        VortexSystem.Color(red: 1.00, green: 0.56, blue: 0.18), // tangerine
        VortexSystem.Color(red: 0.16, green: 0.84, blue: 0.96)  // bright cyan
    ]

    private static let confettiTags: [String] = [
        "ribbon", "ribbon",
        "rect", "rect",
        "strip",
        "square",
        "triangle",
        "circle"
    ]

    private static func makeCannon(isLeft: Bool) -> VortexSystem {
        VortexSystem(
            tags: confettiTags,
            position: isLeft ? [0.005, 0.99] : [0.995, 0.99],
            shape: .box(width: 0.032, height: 0.032),
            birthRate: 1500,
            emissionLimit: 330,
            emissionDuration: 1.0,
            lifespan: 6.15,
            lifespanVariation: 1.35,
            speed: 2.45,
            speedVariation: 1.40,
            angle: .degrees(isLeft ? 38 : -38),
            angleRange: .degrees(38),
            acceleration: [0, 0.42],
            dampingFactor: 12.2,
            angularSpeedVariation: [12, 12, 9],
            colors: .random(palette),
            size: 1.0,
            sizeVariation: 0.65,
            sizeMultiplierAtDeath: 0.85
        )
    }

    private let cannons: [VortexSystem] = [
        CornerConfettiCannons.makeCannon(isLeft: true),
        CornerConfettiCannons.makeCannon(isLeft: false)
    ]

    @State private var overlayOpacity: Double = 1.0

    var body: some View {
        ZStack {
            ForEach(cannons) { system in
                VortexView(system, targetFrameRate: 120) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(.white)
                        .frame(width: 18, height: 7)
                        .tag("ribbon")

                    Capsule()
                        .fill(.white)
                        .frame(width: 22, height: 5)
                        .tag("strip")

                    RoundedRectangle(cornerRadius: 2)
                        .fill(.white)
                        .frame(width: 13, height: 9)
                        .tag("rect")

                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(.white)
                        .frame(width: 11, height: 11)
                        .tag("square")

                    ConfettiTriangle()
                        .fill(.white)
                        .frame(width: 12, height: 11)
                        .tag("triangle")

                    Circle()
                        .fill(.white)
                        .frame(width: 10, height: 10)
                        .tag("circle")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(overlayOpacity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            try? await Task.sleep(nanoseconds: 5_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 1.10)) {
                overlayOpacity = 0
            }
        }
    }
}
