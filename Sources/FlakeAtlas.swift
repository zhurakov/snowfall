import CoreGraphics
import Foundation

enum FlakeKind: Int, CaseIterable, Sendable {
    case dendrite
    case plate
    case aggregate
    case clump
    case pellet
    case bokeh

    /// Flat crystal habits tumble edge-on in 3D and can catch cold sky glints.
    var isCrystalline: Bool {
        switch self {
        case .dendrite, .plate, .aggregate:
            return true
        case .clump, .pellet, .bokeh:
            return false
        }
    }

    /// Minimum foreshortening ratio when tumbling edge-on.
    var minTiltScale: CGFloat {
        switch self {
        case .dendrite, .plate:
            return 0.24
        case .aggregate:
            return 0.44
        case .clump:
            return 0.72
        case .pellet, .bokeh:
            return 1.0
        }
    }
}

struct FlakeTexture: Sendable {
    let kind: FlakeKind
    let pixelSize: Int
    let coverage: Double
    let edgeEnergy: Double
    let borderMaxAlpha: UInt8
    let hash: UInt64
}

struct FlakeAtlasSheet: Sendable {
    let textures: [FlakeTexture]
    let tileSize: Int
    let columns: Int
    let rows: Int
    let width: Int
    let height: Int
    /// Premultiplied RGBA8 pixels for the entire `width x height` packed atlas.
    let premultipliedPixels: [UInt8]
}

/// Pre-renders a 64-tile snow morphology atlas with optical PSF softness and 3D sky shading.
enum FlakeAtlas {
    static let texturePixelSize = 128
    static let atlasColumns = 8
    static let atlasRows = 8

    static func makeSheet(seed: UInt64 = 0x51F10A7E) -> FlakeAtlasSheet {
        var rng = RNG(seed: seed)
        var textures: [FlakeTexture] = []
        textures.reserveCapacity(atlasColumns * atlasRows)
        var rawTiles: [[UInt8]] = []
        rawTiles.reserveCapacity(atlasColumns * atlasRows)

        for _ in 0..<12 {
            let (tex, premul) = renderDendrite(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }
        for _ in 0..<8 {
            let (tex, premul) = renderPlate(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }
        for _ in 0..<14 {
            let (tex, premul) = renderAggregate(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }
        for _ in 0..<14 {
            let (tex, premul) = renderClump(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }
        for _ in 0..<8 {
            let (tex, premul) = renderPellet(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }
        for _ in 0..<8 {
            let (tex, premul) = renderBokeh(rng: &rng)
            textures.append(tex)
            rawTiles.append(premul)
        }

        let tile = texturePixelSize
        let width = atlasColumns * tile
        let height = atlasRows * tile
        var sheet = [UInt8](repeating: 0, count: width * height * 4)

        for (index, tileBytes) in rawTiles.enumerated() {
            let col = index % atlasColumns
            let row = index / atlasColumns
            let dstOriginX = col * tile
            let dstOriginY = row * tile
            for y in 0..<tile {
                let srcRowStart = y * tile * 4
                let dstRowStart = ((dstOriginY + y) * width + dstOriginX) * 4
                sheet.replaceSubrange(
                    dstRowStart..<(dstRowStart + tile * 4),
                    with: tileBytes[srcRowStart..<(srcRowStart + tile * 4)]
                )
            }
        }

        return FlakeAtlasSheet(
            textures: textures,
            tileSize: tile,
            columns: atlasColumns,
            rows: atlasRows,
            width: width,
            height: height,
            premultipliedPixels: sheet
        )
    }

    static func make(seed: UInt64 = 0x51F10A7E) -> [FlakeTexture] {
        makeSheet(seed: seed).textures
    }

    static func indices(for kind: FlakeKind, in textures: [FlakeTexture]) -> [Int] {
        textures.indices.filter { textures[$0].kind == kind }
    }

    // MARK: - 1. Stellar Fern Dendrites (soft optical micro-diffusion)

    private static func renderDendrite(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        let rotation = rng.range(0, CGFloat.pi / 3)
        let maxRadius = CGFloat(size) * rng.range(0.27, 0.34)

        stampGlow(&pixels, size: size, cx: cx, cy: cy, radius: maxRadius * 0.92, alpha: 0.13)

        let pairCount = rng.int(3..<5)
        var branchStations: [(along: CGFloat, relLen: CGFloat, angle: CGFloat)] = []
        for p in 0..<pairCount {
            let baseAlong = 0.27 + CGFloat(p) * (0.54 / CGFloat(max(pairCount - 1, 1)))
            let along = min(0.84, max(0.24, baseAlong + rng.range(-0.04, 0.04)))
            let relLen = rng.range(0.20, 0.34) * (1.10 - along * 0.72)
            let branchAngle = CGFloat.pi / 3 + rng.range(-0.06, 0.06)
            branchStations.append((along, relLen, branchAngle))
        }

        let coreHexR = maxRadius * rng.range(0.17, 0.25)
        stampHexagon(
            &pixels,
            size: size,
            cx: cx,
            cy: cy,
            radius: coreHexR,
            rotation: rotation,
            fillAlpha: 0.36,
            rimAlpha: 0.50
        )

        let mainWidth = rng.range(1.30, 1.95)
        for arm in 0..<6 {
            let baseAngle = rotation + CGFloat(arm) * (CGFloat.pi / 3) + rng.range(-0.03, 0.03)
            let length = maxRadius * rng.range(0.87, 1.0)
            drawDendriteArm(
                &pixels,
                size: size,
                cx: cx,
                cy: cy,
                angle: baseAngle,
                length: length,
                width: mainWidth,
                stations: branchStations,
                rng: &rng
            )
        }

        stampDisc(&pixels, size: size, cx: cx, cy: cy, radius: rng.range(2.6, 3.8), alpha: 0.80, softness: 2.0)
        // Delicate lens PSF softening so crystals look optically photographed, never harsh CAD lines.
        opticalSoften(&pixels, size: size, mix: 0.45)
        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.18)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .dendrite)
    }

    private static func drawDendriteArm(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        angle: CGFloat,
        length: CGFloat,
        width: CGFloat,
        stations: [(along: CGFloat, relLen: CGFloat, angle: CGFloat)],
        rng: inout RNG
    ) {
        let steps = Int(length * 2.2)
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(max(steps, 1))
            let r = t * length
            let taper = width * (1.0 - t * 0.58)
            let px = cx + cos(angle) * r
            let py = cy + sin(angle) * r
            stampDisc(&pixels, size: size, cx: px, cy: py, radius: taper, alpha: 0.76 - t * 0.16, softness: 1.8)
        }

        for station in stations {
            let originR = station.along * length * rng.range(0.96, 1.04)
            let ox = cx + cos(angle) * originR
            let oy = cy + sin(angle) * originR
            let bLen = length * station.relLen * rng.range(0.90, 1.10)
            for side: CGFloat in [-1, 1] {
                if rng.bool(probability: 0.08) { continue }
                let bAngle = angle + side * station.angle
                let bSteps = max(2, Int(bLen * 2.2))
                for step in 0...bSteps {
                    let t = CGFloat(step) / CGFloat(bSteps)
                    let px = ox + cos(bAngle) * t * bLen
                    let py = oy + sin(bAngle) * t * bLen
                    stampDisc(
                        &pixels,
                        size: size,
                        cx: px,
                        cy: py,
                        radius: width * 0.68 * (1.0 - t * 0.48),
                        alpha: 0.62 - t * 0.15,
                        softness: 1.5
                    )
                }
                if bLen > 6.5 {
                    let subOriginX = ox + cos(bAngle) * bLen * 0.55
                    let subOriginY = oy + sin(bAngle) * bLen * 0.55
                    let subAngle = bAngle + side * (CGFloat.pi / 3)
                    let subLen = bLen * 0.34
                    let subSteps = max(2, Int(subLen * 2.0))
                    for step in 0...subSteps {
                        let t = CGFloat(step) / CGFloat(subSteps)
                        stampDisc(
                            &pixels,
                            size: size,
                            cx: subOriginX + cos(subAngle) * t * subLen,
                            cy: subOriginY + sin(subAngle) * t * subLen,
                            radius: 0.90 * (1.0 - t * 0.4),
                            alpha: 0.44,
                            softness: 1.3
                        )
                    }
                }
            }
        }
    }

    // MARK: - 2. Translucent Hexagonal & Sector Ice Plates (no harsh wheel spokes)

    private static func renderPlate(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        let rotation = rng.range(0, CGFloat.pi / 3)
        let outerR = CGFloat(size) * rng.range(0.21, 0.29)

        stampGlow(&pixels, size: size, cx: cx, cy: cy, radius: outerR * 1.12, alpha: 0.12)
        stampHexagon(
            &pixels,
            size: size,
            cx: cx,
            cy: cy,
            radius: outerR,
            rotation: rotation,
            fillAlpha: rng.range(0.26, 0.40),
            rimAlpha: rng.range(0.50, 0.68)
        )

        // Delicate nested hexagonal growth steps (authentic Bentley ice-plate habit).
        let midR = outerR * rng.range(0.56, 0.72)
        stampHexagon(
            &pixels,
            size: size,
            cx: cx,
            cy: cy,
            radius: midR,
            rotation: rotation,
            fillAlpha: 0.12,
            rimAlpha: 0.32
        )

        if rng.bool(probability: 0.65) {
            stampHexagon(
                &pixels,
                size: size,
                cx: cx,
                cy: cy,
                radius: outerR * rng.range(0.26, 0.38),
                rotation: rotation,
                fillAlpha: 0.16,
                rimAlpha: 0.28
            )
        }

        // Subtle outer corner ridges (only on outer half of radius, never bicycle spokes) + optional sector petals.
        let hasSectorPetals = rng.bool(probability: 0.58)
        let petalR = outerR * rng.range(0.18, 0.26)
        for arm in 0..<6 {
            let a = rotation + CGFloat(arm) * (CGFloat.pi / 3)
            let startR = outerR * 0.52
            let endR = outerR * 0.96
            let steps = 8
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let r = startR + (endR - startR) * t
                stampDisc(
                    &pixels,
                    size: size,
                    cx: cx + cos(a) * r,
                    cy: cy + sin(a) * r,
                    radius: 1.0,
                    alpha: 0.22 * (1.0 - abs(t - 0.5)),
                    softness: 1.8
                )
            }
            if hasSectorPetals {
                let vx = cx + cos(a) * (outerR + petalR * 0.34)
                let vy = cy + sin(a) * (outerR + petalR * 0.34)
                stampHexagon(
                    &pixels,
                    size: size,
                    cx: vx,
                    cy: vy,
                    radius: petalR * 0.62,
                    rotation: a,
                    fillAlpha: 0.32,
                    rimAlpha: 0.48
                )
            }
        }

        opticalSoften(&pixels, size: size, mix: 0.55)
        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.22)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .plate)
    }

    // MARK: - 3. Rimed Cottony-Crystalline Aggregates (organic hybrid flakes)

    private static func renderAggregate(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        stampGlow(&pixels, size: size, cx: cx, cy: cy, radius: CGFloat(size) * 0.26, alpha: 0.13)

        // Soft airy rime-snow body first so the aggregate feels fluffy rather than spiky needles.
        let rimePuffs = rng.int(6..<10)
        for _ in 0..<rimePuffs {
            let angle = rng.range(0, CGFloat.pi * 2)
            let dist = pow(rng.cgUnit(), 0.75) * 11.5
            stampEllipse(
                &pixels,
                size: size,
                cx: cx + cos(angle) * dist,
                cy: cy + sin(angle) * dist,
                rx: rng.range(5.5, 11.0),
                ry: rng.range(5.0, 10.2),
                alpha: rng.range(0.26, 0.50),
                softness: rng.range(3.0, 4.8)
            )
        }

        // Delicate feathered crystal tips emerging from the soft rime cluster.
        let subCrystals = 2
        for idx in 0..<subCrystals {
            let offsetScale: CGFloat = idx == 0 ? 3.0 : 8.0
            let ox = cx + rng.range(-offsetScale, offsetScale)
            let oy = cy + rng.range(-offsetScale, offsetScale)
            let subRot = rng.range(0, CGFloat.pi)
            let aspect = rng.range(0.55, 0.92)
            let subRadius = CGFloat(size) * rng.range(0.18, 0.26)
            let tiltAxis = rng.range(0, CGFloat.pi)
            let cosT = cos(tiltAxis)
            let sinT = sin(tiltAxis)

            for arm in 0..<6 {
                if rng.bool(probability: 0.22) { continue }
                let a = subRot + CGFloat(arm) * (CGFloat.pi / 3) + rng.range(-0.09, 0.09)
                let armLen = subRadius * rng.range(0.72, 1.0)
                let steps = max(3, Int(armLen * 1.8))
                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let lx = cos(a) * t * armLen
                    let ly = sin(a) * t * armLen
                    let rx = (lx * cosT - ly * sinT) * aspect
                    let ry = lx * sinT + ly * cosT
                    let px = ox + rx * cosT + ry * sinT
                    let py = oy - rx * sinT + ry * cosT
                    stampDisc(
                        &pixels,
                        size: size,
                        cx: px,
                        cy: py,
                        radius: 1.55 * (1.0 - t * 0.50),
                        alpha: 0.56 - t * 0.16,
                        softness: 1.9
                    )
                }
            }
        }

        opticalSoften(&pixels, size: size, mix: 0.58)
        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.24)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .aggregate)
    }

    // MARK: - 4. Volumetric Fluffy Powder Clumps

    private static func renderClump(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        let lobes = rng.int(10..<16)
        let stretchAngle = rng.range(0, CGFloat.pi)
        let stretchX = rng.range(0.82, 1.22)
        let cosS = cos(stretchAngle)
        let sinS = sin(stretchAngle)

        stampGlow(&pixels, size: size, cx: cx, cy: cy, radius: CGFloat(size) * 0.27, alpha: 0.13)

        for _ in 0..<lobes {
            let angle = rng.range(0, CGFloat.pi * 2)
            let dist = pow(rng.cgUnit(), 0.68) * 15.0
            let lx = cos(angle) * dist * stretchX
            let ly = sin(angle) * dist / stretchX
            let ox = cx + lx * cosS - ly * sinS
            let oy = cy + lx * sinS + ly * cosS
            let rx = rng.range(6.0, 13.5)
            let ry = rng.range(5.5, 12.5)
            stampEllipse(
                &pixels,
                size: size,
                cx: ox,
                cy: oy,
                rx: rx,
                ry: ry,
                alpha: rng.range(0.24, 0.56),
                softness: rng.range(3.4, 5.8)
            )
        }
        stampDisc(&pixels, size: size, cx: cx - 2.2, cy: cy - 2.2, radius: rng.range(6.0, 9.5), alpha: 0.54, softness: 4.2)
        var tmp = pixels
        boxBlurHorizontal(src: pixels, dst: &tmp, size: size, radius: 1)
        boxBlurVertical(src: tmp, dst: &pixels, size: size, radius: 1)
        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.28)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .clump)
    }

    // MARK: - 5. Soft Graupel Pellets

    private static func renderPellet(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        stampGlow(&pixels, size: size, cx: cx, cy: cy, radius: CGFloat(size) * 0.24, alpha: 0.11)
        let blobs = rng.int(4..<8)
        for _ in 0..<blobs {
            stampEllipse(
                &pixels,
                size: size,
                cx: cx + rng.range(-6.5, 6.5),
                cy: cy + rng.range(-6.5, 6.5),
                rx: rng.range(9.5, 17.5),
                ry: rng.range(8.8, 16.0),
                alpha: rng.range(0.38, 0.72),
                softness: rng.range(3.8, 6.0)
            )
        }
        var tmp = pixels
        boxBlurHorizontal(src: pixels, dst: &tmp, size: size, radius: 1)
        boxBlurVertical(src: tmp, dst: &pixels, size: size, radius: 1)
        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.25)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .pellet)
    }

    // MARK: - 6. Creamy Cinema-Lens Bokeh (monotonic profile, zero target rings)

    private static func renderBokeh(rng: inout RNG) -> (FlakeTexture, [UInt8]) {
        let size = texturePixelSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        let radiusX = CGFloat(size) * rng.range(0.24, 0.29)
        let radiusY = radiusX * rng.range(0.86, 1.08)
        let rot = rng.range(0, CGFloat.pi)
        let cosR = cos(rot)
        let sinR = sin(rot)
        let baseAlpha = rng.range(0.56, 0.74)
        let exponent = rng.range(2.4, 3.1)

        // Smooth monotonic super-Gaussian lens blur disk (flat creamy center, velvety continuous rolloff).
        for y in 0..<size {
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - cx
                let dy = CGFloat(y) + 0.5 - cy
                let ux = (dx * cosR + dy * sinR) / radiusX
                let uy = (-dx * sinR + dy * cosR) / radiusY
                let r = sqrt(ux * ux + uy * uy)
                if r >= 1.55 { continue }

                let profile = exp(-pow(r, exponent))
                let lightBias = 1.0 - 0.14 * ((dx * 0.65 + dy * 0.75) / max(radiusX, 1))
                let alpha = max(0, min(1, baseAlpha * profile * max(0.78, min(1.15, lightBias))))
                blend(&pixels, size: size, x: x, y: y, alpha: alpha)
            }
        }

        // Organic out-of-focus snow tuft asymmetry inside the lens blur.
        for _ in 0..<4 {
            stampEllipse(
                &pixels,
                size: size,
                cx: cx + rng.range(-6.5, 6.5),
                cy: cy + rng.range(-6.5, 6.5),
                rx: radiusX * rng.range(0.32, 0.55),
                ry: radiusY * rng.range(0.32, 0.55),
                alpha: rng.range(0.08, 0.16),
                softness: 7.5
            )
        }

        // Wide 4-pass optical Gaussian approximation removes any trace of sharp inflection.
        var tmp = pixels
        boxBlurHorizontal(src: pixels, dst: &tmp, size: size, radius: 7)
        boxBlurVertical(src: tmp, dst: &pixels, size: size, radius: 7)
        boxBlurHorizontal(src: pixels, dst: &tmp, size: size, radius: 5)
        boxBlurVertical(src: tmp, dst: &pixels, size: size, radius: 5)

        illuminateVolumetric(&pixels, size: size, cx: cx, cy: cy, shadowStrength: 0.16)
        fadeEdges(&pixels, size: size)
        return finish(pixels, size: size, kind: .bokeh)
    }

    // MARK: - Signed-Distance Hexagon & Optical Raster Helpers

    private static func stampHexagon(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        radius: CGFloat,
        rotation: CGFloat,
        fillAlpha: CGFloat,
        rimAlpha: CGFloat
    ) {
        let softness: CGFloat = 2.0
        let bound = radius + softness + 2
        let minX = max(0, Int(floor(cx - bound)))
        let maxX = min(size - 1, Int(ceil(cx + bound)))
        let minY = max(0, Int(floor(cy - bound)))
        let maxY = min(size - 1, Int(ceil(cy + bound)))
        guard minX <= maxX, minY <= maxY else { return }

        let cosR = cos(-rotation)
        let sinR = sin(-rotation)
        let inradius = radius * 0.8660254

        for y in minY...maxY {
            for x in minX...maxX {
                let dx = CGFloat(x) + 0.5 - cx
                let dy = CGFloat(y) + 0.5 - cy
                let px = abs(dx * cosR - dy * sinR)
                let py = abs(dx * sinR + dy * cosR)
                let hexMetric = max(px * 0.8660254 + py * 0.5, py) - inradius
                if hexMetric >= softness { continue }

                var a: CGFloat = 0
                if hexMetric <= 0 {
                    a = fillAlpha
                } else {
                    let t = hexMetric / softness
                    let s = (1 - t) * (1 - t) * (3 - 2 * (1 - t))
                    a = fillAlpha * s
                }

                let rimDist = abs(hexMetric + 0.9)
                if rimDist < 2.2 {
                    let rt = 1.0 - rimDist / 2.2
                    a = max(a, rimAlpha * rt * rt)
                }
                blend(&pixels, size: size, x: x, y: y, alpha: a)
            }
        }
    }

    private static func stampGlow(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        radius: CGFloat,
        alpha: CGFloat
    ) {
        stampDisc(&pixels, size: size, cx: cx, cy: cy, radius: radius, alpha: alpha, softness: radius * 0.62)
    }

    private static func stampDisc(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        radius: CGFloat,
        alpha: CGFloat,
        softness: CGFloat
    ) {
        stampEllipse(
            &pixels,
            size: size,
            cx: cx,
            cy: cy,
            rx: radius,
            ry: radius,
            alpha: alpha,
            softness: softness
        )
    }

    private static func stampEllipse(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        rx: CGFloat,
        ry: CGFloat,
        alpha: CGFloat,
        softness: CGFloat = 1.6
    ) {
        let minX = max(0, Int(floor(cx - rx - softness - 1)))
        let maxX = min(size - 1, Int(ceil(cx + rx - 0 + softness + 1)))
        let minY = max(0, Int(floor(cy - ry - softness - 1)))
        let maxY = min(size - 1, Int(ceil(cy + ry + softness + 1)))
        guard minX <= maxX, minY <= maxY else { return }

        for y in minY...maxY {
            for x in minX...maxX {
                let nx = (CGFloat(x) + 0.5 - cx) / max(rx, 0.4)
                let ny = (CGFloat(y) + 0.5 - cy) / max(ry, 0.4)
                let d = sqrt(nx * nx + ny * ny)
                let edge = 1.0 + softness / max(rx, ry, 1)
                if d >= edge { continue }
                if d <= 1 {
                    blend(&pixels, size: size, x: x, y: y, alpha: alpha)
                } else {
                    let t = (d - 1) / max(edge - 1, 0.001)
                    let falloff = max(0, 1 - t)
                    let smooth = falloff * falloff * (3 - 2 * falloff)
                    blend(&pixels, size: size, x: x, y: y, alpha: alpha * smooth)
                }
            }
        }
    }

    private static func blend(_ pixels: inout [UInt8], size: Int, x: Int, y: Int, alpha: CGFloat) {
        let a = max(0, min(1, alpha))
        guard a > 0.002 else { return }
        let i = (y * size + x) * 4
        let dstA = CGFloat(pixels[i + 3]) / 255
        let outA = a + dstA * (1 - a)
        let src = a
        let dst = dstA * (1 - a)
        let r: CGFloat = 0.90
        let g: CGFloat = 0.95
        let b: CGFloat = 1.00
        let outR = r * src + (CGFloat(pixels[i]) / 255) * dst
        let outG = g * src + (CGFloat(pixels[i + 1]) / 255) * dst
        let outB = b * src + (CGFloat(pixels[i + 2]) / 255) * dst
        pixels[i] = UInt8(max(0, min(255, outR / max(outA, 0.001) * 255)))
        pixels[i + 1] = UInt8(max(0, min(255, outG / max(outA, 0.001) * 255)))
        pixels[i + 2] = UInt8(max(0, min(255, outB / max(outA, 0.001) * 255)))
        pixels[i + 3] = UInt8(max(0, min(255, outA * 255)))
    }

    /// Blends original crystal with a 1px optical blur (`mix` in 0..1) for filmic lens micro-softness.
    private static func opticalSoften(_ pixels: inout [UInt8], size: Int, mix: CGFloat) {
        var tmp = pixels
        var blurred = pixels
        boxBlurHorizontal(src: pixels, dst: &tmp, size: size, radius: 1)
        boxBlurVertical(src: tmp, dst: &blurred, size: size, radius: 1)
        let keep = 1.0 - mix
        for i in 0..<pixels.count {
            let v = CGFloat(pixels[i]) * keep + CGFloat(blurred[i]) * mix
            pixels[i] = UInt8(max(0, min(255, v)))
        }
    }

    /// Volumetric 3D shading: luminous winter crown top-left, cool blue-slate shadow bottom-right
    /// so snowflakes stay sculpted and visible against both dark night AND bright white wallpapers.
    private static func illuminateVolumetric(
        _ pixels: inout [UInt8],
        size: Int,
        cx: CGFloat,
        cy: CGFloat,
        shadowStrength: CGFloat
    ) {
        let maxR = CGFloat(size) * 0.42
        for y in 0..<size {
            for x in 0..<size {
                let i = (y * size + x) * 4
                guard pixels[i + 3] > 0 else { continue }
                let dx = (CGFloat(x) + 0.5 - cx) / maxR
                let dy = (CGFloat(y) + 0.5 - cy) / maxR
                let radial = max(0, 1.0 - sqrt(dx * dx + dy * dy))
                let dir = (-dx * 0.66 - dy * 0.75)
                let sunCrown = radial * 0.14 + max(0, dir) * 0.24
                let coolShade = max(0, -dir) * shadowStrength

                let r = CGFloat(pixels[i]) + 26.0 * sunCrown - 42.0 * coolShade
                let g = CGFloat(pixels[i + 1]) + 21.0 * sunCrown - 24.0 * coolShade
                let b = CGFloat(pixels[i + 2]) + 12.0 * sunCrown - 4.0 * coolShade
                pixels[i] = UInt8(max(0, min(255, r)))
                pixels[i + 1] = UInt8(max(0, min(255, g)))
                pixels[i + 2] = UInt8(max(0, min(255, b)))
            }
        }
    }

    private static func boxBlurHorizontal(src: [UInt8], dst: inout [UInt8], size: Int, radius: Int) {
        let window = CGFloat(radius * 2 + 1)
        for y in 0..<size {
            for x in 0..<size {
                var acc0: CGFloat = 0
                var acc1: CGFloat = 0
                var acc2: CGFloat = 0
                var acc3: CGFloat = 0
                for k in -radius...radius {
                    let sx = min(size - 1, max(0, x + k))
                    let i = (y * size + sx) * 4
                    acc0 += CGFloat(src[i])
                    acc1 += CGFloat(src[i + 1])
                    acc2 += CGFloat(src[i + 2])
                    acc3 += CGFloat(src[i + 3])
                }
                let o = (y * size + x) * 4
                dst[o] = UInt8(acc0 / window)
                dst[o + 1] = UInt8(acc1 / window)
                dst[o + 2] = UInt8(acc2 / window)
                dst[o + 3] = UInt8(acc3 / window)
            }
        }
    }

    private static func boxBlurVertical(src: [UInt8], dst: inout [UInt8], size: Int, radius: Int) {
        let window = CGFloat(radius * 2 + 1)
        for y in 0..<size {
            for x in 0..<size {
                var acc0: CGFloat = 0
                var acc1: CGFloat = 0
                var acc2: CGFloat = 0
                var acc3: CGFloat = 0
                for k in -radius...radius {
                    let sy = min(size - 1, max(0, y + k))
                    let i = (sy * size + x) * 4
                    acc0 += CGFloat(src[i])
                    acc1 += CGFloat(src[i + 1])
                    acc2 += CGFloat(src[i + 2])
                    acc3 += CGFloat(src[i + 3])
                }
                let o = (y * size + x) * 4
                dst[o] = UInt8(acc0 / window)
                dst[o + 1] = UInt8(acc1 / window)
                dst[o + 2] = UInt8(acc2 / window)
                dst[o + 3] = UInt8(acc3 / window)
            }
        }
    }

    /// Clean >= 7 px transparent margin around every 128x128 tile so mipmaps never bleed.
    private static func fadeEdges(_ pixels: inout [UInt8], size: Int) {
        let cx = CGFloat(size) * 0.5
        let cy = CGFloat(size) * 0.5
        let inner = CGFloat(size) * 0.35
        let outer = CGFloat(size) * 0.44
        for y in 0..<size {
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - cx
                let dy = CGFloat(y) + 0.5 - cy
                let d = sqrt(dx * dx + dy * dy)
                let i = (y * size + x) * 4
                if d >= outer {
                    pixels[i] = 0
                    pixels[i + 1] = 0
                    pixels[i + 2] = 0
                    pixels[i + 3] = 0
                } else if d > inner {
                    let t = (d - inner) / (outer - inner)
                    let fade = 1 - t * t * (3 - 2 * t)
                    pixels[i + 3] = UInt8(CGFloat(pixels[i + 3]) * fade)
                }
            }
        }
    }

    private static func finish(_ pixels: [UInt8], size: Int, kind: FlakeKind) -> (FlakeTexture, [UInt8]) {
        let premultiplied = premultiply(pixels)
        let tex = FlakeTexture(
            kind: kind,
            pixelSize: size,
            coverage: coverage(of: pixels),
            edgeEnergy: edgeEnergy(of: pixels, size: size),
            borderMaxAlpha: borderMaxAlpha(of: premultiplied, size: size, margin: 6),
            hash: hash(of: pixels)
        )
        return (tex, premultiplied)
    }

    private static func premultiply(_ pixels: [UInt8]) -> [UInt8] {
        var out = pixels
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Int(pixels[i + 3])
            out[i] = UInt8((Int(pixels[i]) * a) / 255)
            out[i + 1] = UInt8((Int(pixels[i + 1]) * a) / 255)
            out[i + 2] = UInt8((Int(pixels[i + 2]) * a) / 255)
        }
        return out
    }

    static func coverage(of pixels: [UInt8]) -> Double {
        var covered = 0
        let count = pixels.count / 4
        for i in 0..<count {
            if pixels[i * 4 + 3] > 16 { covered += 1 }
        }
        return Double(covered) / Double(count)
    }

    static func edgeEnergy(of pixels: [UInt8], size: Int) -> Double {
        var energy = 0.0
        var samples = 0
        for y in 1..<(size - 1) {
            for x in 1..<(size - 1) {
                let i = (y * size + x) * 4 + 3
                let dx = Int(pixels[i + 4]) - Int(pixels[i - 4])
                let dy = Int(pixels[i + size * 4]) - Int(pixels[i - size * 4])
                energy += Double(dx * dx + dy * dy)
                samples += 1
            }
        }
        return samples == 0 ? 0 : energy / Double(samples)
    }

    static func borderMaxAlpha(of pixels: [UInt8], size: Int, margin: Int) -> UInt8 {
        var maxA: UInt8 = 0
        for y in 0..<size {
            for x in 0..<size where x < margin || x >= size - margin || y < margin || y >= size - margin {
                let a = pixels[(y * size + x) * 4 + 3]
                if a > maxA { maxA = a }
            }
        }
        return maxA
    }

    static func hash(of pixels: [UInt8]) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for (index, byte) in pixels.enumerated() where index % 7 == 0 {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return h
    }
}
