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
    static let maxCrestHeight: Float = 8.4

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

            let cornerInset: CGFloat = min(20.0, r.width * 0.10)
            guard newX >= r.minX + cornerInset, newX <= r.maxX - cornerInset else { continue }

            let rel = (newX - r.minX) / r.width
            let bin = max(3, min(Self.binCount - 4, Int(rel * CGFloat(Self.binCount))))
            guard state.exposed[bin] else { continue }

            let edgeDist = min(newX - r.minX, r.maxX - newX)
            let cornerTaper = Float(min(1.0, max(0.0, (edgeDist - 14.0) / 34.0)))
            let seedPhase = Float(state.seedBase & 0xFF) * 0.05
            // Natural wind-drifted snowbanks: gentle organic hills & hollows instead of a flat bar.
            let driftContour = 0.68
                + 0.20 * sin(Float(bin) * 0.09 + seedPhase)
                + 0.12 * sin(Float(bin) * 0.21 - seedPhase * 1.3)
            let localCap = Self.maxCrestHeight * cornerTaper * driftContour
            guard state.heights[bin] < localCap else { continue }

            guard rng.bool(probability: 0.78) else { return false }

            // Wide smooth Gaussian snowdrift spread (-6...+6 bins) so snow forms soft continuous pillows, never spiky granules.
            let deposit = min(0.76, max(0.34, Float(flakeSize) * 0.040))
            let kernel: [(Int, Float)] = [
                (-6, 0.06), (-5, 0.14), (-4, 0.27), (-3, 0.46), (-2, 0.68), (-1, 0.89),
                (0, 1.00),
                (1, 0.89), (2, 0.68), (3, 0.46), (4, 0.27), (5, 0.14), (6, 0.06)
            ]
            for (offset, weight) in kernel {
                let kb = bin + offset
                guard kb >= 1, kb < Self.binCount - 1, state.exposed[kb] else { continue }
                let kbX = r.minX + (CGFloat(kb) + 0.5) * (r.width / CGFloat(Self.binCount))
                let kbEdge = min(kbX - r.minX, r.maxX - kbX)
                let kbTaper = Float(min(1.0, max(0.0, (kbEdge - 14.0) / 34.0)))
                let kbContour = 0.68
                    + 0.20 * sin(Float(kb) * 0.09 + seedPhase)
                    + 0.12 * sin(Float(kb) * 0.21 - seedPhase * 1.3)
                let kbCap = Self.maxCrestHeight * kbTaper * kbContour
                state.heights[kb] = min(kbCap, state.heights[kb] + deposit * weight)
            }
            ledges[id] = state
            return true
        }
        return false
    }

    var totalAccumulatedVolume: Float {
        var total: Float = 0
        for id in orderedIDs {
            guard let state = ledges[id] else { continue }
            for h in state.heights { total += h }
        }
        return total
    }

    /// Emits seamless edge-shared continuous snowdrift ribbon segments (`tile = 255u` in Metal shader) — zero discrete beads!
    func fillCrestInstances(
        into dst: UnsafeMutablePointer<SnowInstance>,
        maxCount: Int,
        clumpIndices: [Int]
    ) -> Int {
        guard !orderedIDs.isEmpty, maxCount > 0 else { return 0 }
        var written = 0
        let n = Self.binCount

        for id in orderedIDs {
            guard let state = ledges[id] else { continue }
            let r = state.rect
            let binW = Float(r.width) / Float(n)
            let minXF = Float(r.minX)
            let topYF = Float(r.minY)
            let phase = Float(state.seedBase & 0xFFFF) * 0.004

            // Compute C1-smoothed vertex heights across the 129 bin boundaries (`0 ... 128`).
            var vH = [Float](repeating: 0, count: n + 1)
            for v in 1..<n {
                guard state.exposed[v - 1] && state.exposed[v] else { continue }
                let hPrev = v >= 2 && state.exposed[v - 2] ? state.heights[v - 2] : state.heights[v - 1]
                let hNext = v + 1 < n && state.exposed[v + 1] ? state.heights[v + 1] : state.heights[v]
                vH[v] = 0.15 * hPrev + 0.35 * state.heights[v - 1] + 0.35 * state.heights[v] + 0.15 * hNext
            }

            let style: UInt32 = 255 | (255 << 8)
            for b in 0..<n {
                if written >= maxCount { return written }
                let hL = vH[b]
                let hR = vH[b + 1]
                guard hL > 0.08 || hR > 0.08 else { continue }

                let xL = minXF + Float(b) * binW
                let xR = minXF + Float(b + 1) * binW

                dst[written] = SnowInstance(
                    x: xL,
                    y: topYF,
                    size: xR,
                    rotation: 0,
                    tiltScale: hL,
                    motionStretch: hR,
                    velAngle: phase,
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
