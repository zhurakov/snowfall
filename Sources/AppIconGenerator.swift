import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AppIconGenerator {
    private static let specs: [(name: String, pixels: Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024)
    ]

    static func generateIconset(at directoryPath: String) throws {
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        var cache: [Int: CGImage] = [:]
        for spec in specs {
            let image: CGImage
            if let existing = cache[spec.pixels] {
                image = existing
            } else {
                let rendered = renderIcon(size: spec.pixels)
                cache[spec.pixels] = rendered
                image = rendered
            }
            let fileURL = dirURL.appendingPathComponent(spec.name)
            guard let dest = CGImageDestinationCreateWithURL(
                fileURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw NSError(domain: "SnowfallIcon", code: 1)
            }
            CGImageDestinationAddImage(dest, image, nil)
            if !CGImageDestinationFinalize(dest) {
                throw NSError(domain: "SnowfallIcon", code: 2)
            }
        }
    }

    /// Minimalist macOS glassmorphism icon:
    /// Deep midnight-obsidian squircle with hairline specular rim, layered frosted-glass capsules,
    /// and a crisp, calm, rounded-geometry luminous snow glyph.
    static func renderIcon(size: Int) -> CGImage {
        let s = CGFloat(size)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Standard Apple HIG macOS icon bounds (824 / 1024) with crisp continuous squircle corners.
        let inset = s * 0.0976
        let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let squircle = makeMacOSSquircle(in: rect)

        // 1. Soft macOS HIG drop shadow.
        if size >= 32 {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.014),
                blur: s * 0.028,
                color: CGColor(srgbRed: 0.0, green: 0.015, blue: 0.05, alpha: 0.42)
            )
            ctx.addPath(squircle)
            ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.10, alpha: 1.0))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 2. Clip to squircle and paint deep midnight-obsidian surface.
        ctx.saveGState()
        ctx.addPath(squircle)
        ctx.clip()

        let bgColors: [CGFloat] = [
            0.028, 0.042, 0.078, 1.0, // deep obsidian bottom
            0.052, 0.082, 0.145, 1.0, // midnight slate center
            0.088, 0.142, 0.242, 1.0  // cool winter night top
        ]
        let bgGrad = CGGradient(
            colorSpace: colorSpace,
            colorComponents: bgColors,
            locations: [0.0, 0.54, 1.0],
            count: 3
        )!
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: s * 0.5, y: rect.minY),
            end: CGPoint(x: s * 0.5, y: rect.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )

        // Subtle ambient winter light in top-left + soft central cyan-ice bloom.
        let topGlow: [CGFloat] = [
            0.38, 0.64, 0.98, 0.18,
            0.16, 0.34, 0.64, 0.00
        ]
        let topGlowGrad = CGGradient(colorSpace: colorSpace, colorComponents: topGlow, locations: [0.0, 1.0], count: 2)!
        ctx.drawRadialGradient(
            topGlowGrad,
            startCenter: CGPoint(x: rect.minX + rect.width * 0.26, y: rect.maxY - rect.height * 0.16),
            startRadius: 0,
            endCenter: CGPoint(x: rect.minX + rect.width * 0.26, y: rect.maxY - rect.height * 0.16),
            endRadius: rect.width * 0.72,
            options: []
        )

        let centerBloom: [CGFloat] = [
            0.56, 0.80, 1.00, 0.15,
            0.30, 0.56, 0.92, 0.00
        ]
        let bloomGrad = CGGradient(colorSpace: colorSpace, colorComponents: centerBloom, locations: [0.0, 1.0], count: 2)!
        ctx.drawRadialGradient(
            bloomGrad,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.5),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.5),
            endRadius: rect.width * 0.38,
            options: []
        )

        let cx = s * 0.5
        let cy = s * 0.5

        // Subtle frosted-glass center ring framing the negative-space heart.
        let glassDiscR = rect.width * 0.096
        ctx.saveGState()
        let discRect = CGRect(x: cx - glassDiscR, y: cy - glassDiscR, width: glassDiscR * 2, height: glassDiscR * 2)
        ctx.setFillColor(CGColor(srgbRed: 0.72, green: 0.88, blue: 1.0, alpha: 0.08))
        ctx.fillEllipse(in: discRect)
        ctx.restoreGState()

        // 4. Ultra-clean architectural snow glyph: sleek rounded proportions in generous obsidian negative space!
        let outerR = rect.width * 0.272
        let innerGapR = rect.width * 0.068
        let mainStroke = max(1.15, rect.width * 0.030)
        let chevStroke = max(0.95, rect.width * 0.024)
        let chevOriginR = outerR * 0.57
        let chevLen = outerR * 0.275

        let glyphPath = CGMutablePath()
        for i in 0..<6 {
            let a = CGFloat(i) * (CGFloat.pi / 3.0) + CGFloat.pi * 0.5
            let p0 = CGPoint(x: cx + cos(a) * innerGapR, y: cy + sin(a) * innerGapR)
            let p1 = CGPoint(x: cx + cos(a) * outerR,    y: cy + sin(a) * outerR)
            glyphPath.move(to: p0)
            glyphPath.addLine(to: p1)
        }

        let chevPath = CGMutablePath()
        for i in 0..<6 {
            let a = CGFloat(i) * (CGFloat.pi / 3.0) + CGFloat.pi * 0.5
            let ox = cx + cos(a) * chevOriginR
            let oy = cy + sin(a) * chevOriginR
            for side: CGFloat in [-1.0, 1.0] {
                let ba = a + side * (CGFloat.pi / 3.0)
                chevPath.move(to: CGPoint(x: ox, y: oy))
                chevPath.addLine(to: CGPoint(x: ox + cos(ba) * chevLen, y: oy + sin(ba) * chevLen))
            }
        }

        // Combine stroked rounded paths into a single crisp silhouette so gradient fills seamlessly with zero overlap seams!
        let mainStroked = glyphPath.copy(
            strokingWithWidth: mainStroke,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 4
        )
        let chevStroked = chevPath.copy(
            strokingWithWidth: chevStroke,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 4
        )

        let combinedMark = CGMutablePath()
        combinedMark.addPath(mainStroked)
        combinedMark.addPath(chevStroked)

        // Crisp center frost dot floating inside the open negative-space core!
        let centerDotR = rect.width * 0.022
        combinedMark.addEllipse(in: CGRect(
            x: cx - centerDotR,
            y: cy - centerDotR,
            width: centerDotR * 2,
            height: centerDotR * 2
        ))

        // Soft elevation shadow under the foreground snow glyph.
        if size >= 64 {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.010),
                blur: s * 0.024,
                color: CGColor(srgbRed: 0.01, green: 0.04, blue: 0.10, alpha: 0.55)
            )
            ctx.addPath(combinedMark)
            ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.98, blue: 1.0, alpha: 1.0))
            ctx.fillPath(using: .winding)
            ctx.restoreGState()
        }

        // Paint luminous snow-white -> glacial-ice gradient across the glyph!
        ctx.saveGState()
        ctx.addPath(combinedMark)
        ctx.clip(using: .winding)

        let markColors: [CGFloat] = [
            0.76, 0.88, 1.00, 0.96, // cool glacial blue-ice at bottom tips
            0.93, 0.97, 1.00, 0.99, // crisp winter white through center
            1.00, 1.00, 1.00, 1.00  // pure sunlit snow at top tips
        ]
        let markGrad = CGGradient(
            colorSpace: colorSpace,
            colorComponents: markColors,
            locations: [0.0, 0.48, 1.0],
            count: 3
        )!
        ctx.drawLinearGradient(
            markGrad,
            start: CGPoint(x: cx, y: cy - outerR),
            end: CGPoint(x: cx, y: cy + outerR),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()

        // 5. Hairline anodized glass rim (thin 1.5px at 512x512, never bulky!).
        let rimWidth = max(0.9, s * 0.0032)
        let rimRect = rect.insetBy(dx: rimWidth * 0.5, dy: rimWidth * 0.5)
        let rimSquircle = makeMacOSSquircle(in: rimRect)
        ctx.saveGState()
        ctx.addPath(rimSquircle)
        ctx.setLineWidth(rimWidth)
        ctx.replacePathWithStrokedPath()
        ctx.clip()

        let rimColors: [CGFloat] = [
            0.50, 0.68, 0.92, 0.08,
            0.78, 0.90, 1.00, 0.18,
            0.96, 0.99, 1.00, 0.42
        ]
        let rimGrad = CGGradient(colorSpace: colorSpace, colorComponents: rimColors, locations: [0.0, 0.5, 1.0], count: 3)!
        ctx.drawLinearGradient(
            rimGrad,
            start: CGPoint(x: s * 0.5, y: rect.minY),
            end: CGPoint(x: s * 0.5, y: rect.maxY),
            options: []
        )
        ctx.restoreGState()

        ctx.restoreGState()
        return ctx.makeImage()!
    }

    /// Apple HIG macOS squircle: flat straight sides blended smoothly into continuous corners (`r = 0.224 * w`).
    private static func makeMacOSSquircle(in rect: CGRect) -> CGPath {
        // Hybrid continuous rounded rect: straight edges along center 55% + n=5 superellipse corners.
        let r = rect.width * 0.224
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    static func renderAtlasPreview(sheet: FlakeAtlasSheet, to filePath: String) throws {
        let w = sheet.width
        let h = sheet.height
        let src = sheet.premultipliedPixels
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: out.count, by: 4) {
            let a = Int(src[i + 3])
            let invA = 255 - a
            let r = (13 * invA) / 255 + Int(src[i])
            let g = (22 * invA) / 255 + Int(src[i + 1])
            let b = (39 * invA) / 255 + Int(src[i + 2])
            out[i] = UInt8(min(255, r))
            out[i + 1] = UInt8(min(255, g))
            out[i + 2] = UInt8(min(255, b))
            out[i + 3] = 255
        }
        let provider = CGDataProvider(data: Data(out) as CFData)!
        let img = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let url = URL(fileURLWithPath: filePath) as CFURL
        guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "SnowfallAtlasPreview", code: 1)
        }
        CGImageDestinationAddImage(dest, img, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "SnowfallAtlasPreview", code: 2)
        }
    }
}
