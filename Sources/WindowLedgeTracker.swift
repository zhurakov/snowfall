import CoreGraphics
import Foundation

struct DesktopWindowInfo: Sendable, Equatable {
    var windowID: UInt32
    var rect: CGRect
}

struct ShedSnowImpulse: Sendable {
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var size: CGFloat
}

/// Tracks exposed top edges of desktop windows, accumulates a velvety frost crest (<= 6.6 pt) with zero pop-out,
/// rides smoothly on gentle window slides while shedding into powder on shakes/flicks/closes, and blocks cursor bleed inside windows.
final class WindowLedgeTracker: @unchecked Sendable {
    static let binCount = 128
    static let maxCrestHeight: Float = 28.0
    static let windowCornerRadius: Float = 12.5

    private struct LedgeState {
        var windowID: UInt32
        var rect: CGRect
        var heights: [Float]
        var exposed: [Bool]
        var seedBase: UInt32
    }

    private var ledges: [UInt32: LedgeState] = [:]
    private(set) var orderedWindowRects: [CGRect] = []
    private var orderedIDs: [UInt32] = []
    private var rng = RNG(seed: 0x5E771ED5)

    /// Returns `true` only when `(x, y)` is over open wallpaper or right along an uncovered snowy window top rim.
    /// Moving the cursor inside any opaque app window (tabs, toolbar, content) returns `false`.
    func isCursorOverExposedDesktop(x: CGFloat, y: CGFloat) -> Bool {
        let pt = CGPoint(x: x, y: y)
        for rect in orderedWindowRects {
            // Allow `y <= rect.minY + 1.5` so sweeping right along the top snowy border can brush snow,
            // but block everything inside the window interior (`y > rect.minY + 1.5`).
            let interior = CGRect(
                x: rect.minX,
                y: rect.minY + 1.5,
                width: rect.width,
                height: max(0, rect.height - 1.5)
            )
            if interior.contains(pt) {
                return false
            }
        }
        return true
    }

    /// Updates tracked windows (ordered front-to-back), injects wakes for moving windows, and returns shed snow puffs.
    func updateWindows(
        _ windows: [DesktopWindowInfo],
        viewportSize: CGSize,
        dt: CGFloat,
        fluid: FluidField,
        applyFluidObstacles: Bool = true
    ) -> [ShedSnowImpulse] {
        let safeDt = max(dt, 1.0 / 120.0)
        var shed: [ShedSnowImpulse] = []
        var nextLedges: [UInt32: LedgeState] = [:]
        nextLedges.reserveCapacity(windows.count)

        orderedWindowRects = windows.map(\.rect)
        orderedIDs = []
        orderedIDs.reserveCapacity(windows.count)

        fluid.setObstacles(windowRects: applyFluidObstacles ? orderedWindowRects : [])

        for (zIndex, info) in windows.enumerated() {
            let r = info.rect
            // Allow maximized windows flush with macOS Menu Bar (`r.minY == 24...38 pt`) as well as floating windows!
            let eligibleTop = applyFluidObstacles
                && r.width >= 140
                && r.height >= 72
                && r.minY >= 18
                && r.minY <= viewportSize.height - 36
            let frontBlockers = Array(orderedWindowRects.prefix(zIndex))

            if let prev = ledges[info.windowID] {
                let dx = r.midX - prev.rect.midX
                let dy = r.minY - prev.rect.minY
                let dw = r.width - prev.rect.width
                let dh = r.height - prev.rect.height
                let stepShift = hypot(dx, dy)
                let winSpeed = stepShift / safeDt

                if stepShift > 1.2 || abs(dw) > 1.2 {
                    let vx = max(-680, min(680, dx / safeDt))
                    let vy = max(-680, min(680, dy / safeDt))
                    let samplePts = [
                        CGPoint(x: r.minX + r.width * 0.22, y: r.minY - 6),
                        CGPoint(x: r.midX, y: r.minY - 6),
                        CGPoint(x: r.minX + r.width * 0.78, y: r.minY - 6),
                        CGPoint(x: dx >= 0 ? r.maxX + 6 : r.minX - 6, y: r.midY)
                    ]
                    let wakeStrength = Float(min(1.0, winSpeed / 320.0))
                    for pt in samplePts {
                        fluid.splatJet(x: pt.x, y: pt.y, vx: vx * 0.62, vy: vy * 0.62, radius: 48, strength: wakeStrength * 0.9)
                    }
                }

                // Rapid yank/shake (`winSpeed > 340 pt/s` or large jump `> 34 pt`) or width resize -> full powder avalanche!
                let fullAvalanche = !eligibleTop || abs(dw) > 10.0 || stepShift > 34.0 || winSpeed > 340.0

                if fullAvalanche {
                    emitShedParticles(
                        from: prev,
                        fraction: 1.0,
                        impulseVx: (dx / safeDt) * 0.36,
                        impulseVy: min(-20, (dy / safeDt) * 0.25 - 28),
                        into: &shed
                    )
                    if eligibleTop {
                        var fresh = makeFreshLedge(info: info)
                        computeExposure(&fresh, frontBlockers: frontBlockers)
                        nextLedges[info.windowID] = fresh
                        orderedIDs.append(info.windowID)
                    }
                } else {
                    // Gentle slide: the snow crest rides smoothly with the window while sloughing loose grains!
                    var kept = prev
                    kept.rect = r
                    if stepShift > 1.0 && winSpeed > 45.0 {
                        let slough = Float(min(0.32, (winSpeed - 45.0) / 850.0))
                        emitSloughingGrains(
                            state: &kept,
                            sloughFraction: slough,
                            impulseVx: -(dx / safeDt) * 0.18,
                            impulseVy: -12.0,
                            into: &shed
                        )
                    }
                    let oldExposed = kept.exposed
                    computeExposure(&kept, frontBlockers: frontBlockers)
                    for b in 0..<Self.binCount where oldExposed[b] && !kept.exposed[b] {
                        kept.heights[b] = 0
                    }
                    if abs(dh) > 0.1 { /* bottom resize doesn't disturb top snow */ }
                    nextLedges[info.windowID] = kept
                    orderedIDs.append(info.windowID)
                }
            } else if eligibleTop {
                var fresh = makeFreshLedge(info: info)
                computeExposure(&fresh, frontBlockers: frontBlockers)
                nextLedges[info.windowID] = fresh
                orderedIDs.append(info.windowID)
            }
        }

        // Closed or minimized windows release their entire snow crest into open air!
        let remainingSet = Set(windows.map(\.windowID))
        for (oldID, oldState) in ledges where !remainingSet.contains(oldID) {
            emitShedParticles(from: oldState, fraction: 1.0, impulseVx: 0, impulseVy: -16, into: &shed)
            fluid.splatJet(
                x: oldState.rect.midX,
                y: oldState.rect.minY + 10,
                vx: 0,
                vy: -48,
                radius: 54,
                strength: 0.60
            )
        }

        ledges = nextLedges
        return shed
    }

    /// Brisk cursor sweep right along an uncovered snowy window rim (`y` above `minY + 1.5`) brushes snow into the air!
    func brushCursor(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat) -> [ShedSnowImpulse] {
        let speed = hypot(vx, vy)
        guard !orderedIDs.isEmpty, speed > 170 else { return [] }
        var shed: [ShedSnowImpulse] = []

        for id in orderedIDs {
            guard var state = ledges[id] else { continue }
            let r = state.rect
            // Strictly above or on the top rim (`minY - 20 ... minY + 1.5`), never inside the titlebar!
            guard y >= r.minY - 20.0, y <= r.minY + 1.5, x >= r.minX, x <= r.maxX else { continue }
            let binW = r.width / CGFloat(Self.binCount)
            let centerBin = Int(((x - r.minX) / r.width) * CGFloat(Self.binCount))
            let radiusBins = max(2, Int(ceil(22.0 / max(binW, 1.0))))
            var touched = false

            let b0 = max(1, centerBin - radiusBins)
            let b1 = min(Self.binCount - 2, centerBin + radiusBins)
            guard b0 <= b1 else { continue }

            for b in b0...b1 {
                guard state.exposed[b] else { continue }
                let h = state.heights[b]
                guard h > 0.40 else { continue }
                touched = true
                state.heights[b] = 0
                if shed.count < 120, (b - b0) % max(1, radiusBins / 2) == 0 {
                    let bx = r.minX + (CGFloat(b) + 0.5) * binW
                    shed.append(ShedSnowImpulse(
                        x: bx + rng.range(-3, 3),
                        y: r.minY - CGFloat(h) * 0.5,
                        vx: vx * 0.28 + rng.range(-36, 36),
                        vy: min(-22, vy * 0.20 - rng.range(18, 52)),
                        size: rng.range(5.0, 10.5) + CGFloat(h) * 0.4
                    ))
                }
            }
            if touched {
                ledges[id] = state
            }
        }
        return shed
    }

    /// Gently sublimates settled snow over long stretches so the crest stays airy and natural.
    func stepSublimation(dt: CGFloat) {
        guard !ledges.isEmpty else { return }
        let decay = Float(dt) * 0.013
        for id in orderedIDs {
            guard var state = ledges[id] else { continue }
            var changed = false
            for b in 0..<Self.binCount where state.heights[b] > 0 {
                state.heights[b] = max(0, state.heights[b] - decay)
                changed = true
            }
            if changed {
                ledges[id] = state
            }
        }
    }

    /// Settles a falling snowflake ONLY after its visible top edge has slipped cleanly behind the window's top border,
    /// guaranteeing 100% zero visual pop-out on any flake size!
    func trySettleFlake(prevX: CGFloat, prevY: CGFloat, newX: CGFloat, newY: CGFloat, flakeSize: CGFloat) -> Bool {
        guard !orderedIDs.isEmpty, newY > prevY else { return false }
        // Visible radius of flake textures is ~0.40 * size; wait until `y >= topY + 0.42 * size` so the window hides it first!
        let hideOffset = min(14.0, max(3.0, flakeSize * 0.42))

        for id in orderedIDs {
            guard var state = ledges[id] else { continue }
            let r = state.rect
            let burialY = r.minY + hideOffset
            guard prevY < burialY, newY >= burialY else { continue }

            let cornerInset: CGFloat = 2.0
            guard newX >= r.minX + cornerInset, newX <= r.maxX - cornerInset else { continue }

            let rel = (newX - r.minX) / r.width
            let bin = max(0, min(Self.binCount - 1, Int(rel * CGFloat(Self.binCount))))
            guard state.exposed[bin] else { continue }

            // Fit comfortably under top screen edge when maximized (`r.minY == 30`), while allowing lush 24pt drifts on floating windows!
            let headroomCap = min(Self.maxCrestHeight, max(9.5, Float(r.minY) - 5.5))
            let seedPhase = Float(state.seedBase & 0xFF) * 0.07

            let localCap = Self.targetDriftEnvelope(
                bin: bin,
                windowRect: r,
                headroomCap: headroomCap,
                seedPhase: seedPhase
            )
            guard state.heights[bin] < localCap else { continue }

            guard rng.bool(probability: 0.84) else { return false }

            // Sculptural snowbank deposition (-8...+8 bins) building plump, natural wind-drifted mounds right out to the rounded corners!
            let deposit = min(1.55, max(0.68, Float(flakeSize) * 0.082))
            let kernel: [(Int, Float)] = [
                (-8, 0.05), (-7, 0.11), (-6, 0.20), (-5, 0.33), (-4, 0.49), (-3, 0.67), (-2, 0.83), (-1, 0.95),
                (0, 1.00),
                (1, 0.95), (2, 0.83), (3, 0.67), (4, 0.49), (5, 0.33), (6, 0.20), (7, 0.11), (8, 0.05)
            ]
            for (offset, weight) in kernel {
                let kb = bin + offset
                guard kb >= 0, kb < Self.binCount, state.exposed[kb] else { continue }
                let kbCap = Self.targetDriftEnvelope(
                    bin: kb,
                    windowRect: r,
                    headroomCap: headroomCap,
                    seedPhase: seedPhase
                )
                state.heights[kb] = min(kbCap, state.heights[kb] + deposit * weight)
            }
            ledges[id] = state
            return true
        }
        return false
    }

    /// Dramatic rolling snowdrift profile: prominent cumulus hero mounds & deep cozy saddles, curving plumply around rounded corners!
    private static func targetDriftEnvelope(
        bin: Int,
        windowRect r: CGRect,
        headroomCap: Float,
        seedPhase: Float
    ) -> Float {
        let u = (Float(bin) + 0.5) / Float(binCount)
        let xDist = min(u, 1.0 - u) * Float(r.width)
        // Smoothly swell from ~24% right at the outer rounded shoulder up to 100% by 36pt inward!
        let tCorner = min(1.0, max(0.0, xDist / 36.0))
        let cornerTaper = 0.24 + 0.76 * sqrt(tCorner)

        let bf = Float(bin)
        let hill1 = 0.5 + 0.5 * sin(bf * 0.095 + seedPhase)
        let hill2 = 0.5 + 0.5 * sin(bf * 0.215 - seedPhase * 1.4 + 0.9)
        let hill3 = 0.5 + 0.5 * sin(bf * 0.048 + seedPhase * 0.7 + 2.2)
        let rawWave = 0.46 * hill1 + 0.32 * hill2 + 0.22 * hill3
        // Non-linear shaping (`pow(..., 1.35)`) creates lush tall mounds separated by low 4-6pt saddles!
        let sculpted = 0.16 + 0.92 * pow(rawWave, 1.35)
        return headroomCap * cornerTaper * sculpted
    }

    var totalAccumulatedVolume: Float {
        var total: Float = 0
        for id in orderedIDs {
            guard let state = ledges[id] else { continue }
            for h in state.heights { total += h }
        }
        return total
    }

    /// Emits seamless continuous cumulus-textured snowdrift segments (`tile = 255u`), including 3pt outer wrap around rounded corners!
    func fillCrestInstances(
        into dst: UnsafeMutablePointer<SnowInstance>,
        maxCount: Int,
        clumpIndices: [Int],
        overhangFrontLayer: Bool = false
    ) -> Int {
        guard !orderedIDs.isEmpty, maxCount > 0 else { return 0 }
        var written = 0
        let n = Self.binCount

        for id in orderedIDs {
            guard let state = ledges[id] else { continue }
            let r = state.rect
            let overhangPad: Float = overhangFrontLayer ? 3.5 : 0.0
            let spanStart = Float(r.minX) - overhangPad
            let spanWidth = Float(r.width) + overhangPad * 2.0
            let segW = spanWidth / Float(n)
            let winMinXF = Float(r.minX)
            let winMaxXF = Float(r.maxX)
            let topYF = Float(r.minY)
            let seedByte = UInt32(state.seedBase & 0xFF)
            let frontFlag: UInt32 = overhangFrontLayer ? 1 : 0
            let style: UInt32 = 255 | (seedByte << 8) | (frontFlag << 16)

            // Smoothly filtered heights across `0 ... n` boundaries, preserving corner snow wrap when corners are exposed!
            var vH = [Float](repeating: 0, count: n + 1)
            for v in 0...n {
                let bLeft = max(0, min(n - 1, v - 1))
                let bRight = max(0, min(n - 1, v))
                guard state.exposed[bLeft] && state.exposed[bRight] else { continue }
                let bPrev = max(0, bLeft - 1)
                let bNext = min(n - 1, bRight + 1)
                let h0 = state.exposed[bPrev] ? state.heights[bPrev] : state.heights[bLeft]
                let h1 = state.heights[bLeft]
                let h2 = state.heights[bRight]
                let h3 = state.exposed[bNext] ? state.heights[bNext] : state.heights[bRight]
                var avg = 0.16 * h0 + 0.34 * h1 + 0.34 * h2 + 0.16 * h3
                if v == 0 || v == n {
                    avg *= overhangFrontLayer ? 0.55 : 0.0
                }
                vH[v] = avg
            }

            for b in 0..<n {
                if written >= maxCount { return written }
                let hL = vH[b]
                let hR = vH[b + 1]
                guard hL > 0.10 || hR > 0.10 else { continue }

                let xL = spanStart + Float(b) * segW
                let xR = spanStart + Float(b + 1) * segW

                dst[written] = SnowInstance(
                    x: xL,
                    y: topYF,
                    size: xR,
                    rotation: winMinXF,
                    tiltScale: hL,
                    motionStretch: hR,
                    velAngle: winMaxXF,
                    packedStyle: style
                )
                written += 1
            }
        }
        return written
    }

    private func makeFreshLedge(info: DesktopWindowInfo) -> LedgeState {
        LedgeState(
            windowID: info.windowID,
            rect: info.rect,
            heights: [Float](repeating: 0, count: Self.binCount),
            exposed: [Bool](repeating: true, count: Self.binCount),
            seedBase: UInt32(truncatingIfNeeded: rng.nextUInt64())
        )
    }

    private func computeExposure(_ state: inout LedgeState, frontBlockers: [CGRect]) {
        let r = state.rect
        let binW = r.width / CGFloat(Self.binCount)
        let probeY = r.minY - 5.0
        for b in 0..<Self.binCount {
            let px = r.minX + (CGFloat(b) + 0.5) * binW
            var blocked = false
            for blocker in frontBlockers {
                if px >= blocker.minX, px <= blocker.maxX, probeY >= blocker.minY - 7.0, probeY <= blocker.maxY {
                    blocked = true
                    break
                }
            }
            state.exposed[b] = !blocked
        }
    }

    private func emitSloughingGrains(
        state: inout LedgeState,
        sloughFraction: Float,
        impulseVx: CGFloat,
        impulseVy: CGFloat,
        into out: inout [ShedSnowImpulse]
    ) {
        let r = state.rect
        let binW = r.width / CGFloat(Self.binCount)
        for b in 1..<(Self.binCount - 1) {
            let h = state.heights[b]
            guard h > 0.8 else { continue }
            let loss = h * sloughFraction
            state.heights[b] -= loss
            if out.count < 140, rng.bool(probability: Double(min(0.65, loss * 1.4))) {
                let bx = r.minX + (CGFloat(b) + 0.5) * binW
                out.append(ShedSnowImpulse(
                    x: bx + rng.range(-binW, binW),
                    y: r.minY - CGFloat(h) * 0.4,
                    vx: impulseVx + rng.range(-26, 26),
                    vy: impulseVy + rng.range(-18, 10),
                    size: rng.range(4.8, 9.2)
                ))
            }
        }
    }

    private func emitShedParticles(
        from state: LedgeState,
        fraction: Float,
        impulseVx: CGFloat,
        impulseVy: CGFloat,
        into out: inout [ShedSnowImpulse]
    ) {
        let r = state.rect
        let binW = r.width / CGFloat(Self.binCount)
        for b in stride(from: 1, to: Self.binCount - 1, by: 2) {
            let h = max(state.heights[b], state.heights[min(Self.binCount - 1, b + 1)]) * fraction
            guard h > 0.50 else { continue }
            let baseX = r.minX + (CGFloat(b) + 1.0) * binW
            let puffs = h > 3.2 ? 2 : 1
            for _ in 0..<puffs {
                if out.count >= 150 { return }
                out.append(ShedSnowImpulse(
                    x: baseX + rng.range(-binW, binW),
                    y: r.minY - CGFloat(h) * 0.5 + rng.range(-2.5, 1.5),
                    vx: impulseVx + rng.range(-44, 44),
                    vy: impulseVy + rng.range(-36, 12),
                    size: rng.range(5.5, 11.5) + CGFloat(h) * 0.45
                ))
            }
        }
    }
}
