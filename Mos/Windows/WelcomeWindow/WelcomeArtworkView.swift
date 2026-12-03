import AppKit
import QuartzCore

final class WelcomeArtworkView: NSView {
    static let stageSize = NSSize(width: 224, height: 154)
    static let iconSize: CGFloat = 144

    private let pulseRingLayer = CAShapeLayer()
    private let iconShadowLayer = CALayer()
    private let sheenContainerLayer = CALayer()
    private let sheenLayer = CAGradientLayer()
    private let vectorHostLayer = CALayer()

    private var squircleLayer: CAGradientLayer?
    private var blueprintGridLayer: CALayer?
    private var blueprintAxesLayer: CAShapeLayer?
    private var blueprintBoundsLayer: CAShapeLayer?
    private var blueprintGuidesLayer: CAShapeLayer?
    private var blueLayers: [CAShapeLayer] = []
    private var purpleLayers: [CAShapeLayer] = []
    private var dotContainerLayer: CALayer?
    private var dotDepthLayer: CAShapeLayer?
    private var wireframeLayer: CALayer?
    private var wireBlueLayer: CAShapeLayer?
    private var wirePurpleLayer: CAShapeLayer?
    private var wireDotLayer: CAShapeLayer?

    private var reduceMotion: Bool
    private var hasPlayedBirth = false
    private var stopped = false
    private var backingScaleMultiplier: CGFloat = 1.0

    var onReplayRequested: ((_ slowMotion: Bool) -> Void)?

    init(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        super.init(frame: NSRect(origin: .zero, size: Self.stageSize))
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)

        // Celebratory emerald halo ring behind the icon (hidden until authorization succeeds).
        pulseRingLayer.fillColor = nil
        pulseRingLayer.lineWidth = 2.5
        pulseRingLayer.opacity = 0
        layer?.addSublayer(pulseRingLayer)

        // Single explicit-path elevation shadow beneath the vector squircle card.
        layer?.addSublayer(iconShadowLayer)

        // Permanent Core Animation vector icon layer (stays visible through intro and at rest
        // so there is never a handoff jump to a mismatched raster icon).
        vectorHostLayer.masksToBounds = false
        layer?.addSublayer(vectorHostLayer)

        // Diagonal Liquid-Glass specular sheen masked to the icon squircle silhouette.
        sheenContainerLayer.masksToBounds = true
        sheenLayer.colors = [
            NSColor.white.withAlphaComponent(0.0).cgColor,
            NSColor.white.withAlphaComponent(0.34).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ]
        sheenLayer.locations = [0.0, 0.5, 1.0]
        sheenLayer.startPoint = CGPoint(x: 0.0, y: 0.25)
        sheenLayer.endPoint = CGPoint(x: 1.0, y: 0.75)
        sheenLayer.opacity = 0
        sheenContainerLayer.addSublayer(sheenLayer)
        layer?.addSublayer(sheenContainerLayer)

        buildVectorLogoLayers()
        updateVectorBackingScale(multiplier: 1.0)
        applyIconShadow()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    deinit {
        stop()
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateVectorBackingScale(multiplier: backingScaleMultiplier)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateVectorBackingScale(multiplier: backingScaleMultiplier)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if vectorHostLayer.frame.contains(point) {
            onReplayRequested?(event.modifierFlags.contains(.shift))
            return
        }
        super.rightMouseDown(with: event)
    }

    override func updateLayer() {
        super.updateLayer()
        applyIconShadow()
    }

    override func layout() {
        super.layout()
        let iconRect = CGRect(
            x: round((bounds.width - Self.iconSize) * 0.5),
            y: round((bounds.height - Self.iconSize) * 0.5),
            width: Self.iconSize,
            height: Self.iconSize
        )
        let s = Self.iconSize / 512.0
        let squircleRectInIcon = CGRect(x: 68 * s, y: (512 - 439) * s, width: 375 * s, height: 374 * s)
        let squircleRect = squircleRectInIcon.offsetBy(dx: iconRect.minX, dy: iconRect.minY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        vectorHostLayer.frame = iconRect

        iconShadowLayer.frame = bounds
        iconShadowLayer.shadowPath = CGPath(
            roundedRect: squircleRect,
            cornerWidth: 85 * s,
            cornerHeight: 85 * s,
            transform: nil
        )

        sheenContainerLayer.frame = squircleRect
        WelcomeAppearance.applyContinuousCorners(to: sheenContainerLayer, radius: 85 * s)
        sheenLayer.frame = CGRect(
            x: -squircleRect.width * 0.85,
            y: -squircleRect.height * 0.2,
            width: squircleRect.width * 0.65,
            height: squircleRect.height * 1.4
        )

        let ringRect = squircleRect.insetBy(dx: -4, dy: -4)
        pulseRingLayer.frame = bounds
        pulseRingLayer.path = CGPath(
            roundedRect: ringRect,
            cornerWidth: 85 * s + 4,
            cornerHeight: 85 * s + 4,
            transform: nil
        )
        CATransaction.commit()
    }

    func setReducedMotion(_ value: Bool) {
        guard reduceMotion != value else { return }
        reduceMotion = value
        if value {
            updateVectorBackingScale(multiplier: 1.0)
            snapToSettledIcon()
        }
    }

    func updatePlayback() {
        guard !stopped, let window, window.isVisible, !window.isMiniaturized else { return }
        if reduceMotion {
            snapToSettledIcon()
        }
    }

    /// Two-act hero intro:
    /// Act 1: The full-window obsidian canvas holds briefly, then contracts into the icon's
    ///        squircle card while the neon emblem draws itself dead-center in the window.
    /// Act 2: Glides smoothly up into the resting 96pt header slot with a zero-overshoot S-curve,
    ///        remaining on the same vector layers with zero raster handoff.
    func playHeroEntrance(
        fromCenterOffsetY dy: CGFloat,
        heroScale: CGFloat = 1.95,
        introDelay: CFTimeInterval = 0.25,
        flightDelay: CFTimeInterval = 2.88,
        flightDuration: CFTimeInterval = 1.06,
        stageBounds: CGRect? = nil,
        force: Bool = false
    ) {
        guard !stopped, (force || !hasPlayedBirth) else { return }
        if reduceMotion {
            hasPlayedBirth = true
            snapToSettledIcon()
            return
        }
        if force {
            snapToSettledIcon()
            sheenLayer.removeAllAnimations()
            pulseRingLayer.removeAllAnimations()
        }
        hasPlayedBirth = true
        layoutSubtreeIfNeeded()
        updateVectorBackingScale(multiplier: heroScale)
        playVectorBirthAnimation(
            fromCenterOffsetY: dy,
            heroScale: heroScale,
            introDelay: introDelay,
            flightDelay: flightDelay,
            flightDuration: flightDuration,
            stageBounds: stageBounds
        )
    }

    func triggerSuccessPulse() {
        guard !stopped, !reduceMotion else { return }
        snapToSettledIcon()

        let speed = WelcomeMotion.speedMultiplier
        let dark = WelcomeAppearance.isDark(in: self)
        let emerald = WelcomeAppearance.emeraldGreen(dark: dark)

        // 1. Gentle centered spring pop on the vector icon.
        let pop = WelcomeMotion.spring(keyPath: "transform", mass: 0.9, stiffness: 210, damping: 16)
        pop.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 1.07, dy: 0, for: vectorHostLayer))
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        vectorHostLayer.add(pop, forKey: "welcome.iconSuccessPop")

        // 2. Expanding emerald squircle halo ring behind the icon.
        pulseRingLayer.removeAllAnimations()
        pulseRingLayer.strokeColor = emerald.withAlphaComponent(dark ? 0.85 : 0.72).cgColor
        pulseRingLayer.shadowColor = emerald.cgColor
        pulseRingLayer.shadowOpacity = 0.85
        pulseRingLayer.shadowRadius = 8
        pulseRingLayer.shadowOffset = .zero

        let ringScale = CABasicAnimation(keyPath: "transform")
        ringScale.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.96, dy: 0, for: pulseRingLayer))
        ringScale.toValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 1.32, dy: 0, for: pulseRingLayer))
        ringScale.duration = 1.15
        ringScale.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
        ringScale.speed = speed

        let ringFade = CAKeyframeAnimation(keyPath: "opacity")
        ringFade.values = [0.0, 0.78, 0.0]
        ringFade.keyTimes = [0.0, 0.18, 1.0]
        ringFade.duration = 1.15
        ringFade.speed = speed

        pulseRingLayer.add(ringScale, forKey: "welcome.pulseScale")
        pulseRingLayer.add(ringFade, forKey: "welcome.pulseOpacity")

        // 3. Celebratory emerald-tinted Liquid-Glass specular sweep across the icon.
        playSheenSweep(delay: 0.06, duration: 1.05, tint: emerald.blended(withFraction: 0.55, of: .white) ?? .white)
    }

    func stop() {
        stopped = true
        layer?.removeAllAnimations()
        iconShadowLayer.removeAllAnimations()
        removeAnimationsRecursively(from: vectorHostLayer)
        sheenLayer.removeAllAnimations()
        pulseRingLayer.removeAllAnimations()
    }

    /// Maps a rectangle in the welcome stage's coordinate space into `vectorHostLayer`'s
    /// local coordinates under the Act 1 centered hero transform (`heroScale`, `dy`).
    static func vectorRect(
        forStageRect stageRect: CGRect,
        artworkFrame: CGRect,
        vectorHostOrigin: CGPoint,
        centerOffsetY dy: CGFloat,
        heroScale: CGFloat
    ) -> CGRect {
        let safeScale = max(heroScale, 0.01)
        let rootPivotInStage = CGPoint(x: artworkFrame.midX, y: artworkFrame.midY + dy)
        let rootPivotInVector = CGPoint(
            x: artworkFrame.width * 0.5 - vectorHostOrigin.x,
            y: artworkFrame.height * 0.5 - vectorHostOrigin.y
        )
        return CGRect(
            x: rootPivotInVector.x + (stageRect.minX - rootPivotInStage.x) / safeScale,
            y: rootPivotInVector.y + (stageRect.minY - rootPivotInStage.y) / safeScale,
            width: stageRect.width / safeScale,
            height: stageRect.height / safeScale
        )
    }

    /// Exposed for regression tests verifying the permanent vector icon stays visible.
    var isVectorArtworkVisible: Bool {
        !vectorHostLayer.isHidden && vectorHostLayer.opacity > 0.5
    }

    // MARK: - Pure Core Animation Vector Logo Construction (Measured from AppIcon)

    private func buildVectorLogoLayers() {
        let size = Self.iconSize
        let s = size / 512.0
        let rootBounds = CGRect(origin: .zero, size: CGSize(width: size, height: size))

        // 1. Dark obsidian continuous squircle card matching Base-512.png exact bounds.
        let sqRect = CGRect(x: 68 * s, y: (512 - 439) * s, width: 375 * s, height: 374 * s)
        let squircle = CAGradientLayer()
        squircle.frame = sqRect
        WelcomeAppearance.applyContinuousCorners(to: squircle, radius: 85 * s)
        squircle.colors = [
            NSColor(srgbRed: 0.08, green: 0.09, blue: 0.16, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.04, green: 0.04, blue: 0.09, alpha: 1.0).cgColor
        ]
        squircle.startPoint = CGPoint(x: 0.5, y: 1.0)
        squircle.endPoint = CGPoint(x: 0.5, y: 0.0)
        squircle.borderWidth = max(0.5, 2.0 * s)
        squircle.borderColor = NSColor(srgbRed: 0.32, green: 0.36, blue: 0.52, alpha: 0.26).cgColor
        vectorHostLayer.addSublayer(squircle)
        squircleLayer = squircle

        // 1b. Architectural icon drafting grid & keylines (invisible at rest; sketches in during intro
        // then fades away to reveal only the core icon wireframe).
        let blueprintHost = CALayer()
        blueprintHost.frame = rootBounds
        blueprintHost.opacity = 0

        let axesPath = CGMutablePath()
        // Center horizontal & vertical axes
        axesPath.move(to: CGPoint(x: 84 * s, y: 260 * s))
        axesPath.addLine(to: CGPoint(x: 427 * s, y: 260 * s))
        axesPath.move(to: CGPoint(x: 255.5 * s, y: 89 * s))
        axesPath.addLine(to: CGPoint(x: 255.5 * s, y: 431 * s))
        // 45-degree diagonal construction lines
        axesPath.move(to: CGPoint(x: 116 * s, y: 120 * s))
        axesPath.addLine(to: CGPoint(x: 395 * s, y: 400 * s))
        axesPath.move(to: CGPoint(x: 116 * s, y: 400 * s))
        axesPath.addLine(to: CGPoint(x: 395 * s, y: 120 * s))

        let axesLayer = CAShapeLayer()
        axesLayer.frame = rootBounds
        axesLayer.path = axesPath
        axesLayer.fillColor = nil
        axesLayer.strokeColor = NSColor(srgbRed: 0.58, green: 0.77, blue: 1.0, alpha: 0.28).cgColor
        axesLayer.lineWidth = 1.85 * s
        axesLayer.lineDashPattern = [NSNumber(value: Double(10.5 * s)), NSNumber(value: Double(9.5 * s))]
        blueprintHost.addSublayer(axesLayer)
        blueprintAxesLayer = axesLayer

        let boundsPath = CGMutablePath()
        // Outer & inner tangent guide ellipses for the blue arc and purple torus
        boundsPath.addPath(Self.ellipseArcPath(size: size, cx: 256, cyTop: 243, rx: 140, ry: 127, startDegTop: 270, sweepDegClockwiseTop: 360))
        boundsPath.addPath(Self.ellipseArcPath(size: size, cx: 256, cyTop: 243, rx: 104, ry: 91, startDegTop: 270, sweepDegClockwiseTop: 360))
        boundsPath.addPath(Self.ellipseArcPath(size: size, cx: 255, cyTop: 241, rx: 74, ry: 66, startDegTop: 270, sweepDegClockwiseTop: 360))
        boundsPath.addPath(Self.ellipseArcPath(size: size, cx: 255, cyTop: 241, rx: 42, ry: 34, startDegTop: 270, sweepDegClockwiseTop: 360))

        let boundsLayer = CAShapeLayer()
        boundsLayer.frame = rootBounds
        boundsLayer.path = boundsPath
        boundsLayer.fillColor = nil
        boundsLayer.strokeColor = NSColor(srgbRed: 0.58, green: 0.77, blue: 1.0, alpha: 0.20).cgColor
        boundsLayer.lineWidth = 1.8 * s
        boundsLayer.lineDashPattern = [NSNumber(value: Double(7.5 * s)), NSNumber(value: Double(8.5 * s))]
        blueprintHost.addSublayer(boundsLayer)
        blueprintBoundsLayer = boundsLayer

        let guidesPath = CGMutablePath()
        // Complete 360-degree outer centerline ellipse (trimmed to 299° when guides fade away)
        guidesPath.addPath(Self.ellipseArcPath(size: size, cx: 256, cyTop: 243, rx: 122, ry: 109, startDegTop: 163, sweepDegClockwiseTop: 360))
        // Mint puck placement crosshair
        let dotCenterY = (512 - 347) * s
        guidesPath.move(to: CGPoint(x: (164 - 30) * s, y: dotCenterY))
        guidesPath.addLine(to: CGPoint(x: (164 + 30) * s, y: dotCenterY))
        guidesPath.move(to: CGPoint(x: 164 * s, y: dotCenterY - 28 * s))
        guidesPath.addLine(to: CGPoint(x: 164 * s, y: dotCenterY + 28 * s))

        let guidesLayer = CAShapeLayer()
        guidesLayer.frame = rootBounds
        guidesLayer.path = guidesPath
        guidesLayer.fillColor = nil
        guidesLayer.strokeColor = NSColor(srgbRed: 0.66, green: 0.84, blue: 1.0, alpha: 0.36).cgColor
        guidesLayer.lineWidth = 2.0 * s
        blueprintHost.addSublayer(guidesLayer)
        blueprintGuidesLayer = guidesLayer

        vectorHostLayer.addSublayer(blueprintHost)
        blueprintGridLayer = blueprintHost

        // 2. Outer 299-degree Electric Blue 3D neon arc (extruded depth + luminous rim + electric core).
        let blueTopPath = Self.ellipseArcPath(size: size, cx: 256, cyTop: 243, rx: 122, ry: 109, startDegTop: 163, sweepDegClockwiseTop: 299)
        let blueDepthPath = Self.ellipseArcPath(size: size, cx: 256, cyTop: 263, rx: 122, ry: 109, startDegTop: 163, sweepDegClockwiseTop: 299)

        let blueDepth = makeStrokeLayer(
            frame: rootBounds,
            path: blueDepthPath,
            color: NSColor(srgbRed: 0.16, green: 0.36, blue: 0.92, alpha: 0.92),
            lineWidth: 36 * s,
            glowColor: NSColor(srgbRed: 0.14, green: 0.54, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.85,
            glowRadius: 24 * s
        )
        let blueRim = makeStrokeLayer(
            frame: rootBounds,
            path: blueTopPath,
            color: NSColor(srgbRed: 0.45, green: 0.86, blue: 1.0, alpha: 0.95),
            lineWidth: 36 * s,
            glowColor: NSColor(srgbRed: 0.20, green: 0.72, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.80,
            glowRadius: 14 * s
        )
        let blueCore = makeStrokeLayer(
            frame: rootBounds,
            path: blueTopPath,
            color: NSColor(srgbRed: 0.22, green: 0.50, blue: 0.94, alpha: 1.0),
            lineWidth: 26 * s
        )
        blueLayers = [blueDepth, blueRim, blueCore]
        blueLayers.forEach(vectorHostLayer.addSublayer)

        // 3. Inner Orchid Purple 3D torus ring (split into two 180-degree arcs so full 360° never collapses).
        let purpleTopPath = Self.ellipseArcPath(size: size, cx: 255, cyTop: 241, rx: 58, ry: 50, startDegTop: 270, sweepDegClockwiseTop: 360)
        let purpleDepthPath = Self.ellipseArcPath(size: size, cx: 255, cyTop: 263, rx: 58, ry: 50, startDegTop: 270, sweepDegClockwiseTop: 360)

        let purpleDepth = makeStrokeLayer(
            frame: rootBounds,
            path: purpleDepthPath,
            color: NSColor(srgbRed: 0.50, green: 0.18, blue: 0.90, alpha: 0.94),
            lineWidth: 32 * s,
            glowColor: NSColor(srgbRed: 0.78, green: 0.26, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.85,
            glowRadius: 20 * s
        )
        let purpleRim = makeStrokeLayer(
            frame: rootBounds,
            path: purpleTopPath,
            color: NSColor(srgbRed: 0.94, green: 0.62, blue: 0.98, alpha: 0.96),
            lineWidth: 32 * s,
            glowColor: NSColor(srgbRed: 0.85, green: 0.35, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.72,
            glowRadius: 12 * s
        )
        let purpleCore = makeStrokeLayer(
            frame: rootBounds,
            path: purpleTopPath,
            color: NSColor(srgbRed: 0.72, green: 0.25, blue: 0.93, alpha: 1.0),
            lineWidth: 22 * s
        )
        purpleLayers = [purpleDepth, purpleRim, purpleCore]
        purpleLayers.forEach(vectorHostLayer.addSublayer)

        // 4. Bottom-left Luminous Mint 3D cylinder puck grouped into one container so top, wall, and depth scale cleanly together.
        let dotGroupRect = CGRect(x: (164 - 23) * s, y: (512 - 355 - 21) * s, width: 46 * s, height: 58 * s)
        let dotGroup = CALayer()
        dotGroup.frame = dotGroupRect

        let dotSize = CGSize(width: 46 * s, height: 42 * s)
        let dotBodyPath = CGMutablePath()
        dotBodyPath.addEllipse(in: CGRect(origin: .zero, size: dotSize))
        dotBodyPath.addRect(CGRect(x: 0, y: 21 * s, width: 46 * s, height: 16 * s))

        let dotDepth = CAShapeLayer()
        dotDepth.frame = CGRect(origin: .zero, size: dotGroupRect.size)
        dotDepth.path = dotBodyPath
        dotDepth.fillColor = NSColor(srgbRed: 0.28, green: 0.82, blue: 0.64, alpha: 1.0).cgColor
        dotDepth.shadowColor = NSColor(srgbRed: 0.32, green: 0.98, blue: 0.74, alpha: 1.0).cgColor
        dotDepth.shadowOpacity = 0.92
        dotDepth.shadowRadius = 18 * s
        dotDepth.shadowOffset = .zero

        let dotTop = CAShapeLayer()
        dotTop.frame = CGRect(origin: CGPoint(x: 0, y: 16 * s), size: dotSize)
        dotTop.path = CGPath(ellipseIn: CGRect(origin: .zero, size: dotSize), transform: nil)
        dotTop.fillColor = NSColor(srgbRed: 0.48, green: 0.98, blue: 0.80, alpha: 1.0).cgColor

        dotGroup.addSublayer(dotDepth)
        dotGroup.addSublayer(dotTop)
        vectorHostLayer.addSublayer(dotGroup)
        dotContainerLayer = dotGroup
        dotDepthLayer = dotDepth

        // 5. Crisp core wireframe skeleton layers (invisible at rest; trace out the core icon
        // contours, survive when excess drafting guides fade, then thicken into colored 3D strokes).
        let wireHost = CALayer()
        wireHost.frame = rootBounds
        wireHost.opacity = 0

        let wireBlue = makeStrokeLayer(
            frame: rootBounds,
            path: blueTopPath,
            color: NSColor(srgbRed: 0.84, green: 0.94, blue: 1.0, alpha: 0.96),
            lineWidth: 2.4 * s,
            glowColor: NSColor(srgbRed: 0.50, green: 0.84, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.55,
            glowRadius: 4.5 * s
        )
        let wirePurple = makeStrokeLayer(
            frame: rootBounds,
            path: purpleTopPath,
            color: NSColor(srgbRed: 0.95, green: 0.86, blue: 1.0, alpha: 0.96),
            lineWidth: 2.2 * s,
            glowColor: NSColor(srgbRed: 0.85, green: 0.52, blue: 1.0, alpha: 1.0),
            glowOpacity: 0.50,
            glowRadius: 4.0 * s
        )
        let wireDotRect = CGRect(
            x: dotGroupRect.minX,
            y: dotGroupRect.minY + 16 * s,
            width: dotSize.width,
            height: dotSize.height
        )
        let wireDot = makeStrokeLayer(
            frame: rootBounds,
            path: CGPath(ellipseIn: wireDotRect, transform: nil),
            color: NSColor(srgbRed: 0.82, green: 1.0, blue: 0.93, alpha: 0.96),
            lineWidth: 2.2 * s,
            glowColor: NSColor(srgbRed: 0.36, green: 0.96, blue: 0.76, alpha: 1.0),
            glowOpacity: 0.50,
            glowRadius: 4.0 * s
        )

        wireHost.addSublayer(wireBlue)
        wireHost.addSublayer(wirePurple)
        wireHost.addSublayer(wireDot)
        vectorHostLayer.addSublayer(wireHost)
        wireframeLayer = wireHost
        wireBlueLayer = wireBlue
        wirePurpleLayer = wirePurple
        wireDotLayer = wireDot
    }

    private func updateVectorBackingScale(multiplier: CGFloat) {
        backingScaleMultiplier = max(1.0, multiplier)
        let baseScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let targetScale = baseScale * backingScaleMultiplier
        func applyScale(to layer: CALayer) {
            layer.contentsScale = targetScale
            layer.sublayers?.forEach(applyScale)
        }
        applyScale(to: vectorHostLayer)
    }

    private func makeStrokeLayer(
        frame: CGRect,
        path: CGPath,
        color: NSColor,
        lineWidth: CGFloat,
        glowColor: NSColor? = nil,
        glowOpacity: Float = 0,
        glowRadius: CGFloat = 0
    ) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.frame = frame
        shape.path = path
        shape.fillColor = nil
        shape.strokeColor = color.cgColor
        shape.lineWidth = lineWidth
        shape.lineCap = .round
        if let glowColor {
            shape.shadowColor = glowColor.cgColor
            shape.shadowOpacity = glowOpacity
            shape.shadowRadius = glowRadius
            shape.shadowOffset = .zero
        }
        return shape
    }

    private static func ellipseArcPath(
        size: CGFloat,
        cx: CGFloat,
        cyTop: CGFloat,
        rx: CGFloat,
        ry: CGFloat,
        startDegTop: CGFloat,
        sweepDegClockwiseTop: CGFloat
    ) -> CGPath {
        let s = size / 512.0
        let center = CGPoint(x: cx * s, y: (512 - cyTop) * s)
        var t = CGAffineTransform(translationX: center.x, y: center.y)
        t = t.scaledBy(x: 1.0, y: ry / rx)
        let path = CGMutablePath()
        let half = sweepDegClockwiseTop / 2.0
        let a0 = -startDegTop * .pi / 180.0
        let a1 = -(startDegTop + half) * .pi / 180.0
        let a2 = -(startDegTop + sweepDegClockwiseTop) * .pi / 180.0
        path.addArc(center: .zero, radius: rx * s, startAngle: a0, endAngle: a1, clockwise: true, transform: t)
        path.addArc(center: .zero, radius: rx * s, startAngle: a1, endAngle: a2, clockwise: true, transform: t)
        return path
    }

    // MARK: - Two-Act Entrance Choreography

    private func playVectorBirthAnimation(
        fromCenterOffsetY dy: CGFloat,
        heroScale: CGFloat,
        introDelay: CFTimeInterval,
        flightDelay: CFTimeInterval,
        flightDuration: CFTimeInterval,
        stageBounds: CGRect?
    ) {
        let now = CACurrentMediaTime()
        let slowScale = 1.0 / max(WelcomeMotion.previewSlowFactor, 0.05)
        let speed = WelcomeMotion.speedMultiplier
        let smoothCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let contractCurve = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.20, 1.0)
        let flightCurve = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.18, 1.0)
        let s = Self.iconSize / 512.0
        let introStart = now + introDelay * slowScale
        let contractDuration: CFTimeInterval = 1.05
        // With `contractCurve` + overscan, +0.38s into contraction corresponds to ~50% visible shrink.
        let draftStart = introStart + (stageBounds != nil ? 0.38 : 0.0) * slowScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        vectorHostLayer.isHidden = false
        vectorHostLayer.opacity = 1
        iconShadowLayer.opacity = 1
        CATransaction.commit()

        // Act 1 -> Act 2 Hero Flight:
        // Hold centered & large (~2.65x) during Act 1 via fillMode = .backwards, then glide smoothly
        // up to 96pt with a zero-overshoot S-curve.
        if let rootLayer = layer {
            let heroTransform = WelcomeMotion.centeredTransform(scale: heroScale, dy: dy, for: rootLayer)
            let flight = CABasicAnimation(keyPath: "transform")
            flight.fromValue = NSValue(caTransform3D: heroTransform)
            flight.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            flight.duration = flightDuration
            flight.beginTime = now + flightDelay * slowScale
            flight.fillMode = .backwards
            flight.timingFunction = flightCurve
            flight.speed = speed
            rootLayer.add(flight, forKey: "welcome.heroFlight")
        }

        // Phase 1: Overscanned obsidian canvas holds briefly, then contracts smoothly into the squircle card.
        if let squircleLayer {
            if let stageBounds, !stageBounds.isEmpty {
                let overscanStageRect = stageBounds.insetBy(dx: -40, dy: -40)
                let fullRect = Self.vectorRect(
                    forStageRect: overscanStageRect,
                    artworkFrame: frame,
                    vectorHostOrigin: vectorHostLayer.frame.origin,
                    centerOffsetY: dy,
                    heroScale: heroScale
                )
                let restingBounds = squircleLayer.bounds
                let restingPosition = squircleLayer.position
                let restingRadius = squircleLayer.cornerRadius
                let restingBorderWidth = squircleLayer.borderWidth
                let overscanCornerRadius: CGFloat = 46.0 / max(heroScale, 0.01)

                let boundsAnim = CABasicAnimation(keyPath: "bounds")
                boundsAnim.fromValue = NSValue(rect: CGRect(origin: .zero, size: fullRect.size))
                boundsAnim.toValue = NSValue(rect: restingBounds)
                boundsAnim.duration = contractDuration

                let positionAnim = CABasicAnimation(keyPath: "position")
                positionAnim.fromValue = NSValue(point: CGPoint(x: fullRect.midX, y: fullRect.midY))
                positionAnim.toValue = NSValue(point: restingPosition)
                positionAnim.duration = contractDuration

                let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
                radiusAnim.fromValue = overscanCornerRadius
                radiusAnim.toValue = restingRadius
                radiusAnim.duration = contractDuration

                let contractGroup = CAAnimationGroup()
                contractGroup.animations = [boundsAnim, positionAnim, radiusAnim]
                contractGroup.duration = contractDuration
                contractGroup.beginTime = introStart
                contractGroup.fillMode = .backwards
                contractGroup.timingFunction = contractCurve
                contractGroup.speed = speed
                squircleLayer.add(contractGroup, forKey: "welcome.sqContract")

                let borderFade = CABasicAnimation(keyPath: "borderWidth")
                borderFade.fromValue = 0.0
                borderFade.toValue = restingBorderWidth
                borderFade.duration = 0.66
                borderFade.beginTime = introStart + 0.36 * slowScale
                borderFade.fillMode = .backwards
                borderFade.timingFunction = smoothCurve
                borderFade.speed = speed
                squircleLayer.add(borderFade, forKey: "welcome.sqBorder")
            } else {
                let sqFade = CABasicAnimation(keyPath: "opacity")
                sqFade.fromValue = 0.0
                sqFade.toValue = 1.0
                sqFade.duration = 0.44
                sqFade.beginTime = introStart
                sqFade.fillMode = .backwards
                sqFade.timingFunction = smoothCurve
                sqFade.speed = speed

                let sqPop = WelcomeMotion.spring(keyPath: "transform", mass: 1.1, stiffness: 105, damping: 17)
                sqPop.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.84, dy: -4, for: squircleLayer))
                sqPop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                sqPop.beginTime = introStart
                sqPop.fillMode = .backwards

                squircleLayer.add(sqFade, forKey: "welcome.sqFade")
                squircleLayer.add(sqPop, forKey: "welcome.sqPop")
            }
        }

        // Elevation shadow emerges as the obsidian backdrop settles into the card.
        let shadowFade = CABasicAnimation(keyPath: "opacity")
        shadowFade.fromValue = 0.0
        shadowFade.toValue = 1.0
        shadowFade.duration = 0.58
        shadowFade.beginTime = introStart + (stageBounds != nil ? 0.44 : 0.0) * slowScale
        shadowFade.fillMode = .backwards
        shadowFade.timingFunction = smoothCurve
        shadowFade.speed = speed
        iconShadowLayer.add(shadowFade, forKey: "welcome.shadowFade")

        // Phase 2 & 3: Architectural drafting lines & guide ellipses sketch in (~50% into contraction),
        // then fade away ("隐去多余线段") leaving only the crisp core icon wireframe.
        if let blueprintGridLayer {
            let gridEnvelope = CAKeyframeAnimation(keyPath: "opacity")
            gridEnvelope.values = [0.0, 1.0, 1.0, 0.0]
            gridEnvelope.keyTimes = [0.0, 0.14, 0.62, 1.0]
            gridEnvelope.duration = 0.92
            gridEnvelope.beginTime = draftStart
            gridEnvelope.fillMode = .backwards
            gridEnvelope.speed = speed
            blueprintGridLayer.add(gridEnvelope, forKey: "welcome.blueprintOpacity")

            let draftingSpecs: [(CAShapeLayer?, CFTimeInterval, CFTimeInterval)] = [
                (blueprintAxesLayer, 0.00, 0.34),
                (blueprintBoundsLayer, 0.06, 0.36),
                (blueprintGuidesLayer, 0.10, 0.40)
            ]
            for (shape, offset, duration) in draftingSpecs {
                guard let shape else { continue }
                let sketch = CABasicAnimation(keyPath: "strokeEnd")
                sketch.fromValue = 0.0
                sketch.toValue = 1.0
                sketch.duration = duration
                sketch.beginTime = draftStart + offset * slowScale
                sketch.fillMode = .backwards
                sketch.timingFunction = smoothCurve
                sketch.speed = speed
                shape.add(sketch, forKey: "welcome.blueprintSketch")
            }
        }

        // Core wireframe skeleton traces out the 3 icon primitives with fine luminous borders,
        // remains intact while excess guides vanish, thickens, then melts into the colored 3D layers.
        let wireStart = draftStart + 0.16 * slowScale
        if let wireframeLayer {
            let wireHostEnvelope = CAKeyframeAnimation(keyPath: "opacity")
            wireHostEnvelope.values = [0.0, 1.0, 1.0, 0.0]
            wireHostEnvelope.keyTimes = [0.0, 0.08, 0.72, 1.0]
            wireHostEnvelope.duration = 1.18
            wireHostEnvelope.beginTime = wireStart
            wireHostEnvelope.fillMode = .backwards
            wireHostEnvelope.speed = speed
            wireframeLayer.add(wireHostEnvelope, forKey: "welcome.wireHostOpacity")
        }

        if let wireBlueLayer {
            let trace = CABasicAnimation(keyPath: "strokeEnd")
            trace.fromValue = 0.0
            trace.toValue = 1.0
            trace.duration = 0.46
            trace.beginTime = wireStart
            trace.fillMode = .backwards
            trace.timingFunction = smoothCurve
            trace.speed = speed

            let thicken = CABasicAnimation(keyPath: "lineWidth")
            thicken.fromValue = 2.4 * s
            thicken.toValue = 11.0 * s
            thicken.duration = 0.40
            thicken.beginTime = wireStart + 0.56 * slowScale
            thicken.fillMode = .backwards
            thicken.timingFunction = smoothCurve
            thicken.speed = speed

            wireBlueLayer.add(trace, forKey: "welcome.wireBlueTrace")
            wireBlueLayer.add(thicken, forKey: "welcome.wireBlueThicken")
        }

        if let wireDotLayer {
            let trace = CABasicAnimation(keyPath: "strokeEnd")
            trace.fromValue = 0.0
            trace.toValue = 1.0
            trace.duration = 0.34
            trace.beginTime = wireStart + 0.06 * slowScale
            trace.fillMode = .backwards
            trace.timingFunction = smoothCurve
            trace.speed = speed
            wireDotLayer.add(trace, forKey: "welcome.wireDotTrace")
        }

        if let wirePurpleLayer {
            let trace = CABasicAnimation(keyPath: "strokeEnd")
            trace.fromValue = 0.0
            trace.toValue = 1.0
            trace.duration = 0.44
            trace.beginTime = wireStart + 0.10 * slowScale
            trace.fillMode = .backwards
            trace.timingFunction = smoothCurve
            trace.speed = speed

            let thicken = CABasicAnimation(keyPath: "lineWidth")
            thicken.fromValue = 2.2 * s
            thicken.toValue = 9.5 * s
            thicken.duration = 0.38
            thicken.beginTime = wireStart + 0.64 * slowScale
            thicken.fillMode = .backwards
            thicken.timingFunction = smoothCurve
            thicken.speed = speed

            wirePurpleLayer.add(trace, forKey: "welcome.wirePurpleTrace")
            wirePurpleLayer.add(thicken, forKey: "welcome.wirePurpleThicken")
        }

        // Phase 4 & 5: Colored 3D layers thicken out of the wireframe, extrude into depth,
        // and finally ignite their luminous neon glow ("加粗 → 上色显影 → 辉光特效").
        let colorStart = draftStart + 0.78 * slowScale
        let glowStart = draftStart + 1.20 * slowScale

        // Outer Electric Blue 299° arc: [blueDepth, blueRim, blueCore]
        for (index, shape) in blueLayers.enumerated() {
            let isDepth = (index == 0)
            let layerStart = colorStart + (isDepth ? 0.10 : 0.0) * slowScale
            let targetWidth = shape.lineWidth

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.32
            fade.beginTime = layerStart
            fade.fillMode = .backwards
            fade.timingFunction = smoothCurve
            fade.speed = speed
            shape.add(fade, forKey: "welcome.blueColorFade")

            let swell = CABasicAnimation(keyPath: "lineWidth")
            swell.fromValue = max(2.4 * s, targetWidth * 0.16)
            swell.toValue = targetWidth
            swell.duration = 0.48
            swell.beginTime = layerStart
            swell.fillMode = .backwards
            swell.timingFunction = smoothCurve
            swell.speed = speed
            shape.add(swell, forKey: "welcome.blueSwell")

            if isDepth {
                let extrude = CABasicAnimation(keyPath: "position.y")
                extrude.fromValue = shape.position.y + 20 * s
                extrude.toValue = shape.position.y
                extrude.duration = 0.46
                extrude.beginTime = layerStart
                extrude.fillMode = .backwards
                extrude.timingFunction = smoothCurve
                extrude.speed = speed
                shape.add(extrude, forKey: "welcome.blueExtrude")
            }

            if shape.shadowOpacity > 0 {
                addGlowIgnition(to: shape, beginTime: glowStart, duration: 0.44, curve: smoothCurve, speed: speed)
            }
        }

        // Bottom-left Mint 3D cylinder puck: waits until both rings finish coloring & extruding,
        // then glides gracefully down from above as the capstone beat (damping ratio ~0.80).
        let dotDropStart = draftStart + 1.36 * slowScale
        if let dotGroup = dotContainerLayer {
            let dotFade = CABasicAnimation(keyPath: "opacity")
            dotFade.fromValue = 0.0
            dotFade.toValue = 1.0
            dotFade.duration = 0.30
            dotFade.beginTime = dotDropStart
            dotFade.fillMode = .backwards
            dotFade.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            dotFade.speed = speed

            let dotDrop = WelcomeMotion.spring(keyPath: "transform", mass: 1.45, stiffness: 112, damping: 20.5)
            dotDrop.fromValue = NSValue(
                caTransform3D: WelcomeMotion.centeredTransform(scale: 0.90, dy: 156 * s, for: dotGroup)
            )
            dotDrop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            dotDrop.beginTime = dotDropStart
            dotDrop.fillMode = .backwards

            dotGroup.add(dotFade, forKey: "welcome.dotFade")
            dotGroup.add(dotDrop, forKey: "welcome.dotDrop")
        }
        if let dotDepthLayer, dotDepthLayer.shadowOpacity > 0 {
            addGlowIgnition(to: dotDepthLayer, beginTime: dotDropStart + 0.36 * slowScale, duration: 0.42, curve: smoothCurve, speed: speed)
        }

        // Inner Orchid Purple 360° torus: [purpleDepth, purpleRim, purpleCore]
        let purpleColorStart = colorStart + 0.08 * slowScale
        for (index, shape) in purpleLayers.enumerated() {
            let isDepth = (index == 0)
            let layerStart = purpleColorStart + (isDepth ? 0.09 : 0.0) * slowScale
            let targetWidth = shape.lineWidth

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.32
            fade.beginTime = layerStart
            fade.fillMode = .backwards
            fade.timingFunction = smoothCurve
            fade.speed = speed
            shape.add(fade, forKey: "welcome.purpleColorFade")

            let swell = CABasicAnimation(keyPath: "lineWidth")
            swell.fromValue = max(2.2 * s, targetWidth * 0.16)
            swell.toValue = targetWidth
            swell.duration = 0.46
            swell.beginTime = layerStart
            swell.fillMode = .backwards
            swell.timingFunction = smoothCurve
            swell.speed = speed
            shape.add(swell, forKey: "welcome.purpleSwell")

            if isDepth {
                let extrude = CABasicAnimation(keyPath: "position.y")
                extrude.fromValue = shape.position.y + 22 * s
                extrude.toValue = shape.position.y
                extrude.duration = 0.46
                extrude.beginTime = layerStart
                extrude.fillMode = .backwards
                extrude.timingFunction = smoothCurve
                extrude.speed = speed
                shape.add(extrude, forKey: "welcome.purpleExtrude")
            }

            if shape.shadowOpacity > 0 {
                addGlowIgnition(to: shape, beginTime: glowStart + 0.06 * slowScale, duration: 0.44, curve: smoothCurve, speed: speed)
            }
        }

        // Once landed at 96pt, sweep a Liquid-Glass highlight across the permanent vector squircle.
        let landedAt = flightDelay + flightDuration
        playSheenSweep(delay: landedAt + 0.10, duration: 1.15, tint: .white)
    }

    private func addGlowIgnition(
        to layer: CALayer,
        beginTime: CFTimeInterval,
        duration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        speed: Float
    ) {
        let opacityAnim = CABasicAnimation(keyPath: "shadowOpacity")
        opacityAnim.fromValue = NSNumber(value: Float(0.0))
        opacityAnim.toValue = NSNumber(value: layer.shadowOpacity)
        opacityAnim.duration = duration
        opacityAnim.beginTime = beginTime
        opacityAnim.fillMode = .backwards
        opacityAnim.timingFunction = curve
        opacityAnim.speed = speed

        let radiusAnim = CABasicAnimation(keyPath: "shadowRadius")
        radiusAnim.fromValue = CGFloat(0.0)
        radiusAnim.toValue = layer.shadowRadius
        radiusAnim.duration = duration
        radiusAnim.beginTime = beginTime
        radiusAnim.fillMode = .backwards
        radiusAnim.timingFunction = curve
        radiusAnim.speed = speed

        layer.add(opacityAnim, forKey: "welcome.glowOpacity")
        layer.add(radiusAnim, forKey: "welcome.glowRadius")
    }

    private func playSheenSweep(delay: CFTimeInterval, duration: CFTimeInterval, tint: NSColor) {
        guard !reduceMotion, sheenContainerLayer.bounds.width > 0 else { return }
        sheenLayer.removeAllAnimations()
        sheenLayer.colors = [
            tint.withAlphaComponent(0.0).cgColor,
            tint.withAlphaComponent(0.32).cgColor,
            tint.withAlphaComponent(0.0).cgColor
        ]
        let start = CACurrentMediaTime() + delay / max(WelcomeMotion.previewSlowFactor, 0.05)
        let width = sheenContainerLayer.bounds.width

        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -width * 0.55
        move.toValue = width * 1.55
        move.duration = duration
        move.beginTime = start
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
        move.speed = WelcomeMotion.speedMultiplier

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.20, 0.72, 1.0]
        fade.duration = duration
        fade.beginTime = start
        fade.speed = WelcomeMotion.speedMultiplier

        sheenLayer.add(move, forKey: "welcome.iconSheenMove")
        sheenLayer.add(fade, forKey: "welcome.iconSheenOpacity")
    }

    private func snapToSettledIcon() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: "welcome.heroFlight")
        iconShadowLayer.removeAnimation(forKey: "welcome.shadowFade")
        iconShadowLayer.opacity = 1
        removeAnimationsRecursively(from: vectorHostLayer)
        vectorHostLayer.isHidden = false
        vectorHostLayer.opacity = 1
        CATransaction.commit()
    }

    private func removeAnimationsRecursively(from layer: CALayer) {
        layer.removeAllAnimations()
        layer.sublayers?.forEach(removeAnimationsRecursively)
    }

    private func applyIconShadow() {
        let isDark = WelcomeAppearance.isDark(in: self)
        iconShadowLayer.shadowColor = NSColor.black.cgColor
        iconShadowLayer.shadowOpacity = isDark ? 0.42 : 0.22
        iconShadowLayer.shadowRadius = isDark ? 14 : 11
        iconShadowLayer.shadowOffset = CGSize(width: 0, height: -5)
    }
}
