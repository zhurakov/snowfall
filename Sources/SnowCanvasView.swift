import AppKit
import QuartzCore

enum SnowRenderPacing: Equatable {
    case paused
    case peripheral30fps
    case full60fps
}

/// Single-layer Metal snow canvas with EDR crystal sparkles, Wallpaper IBL, cursor wakes & window snow crests.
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
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var lastWindowSyncTime: CFTimeInterval = 0
    private var lastLiveDragPoll: CFTimeInterval = 0
    private var prevCursorLocal: CGPoint?
    private(set) var pacing: SnowRenderPacing = .paused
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
        self.simulation = sim
        if let metalContext {
            self.surfaceRenderer = MetalSnowSurfaceRenderer(
                context: metalContext,
                initialCapacity: sim.maxInstanceCapacity
            )
        } else {
            self.surfaceRenderer = nil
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
            simulation = SnowSimulation(
                width: bounds.width,
                height: bounds.height,
                worldOrigin: origin,
                textures: textures,
                seed: seed ^ UInt64(max(1, Int(bounds.width) * 13 + Int(bounds.height) * 7)),
                particleCount: particleCountOverride
            )
            simulation.lightDirection = lightDir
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
            self?.simulation.lightDirection = lightDir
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

    /// Updates pacing tier; hides paused layer so a stale frozen frame is never glimpsed when moving windows.
    func setPacing(_ target: SnowRenderPacing, animated: Bool) {
        if pacing == target {
            if target == .paused && !animated && displayLink != nil {
                setOpacityImmediate(0.0)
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
            if firstReveal {
                animateOpacity(to: 1.0, duration: 0.60)
            } else if animated {
                animateOpacity(to: 1.0, duration: 0.45)
            } else if wasPaused {
                animateOpacity(to: 1.0, duration: 0.24)
            } else {
                setOpacityImmediate(1.0)
            }
        } else {
            if animated, window != nil, displayLink != nil {
                animateOpacity(to: 0.0, duration: 0.36)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
                    guard let self, self.stateGeneration == token, self.pacing == .paused else { return }
                    self.stopDisplayLink()
                }
            } else {
                setOpacityImmediate(0.0)
                stopDisplayLink()
            }
        }
    }

    private func updateDrawableMetrics() {
        let backing = window?.backingScaleFactor ?? 2.0
        let wantEDR = supportsEDR && !conserveEnergy
        surfaceRenderer?.setEDRMode(on: metalLayer, enabled: wantEDR)

        // 1.35x Retina scale for rgba16Float EDR keeps unified VRAM lean while preserving crystal edges.
        let targetScale: CGFloat
        if conserveEnergy {
            targetScale = min(backing, 1.20)
        } else if wantEDR {
            targetScale = min(backing, 1.35)
        } else {
            targetScale = min(backing, 1.50)
        }

        let widthPx = max(1, round(bounds.width * targetScale))
        let heightPx = max(1, round(bounds.height * targetScale))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = targetScale
        let newSize = CGSize(width: widthPx, height: heightPx)
        if metalLayer.drawableSize != newSize {
            metalLayer.drawableSize = newSize
        }
        CATransaction.commit()
    }

    private func animateOpacity(to target: Float, duration: CFTimeInterval) {
        let current = metalLayer.presentation()?.opacity ?? metalLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.opacity = target
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = target
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        metalLayer.add(fade, forKey: "snowFade")
    }

    private func setOpacityImmediate(_ target: Float) {
        metalLayer.removeAnimation(forKey: "snowFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.opacity = target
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
            // Release multi-MB IOSurface drawables back to Unified Memory while hidden & paused!
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.drawableSize = CGSize(width: 1, height: 1)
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

        // Track passive cursor aerodynamics (zero permissions, zero input interception).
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
        if NSEvent.pressedMouseButtons != 0, timestamp - lastLiveDragPoll >= 0.05 {
            lastLiveDragPoll = timestamp
            onRequestLiveWindowSync?()
        }

        let syncedTime = CGFloat(max(0, timestamp - windEpoch))
        simulation.step(dt: dt, syncedWindTime: syncedTime)

        guard let surfaceRenderer else { return }
        let maxAirborne = conserveEnergy
            ? max(240, Int(Double(simulation.particles.count) * 0.68))
            : simulation.particles.count
        let liveEDR = window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        let potentialEDR = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        let headroom = liveEDR > 1.02 ? liveEDR : min(potentialEDR, 1.48)
        surfaceRenderer.render(
            simulation: simulation,
            into: metalLayer,
            viewportSize: bounds.size,
            maxAirborneParticles: maxAirborne,
            edrHeadroom: headroom
        )
    }
}
