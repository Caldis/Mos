import AppKit
import QuartzCore

final class WelcomeArtworkView: NSView {
    static let stageSize = NSSize(width: 224, height: 154)
    static let iconSize: CGFloat = 144

    /// Canonical geometry in the approved 1024 × 1024 Figma spec (`2004:106` / `Base-1024.png`),
    /// with the Mint disc subtly trimmed (~90%) for clean breathing clearance inside the 35° blue gap.
    private enum IconSpec {
        static let canvasSize: CGFloat = 1024.0

        // Base plate: X 120, Y 124 (top-left), 773 × 768, circular corner radius 191.
        static let plateX: CGFloat = 120.0
        static let plateYTop: CGFloat = 124.0
        static let plateWidth: CGFloat = 773.0
        static let plateHeight: CGFloat = 768.0
        static let plateCornerRadius: CGFloat = 191.0
        static let plateCenterX: CGFloat = 506.5
        static let plateCenterYTop: CGFloat = 508.0

        // Blue open ring: center (503.2, 502.6), ~82px stroke width, ~35° gap centered on mint axis.
        static let blueCenterX: CGFloat = 503.2
        static let blueCenterYTop: CGFloat = 502.6
        static let blueRadiusX: CGFloat = 235.8
        static let blueRadiusY: CGFloat = 233.2
        static let blueStrokeWidth: CGFloat = 82.0
        static let blueStartDegTop: CGFloat = 161.4
        static let blueSweepDegClockwiseTop: CGFloat = 304.6
        static let blueReliefHeight: CGFloat = 12.0

        // Purple inner ring: outer 319.93 × 314.88, hole 164.8 × 166.5, 12px downward shallow relief.
        static let purpleCenterX: CGFloat = 502.86
        static let purpleCenterYTop: CGFloat = 502.21
        static let purpleOuterX: CGFloat = 342.90
        static let purpleOuterYTop: CGFloat = 344.77
        static let purpleOuterWidth: CGFloat = 319.93
        static let purpleOuterHeight: CGFloat = 314.88
        static let purpleInnerX: CGFloat = 420.60
        static let purpleInnerYTop: CGFloat = 419.50
        static let purpleInnerWidth: CGFloat = 164.80
        static let purpleInnerHeight: CGFloat = 166.50
        static let purpleCenterlineRadiusX: CGFloat = 121.2
        static let purpleCenterlineRadiusY: CGFloat = 120.2
        static let purpleReliefHeight: CGFloat = 12.0

        // Mint acrylic disc: ~90% scale (98.3 × 93.2) centered evenly in the 134° gap pocket
        // so both blue rounded caps have generous visual breathing room.
        static let mintCenterX: CGFloat = 335.0
        static let mintCenterYTop: CGFloat = 675.0
        static let mintFaceWidth: CGFloat = 98.3
        static let mintFaceHeight: CGFloat = 93.2
        static let mintFaceX: CGFloat = mintCenterX - mintFaceWidth * 0.5
        static let mintFaceYTop: CGFloat = mintCenterYTop - mintFaceHeight * 0.5
        static let mintReliefHeight: CGFloat = 10.4
        // Tight local bounds around the Mint puck (face + relief + AA margin) so `anchorPoint = (0.5, 0.5)`
        // sits directly on the puck with zero pivot drift during spring drop.
        static let mintBoundsX: CGFloat = 281.0
        static let mintBoundsYTop: CGFloat = 624.0
        static let mintBoundsWidth: CGFloat = 108.0
        static let mintBoundsHeight: CGFloat = 113.0
    }

    private let pulseRingLayer = CAShapeLayer()
    private let iconShadowLayer = CALayer()
    private let vectorHostLayer = CALayer()

    // Base plate & native rounded-rect clip (no CALayer.mask here -> zero nested masks!)
    private var squircleLayer: CAGradientLayer?
    private var emblemClipLayer: CALayer?
    private var emblemContentLayer: CALayer?
    private var plateAmbientLayer: CALayer?

    // Drafting grid & core silhouette wireframes (opacity 0 at rest, zero dynamic shadow blurs)
    private var blueprintGridLayer: CALayer?
    private var blueprintAxesLayer: CAShapeLayer?
    private var blueprintBoundsLayer: CAShapeLayer?
    private var blueprintGuidesLayer: CAShapeLayer?

    private var wireframeLayer: CALayer?
    private var wireBlueLayer: CAShapeLayer?
    private var wirePurpleOuterLayer: CAShapeLayer?
    private var wirePurpleInnerLayer: CAShapeLayer?
    private var wireMintLayer: CAShapeLayer?

    // Light & short external glows (~30px in 1024px space)
    private var blueExternalGlowLayer: CALayer?
    private var purpleExternalGlowLayer: CALayer?
    private var mintExternalGlowLayer: CALayer?

    // Blue open ring layers (flat non-nested exact-width round-cap masks for shadow, 12px relief, and face+bevel)
    private var blueContactShadowLayer: CALayer?
    private var blueShadowRevealMaskLayer: CAShapeLayer?
    private var blueReliefLayer: CALayer?
    private var blueReliefRevealMaskLayer: CAShapeLayer?
    private var blueFaceAssemblyLayer: CALayer?
    private var blueFaceRevealMaskLayer: CAShapeLayer?
    private var blueBodyLayer: CALayer?
    private var blueBevelLayer: CALayer?

    // Purple inner ring layers (flat non-nested exact-width round-cap masks for shadow, 12px relief, and face+bevel)
    private var purpleContactShadowLayer: CALayer?
    private var purpleShadowRevealMaskLayer: CAShapeLayer?
    private var purpleReliefLayer: CALayer?
    private var purpleReliefRevealMaskLayer: CAShapeLayer?
    private var purpleFaceAssemblyLayer: CALayer?
    private var purpleFaceRevealMaskLayer: CAShapeLayer?
    private var purpleBodyLayer: CALayer?
    private var purpleBevelLayer: CALayer?

    // Mint disc: grounding plate shadow + rigid tight-framed 3D acrylic puck (zero child slide conflict!)
    private var mintContactShadowLayer: CALayer?
    private var mintPuckLayer: CALayer?

    // Sculptural sheen containers (container opacity == 0 at rest so idle masks are skipped by Metal!)
    // Act 1 forming sheen masks ONLY Blue + Purple rings (never flashes a ghost disc in the empty Mint pocket).
    private var formingSheenContainerLayer: CALayer?
    private var formingSheenLayer: CAGradientLayer?
    // Post-landing & success sheen masks all 3 settled acrylic faces.
    private var sheenContainerLayer: CALayer?
    private var sheenMaskLayer: CAShapeLayer?
    private var sheenLayer: CAGradientLayer?

    private var reduceMotion: Bool
    private var hasPlayedBirth = false
    private var stopped = false
    private var backingScaleMultiplier: CGFloat = 1.0
    private var renderedTextureScale: CGFloat = 0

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

        // Single explicit-path elevation shadow beneath the icon plate.
        layer?.addSublayer(iconShadowLayer)

        // Permanent Core Animation vector/procedural icon host (no raster handoff jump at rest).
        vectorHostLayer.masksToBounds = false
        layer?.addSublayer(vectorHostLayer)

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
        let s = Self.iconSize / IconSpec.canvasSize
        let plateRectInIcon = Self.plateRect(scale: s)
        let plateRect = plateRectInIcon.offsetBy(dx: iconRect.minX, dy: iconRect.minY)
        let plateRadius = IconSpec.plateCornerRadius * s

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        vectorHostLayer.frame = iconRect

        iconShadowLayer.frame = bounds
        iconShadowLayer.shadowPath = CGPath(
            roundedRect: plateRect,
            cornerWidth: plateRadius,
            cornerHeight: plateRadius,
            transform: nil
        )

        let ringRect = plateRect.insetBy(dx: -4, dy: -4)
        pulseRingLayer.frame = bounds
        pulseRingLayer.path = CGPath(
            roundedRect: ringRect,
            cornerWidth: plateRadius + 4,
            cornerHeight: plateRadius + 4,
            transform: nil
        )
        CATransaction.commit()
    }

    func setReducedMotion(_ value: Bool) {
        guard reduceMotion != value else { return }
        reduceMotion = value
        if value {
            snapToSettledIcon()
        }
    }

    func updatePlayback() {
        guard !stopped, let window, window.isVisible, !window.isMiniaturized else { return }
        if reduceMotion {
            snapToSettledIcon()
        }
    }

    /// Two-act hero intro for the finalized matte frosted translucent acrylic Mos icon:
    /// Act 1: The deep indigo canvas contracts into the icon plate while blueprint drafting lines
    ///        establish the exact concentric geometry, core silhouettes trace out, matte frosted
    ///        acrylic flows into the rings with simultaneous 12px shallow relief & frosted edges,
    ///        a gentle reflection sweeps across the cured rings, and the solid 3D Mint acrylic puck
    ///        glides gracefully into the 134° gap on a damped physics spring.
    /// Act 2: Glides smoothly up into the resting header slot on the exact same settled layers,
    ///        guaranteeing zero contour, position, or brightness jumps on the final frames.
    func playHeroEntrance(
        fromCenterOffsetY dy: CGFloat,
        heroScale: CGFloat = 1.95,
        introDelay: CFTimeInterval = 0.25,
        flightDelay: CFTimeInterval = 3.60,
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
            sheenContainerLayer?.removeAllAnimations()
            sheenLayer?.removeAllAnimations()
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

        // 1. Gentle centered spring pop on the icon.
        let pop = WelcomeMotion.spring(keyPath: "transform", mass: 0.9, stiffness: 210, damping: 16)
        pop.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 1.07, dy: 0, for: vectorHostLayer))
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        vectorHostLayer.add(pop, forKey: "welcome.iconSuccessPop")

        // 2. Expanding emerald halo ring behind the icon plate.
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

        // 3. Celebratory emerald-tinted frosted highlight across the acrylic faces.
        playSheenSweep(
            delay: 0.06,
            duration: 1.02,
            tint: emerald.blended(withFraction: 0.58, of: .white) ?? .white,
            peakAlpha: 0.28
        )
    }

    func stop() {
        stopped = true
        layer?.removeAllAnimations()
        iconShadowLayer.removeAllAnimations()
        removeAnimationsRecursively(from: vectorHostLayer)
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

    /// Exposed for regression tests verifying every settled material layer matches resting state.
    var hasSettledAcrylicMaterial: Bool {
        let permanentLayers: [CALayer?] = [
            squircleLayer,
            plateAmbientLayer,
            blueExternalGlowLayer,
            purpleExternalGlowLayer,
            mintExternalGlowLayer,
            blueContactShadowLayer,
            blueReliefLayer,
            blueFaceAssemblyLayer,
            blueBodyLayer,
            blueBevelLayer,
            purpleContactShadowLayer,
            purpleReliefLayer,
            purpleFaceAssemblyLayer,
            purpleBodyLayer,
            purpleBevelLayer,
            mintContactShadowLayer,
            mintPuckLayer
        ]
        let allPermanentReady = permanentLayers.allSatisfy { layer in
            guard let layer else { return false }
            return !layer.isHidden && layer.opacity > 0.99
        }
        let overlaysResting = (blueprintGridLayer?.opacity ?? 1) == 0
            && (wireframeLayer?.opacity ?? 1) == 0
            && (wireBlueLayer?.opacity ?? 1) == 0
            && (wirePurpleOuterLayer?.opacity ?? 1) == 0
            && (wirePurpleInnerLayer?.opacity ?? 1) == 0
            && (wireMintLayer?.opacity ?? 1) == 0
            && (formingSheenContainerLayer?.opacity ?? 1) == 0
            && (sheenContainerLayer?.opacity ?? 1) == 0
        return allPermanentReady && overlaysResting
    }

    // MARK: - Canonical Geometry Helpers

    private static func plateRect(scale s: CGFloat) -> CGRect {
        CGRect(
            x: IconSpec.plateX * s,
            y: (IconSpec.canvasSize - IconSpec.plateYTop - IconSpec.plateHeight) * s,
            width: IconSpec.plateWidth * s,
            height: IconSpec.plateHeight * s
        )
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
        let s = size / IconSpec.canvasSize
        let center = CGPoint(x: cx * s, y: (IconSpec.canvasSize - cyTop) * s)
        var t = CGAffineTransform(translationX: center.x, y: center.y)
        t = t.scaledBy(x: 1.0, y: ry / rx)
        let path = CGMutablePath()
        let half = sweepDegClockwiseTop * 0.5
        let a0 = -startDegTop * .pi / 180.0
        let a1 = -(startDegTop + half) * .pi / 180.0
        let a2 = -(startDegTop + sweepDegClockwiseTop) * .pi / 180.0
        path.addArc(center: .zero, radius: rx * s, startAngle: a0, endAngle: a1, clockwise: true, transform: t)
        path.addArc(center: .zero, radius: rx * s, startAngle: a1, endAngle: a2, clockwise: true, transform: t)
        return path
    }

    private static func blueCenterlinePath(size: CGFloat) -> CGPath {
        ellipseArcPath(
            size: size,
            cx: IconSpec.blueCenterX,
            cyTop: IconSpec.blueCenterYTop,
            rx: IconSpec.blueRadiusX,
            ry: IconSpec.blueRadiusY,
            startDegTop: IconSpec.blueStartDegTop,
            sweepDegClockwiseTop: IconSpec.blueSweepDegClockwiseTop
        )
    }

    private static func blueFacePath(size: CGFloat) -> CGPath {
        let s = size / IconSpec.canvasSize
        return blueCenterlinePath(size: size).copy(
            strokingWithWidth: IconSpec.blueStrokeWidth * s,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 4
        )
    }

    private static func purpleOuterRect(scale s: CGFloat) -> CGRect {
        CGRect(
            x: IconSpec.purpleOuterX * s,
            y: (IconSpec.canvasSize - IconSpec.purpleOuterYTop - IconSpec.purpleOuterHeight) * s,
            width: IconSpec.purpleOuterWidth * s,
            height: IconSpec.purpleOuterHeight * s
        )
    }

    private static func purpleInnerRect(scale s: CGFloat) -> CGRect {
        CGRect(
            x: IconSpec.purpleInnerX * s,
            y: (IconSpec.canvasSize - IconSpec.purpleInnerYTop - IconSpec.purpleInnerHeight) * s,
            width: IconSpec.purpleInnerWidth * s,
            height: IconSpec.purpleInnerHeight * s
        )
    }

    private static func purpleFacePath(size: CGFloat) -> CGPath {
        let s = size / IconSpec.canvasSize
        let path = CGMutablePath()
        path.addEllipse(in: purpleOuterRect(scale: s))
        path.addEllipse(in: purpleInnerRect(scale: s))
        return path
    }

    /// 352° clockwise centerline arc for the Purple reveal mask:
    /// at `lineWidth = 81.5 * s` (`R = 40.75px`) with `.round` caps, both ends keep true semicircular
    /// caps throughout the sweep, then kiss and fuse seamlessly with +1.6px coverage margin at `strokeEnd = 1.0`.
    private static func purpleRevealCenterlinePath(size: CGFloat) -> CGPath {
        ellipseArcPath(
            size: size,
            cx: IconSpec.purpleCenterX,
            cyTop: IconSpec.purpleCenterYTop,
            rx: IconSpec.purpleCenterlineRadiusX,
            ry: IconSpec.purpleCenterlineRadiusY,
            startDegTop: 225.0,
            sweepDegClockwiseTop: 352.0
        )
    }

    private static func mintBoundsRect(scale s: CGFloat) -> CGRect {
        CGRect(
            x: IconSpec.mintBoundsX * s,
            y: (IconSpec.canvasSize - IconSpec.mintBoundsYTop - IconSpec.mintBoundsHeight) * s,
            width: IconSpec.mintBoundsWidth * s,
            height: IconSpec.mintBoundsHeight * s
        )
    }

    private static func mintFaceRect(scale s: CGFloat) -> CGRect {
        CGRect(
            x: IconSpec.mintFaceX * s,
            y: (IconSpec.canvasSize - IconSpec.mintFaceYTop - IconSpec.mintFaceHeight) * s,
            width: IconSpec.mintFaceWidth * s,
            height: IconSpec.mintFaceHeight * s
        )
    }

    private static func mintFacePath(size: CGFloat) -> CGPath {
        let s = size / IconSpec.canvasSize
        return CGPath(ellipseIn: mintFaceRect(scale: s), transform: nil)
    }

    /// Union of Blue + Purple ring faces only (used by Act 1 forming reflection before Mint drops).
    private static func ringFacesUnionPath(size: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addPath(blueFacePath(size: size))
        path.addPath(purpleFacePath(size: size))
        return path
    }

    /// Union of all 3 settled acrylic faces (used by post-landing & success sheen).
    private static func acrylicFacesUnionPath(size: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addPath(blueFacePath(size: size))
        path.addPath(purpleFacePath(size: size))
        path.addPath(mintFacePath(size: size))
        return path
    }

    // MARK: - Layer Construction (Flat, Non-Nested Metal-Friendly Hierarchy)

    private func buildVectorLogoLayers() {
        let size = Self.iconSize
        let s = size / IconSpec.canvasSize
        let rootBounds = CGRect(origin: .zero, size: CGSize(width: size, height: size))

        // 1. Deep midnight-indigo rounded plate matching Figma 2004:7 (`773×768 R191`).
        let plateRect = Self.plateRect(scale: s)
        let squircle = CAGradientLayer()
        squircle.frame = plateRect
        squircle.cornerRadius = IconSpec.plateCornerRadius * s
        if #available(macOS 10.15, *) {
            squircle.cornerCurve = .circular
        }
        squircle.colors = [
            NSColor(srgbRed: 0.125, green: 0.149, blue: 0.310, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.106, green: 0.137, blue: 0.286, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.082, green: 0.114, blue: 0.263, alpha: 1.0).cgColor
        ]
        squircle.locations = [0.0, 0.52, 1.0]
        squircle.startPoint = CGPoint(x: 0.14, y: 0.92)
        squircle.endPoint = CGPoint(x: 0.86, y: 0.08)
        squircle.borderWidth = 0
        vectorHostLayer.addSublayer(squircle)
        squircleLayer = squircle

        // 2. Native rounded-rect clip container (NO CALayer.mask -> eliminates nested mask offscreen passes
        //    that contend with macOS WindowServer hardware cursor compositing over translucent windows).
        let emblemClip = CALayer()
        emblemClip.frame = plateRect
        emblemClip.cornerRadius = IconSpec.plateCornerRadius * s
        if #available(macOS 10.15, *) {
            emblemClip.cornerCurve = .circular
        }
        emblemClip.masksToBounds = true
        vectorHostLayer.addSublayer(emblemClip)
        emblemClipLayer = emblemClip

        // Coordinate adapter restoring the canonical 144×144 icon space inside `emblemClip`.
        let emblemContent = CALayer()
        emblemContent.frame = CGRect(x: -plateRect.minX, y: -plateRect.minY, width: size, height: size)
        emblemClip.addSublayer(emblemContent)
        emblemContentLayer = emblemContent

        // 2a. Subtle central environment glow on the midnight-indigo plate.
        let plateAmbient = CALayer()
        plateAmbient.frame = rootBounds
        emblemContent.addSublayer(plateAmbient)
        plateAmbientLayer = plateAmbient

        // 2b. Architectural drafting blueprint grid (invisible at rest).
        let blueprintHost = CALayer()
        blueprintHost.frame = rootBounds
        blueprintHost.opacity = 0

        let cx = IconSpec.blueCenterX * s
        let cy = (IconSpec.canvasSize - IconSpec.blueCenterYTop) * s

        let axesPath = CGMutablePath()
        axesPath.move(to: CGPoint(x: 162 * s, y: cy))
        axesPath.addLine(to: CGPoint(x: 844 * s, y: cy))
        axesPath.move(to: CGPoint(x: cx, y: 170 * s))
        axesPath.addLine(to: CGPoint(x: cx, y: 856 * s))
        axesPath.move(to: CGPoint(x: 248 * s, y: 266 * s))
        axesPath.addLine(to: CGPoint(x: 758 * s, y: 776 * s))
        axesPath.move(to: CGPoint(x: 248 * s, y: 776 * s))
        axesPath.addLine(to: CGPoint(x: 758 * s, y: 266 * s))

        let axesLayer = CAShapeLayer()
        axesLayer.frame = rootBounds
        axesLayer.path = axesPath
        axesLayer.fillColor = nil
        axesLayer.strokeColor = NSColor(srgbRed: 0.60, green: 0.80, blue: 1.0, alpha: 0.24).cgColor
        axesLayer.lineWidth = 3.0 * s
        axesLayer.lineDashPattern = [NSNumber(value: Double(18.0 * s)), NSNumber(value: Double(16.0 * s))]
        blueprintHost.addSublayer(axesLayer)
        blueprintAxesLayer = axesLayer

        let boundsPath = CGMutablePath()
        boundsPath.addPath(Self.ellipseArcPath(
            size: size, cx: IconSpec.blueCenterX, cyTop: IconSpec.blueCenterYTop,
            rx: IconSpec.blueRadiusX + IconSpec.blueStrokeWidth * 0.5,
            ry: IconSpec.blueRadiusY + IconSpec.blueStrokeWidth * 0.5,
            startDegTop: 270, sweepDegClockwiseTop: 360
        ))
        boundsPath.addPath(Self.ellipseArcPath(
            size: size, cx: IconSpec.blueCenterX, cyTop: IconSpec.blueCenterYTop,
            rx: IconSpec.blueRadiusX - IconSpec.blueStrokeWidth * 0.5,
            ry: IconSpec.blueRadiusY - IconSpec.blueStrokeWidth * 0.5,
            startDegTop: 270, sweepDegClockwiseTop: 360
        ))
        boundsPath.addEllipse(in: Self.purpleOuterRect(scale: s))
        boundsPath.addEllipse(in: Self.purpleInnerRect(scale: s))

        let boundsLayer = CAShapeLayer()
        boundsLayer.frame = rootBounds
        boundsLayer.path = boundsPath
        boundsLayer.fillColor = nil
        boundsLayer.strokeColor = NSColor(srgbRed: 0.62, green: 0.82, blue: 1.0, alpha: 0.18).cgColor
        boundsLayer.lineWidth = 2.8 * s
        boundsLayer.lineDashPattern = [NSNumber(value: Double(13.0 * s)), NSNumber(value: Double(14.0 * s))]
        blueprintHost.addSublayer(boundsLayer)
        blueprintBoundsLayer = boundsLayer

        let guidesPath = CGMutablePath()
        guidesPath.addPath(Self.ellipseArcPath(
            size: size, cx: IconSpec.blueCenterX, cyTop: IconSpec.blueCenterYTop,
            rx: IconSpec.blueRadiusX, ry: IconSpec.blueRadiusY,
            startDegTop: IconSpec.blueStartDegTop, sweepDegClockwiseTop: 360
        ))
        for tickDeg in [116.0 as CGFloat, 151.4 as CGFloat] {
            let rad = tickDeg * .pi / 180.0
            let r0: CGFloat = 178.0
            let r1: CGFloat = 294.0
            guidesPath.move(to: CGPoint(
                x: (IconSpec.blueCenterX + r0 * cos(rad)) * s,
                y: (IconSpec.canvasSize - (IconSpec.blueCenterYTop + r0 * sin(rad))) * s
            ))
            guidesPath.addLine(to: CGPoint(
                x: (IconSpec.blueCenterX + r1 * cos(rad)) * s,
                y: (IconSpec.canvasSize - (IconSpec.blueCenterYTop + r1 * sin(rad))) * s
            ))
        }
        let mintCY = (IconSpec.canvasSize - IconSpec.mintCenterYTop) * s
        let mintCX = IconSpec.mintCenterX * s
        guidesPath.move(to: CGPoint(x: mintCX - 66 * s, y: mintCY))
        guidesPath.addLine(to: CGPoint(x: mintCX + 66 * s, y: mintCY))
        guidesPath.move(to: CGPoint(x: mintCX, y: mintCY - 62 * s))
        guidesPath.addLine(to: CGPoint(x: mintCX, y: mintCY + 62 * s))

        let guidesLayer = CAShapeLayer()
        guidesLayer.frame = rootBounds
        guidesLayer.path = guidesPath
        guidesLayer.fillColor = nil
        guidesLayer.strokeColor = NSColor(srgbRed: 0.70, green: 0.88, blue: 1.0, alpha: 0.30).cgColor
        guidesLayer.lineWidth = 3.0 * s
        blueprintHost.addSublayer(guidesLayer)
        blueprintGuidesLayer = guidesLayer

        emblemContent.addSublayer(blueprintHost)
        blueprintGridLayer = blueprintHost

        // 2c. Light & short external glows (~30px in 1024px space).
        let blueGlow = CALayer()
        blueGlow.frame = rootBounds
        emblemContent.addSublayer(blueGlow)
        blueExternalGlowLayer = blueGlow

        let purpleGlow = CALayer()
        purpleGlow.frame = rootBounds
        emblemContent.addSublayer(purpleGlow)
        purpleExternalGlowLayer = purpleGlow

        let mintGlow = CALayer()
        mintGlow.frame = rootBounds
        emblemContent.addSublayer(mintGlow)
        mintExternalGlowLayer = mintGlow

        // 2d. Blue Open Ring Layers (all flat, non-nested masks with true semicircular round caps matching 82px width).
        let blueCenterline = Self.blueCenterlinePath(size: size)
        var blueShadowShift = CGAffineTransform(translationX: 0, y: -(IconSpec.blueReliefHeight + 6.0) * s)
        let blueShadowMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: blueCenterline.copy(using: &blueShadowShift) ?? blueCenterline,
            lineWidth: 116.0 * s
        )
        let blueShadow = CALayer()
        blueShadow.frame = rootBounds
        blueShadow.mask = blueShadowMask
        emblemContent.addSublayer(blueShadow)
        blueContactShadowLayer = blueShadow
        blueShadowRevealMaskLayer = blueShadowMask

        var blueReliefShift = CGAffineTransform(translationX: 0, y: -IconSpec.blueReliefHeight * s)
        let blueReliefMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: blueCenterline.copy(using: &blueReliefShift) ?? blueCenterline,
            lineWidth: 83.5 * s
        )
        let blueRelief = CALayer()
        blueRelief.frame = rootBounds
        blueRelief.mask = blueReliefMask
        emblemContent.addSublayer(blueRelief)
        blueReliefLayer = blueRelief
        blueReliefRevealMaskLayer = blueReliefMask

        let blueFaceMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: blueCenterline,
            lineWidth: 83.5 * s
        )
        let blueFaceAssembly = CALayer()
        blueFaceAssembly.frame = rootBounds
        blueFaceAssembly.mask = blueFaceMask

        let blueBody = CALayer()
        blueBody.frame = rootBounds
        blueFaceAssembly.addSublayer(blueBody)
        blueBodyLayer = blueBody

        let blueBevel = CALayer()
        blueBevel.frame = rootBounds
        blueFaceAssembly.addSublayer(blueBevel)
        blueBevelLayer = blueBevel

        emblemContent.addSublayer(blueFaceAssembly)
        blueFaceAssemblyLayer = blueFaceAssembly
        blueFaceRevealMaskLayer = blueFaceMask

        // 2e. Purple Inner Ring Layers (all flat, non-nested masks with true semicircular round caps matching 78px width).
        let purpleCenterline = Self.purpleRevealCenterlinePath(size: size)
        var purpleShadowShift = CGAffineTransform(translationX: 0, y: -(IconSpec.purpleReliefHeight + 6.0) * s)
        let purpleShadowMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: purpleCenterline.copy(using: &purpleShadowShift) ?? purpleCenterline,
            lineWidth: 112.0 * s
        )
        let purpleShadow = CALayer()
        purpleShadow.frame = rootBounds
        purpleShadow.mask = purpleShadowMask
        emblemContent.addSublayer(purpleShadow)
        purpleContactShadowLayer = purpleShadow
        purpleShadowRevealMaskLayer = purpleShadowMask

        var purpleReliefShift = CGAffineTransform(translationX: 0, y: -IconSpec.purpleReliefHeight * s)
        let purpleReliefMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: purpleCenterline.copy(using: &purpleReliefShift) ?? purpleCenterline,
            lineWidth: 81.5 * s
        )
        let purpleRelief = CALayer()
        purpleRelief.frame = rootBounds
        purpleRelief.mask = purpleReliefMask
        emblemContent.addSublayer(purpleRelief)
        purpleReliefLayer = purpleRelief
        purpleReliefRevealMaskLayer = purpleReliefMask

        let purpleFaceMask = makeRevealMaskLayer(
            frame: rootBounds,
            path: purpleCenterline,
            lineWidth: 81.5 * s
        )
        let purpleFaceAssembly = CALayer()
        purpleFaceAssembly.frame = rootBounds
        purpleFaceAssembly.mask = purpleFaceMask

        let purpleBody = CALayer()
        purpleBody.frame = rootBounds
        purpleFaceAssembly.addSublayer(purpleBody)
        purpleBodyLayer = purpleBody

        let purpleBevel = CALayer()
        purpleBevel.frame = rootBounds
        purpleFaceAssembly.addSublayer(purpleBevel)
        purpleBevelLayer = purpleBevel

        emblemContent.addSublayer(purpleFaceAssembly)
        purpleFaceAssemblyLayer = purpleFaceAssembly
        purpleFaceRevealMaskLayer = purpleFaceMask

        // 2f. Act 1 forming reflection masked STRICTLY to Blue + Purple rings (never the empty Mint pocket!).
        // Container itself rests at opacity = 0 so Core Animation skips its mask completely when idle.
        let formingSheenContainer = CALayer()
        formingSheenContainer.frame = rootBounds
        formingSheenContainer.opacity = 0
        let formingMask = CAShapeLayer()
        formingMask.frame = rootBounds
        formingMask.path = Self.ringFacesUnionPath(size: size)
        formingMask.fillColor = NSColor.white.cgColor
        formingMask.fillRule = .evenOdd
        formingSheenContainer.mask = formingMask

        let formingSheen = CAGradientLayer()
        formingSheen.bounds = CGRect(
            origin: .zero,
            size: CGSize(width: plateRect.width * 0.76, height: plateRect.height * 1.95)
        )
        formingSheen.position = CGPoint(
            x: plateRect.minX - plateRect.width * 0.65,
            y: plateRect.midY
        )
        formingSheen.colors = [
            NSColor(srgbRed: 0.86, green: 0.96, blue: 1.0, alpha: 0.0).cgColor,
            NSColor(srgbRed: 0.88, green: 0.97, blue: 1.0, alpha: 0.12).cgColor,
            NSColor(srgbRed: 0.95, green: 0.99, blue: 1.0, alpha: 0.28).cgColor,
            NSColor(srgbRed: 0.88, green: 0.97, blue: 1.0, alpha: 0.12).cgColor,
            NSColor(srgbRed: 0.86, green: 0.96, blue: 1.0, alpha: 0.0).cgColor
        ]
        formingSheen.locations = [0.0, 0.26, 0.50, 0.74, 1.0]
        formingSheen.startPoint = CGPoint(x: 0.0, y: 0.5)
        formingSheen.endPoint = CGPoint(x: 1.0, y: 0.5)
        formingSheen.transform = CATransform3DMakeRotation(-28.0 * .pi / 180.0, 0, 0, 1)
        formingSheenContainer.addSublayer(formingSheen)
        emblemContent.addSublayer(formingSheenContainer)
        formingSheenContainerLayer = formingSheenContainer
        formingSheenLayer = formingSheen

        // 2g. Mint Acrylic Disc: grounding contact shadow on plate + rigid tight-framed 3D puck
        // (`anchorPoint = (0.5, 0.5)` at puck center, matching old `dotGroup` for jump-free spring drop).
        let mintShadow = CALayer()
        mintShadow.frame = rootBounds
        emblemContent.addSublayer(mintShadow)
        mintContactShadowLayer = mintShadow

        let mintPuck = CALayer()
        mintPuck.frame = Self.mintBoundsRect(scale: s)
        emblemContent.addSublayer(mintPuck)
        mintPuckLayer = mintPuck

        // 2h. Exact silhouette wireframe contours (zero dynamic shadow blurs for smooth 60fps cursor compositing).
        let wireHost = CALayer()
        wireHost.frame = rootBounds
        wireHost.opacity = 0

        let wireBlue = makeWireframeStrokeLayer(
            frame: rootBounds,
            path: Self.blueFacePath(size: size),
            color: NSColor(srgbRed: 0.78, green: 0.95, blue: 1.0, alpha: 0.94),
            lineWidth: 3.4 * s
        )
        wireBlue.opacity = 0

        let wirePurpleOuter = makeWireframeStrokeLayer(
            frame: rootBounds,
            path: Self.ellipseArcPath(
                size: size,
                cx: IconSpec.purpleCenterX,
                cyTop: IconSpec.purpleCenterYTop,
                rx: IconSpec.purpleOuterWidth * 0.5,
                ry: IconSpec.purpleOuterHeight * 0.5,
                startDegTop: 225,
                sweepDegClockwiseTop: 360
            ),
            color: NSColor(srgbRed: 0.95, green: 0.82, blue: 1.0, alpha: 0.94),
            lineWidth: 3.2 * s
        )
        wirePurpleOuter.opacity = 0

        let wirePurpleInner = makeWireframeStrokeLayer(
            frame: rootBounds,
            path: Self.ellipseArcPath(
                size: size,
                cx: IconSpec.purpleCenterX,
                cyTop: IconSpec.purpleCenterYTop,
                rx: IconSpec.purpleInnerWidth * 0.5,
                ry: IconSpec.purpleInnerHeight * 0.5,
                startDegTop: 45,
                sweepDegClockwiseTop: 360
            ),
            color: NSColor(srgbRed: 0.92, green: 0.76, blue: 1.0, alpha: 0.86),
            lineWidth: 2.8 * s
        )
        wirePurpleInner.opacity = 0

        let wireMint = makeWireframeStrokeLayer(
            frame: rootBounds,
            path: Self.ellipseArcPath(
                size: size,
                cx: IconSpec.mintCenterX,
                cyTop: IconSpec.mintCenterYTop,
                rx: IconSpec.mintFaceWidth * 0.5,
                ry: IconSpec.mintFaceHeight * 0.5,
                startDegTop: 225,
                sweepDegClockwiseTop: 360
            ),
            color: NSColor(srgbRed: 0.82, green: 0.99, blue: 0.93, alpha: 0.94),
            lineWidth: 3.2 * s
        )
        wireMint.opacity = 0

        wireHost.addSublayer(wireBlue)
        wireHost.addSublayer(wirePurpleOuter)
        wireHost.addSublayer(wirePurpleInner)
        wireHost.addSublayer(wireMint)
        emblemContent.addSublayer(wireHost)
        wireframeLayer = wireHost
        wireBlueLayer = wireBlue
        wirePurpleOuterLayer = wirePurpleOuter
        wirePurpleInnerLayer = wirePurpleInner
        wireMintLayer = wireMint

        // 2i. Post-landing & success sheen (masked to all 3 settled acrylic faces; container opacity == 0 at rest).
        let sheenContainer = CALayer()
        sheenContainer.frame = rootBounds
        sheenContainer.opacity = 0
        let sheenMask = CAShapeLayer()
        sheenMask.frame = rootBounds
        sheenMask.path = Self.acrylicFacesUnionPath(size: size)
        sheenMask.fillColor = NSColor.white.cgColor
        sheenMask.fillRule = .evenOdd
        sheenContainer.mask = sheenMask

        let sheen = CAGradientLayer()
        sheen.bounds = CGRect(
            origin: .zero,
            size: CGSize(width: plateRect.width * 0.72, height: plateRect.height * 1.95)
        )
        sheen.position = CGPoint(
            x: plateRect.minX - plateRect.width * 0.65,
            y: plateRect.midY
        )
        sheen.colors = [
            NSColor.white.withAlphaComponent(0.0).cgColor,
            NSColor.white.withAlphaComponent(0.09).cgColor,
            NSColor.white.withAlphaComponent(0.20).cgColor,
            NSColor.white.withAlphaComponent(0.09).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ]
        sheen.locations = [0.0, 0.25, 0.50, 0.75, 1.0]
        sheen.startPoint = CGPoint(x: 0.0, y: 0.5)
        sheen.endPoint = CGPoint(x: 1.0, y: 0.5)
        sheen.transform = CATransform3DMakeRotation(-28.0 * .pi / 180.0, 0, 0, 1)
        sheenContainer.addSublayer(sheen)
        emblemContent.addSublayer(sheenContainer)
        sheenContainerLayer = sheenContainer
        sheenMaskLayer = sheenMask
        sheenLayer = sheen

        let initialScale = (NSScreen.main?.backingScaleFactor ?? 2.0) * 1.95
        renderAcrylicTexturesIfNeeded(targetScale: initialScale)
    }

    // MARK: - Procedural CoreGraphics Matte Frosted Acrylic Textures

    private func renderAcrylicTexturesIfNeeded(targetScale: CGFloat) {
        // Render at the exact crisp resolution needed for this screen (2× on 1080p, 4× on Retina),
        // keeping GPU texture footprint light without losing any sharpness at 1.95× hero scale.
        let clampedScale = min(4.0, max(2.0, ceil(targetScale)))
        guard clampedScale > renderedTextureScale else { return }
        renderedTextureScale = clampedScale

        let size = Self.iconSize
        let s = size / IconSpec.canvasSize
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
            CGColor(colorSpace: cs, components: [r, g, b, a]) ?? NSColor(srgbRed: r, green: g, blue: b, alpha: a).cgColor
        }

        func drawLinear(_ ctx: CGContext, stops: [(CGFloat, CGColor)], start: CGPoint, end: CGPoint) {
            let colors = stops.map { $0.1 } as CFArray
            let locations = stops.map { $0.0 }
            guard let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: locations) else { return }
            ctx.drawLinearGradient(
                gradient,
                start: start,
                end: end,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        func drawRadial(_ ctx: CGContext, stops: [(CGFloat, CGColor)], center: CGPoint, radius: CGFloat) {
            let colors = stops.map { $0.1 } as CFArray
            let locations = stops.map { $0.0 }
            guard let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: locations) else { return }
            ctx.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: radius,
                options: [.drawsAfterEndLocation]
            )
        }

        func renderImage(size ptSize: CGSize, _ draw: (CGContext) -> Void) -> CGImage? {
            let pxW = max(1, Int(ceil(ptSize.width * clampedScale)))
            let pxH = max(1, Int(ceil(ptSize.height * clampedScale)))
            guard let ctx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.scaleBy(x: clampedScale, y: clampedScale)
            draw(ctx)
            return ctx.makeImage()
        }

        func renderLayerImage(_ draw: (CGContext) -> Void) -> CGImage? {
            renderImage(size: CGSize(width: size, height: size), draw)
        }

        func assign(_ image: CGImage?, to layer: CALayer?) {
            guard let layer else { return }
            layer.contents = image
            layer.contentsScale = clampedScale
            layer.contentsGravity = .resize
            layer.minificationFilter = .trilinear
            layer.magnificationFilter = .linear
        }

        let blueFace = Self.blueFacePath(size: size)
        var blueReliefTransform = CGAffineTransform(translationX: 0, y: -IconSpec.blueReliefHeight * s)
        let blueRelief = blueFace.copy(using: &blueReliefTransform) ?? blueFace

        let purpleFace = Self.purpleFacePath(size: size)
        var purpleReliefTransform = CGAffineTransform(translationX: 0, y: -IconSpec.purpleReliefHeight * s)
        let purpleRelief = purpleFace.copy(using: &purpleReliefTransform) ?? purpleFace

        let mintFace = Self.mintFacePath(size: size)
        var mintReliefTransform = CGAffineTransform(translationX: 0, y: -IconSpec.mintReliefHeight * s)
        let mintRelief = mintFace.copy(using: &mintReliefTransform) ?? mintFace

        let yFromTop: (CGFloat) -> CGFloat = { (IconSpec.canvasSize - $0) * s }

        // Plate subtle radial ambient highlight
        assign(renderLayerImage { ctx in
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.196, 0.224, 0.408, 0.22)),
                    (1.0, rgba(0.196, 0.224, 0.408, 0.0))
                ],
                center: CGPoint(x: IconSpec.plateCenterX * s, y: yFromTop(472)),
                radius: 360 * s
            )
        }, to: plateAmbientLayer)

        // Light & short external glows (~30px in 1024px space), knocked out cleanly inside the solid silhouette
        func makeGlowImage(path: CGPath, primary: CGColor, primaryBlur: CGFloat, secondary: CGColor?, secondaryBlur: CGFloat, evenOdd: Bool = false) -> CGImage? {
            renderLayerImage { ctx in
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: primaryBlur, color: primary)
                ctx.setFillColor(rgba(0.08, 0.11, 0.26, 1.0))
                ctx.addPath(path)
                ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                ctx.restoreGState()

                if let secondary {
                    ctx.saveGState()
                    ctx.setShadow(offset: .zero, blur: secondaryBlur, color: secondary)
                    ctx.setFillColor(rgba(0.08, 0.11, 0.26, 1.0))
                    ctx.addPath(path)
                    ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                    ctx.restoreGState()
                }

                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.addPath(path)
                ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                ctx.restoreGState()
            }
        }

        assign(makeGlowImage(
            path: blueFace,
            primary: rgba(0.09, 0.72, 0.98, 0.44),
            primaryBlur: 32 * s,
            secondary: rgba(0.16, 0.80, 1.00, 0.24),
            secondaryBlur: 14 * s
        ), to: blueExternalGlowLayer)

        assign(makeGlowImage(
            path: purpleFace,
            primary: rgba(0.75, 0.34, 0.98, 0.44),
            primaryBlur: 28 * s,
            secondary: rgba(0.82, 0.42, 1.00, 0.22),
            secondaryBlur: 12 * s,
            evenOdd: true
        ), to: purpleExternalGlowLayer)

        assign(makeGlowImage(
            path: mintFace,
            primary: rgba(0.45, 0.88, 0.78, 0.16),
            primaryBlur: 18 * s,
            secondary: nil,
            secondaryBlur: 0
        ), to: mintExternalGlowLayer)

        // Grounding 6px downward contact shadows (`#03091D`)
        func makeContactShadowImage(path: CGPath, alpha: CGFloat, evenOdd: Bool = false) -> CGImage? {
            renderLayerImage { ctx in
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -8 * s),
                    blur: 16 * s,
                    color: rgba(0.008, 0.024, 0.090, alpha)
                )
                ctx.setFillColor(rgba(0.008, 0.024, 0.090, 1.0))
                ctx.addPath(path)
                ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                ctx.restoreGState()
            }
        }

        assign(makeContactShadowImage(path: blueRelief, alpha: 0.78), to: blueContactShadowLayer)
        assign(makeContactShadowImage(path: purpleRelief, alpha: 0.80, evenOdd: true), to: purpleContactShadowLayer)
        assign(makeContactShadowImage(path: mintRelief, alpha: 0.86), to: mintContactShadowLayer)

        // Blue 12px shallow relief
        assign(renderLayerImage { ctx in
            ctx.addPath(blueRelief)
            ctx.clip()
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.08, 0.54, 0.86, 1.0)),
                    (0.48, rgba(0.01, 0.49, 0.84, 1.0)),
                    (0.90, rgba(0.00, 0.48, 0.83, 1.0)),
                    (1.0, rgba(0.06, 0.58, 0.88, 1.0))
                ],
                start: CGPoint(x: 340 * s, y: yFromTop(230)),
                end: CGPoint(x: 660 * s, y: yFromTop(789))
            )
        }, to: blueReliefLayer)

        // Blue matte frosted acrylic body
        assign(renderLayerImage { ctx in
            ctx.addPath(blueFace)
            ctx.clip()
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.24, 0.72, 0.96, 1.0)),
                    (0.28, rgba(0.14, 0.62, 0.91, 1.0)),
                    (0.58, rgba(0.09, 0.55, 0.87, 1.0)),
                    (0.85, rgba(0.10, 0.57, 0.89, 1.0)),
                    (1.0, rgba(0.14, 0.64, 0.92, 1.0))
                ],
                start: CGPoint(x: 260 * s, y: yFromTop(245)),
                end: CGPoint(x: 745 * s, y: yFromTop(755))
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.46, 0.88, 1.00, 0.36)),
                    (0.45, rgba(0.28, 0.76, 0.96, 0.16)),
                    (1.0, rgba(0.28, 0.76, 0.96, 0.0))
                ],
                center: CGPoint(x: 345 * s, y: yFromTop(310)),
                radius: 340 * s
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.02, 0.32, 0.65, 0.0)),
                    (0.67, rgba(0.02, 0.32, 0.65, 0.0)),
                    (0.70, rgba(0.22, 0.74, 0.98, 0.30)),
                    (0.74, rgba(0.26, 0.76, 0.96, 0.12)),
                    (0.81, rgba(0.04, 0.44, 0.80, 0.06)),
                    (0.91, rgba(0.26, 0.78, 0.98, 0.10)),
                    (0.97, rgba(0.46, 0.89, 1.00, 0.28)),
                    (1.0, rgba(0.56, 0.93, 1.00, 0.44))
                ],
                center: CGPoint(x: IconSpec.blueCenterX * s, y: yFromTop(IconSpec.blueCenterYTop)),
                radius: 277.0 * s
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.28, 0.80, 0.98, 0.24)),
                    (1.0, rgba(0.28, 0.80, 0.98, 0.0))
                ],
                center: CGPoint(x: 505 * s, y: yFromTop(775)),
                radius: 210 * s
            )
        }, to: blueBodyLayer)

        // Blue edge-concentrated translucent frosted bevel + subtle violet neighbor bounce
        let ringBevelSteps: [(CGFloat, CGFloat)] = [(22, 0.10), (13, 0.18), (7, 0.32), (3.2, 0.56)]
        assign(renderLayerImage { ctx in
            ctx.addPath(blueFace)
            ctx.clip()
            for (width, opacity) in ringBevelSteps {
                ctx.saveGState()
                let strokePath = blueFace.copy(strokingWithWidth: width * s, lineCap: .round, lineJoin: .round, miterLimit: 4)
                ctx.addPath(strokePath)
                ctx.clip()
                drawLinear(
                    ctx,
                    stops: [
                        (0.0, rgba(0.62, 0.95, 1.00, min(1.0, 0.86 * opacity / 0.5))),
                        (0.32, rgba(0.44, 0.86, 1.00, min(1.0, 0.44 * opacity / 0.5))),
                        (0.62, rgba(0.16, 0.66, 0.94, min(1.0, 0.22 * opacity / 0.5))),
                        (1.0, rgba(0.38, 0.84, 1.00, min(1.0, 0.44 * opacity / 0.5)))
                    ],
                    start: CGPoint(x: 310 * s, y: yFromTop(225)),
                    end: CGPoint(x: 710 * s, y: yFromTop(775))
                )
                ctx.restoreGState()
            }
            var downShift = CGAffineTransform(translationX: 0, y: -2.0 * s)
            if let shifted = blueFace.copy(using: &downShift) {
                ctx.saveGState()
                let rimPath = CGMutablePath()
                rimPath.addRect(CGRect(origin: .zero, size: CGSize(width: size, height: size)))
                rimPath.addPath(shifted)
                ctx.addPath(rimPath)
                ctx.clip(using: .evenOdd)
                ctx.setFillColor(rgba(0.66, 0.96, 1.0, 0.46))
                ctx.fill(CGRect(origin: .zero, size: CGSize(width: size, height: size)))
                ctx.restoreGState()
            }
            let neighborArc = Self.ellipseArcPath(
                size: size,
                cx: IconSpec.blueCenterX,
                cyTop: IconSpec.blueCenterYTop,
                rx: IconSpec.blueRadiusX - IconSpec.blueStrokeWidth * 0.5 + 1.5,
                ry: IconSpec.blueRadiusY - IconSpec.blueStrokeWidth * 0.5 + 1.5,
                startDegTop: 292,
                sweepDegClockwiseTop: 46
            )
            ctx.saveGState()
            ctx.addPath(neighborArc)
            ctx.setStrokeColor(rgba(0.561, 0.447, 0.933, 0.18))
            ctx.setLineWidth(3.0 * s)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }, to: blueBevelLayer)

        // Purple 12px shallow relief
        assign(renderLayerImage { ctx in
            ctx.addPath(purpleRelief)
            ctx.clip(using: .evenOdd)
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.49, 0.17, 0.79, 1.0)),
                    (0.55, rgba(0.52, 0.16, 0.79, 1.0)),
                    (1.0, rgba(0.64, 0.22, 0.90, 1.0))
                ],
                start: CGPoint(x: 420 * s, y: yFromTop(345)),
                end: CGPoint(x: 590 * s, y: yFromTop(672))
            )
        }, to: purpleReliefLayer)

        // Purple matte frosted acrylic body
        assign(renderLayerImage { ctx in
            ctx.addPath(purpleFace)
            ctx.clip(using: .evenOdd)
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.82, 0.39, 0.96, 1.0)),
                    (0.26, rgba(0.71, 0.29, 0.90, 1.0)),
                    (0.56, rgba(0.67, 0.26, 0.87, 1.0)),
                    (0.80, rgba(0.69, 0.29, 0.90, 1.0)),
                    (1.0, rgba(0.74, 0.32, 0.93, 1.0))
                ],
                start: CGPoint(x: 365 * s, y: yFromTop(355)),
                end: CGPoint(x: 635 * s, y: yFromTop(650))
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.93, 0.58, 1.00, 0.38)),
                    (0.55, rgba(0.85, 0.44, 0.96, 0.14)),
                    (1.0, rgba(0.85, 0.44, 0.96, 0.0))
                ],
                center: CGPoint(x: 415 * s, y: yFromTop(388)),
                radius: 215 * s
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.45, 0.14, 0.68, 0.0)),
                    (0.50, rgba(0.45, 0.14, 0.68, 0.22)),
                    (0.54, rgba(0.82, 0.50, 0.98, 0.38)),
                    (0.60, rgba(0.84, 0.46, 0.96, 0.14)),
                    (0.70, rgba(0.65, 0.24, 0.85, 0.05)),
                    (0.89, rgba(0.86, 0.50, 0.97, 0.08)),
                    (0.96, rgba(0.91, 0.60, 0.99, 0.28)),
                    (1.0, rgba(0.95, 0.72, 1.00, 0.44))
                ],
                center: CGPoint(x: IconSpec.purpleCenterX * s, y: yFromTop(IconSpec.purpleCenterYTop)),
                radius: 160 * s
            )
        }, to: purpleBodyLayer)

        // Purple edge-concentrated translucent frosted bevel + subtle cyan neighbor bounce
        assign(renderLayerImage { ctx in
            ctx.addPath(purpleFace)
            ctx.clip(using: .evenOdd)
            for (width, opacity) in ringBevelSteps {
                ctx.saveGState()
                let strokePath = purpleFace.copy(strokingWithWidth: width * s, lineCap: .round, lineJoin: .round, miterLimit: 4)
                ctx.addPath(strokePath)
                ctx.clip()
                drawLinear(
                    ctx,
                    stops: [
                        (0.0, rgba(0.96, 0.72, 1.00, min(1.0, 0.90 * opacity / 0.5))),
                        (0.32, rgba(0.87, 0.56, 0.98, min(1.0, 0.44 * opacity / 0.5))),
                        (0.68, rgba(0.68, 0.30, 0.88, min(1.0, 0.24 * opacity / 0.5))),
                        (1.0, rgba(0.88, 0.50, 0.98, min(1.0, 0.48 * opacity / 0.5)))
                    ],
                    start: CGPoint(x: 375 * s, y: yFromTop(345)),
                    end: CGPoint(x: 630 * s, y: yFromTop(660))
                )
                ctx.restoreGState()
            }
            var downShift = CGAffineTransform(translationX: 0, y: -2.0 * s)
            if let shifted = purpleFace.copy(using: &downShift) {
                ctx.saveGState()
                let rimPath = CGMutablePath()
                rimPath.addRect(CGRect(origin: .zero, size: CGSize(width: size, height: size)))
                rimPath.addPath(shifted)
                ctx.addPath(rimPath)
                ctx.clip(using: .evenOdd)
                ctx.setFillColor(rgba(0.96, 0.74, 1.0, 0.46))
                ctx.fill(CGRect(origin: .zero, size: CGSize(width: size, height: size)))
                ctx.restoreGState()
            }
            let neighborArc = Self.ellipseArcPath(
                size: size,
                cx: IconSpec.purpleCenterX,
                cyTop: IconSpec.purpleCenterYTop,
                rx: IconSpec.purpleOuterWidth * 0.5 - 1.5,
                ry: IconSpec.purpleOuterHeight * 0.5 - 1.5,
                startDegTop: 215,
                sweepDegClockwiseTop: 48
            )
            ctx.saveGState()
            ctx.addPath(neighborArc)
            ctx.setStrokeColor(rgba(0.60, 0.64, 0.996, 0.16))
            ctx.setLineWidth(2.6 * s)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }, to: purpleBevelLayer)

        // Mint rigid 3D matte frosted acrylic puck (relief + face + frosted rim composited in tight local bounds)
        let mintBounds = Self.mintBoundsRect(scale: s)
        let mintBevelSteps: [(CGFloat, CGFloat)] = [(10, 0.16), (5.0, 0.34), (2.2, 0.68)]
        assign(renderImage(size: mintBounds.size) { ctx in
            ctx.translateBy(x: -mintBounds.minX, y: -mintBounds.minY)

            // 1. 10.4px shallow relief sidewall
            ctx.saveGState()
            ctx.addPath(mintRelief)
            ctx.clip()
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.45, 0.83, 0.73, 1.0)),
                    (0.55, rgba(0.30, 0.76, 0.66, 1.0)),
                    (1.0, rgba(0.28, 0.75, 0.65, 1.0))
                ],
                start: CGPoint(x: 310 * s, y: yFromTop(IconSpec.mintFaceYTop)),
                end: CGPoint(x: 365 * s, y: yFromTop(IconSpec.mintFaceYTop + IconSpec.mintFaceHeight + IconSpec.mintReliefHeight))
            )
            ctx.restoreGState()

            // 2. Matte frosted mint top face
            ctx.saveGState()
            ctx.addPath(mintFace)
            ctx.clip()
            drawLinear(
                ctx,
                stops: [
                    (0.0, rgba(0.64, 0.93, 0.85, 1.0)),
                    (0.30, rgba(0.50, 0.85, 0.77, 1.0)),
                    (0.72, rgba(0.41, 0.78, 0.70, 1.0)),
                    (1.0, rgba(0.48, 0.85, 0.76, 1.0))
                ],
                start: CGPoint(x: (IconSpec.mintFaceX + 14) * s, y: yFromTop(IconSpec.mintFaceYTop + 2)),
                end: CGPoint(x: (IconSpec.mintFaceX + IconSpec.mintFaceWidth - 14) * s, y: yFromTop(IconSpec.mintFaceYTop + IconSpec.mintFaceHeight - 2))
            )
            drawRadial(
                ctx,
                stops: [
                    (0.0, rgba(0.78, 0.98, 0.92, 0.30)),
                    (1.0, rgba(0.78, 0.98, 0.92, 0.0))
                ],
                center: CGPoint(x: (IconSpec.mintCenterX - 20) * s, y: yFromTop(IconSpec.mintCenterYTop - 24)),
                radius: 62 * s
            )

            // 3. Edge-concentrated frosted rim
            for (width, opacity) in mintBevelSteps {
                ctx.saveGState()
                let strokePath = mintFace.copy(strokingWithWidth: width * s, lineCap: .round, lineJoin: .round, miterLimit: 4)
                ctx.addPath(strokePath)
                ctx.clip()
                drawLinear(
                    ctx,
                    stops: [
                        (0.0, rgba(0.80, 0.98, 0.93, min(1.0, 0.82 * opacity / 0.6))),
                        (0.42, rgba(0.64, 0.91, 0.84, min(1.0, 0.36 * opacity / 0.6))),
                        (0.78, rgba(0.38, 0.80, 0.71, min(1.0, 0.24 * opacity / 0.6))),
                        (1.0, rgba(0.66, 0.96, 0.89, min(1.0, 0.44 * opacity / 0.6)))
                    ],
                    start: CGPoint(x: (IconSpec.mintFaceX + 8) * s, y: yFromTop(IconSpec.mintFaceYTop)),
                    end: CGPoint(x: (IconSpec.mintFaceX + IconSpec.mintFaceWidth - 8) * s, y: yFromTop(IconSpec.mintFaceYTop + IconSpec.mintFaceHeight))
                )
                ctx.restoreGState()
            }
            ctx.restoreGState()
        }, to: mintPuckLayer)
    }

    private func updateVectorBackingScale(multiplier: CGFloat) {
        backingScaleMultiplier = max(1.0, multiplier)
        let baseScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let targetScale = baseScale * backingScaleMultiplier

        renderAcrylicTexturesIfNeeded(targetScale: targetScale)

        func applyScale(to layer: CALayer) {
            if layer.contents == nil {
                layer.contentsScale = targetScale
            }
            if let mask = layer.mask {
                applyScale(to: mask)
            }
            layer.sublayers?.forEach(applyScale)
        }
        applyScale(to: vectorHostLayer)
    }

    private func makeRevealMaskLayer(
        frame: CGRect,
        path: CGPath,
        lineWidth: CGFloat
    ) -> CAShapeLayer {
        let mask = CAShapeLayer()
        mask.frame = frame
        mask.path = path
        mask.fillColor = nil
        mask.strokeColor = NSColor.white.cgColor
        mask.lineWidth = lineWidth
        mask.lineCap = .round
        mask.lineJoin = .round
        mask.strokeEnd = 1.0
        return mask
    }

    private func makeWireframeStrokeLayer(
        frame: CGRect,
        path: CGPath,
        color: NSColor,
        lineWidth: CGFloat
    ) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.frame = frame
        shape.path = path
        shape.fillColor = nil
        shape.strokeColor = color.cgColor
        shape.lineWidth = lineWidth
        shape.lineCap = .round
        shape.lineJoin = .round
        return shape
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
        // Classic Apple "fast-in, velvety long-tail stop" deceleration curve:
        // launches decisively (~47% in first 10%), then glides smoothly through the final ~40° -> 0° without stopping early.
        let appleDecelCurve = CAMediaTimingFunction(controlPoints: 0.09, 0.78, 0.36, 1.0)
        let contractCurve = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.20, 1.0)
        let flightCurve = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.18, 1.0)
        let s = Self.iconSize / IconSpec.canvasSize

        let introStart = now + introDelay * slowScale
        let contractDuration: CFTimeInterval = 1.05
        // ~50% visible contraction under `contractCurve` + overscan.
        let draftStart = introStart + (stageBounds != nil ? 0.38 : 0.0) * slowScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        vectorHostLayer.isHidden = false
        vectorHostLayer.opacity = 1
        iconShadowLayer.opacity = 1
        CATransaction.commit()

        // Act 1 -> Act 2 Hero Flight:
        // Holds dead-center at `heroScale` while Act 1 completes, then glides up smoothly
        // with a zero-overshoot S-curve to identity.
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

        // Phase 1: Deep indigo canvas contracts smoothly into the exact R191 icon plate.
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
            } else {
                addFadeIn(to: squircleLayer, beginTime: introStart, duration: 0.44, curve: smoothCurve, speed: speed, key: "welcome.sqFade")
                let sqPop = WelcomeMotion.spring(keyPath: "transform", mass: 1.1, stiffness: 105, damping: 17)
                sqPop.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.84, dy: -4, for: squircleLayer))
                sqPop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                sqPop.beginTime = introStart
                sqPop.fillMode = .backwards
                squircleLayer.add(sqPop, forKey: "welcome.sqPop")
            }
        }

        // Plate elevation shadow & subtle ambient light emerge as the plate takes shape.
        addFadeIn(
            to: iconShadowLayer,
            beginTime: introStart + (stageBounds != nil ? 0.44 : 0.0) * slowScale,
            duration: 0.58,
            curve: smoothCurve,
            speed: speed,
            key: "welcome.shadowFade"
        )
        if let plateAmbientLayer {
            addFadeIn(
                to: plateAmbientLayer,
                beginTime: introStart + (stageBounds != nil ? 0.48 : 0.08) * slowScale,
                duration: 0.52,
                curve: smoothCurve,
                speed: speed,
                key: "welcome.plateAmbientFade"
            )
        }

        // Phase 2: Architectural drafting blueprint sketches in (~50% into contraction), then fades away.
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

        // Phase 3: Exact-silhouette core wireframes trace the final acrylic contours with Apple fast-in deceleration,
        // then dissolve seamlessly as the frosted acrylic rings sweep over them (Mint dissolves before the capstone drop).
        let wireStart = draftStart + 0.16 * slowScale
        if let wireframeLayer {
            let wireHostEnvelope = CAKeyframeAnimation(keyPath: "opacity")
            wireHostEnvelope.values = [0.0, 1.0, 1.0, 0.0]
            wireHostEnvelope.keyTimes = [0.0, 0.05, 0.92, 1.0]
            wireHostEnvelope.duration = 1.38
            wireHostEnvelope.beginTime = wireStart
            wireHostEnvelope.fillMode = .backwards
            wireHostEnvelope.speed = speed
            wireframeLayer.add(wireHostEnvelope, forKey: "welcome.wireHostOpacity")
        }

        if let wireBlueLayer {
            addWireframeTraceAndMelt(
                to: wireBlueLayer,
                beginTime: wireStart,
                traceDuration: 0.46,
                totalDuration: 1.28,
                fadeOutStartFraction: 0.50,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.wireBlue"
            )
        }
        if let wirePurpleOuterLayer {
            addWireframeTraceAndMelt(
                to: wirePurpleOuterLayer,
                beginTime: wireStart + 0.10 * slowScale,
                traceDuration: 0.44,
                totalDuration: 1.26,
                fadeOutStartFraction: 0.52,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.wirePurpleOuter"
            )
        }
        if let wirePurpleInnerLayer {
            addWireframeTraceAndMelt(
                to: wirePurpleInnerLayer,
                beginTime: wireStart + 0.12 * slowScale,
                traceDuration: 0.40,
                totalDuration: 1.22,
                fadeOutStartFraction: 0.52,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.wirePurpleInner"
            )
        }
        if let wireMintLayer {
            addWireframeTraceAndMelt(
                to: wireMintLayer,
                beginTime: wireStart + 0.06 * slowScale,
                traceDuration: 0.34,
                totalDuration: 1.27,
                fadeOutStartFraction: 0.64,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.wireMint"
            )
        }

        // Phase 4: Blue & Purple acrylic ring sweeps with Apple's signature fast-in, long velvety stop
        // (`appleDecelCurve`) and true semicircular round caps on both top faces and 12px shallow reliefs.
        let colorStart = draftStart + 0.78 * slowScale // 1.41s
        let glowStart = draftStart + 1.48 * slowScale  // 2.11s
        let blueSweepDuration: CFTimeInterval = 0.82   // 1.41s -> 2.23s

        if let blueFaceRevealMaskLayer {
            addRevealSweep(
                to: blueFaceRevealMaskLayer,
                beginTime: colorStart,
                duration: blueSweepDuration,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.blueFaceRevealSweep"
            )
        }
        if let blueReliefRevealMaskLayer {
            addRevealSweep(
                to: blueReliefRevealMaskLayer,
                beginTime: colorStart,
                duration: blueSweepDuration,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.blueReliefRevealSweep"
            )
        }
        if let blueShadowRevealMaskLayer {
            // Lagged sweep keeps the soft contact shadow tucked strictly behind the advancing round cap.
            addRevealSweep(
                to: blueShadowRevealMaskLayer,
                beginTime: colorStart + 0.07 * slowScale,
                duration: blueSweepDuration - 0.05,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.blueShadowRevealSweep"
            )
        }
        if let blueBodyLayer {
            addFadeIn(to: blueBodyLayer, beginTime: colorStart, duration: 0.18, curve: appleDecelCurve, speed: speed, key: "welcome.blueBodyFade")
        }
        if let blueBevelLayer {
            addFadeIn(
                to: blueBevelLayer,
                beginTime: colorStart + 0.08 * slowScale,
                duration: 0.36,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.blueBevelFade"
            )
        }
        if let blueReliefLayer {
            addReliefExtrusion(
                to: blueReliefLayer,
                liftDistance: IconSpec.blueReliefHeight * s,
                beginTime: colorStart + 0.06 * slowScale,
                duration: blueSweepDuration - 0.06,
                fadeDuration: 0.24,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.blueRelief"
            )
        }
        if let blueContactShadowLayer {
            addFadeIn(
                to: blueContactShadowLayer,
                beginTime: colorStart + 0.22 * slowScale,
                duration: 0.56,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.blueContactShadow"
            )
        }

        // Inner Purple Ring materialization (staggered +0.11s behind Blue, twin round caps kiss & fuse seamlessly)
        let purpleColorStart = colorStart + 0.11 * slowScale // 1.52s
        let purpleSweepDuration: CFTimeInterval = 0.78       // 1.52s -> 2.30s
        if let purpleFaceRevealMaskLayer {
            addRevealSweep(
                to: purpleFaceRevealMaskLayer,
                beginTime: purpleColorStart,
                duration: purpleSweepDuration,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.purpleFaceRevealSweep"
            )
        }
        if let purpleReliefRevealMaskLayer {
            addRevealSweep(
                to: purpleReliefRevealMaskLayer,
                beginTime: purpleColorStart,
                duration: purpleSweepDuration,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.purpleReliefRevealSweep"
            )
        }
        if let purpleShadowRevealMaskLayer {
            addRevealSweep(
                to: purpleShadowRevealMaskLayer,
                beginTime: purpleColorStart + 0.08 * slowScale,
                duration: purpleSweepDuration - 0.05,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.purpleShadowRevealSweep"
            )
        }
        if let purpleBodyLayer {
            addFadeIn(to: purpleBodyLayer, beginTime: purpleColorStart, duration: 0.18, curve: appleDecelCurve, speed: speed, key: "welcome.purpleBodyFade")
        }
        if let purpleBevelLayer {
            addFadeIn(
                to: purpleBevelLayer,
                beginTime: purpleColorStart + 0.08 * slowScale,
                duration: 0.36,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.purpleBevelFade"
            )
        }
        if let purpleReliefLayer {
            addReliefExtrusion(
                to: purpleReliefLayer,
                liftDistance: IconSpec.purpleReliefHeight * s,
                beginTime: purpleColorStart + 0.06 * slowScale,
                duration: purpleSweepDuration - 0.06,
                fadeDuration: 0.24,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.purpleRelief"
            )
        }
        if let purpleContactShadowLayer {
            addFadeIn(
                to: purpleContactShadowLayer,
                beginTime: purpleColorStart + 0.26 * slowScale,
                duration: 0.52,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.purpleContactShadow"
            )
        }

        // Phase 5: Light & short external glow around Blue & Purple rings + sculptural reflection
        // masked STRICTLY to the Blue & Purple rings (never flashes a ghost disc in the empty Mint pocket).
        if let blueExternalGlowLayer {
            addGentleHaloBloom(
                to: blueExternalGlowLayer,
                beginTime: glowStart,
                duration: 0.54,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.blueGlow"
            )
        }
        if let purpleExternalGlowLayer {
            addGentleHaloBloom(
                to: purpleExternalGlowLayer,
                beginTime: glowStart + 0.07 * slowScale,
                duration: 0.54,
                curve: appleDecelCurve,
                speed: speed,
                prefix: "welcome.purpleGlow"
            )
        }
        playFormingReflectionSweep(beginTime: glowStart - 0.01 * slowScale, duration: 0.68, speed: speed)

        // Phase 6: Mint acrylic puck capstone drop (+50% unhurried damped physics spring: ~1.31s, zeta ≈ 0.804).
        // Mirrors the classic `dotGroup` architecture: one tight rigid 3D puck centered on its own anchorPoint
        // gliding cleanly from above (`dy = 220 * s ≈ 31pt`) into an empty, ghost-free pocket, settling right
        // before Act 2 Hero Flight (`3.60s`) with zero jump or double-edge flicker.
        let dotDropStart = draftStart + 1.61 * slowScale // 2.24s
        if let mintPuckLayer {
            let mintFade = CABasicAnimation(keyPath: "opacity")
            mintFade.fromValue = Float(0.0)
            mintFade.toValue = mintPuckLayer.opacity
            mintFade.duration = 0.26
            mintFade.beginTime = dotDropStart
            mintFade.fillMode = .backwards
            mintFade.timingFunction = appleDecelCurve
            mintFade.speed = speed

            let mintDrop = WelcomeMotion.spring(keyPath: "transform", mass: 1.65, stiffness: 90, damping: 19.6)
            mintDrop.fromValue = NSValue(
                caTransform3D: WelcomeMotion.centeredTransform(scale: 0.90, dy: 220 * s, for: mintPuckLayer)
            )
            mintDrop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            mintDrop.beginTime = dotDropStart
            mintDrop.fillMode = .backwards

            mintPuckLayer.add(mintFade, forKey: "welcome.mintFade")
            mintPuckLayer.add(mintDrop, forKey: "welcome.mintDrop")
        }
        if let mintContactShadowLayer {
            addFadeIn(
                to: mintContactShadowLayer,
                beginTime: dotDropStart + 0.34 * slowScale,
                duration: 0.54,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.mintContactShadow"
            )
        }
        if let mintExternalGlowLayer {
            addFadeIn(
                to: mintExternalGlowLayer,
                beginTime: dotDropStart + 0.52 * slowScale,
                duration: 0.54,
                curve: appleDecelCurve,
                speed: speed,
                key: "welcome.mintGlow"
            )
        }

        // Phase 7: After landing at resting size, sweep a refined frosted highlight across all 3 settled pieces.
        let landedAt = flightDelay + flightDuration
        playSheenSweep(delay: landedAt + 0.10, duration: 1.15, tint: .white, peakAlpha: 0.17)
    }

    private func addRevealSweep(
        to mask: CAShapeLayer,
        beginTime: CFTimeInterval,
        duration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        speed: Float,
        key: String
    ) {
        let sweep = CABasicAnimation(keyPath: "strokeEnd")
        sweep.fromValue = 0.0
        sweep.toValue = 1.0
        sweep.duration = duration
        sweep.beginTime = beginTime
        sweep.fillMode = .backwards
        sweep.timingFunction = curve
        sweep.speed = speed
        mask.add(sweep, forKey: key)
    }

    private func addFadeIn(
        to layer: CALayer,
        beginTime: CFTimeInterval,
        duration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        speed: Float,
        key: String
    ) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(0.0)
        fade.toValue = layer.opacity
        fade.duration = duration
        fade.beginTime = beginTime
        fade.fillMode = .backwards
        fade.timingFunction = curve
        fade.speed = speed
        layer.add(fade, forKey: key)
    }

    private func addWireframeTraceAndMelt(
        to shape: CAShapeLayer,
        beginTime: CFTimeInterval,
        traceDuration: CFTimeInterval,
        totalDuration: CFTimeInterval,
        fadeOutStartFraction: Double,
        curve: CAMediaTimingFunction,
        speed: Float,
        prefix: String
    ) {
        let trace = CABasicAnimation(keyPath: "strokeEnd")
        trace.fromValue = 0.0
        trace.toValue = 1.0
        trace.duration = traceDuration
        trace.beginTime = beginTime
        trace.fillMode = .backwards
        trace.timingFunction = curve
        trace.speed = speed

        let envelope = CAKeyframeAnimation(keyPath: "opacity")
        envelope.values = [0.0, 1.0, 1.0, 0.0]
        envelope.keyTimes = [0.0, 0.08, NSNumber(value: fadeOutStartFraction), 1.0]
        envelope.duration = totalDuration
        envelope.beginTime = beginTime
        envelope.fillMode = .backwards
        envelope.speed = speed

        shape.add(trace, forKey: "\(prefix).trace")
        shape.add(envelope, forKey: "\(prefix).opacity")
    }

    private func addReliefExtrusion(
        to layer: CALayer,
        liftDistance: CGFloat,
        beginTime: CFTimeInterval,
        duration: CFTimeInterval,
        fadeDuration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        speed: Float,
        prefix: String
    ) {
        let extrude = CABasicAnimation(keyPath: "position.y")
        extrude.fromValue = layer.position.y + liftDistance
        extrude.toValue = layer.position.y
        extrude.duration = duration
        extrude.beginTime = beginTime
        extrude.fillMode = .backwards
        extrude.timingFunction = curve
        extrude.speed = speed

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(0.0)
        fade.toValue = layer.opacity
        fade.duration = fadeDuration
        fade.beginTime = beginTime
        fade.fillMode = .backwards
        fade.timingFunction = curve
        fade.speed = speed

        layer.add(extrude, forKey: "\(prefix).extrude")
        layer.add(fade, forKey: "\(prefix).fade")
    }

    private func addGentleHaloBloom(
        to layer: CALayer,
        beginTime: CFTimeInterval,
        duration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        speed: Float,
        prefix: String
    ) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(0.0)
        fade.toValue = layer.opacity
        fade.duration = duration
        fade.beginTime = beginTime
        fade.fillMode = .backwards
        fade.timingFunction = curve
        fade.speed = speed

        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: WelcomeMotion.centeredTransform(scale: 0.97, dy: 0, for: layer))
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.duration = duration
        scale.beginTime = beginTime
        scale.fillMode = .backwards
        scale.timingFunction = curve
        scale.speed = speed

        layer.add(fade, forKey: "\(prefix).fade")
        layer.add(scale, forKey: "\(prefix).scale")
    }

    private func playFormingReflectionSweep(beginTime: CFTimeInterval, duration: CFTimeInterval, speed: Float) {
        guard !reduceMotion, let formingSheenContainerLayer, let formingSheenLayer else { return }
        formingSheenContainerLayer.removeAllAnimations()
        formingSheenLayer.removeAllAnimations()
        let s = Self.iconSize / IconSpec.canvasSize
        let plateRect = Self.plateRect(scale: s)

        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = plateRect.minX - plateRect.width * 0.52
        move.toValue = plateRect.maxX + plateRect.width * 0.52
        move.duration = duration
        move.beginTime = beginTime
        move.fillMode = .backwards
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
        move.speed = speed

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 0.85, 0.0]
        fade.keyTimes = [0.0, 0.24, 0.68, 1.0]
        fade.duration = duration
        fade.beginTime = beginTime
        fade.fillMode = .backwards
        fade.speed = speed

        formingSheenLayer.add(move, forKey: "welcome.formingSheenMove")
        formingSheenContainerLayer.add(fade, forKey: "welcome.formingSheenOpacity")
    }

    private func playSheenSweep(delay: CFTimeInterval, duration: CFTimeInterval, tint: NSColor, peakAlpha: CGFloat = 0.18) {
        guard !reduceMotion, let sheenContainerLayer, let sheenLayer else { return }
        sheenContainerLayer.removeAllAnimations()
        sheenLayer.removeAllAnimations()
        sheenLayer.colors = [
            tint.withAlphaComponent(0.0).cgColor,
            tint.withAlphaComponent(peakAlpha * 0.45).cgColor,
            tint.withAlphaComponent(peakAlpha).cgColor,
            tint.withAlphaComponent(peakAlpha * 0.45).cgColor,
            tint.withAlphaComponent(0.0).cgColor
        ]
        let start = CACurrentMediaTime() + delay / max(WelcomeMotion.previewSlowFactor, 0.05)
        let s = Self.iconSize / IconSpec.canvasSize
        let plateRect = Self.plateRect(scale: s)

        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = plateRect.minX - plateRect.width * 0.52
        move.toValue = plateRect.maxX + plateRect.width * 0.52
        move.duration = duration
        move.beginTime = start
        move.fillMode = .backwards
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
        move.speed = WelcomeMotion.speedMultiplier

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 0.85, 0.0]
        fade.keyTimes = [0.0, 0.22, 0.70, 1.0]
        fade.duration = duration
        fade.beginTime = start
        fade.fillMode = .backwards
        fade.speed = WelcomeMotion.speedMultiplier

        sheenLayer.add(move, forKey: "welcome.iconSheenMove")
        sheenContainerLayer.add(fade, forKey: "welcome.iconSheenOpacity")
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
        layer.mask?.removeAllAnimations()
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
