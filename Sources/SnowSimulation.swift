import CoreGraphics
import Foundation

enum DepthBand: Int, CaseIterable, Sendable {
    case mist = 0
    case far = 1
    case midFar = 2
    case mid = 3
    case near = 4
    case foreground = 5

    var depth: CGFloat {
        switch self {
        case .mist: return 0.05
        case .far: return 0.18
        case .midFar: return 0.36
        case .mid: return 0.58
        case .near: return 0.82
        case .foreground: return 1.00
        }
    }

    var fallSpeedRange: ClosedRange<CGFloat> {
        switch self {
        case .mist: return 16...28
        case .far: return 26...44
        case .midFar: return 42...68
        case .mid: return 64...98
        case .near: return 95...146
        case .foreground: return 148...216
        }
    }

    var sizeRange: ClosedRange<CGFloat> {
        switch self {
        case .mist: return 2.4...4.3
        case .far: return 4.0...7.0
        case .midFar: return 6.6...11.0
        case .mid: return 9.8...15.4
        case .near: return 13.0...19.5
        case .foreground: return 14.5...22.0
        }
    }

    var opacityRange: ClosedRange<CGFloat> {
        switch self {
        case .mist: return 0.18...0.32
        case .far: return 0.28...0.46
        case .midFar: return 0.40...0.62
        case .mid: return 0.52...0.76
        case .near: return 0.64...0.86
        case .foreground: return 0.70...0.90
        }
    }

    var share: Double {
        switch self {
        case .mist: return 0.24
        case .far: return 0.25
        case .midFar: return 0.22
        case .mid: return 0.16
        case .near: return 0.108
        case .foreground: return 0.022
        }
    }

    /// Atmospheric perspective: `0` = cool misty blue-silver, `1` = crisp close winter white.
    var warmth: CGFloat {
        switch self {
        case .mist: return 0.10
        case .far: return 0.28
        case .midFar: return 0.52
        case .mid: return 0.76
        case .near: return 0.96
        case .foreground: return 1.00
        }
    }
}

enum SnowLayerMode: String, CaseIterable, Sendable {
    case depth3D = "depth3D"
    case behindWindows = "behindWindows"
    case aboveWindows = "aboveWindows"

    var menuTitle: String {
        switch self {
        case .depth3D: return "3D Depth (Behind & In Front)"
        case .behindWindows: return "Behind Windows"
        case .aboveWindows: return "Above Windows"
        }
    }
}

enum SnowPlaneFilter: Equatable, Sendable {
    case all(opacityScale: CGFloat)
    case backgroundOnly
    case foregroundOnly(opacityScale: CGFloat)
}

/// 32-byte GPU instance record matching the Metal shader struct layout byte-for-byte.
struct SnowInstance: Sendable {
    var x: Float
    var y: Float
    var size: Float
    var rotation: Float
    var tiltScale: Float
    var motionStretch: Float
    var velAngle: Float
    var packedStyle: UInt32
}

struct SnowParticle: Sendable {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var fallSpeed: CGFloat
    var size: CGFloat
    var opacity: CGFloat
    var baseOpacity: CGFloat
    var baseRotation: CGFloat
    var rotation: CGFloat
    var spin: CGFloat
    var rockAmp: CGFloat
    var tumblePhase: CGFloat
    var tumbleSpeed: CGFloat
    var minTiltScale: CGFloat
    var tiltScale: CGFloat
    var glint: CGFloat
    var glintPhase: CGFloat
    var motionStretch: CGFloat
    var velAngle: CGFloat
    var dragRate: CGFloat
    var loftFactor: CGFloat
    var textureIndex: Int
    var band: DepthBand
    var isCrystalline: Bool
    var isFrontPlane: Bool
    var phase: CGFloat
    var flutterClock: CGFloat
    var flutterFreq: CGFloat
    var flutterAmp: CGFloat
    var breatheFreq: CGFloat
    var driftBias: CGFloat
}

struct ShedSnowParticle: Sendable {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var size: CGFloat
    var rotation: CGFloat
    var spin: CGFloat
    var age: CGFloat
    var lifetime: CGFloat
    var textureIndex: Int
    var glint: CGFloat
}

struct PathSample: Sendable {
    var x: CGFloat
    var y: CGFloat
}

/// Atmospheric snowfall simulation with Lamb-Oseen eddies, Navier-Stokes cursor/window wakes,
/// delicate window-top snow crests, coupled falling-leaf flutter, 3D tumble, and EDR crystal glints.
final class SnowSimulation: @unchecked Sendable {
    static let offscreenMargin: CGFloat = 96.0
    static let maxShedCount: Int = 160
    static let maxCrestInstances: Int = 384

    let width: CGFloat
    let height: CGFloat
    var worldOrigin: CGPoint
    var layerMode: SnowLayerMode = .depth3D {
        didSet {
            if layerMode == .aboveWindows {
                fluid.setObstacles(windowRects: [])
            } else {
                fluid.setObstacles(windowRects: ledges.orderedWindowRects)
            }
        }
    }
    var lightDirection = CGPoint(x: -0.55, y: -0.83) {
        didSet {
            lightAngle = atan2(lightDirection.y, lightDirection.x)
        }
    }
    private var lightAngle: CGFloat = atan2(-0.83, -0.55)

    private(set) var particles: [SnowParticle]
    private(set) var shedParticles: [ShedSnowParticle] = []
    private(set) var wind = WindField()
    let fluid: FluidField
    let ledges = WindowLedgeTracker()

    private var rng: RNG
    private let textures: [FlakeTexture]
    private let dendriteIndices: [Int]
    private let plateIndices: [Int]
    private let aggregateIndices: [Int]
    private let clumpIndices: [Int]
    private let pelletIndices: [Int]
    private let bokehIndices: [Int]

    var maxInstanceCapacity: Int {
        particles.count + Self.maxShedCount + Self.maxCrestInstances
    }

    init(
        width: CGFloat,
        height: CGFloat,
        worldOrigin: CGPoint = .zero,
        textures: [FlakeTexture],
        seed: UInt64,
        particleCount: Int? = nil
    ) {
        let safeW = max(width, 1)
        let safeH = max(height, 1)
        self.width = safeW
        self.height = safeH
        self.worldOrigin = worldOrigin
        self.fluid = FluidField(width: safeW, height: safeH)
        self.textures = textures
        self.rng = RNG(seed: seed)
        self.dendriteIndices = FlakeAtlas.indices(for: .dendrite, in: textures)
        self.plateIndices = FlakeAtlas.indices(for: .plate, in: textures)
        self.aggregateIndices = FlakeAtlas.indices(for: .aggregate, in: textures)
        self.clumpIndices = FlakeAtlas.indices(for: .clump, in: textures)
        self.pelletIndices = FlakeAtlas.indices(for: .pellet, in: textures)
        self.bokehIndices = FlakeAtlas.indices(for: .bokeh, in: textures)
        self.shedParticles.reserveCapacity(Self.maxShedCount)

        let count = particleCount ?? SnowSimulation.recommendedCount(width: safeW, height: safeH)
        var built: [SnowParticle] = []
        built.reserveCapacity(count)
        self.particles = []

        for index in 0..<count {
            let band = SnowSimulation.band(for: index, total: count)
            let isFront = (band == .foreground)
                || (band == .near && (index % 5 == 0))
                || (band == .mid && (index % 7 == 0))
            built.append(Self.makeParticle(
                band: band,
                isFrontPlane: isFront,
                width: safeW,
                height: safeH,
                worldOrigin: worldOrigin,
                wind: wind,
                textures: textures,
                dendrite: dendriteIndices,
                plate: plateIndices,
                aggregate: aggregateIndices,
                clump: clumpIndices,
                pellet: pelletIndices,
                bokeh: bokehIndices,
                rng: &rng,
                spawnAnywhere: true
            ))
        }
        self.particles = built
    }

    static func recommendedCount(width: CGFloat, height: CGFloat) -> Int {
        let area = Double(width * height)
        let reference = 1512.0 * 982.0
        let scaled = Int((585.0 * area / reference).rounded())
        return min(max(scaled, 420), 860)
    }

    static func band(for index: Int, total: Int) -> DepthBand {
        let t = Double(index) / Double(max(total, 1))
        var cumulative = 0.0
        for band in DepthBand.allCases {
            cumulative += band.share
            if t < cumulative { return band }
        }
        return .near
    }

    func setWindTime(_ time: CGFloat) {
        wind.setTime(time)
    }

    /// Injects smooth cursor air wake & brushes snow off window rims on exposed desktop (plus gentle front-plane wake when applicable).
    func injectCursorMotion(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat) {
        guard x >= -24, x <= width + 24, y >= -24, y <= height + 24 else { return }
        let speed = hypot(vx, vy)
        guard speed > 115.0 else { return }

        if layerMode == .aboveWindows {
            let ramp = Float(min(1.0, (speed - 115.0) / 460.0))
            fluid.splatJet(x: x, y: y, vx: vx * 0.54, vy: vy * 0.54, radius: 50.0, strength: ramp * 0.94)
            return
        }

        let overDesktop = ledges.isCursorOverExposedDesktop(x: x, y: y)
        if overDesktop {
            let ramp = Float(min(1.0, (speed - 115.0) / 460.0))
            fluid.splatJet(x: x, y: y, vx: vx * 0.54, vy: vy * 0.54, radius: 50.0, strength: ramp * 0.94)

            let brushed = ledges.brushCursor(x: x, y: y, vx: vx, vy: vy)
            if !brushed.isEmpty {
                spawnShedParticles(brushed)
            }
        }
    }

    /// Updates open desktop windows (front-to-back), obstacle flow, and sheds snow when windows move/close.
    func updateDesktopWindows(_ windows: [DesktopWindowInfo], dt: CGFloat) {
        let shed = ledges.updateWindows(
            windows,
            viewportSize: CGSize(width: width, height: height),
            dt: dt,
            fluid: fluid,
            applyFluidObstacles: layerMode != .aboveWindows
        )
        if !shed.isEmpty {
            spawnShedParticles(shed)
        }
    }

    func step(dt: CGFloat) {
        wind.advance(dt: dt)
        fluid.step(dt: dt)
        ledges.stepSublimation(dt: dt)
        advanceParticles(dt: dt)
        advanceShedParticles(dt: dt)
    }

    func step(dt: CGFloat, syncedWindTime: CGFloat) {
        wind.setTime(syncedWindTime)
        fluid.step(dt: dt)
        ledges.stepSublimation(dt: dt)
        advanceParticles(dt: dt)
        advanceShedParticles(dt: dt)
    }

    private func spawnShedParticles(_ impulses: [ShedSnowImpulse]) {
        let pool = clumpIndices + aggregateIndices + pelletIndices
        guard !pool.isEmpty else { return }
        for imp in impulses {
            if shedParticles.count >= Self.maxShedCount {
                shedParticles.removeFirst()
            }
            let tex = pool[rng.int(0..<pool.count)]
            shedParticles.append(ShedSnowParticle(
                x: imp.x,
                y: imp.y,
                vx: imp.vx,
                vy: imp.vy,
                size: imp.size,
                rotation: rng.range(0, CGFloat.pi * 2),
                spin: rng.range(-2.2, 2.2),
                age: 0,
                lifetime: rng.range(1.6, 3.2),
                textureIndex: tex,
                glint: rng.bool(probability: 0.22) ? rng.range(0.25, 0.70) : 0
            ))
        }
    }

    private func advanceParticles(dt: CGFloat) {
        let t = wind.time
        let margin = Self.offscreenMargin
        let ox = worldOrigin.x
        let oy = worldOrigin.y
        let lightPhaseBias = lightAngle * 0.5

        for i in particles.indices {
            var p = particles[i]
            let prevX = p.x
            let prevY = p.y

            let w = wind.sample(worldX: ox + p.x, worldY: oy + p.y, depth: p.band.depth)
            // Couple local Navier-Stokes wake stronger on closer/mid bands so foreground/mid flakes swirl vividly.
            let wakeScale = 0.25 + p.band.depth * 0.85
            let wake = fluid.sample(x: p.x, y: p.y)

            p.tumblePhase += p.tumbleSpeed * dt
            p.flutterClock += p.flutterFreq * dt
            let cosTumble = abs(cos(p.tumblePhase))
            p.tiltScale = p.minTiltScale + (1.0 - p.minTiltScale) * cosTumble

            let sinSwing = sin(p.flutterClock)
            let secondarySway = sin(p.tumblePhase * 0.7 + p.phase) * 0.38
            let lateralGlide = (sinSwing + secondarySway) * p.flutterAmp
            let swingBrake = 1.0 - 0.13 * abs(sinSwing) * (1.0 - p.minTiltScale * 0.5)

            let fluidVx = wake.dx * wakeScale
            let fluidVy = wake.dy * wakeScale
            let targetVx = w.dx + fluidVx + lateralGlide + p.driftBias
            // Allow upward loft inside strong cursor/window wakes!
            let minVy: CGFloat = (abs(fluidVy) > 12.0 || p.band.depth <= 0.40) ? -120.0 : p.fallSpeed * 0.22
            let targetVy = max(
                minVy,
                p.fallSpeed * swingBrake + w.dy + fluidVy - abs(w.dx) * p.loftFactor
            )

            let u = p.dragRate * dt
            let dragBlend = u < 0.35 ? (u * (1.0 - 0.5 * u)) : (1.0 - exp(-u))
            p.vx += (targetVx - p.vx) * dragBlend
            p.vy += (targetVy - p.vy) * dragBlend

            p.x += p.vx * dt
            p.y += p.vy * dt

            // Background mid/near flakes gently settle along uncovered window top rims; front-plane flakes glide past in front!
            let canSettleOnLedge: Bool
            switch layerMode {
            case .aboveWindows:
                canSettleOnLedge = false
            case .behindWindows:
                canSettleOnLedge = (p.band == .midFar || p.band == .mid || p.band == .near)
            case .depth3D:
                canSettleOnLedge = !p.isFrontPlane && (p.band == .midFar || p.band == .mid || p.band == .near)
            }
            if canSettleOnLedge {
                if ledges.trySettleFlake(prevX: prevX, prevY: prevY, newX: p.x, newY: p.y, flakeSize: p.size) {
                    recycle(&p)
                    particles[i] = p
                    continue
                }
            }

            // Slow azimuthal spin plus extra spin torque from local fluid curl/shear.
            p.baseRotation += (p.spin + p.vx * 0.0024 + fluidVx * 0.005) * dt
            p.rotation = p.baseRotation + p.rockAmp * sinSwing

            let speedSq = p.vx * p.vx + p.vy * p.vy
            if speedSq > 8100.0 {
                let speed = sqrt(speedSq)
                p.velAngle = atan2(p.vy, p.vx)
                let stretchBase = ((speed - 90.0) * (1.0 / 310.0)) * (0.32 + p.band.depth * 0.68)
                p.motionStretch = 1.0 + min(0.24, stretchBase)
            } else {
                p.motionStretch = 1.0
            }

            // Facet specular flash aligned with the wallpaper's dominant light direction (pow(x, 64) via 6 squarings).
            let breathe = 0.92 + 0.08 * sin(t * p.breatheFreq + p.phase * 0.7)
            if p.isCrystalline && p.band.depth >= 0.34 {
                let alignment = cos(p.tumblePhase * 2.0 + p.glintPhase - lightPhaseBias)
                if alignment > 0.885 {
                    var s = alignment * alignment
                    s *= s
                    s *= s
                    s *= s
                    s *= s
                    s *= s
                    p.glint = min(1.0, s * 0.92)
                } else {
                    p.glint = 0
                }
            } else {
                p.glint = 0
            }
            p.opacity = min(1.0, p.baseOpacity * breathe + p.glint * 0.14)

            if p.y - p.size > height + 12 {
                recycle(&p)
            } else if p.x < -margin - p.size {
                p.x = width + margin + p.size * 0.5
                p.y = rng.range(-p.size, height * 0.86)
                p.phase = rng.range(0, CGFloat.pi * 2)
            } else if p.x > width + margin + p.size {
                p.x = -margin - p.size * 0.5
                p.y = rng.range(-p.size, height * 0.86)
                p.phase = rng.range(0, CGFloat.pi * 2)
            }

            particles[i] = p
        }
    }

    private func advanceShedParticles(dt: CGFloat) {
        guard !shedParticles.isEmpty else { return }
        let ox = worldOrigin.x
        let oy = worldOrigin.y
        var writeIdx = 0

        for readIdx in 0..<shedParticles.count {
            var sp = shedParticles[readIdx]
            sp.age += dt
            if sp.age >= sp.lifetime || sp.y - sp.size > height + 16 {
                continue
            }

            let w = wind.sample(worldX: ox + sp.x, worldY: oy + sp.y, depth: 0.72)
            let wake = fluid.sample(x: sp.x, y: sp.y)
            let targetVx = w.dx + wake.dx * 0.95
            let targetVy = 62.0 + w.dy + wake.dy * 0.95
            let blend = min(1.0, dt * 3.4)
            sp.vx += (targetVx - sp.vx) * blend
            sp.vy += (targetVy - sp.vy) * blend
            sp.x += sp.vx * dt
            sp.y += sp.vy * dt
            sp.rotation += (sp.spin + sp.vx * 0.004) * dt

            shedParticles[writeIdx] = sp
            writeIdx += 1
        }
        if writeIdx < shedParticles.count {
            shedParticles.removeSubrange(writeIdx..<shedParticles.count)
        }
    }

    /// Writes settled window crests + active flakes + shed powder puffs into a Metal instance buffer filtered by depth plane.
    @discardableResult
    func fillInstances(
        into dst: UnsafeMutablePointer<SnowInstance>,
        maxBufferCapacity: Int,
        maxAirborneCount: Int,
        planeFilter: SnowPlaneFilter = .all(opacityScale: 1.0)
    ) -> Int {
        guard maxBufferCapacity > 0 else { return 0 }
        var written = 0

        let includeCrests: Bool
        let frontOverhangCrests: Bool
        let opacityMultiplier: CGFloat
        switch planeFilter {
        case .all(let scale):
            includeCrests = (layerMode != .aboveWindows)
            frontOverhangCrests = false
            opacityMultiplier = scale
        case .backgroundOnly:
            includeCrests = false
            frontOverhangCrests = false
            opacityMultiplier = 1.0
        case .foregroundOnly(let scale):
            includeCrests = (layerMode == .depth3D)
            frontOverhangCrests = true
            opacityMultiplier = scale
        }

        // 1. Settled snow crests along uncovered window top edges (on front plane in 3D mode for rounded-corner wrap!).
        if includeCrests {
            let crestBudget = min(Self.maxCrestInstances, maxBufferCapacity / 3)
            written += ledges.fillCrestInstances(
                into: dst,
                maxCount: crestBudget,
                clumpIndices: clumpIndices,
                overhangFrontLayer: frontOverhangCrests
            )
        }

        // 2. Airborne snowfall filtered by plane (`all`, `backgroundOnly`, or `foregroundOnly`).
        let total = particles.count
        let strideCount = max(1, min(total, maxAirborneCount))
        if strideCount > 0, written < maxBufferCapacity {
            let useAllIndices = (strideCount >= total)
            let loopBound = useAllIndices ? total : strideCount
            for outIdx in 0..<loopBound {
                if written >= maxBufferCapacity { break }
                let srcIdx = useAllIndices ? outIdx : ((outIdx * total) / strideCount)
                let p = particles[srcIdx]
                switch planeFilter {
                case .all:
                    break
                case .backgroundOnly:
                    if p.isFrontPlane { continue }
                case .foregroundOnly:
                    if !p.isFrontPlane { continue }
                }
                dst[written] = Self.packInstance(p, opacityScale: opacityMultiplier)
                written += 1
            }
        }

        // 3. Swirling shed snow puffs detached from moved/brushed window rims.
        for (idx, sp) in shedParticles.enumerated() {
            if written >= maxBufferCapacity { break }
            switch planeFilter {
            case .all:
                break
            case .backgroundOnly:
                if idx & 1 == 1 { continue }
            case .foregroundOnly:
                if idx & 1 == 0 { continue }
            }
            let lifeT = max(0, min(1, sp.age / max(sp.lifetime, 0.1)))
            let fadeIn = min(1.0, sp.age * 7.0)
            let fadeOut = 1.0 - lifeT * lifeT
            let alpha = 0.74 * fadeIn * fadeOut * opacityMultiplier
            let op = UInt32(max(0, min(255, Int((alpha * 255.0).rounded()))))
            if op == 0 { continue }

            let gl = UInt32(max(0, min(255, Int((sp.glint * (1.0 - lifeT) * 255.0).rounded()))))
            let wm: UInt32 = 236
            let style = UInt32(sp.textureIndex & 0xFF) | (op << 8) | (gl << 16) | (wm << 24)
            let speed = hypot(sp.vx, sp.vy)
            let stretch = speed > 80 ? Float(1.0 + min(0.26, (speed - 80) / 280.0)) : 1.0
            dst[written] = SnowInstance(
                x: Float(sp.x),
                y: Float(sp.y),
                size: Float(sp.size),
                rotation: Float(sp.rotation),
                tiltScale: 0.85,
                motionStretch: stretch,
                velAngle: Float(atan2(sp.vy, sp.vx)),
                packedStyle: style
            )
            written += 1
        }

        return written
    }

    @inline(__always)
    private static func packInstance(_ p: SnowParticle, opacityScale: CGFloat = 1.0) -> SnowInstance {
        let tile = UInt32(p.textureIndex & 0xFF)
        let op = UInt32(max(0, min(255, Int((p.opacity * opacityScale * 255.0).rounded()))))
        let gl = UInt32(max(0, min(255, Int((p.glint * 255.0).rounded()))))
        let wm = UInt32(max(0, min(255, Int((p.band.warmth * 255.0).rounded()))))
        let style = tile | (op << 8) | (gl << 16) | (wm << 24)
        return SnowInstance(
            x: Float(p.x),
            y: Float(p.y),
            size: Float(p.size),
            rotation: Float(p.rotation),
            tiltScale: Float(p.tiltScale),
            motionStretch: Float(p.motionStretch),
            velAngle: Float(p.velAngle),
            packedStyle: style
        )
    }

    /// Records per-particle paths without wrapping so self-tests can inspect continuous trajectories.
    func samplePaths(duration: CGFloat, dt: CGFloat) -> [[PathSample]] {
        let clone = SnowSimulation(
            width: width * 8,
            height: height * 8,
            worldOrigin: worldOrigin,
            textures: textures,
            seed: 0xC0FFEE,
            particleCount: particles.count
        )
        clone.particles = particles.map { p in
            var shifted = p
            shifted.x += width * 2
            return shifted
        }
        clone.wind = wind
        var paths = Array(repeating: [PathSample](), count: clone.particles.count)
        let steps = max(1, Int((duration / dt).rounded()))
        for _ in 0..<steps {
            clone.step(dt: dt)
            for i in clone.particles.indices {
                paths[i].append(PathSample(
                    x: clone.particles[i].x - width * 2,
                    y: clone.particles[i].y
                ))
            }
        }
        return paths
    }

    private func recycle(_ p: inout SnowParticle) {
        let keepFront = p.isFrontPlane
        p = Self.makeParticle(
            band: p.band,
            isFrontPlane: keepFront,
            width: width,
            height: height,
            worldOrigin: worldOrigin,
            wind: wind,
            textures: textures,
            dendrite: dendriteIndices,
            plate: plateIndices,
            aggregate: aggregateIndices,
            clump: clumpIndices,
            pellet: pelletIndices,
            bokeh: bokehIndices,
            rng: &rng,
            spawnAnywhere: false
        )
    }

    private static func makeParticle(
        band: DepthBand,
        isFrontPlane: Bool,
        width: CGFloat,
        height: CGFloat,
        worldOrigin: CGPoint,
        wind: WindField,
        textures: [FlakeTexture],
        dendrite: [Int],
        plate: [Int],
        aggregate: [Int],
        clump: [Int],
        pellet: [Int],
        bokeh: [Int],
        rng: inout RNG,
        spawnAnywhere: Bool
    ) -> SnowParticle {
        let textureIndex = pickTexture(
            band: band,
            dendrite: dendrite,
            plate: plate,
            aggregate: aggregate,
            clump: clump,
            pellet: pellet,
            bokeh: bokeh,
            rng: &rng
        )
        let kind = textures[textureIndex].kind
        let size = rng.range(band.sizeRange.lowerBound, band.sizeRange.upperBound)
        let fall = rng.range(band.fallSpeedRange.lowerBound, band.fallSpeedRange.upperBound)
        let opacity = rng.range(band.opacityRange.lowerBound, band.opacityRange.upperBound)
        let margin = Self.offscreenMargin
        let x = rng.range(-margin, width + margin)
        let y: CGFloat
        if spawnAnywhere {
            y = rng.range(-size, height + size)
        } else if band == .foreground {
            y = rng.range(-height * 0.55 - size, -size * 1.15)
        } else {
            y = rng.range(-height * 0.16 - size, -size)
        }

        let initialWind = wind.sample(worldX: worldOrigin.x + x, worldY: worldOrigin.y + y, depth: band.depth)
        let driftBias = rng.range(-5.0, 5.0)
        let tumblePhase = rng.range(0, CGFloat.pi * 2)
        let flutterClock = rng.range(0, CGFloat.pi * 2)
        let minTilt = kind.minTiltScale
        let tiltScale = minTilt + (1.0 - minTilt) * abs(cos(tumblePhase))

        let dragRate: CGFloat
        let loftFactor: CGFloat
        let rockAmp: CGFloat
        switch kind {
        case .dendrite, .plate:
            dragRate = rng.range(2.5, 3.8)
            loftFactor = 0.15
            rockAmp = rng.range(0.18, 0.38)
        case .clump, .aggregate:
            dragRate = rng.range(2.0, 3.2)
            loftFactor = 0.13
            rockAmp = rng.range(0.12, 0.28)
        case .pellet, .bokeh:
            dragRate = rng.range(1.4, 2.3)
            loftFactor = 0.06
            rockAmp = 0.04
        }

        let baseRot = rng.range(0, CGFloat.pi * 2)
        let vx = initialWind.dx + driftBias
        let vy = fall + initialWind.dy

        return SnowParticle(
            x: x,
            y: y,
            vx: vx,
            vy: vy,
            fallSpeed: fall,
            size: size,
            opacity: opacity,
            baseOpacity: opacity,
            baseRotation: baseRot,
            rotation: baseRot + rockAmp * sin(flutterClock),
            spin: rng.range(-0.42, 0.42) * (0.30 + band.depth * 0.70),
            rockAmp: rockAmp,
            tumblePhase: tumblePhase,
            tumbleSpeed: rng.range(0.78, 2.10) * (0.52 + band.depth * 0.62),
            minTiltScale: minTilt,
            tiltScale: tiltScale,
            glint: 0,
            glintPhase: rng.range(0, CGFloat.pi * 2),
            motionStretch: 1.0,
            velAngle: atan2(vy, vx),
            dragRate: dragRate,
            loftFactor: loftFactor,
            textureIndex: textureIndex,
            band: band,
            isCrystalline: kind.isCrystalline,
            isFrontPlane: isFrontPlane,
            phase: rng.range(0, CGFloat.pi * 2),
            flutterClock: flutterClock,
            flutterFreq: rng.range(1.05, 2.45) * (0.75 + band.depth * 0.35),
            flutterAmp: rng.range(5.0, 14.5) * (0.42 + band.depth * 0.72),
            breatheFreq: rng.range(0.30, 0.85),
            driftBias: driftBias
        )
    }

    /// Natural winter balance: mostly soft organic snow tufts & rimed clusters, accented by delicate crystals.
    private static func pickTexture(
        band: DepthBand,
        dendrite: [Int],
        plate: [Int],
        aggregate: [Int],
        clump: [Int],
        pellet: [Int],
        bokeh: [Int],
        rng: inout RNG
    ) -> Int {
        func pick(_ indices: [Int]) -> Int {
            indices[rng.int(0..<max(indices.count, 1))]
        }

        switch band {
        case .foreground:
            let r = rng.unit()
            if r < 0.36 { return pick(dendrite) }
            if r < 0.62 { return pick(plate) }
            if r < 0.84 { return pick(aggregate) }
            return pick(clump)
        case .mist:
            return rng.bool(probability: 0.80) ? pick(pellet) : pick(clump)
        case .far:
            let r = rng.unit()
            if r < 0.42 { return pick(pellet) }
            if r < 0.76 { return pick(clump) }
            return pick(aggregate)
        case .midFar:
            let r = rng.unit()
            if r < 0.36 { return pick(clump) }
            if r < 0.68 { return pick(aggregate) }
            if r < 0.88 { return pick(dendrite) }
            return pick(plate)
        case .mid:
            let r = rng.unit()
            if r < 0.34 { return pick(clump) }
            if r < 0.64 { return pick(aggregate) }
            if r < 0.88 { return pick(dendrite) }
            return pick(plate)
        case .near:
            let r = rng.unit()
            if r < 0.34 { return pick(clump) }
            if r < 0.64 { return pick(aggregate) }
            if r < 0.88 { return pick(dendrite) }
            return pick(plate)
        }
    }
}
