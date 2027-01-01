import Cocoa
import QuartzCore

// MARK: - OS Capability Policy (Compile-Time Zero-Overhead in Release)

struct WelcomeCapabilities: Equatable {
    let simulatedOSVersion: OperatingSystemVersion?
    let forcedReduceMotion: Bool?

    static let live = WelcomeCapabilities(simulatedOSVersion: nil, forcedReduceMotion: nil)

    static func simulated(
        macOS major: Int,
        _ minor: Int = 0,
        patch: Int = 0,
        reduceMotion: Bool? = nil
    ) -> WelcomeCapabilities {
        WelcomeCapabilities(
            simulatedOSVersion: OperatingSystemVersion(
                majorVersion: major,
                minorVersion: minor,
                patchVersion: patch
            ),
            forcedReduceMotion: reduceMotion
        )
    }

    static func == (lhs: WelcomeCapabilities, rhs: WelcomeCapabilities) -> Bool {
        lhs.forcedReduceMotion == rhs.forcedReduceMotion
            && lhs.simulatedOSVersion?.majorVersion == rhs.simulatedOSVersion?.majorVersion
            && lhs.simulatedOSVersion?.minorVersion == rhs.simulatedOSVersion?.minorVersion
            && lhs.simulatedOSVersion?.patchVersion == rhs.simulatedOSVersion?.patchVersion
    }

    #if DEBUG
    private static let processDefault: WelcomeCapabilities = parse(arguments: ProcessInfo.processInfo.arguments)
    private static var overrideCapabilities: WelcomeCapabilities?
    #endif

    @inline(__always)
    static var current: WelcomeCapabilities {
        #if DEBUG
        return overrideCapabilities ?? processDefault
        #else
        return .live
        #endif
    }

    static func parse(arguments: [String]) -> WelcomeCapabilities {
        var version: OperatingSystemVersion?
        for arg in arguments {
            let prefix = "--mos-simulate-macos="
            guard arg.hasPrefix(prefix) else { continue }
            let raw = String(arg.dropFirst(prefix.count))
            let parts = raw.split(separator: ".").compactMap { Int($0) }
            if let major = parts.first {
                let minor = parts.count > 1 ? parts[1] : 0
                let patch = parts.count > 2 ? parts[2] : 0
                version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
            }
        }
        let reduceMotion: Bool? = arguments.contains("--mos-preview-reduce-motion") ? true : nil
        return WelcomeCapabilities(simulatedOSVersion: version, forcedReduceMotion: reduceMotion)
    }

    #if DEBUG
    static func withCurrent(_ capabilities: WelcomeCapabilities, _ body: () throws -> Void) rethrows {
        let previous = overrideCapabilities
        overrideCapabilities = capabilities
        defer { overrideCapabilities = previous }
        try body()
    }
    #endif

    @inline(__always)
    func supports(macOS major: Int, _ minor: Int = 0) -> Bool {
        #if DEBUG
        if let version = simulatedOSVersion {
            return version.majorVersion > major
                || (version.majorVersion == major && version.minorVersion >= minor)
        }
        #endif
        return true
    }

    @inline(__always)
    var operatingSystemVersion: OperatingSystemVersion {
        #if DEBUG
        if let version = simulatedOSVersion {
            return version
        }
        #endif
        return ProcessInfo.processInfo.operatingSystemVersion
    }

    /// macOS 27.3+ replaced Accessibility with System & App Protection Override for
    /// input-control utilities and prompts users to confirm "Override System Protections".
    @inline(__always)
    var usesSystemProtectionOverride: Bool {
        let version = operatingSystemVersion
        return (version.majorVersion, version.minorVersion) >= (27, 3)
    }

    @inline(__always)
    var shouldReduceMotion: Bool {
        #if DEBUG
        if let forcedReduceMotion {
            return forcedReduceMotion
        }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

// MARK: - Appearance & Motion Helpers

enum WelcomeAppearance {
    static func isDark(in view: NSView) -> Bool {
        if WelcomeCapabilities.current.supports(macOS: 10, 14), #available(macOS 10.14, *) {
            return view.effectiveAppearance.bestMatch(from: [
                .darkAqua,
                .vibrantDark,
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastVibrantDark,
                .aqua,
                .vibrantLight
            ]).map {
                $0 == .darkAqua || $0 == .vibrantDark ||
                $0 == .accessibilityHighContrastDarkAqua ||
                $0 == .accessibilityHighContrastVibrantDark
            } ?? false
        }
        #if DEBUG
        if WelcomeCapabilities.current.simulatedOSVersion != nil {
            return false
        }
        #endif
        return Utils.isDarkMode(for: view)
    }

    static func withCurrentAppearance(of view: NSView, _ body: () -> Void) {
        if WelcomeCapabilities.current.supports(macOS: 11, 0), #available(macOS 11.0, *) {
            view.effectiveAppearance.performAsCurrentDrawingAppearance(body)
        } else if WelcomeCapabilities.current.supports(macOS: 10, 14), #available(macOS 10.14, *) {
            let previous = NSAppearance.current
            NSAppearance.current = view.effectiveAppearance
            body()
            NSAppearance.current = previous
        } else {
            body()
        }
    }

    static func accentColor(in view: NSView) -> NSColor {
        if WelcomeCapabilities.current.supports(macOS: 10, 14), #available(macOS 10.14, *) {
            var resolved = NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)
            withCurrentAppearance(of: view) {
                resolved = NSColor.controlAccentColor
            }
            return resolved
        }
        return NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)
    }

    static func electricBlue(dark: Bool) -> NSColor {
        dark
            ? NSColor(srgbRed: 0.25, green: 0.66, blue: 1.00, alpha: 1.0)
            : NSColor(srgbRed: 0.04, green: 0.48, blue: 0.96, alpha: 1.0)
    }

    static func orchidViolet(dark: Bool) -> NSColor {
        dark
            ? NSColor(srgbRed: 0.74, green: 0.44, blue: 1.00, alpha: 1.0)
            : NSColor(srgbRed: 0.56, green: 0.24, blue: 0.92, alpha: 1.0)
    }

    static func emeraldGreen(dark: Bool) -> NSColor {
        dark
            ? NSColor(srgbRed: 0.22, green: 0.85, blue: 0.54, alpha: 1.0)
            : NSColor(srgbRed: 0.09, green: 0.65, blue: 0.36, alpha: 1.0)
    }

    static func applyContinuousCorners(to layer: CALayer?, radius: CGFloat) {
        guard let layer else { return }
        layer.cornerRadius = radius
        if #available(macOS 10.15, *) {
            layer.cornerCurve = WelcomeCapabilities.current.supports(macOS: 10, 15) ? .continuous : .circular
        }
    }
}

enum WelcomeMotion {
    static let slowMotionFactor: Double = 0.2
    private static var slowFactorOverride: Double?

    static var previewSlowFactor: Double {
        if let override = slowFactorOverride {
            return override
        }
        #if DEBUG
        if AppRuntime.isOnboardingPreview,
           ProcessInfo.processInfo.arguments.contains("--mos-preview-slow-animation") {
            return slowMotionFactor
        }
        #endif
        return 1.0
    }

    static var speedMultiplier: Float {
        Float(previewSlowFactor)
    }

    static func withSlowFactor(_ factor: Double?, _ body: () -> Void) {
        let previous = slowFactorOverride
        slowFactorOverride = factor
        defer { slowFactorOverride = previous }
        body()
    }

    static func centeredTransform(scale: CGFloat, dy: CGFloat, in bounds: CGRect) -> CATransform3D {
        var t = CATransform3DIdentity
        let cx = bounds.midX
        let cy = bounds.midY
        t = CATransform3DTranslate(t, cx, cy + dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    /// Anchor-point-aware transform that works identically on AppKit view-backed layers
    /// (`anchorPoint == (0, 0)`) and standalone Core Animation layers (`anchorPoint == (0.5, 0.5)`).
    static func centeredTransform(scale: CGFloat, dy: CGFloat, for layer: CALayer, pivot: CGPoint? = nil) -> CATransform3D {
        let bounds = layer.bounds
        let target = pivot ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let anchor = CGPoint(
            x: bounds.minX + bounds.width * layer.anchorPoint.x,
            y: bounds.minY + bounds.height * layer.anchorPoint.y
        )
        let ox = target.x - anchor.x
        let oy = target.y - anchor.y
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, ox, oy + dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -ox, -oy, 0)
        return t
    }

    static func spring(keyPath: String, mass: CGFloat = 0.85, stiffness: CGFloat = 240, damping: CGFloat = 23) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.mass = mass
        animation.stiffness = stiffness
        animation.damping = damping
        animation.duration = animation.settlingDuration
        animation.speed = speedMultiplier
        return animation
    }

    /// Staggers a view's entrance using `fillMode = .backwards` so the model layer always
    /// keeps its settled visible state (`opacity = 1`, `transform = identity`).
    static func animateStaggeredEntrance(
        view: NSView,
        delay: CFTimeInterval,
        dy: CGFloat = -18,
        scale: CGFloat = 0.975,
        duration: CFTimeInterval = 1.02
    ) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let startTime = CACurrentMediaTime() + delay / max(previewSlowFactor, 0.05)

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.0
        opacity.toValue = 1.0
        opacity.duration = duration
        opacity.beginTime = startTime
        opacity.fillMode = .backwards
        opacity.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        opacity.speed = speedMultiplier

        let rise = spring(keyPath: "transform", mass: 1.4, stiffness: 52, damping: 16.5)
        rise.fromValue = NSValue(caTransform3D: centeredTransform(scale: scale, dy: dy, in: view.bounds))
        rise.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        rise.beginTime = startTime
        rise.fillMode = .backwards

        layer.removeAnimation(forKey: "welcome.staggerOpacity")
        layer.removeAnimation(forKey: "welcome.staggerTransform")
        layer.add(opacity, forKey: "welcome.staggerOpacity")
        layer.add(rise, forKey: "welcome.staggerTransform")
    }
}

// MARK: - Frosted Backdrop & Atmospheric Glow

final class WelcomeBackdropView: NSView {
    private struct SurgeTile {
        let layer: CALayer
        let col: Int
        let row: Int
        let colorMix: CGFloat
        let wavePhase: CFTimeInterval
    }

    private let visualEffect = NSVisualEffectView()
    private let surfaceVeilLayer = CALayer()
    private let glowLayer = CAGradientLayer()
    private let secondaryGlowLayer = CAGradientLayer()
    private let tileGridContainer = CALayer()
    private let tileGridMaskLayer = CAGradientLayer()
    private let topHighlightLayer = CALayer()
    private var surgeTiles: [SurgeTile] = []
    private var lastTileGridSize: CGSize = .zero
    private var isAuthorized = false
    private var stopped = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    deinit {
        stopAnimations()
    }

    private func setup() {
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        if WelcomeCapabilities.current.supports(macOS: 10, 14), #available(macOS 10.14, *) {
            visualEffect.material = .popover
        } else {
            visualEffect.material = .appearanceBased
        }
        visualEffect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(visualEffect)
        NSLayoutConstraint.activate([
            visualEffect.topAnchor.constraint(equalTo: topAnchor),
            visualEffect.bottomAnchor.constraint(equalTo: bottomAnchor),
            visualEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            visualEffect.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        glowLayer.type = .radial
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        glowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        glowLayer.locations = [0.0, 0.52, 1.0]

        secondaryGlowLayer.type = .radial
        secondaryGlowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        secondaryGlowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        secondaryGlowLayer.locations = [0.0, 0.55, 1.0]

        // Radial vignette mask keeps the shifting square monolith surge vivid around the hero
        // icon & upper canvas while feathering cleanly before the lower text and CTA dock.
        tileGridMaskLayer.type = .radial
        tileGridMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        tileGridMaskLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        tileGridMaskLayer.colors = [
            NSColor.white.withAlphaComponent(1.0).cgColor,
            NSColor.white.withAlphaComponent(0.76).cgColor,
            NSColor.white.withAlphaComponent(0.24).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ]
        tileGridMaskLayer.locations = [0.0, 0.44, 0.76, 1.0]
        tileGridContainer.mask = tileGridMaskLayer

        overlay.layer?.addSublayer(surfaceVeilLayer)
        overlay.layer?.addSublayer(glowLayer)
        overlay.layer?.addSublayer(secondaryGlowLayer)
        overlay.layer?.addSublayer(tileGridContainer)
        overlay.layer?.addSublayer(topHighlightLayer)

        refreshPalette(animated: false)
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTileBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateTileBackingScale()
    }

    override func updateLayer() {
        super.updateLayer()
        refreshPalette(animated: false)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = bounds.width
        let h = bounds.height
        surfaceVeilLayer.frame = bounds
        glowLayer.frame = CGRect(x: w * 0.5 - 212, y: h - 305, width: 424, height: 320)
        secondaryGlowLayer.frame = CGRect(x: w * 0.5 - 150, y: h - 242, width: 300, height: 225)
        tileGridContainer.frame = bounds

        let maskWidth = w * 1.24
        let maskHeight = min(490, h * 0.78)
        tileGridMaskLayer.frame = CGRect(
            x: (w - maskWidth) * 0.5,
            y: h - maskHeight + 52,
            width: maskWidth,
            height: maskHeight
        )

        if lastTileGridSize != bounds.size, w > 0, h > 0 {
            lastTileGridSize = bounds.size
            rebuildSurgeTiles(in: bounds)
            refreshPalette(animated: false)
            updateMotion()
        }

        topHighlightLayer.frame = CGRect(x: 0, y: h - 1, width: w, height: 1)
        CATransaction.commit()
    }

    func playHeroGlowTransition(
        delay: CFTimeInterval,
        duration: CFTimeInterval = 1.06,
        fadeInDelay: CFTimeInterval = 0
    ) {
        guard !WelcomeCapabilities.current.shouldReduceMotion, bounds.height > 0 else { return }
        let now = CACurrentMediaTime()
        let slowScale = 1.0 / max(WelcomeMotion.previewSlowFactor, 0.05)
        let speed = WelcomeMotion.speedMultiplier
        let centerY = bounds.midY + 14
        let flightCurve = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.18, 1.0)
        let smoothCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        for target in [glowLayer, secondaryGlowLayer] {
            target.removeAnimation(forKey: "welcome.glowFadeIn")
            target.removeAnimation(forKey: "welcome.glowRise")

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.72
            fadeIn.beginTime = now + fadeInDelay * slowScale
            fadeIn.fillMode = .backwards
            fadeIn.timingFunction = smoothCurve
            fadeIn.speed = speed
            target.add(fadeIn, forKey: "welcome.glowFadeIn")

            let rise = CABasicAnimation(keyPath: "position.y")
            rise.fromValue = centerY
            rise.toValue = target.position.y
            rise.duration = duration
            rise.beginTime = now + delay * slowScale
            rise.fillMode = .backwards
            rise.timingFunction = flightCurve
            rise.speed = speed
            target.add(rise, forKey: "welcome.glowRise")
        }

        tileGridContainer.removeAnimation(forKey: "welcome.tilesFadeIn")
        let tilesFade = CABasicAnimation(keyPath: "opacity")
        tilesFade.fromValue = 0.0
        tilesFade.toValue = 1.0
        tilesFade.duration = 0.90
        tilesFade.beginTime = now + (fadeInDelay + 0.06) * slowScale
        tilesFade.fillMode = .backwards
        tilesFade.timingFunction = smoothCurve
        tilesFade.speed = speed
        tileGridContainer.add(tilesFade, forKey: "welcome.tilesFadeIn")

        updateMotion()
    }

    func updateMotion() {
        glowLayer.removeAnimation(forKey: "welcome.glowBreathPrimary")
        secondaryGlowLayer.removeAnimation(forKey: "welcome.glowBreathSecondary")

        let reduceMotion = WelcomeCapabilities.current.shouldReduceMotion
        if stopped || reduceMotion || bounds.width <= 0 || bounds.height <= 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for tile in surgeTiles {
                tile.layer.removeAnimation(forKey: "welcome.tileSurge")
                tile.layer.opacity = reduceMotion ? 0.36 : 0.24
                tile.layer.transform = CATransform3DMakeScale(0.92, 0.92, 1.0)
            }
            CATransaction.commit()
            return
        }

        let surgeCycle: CFTimeInterval = 5.4
        let surgeEase = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.24, 1.0)

        for tile in surgeTiles {
            tile.layer.removeAnimation(forKey: "welcome.tileSurge")

            let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
            scaleAnim.values = [0.80, 0.80, 1.05, 0.92, 0.80, 0.80]
            scaleAnim.keyTimes = [0.0, 0.10, 0.26, 0.42, 0.56, 1.0]
            scaleAnim.duration = surgeCycle
            scaleAnim.timingFunction = surgeEase

            let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
            opacityAnim.values = [0.16, 0.16, 0.96, 0.46, 0.16, 0.16]
            opacityAnim.keyTimes = [0.0, 0.10, 0.26, 0.42, 0.56, 1.0]
            opacityAnim.duration = surgeCycle
            opacityAnim.timingFunction = surgeEase

            let group = CAAnimationGroup()
            group.animations = [scaleAnim, opacityAnim]
            group.duration = surgeCycle
            group.repeatCount = .infinity
            // Negative-equivalent phase shift via timeOffset puts every monolith tile cleanly
            // into a continuous travelling Control-style architectural wave from frame 0.
            group.timeOffset = surgeCycle - tile.wavePhase.truncatingRemainder(dividingBy: surgeCycle)
            tile.layer.add(group, forKey: "welcome.tileSurge")
        }

        let primaryBreath = CABasicAnimation(keyPath: "transform.scale")
        primaryBreath.fromValue = 0.96
        primaryBreath.toValue = 1.07
        primaryBreath.duration = 5.6
        primaryBreath.autoreverses = true
        primaryBreath.repeatCount = .infinity
        primaryBreath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glowLayer.add(primaryBreath, forKey: "welcome.glowBreathPrimary")

        let secondaryBreath = CABasicAnimation(keyPath: "transform.scale")
        secondaryBreath.fromValue = 1.05
        secondaryBreath.toValue = 0.94
        secondaryBreath.duration = 7.4
        secondaryBreath.autoreverses = true
        secondaryBreath.repeatCount = .infinity
        secondaryBreath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        secondaryGlowLayer.add(secondaryBreath, forKey: "welcome.glowBreathSecondary")
    }

    func stopAnimations() {
        stopped = true
        glowLayer.removeAllAnimations()
        secondaryGlowLayer.removeAllAnimations()
        tileGridContainer.removeAllAnimations()
        for tile in surgeTiles {
            tile.layer.removeAllAnimations()
        }
    }

    func setAuthorized(_ authorized: Bool, animated: Bool) {
        guard isAuthorized != authorized else { return }
        isAuthorized = authorized
        refreshPalette(animated: animated)
    }

    private func rebuildSurgeTiles(in bounds: CGRect) {
        for tile in surgeTiles {
            tile.layer.removeFromSuperlayer()
        }
        surgeTiles.removeAll(keepingCapacity: true)

        let tileSize: CGFloat = 25
        let gap: CGFloat = 4
        let pitch = tileSize + gap
        let cols = Int(ceil(bounds.width / pitch)) + 1
        let coveredHeight = min(440, bounds.height * 0.72)
        let rows = Int(ceil(coveredHeight / pitch))
        let totalGridWidth = CGFloat(cols) * pitch - gap
        let originX = (bounds.width - totalGridWidth) * 0.5
        let topY = bounds.maxY - 6
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let centerCol = Double(cols - 1) * 0.5

        for row in 0..<rows {
            let y = topY - CGFloat(row + 1) * tileSize - CGFloat(row) * gap
            for col in 0..<cols {
                let x = originX + CGFloat(col) * pitch
                let layer = CALayer()
                layer.frame = CGRect(x: x, y: y, width: tileSize, height: tileSize)
                layer.borderWidth = 0.9
                layer.contentsScale = backingScale
                layer.opacity = 0.24
                WelcomeAppearance.applyContinuousCorners(to: layer, radius: 3.5)
                tileGridContainer.addSublayer(layer)

                // Diagonal wave modulated by subtle radial curvature from the top icon center,
                // evoking shifting brutalist monolith blocks rippling across the panel.
                let dx = Double(col) - centerCol
                let dy = Double(row) - 2.6
                let radial = sqrt(dx * dx + dy * dy)
                let wavePhase = Double(col) * 0.16 + Double(row) * 0.22 + radial * 0.11
                // Normalize diagonal progression across the visibly unmasked top-left -> bottom-right zone
                // so all 3 Mos brand hues remain unmistakably distinct across the grid.
                let nx = min(1.0, max(0.0, CGFloat(col - 1) / max(1.0, CGFloat(cols - 3))))
                let ny = min(1.0, max(0.0, CGFloat(row) / max(1.0, CGFloat(min(rows - 1, 10)))))
                let colorMix = min(1.0, max(0.0, nx * 0.55 + ny * 0.45))

                surgeTiles.append(
                    SurgeTile(layer: layer, col: col, row: row, colorMix: colorMix, wavePhase: wavePhase)
                )
            }
        }
    }

    private func updateTileBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        for tile in surgeTiles {
            tile.layer.contentsScale = scale
        }
    }

    private func refreshPalette(animated: Bool) {
        let dark = WelcomeAppearance.isDark(in: self)
        let primaryColor: NSColor
        let secondaryColor: NSColor
        if isAuthorized {
            primaryColor = WelcomeAppearance.emeraldGreen(dark: dark)
            secondaryColor = WelcomeAppearance.electricBlue(dark: dark)
        } else {
            primaryColor = WelcomeAppearance.electricBlue(dark: dark)
            secondaryColor = WelcomeAppearance.orchidViolet(dark: dark)
        }

        let primaryAlpha: CGFloat = dark ? (isAuthorized ? 0.20 : 0.17) : (isAuthorized ? 0.13 : 0.10)
        let secondaryAlpha: CGFloat = dark ? 0.12 : 0.07

        let primaryColors: [CGColor] = [
            primaryColor.withAlphaComponent(primaryAlpha).cgColor,
            primaryColor.withAlphaComponent(primaryAlpha * 0.34).cgColor,
            primaryColor.withAlphaComponent(0.0).cgColor
        ]
        let secondaryColors: [CGColor] = [
            secondaryColor.withAlphaComponent(secondaryAlpha).cgColor,
            secondaryColor.withAlphaComponent(secondaryAlpha * 0.26).cgColor,
            secondaryColor.withAlphaComponent(0.0).cgColor
        ]

        let veilColor = dark
            ? NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.44).cgColor
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.52).cgColor

        let tileFillAlpha: CGFloat = dark ? 0.19 : 0.12
        let tileBorderAlpha: CGFloat = dark ? 0.50 : 0.32
        let tileStops: [NSColor]
        if isAuthorized {
            tileStops = dark
                ? [
                    NSColor(srgbRed: 0.30, green: 0.96, blue: 0.74, alpha: 1.0),
                    NSColor(srgbRed: 0.18, green: 0.85, blue: 0.52, alpha: 1.0),
                    NSColor(srgbRed: 0.24, green: 0.66, blue: 1.00, alpha: 1.0)
                ]
                : [
                    NSColor(srgbRed: 0.06, green: 0.74, blue: 0.54, alpha: 1.0),
                    NSColor(srgbRed: 0.08, green: 0.64, blue: 0.38, alpha: 1.0),
                    NSColor(srgbRed: 0.04, green: 0.48, blue: 0.96, alpha: 1.0)
                ]
        } else {
            // Top-left -> bottom-right Mos 3-color icon spectrum: Electric Cyan-Blue -> Orchid Violet -> Luminous Mint.
            tileStops = dark
                ? [
                    NSColor(srgbRed: 0.20, green: 0.78, blue: 1.00, alpha: 1.0),
                    NSColor(srgbRed: 0.74, green: 0.34, blue: 1.00, alpha: 1.0),
                    NSColor(srgbRed: 0.28, green: 0.95, blue: 0.74, alpha: 1.0)
                ]
                : [
                    NSColor(srgbRed: 0.02, green: 0.54, blue: 0.98, alpha: 1.0),
                    NSColor(srgbRed: 0.56, green: 0.22, blue: 0.94, alpha: 1.0),
                    NSColor(srgbRed: 0.06, green: 0.72, blue: 0.52, alpha: 1.0)
                ]
        }

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.55)
        }
        surfaceVeilLayer.backgroundColor = veilColor
        glowLayer.colors = primaryColors
        secondaryGlowLayer.colors = secondaryColors
        for tile in surgeTiles {
            let tint = Self.sampleGradient(stops: tileStops, at: tile.colorMix)
            let rimTint = dark ? (tint.blended(withFraction: 0.18, of: .white) ?? tint) : tint
            tile.layer.backgroundColor = tint.withAlphaComponent(tileFillAlpha).cgColor
            tile.layer.borderColor = rimTint.withAlphaComponent(tileBorderAlpha).cgColor
        }
        topHighlightLayer.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.12 : 0.65).cgColor
        CATransaction.commit()
    }

    private static func sampleGradient(stops: [NSColor], at progress: CGFloat) -> NSColor {
        guard stops.count >= 2 else { return stops.first ?? .white }
        let clamped = min(1.0, max(0.0, progress))
        let scaled = clamped * CGFloat(stops.count - 1)
        let index = min(stops.count - 2, Int(floor(scaled)))
        let fraction = scaled - CGFloat(index)
        return stops[index].blended(withFraction: fraction, of: stops[index + 1]) ?? stops[index]
    }
}

// MARK: - Non-Interactive Static Label

final class WelcomeStaticLabel: NSTextField {
    convenience init(staticText: String = "", wrapping: Bool = false) {
        if wrapping {
            self.init(wrappingLabelWithString: staticText)
        } else {
            self.init(labelWithString: staticText)
        }
        isEditable = false
        isSelectable = false
        allowsEditingTextAttributes = false
        refusesFirstResponder = true
        isBezeled = false
        drawsBackground = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Feature Highlight Row (Bare Outline SF Symbol)

final class WelcomeFeatureRowView: NSView {
    private let symbolNames: [String]
    private let iconView = NSImageView()
    private let titleLabel = WelcomeStaticLabel(staticText: "")
    private let descriptionLabel = WelcomeStaticLabel(staticText: "", wrapping: true)
    private var iconWidthConstraint: NSLayoutConstraint?
    private var iconHeightConstraint: NSLayoutConstraint?
    private var titleLeadingConstraint: NSLayoutConstraint?

    /// Exposed for tests verifying legacy macOS (< 11.0) collapses the icon cleanly.
    var isShowingIcon: Bool {
        !iconView.isHidden && iconView.image != nil
    }

    init(symbols: [String], title: String, description: String) {
        self.symbolNames = symbols
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.allowsEditingTextAttributes = false
        titleLabel.refusesFirstResponder = true
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.lineBreakMode = .byWordWrapping
        descriptionLabel.isEditable = false
        descriptionLabel.isSelectable = false
        descriptionLabel.allowsEditingTextAttributes = false
        descriptionLabel.refusesFirstResponder = true
        descriptionLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        descriptionLabel.setContentHuggingPriority(.required, for: .vertical)
        setDescriptionText(description)

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(descriptionLabel)

        let iconWidth = iconView.widthAnchor.constraint(equalToConstant: 30)
        let iconHeight = iconView.heightAnchor.constraint(equalToConstant: 30)
        let titleLeading = titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 15)
        iconWidthConstraint = iconWidth
        iconHeightConstraint = iconHeight
        titleLeadingConstraint = titleLeading

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidth,
            iconHeight,
            iconView.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            bottomAnchor.constraint(greaterThanOrEqualTo: iconView.bottomAnchor),

            titleLeading,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            titleLabel.topAnchor.constraint(equalTo: topAnchor),

            descriptionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            descriptionLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            descriptionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            descriptionLabel.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        renderSymbol()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        renderSymbol()
    }

    private func renderSymbol() {
        let tint = WelcomeAppearance.accentColor(in: self)
        if WelcomeCapabilities.current.supports(macOS: 11, 0), #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
            for name in symbolNames {
                if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config) {
                    symbol.isTemplate = true
                    iconView.image = symbol
                    iconView.contentTintColor = tint
                    setIconVisible(true)
                    return
                }
            }
        }
        // On macOS 10.13–10.15 where SF Symbols are unavailable, omit the icon cleanly
        // instead of repeating an unrelated placeholder glyph on every row.
        iconView.image = nil
        if #available(macOS 10.14, *) {
            iconView.contentTintColor = nil
        }
        setIconVisible(false)
    }

    private func setIconVisible(_ visible: Bool) {
        iconView.isHidden = !visible
        iconWidthConstraint?.constant = visible ? 30 : 0
        iconHeightConstraint?.constant = visible ? 30 : 0
        titleLeadingConstraint?.constant = visible ? 15 : 0
    }

    private func setDescriptionText(_ text: String) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.0
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ]
        descriptionLabel.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
    }
}

// MARK: - Prominent Apple-Style Primary CTA Button

final class WelcomeActionButton: NSButton {
    static let defaultSize = NSSize(width: 268, height: 40)

    private let gradientLayer = CAGradientLayer()
    private let hoverOverlayLayer = CALayer()
    private let innerStrokeLayer = CALayer()
    private let sheenContainerLayer = CALayer()
    private let sheenLayer = CAGradientLayer()
    private let labelField = WelcomeStaticLabel(staticText: "")
    private var displayTitle = ""
    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    override var title: String {
        get { displayTitle }
        set {
            displayTitle = newValue
            labelField.stringValue = newValue
            setAccessibilityTitle(newValue)
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        let textWidth = ceil(labelField.intrinsicContentSize.width)
        return NSSize(width: max(Self.defaultSize.width, textWidth + 56), height: Self.defaultSize.height)
    }

    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        self.target = target
        self.action = action
        super.title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        keyEquivalent = "\r"
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)

        sheenContainerLayer.masksToBounds = true
        sheenLayer.colors = [
            NSColor.white.withAlphaComponent(0.0).cgColor,
            NSColor.white.withAlphaComponent(0.32).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ]
        sheenLayer.locations = [0.0, 0.5, 1.0]
        sheenLayer.startPoint = CGPoint(x: 0.0, y: 0.35)
        sheenLayer.endPoint = CGPoint(x: 1.0, y: 0.65)
        sheenLayer.opacity = 0
        sheenContainerLayer.addSublayer(sheenLayer)

        layer?.addSublayer(gradientLayer)
        layer?.addSublayer(hoverOverlayLayer)
        layer?.addSublayer(sheenContainerLayer)
        layer?.addSublayer(innerStrokeLayer)

        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.font = .systemFont(ofSize: 14.5, weight: .semibold)
        labelField.textColor = .white
        labelField.alignment = .center
        labelField.lineBreakMode = .byTruncatingTail
        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.isBezeled = false
        labelField.drawsBackground = false
        addSubview(labelField)
        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        self.title = title
        refreshAppearance(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var wantsUpdateLayer: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // Rendered entirely by sublayers and labelField for crisp Core Animation states.
    }

    override func updateLayer() {
        super.updateLayer()
        refreshAppearance(animated: false)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        hoverOverlayLayer.frame = bounds
        sheenContainerLayer.frame = bounds
        innerStrokeLayer.frame = bounds
        sheenLayer.frame = CGRect(x: -bounds.width * 0.6, y: 0, width: bounds.width * 0.55, height: bounds.height)

        for targetLayer in [layer, gradientLayer, hoverOverlayLayer, sheenContainerLayer, innerStrokeLayer] {
            WelcomeAppearance.applyContinuousCorners(to: targetLayer, radius: 9.5)
        }
        gradientLayer.masksToBounds = true
        hoverOverlayLayer.masksToBounds = true
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        refreshAppearance(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
        setPressedScale(false)
        refreshAppearance(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        setPressedScale(true)
        refreshAppearance(animated: true)
        super.mouseDown(with: event)
        isPressed = false
        setPressedScale(false)
        refreshAppearance(animated: true)
    }

    func playSheenSweep(delay: CFTimeInterval = 0) {
        guard !WelcomeCapabilities.current.shouldReduceMotion, bounds.width > 0 else { return }
        sheenLayer.removeAllAnimations()
        let start = CACurrentMediaTime() + delay / max(WelcomeMotion.previewSlowFactor, 0.05)

        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -bounds.width * 0.45
        move.toValue = bounds.width * 1.45
        move.duration = 1.35
        move.beginTime = start
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
        move.speed = WelcomeMotion.speedMultiplier

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.18, 0.72, 1.0]
        fade.duration = 1.35
        fade.beginTime = start
        fade.speed = WelcomeMotion.speedMultiplier

        sheenLayer.add(move, forKey: "welcome.sheenMove")
        sheenLayer.add(fade, forKey: "welcome.sheenOpacity")
    }

    func animateStateTransition() {
        guard !WelcomeCapabilities.current.shouldReduceMotion else { return }
        if let layer {
            let bounce = WelcomeMotion.spring(keyPath: "transform", mass: 0.75, stiffness: 300, damping: 18)
            bounce.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.96, dy: 0, in: bounds))
            bounce.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            layer.add(bounce, forKey: "welcome.buttonStatePop")
        }
        playSheenSweep(delay: 0.08)
    }

    private func setPressedScale(_ pressed: Bool) {
        guard !WelcomeCapabilities.current.shouldReduceMotion, let layer else { return }
        let targetTransform = pressed
            ? WelcomeMotion.centeredTransform(scale: 0.975, dy: 0, in: bounds)
            : CATransform3DIdentity
        let spring = WelcomeMotion.spring(keyPath: "transform", mass: 0.6, stiffness: 420, damping: 26)
        spring.fromValue = layer.presentation()?.value(forKey: "transform") ?? NSValue(caTransform3D: layer.transform)
        spring.toValue = NSValue(caTransform3D: targetTransform)
        layer.transform = targetTransform
        layer.add(spring, forKey: "welcome.buttonPress")
    }

    private func refreshAppearance(animated: Bool) {
        let dark = WelcomeAppearance.isDark(in: self)
        let accent = WelcomeAppearance.accentColor(in: self)
        let topAccent = accent.blended(withFraction: dark ? 0.14 : 0.12, of: .white) ?? accent
        let bottomAccent = accent.blended(withFraction: dark ? 0.10 : 0.08, of: .black) ?? accent

        let overlayColor: CGColor
        if isPressed {
            overlayColor = NSColor.black.withAlphaComponent(0.14).cgColor
        } else if isHovered {
            overlayColor = NSColor.white.withAlphaComponent(0.09).cgColor
        } else {
            overlayColor = NSColor.clear.cgColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated { CATransaction.setAnimationDuration(0.14) }
        gradientLayer.colors = [topAccent.cgColor, bottomAccent.cgColor]
        hoverOverlayLayer.backgroundColor = overlayColor
        innerStrokeLayer.borderWidth = 0.75
        innerStrokeLayer.borderColor = NSColor.white.withAlphaComponent(dark ? 0.24 : 0.30).cgColor
        layer?.shadowColor = accent.cgColor
        layer?.shadowOpacity = isHovered ? (dark ? 0.40 : 0.32) : (dark ? 0.26 : 0.20)
        layer?.shadowRadius = isHovered ? 11 : 8
        layer?.shadowOffset = CGSize(width: 0, height: -2.5)
        CATransaction.commit()
    }
}

// MARK: - Footer Live Permission Status Strip

private final class WelcomeLinkButton: NSButton {
    override func resetCursorRects() {
        discardCursorRects()
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }
}

final class WelcomeFooterStatusView: NSView {
    enum State: Equatable {
        case required
        case waiting
        case resetting
        case authorized
    }

    var onResetPermission: (() -> Void)?

    private var currentState: State = .required
    private let indicatorDot = NSView()
    private let glyphView = NSImageView()
    private let label = WelcomeStaticLabel(staticText: "")
    private let hintLabel = WelcomeStaticLabel(staticText: "", wrapping: true)
    private let resetButton = WelcomeLinkButton(title: "", target: nil, action: nil)
    private let statusStack = NSStackView()
    private var dynamicConstraints: [NSLayoutConstraint] = []

    #if DEBUG
    var statusTextForTests: String { label.stringValue }
    var hintTextForTests: String? { hintLabel.superview != nil && !hintLabel.isHidden ? hintLabel.stringValue : nil }
    var resetButtonForTests: NSButton { resetButton }
    #endif

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        indicatorDot.wantsLayer = true
        indicatorDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            indicatorDot.widthAnchor.constraint(equalToConstant: 6),
            indicatorDot.heightAnchor.constraint(equalToConstant: 6)
        ])

        glyphView.translatesAutoresizingMaskIntoConstraints = false
        glyphView.imageScaling = .scaleProportionallyDown
        NSLayoutConstraint.activate([
            glyphView.widthAnchor.constraint(equalToConstant: 13),
            glyphView.heightAnchor.constraint(equalToConstant: 13)
        ])

        label.translatesAutoresizingMaskIntoConstraints = false
        label.alignment = .center
        label.font = .systemFont(ofSize: 11.5, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.isEditable = false
        label.isSelectable = false
        label.allowsEditingTextAttributes = false
        label.refusesFirstResponder = true

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.alignment = .center
        hintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byWordWrapping
        hintLabel.maximumNumberOfLines = 0
        hintLabel.isEditable = false
        hintLabel.isSelectable = false
        hintLabel.allowsEditingTextAttributes = false
        hintLabel.refusesFirstResponder = true
        hintLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        hintLabel.setContentHuggingPriority(.required, for: .vertical)

        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.isBordered = false
        resetButton.bezelStyle = .inline
        resetButton.setButtonType(.momentaryChange)
        resetButton.alignment = .center
        resetButton.target = self
        resetButton.action = #selector(handleResetClick)
        resetButton.setContentCompressionResistancePriority(.required, for: .vertical)
        resetButton.setContentHuggingPriority(.required, for: .vertical)
        resetButton.isHidden = true
        resetButton.isEnabled = false

        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = 6
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusStack.addArrangedSubview(indicatorDot)
        statusStack.addArrangedSubview(glyphView)
        statusStack.addArrangedSubview(label)

        addSubview(statusStack)

        NSLayoutConstraint.activate([
            statusStack.topAnchor.constraint(equalTo: topAnchor),
            statusStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            statusStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 18)
        ])
        rebuildAccessoryConstraints(showHint: false, showReset: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        renderColors()
    }

    @objc private func handleResetClick() {
        onResetPermission?()
    }

    func applyState(_ state: State, animated: Bool = false) {
        let changed = currentState != state
        currentState = state
        let usesOverride = WelcomeCapabilities.current.usesSystemProtectionOverride
        let showHint: Bool
        let showReset: Bool
        switch state {
        case .required:
            indicatorDot.isHidden = true
            glyphView.isHidden = false
            label.stringValue = usesOverride
                ? NSLocalizedString("System & App Protection Override permission required", comment: "Welcome permission footer hint on macOS 27.3+")
                : NSLocalizedString("Accessibility permission required", comment: "Welcome permission footer hint")
            label.font = .systemFont(ofSize: 11.5, weight: .regular)
            showHint = usesOverride
            showReset = false
        case .waiting:
            indicatorDot.isHidden = false
            glyphView.isHidden = true
            label.stringValue = usesOverride
                ? NSLocalizedString("Waiting for System & App Protection Override permission…", comment: "Welcome waiting footer status on macOS 27.3+")
                : NSLocalizedString("Waiting for Accessibility permission…", comment: "Welcome waiting footer status")
            label.font = .systemFont(ofSize: 11.5, weight: .regular)
            showHint = usesOverride
            showReset = true
        case .resetting:
            indicatorDot.isHidden = false
            glyphView.isHidden = true
            label.stringValue = NSLocalizedString("Resetting permission record…", comment: "Welcome status while resetting stale macOS TCC record")
            label.font = .systemFont(ofSize: 11.5, weight: .regular)
            showHint = usesOverride
            showReset = false
        case .authorized:
            indicatorDot.isHidden = true
            glyphView.isHidden = false
            label.stringValue = NSLocalizedString("Authorized", comment: "")
            label.font = .systemFont(ofSize: 12, weight: .medium)
            showHint = false
            showReset = false
        }
        rebuildAccessoryConstraints(showHint: showHint, showReset: showReset)
        renderColors()
        updatePulse()

        if animated && changed, !WelcomeCapabilities.current.shouldReduceMotion, let layer {
            let pop = WelcomeMotion.spring(keyPath: "transform", mass: 0.7, stiffness: 320, damping: 18)
            pop.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.90, dy: 0, in: bounds))
            pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            layer.add(pop, forKey: "welcome.footerPop")
        }
    }

    private func rebuildAccessoryConstraints(showHint: Bool, showReset: Bool) {
        NSLayoutConstraint.deactivate(dynamicConstraints)
        dynamicConstraints.removeAll()

        var bottomAnchorCursor: NSLayoutYAxisAnchor = statusStack.bottomAnchor

        if showHint {
            if hintLabel.superview == nil {
                addSubview(hintLabel)
            }
            hintLabel.isHidden = false
            let text = NSLocalizedString(
                "Choose “Override System Protections” when prompted so Mos works across all apps.",
                comment: "Welcome macOS 27.3+ override dialog guidance"
            )
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 1.5
            paragraph.lineBreakMode = .byWordWrapping
            hintLabel.attributedStringValue = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: paragraph
                ]
            )
            dynamicConstraints.append(contentsOf: [
                hintLabel.topAnchor.constraint(equalTo: bottomAnchorCursor, constant: 4),
                hintLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
                hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor)
            ])
            bottomAnchorCursor = hintLabel.bottomAnchor
        } else {
            hintLabel.removeFromSuperview()
            hintLabel.stringValue = ""
        }

        if showReset {
            if resetButton.superview == nil {
                addSubview(resetButton)
            }
            resetButton.isHidden = false
            resetButton.isEnabled = true
            dynamicConstraints.append(contentsOf: [
                resetButton.topAnchor.constraint(equalTo: bottomAnchorCursor, constant: 4),
                resetButton.centerXAnchor.constraint(equalTo: centerXAnchor),
                resetButton.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
                resetButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                resetButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 18)
            ])
            bottomAnchorCursor = resetButton.bottomAnchor
        } else {
            resetButton.isHidden = true
            resetButton.isEnabled = false
            resetButton.removeFromSuperview()
        }

        dynamicConstraints.append(bottomAnchorCursor.constraint(equalTo: bottomAnchor))
        NSLayoutConstraint.activate(dynamicConstraints)
    }

    private func updateResetButtonTitle() {
        let title = NSLocalizedString(
            "Already enabled? Reset permission record",
            comment: "Welcome waiting recovery button to reset stale macOS TCC record"
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let linkColor = WelcomeAppearance.electricBlue(dark: WelcomeAppearance.isDark(in: self))
        resetButton.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: linkColor,
                .paragraphStyle: paragraph
            ]
        )
    }

    func updatePulse() {
        indicatorDot.layer?.removeAnimation(forKey: "welcome.footerPulse")
        guard (currentState == .waiting || currentState == .resetting), !WelcomeCapabilities.current.shouldReduceMotion else {
            indicatorDot.layer?.opacity = 1
            return
        }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.25
        pulse.duration = 0.75
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        indicatorDot.layer?.add(pulse, forKey: "welcome.footerPulse")
    }

    func stopAnimations() {
        indicatorDot.layer?.removeAllAnimations()
    }

    private func renderColors() {
        let dark = WelcomeAppearance.isDark(in: self)
        let supportsTint = WelcomeCapabilities.current.supports(macOS: 10, 14)
        updateResetButtonTitle()
        switch currentState {
        case .required:
            let tint = NSColor.secondaryLabelColor
            label.textColor = .secondaryLabelColor
            glyphView.image = makeSymbol("lock.shield", color: tint)
            if #available(macOS 10.14, *) {
                glyphView.contentTintColor = supportsTint ? tint : nil
            }
        case .waiting, .resetting:
            let amber = dark
                ? NSColor(srgbRed: 1.0, green: 0.68, blue: 0.24, alpha: 1.0)
                : NSColor(srgbRed: 0.84, green: 0.45, blue: 0.0, alpha: 1.0)
            indicatorDot.layer?.cornerRadius = 3
            indicatorDot.layer?.backgroundColor = amber.cgColor
            label.textColor = .secondaryLabelColor
        case .authorized:
            let emerald = WelcomeAppearance.emeraldGreen(dark: dark)
            label.textColor = emerald
            glyphView.image = makeSymbol("checkmark.circle", color: emerald)
            if #available(macOS 10.14, *) {
                glyphView.contentTintColor = supportsTint ? emerald : nil
            }
        }
    }

    private func makeSymbol(_ name: String, color: NSColor) -> NSImage? {
        if WelcomeCapabilities.current.supports(macOS: 11, 0), #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                image.isTemplate = true
                return image
            }
        }
        let fallback = NSImage(named: name == "checkmark.circle" ? NSImage.statusAvailableName : NSImage.lockLockedTemplateName)
        fallback?.isTemplate = true
        return fallback
    }
}
