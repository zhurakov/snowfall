import CoreGraphics
import Foundation

/// Compact 2D incompressible Navier-Stokes fluid solver (Stam semi-Lagrangian + Fedkiw vorticity confinement
/// + Red-Black SOR Helmholtz-Hodge projection) on a 96x60 L1-resident float grid.
final class FluidField: @unchecked Sendable {
    let cols: Int
    let rows: Int
    private(set) var viewportWidth: Float
    private(set) var viewportHeight: Float

    private var u: [Float]
    private var v: [Float]
    private var uTmp: [Float]
    private var vTmp: [Float]
    private var pressure: [Float]
    private var divergence: [Float]
    private var curl: [Float]
    private var solid: [UInt8]
    private var hasEnergy: Bool = false

    init(cols: Int = 96, rows: Int = 60, width: CGFloat, height: CGFloat) {
        self.cols = max(16, cols)
        self.rows = max(12, rows)
        self.viewportWidth = Float(max(width, 1))
        self.viewportHeight = Float(max(height, 1))
        let n = self.cols * self.rows
        self.u = [Float](repeating: 0, count: n)
        self.v = [Float](repeating: 0, count: n)
        self.uTmp = [Float](repeating: 0, count: n)
        self.vTmp = [Float](repeating: 0, count: n)
        self.pressure = [Float](repeating: 0, count: n)
        self.divergence = [Float](repeating: 0, count: n)
        self.curl = [Float](repeating: 0, count: n)
        self.solid = [UInt8](repeating: 0, count: n)
    }

    func resize(width: CGFloat, height: CGFloat) {
        viewportWidth = Float(max(width, 1))
        viewportHeight = Float(max(height, 1))
    }

    /// Marks interiors of open windows as aerodynamic obstacles so wakes curl around window corners.
    func setObstacles(windowRects: [CGRect]) {
        for i in solid.indices { solid[i] = 0 }
        guard !windowRects.isEmpty else { return }

        let cellW = viewportWidth / Float(cols)
        let cellH = viewportHeight / Float(rows)
        for rect in windowRects {
            let insetRect = rect.insetBy(dx: 8, dy: 8)
            guard insetRect.width > 8, insetRect.height > 8 else { continue }
            let x0 = max(1, Int(Float(insetRect.minX) / cellW))
            let x1 = min(cols - 2, Int(Float(insetRect.maxX) / cellW))
            let y0 = max(1, Int(Float(insetRect.minY) / cellH))
            let y1 = min(rows - 2, Int(Float(insetRect.maxY) / cellH))
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 {
                let rowBase = y * cols
                for x in x0...x1 {
                    solid[rowBase + x] = 1
                    u[rowBase + x] = 0
                    v[rowBase + x] = 0
                }
            }
        }
    }

    /// Injects a smooth Gaussian momentum wake from cursor sweeps or dragged windows.
    func splatJet(x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat, radius: CGFloat, strength: Float = 1.0) {
        let speed = hypot(Float(vx), Float(vy))
        guard speed > 1.0 else { return }
        hasEnergy = true

        let cellW = viewportWidth / Float(cols)
        let cellH = viewportHeight / Float(rows)
        let gx = Float(x) / cellW
        let gy = Float(y) / cellH
        let rx = max(1.2, Float(radius) / cellW)
        let ry = max(1.2, Float(radius) / cellH)

        let minX = max(1, Int(floor(gx - rx * 1.8)))
        let maxX = min(cols - 2, Int(ceil(gx + rx * 1.8)))
        let minY = max(1, Int(floor(gy - ry * 1.8)))
        let maxY = min(rows - 2, Int(ceil(gy + ry * 1.8)))
        guard minX <= maxX, minY <= maxY else { return }

        let clampedScale = min(260.0 / speed, 1.0) * strength
        let jx = Float(vx) * clampedScale
        let jy = Float(vy) * clampedScale
        let invRx2 = 1.0 / (rx * rx)
        let invRy2 = 1.0 / (ry * ry)

        for cy in minY...maxY {
            let dy = (Float(cy) + 0.5 - gy)
            let dy2 = dy * dy * invRy2
            let rowBase = cy * cols
            for cx in minX...maxX {
                let idx = rowBase + cx
                if solid[idx] != 0 { continue }
                let dx = (Float(cx) + 0.5 - gx)
                let d2 = dx * dx * invRx2 + dy2
                if d2 >= 3.2 { continue }
                let w = exp(-d2)
                u[idx] = max(-280, min(280, u[idx] + jx * w))
                v[idx] = max(-280, min(280, v[idx] + jy * w))
            }
        }
    }

    /// Advances incompressible Navier-Stokes by `dt` seconds. Sleeps at 0.0% CPU when quiescent.
    func step(dt: CGFloat) {
        guard hasEnergy else { return }
        let dtF = min(max(Float(dt), 1.0 / 120.0), 1.0 / 20.0)
        let cellW = viewportWidth / Float(cols)
        let cellH = viewportHeight / Float(rows)

        // 1. Fedkiw-Stam-Jensen vorticity confinement scaled by physical mesh spacing `h`.
        applyVorticityConfinement(dt: dtF, cellW: cellW, cellH: cellH)

        // 2. Semi-Lagrangian advection + smooth physical air damping.
        let damping = pow(Float(0.42), dtF)

        for y in 1..<(rows - 1) {
            let rowBase = y * cols
            for x in 1..<(cols - 1) {
                let idx = rowBase + x
                if solid[idx] != 0 {
                    uTmp[idx] = 0
                    vTmp[idx] = 0
                    continue
                }
                let backX = Float(x) - (u[idx] * dtF) / cellW
                let backY = Float(y) - (v[idx] * dtF) / cellH
                let (au, av) = sampleGrid(uField: u, vField: v, gx: backX, gy: backY)
                uTmp[idx] = au * damping
                vTmp[idx] = av * damping
            }
        }
        swap(&u, &uTmp)
        swap(&v, &vTmp)

        // 3. Enforce isotropic divergence-free incompressibility (Red-Black SOR projection).
        let peakSq = projectIncompressible(iterations: 8, cellW: cellW, cellH: cellH)
        if peakSq < 0.64 {
            // Peak air drift < 0.8 pt/s (< 0.013 px/frame): zero out and sleep at 0.0% CPU.
            for i in u.indices {
                u[i] = 0
                v[i] = 0
                pressure[i] = 0
            }
            hasEnergy = false
        }
    }

    /// Bilinearly samples fluid air velocity `(dx, dy)` in pt/s at view coordinates `(x, y)`.
    @inline(__always)
    func sample(x: CGFloat, y: CGFloat) -> (dx: CGFloat, dy: CGFloat) {
        guard hasEnergy else { return (0, 0) }
        let gx = (Float(x) / viewportWidth) * Float(cols) - 0.5
        let gy = (Float(y) / viewportHeight) * Float(rows) - 0.5
        if gx < 0 || gy < 0 || gx >= Float(cols - 1) || gy >= Float(rows - 1) {
            return (0, 0)
        }
        let (su, sv) = sampleGrid(uField: u, vField: v, gx: gx, gy: gy)
        return (CGFloat(su), CGFloat(sv))
    }

    var rmsDivergence: Float {
        let inv2W = 0.5 / max(viewportWidth / Float(cols), 1)
        let inv2H = 0.5 / max(viewportHeight / Float(rows), 1)
        var sumSq: Float = 0
        var count = 0
        for y in 1..<(rows - 1) {
            let rb = y * cols
            for x in 1..<(cols - 1) where solid[rb + x] == 0 {
                let d = (u[rb + x + 1] - u[rb + x - 1]) * inv2W + (v[rb + cols + x] - v[rb - cols + x]) * inv2H
                sumSq += d * d
                count += 1
            }
        }
        return count > 0 ? sqrt(sumSq / Float(count)) : 0
    }

    private func applyVorticityConfinement(dt: Float, cellW: Float, cellH: Float) {
        let inv2W = 0.5 / max(cellW, 1)
        let inv2H = 0.5 / max(cellH, 1)
        for y in 1..<(rows - 1) {
            let rb = y * cols
            for x in 1..<(cols - 1) {
                let idx = rb + x
                if solid[idx] != 0 {
                    curl[idx] = 0
                    continue
                }
                let dvdx = (v[idx + 1] - v[idx - 1]) * inv2W
                let dudy = (u[idx + cols] - u[idx - cols]) * inv2H
                curl[idx] = dvdx - dudy
            }
        }

        // Lyapunov-stable Fedkiw scaling (`eps = 0.48 < -ln(0.42) = 0.867` guarantees strict decay to 0).
        let h = 0.5 * (cellW + cellH)
        let vorticityImpulse: Float = 0.48 * h * dt

        for y in 2..<(rows - 2) {
            let rb = y * cols
            for x in 2..<(cols - 2) {
                let idx = rb + x
                if solid[idx] != 0 { continue }
                let speedGate = min(1.0, (u[idx] * u[idx] + v[idx] * v[idx]) * (1.0 / 100.0))
                if speedGate < 0.015 { continue }
                let gradX = (abs(curl[idx + 1]) - abs(curl[idx - 1])) * 0.5
                let gradY = (abs(curl[idx + cols]) - abs(curl[idx - cols])) * 0.5
                let len = sqrt(gradX * gradX + gradY * gradY) + 1e-5
                let nx = gradX / len
                let ny = gradY / len
                let w = curl[idx] * speedGate
                u[idx] += ny * w * vorticityImpulse
                v[idx] -= nx * w * vorticityImpulse
            }
        }
    }

    private func projectIncompressible(iterations: Int, cellW: Float, cellH: Float) -> Float {
        // Isotropic Poisson solve even on ultrawide/portrait aspect ratios (`cellW != cellH`).
        let ix2 = 1.0 / max(cellW * cellW, 1.0)
        let iy2 = 1.0 / max(cellH * cellH, 1.0)
        let denom = 1.0 / (2.0 * (ix2 + iy2))
        let inv2W = 0.5 / max(cellW, 1.0)
        let inv2H = 0.5 / max(cellH, 1.0)

        for y in 1..<(rows - 1) {
            let rb = y * cols
            for x in 1..<(cols - 1) {
                let idx = rb + x
                if solid[idx] != 0 {
                    divergence[idx] = 0
                    pressure[idx] = 0
                    continue
                }
                let uR = solid[idx + 1] != 0 ? 0 : u[idx + 1]
                let uL = solid[idx - 1] != 0 ? 0 : u[idx - 1]
                let vD = solid[idx + cols] != 0 ? 0 : v[idx + cols]
                let vU = solid[idx - cols] != 0 ? 0 : v[idx - cols]
                divergence[idx] = -((uR - uL) * inv2W + (vD - vU) * inv2H)
                pressure[idx] *= 0.65
            }
        }

        let omega: Float = 1.35
        for _ in 0..<iterations {
            for parity in 0...1 {
                for y in 1..<(rows - 1) {
                    let rb = y * cols
                    var x = 1 + ((y + parity) & 1)
                    while x < cols - 1 {
                        let idx = rb + x
                        if solid[idx] == 0 {
                            let pC = pressure[idx]
                            let pR = solid[idx + 1] != 0 ? pC : pressure[idx + 1]
                            let pL = solid[idx - 1] != 0 ? pC : pressure[idx - 1]
                            let pD = solid[idx + cols] != 0 ? pC : pressure[idx + cols]
                            let pU = solid[idx - cols] != 0 ? pC : pressure[idx - cols]
                            let gs = (divergence[idx] + (pL + pR) * ix2 + (pU + pD) * iy2) * denom
                            pressure[idx] = pC + omega * (gs - pC)
                        }
                        x += 2
                    }
                }
            }
        }

        var peakSq: Float = 0
        for y in 1..<(rows - 1) {
            let rb = y * cols
            for x in 1..<(cols - 1) {
                let idx = rb + x
                if solid[idx] != 0 {
                    u[idx] = 0
                    v[idx] = 0
                    continue
                }
                let pC = pressure[idx]
                let pR = solid[idx + 1] != 0 ? pC : pressure[idx + 1]
                let pL = solid[idx - 1] != 0 ? pC : pressure[idx - 1]
                let pD = solid[idx + cols] != 0 ? pC : pressure[idx + cols]
                let pU = solid[idx - cols] != 0 ? pC : pressure[idx - cols]
                let nu = u[idx] - (pR - pL) * inv2W
                let nv = v[idx] - (pD - pU) * inv2H
                u[idx] = nu
                v[idx] = nv
                let s2 = nu * nu + nv * nv
                if s2 > peakSq { peakSq = s2 }
            }
        }
        return peakSq
    }

    @inline(__always)
    private func sampleGrid(uField: [Float], vField: [Float], gx: Float, gy: Float) -> (Float, Float) {
        let cx = min(Float(cols - 2), max(0.0, gx))
        let cy = min(Float(rows - 2), max(0.0, gy))
        let x0 = Int(cx)
        let y0 = Int(cy)
        let tx = cx - Float(x0)
        let ty = cy - Float(y0)
        let i00 = y0 * cols + x0
        let i10 = i00 + 1
        let i01 = i00 + cols
        let i11 = i01 + 1

        let u0 = uField[i00] + (uField[i10] - uField[i00]) * tx
        let u1 = uField[i01] + (uField[i11] - uField[i01]) * tx
        let v0 = vField[i00] + (vField[i10] - vField[i00]) * tx
        let v1 = vField[i01] + (vField[i11] - vField[i01]) * tx
        return (u0 + (u1 - u0) * ty, v0 + (v1 - v0) * ty)
    }
}
