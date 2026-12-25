import AppKit
import QuartzCore

enum SnowRenderPacing: Equatable {
    case paused
    case peripheral30fps
    case full60fps
}

/// Lightweight click-through companion Metal view for foreground 3D-depth snowflakes floating in front of windows.
final class ForegroundSnowView: NSView {
    let metalLayer = CAMetalLayer()

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        metalLayer.opacity = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }
}

/// Single-simulation Metal snow canvas supporting 3D Depth Sandwich (behind + in front of windows),
/// EDR crystal sparkles, Wallpaper IBL, cursor wakes & window snow crests.
final class SnowCanvasView: NSView {
    var onRequestLiveWindowSync: (() -> Void)?

    private var simulation: SnowSimulation
    private let textures: [FlakeTexture]
    private let seed: UInt64
    private let windEpoch: CFTimeInterval
    private let particleCountOverride: Int?
    private let captureWallpaper: Bool
    private let metalLayer = CAMetalLayer()
    private let surfaceRenderer: MetalSnowSurfaceRenderer?
    private let frontRenderer: MetalSnowSurfaceRenderer?
    private weak var foregroundView: ForegroundSnowView?
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var lastWindowSyncTime: CFTimeInterval = 0
    private var lastLiveDragPoll: CFTimeInterval = 0
    private var prevCursorLocal: CGPoint?
    private(set) var pacing: SnowRenderPacing = .paused
    private(set) var layerMode: SnowLayerMode = .depth3D
    private var conserveEnergy = false
    private var supportsEDR = false
    private var stateGeneration: UInt64 = 0
    private var hasAppearedOnce = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(
        frame: NSRect,
        screen: NSScreen,
        textures: [FlakeTexture],
        metalContext: MetalSnowContext?,
        seed: UInt64,
        windEpoch: CFTimeInterval,
        particleCountOverride: Int? = nil,
        captureWallpaper: Bool = true
    ) {
        self.textures = textures
        self.seed = seed
        self.windEpoch = windEpoch
        self.particleCountOverride = particleCountOverride
        self.captureWallpaper = captureWallpaper
        self.supportsEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05

        let sim = SnowSimulation(
            width: frame.width,
            height: frame.height,
            worldOrigin: screen.frame.origin,
            textures: textures,
            seed: seed,
            particleCount: particleCountOverride
        )
        if !captureWallpaper {
            sim.layerMode = .behindWindows
            self.layerMode = .behindWindows
        }
        self.simulation = sim

        if let metalContext {
            self.surfaceRenderer = MetalSnowSurfaceRenderer(
                context: metalContext,
                initialCapacity: sim.maxInstanceCapacity
            )
            self.frontRenderer = captureWallpaper
                ? MetalSnowSurfaceRenderer(context: metalContext, initialCapacity: 128)
                : nil
        } else {
            self.surfaceRenderer = nil
            self.frontRenderer = nil
        }

        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        surfaceRenderer?.configure(layer: metalLayer, enableEDR: supportsEDR)
        if captureWallpaper {
            refreshWallpaper(for: screen)
        }
        metalLayer.opacity = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    func attachForegroundView(_ view: ForegroundSnowView) {
        foregroundView = view
        frontRenderer?.configure(layer: view.metalLayer, enableEDR: false)
        if pacing != .paused {
            updateDrawableMetrics()
            syncPlaneOpacities(animated: false)
        }
    }

    func setLayerMode(_ mode: SnowLayerMode, animated: Bool) {
        guard layerMode != mode else { return }
        layerMode = mode
        simulation.layerMode = mode
        if pacing != .paused {
            updateDrawableMetrics()
            stepAndRender(timestamp: CACurrentMediaTime())
            syncPlaneOpacities(animated: animated)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if pacing != .paused {
            updateDrawableMetrics()
            startDisplayLink()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let screen = window?.screen {
            supportsEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
        }
        if pacing != .paused {
            updateDrawableMetrics()
        }
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - simulation.width) > 0.5 || abs(bounds.height - simulation.height) > 0.5 {
            let origin = window?.frame.origin ?? simulation.worldOrigin
            let lightDir = simulation.lightDirection
            let newSim = SnowSimulation(
                width: bounds.width,
                height: bounds.height,
                worldOrigin: origin,
                textures: textures,
                seed: seed ^ UInt64(max(1, Int(bounds.width) * 13 + Int(bounds.height) * 7)),
                particleCount: particleCountOverride
            )
            newSim.lightDirection = lightDir
            newSim.layerMode = layerMode
            simulation = newSim
        }
        if pacing != .paused {
            updateDrawableMetrics()
        }
    }

    /// Celebratory upward snow vortex inside the interactive installer card when clicking Install.
    func triggerSwirlBurst() {
        let cx = bounds.midX
        let cy = bounds.midY
        let r = min(bounds.width, bounds.height) * 0.24
        simulation.fluid.splatJet(x: cx - r, y: cy + 28, vx: 180, vy: -260, radius: 56, strength: 1.25)
        simulation.fluid.splatJet(x: cx + r, y: cy + 18, vx: -180, vy: -260, radius: 56, strength: 1.25)
        simulation.fluid.splatJet(x: cx, y: cy + 54, vx: 0, vy: -310, radius: 68, strength: 1.35)
    }

    func updateWorldOrigin(_ origin: CGPoint) {
        simulation.worldOrigin = origin
    }

    func refreshWallpaper(for screen: NSScreen) {
        supportsEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
        guard let surfaceRenderer else { return }
        surfaceRenderer.requestWallpaperUpdate(for: screen) { [weak self] lightDir in
            guard let self else { return }
            self.simulation.lightDirection = lightDir
            self.frontRenderer?.syncIBL(from: surfaceRenderer)
        }
    }

    func updateDesktopWindows(_ windows: [DesktopWindowInfo]) {
        let now = CACurrentMediaTime()
        let dt = lastWindowSyncTime > 0 ? min(max(now - lastWindowSyncTime, 1.0 / 120.0), 0.5) : (1.0 / 30.0)
        lastWindowSyncTime = now
        simulation.updateDesktopWindows(windows, dt: CGFloat(dt))
    }

    func setEnergyConservation(_ enabled: Bool) {
        guard conserveEnergy != enabled else { return }
        conserveEnergy = enabled
        if pacing != .paused {
            updateDrawableMetrics()
            applyPreferredFrameRate()
        }
    }

    func setPacing(_ target: SnowRenderPacing, animated: Bool) {
        if pacing == target {
            if target == .paused && !animated && displayLink != nil {
                setLayerOpacityImmediate(metalLayer, 0.0)
                if let fgLayer = foregroundView?.metalLayer {
                    setLayerOpacityImmediate(fgLayer, 0.0)
                }
                stopDisplayLink()
            }
            return
        }

        let wasPaused = (pacing == .paused)
        pacing = target
        stateGeneration &+= 1
        let token = stateGeneration

        if target != .paused {
            guard window != nil else { return }
            updateDrawableMetrics()
            if wasPaused {
                lastTimestamp = 0
                prevCursorLocal = nil
                stepAndRender(timestamp: CACurrentMediaTime())
            }
            startDisplayLink()
            applyPreferredFrameRate()

            let firstReveal = !hasAppearedOnce
            hasAppearedOnce = true
            let duration: CFTimeInterval = firstReveal ? 0.60 : (animated ? 0.45 : (wasPaused ? 0.24 : 0.0))
            syncPlaneOpacities(animated: duration > 0, durationOverride: duration)
        } else {
            if animated, window != nil, displayLink != nil {
                animateLayerOpacity(metalLayer, to: 0.0, duration: 0.36)
                if let fgLayer = foregroundView?.metalLayer {
                    animateLayerOpacity(fgLayer, to: 0.0, duration: 0.36)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
                    guard let self, self.stateGeneration == token, self.pacing == .paused else { return }
                    self.stopDisplayLink()
                }
            } else {
                setLayerOpacityImmediate(metalLayer, 0.0)
                if let fgLayer = foregroundView?.metalLayer {
                    setLayerOpacityImmediate(fgLayer, 0.0)
                }
                stopDisplayLink()
            }
        }
    }

    private var usesBackPlane: Bool {
        layerMode == .behindWindows || layerMode == .depth3D || foregroundView == nil
    }

    private var usesFrontPlane: Bool {
        foregroundView != nil && (layerMode == .depth3D || layerMode == .aboveWindows)
    }

    private func syncPlaneOpacities(animated: Bool, durationOverride: CFTimeInterval = 0.28) {
        let backTarget: Float = usesBackPlane ? 1.0 : 0.0
        let frontTarget: Float = usesFrontPlane ? 1.0 : 0.0
        if animated {
            animateLayerOpacity(metalLayer, to: backTarget, duration: durationOverride)
            if let fgLayer = foregroundView?.metalLayer {
                animateLayerOpacity(fgLayer, to: frontTarget, duration: durationOverride)
            }
        } else {
            setLayerOpacityImmediate(metalLayer, backTarget)
            if let fgLayer = foregroundView?.metalLayer {
                setLayerOpacityImmediate(fgLayer, frontTarget)
            }
        }
    }

    private func updateDrawableMetrics() {
        let backing = window?.backingScaleFactor ?? 2.0
        let wantEDR = supportsEDR && !conserveEnergy && usesBackPlane
        surfaceRenderer?.setEDRMode(on: metalLayer, enabled: wantEDR)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if usesBackPlane {
            let targetScale: CGFloat = conserveEnergy
                ? min(backing, 1.20)
                : (wantEDR ? min(backing, 1.35) : min(backing, 1.50))
            metalLayer.contentsScale = targetScale
            let backSize = CGSize(
                width: max(1, round(bounds.width * targetScale)),
                height: max(1, round(bounds.height * targetScale))
            )
            if metalLayer.drawableSize != backSize {
                metalLayer.drawableSize = backSize
            }
        } else {
            // Release back-plane VRAM when running strictly in `Above Windows` mode.
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.drawableSize = CGSize(width: 1, height: 1)
        }

        if let fgLayer = foregroundView?.metalLayer {
            if usesFrontPlane {
                // SDR `.bgra8Unorm` at 1.25x scale keeps foreground bokeh & crystals crisp in ~9 MB instead of 52 MB.
                let fgScale = conserveEnergy ? min(backing, 1.05) : min(backing, 1.25)
                fgLayer.contentsScale = fgScale
                let fgSize = CGSize(
                    width: max(1, round(bounds.width * fgScale)),
                    height: max(1, round(bounds.height * fgScale))
                )
                if fgLayer.drawableSize != fgSize {
                    fgLayer.drawableSize = fgSize
                }
            } else {
                // Release front-plane VRAM completely when running in `Behind Windows` mode.
                fgLayer.drawableSize = CGSize(width: 1, height: 1)
            }
        }

        CATransaction.commit()
    }

    private func animateLayerOpacity(_ layer: CALayer, to target: Float, duration: CFTimeInterval) {
        let current = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = target
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = target
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "snowFade")
    }

    private func setLayerOpacityImmediate(_ layer: CALayer, _ target: Float) {
        layer.removeAnimation(forKey: "snowFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = target
        CATransaction.commit()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        displayLink = link
        applyPreferredFrameRate()
        link.add(to: .main, forMode: .common)
    }

    private func applyPreferredFrameRate() {
        guard let link = displayLink else { return }
        if conserveEnergy || pacing == .peripheral30fps {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        } else {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
        prevCursorLocal = nil
        if pacing == .paused {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.drawableSize = CGSize(width: 1, height: 1)
            foregroundView?.metalLayer.drawableSize = CGSize(width: 1, height: 1)
            CATransaction.commit()
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        stepAndRender(timestamp: link.timestamp)
    }

    private func stepAndRender(timestamp: CFTimeInterval) {
        let isFirstTick = (lastTimestamp == 0)
        let dt: CGFloat
        if isFirstTick {
            dt = (conserveEnergy || pacing == .peripheral30fps) ? (1.0 / 30.0) : (1.0 / 60.0)
        } else {
            dt = CGFloat(min(max(timestamp - lastTimestamp, 1.0 / 120.0), 1.0 / 15.0))
        }
        lastTimestamp = timestamp

        // Passive cursor aerodynamics (zero permissions, zero input interception).
        if let winFrame = window?.frame {
            let mouseGlobal = NSEvent.mouseLocation
            let localPt = CGPoint(x: mouseGlobal.x - winFrame.minX, y: winFrame.maxY - mouseGlobal.y)
            if let prev = prevCursorLocal, !isFirstTick {
                let vx = (localPt.x - prev.x) / dt
                let vy = (localPt.y - prev.y) / dt
                simulation.injectCursorMotion(x: localPt.x, y: localPt.y, vx: vx, vy: vy)
            }
            prevCursorLocal = localPt
        }

        // Responsive 20 Hz window-rect sync while user is actively dragging with a mouse button pressed!
        if captureWallpaper, NSEvent.pressedMouseButtons != 0, timestamp - lastLiveDragPoll >= 0.05 {
            lastLiveDragPoll = timestamp
            onRequestLiveWindowSync?()
        }

        let syncedTime = CGFloat(max(0, timestamp - windEpoch))
        simulation.step(dt: dt, syncedWindTime: syncedTime)

        let maxAirborne = conserveEnergy
            ? max(240, Int(Double(simulation.particles.count) * 0.68))
            : simulation.particles.count
        let liveEDR = window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        let potentialEDR = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        let headroom = liveEDR > 1.02 ? liveEDR : min(potentialEDR, 1.48)

        switch layerMode {
        case .behindWindows:
            surfaceRenderer?.render(
                simulation: simulation,
                into: metalLayer,
                viewportSize: bounds.size,
                maxAirborneParticles: maxAirborne,
                edrHeadroom: headroom,
                planeFilter: .all(opacityScale: 1.0)
            )
        case .depth3D:
            surfaceRenderer?.render(
                simulation: simulation,
                into: metalLayer,
                viewportSize: bounds.size,
                maxAirborneParticles: maxAirborne,
                edrHeadroom: headroom,
                planeFilter: .backgroundOnly
            )
            if let fgLayer = foregroundView?.metalLayer, let frontRenderer {
                frontRenderer.syncIBL(from: surfaceRenderer!)
                frontRenderer.render(
                    simulation: simulation,
                    into: fgLayer,
                    viewportSize: bounds.size,
                    maxAirborneParticles: maxAirborne,
                    edrHeadroom: 1.0,
                    planeFilter: .foregroundOnly(opacityScale: 0.62)
                )
            }
        case .aboveWindows:
            if let fgLayer = foregroundView?.metalLayer, let frontRenderer {
                if let surfaceRenderer {
                    frontRenderer.syncIBL(from: surfaceRenderer)
                }
                frontRenderer.render(
                    simulation: simulation,
                    into: fgLayer,
                    viewportSize: bounds.size,
                    maxAirborneParticles: maxAirborne,
                    edrHeadroom: 1.0,
                    planeFilter: .all(opacityScale: 0.72)
                )
            } else {
                surfaceRenderer?.render(
                    simulation: simulation,
                    into: metalLayer,
                    viewportSize: bounds.size,
                    maxAirborneParticles: maxAirborne,
                    edrHeadroom: headroom,
                    planeFilter: .all(opacityScale: 1.0)
                )
            }
        }
    }
}
