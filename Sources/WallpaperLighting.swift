import AppKit
import CoreGraphics
import Foundation
import ImageIO

struct WallpaperSourceSpec: Sendable, Equatable {
    var url: URL?
    var modTimestamp: Int64
    var screenSize: CGSize
    var scalingRaw: UInt
    var allowClipping: Bool
    var fillRGBA: (UInt8, UInt8, UInt8)

    static func == (lhs: WallpaperSourceSpec, rhs: WallpaperSourceSpec) -> Bool {
        lhs.url == rhs.url
            && lhs.modTimestamp == rhs.modTimestamp
            && Int(lhs.screenSize.width) == Int(rhs.screenSize.width)
            && Int(lhs.screenSize.height) == Int(rhs.screenSize.height)
            && lhs.scalingRaw == rhs.scalingRaw
            && lhs.allowClipping == rhs.allowClipping
            && lhs.fillRGBA.0 == rhs.fillRGBA.0
            && lhs.fillRGBA.1 == rhs.fillRGBA.1
            && lhs.fillRGBA.2 == rhs.fillRGBA.2
    }

    var stamp: String {
        let p = url?.path ?? "fallback"
        return "\(p)#\(modTimestamp)#\(Int(screenSize.width))x\(Int(screenSize.height))#\(scalingRaw)#\(allowClipping ? 1 : 0)#\(fillRGBA.0)-\(fillRGBA.1)-\(fillRGBA.2)"
    }
}

struct WallpaperIBLMap: Sendable {
    let width: Int
    let height: Int
    /// RGBA8 where RGB = diffused wallpaper incident color (sRGB) and A = local perceptual luminance (0..255).
    let pixels: [UInt8]
    /// Normalized 2D vector pointing toward the brightest light region on the wallpaper (top-down coords).
    let lightDir: CGPoint
    let meanLuminance: Float
    let sourceStamp: String
}

/// Samples the current desktop wallpaper asynchronously off the main thread into a 160x100 IBL + refraction map,
/// honoring macOS Fill / Fit / Stretch / Center desktop scaling & fill color options.
enum WallpaperLighting {
    static let mapWidth = 160
    static let mapHeight = 100
    private static let decodeQueue = DispatchQueue(label: "app.snowfall.wallpaper-ibl", qos: .utility)

    /// Captures screen metadata on the main thread in microseconds without decoding image bytes.
    static func captureSpec(for screen: NSScreen) -> WallpaperSourceSpec {
        let ws = NSWorkspace.shared
        let url = ws.desktopImageURL(for: screen)
        let modTs: Int64
        if let url,
           let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            modTs = Int64(date.timeIntervalSince1970)
        } else {
            modTs = 0
        }

        let opts = ws.desktopImageOptions(for: screen) ?? [:]
        let scalingNum = (opts[.imageScaling] as? NSNumber)?.uintValue ?? NSImageScaling.scaleProportionallyUpOrDown.rawValue
        let clip = (opts[.allowClipping] as? NSNumber)?.boolValue ?? true

        var fill: (UInt8, UInt8, UInt8) = (26, 38, 62)
        if let nsColor = (opts[.fillColor] as? NSColor)?.usingColorSpace(.sRGB) {
            fill = (
                UInt8(max(0, min(255, Int((nsColor.redComponent * 255.0).rounded())))),
                UInt8(max(0, min(255, Int((nsColor.greenComponent * 255.0).rounded())))),
                UInt8(max(0, min(255, Int((nsColor.blueComponent * 255.0).rounded()))))
            )
        }

        return WallpaperSourceSpec(
            url: url,
            modTimestamp: modTs,
            screenSize: screen.frame.size,
            scalingRaw: scalingNum,
            allowClipping: clip,
            fillRGBA: fill
        )
    }

    static func sampleAsync(spec: WallpaperSourceSpec, completion: @escaping @Sendable (WallpaperIBLMap) -> Void) {
        decodeQueue.async {
            let map = buildFromSpec(spec)
            DispatchQueue.main.async {
                completion(map)
            }
        }
    }

    static func buildFromSpec(_ spec: WallpaperSourceSpec) -> WallpaperIBLMap {
        if let url = spec.url, let cgImage = loadThumbnail(from: url, maxPixelSize: 360) {
            return buildMap(
                from: cgImage,
                screenSize: spec.screenSize,
                scalingRaw: spec.scalingRaw,
                allowClipping: spec.allowClipping,
                fillRGB: spec.fillRGBA,
                stamp: spec.stamp
            )
        }
        // If user selected a pure Solid Color wallpaper (`url == nil`), use their exact `fillColor`!
        if spec.url == nil {
            return solidColorMap(rgb: spec.fillRGBA, stamp: spec.stamp)
        }
        return fallbackMap(stamp: spec.stamp)
    }

    private static func resolveImageURL(_ url: URL) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }
        // Apple dynamic/built-in `.madesktop` plist points to `.thumbnails/<Name>.heic`.
        if !isDir.boolValue, url.pathExtension.lowercased() == "madesktop" {
            if let dict = NSDictionary(contentsOf: url),
               let thumbPath = dict["thumbnailPath"] as? String,
               FileManager.default.fileExists(atPath: thumbPath) {
                return URL(fileURLWithPath: thumbPath)
            }
            return nil
        }
        // Folder slideshow wallpaper: sample the first readable image file in the folder.
        if isDir.boolValue {
            let exts: Set<String> = ["heic", "png", "jpg", "jpeg", "webp", "tiff", "tif"]
            if let items = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                return items.sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .first { exts.contains($0.pathExtension.lowercased()) }
            }
            return nil
        }
        return url
    }

    private static func loadThumbnail(from url: URL, maxPixelSize: Int) -> CGImage? {
        guard let resolved = resolveImageURL(url),
              let source = CGImageSourceCreateWithURL(resolved as CFURL, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: false
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    static func buildMap(
        from image: CGImage,
        screenSize: CGSize,
        scalingRaw: UInt = NSImageScaling.scaleProportionallyUpOrDown.rawValue,
        allowClipping: Bool = true,
        fillRGB: (UInt8, UInt8, UInt8) = (26, 38, 62),
        stamp: String
    ) -> WallpaperIBLMap {
        let w = mapWidth
        let h = mapHeight
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        raw.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }

            // Fill matte background first (visible in Fit / Center wallpaper modes).
            ctx.setFillColor(
                red: CGFloat(fillRGB.0) / 255.0,
                green: CGFloat(fillRGB.1) / 255.0,
                blue: CGFloat(fillRGB.2) / 255.0,
                alpha: 1.0
            )
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = .medium

            let imgW = CGFloat(max(image.width, 1))
            let imgH = CGFloat(max(image.height, 1))
            let targetAspect = max(screenSize.width, 1) / max(screenSize.height, 1)
            let imgAspect = imgW / imgH
            let wf = CGFloat(w)
            let hf = CGFloat(h)

            let drawRect: CGRect
            if scalingRaw == NSImageScaling.scaleAxesIndependently.rawValue {
                // Stretch to Fill Screen
                drawRect = CGRect(x: 0, y: 0, width: wf, height: hf)
            } else if scalingRaw == NSImageScaling.scaleNone.rawValue {
                // Center at 1:1 point ratio relative to screen
                let relW = (imgW / max(screenSize.width, 1)) * wf
                let relH = (imgH / max(screenSize.height, 1)) * hf
                drawRect = CGRect(x: (wf - relW) * 0.5, y: (hf - relH) * 0.5, width: relW, height: relH)
            } else if allowClipping {
                // Fill Screen (aspect-fill)
                if imgAspect > targetAspect {
                    let scaledW = hf * imgAspect
                    drawRect = CGRect(x: (wf - scaledW) * 0.5, y: 0, width: scaledW, height: hf)
                } else {
                    let scaledH = wf / imgAspect
                    drawRect = CGRect(x: 0, y: (hf - scaledH) * 0.5, width: wf, height: scaledH)
                }
            } else {
                // Fit to Screen (aspect-fit)
                if imgAspect > targetAspect {
                    let scaledH = wf / imgAspect
                    drawRect = CGRect(x: 0, y: (hf - scaledH) * 0.5, width: wf, height: scaledH)
                } else {
                    let scaledW = hf * imgAspect
                    drawRect = CGRect(x: (wf - scaledW) * 0.5, y: 0, width: scaledW, height: hf)
                }
            }

            ctx.draw(image, in: drawRect)
        }

        // Three-pass separable box blur approximates a true C2 Gaussian optical kernel (zero box artifacts).
        var tmp = raw
        var blurred = raw
        blurH(src: raw, dst: &tmp, w: w, h: h, r: 5)
        blurV(src: tmp, dst: &blurred, w: w, h: h, r: 5)
        blurH(src: blurred, dst: &tmp, w: w, h: h, r: 4)
        blurV(src: tmp, dst: &blurred, w: w, h: h, r: 4)
        blurH(src: blurred, dst: &tmp, w: w, h: h, r: 2)
        blurV(src: tmp, dst: &blurred, w: w, h: h, r: 2)

        var lumSum: Double = 0
        let count = w * h
        var lums = [Double](repeating: 0, count: count)

        for idx in 0..<count {
            let i = idx * 4
            let r = Double(blurred[i]) / 255.0
            let g = Double(blurred[i + 1]) / 255.0
            let b = Double(blurred[i + 2]) / 255.0
            let lum = max(0.0, min(1.0, 0.2126 * r + 0.7152 * g + 0.0722 * b))
            lums[idx] = lum
            lumSum += lum
            blurred[i + 3] = UInt8((lum * 255.0).rounded())
        }

        let meanLum = lumSum / Double(max(count, 1))
        var wxSum: Double = 0
        var wySum: Double = 0
        var weightSum: Double = 0

        for y in 0..<h {
            let ny = (Double(y) + 0.5) / Double(h) - 0.5
            for x in 0..<w {
                let nx = (Double(x) + 0.5) / Double(w) - 0.5
                let lum = lums[y * w + x]
                let excess = max(0.0, lum - meanLum * 0.85)
                let weight = excess * excess * excess
                wxSum += nx * weight
                wySum += ny * weight
                weightSum += weight
            }
        }

        var dirX: CGFloat = -0.55
        var dirY: CGFloat = -0.83
        if weightSum > 1e-5 {
            let cx = CGFloat(wxSum / weightSum)
            let cy = CGFloat(wySum / weightSum) - 0.18
            let len = hypot(cx, cy)
            if len > 0.02 {
                dirX = cx / len
                dirY = cy / len
            }
        }

        return WallpaperIBLMap(
            width: w,
            height: h,
            pixels: blurred,
            lightDir: CGPoint(x: dirX, y: dirY),
            meanLuminance: Float(meanLum),
            sourceStamp: stamp
        )
    }

    static func fallbackMap(stamp: String = "fallback") -> WallpaperIBLMap {
        let w = mapWidth
        let h = mapHeight
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let t = Float(y) / Float(max(h - 1, 1))
            let r = UInt8(28 + 20 * (1 - t))
            let g = UInt8(42 + 28 * (1 - t))
            let b = UInt8(68 + 38 * (1 - t))
            let lum = UInt8(0.2126 * Float(r) + 0.7152 * Float(g) + 0.0722 * Float(b))
            for x in 0..<w {
                let i = (y * w + x) * 4
                px[i] = r
                px[i + 1] = g
                px[i + 2] = b
                px[i + 3] = lum
            }
        }
        return WallpaperIBLMap(
            width: w,
            height: h,
            pixels: px,
            lightDir: CGPoint(x: -0.55, y: -0.83),
            meanLuminance: 0.24,
            sourceStamp: stamp
        )
    }

    static func solidColorMap(rgb: (UInt8, UInt8, UInt8), stamp: String) -> WallpaperIBLMap {
        let w = mapWidth
        let h = mapHeight
        let lumFloat = (0.2126 * Float(rgb.0) + 0.7152 * Float(rgb.1) + 0.0722 * Float(rgb.2)) / 255.0
        let lumByte = UInt8(max(0, min(255, Int((lumFloat * 255.0).rounded()))))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for idx in 0..<(w * h) {
            let i = idx * 4
            px[i] = rgb.0
            px[i + 1] = rgb.1
            px[i + 2] = rgb.2
            px[i + 3] = lumByte
        }
        return WallpaperIBLMap(
            width: w,
            height: h,
            pixels: px,
            lightDir: CGPoint(x: -0.55, y: -0.83),
            meanLuminance: lumFloat,
            sourceStamp: stamp
        )
    }

    private static func blurH(src: [UInt8], dst: inout [UInt8], w: Int, h: Int, r: Int) {
        let inv = 1.0 / Float(r * 2 + 1)
        for y in 0..<h {
            for x in 0..<w {
                var a0: Float = 0, a1: Float = 0, a2: Float = 0
                for k in -r...r {
                    let sx = min(w - 1, max(0, x + k))
                    let i = (y * w + sx) * 4
                    a0 += Float(src[i])
                    a1 += Float(src[i + 1])
                    a2 += Float(src[i + 2])
                }
                let o = (y * w + x) * 4
                dst[o] = UInt8(a0 * inv)
                dst[o + 1] = UInt8(a1 * inv)
                dst[o + 2] = UInt8(a2 * inv)
                dst[o + 3] = 255
            }
        }
    }

    private static func blurV(src: [UInt8], dst: inout [UInt8], w: Int, h: Int, r: Int) {
        let inv = 1.0 / Float(r * 2 + 1)
        for y in 0..<h {
            for x in 0..<w {
                var a0: Float = 0, a1: Float = 0, a2: Float = 0
                for k in -r...r {
                    let sy = min(h - 1, max(0, y + k))
                    let i = (sy * w + x) * 4
                    a0 += Float(src[i])
                    a1 += Float(src[i + 1])
                    a2 += Float(src[i + 2])
                }
                let o = (y * w + x) * 4
                dst[o] = UInt8(a0 * inv)
                dst[o + 1] = UInt8(a1 * inv)
                dst[o + 2] = UInt8(a2 * inv)
                dst[o + 3] = 255
            }
        }
    }
}
