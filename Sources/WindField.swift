import CoreGraphics
import Foundation

/// Divergence-free atmospheric wind field: wandering breeze, smooth coherent gusts,
/// multi-scale streamfunction curl waves, and drifting Gaussian air eddies.
struct WindField: Sendable {
    private struct Vortex: Sendable {
        var cx: CGFloat
        var cy: CGFloat
        var invR2: CGFloat
        var omega: CGFloat
    }

    private(set) var time: CGFloat = 0
    private var breezeX: CGFloat = 0
    private var gustSignedAmp: CGFloat = 0
    private var vortices: (Vortex, Vortex, Vortex) = (
        Vortex(cx: 0, cy: 0, invR2: 1, omega: 0),
        Vortex(cx: 0, cy: 0, invR2: 1, omega: 0),
        Vortex(cx: 0, cy: 0, invR2: 1, omega: 0)
    )

    init(time: CGFloat = 0) {
        setTime(time)
    }

    mutating func advance(dt: CGFloat) {
        setTime(time + dt)
    }

    mutating func setTime(_ newTime: CGFloat) {
        time = newTime
        let t = newTime

        // Prevailing breeze with calm winter lulls and gentle directional wander.
        breezeX =
            12.0 * sin(t * 0.041) +
            7.8 * sin(t * 0.079 + 1.62) +
            4.4 * sin(t * 0.023 + 0.45)

        // Smooth C-infinity directional envelope (never snaps abruptly between + and -).
        let dirWave = 0.72 * sin(t * 0.029 + 0.7) + 0.28 * sin(t * 0.067 - 1.15)
        gustSignedAmp = gustStrength(at: t) * dirWave

        // Three slowly drifting divergence-free Lamb-Oseen eddies in periodic 1800x1200 world tiles.
        let r1: CGFloat = 240.0
        let peak1 = 16.5 * sin(t * 0.19 + 0.4)
        let v1 = Vortex(
            cx: t * 28.0 + 190.0 * sin(t * 0.053),
            cy: t * 19.0 + 140.0 * cos(t * 0.047),
            invR2: 1.0 / (r1 * r1),
            omega: peak1 / (0.295 * r1)
        )

        let r2: CGFloat = 330.0
        let peak2 = 14.0 * sin(t * 0.137 + 2.3)
        let v2 = Vortex(
            cx: -t * 21.0 + 620.0 + 210.0 * cos(t * 0.039),
            cy: t * 24.0 + 480.0 + 160.0 * sin(t * 0.061),
            invR2: 1.0 / (r2 * r2),
            omega: peak2 / (0.295 * r2)
        )

        let r3: CGFloat = 185.0
        let peak3 = 12.5 * cos(t * 0.24 - 0.9)
        let v3 = Vortex(
            cx: t * 34.0 - 410.0 + 150.0 * sin(t * 0.083),
            cy: t * 31.0 - 290.0 + 120.0 * cos(t * 0.071),
            invR2: 1.0 / (r3 * r3),
            omega: peak3 / (0.295 * r3)
        )

        vortices = (v1, v2, v3)
    }

    /// Wind velocity in points per second at global desktop coordinates `(worldX, worldY)`.
    func sample(worldX x: CGFloat, worldY y: CGFloat, depth: CGFloat) -> (dx: CGFloat, dy: CGFloat) {
        let t = time
        let parallax = 0.34 + depth * 0.84

        // Traveling gust front sweeping smoothly across displays.
        let gustWavePhase = x * 0.0022 + y * 0.00072 - t * 0.44
        let gustCarrier = 0.56 + 0.44 * sin(gustWavePhase)
        let gustX = gustSignedAmp * gustCarrier

        // Large-scale divergence-free streamfunction curl waves.
        let k1x: CGFloat = 0.0041
        let k1y: CGFloat = 0.0049
        let p1 = x * k1x + t * 0.16 + depth * 1.25
        let q1 = y * k1y - t * 0.12 + 0.6
        let a1: CGFloat = 1420.0
        let dpsi1_dx = a1 * k1x * cos(p1) * cos(q1)
        let dpsi1_dy = -a1 * k1y * sin(p1) * sin(q1)

        let k2x: CGFloat = 0.0084
        let k2y: CGFloat = 0.0078
        let p2 = x * k2x - t * 0.24 + 2.1
        let q2 = y * k2y + t * 0.19 + depth * 2.2
        let a2: CGFloat = 540.0
        let dpsi2_dx = a2 * k2x * cos(p2) * sin(q2)
        let dpsi2_dy = a2 * k2y * sin(p2) * cos(q2)

        var eddyVx = dpsi1_dy + dpsi2_dy
        var eddyVy = -(dpsi1_dx + dpsi2_dx)

        // Local drifting Gaussian air pockets: flakes curve and briefly buoy inside eddies.
        let (e1x, e1y) = Self.sampleVortex(vortices.0, x: x, y: y)
        let (e2x, e2y) = Self.sampleVortex(vortices.1, x: x, y: y)
        let (e3x, e3y) = Self.sampleVortex(vortices.2, x: x, y: y)
        eddyVx += e1x + e2x + e3x
        eddyVy += e1y + e2y + e3y

        let dx = (breezeX + gustX + eddyVx) * parallax
        let dy = (eddyVy * 0.68 - abs(gustX) * 0.075) * parallax
        return (dx, dy)
    }

    func sample(x: CGFloat, y: CGFloat, depth: CGFloat) -> (dx: CGFloat, dy: CGFloat) {
        sample(worldX: x, worldY: y, depth: depth)
    }

    func gustStrength(at t: CGFloat) -> CGFloat {
        let swellA = max(0, sin(t * 0.093))
        let swellB = max(0, sin(t * 0.057 + 2.05))
        let micro = max(0, sin(t * 0.167 + 0.85))
        return 5.0 + 30.0 * pow(swellA, 3) + 19.0 * pow(swellB, 4) + 6.5 * pow(micro, 5)
    }

    @inline(__always)
    private static func sampleVortex(_ v: Vortex, x: CGFloat, y: CGFloat) -> (CGFloat, CGFloat) {
        guard abs(v.omega) > 0.0001 else { return (0, 0) }
        let dx = remainder(x - v.cx, 3200.0)
        let dy = remainder(y - v.cy, 2400.0)
        let arg = (dx * dx + dy * dy) * v.invR2
        if arg >= 4.0 { return (0, 0) }
        // C3-smooth Wendland/quartic radial swirl kernel: zero `exp()` calls, exact div(u) == 0.
        let t = 1.0 - arg * 0.25
        let t2 = t * t
        let swirl = v.omega * (t2 * t2)
        return (-dy * swirl, dx * swirl)
    }
}
