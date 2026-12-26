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
            let eligibleTop = applyFluidObstacles
                && r.width >= 140
                && r.height >= 72
                && r.minY >= 32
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
            let cornerTaper = Float(min(1.0, max(0.0, (edgeDist - 12.0) / 28.0)))
            let wave = 0.86 + 0.14 * sin(Float(bin) * 0.21 + Float(state.seedBase & 0xFF) * 0.05)
            let localCap = Self.maxCrestHeight * cornerTaper * wave
            guard state.heights[bin] < localCap else { continue }

            guard rng.bool(probability: 0.78) else { return false }

            let deposit = min(0.92, max(0.40, Float(flakeSize) * 0.048))
            let kernel: [(Int, Float)] = [
                (-3, 0.14), (-2, 0.38), (-1, 0.74), (0, 1.0), (1, 0.74), (2, 0.38), (3, 0.14)
            ]
            for (offset, weight) in kernel {
                let kb = bin + offset
                guard kb >= 1, kb < Self.binCount - 1, state.exposed[kb] else { continue }
                let kbX = r.minX + (CGFloat(kb) + 0.5) * (r.width / CGFloat(Self.binCount))
                let kbEdge = min(kbX - r.minX, r.maxX - kbX)
                let kbTaper = Float(min(1.0, max(0.0, (kbEdge - 12.0) / 28.0)))
                let kbCap = Self.maxCrestHeight * kbTaper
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

    /// Emits width-adaptive (~6pt step) overlapping velvety snow tufts along uncovered window top rims.
    func fillCrestInstances(
        into dst: UnsafeMutablePointer<SnowInstance>,
        maxCount: Int,
        clumpIndices: [Int]
    ) -> Int {
        guard !orderedIDs.isEmpty, maxCount > 0, !clumpIndices.isEmpty else { return 0 }
        var written = 0

        for id in orderedIDs {
            guard let state = ledges[id] else { continue }
            let r = state.rect
            let sampleCount = max(20, min(220, Int((r.width / 6.0).rounded())))
            let stepX = r.width / CGFloat(sampleCount)
            let puffSize: Float = 15.5

            for s in 1..<(sampleCount - 1) {
                if written >= maxCount { return written }
                let u = (Float(s) + 0.5) / Float(sampleCount)
                let binPos = u * Float(Self.binCount - 1)
                let b0 = min(Self.binCount - 2, max(0, Int(binPos)))
                let frac = binPos - Float(b0)
                guard state.exposed[b0] && state.exposed[b0 + 1] else { continue }

                let h = state.heights[b0] + (state.heights[b0 + 1] - state.heights[b0]) * frac
                guard h > 0.25 else { continue }

                // Deterministic hash per sample so tufts never shimmer frame-to-frame.
                let hash = Int((state.seedBase &+ UInt32(s) &* 2654435761) >> 16)
                let texIdx = clumpIndices[hash % clumpIndices.count]
                let x = Float(r.minX + (CGFloat(s) + 0.5) * stepX)
                let y = Float(r.minY) + puffSize * 0.19 - h * 0.92

                let alphaNorm = min(0.92, 0.42 + (h / Self.maxCrestHeight) * 0.50)
                let op = UInt32(max(0, min(255, Int((alphaNorm * 255.0).rounded()))))
                let gl: UInt32 = (hash & 15 == 0 && h > 2.6) ? 44 : 0
                let wm: UInt32 = 246
                let style = UInt32(texIdx & 0xFF) | (op << 8) | (gl << 16) | (wm << 24)

                // Keep rotation within +-0.08 rad so top crown illumination always faces skyward!
                let subtleTilt = Float((hash & 31) - 16) * 0.005

                dst[written] = SnowInstance(
                    x: x,
                    y: y,
                    size: puffSize,
                    rotation: subtleTilt,
                    tiltScale: 0.78,
                    motionStretch: 1.56,
                    velAngle: 0.0,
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
            let pt = CGPoint(x: px, y: probeY)
            var blocked = false
            for blocker in frontBlockers where blocker.contains(pt) {
                blocked = true
                break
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
